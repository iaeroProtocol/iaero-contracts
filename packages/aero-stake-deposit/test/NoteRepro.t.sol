// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {AeroStakeDeposit} from "../src/AeroStakeDeposit.sol";
import {DepositTestBase} from "./DepositTestBase.sol";

/// Pass 2 P2-L1, kept as a regression (the reviewer's repro): the facts the website note's flow rests on
/// (handoff-v2-website-note.md, "The page must refuse..."; the table's howToUse item 10). An acceptable stake that is
/// not approved yet reports exactly code 20; small stakes report 14 or 15 (not 28) when they are tiny or expired.
contract NoteReproTest is DepositTestBase {
    /// A stake that v2 accepts once approved: before the approval, checkStake returns exactly code 20. A page that
    /// "disables both Approve and Deposit" whenever any issue comes back can never deposit it.
    function test_note_unapprovedGoodStakeReportsOnlyCode20() public {
        aero.mint(alice, 5_000e18);
        vm.startPrank(alice);
        aero.approve(address(ve), 5_000e18);
        uint256 id = ve.createStake(5_000e18, 0, true);
        vm.stopPrank();
        AeroStakeDeposit.Issue[] memory list = dep.checkStake(id, alice);
        assertEq(list.length, 1);
        assertEq(uint256(list[0].reason), uint256(AeroStakeDeposit.Reason.StakeNotApproved));
        vm.prank(alice);
        ve.approve(address(dep), id);
        assertEq(dep.checkStake(id, alice).length, 0, "accepted once approved");
    }

    /// Step 4 (grey out every stake under MIN_STAKE_DEPOSIT with code 28's text): an expired 100 AERO stake is code 15,
    /// and a 0.5 AERO stake is code 14, not 28.
    function test_note_smallStakesThatAreNotCode28() public {
        aero.mint(alice, 101e18);
        vm.startPrank(alice);
        aero.approve(address(ve), 101e18);
        uint256 expired = ve.createStake(100e18, 1, false);
        uint256 tiny = ve.createStake(0.5e18, 0, true);
        ve.approve(address(dep), expired);
        ve.approve(address(dep), tiny);
        vm.stopPrank();
        vm.warp(ve.staked(expired).end + 1);
        assertEq(uint256(dep.checkStake(expired, alice)[0].reason), uint256(AeroStakeDeposit.Reason.StakeHasExpired));
        assertEq(uint256(dep.checkStake(tiny, alice)[0].reason), uint256(AeroStakeDeposit.Reason.StakeTooSmall));
    }

    /// The note's Deposit AERO rule (author, with P2-L1): a funded wallet that has not approved yet reports exactly
    /// code 8, and nothing once it approves.
    function test_note_unapprovedAeroReportsOnlyCode8() public {
        aero.mint(alice, 1e18);
        AeroStakeDeposit.Issue[] memory list = dep.checkAeroDeposit(alice, 1e18);
        assertEq(list.length, 1);
        assertEq(uint256(list[0].reason), uint256(AeroStakeDeposit.Reason.AeroAllowanceTooLow));
        vm.prank(alice);
        aero.approve(address(dep), 1e18);
        assertEq(dep.checkAeroDeposit(alice, 1e18).length, 0, "accepted once approved");
    }
}
