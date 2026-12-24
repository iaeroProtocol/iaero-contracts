// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {SystemFixture} from "./System.t.sol";
import {CompoundingVault} from "../src/CompoundingVault.sol";
import {PairPriceOracle} from "../src/PairPriceOracle.sol";
import {RewardConverter} from "../src/RewardConverter.sol";
import {SwapRoute} from "../src/RouteExecutor.sol";
import {Token, Feed, Router} from "./mocks/Mocks.sol";
import {IMorpho, MarketParams, Id} from "./fixtures/IMorpho.sol";

contract AdversarialTest is SystemFixture {
    function testVaultKeeperChangesAreDelayedAndRevocationIsImmediate() public {
        vm.expectRevert();
        vault.setKeeper(alice, true);
        vault.queueKeeper(alice);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vault.setKeeper(alice, true);
        assertTrue(vault.keepers(alice));
        vault.setKeeper(alice, false);
        assertFalse(vault.keepers(alice));
        vm.expectRevert();
        vault.setKeeper(alice, true);
    }

    function testMixedCashExitCannotDepressAnotherHoldersCollateral() public {
        wrap(alice, 1000e18);
        wrap(bob, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        oracle.set(1e24, vm.getBlockTimestamp());
        uint256 beforePrice = vault.price();
        vm.prank(bob);
        vault.redeem(1000e18, 0, 0, bob);
        assertApproxEqAbs(vault.price(), beforePrice, 1e18);
        vm.prank(bob);
        vault.claimUSDC(bob);
        assertGe(vault.price(), beforePrice); // Claim may realize previously unpriced pending yield.
    }

    function testFullExitAndSameBlockReissuePreserveCompoundedExchangeRate() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        compound(cash, cash * 1e12);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        oracle.set(1e24, vm.getBlockTimestamp());
        vault.harvestUSDC();
        uint256 beforePrice = vault.price();
        vm.prank(alice);
        vault.redeem(1000e18, 0, 0, alice);
        vm.prank(alice);
        vault.claimUSDC(alice);
        assertEq(vault.price(), beforePrice);
        uint256 receipts = core.balanceOf(alice);
        uint256 cashNeeded = vault.previewWrapUSDC(receipts);
        assertGt(cashNeeded, 0);
        uint256 shares = wrap(alice, receipts);
        assertEq(shares, 1000e18);
        assertApproxEqAbs(vault.price(), beforePrice, 1e18);
    }

    function testLaterBlockEmptyBasketRestartDoesNotInheritOldPrice() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(alice);
        vault.redeem(1000e18, 0, 0, alice);
        vm.roll(block.number + 1);
        assertEq(vault.previewWrapUSDC(100e18), 0);
        wrap(bob, 100e18);
        assertEq(vault.totalSupply(), 100e18);
        assertGt(vault.claimableUSDC(alice), 0);
    }

    function testReservedCashCannotBeSpentEvenWithHugeQuote() public {
        wrap(alice, 1000e18);
        wrap(bob, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(alice);
        vault.redeem(1000e18, 0, 0, alice);
        vault.harvestUSDC();
        uint256 all = usdc.balanceOf(address(vault));
        oracle.set(1e24, vm.getBlockTimestamp());
        SwapRoute memory r = route(address(usdc), address(iaero), all, all * 1e12, address(vault));
        vm.prank(keeper);
        vm.expectRevert();
        vault.compound(all, 1, 200, r);
    }

    function testPartialInputSpendIsNotTreatedAsCompleteCompound() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        oracle.set(1e24, vm.getBlockTimestamp());
        SwapRoute memory r = route(address(usdc), address(iaero), cash - 1, cash * 1e12, address(vault));
        vm.prank(keeper);
        vm.expectRevert();
        vault.compound(cash, 1, 200, r);
        assertEq(vault.pooledUSDC(), cash);
    }

    function testUnapprovedRouteAndExcessLossRefused() public {
        wrap(alice, 1000e18);
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        oracle.set(1e24, vm.getBlockTimestamp());
        SwapRoute memory r = route(address(usdc), address(iaero), cash, cash * 1e12, address(vault));
        vm.prank(keeper);
        vm.expectRevert();
        vault.compound(cash, 1, 201, r);
        policy.disable(address(router), Router.swap.selector);
        vm.prank(keeper);
        vm.expectRevert();
        vault.compound(cash, 1, 200, r);
    }

    function testUnauthorizedCompoundCannotSpendCash() public {
        SwapRoute memory r = route(address(usdc), address(iaero), 1e6, 1e18, address(vault));
        vm.prank(alice);
        vm.expectRevert();
        vault.compound(1e6, 1e18, 200, r);
    }

    function testFeedInvalidRoundFutureNegativeAndUSDCDepeg() public {
        Feed input = new Feed();
        Feed usd = new Feed();
        PairPriceOracle pair = new PairPriceOracle(address(input), address(usd), address(0), 1 hours);
        input.set(2e8, vm.getBlockTimestamp());
        usd.set(5e7, vm.getBlockTimestamp());
        assertEq(pair.price(), 4e24);
        input.set(-1, vm.getBlockTimestamp());
        vm.expectRevert();
        pair.price();
        input.set(1e8, vm.getBlockTimestamp() + 1);
        vm.expectRevert();
        pair.price();
        input.set(1e8, vm.getBlockTimestamp());
        input.setAnswered(0);
        vm.expectRevert();
        pair.price();
    }

    function testSequencerDowntimeAndRecoveryGraceRefused() public {
        Feed input = new Feed();
        Feed usd = new Feed();
        Feed seq = new Feed();
        seq.set(0, vm.getBlockTimestamp());
        PairPriceOracle pair = new PairPriceOracle(address(input), address(usd), address(seq), 1 hours);
        assertEq(pair.price(), 1e24);
        seq.set(1, vm.getBlockTimestamp());
        vm.expectRevert();
        pair.price();
        seq.set(0, vm.getBlockTimestamp());
        seq.setStart(vm.getBlockTimestamp());
        vm.expectRevert();
        pair.price();
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        input.set(1e8, vm.getBlockTimestamp());
        usd.set(1e8, vm.getBlockTimestamp());
        assertEq(pair.price(), 1e24);
    }

    function testUnknownUnitsAndOracleRequiredFailClosed() public {
        reward.setDecimals(37);
        vm.expectRevert();
        converter.oracleFloor(address(reward), 1);
        reward.setDecimals(18);
        assertEq(converter.oracleFloor(address(reward), 1e18), 0);
        converter.setRequireOracle(true);
        vm.expectRevert();
        converter.oracleFloor(address(reward), 1e18);
    }

    function testKeeperAdditionAndOracleLooseningWaitAndExpire() public {
        vm.expectRevert();
        converter.setKeeper(alice, true);
        converter.queueChange(keccak256(abi.encode("keeper", alice, true)));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        converter.setKeeper(alice, true);
        assertTrue(converter.keepers(alice));
        converter.setKeeper(alice, false);
        converter.setRequireOracle(true);
        vm.expectRevert();
        converter.setRequireOracle(false);
        converter.queueChange(keccak256(abi.encode("requireOracle", false)));
        vm.warp(vm.getBlockTimestamp() + 10 days);
        vm.expectRevert();
        converter.setRequireOracle(false);
    }

    function testCoreRewardsAfterFullWithdrawalRemainClaimable() public {
        core.notifyRewardAmount(1e6);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        uint256 earned = core.earned(alice);
        assertGt(earned, 0);
        vm.prank(alice);
        core.withdraw(1000e18);
        vm.prank(alice);
        core.claim(bob);
        assertEq(core.earned(alice), 0);
    }

    function testManySmallUpdatesDoNotEraseSmallRewardsAtActualSupply() public {
        iaero.mint(alice, 5_000_000e18);
        stake(alice, 5_000_000e18);
        core.notifyRewardAmount(1e6);
        for (uint256 i; i < 1000; ++i) {
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(alice);
            core.transfer(bob, 1);
        }
        assertGt(core.earned(alice), 7000);
        assertLe(core.earned(alice) + core.earned(bob), 1e6);
    }

    function testPermitStakeAndFrontRunPermitStillStakeOnce() public {
        uint256 key = 0x12345;
        address user = vm.addr(key);
        iaero.mint(user, 20e18);
        bytes32 typeHash =
            keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
        uint256 deadline = vm.getBlockTimestamp() + 1 days;
        bytes32 hash = keccak256(
            abi.encodePacked(
                "\x19\x01",
                iaero.DOMAIN_SEPARATOR(),
                keccak256(abi.encode(typeHash, user, address(core), 10e18, 0, deadline))
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, hash);
        iaero.permit(user, address(core), 10e18, deadline, v, r, s);
        vm.prank(user);
        core.stakeWithPermit(10e18, deadline, v, r, s);
        assertEq(core.balanceOf(user), 10e18);
        vm.prank(user);
        vm.expectRevert();
        core.stakeWithPermit(10e18, deadline, v, r, s);
    }

    function morphoMarket() internal returns (IMorpho morpho, MarketParams memory market, Id id) {
        bytes memory raw = vm.parseJsonBytes(vm.readFile("test/fixtures/Morpho.json"), ".bytecode.object");
        bytes memory creation = abi.encodePacked(raw, abi.encode(address(this)));
        address deployed;
        assembly {
            deployed := create(0, add(creation, 32), mload(creation))
        }
        assertGt(deployed.code.length, 0);
        morpho = IMorpho(deployed);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.5e18);
        market = MarketParams(address(usdc), address(vault), address(vault), address(0), 0.5e18);
        morpho.createMarket(market);
        id = Id.wrap(keccak256(abi.encode(market)));
        usdc.approve(deployed, type(uint256).max);
        morpho.supply(market, 100_000e6, 0, address(this), "");
    }

    function testActualMorphoCollateralAccumulatesWithoutBorrowerRewardClaims() public {
        wrap(alice, 1000e18);
        (IMorpho morpho, MarketParams memory market, Id id) = morphoMarket();
        vm.startPrank(alice);
        vault.approve(address(morpho), type(uint256).max);
        morpho.supplyCollateral(market, 1000e18, alice, "");
        morpho.borrow(market, 400e6, 0, alice, alice);
        vm.stopPrank();
        uint256 beforePrice = vault.price();
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        compound(cash, cash * 1e12);
        assertEq(morpho.position(id, alice).collateral, 1000e18);
        assertGt(vault.price(), beforePrice);
        assertEq(vault.claimableUSDC(address(morpho)), 0);
        vm.prank(alice);
        morpho.borrow(market, 140e6, 0, alice, alice);
        assertGt(morpho.position(id, alice).borrowShares, 0);
    }

    function testActualMorphoHealthyLiquidationRefusedAndRealPriceFallLiquidates() public {
        wrap(alice, 1000e18);
        (IMorpho morpho, MarketParams memory market,) = morphoMarket();
        vm.startPrank(alice);
        vault.approve(address(morpho), type(uint256).max);
        morpho.supplyCollateral(market, 1000e18, alice, "");
        morpho.borrow(market, 400e6, 0, alice, alice);
        vm.stopPrank();
        usdc.approve(address(morpho), type(uint256).max);
        vm.expectRevert();
        morpho.liquidate(market, alice, 100e18, 0, "");
        oracle.set(0.5e24, vm.getBlockTimestamp());
        morpho.liquidate(market, alice, 100e18, 0, "");
        assertGt(vault.balanceOf(address(this)), 0);
    }
}
