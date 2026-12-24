// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StakedIAERO} from "../src/StakedIAERO.sol";
import {CompoundingVault} from "../src/CompoundingVault.sol";
import {SwapPolicy} from "../src/SwapPolicy.sol";
import {RewardConverter} from "../src/RewardConverter.sol";
import {SwapRoute, RouteExecutor} from "../src/RouteExecutor.sol";
import {RewardsHarvesterV2} from "./integration/LegacyHarvester.sol";
import {Token, WrappedToken, ReferenceOracle, Feed, Router, Treasury, LegacyVault} from "./mocks/Mocks.sol";

abstract contract SystemFixture is Test {
    Token internal iaero;
    Token internal usdc;
    Token internal reward;
    WrappedToken internal weth;
    StakedIAERO internal core;
    CompoundingVault internal vault;
    ReferenceOracle internal oracle;
    SwapPolicy internal policy;
    RewardConverter internal converter;
    RewardsHarvesterV2 internal harvester;
    LegacyVault internal legacy;
    Treasury internal treasury;
    Router internal router;
    address internal alice = address(0xa11ce);
    address internal bob = address(0xb0b);
    address internal keeper = address(0x1234);

    function setUp() public virtual {
        vm.warp(100 days);
        iaero = new Token("iAERO", 18);
        usdc = new Token("USDC", 6);
        reward = new Token("Reward", 18);
        weth = new WrappedToken();
        core = new StakedIAERO(address(iaero), address(usdc), address(this));
        oracle = new ReferenceOracle();
        policy = new SwapPolicy(address(this));
        router = new Router();
        policy.enable(address(router), Router.swap.selector);
        policy.sealBootstrap();
        vault = new CompoundingVault(
            address(core),
            address(oracle),
            address(this),
            0.1e24,
            10e24,
            1 days,
            keccak256("iAERO / USDC"),
            address(policy)
        );
        vault.setKeeper(keeper, true);
        vault.sealBootstrap();
        treasury = new Treasury();
        legacy = new LegacyVault(address(reward), address(iaero), address(treasury));
        harvester = new RewardsHarvesterV2(address(legacy), address(0x77), address(core));
        harvester.setTreasuryDistributor(address(treasury));
        harvester.setPegDefender(address(0x99));
        converter = new RewardConverter(
            address(core), address(harvester), address(weth), address(policy), address(0), address(this)
        );
        converter.setKeeper(keeper, true);
        converter.sealBootstrap();
        harvester.setStakingDistributor(address(converter));
        core.setNotifier(address(this), true);
        core.setNotifier(address(converter), true);
        iaero.mint(alice, 1_000_000e18);
        iaero.mint(bob, 1_000_000e18);
        usdc.mint(address(this), 1_000_000e6);
        usdc.mint(alice, 1_000_000e6);
        usdc.mint(bob, 1_000_000e6);
        usdc.approve(address(core), type(uint256).max);
        stake(alice, 1000e18);
        stake(bob, 1000e18);
    }

    function stake(address user, uint256 amount) internal {
        vm.startPrank(user);
        iaero.approve(address(core), type(uint256).max);
        core.stake(amount);
        vm.stopPrank();
    }

    function wrap(address user, uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(user);
        core.approve(address(vault), type(uint256).max);
        usdc.approve(address(vault), type(uint256).max);
        shares = vault.wrap(amount, type(uint256).max, 0, user);
        vm.stopPrank();
    }

    function route(address input, address output, uint256 amount, uint256 gained, address receiver)
        internal
        view
        returns (SwapRoute memory)
    {
        return SwapRoute(
            address(router),
            abi.encodeCall(Router.swap, (input, output, amount, gained, receiver)),
            vm.getBlockTimestamp() + 300
        );
    }

    function compound(uint256 amount, uint256 gained) internal {
        oracle.set(1e24, vm.getBlockTimestamp());
        SwapRoute memory r = route(address(usdc), address(iaero), amount, gained, address(vault));
        vm.prank(keeper);
        vault.compound(amount, gained, 200, r);
    }
}

