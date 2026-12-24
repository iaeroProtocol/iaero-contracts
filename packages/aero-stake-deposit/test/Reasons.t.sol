// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DepositTestBase} from "./DepositTestBase.sol";
import {Vm} from "forge-std/Vm.sol";
import {ReasonsTable} from "./ReasonsTable.sol";
import {AeroStakeDeposit} from "../src/AeroStakeDeposit.sol";
import {AeroStakeVault} from "./vendor/vault/AeroStakeVault.sol";
import {MockMintable, MockVotingEscrow, Dummy, SafeStandIn} from "./mocks/Mocks.sol";

/// Every way a deposit can be refused. Each case asserts: the exact custom error and its parameters on the deposit,
/// the exact Issue (`checkStake` / `checkAeroDeposit`), and the reasons table entry (code, error signature, selector)
/// with the exact instruction text a front end shows, plus every step, wait and technical line rendering completely.
contract ReasonsTest is DepositTestBase, ReasonsTable {
    using {_s} for uint256;

    function setUp() public override {
        super.setUp();
        _loadTable();
    }

    function _first(AeroStakeDeposit.Issue[] memory list) internal pure returns (AeroStakeDeposit.Issue memory) {
        require(list.length > 0, "no issue");
        return list[0];
    }

    /*//////////////////////////////////////////////////////////////
                         THE TABLE ITSELF
    //////////////////////////////////////////////////////////////*/

    /// One entry per reason, in code order, same version as the contract; every error selector matches.
    function test_table_completeAndMatchesContract() public view {
        assertEq(vm.parseJsonUint(table, ".reasonsVersion"), dep.REASONS_VERSION());
        assertEq(vm.parseJsonString(table, ".contract"), "AeroStakeDeposit");
        bytes4[28] memory sel = [
            AeroStakeDeposit.DepositsPaused.selector,
            AeroStakeDeposit.DepositsClosed.selector,
            AeroStakeDeposit.DepositContractReplaced.selector,
            AeroStakeDeposit.MintingNotEnabled.selector,
            AeroStakeDeposit.AmountTooSmall.selector,
            AeroStakeDeposit.AmountTooLarge.selector,
            AeroStakeDeposit.AeroBalanceTooLow.selector,
            AeroStakeDeposit.AeroAllowanceTooLow.selector,
            AeroStakeDeposit.StakeNotFound.selector,
            AeroStakeDeposit.StakeAlreadyInVault.selector,
            AeroStakeDeposit.NotStakeOwner.selector,
            AeroStakeDeposit.PrimaryStake.selector,
            AeroStakeDeposit.AlreadyCredited.selector,
            AeroStakeDeposit.StakeTooSmall.selector,
            AeroStakeDeposit.StakeHasExpired.selector,
            AeroStakeDeposit.ExpiredStakeHasVotes.selector,
            AeroStakeDeposit.VoterRecordMismatch.selector,
            AeroStakeDeposit.VotesOnUnreachableChain.selector,
            AeroStakeDeposit.BaseOperatorSet.selector,
            AeroStakeDeposit.StakeNotApproved.selector,
            AeroStakeDeposit.LiqCapReached.selector,
            AeroStakeDeposit.LiqBelowMinimum.selector,
            AeroStakeDeposit.StakeInVaultNotCredited.selector,
            AeroStakeDeposit.StakeSentToDepositContract.selector,
            AeroStakeDeposit.SafeCannotDeposit.selector,
            AeroStakeDeposit.ProtocolStakeBlocked.selector,
            AeroStakeDeposit.StakeIsEmpty.selector,
            AeroStakeDeposit.StakeBelowStakeMinimum.selector
        ];
        assertEq(uint256(type(AeroStakeDeposit.Reason).max), sel.length, "every Reason has a selector here");
        assertEq(_arrayLength(".reasons"), sel.length, "table: one entry per reason");
        for (uint256 k; k < sel.length; ++k) {
            string memory base = string.concat(".reasons[", vm.toString(k), "]");
            assertEq(vm.parseJsonUint(table, string.concat(base, ".code")), k + 1);
            string memory errorSig = vm.parseJsonString(table, string.concat(base, ".error"));
            assertEq(bytes4(keccak256(bytes(errorSig))), sel[k], errorSig);
            assertEq(vm.parseJsonString(table, string.concat(base, ".selector")), vm.toString(abi.encodePacked(sel[k])));
            // The error is named after the reason.
            string memory name = vm.parseJsonString(table, string.concat(base, ".name"));
            assertTrue(vm.indexOf(errorSig, string.concat(name, "(")) == 0, name);
        }
        // Codes only ever get appended: version 2 added 23-25, version 3 added 26-27, version 4 added 28.
        assertEq(_arrayLength(".changes"), 9);
        assertEq(vm.parseJsonUint(table, ".changes[1].version"), 2);
        assertEq(vm.parseJsonUint(table, ".changes[2].version"), 3);
        // Review 3: a wording-only revision within version 3 (codes and fields unchanged).
        assertEq(vm.parseJsonUint(table, ".changes[3].version"), 3);
        assertEq(vm.parseJsonUint(table, ".changes[3].revision"), 2);
        // Review 4: revision 3, and the cache-key guidance for front ends (R4-I4).
        assertEq(vm.parseJsonUint(table, ".changes[4].revision"), 3);
        // Pass 3 I-1: revision 4, code 6's wording (each part between 1 AERO and the maximum).
        assertEq(vm.parseJsonUint(table, ".changes[5].version"), 3);
        assertEq(vm.parseJsonUint(table, ".changes[5].revision"), 4);
        // Outside review ADS-L01/ADS-I01: revision 5, the guide's revert handling and the deposit bounds.
        assertEq(vm.parseJsonUint(table, ".changes[6].version"), 3);
        assertEq(vm.parseJsonUint(table, ".changes[6].revision"), 5);
        // Owner ruling 31 Oct (v2): version 4 appends code 28; the revision count continues (6), never restarts.
        assertEq(vm.parseJsonUint(table, ".changes[7].version"), 4);
        assertEq(vm.parseJsonUint(table, ".changes[7].revision"), 6);
        // Pass 2 P2-L1: revision 7, howToUse item 10 (the approval rule; the code checkStake returns, not the amount).
        assertEq(vm.parseJsonUint(table, ".changes[8].version"), 4);
        assertEq(vm.parseJsonUint(table, ".changes[8].revision"), 7);
        assertEq(vm.parseJsonUint(table, ".reasonsVersion"), 4);
        assertEq(vm.parseJsonUint(table, ".tableRevision"), 7);
        assertEq(
            vm.parseJsonString(table, ".howToUse[9]"),
            "Before calling, check the deposit bounds: depositAero takes at least 1 AERO and at most 10,000,000 AERO; depositStake takes only a stake that holds at least 5,000 AERO (MIN_STAKE_DEPOSIT). For a stake, call checkStake(tokenId, user) before the user signs anything and show the entry for each code it returns: a small stake can be code 28, code 14 if it holds under 1 AERO, or 15, 16 or 27 if it has expired, so never pick the code from the amount. If the only issue is code 20 (StakeNotApproved), enable Approve and keep Deposit disabled until a fresh checkStake returns no issues; for any other issue, disable both (for depositAero, code 8 AeroAllowanceTooLow plays the part of code 20, with checkAeroDeposit). An amount far beyond the maximum (near 2^256) makes checkAeroDeposit and depositAero revert with an arithmetic panic instead of AmountTooLarge."
        );
        assertEq(_arrayLength(".howToUse"), 10);
        assertEq(
            vm.parseJsonString(table, ".howToUse[7]"),
            "After a stake-deposit revert, the front end MUST call checkStake(tokenId, user) again and choose the entry and its variant from that fresh result. If that read fails, show a generic refusal (the decoded code's name only, with no variant, no chain status and no wait time)."
        );
        assertEq(
            vm.parseJsonString(table, ".howToUse[2]"),
            "Cache this file keyed on `tableRevision` (or on the file's hash), not on `REASONS_VERSION` alone: wording corrections raise `tableRevision` while `REASONS_VERSION` stays the same, so a cache keyed only on `REASONS_VERSION` would keep showing old text."
        );
        // The claim-rewards notice for stake deposits (review I-2).
        assertEq(vm.parseJsonString(table, ".notices[0].id"), "claimRewardsFirst");
        assertEq(
            vm.parseJsonString(table, ".notices[0].text"),
            "Before you deposit a stake, claim its rewards in Aero. After the deposit only the iAERO vault can claim them, and they go to iAERO holders instead of you."
        );
        bytes4[15] memory other = [
            AeroStakeDeposit.AeroTransferShort.selector,
            AeroStakeDeposit.HandoffFailed.selector,
            AeroStakeDeposit.StakeMismatch.selector,
            AeroStakeDeposit.Reentrancy.selector,
            AeroStakeDeposit.NotSafe.selector,
            AeroStakeDeposit.StakeNotHere.selector,
            AeroStakeDeposit.CannotBlock.selector,
            AeroStakeDeposit.NotAContract.selector,
            AeroStakeDeposit.TokenTransferFailed.selector,
            AeroStakeDeposit.ZeroAddress.selector,
            AeroStakeDeposit.WrongChain.selector,
            AeroStakeDeposit.WiringMismatch.selector,
            AeroStakeDeposit.ScheduleMismatch.selector,
            AeroStakeDeposit.BadDecimals.selector,
            AeroStakeDeposit.BadMinterRole.selector
        ];
        assertEq(_arrayLength(".otherErrors"), other.length, "table: every other error listed");
        for (uint256 k; k < other.length; ++k) {
            string memory base = string.concat(".otherErrors[", vm.toString(k), "]");
            string memory errorSig = vm.parseJsonString(table, string.concat(base, ".error"));
            assertEq(bytes4(keccak256(bytes(errorSig))), other[k], errorSig);
            assertEq(vm.parseJsonString(table, string.concat(base, ".selector")), vm.toString(abi.encodePacked(other[k])));
        }
    }

    function test_cleanDepositsHaveNoIssues() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        assertEq(_issues(id, alice).length, 0);
        _fundAero(bob, 1000e18);
        assertEq(dep.checkAeroDeposit(bob, 1000e18).length, 0);
    }

    /*//////////////////////////////////////////////////////////////
                           GLOBAL (BOTH KINDS)
    //////////////////////////////////////////////////////////////*/

    function test_reason01_DepositsPaused() public {
        uint256 id = _stake(alice, 1000e18, 0, true);
        _fundAero(alice, 10e18);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (true)));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.DepositsPaused, 0);
        _assertIssue(_first(_issues(id, alice)), want);
        _assertIssue(_first(dep.checkAeroDeposit(alice, 10e18)), want);
        vm.startPrank(alice);
        vm.expectRevert(AeroStakeDeposit.DepositsPaused.selector);
        dep.depositStake(id, 0);
        vm.expectRevert(AeroStakeDeposit.DepositsPaused.selector);
        dep.depositAero(10e18, 0);
        vm.stopPrank();
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.DepositsPaused.selector,
            "DepositsPaused()",
            "Deposits are paused by the iAERO team. Nothing was taken from your wallet; try again once deposits reopen."
        );
    }

    function test_reason02_DepositsClosed() public {
        uint256 id = _stake(alice, 1000e18, 0, true);
        _fundAero(alice, 10e18);
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setDepositor, (address(0))));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.DepositsClosed, 0);
        _assertIssue(_first(_issues(id, alice)), want);
        _assertIssue(_first(dep.checkAeroDeposit(alice, 10e18)), want);
        vm.startPrank(alice);
        vm.expectRevert(AeroStakeDeposit.DepositsClosed.selector);
        dep.depositStake(id, 0);
        vm.expectRevert(AeroStakeDeposit.DepositsClosed.selector);
        dep.depositAero(10e18, 0);
        vm.stopPrank();
        assertEq(ve.ownerOf(id), alice);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.DepositsClosed.selector,
            "DepositsClosed()",
            "Deposits are closed: the iAERO vault is not taking stakes from any deposit contract right now. Nothing was taken from your wallet."
        );
    }

    function test_reason03_DepositContractReplaced() public {
        uint256 id = _stake(alice, 1000e18, 0, true);
        _fundAero(alice, 10e18);
        address next = address(new Dummy());
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setDepositor, (next)));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.DepositContractReplaced, 0);
        want.account = next;
        _assertIssue(_first(_issues(id, alice)), want);
        _assertIssue(_first(dep.checkAeroDeposit(alice, 10e18)), want);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.DepositContractReplaced.selector, next));
        dep.depositStake(id, 0);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.DepositContractReplaced.selector, next));
        dep.depositAero(10e18, 0);
        vm.stopPrank();
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.DepositContractReplaced.selector,
            "DepositContractReplaced(address)",
            string.concat(
                "This deposit contract has been replaced: the iAERO vault now takes deposits through ",
                vm.toString(next),
                ". Nothing was taken from your wallet; deposit through the current iAERO app instead."
            )
        );
    }

    function test_reason04_MintingNotEnabled() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        _fundAero(alice, 10e18);
        safe.exec(address(iaero), abi.encodeCall(MockMintable.revokeRole, (MINTER_ROLE, address(dep))));
        safe.exec(address(liq), abi.encodeCall(MockMintable.revokeRole, (MINTER_ROLE, address(dep))));
        AeroStakeDeposit.Issue memory wantI = _issue(AeroStakeDeposit.Reason.MintingNotEnabled, 0);
        wantI.account = address(iaero);
        AeroStakeDeposit.Issue memory wantL = _issue(AeroStakeDeposit.Reason.MintingNotEnabled, 0);
        wantL.account = address(liq);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 2);
        _assertIssue(list[0], wantI);
        _assertIssue(list[1], wantL);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.MintingNotEnabled.selector, address(iaero)));
        dep.depositStake(id, 0);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.MintingNotEnabled.selector, address(iaero)));
        dep.depositAero(10e18, 0);
        vm.stopPrank();
        // Only LIQ missing.
        safe.exec(address(iaero), abi.encodeCall(MockMintable.grantRole, (MINTER_ROLE, address(dep))));
        _assertIssue(_first(dep.checkAeroDeposit(alice, 10e18)), wantL);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.MintingNotEnabled.selector, address(liq)));
        dep.depositAero(10e18, 0);
        _assertEntry(
            wantL,
            alice,
            AeroStakeDeposit.MintingNotEnabled.selector,
            "MintingNotEnabled(address)",
            string.concat(
                "Deposits are not switched on yet: this contract is not yet allowed to mint the token ",
                vm.toString(address(liq)),
                ". Nothing was taken from your wallet; try again once iAERO opens deposits."
            )
        );
    }

    /*//////////////////////////////////////////////////////////////
                              AERO DEPOSITS
    //////////////////////////////////////////////////////////////*/

    function test_reason05_AmountTooSmall() public {
        uint256 amount = 1e18 - 1;
        _fundAero(alice, amount);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.AmountTooSmall, 0);
        want.amount = amount;
        want.limit = 1e18;
        AeroStakeDeposit.Issue[] memory list = dep.checkAeroDeposit(alice, amount);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.AmountTooSmall.selector, amount, uint256(1e18)));
        dep.depositAero(amount, 0);
        // Zero too.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.AmountTooSmall.selector, 0, uint256(1e18)));
        dep.depositAero(0, 0);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.AmountTooSmall.selector,
            "AmountTooSmall(uint256,uint256)",
            "You tried to deposit 0.999999999999999999 AERO; the minimum is 1 AERO. Deposit at least 1 AERO."
        );
    }

    function test_reason06_AmountTooLarge() public {
        uint256 amount = 10_000_000e18 + 1;
        _fundAero(alice, amount);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.AmountTooLarge, 0);
        want.amount = amount;
        want.limit = 10_000_000e18;
        AeroStakeDeposit.Issue[] memory list = dep.checkAeroDeposit(alice, amount);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(AeroStakeDeposit.AmountTooLarge.selector, amount, uint256(10_000_000e18))
        );
        dep.depositAero(amount, 0);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.AmountTooLarge.selector,
            "AmountTooLarge(uint256,uint256)",
            "You tried to deposit 10000000.000000000000000001 AERO; one deposit can be at most 10000000 AERO. Split it into several deposits, each between 1 and 10000000 AERO."
        );
    }

    function test_reason07_AeroBalanceTooLow() public {
        aero.mint(alice, 5e18);
        vm.prank(alice);
        aero.approve(address(dep), 10e18);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.AeroBalanceTooLow, 0);
        want.amount = 10e18;
        want.limit = 5e18;
        AeroStakeDeposit.Issue[] memory list = dep.checkAeroDeposit(alice, 10e18);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.AeroBalanceTooLow.selector, 10e18, 5e18));
        dep.depositAero(10e18, 0);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.AeroBalanceTooLow.selector,
            "AeroBalanceTooLow(uint256,uint256)",
            "This wallet holds 5 AERO but the deposit needs 10 AERO. Deposit at most 5 AERO, or add AERO to this wallet first."
        );
    }

    function test_reason08_AeroAllowanceTooLow() public {
        aero.mint(alice, 10e18);
        vm.prank(alice);
        aero.approve(address(dep), 3e18);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.AeroAllowanceTooLow, 0);
        want.amount = 10e18;
        want.limit = 3e18;
        want.account = address(dep);
        AeroStakeDeposit.Issue[] memory list = dep.checkAeroDeposit(alice, 10e18);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(AeroStakeDeposit.AeroAllowanceTooLow.selector, 10e18, 3e18, address(dep))
        );
        dep.depositAero(10e18, 0);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.AeroAllowanceTooLow.selector,
            "AeroAllowanceTooLow(uint256,uint256,address)",
            string.concat(
                "Approve the iAERO deposit contract ",
                vm.toString(address(dep)),
                " to spend 10 AERO (it may spend 3 AERO now), then deposit again."
            )
        );
        // Following the instruction fixes it.
        vm.prank(alice);
        aero.approve(address(dep), 10e18);
        assertEq(dep.checkAeroDeposit(alice, 10e18).length, 0);
    }

    /*//////////////////////////////////////////////////////////////
                              STAKE DEPOSITS
    //////////////////////////////////////////////////////////////*/

    function test_reason09_StakeNotFound() public {
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeNotFound, 424_242);
        AeroStakeDeposit.Issue[] memory list = _issues(424_242, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeNotFound.selector, 424_242));
        _depositStake(alice, 424_242);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeNotFound.selector,
            "StakeNotFound(uint256)",
            "Stake #424242 does not exist in Aero. Check the stake number in the Aero app and try again."
        );
    }

    function test_reason10_StakeAlreadyInVault() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        _depositStake(alice, id);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeAlreadyInVault, id);
        want.account = address(vault);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeAlreadyInVault.selector, id, address(vault)));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeAlreadyInVault.selector,
            "StakeAlreadyInVault(uint256,address)",
            string.concat(
                "Stake #",
                id._s(),
                " is already in the iAERO vault (",
                vm.toString(address(vault)),
                ") and was deposited through iAERO, so its iAERO was minted when it was deposited. There is nothing to do."
            )
        );
    }

    function test_reason11_NotStakeOwner() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.NotStakeOwner, id);
        want.account = alice;
        AeroStakeDeposit.Issue[] memory list = _issues(id, bob);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotStakeOwner.selector, id, alice, bob));
        _depositStake(bob, id);
        // Even with alice's approval-for-all, bob cannot deposit alice's stake.
        vm.prank(alice);
        ve.setApprovalForAll(bob, true);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotStakeOwner.selector, id, alice, bob));
        _depositStake(bob, id);
        _assertEntry(
            want,
            bob,
            AeroStakeDeposit.NotStakeOwner.selector,
            "NotStakeOwner(uint256,address,address)",
            string.concat(
                "Stake #",
                id._s(),
                " belongs to ",
                vm.toString(alice),
                ", not to the wallet you are using (",
                vm.toString(bob),
                "). Connect ",
                vm.toString(alice),
                " and deposit from it."
            )
        );
    }

    function test_reason12_PrimaryStake() public {
        // #1584 while the Safe holds it (today, or in a rescue round trip) cannot be credited. Checked for anyone.
        ve.mintStake(address(safe), PRIMARY, 4_853_405e18, 0, true);
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.approve, (address(dep), PRIMARY)));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.PrimaryStake, PRIMARY);
        AeroStakeDeposit.Issue[] memory list = _issues(PRIMARY, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        // The Safe itself is refused first, as SafeCannotDeposit; PrimaryStake follows.
        list = _issues(PRIMARY, address(safe));
        assertEq(list.length, 2);
        assertEq(uint256(list[0].reason), uint256(AeroStakeDeposit.Reason.SafeCannotDeposit));
        _assertIssue(list[1], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.SafeCannotDeposit.selector, address(safe)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.depositStake, (PRIMARY, 0)));
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.PrimaryStake.selector,
            "PrimaryStake(uint256)",
            "Stake #1584 is the iAERO protocol's own stake and cannot be deposited."
        );
    }

    function test_reason13_AlreadyCredited() public {
        uint256 id = _stake(alice, 5_000e18, 0, true);
        _depositStake(alice, id);
        // The Safe rescues it and hands it back to alice: it cannot be paid for again, by the Safe or by alice.
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.rescueNFT, (id)));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.approve, (address(dep), id)));
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.SafeCannotDeposit.selector, address(safe)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.depositStake, (id, 0)));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.transferFrom, (address(safe), alice, id)));
        vm.prank(alice);
        ve.approve(address(dep), id);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.AlreadyCredited, id);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.AlreadyCredited.selector, id));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.AlreadyCredited.selector,
            "AlreadyCredited(uint256)",
            string.concat("Stake #", id._s(), " has already been exchanged for iAERO once and cannot be paid for again.")
        );
    }

    function test_reason14_StakeTooSmall() public {
        uint256 id = _stake(alice, 0.5e18, 0, true);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeTooSmall, id);
        want.amount = 0.5e18;
        want.limit = 1e18;
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeTooSmall.selector, id, 0.5e18, uint256(1e18)));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeTooSmall.selector,
            "StakeTooSmall(uint256,uint256,uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " holds 0.5 AERO, under the 1 AERO minimum, and only stakes of at least 5,000 AERO can be deposited. Add AERO to the stake in Aero until it holds at least 5,000 AERO, then deposit again, or deposit AERO directly instead."
            )
        );
    }

    function test_reason15_StakeHasExpired() public {
        uint256 id = _stake(alice, 500e18, 1, false);
        uint48 end = ve.staked(id).end;
        assertEq(end, 1_793_232_000);
        vm.warp(end);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeHasExpired, id);
        want.amount = 500e18;
        want.time = end;
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeHasExpired.selector, id, 500e18, uint256(end)));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeHasExpired.selector,
            "StakeHasExpired(uint256,uint256,uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " expired on 2026-10-29 00:00 UTC. An expired stake cannot be made permanent, so it cannot be deposited. Withdraw its 500 AERO in Aero, then deposit at least 1 AERO here (add more if the stake held less)."
            )
        );
    }

    function test_reason16_ExpiredStakeHasVotes() public {
        uint256 id = _stake(alice, 1000e18, 1, false);
        uint48 end = ve.staked(id).end;
        voter.book(id, BASE, 600e18);
        voter.book(id, ETH, 300e18); // 100 left on CHAIN0
        leaf.setLastAllocated(id, end - 3600); // voted on Base an hour before it expired
        vm.warp(end);
        uint256 readyAt = uint256(end) - 3600 + 169_200;

        AeroStakeDeposit.Issue memory wantBase = _issue(AeroStakeDeposit.Reason.ExpiredStakeHasVotes, id);
        wantBase.chainId = BASE;
        wantBase.amount = 600e18;
        wantBase.time = end;
        wantBase.readyAt = readyAt;
        wantBase.chainStatus = 1;
        AeroStakeDeposit.Issue memory wantEth = _issue(AeroStakeDeposit.Reason.ExpiredStakeHasVotes, id);
        wantEth.chainId = ETH;
        wantEth.amount = 300e18;
        wantEth.time = end;
        wantEth.chainStatus = 1;
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 2, "one issue per chain with votes");
        _assertIssue(list[0], wantBase);
        _assertIssue(list[1], wantEth);
        vm.expectRevert(
            abi.encodeWithSelector(
                AeroStakeDeposit.ExpiredStakeHasVotes.selector, id, BASE, 600e18, uint256(end), readyAt
            )
        );
        _depositStake(alice, id);
        _assertEntry(
            wantBase,
            alice,
            AeroStakeDeposit.ExpiredStakeHasVotes.selector,
            "ExpiredStakeHasVotes(uint256,uint256,uint256,uint256,uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " expired on 2026-10-29 00:00 UTC and still has 600 AERO of votes on Base. Remove those votes, withdraw the stake in Aero, then deposit the AERO here."
            )
        );
        assertEq(
            _render(_entryString(wantBase.reason, "wait"), wantBase, alice),
            "On Base: until the vote cooldown ends (2026-10-30 22:00 UTC). Elsewhere: until that chain's vote cooldown since your last vote there has passed, then one cross-chain round trip (usually minutes)."
        );
        assertEq(
            _instruction(wantEth, alice),
            string.concat(
                "Stake #",
                id._s(),
                " expired on 2026-10-29 00:00 UTC and still has 300 AERO of votes on Ethereum. Remove those votes, withdraw the stake in Aero, then deposit the AERO here."
            )
        );
        // Past the cooldown, Base reports "now".
        vm.warp(readyAt);
        assertEq(_issues(id, alice)[0].readyAt, 0);
    }

    function test_reason17_VoterRecordMismatch() public {
        uint256 id = _stake(alice, 5_000e18, 0, true);
        voter.setCommitted(id, 4_999e18);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.VoterRecordMismatch, id);
        want.amount = 5_000e18;
        want.limit = 4_999e18;
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.VoterRecordMismatch.selector, id, 5_000e18, 4_999e18));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.VoterRecordMismatch.selector,
            "VoterRecordMismatch(uint256,uint256,uint256)",
            string.concat(
                "Aero's voting record for stake #",
                id._s(),
                " (4999 AERO) does not match the stake (5000 AERO). Add some AERO to the stake in Aero so Aero books it again, then deposit again."
            )
        );
    }

    function test_reason18_VotesOnUnreachableChain() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, BASE, 400e18); // reachable: fine
        voter.book(id, OP, 400e18); // closed in the vault
        voter.book(id, UNCONFIGURED, 100e18); // allowed but no gas floor
        AeroStakeDeposit.Issue memory wantOp = _issue(AeroStakeDeposit.Reason.VotesOnUnreachableChain, id);
        wantOp.chainId = OP;
        wantOp.amount = 400e18;
        wantOp.chainStatus = 1;
        AeroStakeDeposit.Issue memory wantU = _issue(AeroStakeDeposit.Reason.VotesOnUnreachableChain, id);
        wantU.chainId = UNCONFIGURED;
        wantU.amount = 100e18;
        wantU.chainStatus = 1;
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 2, "one issue per unreachable chain");
        _assertIssue(list[0], wantOp);
        _assertIssue(list[1], wantU);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.VotesOnUnreachableChain.selector, id, OP, 400e18));
        _depositStake(alice, id);
        _assertEntry(
            wantOp,
            alice,
            AeroStakeDeposit.VotesOnUnreachableChain.selector,
            "VotesOnUnreachableChain(uint256,uint256,uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " has 400 AERO of votes on OP Mainnet, a chain where the iAERO vault cannot manage votes. Remove all of the stake's votes on OP Mainnet, wait for the AERO to return to Base, then deposit again."
            )
        );
        assertEq(
            _instruction(wantU, alice),
            string.concat(
                "Stake #",
                id._s(),
                " has 100 AERO of votes on chain 999, a chain where the iAERO vault cannot manage votes. Remove all of the stake's votes on chain 999, wait for the AERO to return to Base, then deposit again."
            )
        );
    }

    function test_reason19_BaseOperatorSet() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        address op = makeAddr("op");
        leaf.setOperator(id, op);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.BaseOperatorSet, id);
        want.account = op;
        want.chainStatus = 1;
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.BaseOperatorSet.selector, id, op));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.BaseOperatorSet.selector,
            "BaseOperatorSet(uint256,address)",
            string.concat(
                "Stake #",
                id._s(),
                " has an operator on Base (",
                vm.toString(op),
                ") that could claim its rewards after you deposit. Remove the operator, then deposit again."
            )
        );
    }

    function test_reason20_StakeNotApproved() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        vm.prank(alice);
        ve.approve(bob, id);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeNotApproved, id);
        want.account = address(dep);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeNotApproved.selector, id, address(dep)));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeNotApproved.selector,
            "StakeNotApproved(uint256,address)",
            string.concat(
                "Approve the iAERO deposit contract ",
                vm.toString(address(dep)),
                " for stake #",
                id._s(),
                ", then deposit again."
            )
        );
    }

    /*//////////////////////////////////////////////////////////////
                                   LIQ
    //////////////////////////////////////////////////////////////*/

    function test_reason21_LiqCapReached() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        _fundAero(alice, 1000e18);
        _setLiqSupply(LIQ_CAP);
        AeroStakeDeposit.Issue memory wantStake = _issue(AeroStakeDeposit.Reason.LiqCapReached, id);
        AeroStakeDeposit.Issue memory wantAero = _issue(AeroStakeDeposit.Reason.LiqCapReached, 0);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], wantStake);
        _assertIssue(_first(dep.checkAeroDeposit(alice, 1000e18)), wantAero);
        vm.startPrank(alice);
        vm.expectRevert(AeroStakeDeposit.LiqCapReached.selector);
        dep.depositStake(id, 0);
        vm.expectRevert(AeroStakeDeposit.LiqCapReached.selector);
        dep.depositAero(1000e18, 0);
        vm.stopPrank();
        _assertEntry(
            wantAero,
            alice,
            AeroStakeDeposit.LiqCapReached.selector,
            "LiqCapReached()",
            "LIQ has reached its 100,000,000 maximum supply, so under iAERO's LIQ rules this deposit cannot be accepted. Nothing was taken from your wallet."
        );
    }

    function test_reason22_LiqBelowMinimum() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        _fundAero(alice, 1000e18);
        // Only known at execution: the checks do not take a minimum.
        assertEq(_issues(id, alice).length, 0);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.LiqBelowMinimum.selector, 4_750e18, 4_751e18));
        dep.depositStake(id, 4_751e18);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.LiqBelowMinimum.selector, 475e18, 476e18));
        dep.depositAero(1000e18, 476e18);
        vm.stopPrank();
        AeroStakeDeposit.Issue memory i = _issue(AeroStakeDeposit.Reason.LiqBelowMinimum, 0);
        i.amount = 475e18;
        i.limit = 476e18;
        _assertEntry(
            i,
            alice,
            AeroStakeDeposit.LiqBelowMinimum.selector,
            "LiqBelowMinimum(uint256,uint256)",
            "You would receive 475 LIQ, less than the minimum of 476 LIQ you set; the LIQ rate changed before your deposit. Nothing was taken from your wallet."
        );
    }

    /*//////////////////////////////////////////////////////////////
                         SEVERAL ISSUES AT ONCE
    //////////////////////////////////////////////////////////////*/

    /// The check lists everything the user must fix; the deposit reverts with the first.
    function test_everyIssueListedInOrder() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (true)));
        voter.book(id, OP, 1e18);
        leaf.setOperator(id, bob);
        vm.prank(alice);
        ve.approve(address(0), id);
        AeroStakeDeposit.Issue[] memory list = _issues(id, bob);
        assertEq(list.length, 5);
        assertEq(uint256(list[0].reason), uint256(AeroStakeDeposit.Reason.DepositsPaused));
        assertEq(uint256(list[1].reason), uint256(AeroStakeDeposit.Reason.NotStakeOwner));
        assertEq(uint256(list[2].reason), uint256(AeroStakeDeposit.Reason.VotesOnUnreachableChain));
        assertEq(uint256(list[3].reason), uint256(AeroStakeDeposit.Reason.BaseOperatorSet));
        assertEq(uint256(list[4].reason), uint256(AeroStakeDeposit.Reason.StakeNotApproved));
        vm.expectRevert(AeroStakeDeposit.DepositsPaused.selector);
        _depositStake(bob, id);
        // AERO: everything wrong at once.
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setDepositor, (address(0))));
        AeroStakeDeposit.Issue[] memory a = dep.checkAeroDeposit(bob, 0);
        assertEq(a.length, 3); // paused, closed, too small (0 balance and allowance cover 0)
        assertEq(uint256(a[2].reason), uint256(AeroStakeDeposit.Reason.AmountTooSmall));
        a = dep.checkAeroDeposit(bob, 20_000_000e18);
        assertEq(a.length, 5); // paused, closed, too large, balance, allowance
        assertEq(uint256(a[2].reason), uint256(AeroStakeDeposit.Reason.AmountTooLarge));
        assertEq(uint256(a[3].reason), uint256(AeroStakeDeposit.Reason.AeroBalanceTooLow));
        assertEq(uint256(a[4].reason), uint256(AeroStakeDeposit.Reason.AeroAllowanceTooLow));
    }

    /// Review L-1: an expired stake under the minimum is not told to top up (Aero refuses that on an expired stake,
    /// core/VotingEscrow.sol:241). Only the expiry is reported, and its text says to deposit at least 1 AERO.
    function test_expiredDustStake_onlyExpiry() public {
        uint256 id = _stake(alice, 0.5e18, 1, false);
        leaf.setOperator(id, bob);
        uint48 end = ve.staked(id).end;
        vm.warp(uint256(end) + 1);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeHasExpired, id);
        want.amount = 0.5e18;
        want.time = end;
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeHasExpired.selector, id, 0.5e18, uint256(end)));
        _depositStake(alice, id);
        assertEq(
            _instruction(want, alice),
            string.concat(
                "Stake #",
                id._s(),
                " expired on 2026-10-29 00:00 UTC. An expired stake cannot be made permanent, so it cannot be deposited. Withdraw its 0.5 AERO in Aero, then deposit at least 1 AERO here (add more if the stake held less)."
            )
        );
        // A live stake under the minimum still gets StakeTooSmall.
        uint256 live = _stake(alice, 0.5e18, 0, true);
        assertEq(uint256(_issues(live, alice)[0].reason), uint256(AeroStakeDeposit.Reason.StakeTooSmall));
    }

    /*//////////////////////////////////////////////////////////////
                    APPENDED IN VERSION 2 (REVIEW 1)
    //////////////////////////////////////////////////////////////*/

    /// Review L-2: a stake in the vault that this contract never paid for (a plain transfer to the vault).
    function test_reason23_StakeInVaultNotCredited_plainTransfer() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        vm.prank(alice);
        ve.transferFrom(alice, address(vault), id);
        assertFalse(vault.isHeld(id));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeInVaultNotCredited, id);
        want.account = address(vault);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeInVaultNotCredited.selector, id, address(vault)));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeInVaultNotCredited.selector,
            "StakeInVaultNotCredited(uint256,address)",
            string.concat(
                "Stake #",
                id._s(),
                " is in the iAERO vault (",
                vm.toString(address(vault)),
                "), but this deposit contract did not mint iAERO for it. It may be a protocol stake, or a stake sent to the vault directly or swept in after being sent to the deposit contract by mistake. If you sent it, contact the iAERO team: once the protocol Safe has checked how it arrived, it can take it out of the vault and return it to you, and you can then deposit it here."
            )
        );
        // The fix: the Safe rescues it and returns it; alice deposits it.
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.rescueNFT, (id)));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.transferFrom, (address(safe), alice, id)));
        vm.prank(alice);
        ve.approve(address(dep), id);
        _depositStake(alice, id);
        assertTrue(dep.credited(id));
        assertEq(iaero.balanceOf(alice), 9_500e18);
    }

    /// Review L-3 then L-2: a stake sent to this contract by mistake, before and after the Safe sweeps it.
    function test_reason24_StakeSentToDepositContract_thenSwept() public {
        uint256 id = _stake(alice, 1000e18, 0, true);
        vm.prank(alice);
        ve.transferFrom(alice, address(dep), id);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeSentToDepositContract, id);
        want.account = address(dep);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeSentToDepositContract.selector, id));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeSentToDepositContract.selector,
            "StakeSentToDepositContract(uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " was sent to the iAERO deposit contract (",
                vm.toString(address(dep)),
                ") with a plain transfer instead of a deposit, so no iAERO was minted. Contact the iAERO team: the protocol Safe moves it into the iAERO vault and can return it to you from there, and you can then deposit it the normal way."
            )
        );
        // Swept into the vault: now held, still not credited, so code 23 (not "nothing to do").
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.sweepStake, (id)));
        assertTrue(vault.isHeld(id));
        AeroStakeDeposit.Issue memory after_ = _issue(AeroStakeDeposit.Reason.StakeInVaultNotCredited, id);
        after_.account = address(vault);
        _assertIssue(_first(_issues(id, alice)), after_);
    }

    /// Review L-4: the vault's Safe (read live) cannot deposit, either kind; a protocol stake it rescued cannot be
    /// paid for through this contract.
    function test_reason25_SafeCannotDeposit() public {
        // A protocol stake the Safe put into the vault directly, then rescued.
        ve.mintStake(address(safe), 7000, 10_000e18, 0, true);
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.safeTransferFrom, (address(safe), address(vault), 7000)));
        assertTrue(vault.isHeld(7000));
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.rescueNFT, (7000)));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.approve, (address(dep), 7000)));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.SafeCannotDeposit, 0);
        want.account = address(safe);
        AeroStakeDeposit.Issue[] memory list = _issues(7000, address(safe));
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.SafeCannotDeposit.selector, address(safe)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.depositStake, (7000, 0)));
        // AERO too.
        aero.mint(address(safe), 10e18);
        safe.exec(address(aero), abi.encodeCall(aero.approve, (address(dep), 10e18)));
        _assertIssue(_first(dep.checkAeroDeposit(address(safe), 10e18)), want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.SafeCannotDeposit.selector, address(safe)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.depositAero, (10e18, 0)));
        assertEq(iaero.totalSupply(), 0);
        _assertEntry(
            want,
            address(safe),
            AeroStakeDeposit.SafeCannotDeposit.selector,
            "SafeCannotDeposit(address)",
            string.concat(
                "The protocol Safe (",
                vm.toString(address(safe)),
                ") cannot use the deposit contract. Protocol stakes already back iAERO: send them into the vault directly with VotingEscrow.safeTransferFrom(Safe, vault, tokenId), and never exchange them for iAERO here."
            )
        );
        // Read live: after a Safe handover the new Safe is refused and the old one is an ordinary user.
        SafeStandIn next = new SafeStandIn();
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.proposeSafe, (address(next))));
        next.exec(address(vault), abi.encodeCall(AeroStakeVault.acceptSafe, ()));
        assertEq(dep.checkAeroDeposit(address(safe), 10e18).length, 0);
        assertEq(uint256(_first(dep.checkAeroDeposit(address(next), 10e18)).reason), uint256(AeroStakeDeposit.Reason.SafeCannotDeposit));
    }

    /*//////////////////////////////////////////////////////////////
                  CHAIN STATUS AND BASE VARIANTS (REVIEW I-1)
    //////////////////////////////////////////////////////////////*/

    /*//////////////////////////////////////////////////////////////
                    APPENDED IN VERSION 3 (REVIEW 2)
    //////////////////////////////////////////////////////////////*/

    /// R2-L3: only the vault's Safe can block; blocking mints and moves nothing, is idempotent and cannot be undone.
    function test_blockStakes_onlySafe_blockOnly() public {
        ve.mintStake(address(safe), PRIMARY, 4_853_405e18, 0, true);
        ve.mintStake(address(vault), 7000, 1000e18, 0, true);
        uint256[] memory ids = new uint256[](2);
        ids[0] = PRIMARY;
        ids[1] = 7000;
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotSafe.selector, stranger, address(safe)));
        dep.blockStakes(ids);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotSafe.selector, keeper, address(safe)));
        dep.blockStakes(ids);
        uint256 iSupply = iaero.totalSupply();
        uint256 lSupply = liq.totalSupply();
        uint256 transfers = ve.transferCount();
        vm.recordLogs();
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids))); // again: nothing new
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 events;
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].topics[0] == keccak256("StakeBlocked(uint256)")) ++events;
        }
        assertEq(events, 2, "one event per newly blocked id");
        assertTrue(dep.blocked(PRIMARY) && dep.blocked(7000));
        assertTrue(dep.credited(PRIMARY) && dep.credited(7000), "a later deposit contract sees them as credited");
        assertEq(iaero.totalSupply(), iSupply);
        assertEq(liq.totalSupply(), lSupply);
        assertEq(ve.transferCount(), transfers);
        assertEq(dep.liqMinted(), 0);
    }

    /// R3-L2: only ids the calling Safe or the vault hold can be blocked; a typo, a nonexistent or predicted id, or
    /// anyone else's stake reverts CannotBlock, and one bad id reverts the whole call.
    function test_blockStakes_onlyStakesTheSafeOrVaultHold() public {
        uint256 inSafe = 7100;
        uint256 inVault = 7101;
        ve.mintStake(address(safe), inSafe, 10e18, 0, true);
        ve.mintStake(address(vault), inVault, 10e18, 0, true);
        uint256 users = _stake(alice, 5_000e18, 0, true);
        address signer = makeAddr("signer");
        ve.mintStake(signer, 7150, 10e18, 0, true);
        uint256[] memory one = new uint256[](1);
        // Nonexistent.
        one[0] = 999_999;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.CannotBlock.selector, 999_999, address(0)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (one)));
        // A user's stake, a signer's stake.
        one[0] = users;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.CannotBlock.selector, users, alice));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (one)));
        one[0] = 7150;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.CannotBlock.selector, 7150, signer));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (one)));
        // A bad id in the middle rolls back the whole call.
        uint256[] memory three = new uint256[](3);
        three[0] = inSafe;
        three[1] = users;
        three[2] = inVault;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.CannotBlock.selector, users, alice));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (three)));
        assertFalse(dep.blocked(inSafe) || dep.blocked(inVault) || dep.credited(inSafe));
        // The Safe's and the vault's both pass.
        uint256[] memory two = new uint256[](2);
        two[0] = inSafe;
        two[1] = inVault;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (two)));
        assertTrue(dep.blocked(inSafe) && dep.blocked(inVault));
        // The user's stake is untouched and deposits normally.
        _depositStake(alice, users);
        assertTrue(vault.isHeld(users));
    }

    /// R3-L2 regression (the reviewer's test_r4_mispredictedBlock_strandsHonestStake): a predicted id that a user
    /// minted first cannot be blocked; the user's deposit succeeds.
    function test_blockStakes_predictedIdCannotStrandAUser() public {
        uint256 predicted = ve.tokenId() + 1;
        uint256 honest = _stake(alice, 10_000e18, 0, true);
        assertEq(honest, predicted);
        uint256[] memory ids = new uint256[](1);
        ids[0] = predicted;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.CannotBlock.selector, honest, alice));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        assertFalse(dep.blocked(honest) || dep.credited(honest));
        _depositStake(alice, honest);
        assertEq(iaero.balanceOf(alice), 9_500e18);
    }

    /// R3-I3 (N1): an id already blocked is skipped, not the end of the list.
    function test_blockStakes_skipsAlreadyBlocked() public {
        ve.mintStake(address(safe), 7200, 10e18, 0, true);
        ve.mintStake(address(safe), 7201, 10e18, 0, true);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7200;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        uint256[] memory both = new uint256[](2);
        both[0] = 7200;
        both[1] = 7201;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (both)));
        assertTrue(dep.blocked(7201));
    }

    /// Review 4 (O5): an id blocked earlier that has since left custody is still skipped when repeated, with no
    /// revert, so a later batch that lists it again still blocks the rest.
    function test_blockStakes_repeatedBlockedIdOutOfCustody_isSkipped() public {
        ve.mintStake(address(safe), 7500, 10e18, 0, true);
        ve.mintStake(address(safe), 7501, 10e18, 0, true);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7500;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        address signer = makeAddr("signer");
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.transferFrom, (address(safe), signer, 7500)));
        uint256[] memory both = new uint256[](2);
        both[0] = 7500; // blocked, now with a signer
        both[1] = 7501;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (both)));
        assertTrue(dep.blocked(7500) && dep.blocked(7501));
    }

    /// Review 4 (O12): a stake held by the deposit contract (a stray) cannot be blocked: only the Safe or the vault.
    function test_blockStakes_strayInDepositContract_reverts() public {
        uint256 id = _stake(alice, 10e18, 0, true);
        vm.prank(alice);
        ve.transferFrom(alice, address(dep), id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.CannotBlock.selector, id, address(dep)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
    }

    /// R3-I3 (N5, N6): #1584 blocked still reads PrimaryStake; a blocked id that no longer exists (Aero never burns,
    /// so this only pins the order) reads StakeNotFound.
    function test_code26_ordering() public {
        ve.mintStake(address(safe), PRIMARY, 4_853_405e18, 0, true);
        ve.mintStake(address(safe), 7300, 10e18, 0, true);
        uint256[] memory ids = new uint256[](2);
        ids[0] = PRIMARY;
        ids[1] = 7300;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        assertEq(uint256(_first(_issues(PRIMARY, alice)).reason), uint256(AeroStakeDeposit.Reason.PrimaryStake));
        ve.burnForTest(7300);
        assertEq(uint256(_first(_issues(7300, alice)).reason), uint256(AeroStakeDeposit.Reason.StakeNotFound));
    }

    /// R3-I3 (N3): a zero-amount stake that is permanent, or decaying and still live, is StakeTooSmall (fixed by a
    /// top-up), not StakeIsEmpty (whose revive fix Aero refuses on it).
    function test_zeroAmountLiveStake_isTooSmall() public {
        ve.mintStake(alice, 7400, 0, 0, true);
        ve.mintStake(alice, 7401, 0, uint48(block.timestamp + 52 weeks), false);
        assertEq(uint256(_first(_issues(7400, alice)).reason), uint256(AeroStakeDeposit.Reason.StakeTooSmall));
        assertEq(uint256(_first(_issues(7401, alice)).reason), uint256(AeroStakeDeposit.Reason.StakeTooSmall));
    }

    /// R2-L3: a blocked protocol stake cannot be deposited by a signer it was handed to, nor by an old Safe after a
    /// handover, and in the vault it reads as a protocol stake, not code 23.
    function test_reason26_ProtocolStakeBlocked() public {
        ve.mintStake(address(safe), 7000, 1000e18, 0, true);
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.safeTransferFrom, (address(safe), address(vault), 7000)));
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7000;
        // In the vault, before blocking: code 23; after: 26.
        assertEq(uint256(_first(_issues(7000, alice)).reason), uint256(AeroStakeDeposit.Reason.StakeInVaultNotCredited));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.ProtocolStakeBlocked, 7000);
        _assertIssue(_first(_issues(7000, alice)), want);
        // Rescued and handed to a signer: refused.
        address signer = makeAddr("signer");
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.rescueNFT, (7000)));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.transferFrom, (address(safe), signer, 7000)));
        vm.prank(signer);
        ve.approve(address(dep), 7000);
        AeroStakeDeposit.Issue[] memory list = _issues(7000, signer);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.ProtocolStakeBlocked.selector, 7000));
        _depositStake(signer, 7000);
        // Back to the old Safe, which then hands over to a new Safe: the old Safe is an ordinary user now, still refused.
        vm.prank(signer);
        ve.transferFrom(signer, address(safe), 7000);
        SafeStandIn next = new SafeStandIn();
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.proposeSafe, (address(next))));
        next.exec(address(vault), abi.encodeCall(AeroStakeVault.acceptSafe, ()));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.approve, (address(dep), 7000)));
        list = _issues(7000, address(safe));
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.ProtocolStakeBlocked.selector, 7000));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.depositStake, (7000, 0)));
        assertEq(iaero.totalSupply(), 0);
        _assertEntry(
            want,
            signer,
            AeroStakeDeposit.ProtocolStakeBlocked.selector,
            "ProtocolStakeBlocked(uint256)",
            "Stake #7000 is an iAERO protocol stake: it already backs iAERO, so it cannot be deposited. If this is your own stake, contact the iAERO team."
        );
        // R3-I1 / J3: the Safe-side steps cover the vault, the deposit contract, the Safe and a signer.
        string[] memory steps = vm.parseJsonStringArray(table, _path(want.reason, "steps"));
        assertEq(steps.length, 3);
        assertEq(_render(steps[0], want, signer), "If this is your own stake, contact the iAERO team with the stake number #7000.");
        assertEq(
            _render(steps[1], want, signer),
            "Protocol Safe: protocol stakes belong in the vault. If the vault holds it, there is nothing to do. If the deposit contract holds it, sweep it in with sweepStake(7000). If the Safe holds it, send it in with VotingEscrow.safeTransferFrom(Safe, vault, 7000)."
        );
        assertEq(
            _render(steps[2], want, signer),
            "Protocol Safe: if a signer or anyone else holds it, it has left the protocol's custody and must come back to the Safe first, then go into the vault as above."
        );
        assertEq(_entryString(want.reason, "whoFixes"), "protocol Safe");
    }

    /// R2-L3 / R3-L1, the limit: a VPM split mints a NEW id the contract cannot link to its source. Kept in custody
    /// (minted to the Safe), the new id can be blocked from the receipt; minted to anyone else it has left custody
    /// and cannot be blocked at all (R3-L2), which is why protocol stakes must never leave the Safe or the vault.
    function test_blockStakes_splitFollowsTheIdNotTheValue() public {
        ve.mintStake(address(safe), 7000, 20_000e18, 0, true);
        uint256[] memory ids = new uint256[](1);
        ids[0] = 7000;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        // Split to the Safe: read the new id, block it in a later call; until then SafeCannotDeposit protects it.
        bytes memory ret = safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.split, (7000, 4_000e18, address(safe))));
        uint256 kept = abi.decode(ret, (uint256));
        assertEq(uint256(_first(_issues(kept, address(safe))).reason), uint256(AeroStakeDeposit.Reason.SafeCannotDeposit));
        ids[0] = kept;
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        assertTrue(dep.blocked(kept));
        // Split to a signer: out of custody, cannot be blocked, and would be accepted.
        address signer = makeAddr("signer");
        ret = safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.split, (7000, 5_000e18, signer)));
        uint256 escaped = abi.decode(ret, (uint256));
        ids[0] = escaped;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.CannotBlock.selector, escaped, signer));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        vm.prank(signer);
        ve.approve(address(dep), escaped);
        assertEq(_issues(escaped, signer).length, 0);
    }

    /// R2-I1: a withdrawn (empty) stake gets its own code; reviving it is the fix.
    function test_reason27_StakeIsEmpty() public {
        uint256 id = 8000;
        ve.mintStake(alice, id, 0, 0, false); // what `withdraw` leaves: amount 0, end 0, not permanent
        vm.prank(alice);
        ve.approve(address(dep), id);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeIsEmpty, id);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeIsEmpty.selector, id));
        _depositStake(alice, id);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeIsEmpty.selector,
            "StakeIsEmpty(uint256)",
            "Stake #8000 holds no AERO and its staking period has ended, so there is nothing to deposit. Put at least 5,000 AERO back into it as a permanent stake in Aero and deposit it again, or deposit AERO directly instead (at least 1 AERO)."
        );
        // J1: the exact call revives as permanent (`true`); Aero refuses a decaying revive with 0 weeks.
        string[] memory tech = vm.parseJsonStringArray(table, _path(want.reason, "technical"));
        assertEq(
            _render(tech[0], want, alice),
            "AERO.approve(VotingEscrow, value), then VotingEscrow.reviveStake(8000, value, 0, true) with value of at least 5000000000000000000000"
        );
        // J4: the user fixes it.
        assertEq(_entryString(want.reason, "whoFixes"), "you");
    }

    /*//////////////////////////////////////////////////////////////
               APPENDED IN VERSION 4 (OWNER RULING 31 OCT, V2)
    //////////////////////////////////////////////////////////////*/

    /// A live stake from 1 AERO up to just under MIN_STAKE_DEPOSIT (5,000 AERO): code 28, with the limit, from the check
    /// and the deposit, and the table's text. Under 1 AERO it stays code 14; the expired paths come first, as before.
    function test_reason28_StakeBelowStakeMinimum() public {
        uint256 id = _stake(alice, 4_999e18, 0, true);
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeBelowStakeMinimum, id);
        want.amount = 4_999e18;
        want.limit = 5_000e18;
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        assertEq(dep.MIN_STAKE_DEPOSIT(), 5_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(AeroStakeDeposit.StakeBelowStakeMinimum.selector, id, 4_999e18, uint256(5_000e18))
        );
        _depositStake(alice, id);
        assertEq(ve.ownerOf(id), alice);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.StakeBelowStakeMinimum.selector,
            "StakeBelowStakeMinimum(uint256,uint256,uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " holds 4999 AERO; stakes of at least 5000 AERO can be deposited. Add AERO to it in Aero, or merge it with another of your stakes, until it holds at least 5000 AERO, then deposit again. Or deposit AERO directly instead."
            )
        );
        string[] memory steps = vm.parseJsonStringArray(table, _path(want.reason, "steps"));
        assertEq(steps.length, 3);
        assertEq(
            _render(steps[0], want, alice),
            string.concat(
                "Either: in Aero, increase stake #",
                id._s(),
                "'s amount so it holds at least 5000 AERO (no fee beyond gas, no waiting), then deposit the stake again."
            )
        );
        assertEq(_entryString(want.reason, "whoFixes"), "you");
        // Listed with the other live-stake issues, in check order: owner first, then the minimum, then the rest.
        leaf.setOperator(id, bob);
        list = _issues(id, bob);
        assertEq(list.length, 3);
        assertEq(uint256(list[0].reason), uint256(AeroStakeDeposit.Reason.NotStakeOwner));
        _assertIssue(list[1], want);
        assertEq(uint256(list[2].reason), uint256(AeroStakeDeposit.Reason.BaseOperatorSet));
        // 1 wei under 1 AERO stays code 14 (its limit 1 AERO); an expired stake under 5,000 AERO is code 15, not 28.
        uint256 tiny = _stake(alice, 1e18 - 1, 0, true);
        assertEq(uint256(_first(_issues(tiny, alice)).reason), uint256(AeroStakeDeposit.Reason.StakeTooSmall));
        uint256 old = _stake(alice, 4_999e18, 1, false);
        vm.warp(ve.staked(old).end);
        list = _issues(old, alice);
        assertEq(list.length, 1);
        assertEq(uint256(list[0].reason), uint256(AeroStakeDeposit.Reason.StakeHasExpired));
    }

    /// R2-L1: Base Suspended picks the Base variant (no ETH, gas limit 0) for codes 16 and 18.
    function test_variants_baseSuspended_noEth() public {
        // Code 18: Base closed in the vault and suspended at Aero.
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, BASE, 400e18);
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _limit(BASE, false, 0, 0);
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setChainLimits, (l)));
        voter.setStatus(BASE, 3);
        AeroStakeDeposit.Issue memory i = _first(_issues(id, alice));
        assertEq(uint256(i.reason), uint256(AeroStakeDeposit.Reason.VotesOnUnreachableChain));
        assertEq(i.chainStatus, 3);
        string[] memory tech = vm.parseJsonStringArray(table, string.concat(_chosen(i), ".technical"));
        assertEq(
            _render(tech[0], i, alice),
            string.concat(
                "Voter.emergencyDeallocate(",
                id._s(),
                ", 8453, 0, yourAddress) with no ETH (on Base any ETH reverts NoFeeRequired)"
            )
        );
        assertEq(_chosenString(i, "fee"), "No fee beyond normal gas.");
        _assertEntry(
            i,
            alice,
            AeroStakeDeposit.VotesOnUnreachableChain.selector,
            "VotesOnUnreachableChain(uint256,uint256,uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " has 400 AERO of votes on Base, where the iAERO vault does not manage votes at the moment, and Aero has suspended Base. Normal vote removal does not work there: pull the votes back with Aero's emergency return once Aero governance allows it for this suspension (on Base it is free: send no ETH), then deposit again."
            )
        );
        // Code 16: an expired stake voted on a suspended Base.
        uint256 id2 = _stake(bob, 1000e18, 1, false);
        voter.book(id2, BASE, 300e18);
        vm.warp(ve.staked(id2).end);
        AeroStakeDeposit.Issue memory j = _first(_issues(id2, bob));
        assertEq(uint256(j.reason), uint256(AeroStakeDeposit.Reason.ExpiredStakeHasVotes));
        assertEq(j.chainStatus, 3);
        tech = vm.parseJsonStringArray(table, string.concat(_chosen(j), ".technical"));
        assertEq(
            _render(tech[0], j, bob),
            string.concat(
                "Voter.emergencyDeallocate(",
                id2._s(),
                ", 8453, 0, yourAddress) with no ETH (on Base any ETH reverts NoFeeRequired)"
            )
        );
        // Off Base, Suspended keeps the fee wording.
        voter.setStatus(ETH, 3);
        uint256 id3 = _stake(alice, 10_000e18, 0, true);
        voter.book(id3, ETH, 100e18);
        l[0] = _limit(ETH, false, 1_500_000, 8_000_000);
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setChainLimits, (l)));
        AeroStakeDeposit.Issue memory k = _first(_issues(id3, alice));
        assertEq(k.chainId, ETH);
        assertEq(vm.indexOf(_chosenString(k, "fee"), "Off Base: a cross-chain message fee in ETH"), 0);
    }

    /// R2-L1, cosmetic: code 18's Paused steps no longer say "wait for the AERO to return to Base" (wrong on Base).
    function test_variants_code18Paused_neutralSteps() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, OP, 400e18);
        voter.setStatus(OP, 2);
        AeroStakeDeposit.Issue memory i = _first(_issues(id, alice));
        string[] memory steps = vm.parseJsonStringArray(table, string.concat(_chosen(i), ".steps"));
        assertEq(
            _render(steps[1], i, alice),
            "Then remove all of the stake's votes on OP Mainnet as this check's normal instruction for OP Mainnet says, and deposit again."
        );
    }

    function test_variants_votesOnUnreachableChain_byStatus() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, OP, 400e18);
        string memory sid = id._s();
        voter.setStatus(OP, 2); // Paused
        AeroStakeDeposit.Issue memory i = _first(_issues(id, alice));
        assertEq(i.chainStatus, 2);
        assertEq(
            _instruction(i, alice),
            string.concat(
                "Stake #",
                sid,
                " has 400 AERO of votes on OP Mainnet, a chain where the iAERO vault cannot manage votes, and Aero has paused OP Mainnet. Votes cannot be removed from a paused chain: wait until Aero resumes it, then remove them and deposit again."
            )
        );
        _assertEntry(
            i, alice, AeroStakeDeposit.VotesOnUnreachableChain.selector, "VotesOnUnreachableChain(uint256,uint256,uint256)", _instruction(i, alice)
        );
        voter.setStatus(OP, 3); // Suspended
        i = _first(_issues(id, alice));
        assertEq(i.chainStatus, 3);
        assertEq(
            _instruction(i, alice),
            string.concat(
                "Stake #",
                sid,
                " has 400 AERO of votes on OP Mainnet, a chain where the iAERO vault cannot manage votes, and Aero has suspended OP Mainnet. Normal vote removal does not work there: pull the votes back with Aero's emergency return once Aero governance allows it for this suspension, then deposit again."
            )
        );
        voter.setStatus(OP, 4); // Sunset: the normal text (a lone return still works there)
        i = _first(_issues(id, alice));
        assertEq(i.chainStatus, 4);
        assertEq(
            _instruction(i, alice),
            string.concat(
                "Stake #",
                sid,
                " has 400 AERO of votes on OP Mainnet, a chain where the iAERO vault cannot manage votes. Remove all of the stake's votes on OP Mainnet, wait for the AERO to return to Base, then deposit again."
            )
        );
    }

    /// Code 18 on Base (only if the Safe closes Base in the vault): no fee, gas limit 0, from `readyAt`.
    function test_variants_votesOnUnreachableChain_base() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, BASE, 400e18);
        leaf.setLastAllocated(id, uint48(block.timestamp - 3600));
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _limit(BASE, false, 0, 0);
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setChainLimits, (l)));
        AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.VotesOnUnreachableChain, id);
        want.chainId = BASE;
        want.amount = 400e18;
        want.chainStatus = 1;
        want.readyAt = block.timestamp - 3600 + 169_200;
        _assertIssue(_first(_issues(id, alice)), want);
        _assertEntry(
            want,
            alice,
            AeroStakeDeposit.VotesOnUnreachableChain.selector,
            "VotesOnUnreachableChain(uint256,uint256,uint256)",
            string.concat(
                "Stake #",
                id._s(),
                " has 400 AERO of votes on Base, where the iAERO vault does not manage votes at the moment. Remove all of the stake's votes on Base, then deposit again."
            )
        );
        assertEq(_chosenString(want, "fee"), "No fee beyond normal gas.");
        string[] memory tech = vm.parseJsonStringArray(table, string.concat(_chosen(want), ".technical"));
        assertEq(
            _render(tech[0], want, alice),
            string.concat(
                "Voter.allocateGauges(",
                id._s(),
                ", 8453, [(0x2E67Fe7bD6843e2D0095f5d02C60a7cD29a26902, 400000000000000000000, 0x)], 0, yourAddress) with no ETH"
            )
        );
    }

    function test_variants_expiredStakeHasVotes_byStatus() public {
        uint256 id = _stake(alice, 1000e18, 1, false);
        voter.book(id, ETH, 300e18);
        vm.warp(ve.staked(id).end);
        voter.setStatus(ETH, 2);
        AeroStakeDeposit.Issue memory i = _first(_issues(id, alice));
        assertEq(uint256(i.reason), uint256(AeroStakeDeposit.Reason.ExpiredStakeHasVotes));
        assertEq(i.chainStatus, 2);
        assertEq(
            _instruction(i, alice),
            string.concat(
                "Stake #",
                id._s(),
                " expired on 2026-10-29 00:00 UTC and still has 300 AERO of votes on Ethereum, which Aero has paused. Votes cannot be removed from a paused chain: wait until Aero resumes Ethereum, then remove them, withdraw the stake in Aero and deposit the AERO here."
            )
        );
        voter.setStatus(ETH, 3);
        i = _first(_issues(id, alice));
        assertEq(i.chainStatus, 3);
        assertEq(
            _instruction(i, alice),
            string.concat(
                "Stake #",
                id._s(),
                " expired on 2026-10-29 00:00 UTC and still has 300 AERO of votes on Ethereum, which Aero has suspended. Normal vote removal does not work there: pull the votes back with Aero's emergency return once Aero governance allows it for this suspension, then withdraw the stake in Aero and deposit the AERO here."
            )
        );
        _assertEntry(
            i,
            alice,
            AeroStakeDeposit.ExpiredStakeHasVotes.selector,
            "ExpiredStakeHasVotes(uint256,uint256,uint256,uint256,uint256)",
            _instruction(i, alice)
        );
    }

    function test_variants_baseOperatorSet_basePaused() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        leaf.setOperator(id, bob);
        voter.setStatus(BASE, 2);
        AeroStakeDeposit.Issue memory i = _first(_issues(id, alice));
        assertEq(i.chainStatus, 2);
        _assertEntry(
            i,
            alice,
            AeroStakeDeposit.BaseOperatorSet.selector,
            "BaseOperatorSet(uint256,address)",
            string.concat(
                "Stake #",
                id._s(),
                " has an operator on Base (",
                vm.toString(bob),
                ") that could claim its rewards after you deposit, and Aero has paused Base, so the operator cannot be removed right now. Wait until Aero resumes Base, remove the operator, then deposit again."
            )
        );
    }
}

function _s(uint256 v) pure returns (string memory) {
    if (v == 0) return "0";
    bytes memory b;
    while (v != 0) {
        b = abi.encodePacked(bytes1(uint8(48 + (v % 10))), b);
        v /= 10;
    }
    return string(b);
}
