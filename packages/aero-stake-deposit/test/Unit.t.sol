// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DepositTestBase} from "./DepositTestBase.sol";
import {AeroStakeDeposit} from "../src/AeroStakeDeposit.sol";
import {AeroStakeVault} from "./vendor/vault/AeroStakeVault.sol";
import {MockMintable, MockLegacyVault, MockVotingEscrow, SafeStandIn, FakeVault, Dummy} from "./mocks/Mocks.sol";

/// Deposit flows, rounding, hand-off, admin and reentrancy, against mocks and the real vault code. Every refusal a
/// user can meet is in Reasons.t.sol, with its error, issue and instruction.
contract DepositUnitTest is DepositTestBase {
    event AeroDeposited(
        address indexed user,
        uint256 indexed tokenId,
        uint256 amount,
        uint256 iAeroToUser,
        uint256 iAeroToTreasury,
        uint256 liqToUser,
        uint256 liqToTreasury
    );
    event StakeDeposited(
        address indexed user,
        uint256 indexed tokenId,
        uint256 amount,
        bool upgraded,
        uint256 iAeroToUser,
        uint256 iAeroToTreasury,
        uint256 liqToUser,
        uint256 liqToTreasury
    );
    event StakeReceived(uint256 indexed tokenId, address indexed operator, address indexed from);
    event PausedSet(bool paused);
    event StraySwept(uint256 indexed tokenId);
    event TokenRescued(address indexed token, uint256 amount, address indexed to);

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    function test_constructor_wiring() public view {
        assertEq(address(dep.VAULT()), address(vault));
        assertEq(address(dep.VOTING_ESCROW()), address(ve));
        assertEq(address(dep.VOTER()), address(voter));
        assertEq(address(dep.LEAF_VOTER()), address(leaf));
        assertEq(dep.AERO(), address(aero));
        assertEq(dep.PRIMARY_ID(), PRIMARY);
        assertEq(dep.BASE_CHAIN_ID(), BASE);
        assertEq(dep.CHAIN0(), 0);
        assertEq(address(dep.PREDECESSOR()), address(legacy));
        assertEq(dep.iAERO(), address(iaero));
        assertEq(dep.LIQ(), address(liq));
        assertEq(dep.treasury(), treasury);
        assertEq(dep.safe(), address(safe));
        // V5's constants [V5:58-70]
        assertEq(dep.PROTOCOL_FEE_BPS(), 500);
        assertEq(dep.BPS_BASE(), 10_000);
        assertEq(dep.TREASURY_LIQ_BPS(), 2_000);
        assertEq(dep.HALVING_STEP(), 5_000_000e18);
        assertEq(dep.MAX_HALVINGS(), 100);
        assertEq(dep.BASE_EMISSION_RATE(), 1e18);
        assertEq(dep.baseEmissionRate(), 1e18);
        assertEq(dep.MIN_DEPOSIT(), 1e18);
        assertEq(dep.MAX_SINGLE_LOCK(), 10_000_000e18);
        assertEq(dep.MIN_STAKE_DEPOSIT(), 5_000e18); // owner ruling 31 Oct (v2)
        assertEq(dep.MINTER_ROLE(), keccak256("MINTER_ROLE"));
        assertEq(dep.REASONS_VERSION(), 4);
        assertEq(dep.liqMinted(), 0);
        assertEq(dep.totalLIQMinted(), V5_COUNTER);
        assertFalse(dep.paused());
    }

    function test_constructor_zeroAddress() public {
        for (uint256 i; i < 5; ++i) {
            AeroStakeDeposit.Config memory c = _config();
            if (i == 0) c.vault = address(0);
            if (i == 1) c.predecessor = address(0);
            if (i == 2) c.iAero = address(0);
            if (i == 3) c.liq = address(0);
            if (i == 4) c.treasury = address(0);
            vm.expectRevert(AeroStakeDeposit.ZeroAddress.selector);
            new AeroStakeDeposit(c);
        }
    }

    function test_constructor_zeroToken() public {
        // A VotingEscrow reporting no TOKEN cannot be wired.
        MockVotingEscrow noToken = new MockVotingEscrow(address(0), address(voter));
        FakeVault fake = new FakeVault(address(noToken), address(voter), address(leaf), BASE, address(safe));
        AeroStakeDeposit.Config memory c = _config();
        c.vault = address(fake);
        vm.expectRevert(AeroStakeDeposit.ZeroAddress.selector);
        new AeroStakeDeposit(c);
    }

    function test_constructor_wrongChain() public {
        vm.chainId(1);
        vm.expectRevert(AeroStakeDeposit.WrongChain.selector);
        new AeroStakeDeposit(_config());
    }

    function test_constructor_wiringMismatch() public {
        FakeVault fake = new FakeVault(address(ve), address(new Dummy()), address(leaf), BASE, address(safe));
        AeroStakeDeposit.Config memory c = _config();
        c.vault = address(fake);
        vm.expectRevert(AeroStakeDeposit.WiringMismatch.selector);
        new AeroStakeDeposit(c);
    }

    function test_constructor_scheduleMismatch() public {
        // Each field of the predecessor's schedule must match: LIQ, iAERO, step, treasury share, base rate.
        address other = address(new MockMintable(0, address(this)));
        for (uint256 i; i < 5; ++i) {
            MockLegacyVault p = new MockLegacyVault(address(liq), address(iaero));
            if (i == 0) p.setSchedule(1e18, 5_000_000e18, 2_000, other, address(iaero));
            if (i == 1) p.setSchedule(1e18, 5_000_000e18, 2_000, address(liq), other);
            if (i == 2) p.setSchedule(1e18, 4_000_000e18, 2_000, address(liq), address(iaero));
            if (i == 3) p.setSchedule(1e18, 5_000_000e18, 1_000, address(liq), address(iaero));
            if (i == 4) p.setSchedule(2e18, 5_000_000e18, 2_000, address(liq), address(iaero));
            AeroStakeDeposit.Config memory c = _config();
            c.predecessor = address(p);
            vm.expectRevert(AeroStakeDeposit.ScheduleMismatch.selector);
            new AeroStakeDeposit(c);
        }
        // A predecessor without the schedule getters (for example the vault itself) cannot be named.
        AeroStakeDeposit.Config memory c2 = _config();
        c2.predecessor = address(vault);
        vm.expectRevert();
        new AeroStakeDeposit(c2);
    }

    function test_constructor_badDecimals() public {
        iaero.setDecimals(6);
        vm.expectRevert(AeroStakeDeposit.BadDecimals.selector);
        new AeroStakeDeposit(_config());
        iaero.setDecimals(18);
        liq.setDecimals(6);
        vm.expectRevert(AeroStakeDeposit.BadDecimals.selector);
        new AeroStakeDeposit(_config());
        liq.setDecimals(18);
        aero.setDecimals(6);
        vm.expectRevert(AeroStakeDeposit.BadDecimals.selector);
        new AeroStakeDeposit(_config());
    }

    function test_constructor_badMinterRole() public {
        iaero.setMinterRoleId(keccak256("MINT"));
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.BadMinterRole.selector, address(iaero)));
        new AeroStakeDeposit(_config());
        iaero.setMinterRoleId(keccak256("MINTER_ROLE"));
        liq.setMinterRoleId(bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.BadMinterRole.selector, address(liq)));
        new AeroStakeDeposit(_config());
    }

    /*//////////////////////////////////////////////////////////////
                              AERO DEPOSITS
    //////////////////////////////////////////////////////////////*/

    /// The worked example: 1,000 AERO at V5's live counter (1 halving, 0.5 LIQ per iAERO).
    function test_depositAero_workedExample() public {
        _fundAero(alice, 1000e18);
        assertEq(dep.checkAeroDeposit(alice, 1000e18).length, 0);
        uint256 expectedId = ve.tokenId() + 1;
        vm.expectEmit(true, true, true, true, address(vault));
        emit StakeReceived(expectedId, address(dep), address(dep));
        vm.expectEmit(true, true, false, true, address(dep));
        emit AeroDeposited(alice, expectedId, 1000e18, 950e18, 50e18, 475e18, 95e18);
        vm.prank(alice);
        uint256 id = dep.depositAero(1000e18, 475e18);

        assertEq(id, expectedId);
        assertEq(iaero.balanceOf(alice), 950e18);
        assertEq(iaero.balanceOf(treasury), 50e18);
        assertEq(liq.balanceOf(alice), 475e18);
        assertEq(liq.balanceOf(treasury), 95e18);
        assertEq(dep.liqMinted(), 570e18);
        assertEq(dep.totalLIQMinted(), V5_COUNTER + 570e18);
        // The stake: permanent, the whole amount, held by the vault.
        MockVotingEscrow.StakedBalance memory s = ve.staked(id);
        assertEq(s.amount, 1000e18);
        assertEq(s.end, 0);
        assertTrue(s.isPermanent);
        assertEq(ve.ownerOf(id), address(vault));
        assertTrue(vault.isHeld(id));
        assertTrue(dep.credited(id));
        assertEq(voter.allocationChainAmounts(id, 0), 1000e18); // parked on CHAIN0
        // Nothing left behind.
        assertEq(aero.balanceOf(address(dep)), 0);
        assertEq(aero.allowance(address(dep), address(ve)), 0);
        assertEq(aero.balanceOf(address(ve)), 1000e18);
        assertEq(ve.balanceOf(address(dep)), 0);
    }

    function test_depositAero_boundsAccepted() public {
        _fundAero(alice, 10_000_001e18);
        vm.startPrank(alice);
        uint256 a = dep.depositAero(1e18, 0);
        uint256 b = dep.depositAero(10_000_000e18, 0);
        vm.stopPrank();
        assertEq(ve.staked(a).amount, 1e18);
        assertEq(ve.staked(b).amount, 10_000_000e18);
        // 1 AERO: 0.05 iAERO fee, 0.95 to the user.
        assertEq(iaero.balanceOf(treasury), 5e16 + 500_000e18);
    }

    function test_depositAero_rounding() public {
        // 1 AERO + 19 wei: the fee floors, the user gets the remainder, the sum is exact.
        uint256 amount = 1e18 + 19;
        _depositAero(alice, amount);
        uint256 fee = (amount * 500) / 10_000;
        assertEq(iaero.balanceOf(treasury), fee);
        assertEq(iaero.balanceOf(alice), amount - fee);
        assertEq(iaero.balanceOf(alice) + iaero.balanceOf(treasury), amount);
        uint256 liqUser = ((amount - fee) * 5e17) / 1e18;
        assertEq(liq.balanceOf(alice), liqUser);
        assertEq(liq.balanceOf(treasury), (liqUser * 2_000) / 10_000);
    }

    function test_depositAero_shortTransferRefused() public {
        _fundAero(alice, 10e18);
        aero.setShortBy(1);
        assertEq(dep.checkAeroDeposit(alice, 10e18).length, 0); // the pre-checks cannot see a short transfer
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.AeroTransferShort.selector, 10e18 - 1, 10e18));
        dep.depositAero(10e18, 0);
    }

    function test_depositAero_minLiqExactlyMet() public {
        _fundAero(alice, 1000e18);
        vm.prank(alice);
        dep.depositAero(1000e18, 475e18);
        assertEq(liq.balanceOf(alice), 475e18);
    }

    /*//////////////////////////////////////////////////////////////
                              STAKE DEPOSITS
    //////////////////////////////////////////////////////////////*/

    function test_depositStake_permanent() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        assertEq(_issues(id, alice).length, 0);
        uint256 transfersBefore = ve.transferCount();
        vm.expectEmit(true, true, true, true, address(vault));
        emit StakeReceived(id, address(dep), alice);
        vm.expectEmit(true, true, false, true, address(dep));
        emit StakeDeposited(alice, id, 10_000e18, false, 9_500e18, 500e18, 4_750e18, 950e18);
        _depositStake(alice, id);

        assertEq(iaero.balanceOf(alice), 9_500e18);
        assertEq(iaero.balanceOf(treasury), 500e18);
        assertEq(liq.balanceOf(alice), 4_750e18);
        assertEq(liq.balanceOf(treasury), 950e18);
        assertEq(ve.ownerOf(id), address(vault));
        assertTrue(vault.isHeld(id));
        assertTrue(dep.credited(id));
        // Exactly one transfer, straight from alice to the vault, made by this contract: it never owned the stake.
        assertEq(ve.transferCount(), transfersBefore + 1);
        (address from, address to, uint256 tid, address by) = ve.transfers(transfersBefore);
        assertEq(from, alice);
        assertEq(to, address(vault));
        assertEq(tid, id);
        assertEq(by, address(dep));
        // The approval is cleared by the transfer.
        assertEq(ve.getApproved(id), address(0));
    }

    function test_depositStake_decayingIsUpgraded() public {
        uint256 id = _stake(alice, 10_000e18, 52, false);
        MockVotingEscrow.StakedBalance memory before_ = ve.staked(id);
        assertFalse(before_.isPermanent);
        assertGt(before_.end, block.timestamp);
        uint256 parks = voter.parks(id);
        vm.expectEmit(true, true, false, true, address(dep));
        emit StakeDeposited(alice, id, 10_000e18, true, 9_500e18, 500e18, 4_750e18, 950e18);
        _depositStake(alice, id);
        MockVotingEscrow.StakedBalance memory s = ve.staked(id);
        assertTrue(s.isPermanent);
        assertEq(s.end, 0);
        assertEq(s.amount, 10_000e18);
        assertEq(voter.parks(id), parks + 1); // the Voter re-anchored
        assertTrue(vault.isHeld(id));
    }

    function test_depositStake_liveDecayingOneSecondBeforeEnd() public {
        uint256 id = _stake(alice, 5_000e18, 1, false);
        vm.warp(ve.staked(id).end - 1);
        _depositStake(alice, id);
        assertTrue(ve.staked(id).isPermanent);
    }

    function test_depositStake_approvalForAll() public {
        uint256 id = _stake(alice, 5_000e18, 0, true);
        vm.startPrank(alice);
        ve.approve(address(0), id);
        ve.setApprovalForAll(address(dep), true);
        dep.depositStake(id, 0);
        vm.stopPrank();
        assertTrue(vault.isHeld(id));
    }

    /// Owner ruling 31 Oct (v2): a stake of exactly MIN_STAKE_DEPOSIT, 5,000 AERO, passes the check and is deposited.
    function test_depositStake_exactMinimumAccepted() public {
        uint256 id = _stake(alice, 5_000e18, 0, true);
        assertEq(_issues(id, alice).length, 0);
        _depositStake(alice, id);
        assertTrue(vault.isHeld(id));
        assertEq(iaero.balanceOf(alice), 4_750e18);
        assertEq(liq.balanceOf(alice), 2_375e18);
    }

    /// One wei under 5,000 AERO: the check reports code 28 with the limit, the deposit reverts with it, nothing moves.
    function test_depositStake_oneWeiUnderMinimumRefused() public {
        for (uint256 k; k < 2; ++k) {
            bool permanent = k == 0;
            uint256 id = _stake(alice, 5_000e18 - 1, permanent ? 0 : 52, permanent);
            AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
            assertEq(list.length, 1);
            AeroStakeDeposit.Issue memory want = _issue(AeroStakeDeposit.Reason.StakeBelowStakeMinimum, id);
            want.amount = 5_000e18 - 1;
            want.limit = 5_000e18;
            _assertIssue(list[0], want);
            vm.expectRevert(
                abi.encodeWithSelector(AeroStakeDeposit.StakeBelowStakeMinimum.selector, id, 5_000e18 - 1, 5_000e18)
            );
            _depositStake(alice, id);
            assertEq(ve.ownerOf(id), alice);
            assertEq(ve.staked(id).isPermanent, permanent, "a refused decaying stake is not upgraded");
        }
        assertEq(iaero.totalSupply(), 0);
    }

    /// `depositAero` keeps its 1 AERO minimum: a fresh stake made here carries no leaf operator.
    function test_depositAero_oneAeroStillAccepted() public {
        _fundAero(alice, 1e18);
        assertEq(dep.checkAeroDeposit(alice, 1e18).length, 0);
        vm.prank(alice);
        uint256 id = dep.depositAero(1e18, 0);
        assertTrue(vault.isHeld(id));
        assertEq(ve.staked(id).amount, 1e18);
        assertEq(iaero.balanceOf(alice), 1e18 - 5e16);
    }

    /// Every live stake under 5,000 AERO is refused (code 14 under 1 AERO, else code 28) by the check and the
    /// deposit; every stake from 5,000 AERO up is accepted and minted on its full amount.
    function testFuzz_stakeMinimum_boundary(uint256 amount, bool permanent) public {
        amount = bound(amount, 1, 20_000e18);
        if (amount % 3 == 0) amount = bound(amount, 5_000e18 - 2, 5_000e18 + 1); // weight the boundary
        uint256 id = _stake(alice, uint128(amount), permanent ? 0 : 52, permanent);
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        if (amount >= 5_000e18) {
            assertEq(list.length, 0);
            _depositStake(alice, id);
            assertTrue(vault.isHeld(id));
            assertEq(iaero.balanceOf(alice), amount - (amount * 500) / 10_000);
            return;
        }
        bool tiny = amount < 1e18;
        AeroStakeDeposit.Issue memory want =
            _issue(tiny ? AeroStakeDeposit.Reason.StakeTooSmall : AeroStakeDeposit.Reason.StakeBelowStakeMinimum, id);
        want.amount = amount;
        want.limit = tiny ? 1e18 : 5_000e18;
        assertEq(list.length, 1);
        _assertIssue(list[0], want);
        vm.expectRevert(
            abi.encodeWithSelector(
                tiny ? AeroStakeDeposit.StakeTooSmall.selector : AeroStakeDeposit.StakeBelowStakeMinimum.selector,
                id,
                amount,
                want.limit
            )
        );
        _depositStake(alice, id);
        assertEq(ve.ownerOf(id), alice);
    }

    function test_bookingsOnReachableChainsAccepted() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, BASE, 6_000e18);
        voter.book(id, ETH, 2_500e18);
        voter.book(id, RH, 1_000e18); // 500 left on CHAIN0
        _depositStake(alice, id);
        assertTrue(vault.isHeld(id));
        // Bookings are untouched by intake.
        assertEq(voter.allocationChainAmounts(id, BASE), 6_000e18);
        assertEq(voter.allocationChainAmounts(id, ETH), 2_500e18);
        assertEq(voter.allocationChainAmounts(id, RH), 1_000e18);
        assertEq(voter.allocationChainAmounts(id, 0), 500e18);
    }

    function test_reachabilityFollowsTheVault() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, OP, 10e18);
        assertEq(uint256(_issues(id, alice)[0].reason), uint256(AeroStakeDeposit.Reason.VotesOnUnreachableChain));
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _limit(OP, true, 1_500_000, 8_000_000);
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setChainLimits, (l)));
        _depositStake(alice, id);
        assertTrue(vault.isHeld(id));
        // And closing Ethereum makes an Ethereum booking unacceptable.
        uint256 id2 = _stake(bob, 10_000e18, 0, true);
        voter.book(id2, ETH, 1e18);
        l[0] = _limit(ETH, false, 1_500_000, 8_000_000);
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setChainLimits, (l)));
        vm.expectRevert(
            abi.encodeWithSelector(AeroStakeDeposit.VotesOnUnreachableChain.selector, id2, ETH, uint256(1e18))
        );
        _depositStake(bob, id2);
    }

    function test_depositStake_noMaximum() public {
        uint256 id = _stake(alice, 50_000_000e18, 0, true);
        _depositStake(alice, id);
        assertEq(iaero.balanceOf(alice), 47_500_000e18);
        assertEq(liq.balanceOf(alice), 23_750_000e18);
        assertEq(liq.balanceOf(treasury), 4_750_000e18);
    }

    function test_pausedThenResumed_viewsKeepWorking() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        vm.expectEmit(address(dep));
        emit PausedSet(true);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (true)));
        assertEq(_issues(id, alice).length, 1);
        assertEq(dep.calculateLIQAmount(950e18), 475e18);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (false)));
        _depositStake(alice, id);
    }

    function test_vaultRefusesEvenWithoutThePrecheck() public {
        // The vault's own hook refuses an operator that is not its depositor [vault:334]: a contract that skipped the
        // depositor pre-check would still get nothing through.
        uint256 id = _stake(alice, 1000e18, 0, true);
        vm.prank(alice);
        ve.approve(stranger, id);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.SenderNotAllowed.selector, stranger));
        ve.safeTransferFrom(alice, address(vault), id);
    }

    function test_handoffFailed_whenNotHeld() public {
        // A vault look-alike that takes the stake but does not report it held: nothing is minted.
        FakeVault fake = new FakeVault(address(ve), address(voter), address(leaf), BASE, address(safe));
        AeroStakeDeposit.Config memory c = _config();
        c.vault = address(fake);
        AeroStakeDeposit d = new AeroStakeDeposit(c);
        fake.setDepositor(address(d));
        fake.setHolds(false);
        safe.exec(address(iaero), abi.encodeCall(MockMintable.grantRole, (MINTER_ROLE, address(d))));
        safe.exec(address(liq), abi.encodeCall(MockMintable.grantRole, (MINTER_ROLE, address(d))));
        uint256 id = _stake(alice, 10_000e18, 0, true);
        vm.startPrank(alice);
        ve.approve(address(d), id);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.HandoffFailed.selector, id));
        d.depositStake(id, 0);
        aero.mint(alice, 10e18);
        aero.approve(address(d), 10e18);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.HandoffFailed.selector, ve.tokenId() + 1));
        d.depositAero(10e18, 0);
        vm.stopPrank();
        assertEq(iaero.totalSupply(), 0);
    }

    /// Review I-4 (mutant N6): a stake that is not permanent once the vault holds it mints nothing, whether the
    /// transfer changed it or Aero's upgrade did not take effect.
    function test_stakeMismatch_whenNotPermanentAfterTransfer() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        ve.setUnpermanentOnTransfer(id);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeMismatch.selector, id));
        _depositStake(alice, id);
        assertEq(iaero.totalSupply(), 0);
    }

    function test_stakeMismatch_whenUpgradeDidNothing() public {
        uint256 id = _stake(alice, 10_000e18, 52, false);
        ve.setUpgradeNoop(true);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeMismatch.selector, id));
        _depositStake(alice, id);
        assertEq(iaero.totalSupply(), 0);
        assertEq(ve.ownerOf(id), alice);
    }

    function test_stakeMismatch_whenAmountChangesInTransfer() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        ve.setMutation(id, 1);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeMismatch.selector, id));
        _depositStake(alice, id);
        assertEq(iaero.totalSupply(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                                  ADMIN
    //////////////////////////////////////////////////////////////*/

    function test_admin_onlySafe() public {
        bytes memory notSafe = abi.encodeWithSelector(AeroStakeDeposit.NotSafe.selector, stranger, address(safe));
        vm.startPrank(stranger);
        vm.expectRevert(notSafe);
        dep.setPaused(true);
        vm.expectRevert(notSafe);
        dep.sweepStake(1);
        vm.expectRevert(notSafe);
        dep.rescueToken(address(aero), 1);
        vm.stopPrank();
        // The vault's keeper and recovery keys are not the Safe either.
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotSafe.selector, keeper, address(safe)));
        dep.setPaused(true);
        vm.prank(keyA);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotSafe.selector, keyA, address(safe)));
        dep.setPaused(true);
    }

    function test_admin_followsTheVaultsSafe() public {
        SafeStandIn next = new SafeStandIn();
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.proposeSafe, (address(next))));
        next.exec(address(vault), abi.encodeCall(AeroStakeVault.acceptSafe, ()));
        assertEq(dep.safe(), address(next));
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotSafe.selector, address(safe), address(next)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (true)));
        next.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (true)));
        assertTrue(dep.paused());
        // The treasury does not follow: it is fixed at deploy (D1).
        assertEq(dep.treasury(), address(safe));
    }

    function test_sweepStake_strayGoesToVaultWithoutMint() public {
        uint256 id = _stake(alice, 1000e18, 0, true);
        // safeTransferFrom to this contract is refused: it has no receiver hook.
        vm.prank(alice);
        vm.expectRevert(bytes("ERC721InvalidReceiver"));
        ve.safeTransferFrom(alice, address(dep), id);
        // A plain transferFrom strands it here.
        vm.prank(alice);
        ve.transferFrom(alice, address(dep), id);
        assertEq(ve.ownerOf(id), address(dep));
        // The stray cannot be deposited by anyone: its owner is this contract, which never deposits.
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeSentToDepositContract.selector, id));
        _depositStake(alice, id);

        uint256 notHere = _stake(bob, 10e18, 0, true);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeNotHere.selector, notHere, bob));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.sweepStake, (notHere)));
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.StakeNotHere.selector, 999_999, address(0)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.sweepStake, (999_999)));
        vm.expectEmit(address(dep));
        emit StraySwept(id);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.sweepStake, (id)));
        assertEq(ve.ownerOf(id), address(vault));
        assertTrue(vault.isHeld(id));
        assertFalse(dep.credited(id));
        assertEq(iaero.totalSupply(), 0);
        assertEq(dep.liqMinted(), 0);
    }

    function test_rescueToken() public {
        aero.mint(address(dep), 5e18);
        vm.expectEmit(address(dep));
        emit TokenRescued(address(aero), 5e18, address(safe));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.rescueToken, (address(aero), 5e18)));
        assertEq(aero.balanceOf(address(safe)), 5e18);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.NotAContract.selector, stranger));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.rescueToken, (stranger, 1)));
        vm.expectRevert(abi.encodeWithSelector(AeroStakeDeposit.TokenTransferFailed.selector, address(aero)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.rescueToken, (address(aero), 1)));
    }

    /// Review I-4 (mutant N22): rescued tokens go to the Safe, never to the treasury, when the two differ.
    function test_rescueToken_toSafeNotTreasury() public {
        address treasury2 = makeAddr("treasury2");
        AeroStakeDeposit.Config memory c = _config();
        c.treasury = treasury2;
        AeroStakeDeposit dep2 = new AeroStakeDeposit(c);
        aero.mint(address(dep2), 5e18);
        safe.exec(address(dep2), abi.encodeCall(AeroStakeDeposit.rescueToken, (address(aero), 5e18)));
        assertEq(aero.balanceOf(address(safe)), 5e18);
        assertEq(aero.balanceOf(treasury2), 0);
    }

    /// Admin functions mint nothing and move no stake into anyone's hands but the vault's.
    function test_adminCannotMint() public {
        uint256 id = _stake(alice, 1000e18, 0, true);
        vm.prank(alice);
        ve.transferFrom(alice, address(dep), id);
        aero.mint(address(dep), 1e18);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (true)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (false)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.sweepStake, (id)));
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.rescueToken, (address(aero), 1e18)));
        assertEq(iaero.totalSupply(), 0);
        assertEq(liq.totalSupply(), LIQ_SUPPLY_LIVE);
        assertEq(dep.liqMinted(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                               REENTRANCY
    //////////////////////////////////////////////////////////////*/

    function test_reentrancy_blocked() public {
        // A token that calls back into the deposit contract from inside `mint` hits the lock.
        _fundAero(alice, 20e18);
        iaero.setHook(address(dep), abi.encodeCall(AeroStakeDeposit.depositAero, (10e18, 0)));
        vm.prank(alice);
        vm.expectRevert(AeroStakeDeposit.Reentrancy.selector);
        dep.depositAero(10e18, 0);
        iaero.setHook(address(dep), abi.encodeCall(AeroStakeDeposit.depositStake, (1, 0)));
        vm.prank(alice);
        vm.expectRevert(AeroStakeDeposit.Reentrancy.selector);
        dep.depositAero(10e18, 0);
    }
}
