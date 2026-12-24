// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DepositTestBase} from "./DepositTestBase.sol";
import {AeroStakeDeposit} from "../src/AeroStakeDeposit.sol";
import {V5Reference} from "./mocks/Mocks.sol";
import {Vm} from "forge-std/Vm.sol";

/// The LIQ schedule: V5's rate, halvings, cap split and counter, continued from the predecessor's live counter.
/// Every result is compared with V5Reference, a line-for-line port of V5's arithmetic. The Base fork suite repeats the
/// comparison against the real deployed V5 bytecode.
contract ScheduleTest is DepositTestBase {
    event HalvingReached(uint256 halvingIndex, uint256 totalMinted);

    function test_liveState_oneHalvingHalfRate() public view {
        assertEq(dep.totalLIQMinted(), V5_COUNTER);
        assertEq(dep.halvings(), 1);
        assertEq(dep.getCurrentEmissionRate(), 5e17);
        assertEq(dep.calculateLIQAmount(950e18), 475e18);
    }

    function test_rateAtBoundaries() public {
        uint256 step = 5_000_000e18;
        uint256[10] memory counters =
            [uint256(0), step - 1, step, 2 * step - 1, 2 * step, 3 * step, 59 * step, 60 * step, 100 * step, 1000 * step];
        uint256[10] memory rates = [uint256(1e18), 1e18, 5e17, 5e17, 25e16, 125e15, 1e18 >> 59, 0, 0, 0];
        for (uint256 i; i < counters.length; ++i) {
            legacy.setCounter(counters[i]);
            assertEq(dep.getCurrentEmissionRate(), rates[i], "rate");
            assertEq(dep.calculateLIQAmount(950e18), V5Reference.calculateLIQAmount(counters[i], 950e18), "liq");
        }
        legacy.setCounter(1000 * step);
        assertEq(dep.halvings(), 100); // capped [V5:515]
    }

    /// A deposit that crosses a halving is paid at the rate before it, in full; the next deposit gets the new rate.
    function test_crossingHalving_matchesV5() public {
        uint256 step = 5_000_000e18;
        legacy.setCounter(2 * step - 100e18); // 100 LIQ before V5's next halving (10,000,000)
        V5Reference.Out memory r1 = V5Reference.deposit(1000e18, 2 * step - 100e18, liq.totalSupply(), LIQ_CAP);
        assertEq(r1.liqToUser, 475e18);
        assertEq(r1.liqToTreasury, 95e18);

        _fundAero(alice, 1000e18);
        vm.expectEmit(address(dep));
        emit HalvingReached(2, 2 * step + 470e18);
        vm.prank(alice);
        dep.depositAero(1000e18, 0);
        assertEq(liq.balanceOf(alice), r1.liqToUser);
        assertEq(liq.balanceOf(treasury), r1.liqToTreasury);
        assertEq(dep.totalLIQMinted(), r1.newCounter);
        assertEq(dep.halvings(), 2);
        assertEq(dep.getCurrentEmissionRate(), 25e16);

        V5Reference.Out memory r2 = V5Reference.deposit(10_000e18, r1.newCounter, liq.totalSupply(), LIQ_CAP);
        assertEq(r2.liqToUser, 2_375e18);
        assertEq(r2.liqToTreasury, 475e18);
        uint256 id = _stake(bob, 10_000e18, 0, true);
        _depositStake(bob, id);
        assertEq(liq.balanceOf(bob), r2.liqToUser);
        assertEq(liq.balanceOf(treasury), r1.liqToTreasury + r2.liqToTreasury);
        assertEq(dep.totalLIQMinted(), r2.newCounter);
    }

    /// No event below a boundary; landing exactly on one counts as reaching it.
    function test_halvingEvent_exactBoundary() public {
        uint256 step = 5_000_000e18;
        legacy.setCounter(2 * step - 570e18);
        vm.recordLogs();
        _depositAero(alice, 1000e18); // adds exactly 570
        assertEq(dep.totalLIQMinted(), 2 * step);
        assertEq(dep.halvings(), 2);
        bool seen;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == HalvingReached.selector) seen = true;
        }
        assertTrue(seen);
    }

    /// Review I-4 (mutant N9): a deposit that crosses no boundary emits no HalvingReached.
    function test_noHalvingEventWithoutCrossing() public {
        vm.recordLogs();
        _depositAero(alice, 1000e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != HalvingReached.selector, "no halving event");
        }
        assertEq(dep.halvings(), 1);
    }

    /// If the predecessor (V5) mints again, its counter moves and this contract follows: one schedule.
    function test_predecessorCounterIsReadLive() public {
        _depositAero(alice, 1000e18);
        assertEq(dep.totalLIQMinted(), V5_COUNTER + 570e18);
        legacy.setCounter(10_000_000e18);
        assertEq(dep.totalLIQMinted(), 10_000_000e18 + 570e18);
        assertEq(dep.getCurrentEmissionRate(), 25e16);
        _depositAero(bob, 1000e18);
        assertEq(liq.balanceOf(bob), 237.5e18);
    }

    function test_capSplit_matchesV5() public {
        // 600 LIQ of room: the user's cap is floor(600 * 10000 / 12000) = 500 > 475, so nothing is capped.
        _setLiqSupply(LIQ_CAP - 600e18);
        _depositAero(alice, 1000e18);
        assertEq(liq.balanceOf(alice), 475e18);
        // 300 LIQ of room: the user is capped at 250 and the treasury gets 50, which fills the cap exactly.
        _setLiqSupply(LIQ_CAP - 300e18);
        uint256 counter = dep.totalLIQMinted();
        V5Reference.Out memory r = V5Reference.deposit(1000e18, counter, liq.totalSupply(), LIQ_CAP);
        assertEq(r.liqToUser, 250e18);
        assertEq(r.liqToTreasury, 50e18);
        _depositAero(bob, 1000e18);
        assertEq(liq.balanceOf(bob), 250e18);
        assertEq(dep.totalLIQMinted(), r.newCounter);
        assertEq(liq.totalSupply(), LIQ_CAP);
        // iAERO is unaffected by the LIQ cap.
        assertEq(iaero.balanceOf(bob), 950e18);
    }

    function test_capReached_revertsLikeV5() public {
        _setLiqSupply(LIQ_CAP);
        _fundAero(alice, 1000e18);
        vm.prank(alice);
        vm.expectRevert(AeroStakeDeposit.LiqCapReached.selector);
        dep.depositAero(1000e18, 0);
        vm.expectRevert(AeroStakeDeposit.LiqCapReached.selector);
        dep.previewDeposit(1000e18);
        // One wei of room: the user's share rounds to 0, nothing is minted, the deposit still succeeds (V5 returns).
        _setLiqSupply(LIQ_CAP - 1);
        vm.prank(alice);
        dep.depositAero(1000e18, 0);
        assertEq(liq.balanceOf(alice), 0);
        assertEq(iaero.balanceOf(alice), 950e18);
    }

    function test_noLiqWhenRateIsZero_capIgnoredLikeV5() public {
        // At 60+ halvings the rate is 0; V5 skips the LIQ step entirely, so a full cap does not block the deposit.
        legacy.setCounter(60 * 5_000_000e18);
        _setLiqSupply(LIQ_CAP);
        _depositAero(alice, 1000e18);
        assertEq(iaero.balanceOf(alice), 950e18);
        assertEq(liq.balanceOf(alice), 0);
        assertEq(dep.liqMinted(), 0);
    }

    function test_previewMatchesDeposit() public {
        (uint256 iu, uint256 it, uint256 lu, uint256 lt) = dep.previewDeposit(1234.5678e18);
        _depositAero(alice, 1234.5678e18);
        assertEq(iaero.balanceOf(alice), iu);
        assertEq(iaero.balanceOf(treasury), it);
        assertEq(liq.balanceOf(alice), lu);
        assertEq(liq.balanceOf(treasury), lt);
    }

    /// Differential: for any counter, LIQ supply and amount, a deposit here mints exactly what V5 would have minted at
    /// the same counter, and moves the counter by the same amount (or reverts where V5 reverts).
    function testFuzz_differential_vsV5(uint256 counter, uint256 supply, uint256 amount, bool viaStake) public {
        counter = bound(counter, 0, 120 * 5_000_000e18);
        supply = bound(supply, liq.totalSupply(), LIQ_CAP);
        // A stake must hold at least MIN_STAKE_DEPOSIT (owner ruling 31 Oct); AERO deposits keep 1 AERO.
        amount = bound(amount, viaStake ? 5_000e18 : 1e18, 10_000_000e18);
        legacy.setCounter(counter);
        _setLiqSupply(supply);
        V5Reference.Out memory r = V5Reference.deposit(amount, counter, supply, LIQ_CAP);

        uint256 id;
        if (viaStake) {
            id = _stake(alice, uint128(amount), 0, true);
        } else {
            _fundAero(alice, amount);
        }
        vm.prank(alice);
        if (r.reverts) {
            vm.expectRevert(AeroStakeDeposit.LiqCapReached.selector);
            if (viaStake) dep.depositStake(id, 0);
            else dep.depositAero(amount, 0);
            return;
        }
        if (viaStake) dep.depositStake(id, 0);
        else dep.depositAero(amount, 0);
        assertEq(iaero.balanceOf(alice), r.iAeroToUser, "iAERO user");
        assertEq(iaero.balanceOf(treasury), r.iAeroToTreasury, "iAERO treasury");
        assertEq(liq.balanceOf(alice), r.liqToUser, "LIQ user");
        assertEq(liq.balanceOf(treasury), r.liqToTreasury, "LIQ treasury");
        assertEq(dep.totalLIQMinted(), r.newCounter, "counter");
        assertLe(liq.totalSupply(), LIQ_CAP);
    }

    /// The same, over a sequence of deposits that walks the counter across several halvings.
    function testFuzz_differential_sequence(uint256 seed) public {
        uint256 counter = bound(seed, 9_000_000e18, 10_000_000e18);
        legacy.setCounter(counter);
        address[2] memory users = [alice, bob];
        for (uint256 i; i < 12; ++i) {
            uint256 amount = bound(uint256(keccak256(abi.encode(seed, i))), 1e18, 10_000_000e18);
            address u = users[i % 2];
            uint256 liqBefore = liq.balanceOf(u);
            uint256 tBefore = liq.balanceOf(treasury);
            V5Reference.Out memory r = V5Reference.deposit(amount, dep.totalLIQMinted(), liq.totalSupply(), LIQ_CAP);
            if (r.reverts) break;
            _depositAero(u, amount);
            assertEq(liq.balanceOf(u) - liqBefore, r.liqToUser);
            assertEq(liq.balanceOf(treasury) - tBefore, r.liqToTreasury);
            assertEq(dep.totalLIQMinted(), r.newCounter);
        }
    }
}