contract SystemTest is SystemFixture {
    function testCashClaimIsUSDCAndDoesNotChangePrincipal() public {
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 earned = core.earned(alice);
        assertApproxEqAbs(earned, 100e6, 1);
        uint256 beforeBalance = usdc.balanceOf(alice);
        vm.prank(alice);
        core.getReward();
        assertEq(usdc.balanceOf(alice) - beforeBalance, earned);
        assertEq(core.balanceOf(alice), 1000e18);
        assertEq(core.totalStaked(), core.totalSupply());
    }

    function testReceiptTransferPreservesEarnedAndMovesFutureRights() public {
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 beforeEarned = core.earned(alice);
        vm.prank(alice);
        core.transfer(bob, 1000e18);
        assertEq(core.earned(alice), beforeEarned);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(core.earned(alice), beforeEarned);
        assertApproxEqAbs(core.earned(bob), 300e6, 2);
        vm.prank(bob);
        core.withdraw(1500e18);
        assertEq(core.balanceOf(bob), 500e18);
    }

    function testPauseAndUSDCOutageDoNotTrapPrincipal() public {
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        core.pause();
        usdc.setBlocked(true);
        vm.prank(alice);
        core.transfer(bob, 10e18);
        vm.prank(alice);
        core.withdraw(990e18);
        assertEq(core.balanceOf(alice), 0);
        assertGt(core.earned(alice), 0);
        vm.prank(alice);
        vm.expectRevert();
        core.getReward();
        usdc.setBlocked(false);
        vm.prank(alice);
        core.getReward();
        assertEq(core.earned(alice), 0);
    }

    function testStakeForCreditsOnlyReceiver() public {
        vm.prank(alice);
        core.stakeFor(bob, 17e18);
        assertEq(core.balanceOf(bob), 1017e18);
        assertEq(core.balanceOf(alice), 1000e18);
    }

    function testFeeTokenRejectedOnEntry() public {
        iaero.setFee(100);
        vm.prank(alice);
        vm.expectRevert(StakedIAERO.TransferMismatch.selector);
        core.stake(10e18);
    }

    function testNoAdminMintOrPrincipalRescue() public {
        vm.expectRevert();
        core.recoverERC20(address(iaero), address(this), 1);
        vm.expectRevert();
        core.recoverERC20(address(usdc), address(this), 1);
        vm.prank(alice);
        vm.expectRevert();
        core.setNotifier(alice, true);
    }

    function testSelfReceiptTransferRejected() public {
        vm.prank(alice);
        vm.expectRevert();
        core.transfer(address(core), 1);
    }

    function testCompoundingRaisesBackingWithoutMintingShares() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        assertApproxEqAbs(cash, 100e6, 1);
        compound(cash, cash * 1e12);
        assertEq(vault.totalSupply(), 1000e18);
        assertEq(vault.accountedReceipts(), 1000e18 + cash * 1e12);
        assertEq(vault.pooledUSDC(), 0);
        assertEq(usdc.allowance(address(vault), address(router)), 0);
        assertEq(iaero.allowance(address(vault), address(core)), 0);
        (uint256 receipts,) = vault.previewRedeem(1000e18);
        assertEq(receipts, vault.accountedReceipts());
    }

    function testDepositAfterCompoundUsesCurrentShareRate() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        compound(cash, cash * 1e12);
        uint256 expected = 100e18 * 1000e18 / vault.accountedReceipts();
        uint256 minted = wrap(bob, 100e18);
        assertEq(minted, expected);
        assertLt(minted, 100e18);
    }

    function testPendingCashEntryCannotCapturePreviousYield() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 beforeCash = vault.pooledUSDC();
        uint256 topUp = vault.previewWrapUSDC(1000e18);
        assertEq(topUp, beforeCash);
        uint256 beforeBalance = usdc.balanceOf(bob);
        wrap(bob, 1000e18);
        assertEq(beforeBalance - usdc.balanceOf(bob), topUp);
        (uint256 receipts, uint256 cash) = vault.previewRedeem(1000e18);
        assertEq(receipts, 1000e18);
        assertEq(cash, beforeCash);
    }

    function testExitCreditsRemainOutsideCompounding() public {
        wrap(alice, 1000e18);
        wrap(bob, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(alice);
        vault.redeem(1000e18, 0, 0, alice);
        uint256 credit = vault.claimableUSDC(alice);
        assertApproxEqAbs(credit, 100e6, 1);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        compound(cash, cash * 1e12);
        assertEq(usdc.balanceOf(address(vault)), credit);
        vm.prank(alice);
        vault.claimUSDC(alice);
        assertEq(vault.claimableUSDC(alice), 0);
    }

    function testUSDCAndOracleOutageStillPermitBasketExit() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        usdc.setBlocked(true);
        oracle.setUnavailable(true);
        vm.prank(alice);
        vault.redeem(1000e18, 1000e18, 0, alice);
        assertEq(core.balanceOf(alice), 1000e18);
        assertGt(vault.claimableUSDC(alice), 0);
        usdc.setBlocked(false);
        vm.prank(alice);
        vault.claimUSDC(alice);
        assertEq(vault.claimableUSDC(alice), 0);
    }

    function testBadRouteRollsBackEverything() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        SwapRoute memory r = route(address(usdc), address(iaero), cash, 1, address(vault));
        oracle.set(1e24, vm.getBlockTimestamp());
        vm.prank(keeper);
        vm.expectRevert();
        vault.compound(cash, 1, 200, r);
        assertEq(vault.accountedReceipts(), 1000e18);
        assertEq(vault.pooledUSDC(), cash);
        assertEq(usdc.allowance(address(vault), address(router)), 0);
    }

    function testWrongRecipientAndExpiredRoutesFail() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        oracle.set(1e24, vm.getBlockTimestamp());
        SwapRoute memory r = route(address(usdc), address(iaero), cash, cash * 1e12, keeper);
        vm.prank(keeper);
        vm.expectRevert();
        vault.compound(cash, 1, 200, r);
        r = route(address(usdc), address(iaero), cash, cash * 1e12, address(vault));
        r.deadline = vm.getBlockTimestamp() - 1;
        vm.prank(keeper);
        vm.expectRevert();
        vault.compound(cash, 1, 200, r);
    }

    function testReadOnlyReentrancyCannotExposeTransientCollateralPrice() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        router.setCallback(address(vault), abi.encodeCall(vault.price, ()));
        compound(cash, cash * 1e12);
        assertTrue(router.callbackFailed());
    }

    function testDonationsDoNotInflateCollateralOrIssueShares() public {
        wrap(alice, 1000e18);
        uint256 beforePrice = vault.price();
        core.transfer(address(vault), 0);
        vm.prank(bob);
        core.transfer(address(vault), 100e18);
        usdc.mint(address(vault), 100e6);
        assertEq(vault.price(), beforePrice);
        assertEq(vault.accountedReceipts(), 1000e18);
    }

    function testExistingHarvesterFundsExactlyEightyPercent() public {
        reward.mint(address(legacy), 1000e18);
        address[] memory tokens = new address[](1);
        tokens[0] = address(reward);
        harvester.processAndDistribute(tokens);
        assertEq(reward.balanceOf(address(converter)), 800e18);
        assertEq(reward.balanceOf(address(treasury)), 100e18);
        assertEq(reward.balanceOf(address(0x99)), 100e18);
        assertEq(converter.totalReceived(address(reward)), 800e18);
    }

    function testPausedConverterStillAcceptsHarvesterFunding() public {
        converter.pause();
        usdc.mint(address(legacy), 100e6);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        harvester.processAndDistribute(tokens);
        assertEq(usdc.balanceOf(address(converter)), 80e6);
        converter.unpause();
        converter.push();
        assertEq(usdc.balanceOf(address(converter)), 0);
    }

    function testConverterSkipsFailingTokenAndSendsOnlyUSDCToStaking() public {
        reward.mint(address(converter), 100e18);
        Token bad = new Token("Bad", 18);
        bad.mint(address(converter), 100e18);
        RewardConverter.Swap[] memory swaps = new RewardConverter.Swap[](2);
        swaps[0] = RewardConverter.Swap(
            address(bad), 100e18, 100e6, 1_000_000, route(address(bad), address(usdc), 100e18, 1, address(converter))
        );
        swaps[1] = RewardConverter.Swap(
            address(reward),
            100e18,
            100e6,
            1_000_000,
            route(address(reward), address(usdc), 100e18, 100e6, address(converter))
        );
        vm.prank(keeper);
        converter.convert(swaps);
        assertEq(reward.balanceOf(address(converter)), 0);
        assertEq(bad.balanceOf(address(converter)), 100e18);
        assertEq(usdc.balanceOf(address(converter)), 0);
        assertEq(usdc.balanceOf(address(core)), 100e6);
        assertEq(reward.allowance(address(converter), address(router)), 0);
    }

    function testMissingStakersHoldsUsdcWithoutTreasuryFallback() public {
        vm.prank(alice);
        core.withdraw(1000e18);
        vm.prank(bob);
        core.withdraw(1000e18);
        usdc.mint(address(legacy), 100e6);
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        harvester.processAndDistribute(tokens);
        assertEq(usdc.balanceOf(address(converter)), 80e6);
        assertEq(usdc.balanceOf(address(treasury)), 10e6);
        stake(alice, 1e18);
        converter.push();
        assertEq(usdc.balanceOf(address(converter)), 0);
    }

    function testNativeFundingWrapsAndUnauthorizedIntakeFails() public {
        vm.deal(address(this), 1 ether);
        converter.notifyRewardAmount{value: 1 ether}(address(0), 1 ether);
        assertEq(weth.balanceOf(address(converter)), 1 ether);
        vm.prank(alice);
        vm.expectRevert();
        converter.notifyRewardAmount(address(reward), 1);
    }

    function testOracleRuleFloorAndStaleFailure() public {
        Feed feed = new Feed();
        RewardConverter.Rule memory rule =
            RewardConverter.Rule(RewardConverter.Mode.FEED, 18, 200, 1 hours, address(feed), address(0), 0);
        bytes32 hash = keccak256(abi.encode("rule", address(reward), rule));
        converter.queueChange(hash);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        feed.set(2e8, vm.getBlockTimestamp());
        converter.setRule(address(reward), rule);
        assertEq(converter.oracleFloor(address(reward), 1e18), 1960000);
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        vm.expectRevert();
        converter.oracleFloor(address(reward), 1e18);
    }

    function testPolicyAdditionsDelayedAndExpiredChangesRejected() public {
        Router r = new Router();
        vm.expectRevert();
        policy.enable(address(r), Router.swap.selector);
        policy.queue(address(r), Router.swap.selector);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        policy.enable(address(r), Router.swap.selector);
        assertTrue(policy.allowed(address(r), Router.swap.selector));
        policy.disable(address(r), Router.swap.selector);
        assertFalse(policy.allowed(address(r), Router.swap.selector));
        policy.queue(address(r), Router.swap.selector);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        vm.expectRevert();
        policy.enable(address(r), Router.swap.selector);
    }

    function testRetirementHasDelayAndNeverReleasesUSDC() public {
        reward.mint(address(converter), 100e18);
        converter.setRetired(address(reward), true);
        vm.expectRevert();
        converter.releaseRetired(address(reward));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        converter.releaseRetired(address(reward));
        assertEq(reward.balanceOf(address(treasury)), 100e18);
        vm.expectRevert();
        converter.setRetired(address(usdc), true);
    }

    function testFuzzCompoundAndExitConservation(uint96 raw, uint32 seconds_) public {
        uint256 funding = bound(uint256(raw), 1e6, 100_000e6);
        uint256 dt = bound(uint256(seconds_), 1, 3 days);
        wrap(alice, 1000e18);
        core.notifyRewardAmount(funding);
        vm.warp(vm.getBlockTimestamp() + dt);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        if (cash > 0) compound(cash, cash * 1e12);
        uint256 receipts = vault.accountedReceipts();
        vm.prank(alice);
        vault.redeem(1000e18, 0, 0, alice);
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.accountedReceipts(), 0);
        assertEq(core.balanceOf(alice), receipts);
        assertLe(core.totalPaid(), core.totalNotified());
        assertEq(iaero.balanceOf(address(core)), core.totalSupply());
    }
}
