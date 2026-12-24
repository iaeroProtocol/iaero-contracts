// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {SystemFixture} from "./System.t.sol";
import {StakedIAERO} from "../src/StakedIAERO.sol";
import {CompoundingVault} from "../src/CompoundingVault.sol";
import {RewardConverter} from "../src/RewardConverter.sol";
import {PairPriceOracle} from "../src/PairPriceOracle.sol";
import {SwapRoute} from "../src/RouteExecutor.sol";
import {Token, Feed} from "./mocks/Mocks.sol";

contract FailurePathsTest is SystemFixture {
    function testExistingKeeperCanReadFundingPermissionsAndEpochDelta() public {
        assertTrue(converter.allowedFunders(address(harvester)));
        assertFalse(converter.paused());
        uint256 epoch = converter.currentEpoch();
        reward.mint(address(legacy), 100e18);
        address[] memory tokens = new address[](1);
        tokens[0] = address(reward);
        harvester.processAndDistribute(tokens);
        assertEq(converter.rewardsForEpoch(address(reward), epoch), 80e18);
        assertEq(converter.totalReceived(address(reward)), 80e18);
    }

    function testIdleIntervalsRecycleWithoutPayingFirstRestakerOldEarnings() public {
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(alice);
        core.withdraw(1000e18);
        vm.prank(bob);
        core.withdraw(1000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertApproxEqAbs(core.recyclableRewards(), 200e6, 1);
        stake(alice, 1000e18);
        assertApproxEqAbs(core.earned(alice), 100e6, 1);
        core.syncSurplus();
        assertEq(core.recyclableRewards(), 0);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        assertApproxEqAbs(core.earned(alice), 500e6, 2);
        assertApproxEqAbs(core.earned(bob), 100e6, 1);
    }

    function testDonationSyncDoesNotExtendActiveStreamOrConfigurationLock() public {
        core.notifyRewardAmount(600e6);
        uint256 finish = core.periodFinish();
        uint256 lock = core.durationChangeAfter();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        usdc.mint(address(core), 20e6);
        core.syncSurplus();
        assertEq(core.periodFinish(), finish);
        assertEq(core.durationChangeAfter(), lock);
        assertEq(core.totalNotified(), 620e6);
        vm.warp(finish);
        core.setRewardsDuration(4 days);
        assertEq(core.rewardsDuration(), 4 days);
        vm.expectRevert();
        core.setRewardsDuration(1);
        vm.expectRevert();
        core.setRewardsDuration(31 days);
    }

    function testDonationSyncWithNoNewFundsAndEmptySupplyFailsSafely() public {
        vm.expectRevert();
        core.syncSurplus();
        vm.prank(alice);
        core.withdraw(1000e18);
        vm.prank(bob);
        core.withdraw(1000e18);
        usdc.mint(address(core), 10e6);
        vm.expectRevert();
        core.syncSurplus();
        assertEq(core.totalNotified(), 0);
    }

    function testWithdrawToAndExitSettleActualRecipients() public {
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 before = iaero.balanceOf(bob);
        vm.prank(alice);
        core.withdrawTo(100e18, bob);
        assertEq(iaero.balanceOf(bob) - before, 100e18);
        vm.prank(alice);
        core.claim(bob);
        assertGt(usdc.balanceOf(bob), 1_000_000e6);
        vm.prank(bob);
        core.exit();
        assertEq(core.balanceOf(bob), 0);
        core.pause();
        core.unpause();
        vm.expectRevert();
        core.renounceOwnership();
    }

    function testCoreRefusesInvalidUnitsAndOnlyRecoversUnprotectedTokens() public {
        Token bad = new Token("Bad", 6);
        vm.expectRevert();
        new StakedIAERO(address(bad), address(usdc), address(this));
        vm.expectRevert();
        new StakedIAERO(address(iaero), address(iaero), address(this));
        reward.mint(address(core), 3e18);
        core.recoverERC20(address(reward), alice, 3e18);
        assertEq(reward.balanceOf(alice), 3e18);
        vm.expectRevert();
        core.recoverERC20(address(usdc), alice, 1);
    }

    function testOwnerlessVaultYieldIsRecycledToTheSharedPool() public {
        vm.prank(alice);
        core.transfer(address(vault), 100e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        uint256 ownerless = core.earned(address(vault));
        assertGt(ownerless, 0);
        wrap(bob, 100e18);
        assertEq(vault.unassignedUSDC(), ownerless);
        uint256 notified = core.totalNotified();
        vault.recycleUnassignedUSDC();
        assertEq(vault.unassignedUSDC(), 0);
        assertEq(vault.totalRecycledUSDC(), ownerless);
        assertEq(core.totalNotified(), notified + ownerless);
        assertEq(vault.reservedUSDC(), 0);
    }

    function testEmptyVaultCanRecycleDonatedReceiptYieldAndLateRecycleIsBlocked() public {
        vm.prank(alice);
        core.transfer(address(vault), 100e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        vault.recycleUnassignedUSDC();
        assertGt(vault.totalRecycledUSDC(), 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert();
        vault.recycleUnassignedUSDC();
    }

    function testVaultPauseAndFailedHarvestPreserveRedemptionCredit() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.pause();
        vm.startPrank(bob);
        core.approve(address(vault), 100e18);
        vm.expectRevert();
        vault.wrap(100e18, 100e6, 0, bob);
        vm.stopPrank();
        usdc.setBlocked(true);
        vm.expectRevert();
        vault.harvestUSDC();
        vm.prank(alice);
        vault.redeem(1000e18, 1000e18, 0, alice);
        uint256 credit = vault.claimableUSDC(alice);
        assertGt(credit, 0);
        vm.prank(alice);
        vm.expectRevert();
        vault.claimUSDC(alice);
        assertEq(vault.claimableUSDC(alice), credit);
        usdc.setBlocked(false);
        vm.prank(alice);
        vault.claimUSDC(alice);
        assertEq(vault.claimableUSDC(alice), 0);
        vault.unpause();
    }

    function testProtectedVaultRescueAndOwnershipCannotRemoveBacking() public {
        reward.mint(address(vault), 1e18);
        vault.recoverERC20(address(reward), alice, 1e18);
        assertEq(reward.balanceOf(alice), 1e18);
        vm.expectRevert();
        vault.recoverERC20(address(core), alice, 1);
        vm.expectRevert();
        vault.recoverERC20(address(usdc), alice, 1);
        vm.expectRevert();
        vault.renounceOwnership();
        vm.expectRevert();
        policy.renounceOwnership();
        vm.expectRevert();
        converter.renounceOwnership();
    }

    function testMalformedOracleAndMetadataFailWithoutBlockingPrincipalExit() public {
        wrap(alice, 1000e18);
        oracle.set(11e24, vm.getBlockTimestamp());
        vm.expectRevert();
        vault.price();
        vm.prank(alice);
        vault.redeem(1000e18, 1000e18, 0, alice);
        vm.expectRevert();
        new CompoundingVault(
            address(core), address(oracle), address(this), 0, 10e24, 1 days, keccak256("iAERO / USDC"), address(policy)
        );
        iaero.setDecimals(6);
        vm.expectRevert();
        new CompoundingVault(
            address(core),
            address(oracle),
            address(this),
            1e24,
            10e24,
            1 days,
            keccak256("iAERO / USDC"),
            address(policy)
        );
    }

    function testConverterFreezePauseAndMinimumDeliveryDoNotLeakTokens() public {
        reward.mint(address(converter), 100e18);
        converter.setFrozen(address(reward), true);
        RewardConverter.Swap[] memory swaps = new RewardConverter.Swap[](1);
        swaps[0] = RewardConverter.Swap(
            address(reward),
            100e18,
            1e6,
            1_000_000,
            route(address(reward), address(usdc), 100e18, 100e6, address(converter))
        );
        vm.prank(keeper);
        converter.convert(swaps);
        assertEq(reward.balanceOf(address(converter)), 100e18);
        converter.setFrozen(address(reward), false);
        converter.setMinPushUSDC(200e6);
        vm.prank(keeper);
        converter.convert(swaps);
        assertEq(usdc.balanceOf(address(converter)), 100e6);
        converter.pause();
        vm.expectRevert();
        converter.push();
        converter.unpause();
        converter.setMinPushUSDC(1e6);
        converter.push();
        assertEq(usdc.balanceOf(address(converter)), 0);
        vm.expectRevert();
        converter.setMinPushUSDC(0);
    }

    function testFunderAndUnretireChangesAreDelayedAndExpiring() public {
        vm.expectRevert();
        converter.setFunder(alice, true);
        converter.queueChange(keccak256(abi.encode("funder", alice, true)));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        converter.setFunder(alice, true);
        assertTrue(converter.allowedFunders(alice));
        converter.setFunder(alice, false);
        assertFalse(converter.allowedFunders(alice));
        converter.setRetired(address(reward), true);
        vm.expectRevert();
        converter.setRetired(address(reward), false);
        converter.queueChange(keccak256(abi.encode("unretire", address(reward))));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        converter.setRetired(address(reward), false);
        assertFalse(converter.isRetired(address(reward)));
        converter.queueChange(keccak256(abi.encode("funder", alice, true)));
        vm.warp(vm.getBlockTimestamp() + 10 days);
        vm.expectRevert();
        converter.setFunder(alice, true);
    }

    function testConfiguredLongTailRuleCanBeTightenedToOracleRequired() public {
        RewardConverter.Rule memory r =
            RewardConverter.Rule(RewardConverter.Mode.NONE, 18, 200, 1 hours, address(0), address(0), 0);
        converter.queueChange(keccak256(abi.encode("rule", address(reward), r)));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        converter.setRule(address(reward), r);
        assertEq(converter.oracleFloor(address(reward), 1e18), 0);
        converter.setRequireOracle(true);
        vm.expectRevert();
        converter.oracleFloor(address(reward), 1e18);
        vm.expectRevert();
        converter.setRequireOracle(false);
    }

    function testPairOraclePublishesActualPairMetadataAndOldestFeedTimestamp() public {
        Feed a = new Feed();
        Feed b = new Feed();
        a.set(2e8, vm.getBlockTimestamp() - 100);
        PairPriceOracle p = new PairPriceOracle(address(a), address(b), address(0), 1 hours);
        assertEq(p.decimals(), 24);
        assertEq(p.description(), "iAERO / USDC");
        assertEq(p.updatedAt(), vm.getBlockTimestamp() - 100);
        assertEq(p.price(), 2e24);
        vm.expectRevert();
        new PairPriceOracle(address(0), address(b), address(0), 1 hours);
    }

    function testRouteCalldataBoundAndOversizedInnerGasAreHeld() public {
        reward.mint(address(converter), 1e18);
        RewardConverter.Swap[] memory swaps = new RewardConverter.Swap[](1);
        swaps[0] = RewardConverter.Swap(
            address(reward),
            1e18,
            1e6,
            6_000_001,
            SwapRoute(address(router), new bytes(80_001), vm.getBlockTimestamp() + 300)
        );
        vm.prank(keeper);
        vm.expectRevert();
        converter.convert(swaps);
        swaps[0].gasLimit = 6_000_000;
        vm.prank(keeper);
        converter.convert(swaps);
        assertEq(reward.balanceOf(address(converter)), 1e18);
    }
}
