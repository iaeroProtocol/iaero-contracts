// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {AeroStakeVault} from "../../src/AeroStakeVault.sol";
import {IVoter, ILeafVoter} from "../../src/interfaces/IAero.sol";
import {Dummy, MockVotingEscrow, MockVoter, MockFactoryRegistry, MockLeafVoter} from "../Mocks.sol";

// Review 3 (confirmation of 9c4adc4 / code 11dff6c): unit PoCs for the R2-1, R2-3, R2-4 and R2-5 changes,
// adopted as regression tests. Changed from the reviewer's PoC: R3-I1 is fixed, so its test now asserts the refusal;
// R3-I3 is fixed, so RecoveryLapsed reports the first lapsed second (c + 44 days + 1).
//   forge test --mc Review3UnitTest -vv

contract Review3UnitTest is Test {
    uint256 constant PRIMARY = 1584;
    uint256 constant SECOND = 2001;
    uint256 constant ETH = 1; // open, floors 500k / 8M
    uint256 constant OP = 10; // closed (allowed: false) but configured, floors 500k / 8M
    uint256 constant ARB = 42_161; // never configured
    uint256 BASE;

    MockVotingEscrow ve;
    MockVoter voter;
    MockFactoryRegistry registry;
    MockLeafVoter leaf;
    AeroStakeVault vault;
    address safe;
    address keyA = makeAddr("keyA");
    address keyB = makeAddr("keyB");
    address keeper = makeAddr("keeper");
    address dep = makeAddr("depositor");
    address[] gauges;

    function _u(uint256 chainId, bool allowed, uint32 minGas, uint32 emergencyGas)
        internal
        pure
        returns (AeroStakeVault.ChainLimitUpdate memory)
    {
        return AeroStakeVault.ChainLimitUpdate({
            chainId: chainId,
            allowed: allowed,
            minBps: 0,
            maxBps: allowed ? 10_000 : 0,
            minGasLimit: minGas,
            emergencyMinGasLimit: emergencyGas
        });
    }

    function setUp() public {
        BASE = block.chainid;
        voter = new MockVoter();
        ve = new MockVotingEscrow(address(voter));
        voter.setVe(ve);
        registry = new MockFactoryRegistry();
        leaf = new MockLeafVoter(address(registry));
        safe = address(new Dummy());
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](3);
        l[0] = _u(BASE, true, 0, 0);
        l[1] = _u(ETH, true, 500_000, 8_000_000);
        l[2] = _u(OP, false, 500_000, 8_000_000);
        vault = new AeroStakeVault(
            AeroStakeVault.Config({
                votingEscrow: address(ve),
                voter: address(voter),
                leafVoter: address(leaf),
                factoryRegistry: address(registry),
                primaryId: PRIMARY,
                baseChainId: block.chainid,
                safe: safe,
                recoveryKeyA: keyA,
                recoveryKeyB: keyB,
                keeper: keeper,
                gaugeCapBps: 10_000,
                maxMergeFeeBps: 100
            }),
            l
        );
        for (uint256 i; i < 3; ++i) {
            address g = address(uint160(0x1000 + i));
            gauges.push(g);
            registry.setGauge(g, address(uint160(0x9000 + i)), 1e18);
            leaf.setActivated(g, true);
        }
        ve.mint(safe, PRIMARY, 1000e18);
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), PRIMARY);
        voter.setCommitted(PRIMARY, 1000e18);
        voter.setBooking(PRIMARY, BASE, 600e18);
        voter.setBooking(PRIMARY, ETH, 300e18);
        voter.setBooking(PRIMARY, OP, 100e18);
        vm.deal(keeper, 10 ether);
    }

    function _gl3(uint256 total) internal view returns (IVoter.GaugeAllocation[] memory g) {
        g = new IVoter.GaugeAllocation[](3);
        for (uint256 i; i < 3; ++i) {
            g[i] = IVoter.GaugeAllocation({gauge: gauges[i], allocated: uint128(total / 3), data: ""});
        }
    }

    function _claim(uint256 chainId, address recipient, uint256 gasLimit)
        internal
        pure
        returns (IVoter.ClaimRewardsParams[] memory p)
    {
        p = new IVoter.ClaimRewardsParams[](1);
        p[0].chainId = chainId;
        p[0].recipient = recipient;
        p[0].gasLimit = gasLimit;
        p[0].feeClaims = new ILeafVoter.FeeClaim[](1);
        p[0].feeClaims[0] = ILeafVoter.FeeClaim({votingRewardsManager: address(0xBEEF), maxCheckpoints: 10});
    }

    function _chains1(uint256 chainId, uint128 delta, uint256 gasLimit)
        internal
        pure
        returns (IVoter.ChainAllocationDispatch[] memory d)
    {
        d = new IVoter.ChainAllocationDispatch[](1);
        d[0] = IVoter.ChainAllocationDispatch({chainId: chainId, delta: delta, gasLimit: gasLimit, value: 0});
    }

    function _armRecovery(address target) internal returns (uint256 confirmedAt, uint64 id) {
        vm.prank(keyA);
        vault.proposeRecovery(target);
        id = vault.recoveryNonce();
        vm.prank(keyB);
        vault.confirmRecovery(target, id);
        confirmedAt = block.timestamp;
    }

    /*//////////////////////////////////////////////////////////////
                         R2-4: RECOVERY WINDOW
    //////////////////////////////////////////////////////////////*/

    /// Both ends of [confirmedAt + 14d, confirmedAt + 44d] are inclusive; one second either side is refused.
    function test_R3_recoveryWindowBothEnds() public {
        address target = address(new Dummy());
        (uint256 c,) = _armRecovery(target);
        uint256 snap = vm.snapshotState();

        vm.warp(c + 14 days - 1);
        vm.prank(target);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryTooEarly.selector, c + 14 days));
        vault.acceptRecovery();

        vm.warp(c + 14 days);
        vm.prank(target);
        vault.acceptRecovery();
        assertEq(vault.safe(), target, "accept at exactly +14d");

        vm.revertToState(snap);
        vm.warp(c + 44 days);
        vm.prank(target);
        vault.acceptRecovery();
        assertEq(vault.safe(), target, "accept at exactly +44d");

        vm.revertToState(snap);
        vm.warp(c + 44 days + 1);
        vm.prank(target);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryLapsed.selector, c + 44 days + 1));
        vault.acceptRecovery();
        assertEq(vault.safe(), safe);
    }

    /// A lapsed recovery cannot be revived by either key; the Safe can still cancel it; a new proposal needs both
    /// keys and gets a fresh window.
    function test_R3_lapsedRecoveryCannotBeRevived() public {
        address target = address(new Dummy());
        (uint256 c, uint64 id) = _armRecovery(target);
        vm.warp(c + 44 days + 1);

        vm.prank(keyA);
        vm.expectRevert(AeroStakeVault.SameRecoveryKey.selector);
        vault.confirmRecovery(target, id);
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.RecoveryAlreadyConfirmed.selector);
        vault.confirmRecovery(target, id);

        // The Safe can always cancel, lapsed or not.
        uint256 snap = vm.snapshotState();
        vm.prank(safe);
        vault.cancelRecovery();
        (address t,,,) = vault.recovery();
        assertEq(t, address(0));
        vm.revertToState(snap);

        // Re-proposing the same target replaces the lapsed one with a new id; the old id is dead.
        vm.prank(keyB);
        vault.proposeRecovery(target);
        uint64 id2 = vault.recoveryNonce();
        assertEq(id2, id + 1);
        vm.prank(keyA);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryMismatch.selector, target, id2));
        vault.confirmRecovery(target, id);
        vm.prank(target);
        vm.expectRevert(AeroStakeVault.RecoveryNotConfirmed.selector);
        vault.acceptRecovery();
        vm.prank(keyA);
        vault.confirmRecovery(target, id2);
        uint256 c2 = block.timestamp;
        vm.warp(c2 + 44 days);
        vm.prank(target);
        vault.acceptRecovery();
        assertEq(vault.safe(), target);
    }

    /// A lapsed recovery is still cleared by a handover and by a key rotation (no stale state survives).
    function test_R3_lapsedRecoveryClearedByHandoverAndRotation() public {
        address target = address(new Dummy());
        (uint256 c,) = _armRecovery(target);
        vm.warp(c + 100 days);
        uint256 snap = vm.snapshotState();

        address s2 = address(new Dummy());
        vm.prank(safe);
        vault.proposeSafe(s2);
        vm.prank(s2);
        vault.acceptSafe();
        (address t,,,) = vault.recovery();
        assertEq(t, address(0), "handover cancels the lapsed recovery");

        vm.revertToState(snap);
        vm.prank(safe);
        vault.setRecoveryKeys(makeAddr("a2"), makeAddr("b2"));
        (t,,,) = vault.recovery();
        assertEq(t, address(0), "rotation cancels the lapsed recovery");
    }

    /*//////////////////////////////////////////////////////////////
                         R2-1: FLOORS AND BASE
    //////////////////////////////////////////////////////////////*/

    /// Base stays exempt on every keeper path, even if the Safe stores floors for Base by mistake.
    function test_R3_baseExemptOnEveryPathEvenWithStoredFloors() public {
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _u(BASE, true, 4_000_000_000, 4_000_000_000);
        vm.prank(safe);
        vault.setChainLimits(l);
        vm.prank(safe);
        vault.setRewardRecipient(BASE, makeAddr("baseForwarder"));
        // Secondary stake for clearLeafOperator (never the primary).
        ve.mint(safe, SECOND, 10e18);
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), SECOND);

        vm.startPrank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _gl3(600e18), 0);
        vault.allocateChains(PRIMARY, _chains1(BASE, 0, 0));
        IVoter.GaugeAllocationDispatch[] memory gd = new IVoter.GaugeAllocationDispatch[](1);
        gd[0] = IVoter.GaugeAllocationDispatch({chainId: BASE, gauges: _gl3(600e18), gasLimit: 0, value: 0});
        vault.allocate(PRIMARY, new IVoter.ChainAllocationDispatch[](0), gd);
        vault.claimRewards(PRIMARY, _claim(BASE, makeAddr("baseForwarder"), 0));
        vault.emergencyDeallocate(PRIMARY, BASE, 0);
        vault.clearLeafOperator(SECOND, BASE, 0);
        vm.stopPrank();
    }

    /// Unconfigured (floor 0) refuses every keeper message, at any gas, including the zero-delta poke; a closed but
    /// configured chain still takes emergencyDeallocate (by design) at the emergency floor.
    function test_R3_unconfiguredRefusedClosedConfiguredEmergencyOnly() public {
        voter.setBooking(PRIMARY, ARB, 0);
        vm.prank(safe);
        vault.setRewardRecipient(ARB, makeAddr("arbVault"));
        // Open ARB for votes but forget its floor: still unconfigured, so it fails closed.
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _u(ARB, true, 0, 8_000_000);
        vm.prank(safe);
        vault.setChainLimits(l);

        vm.startPrank(keeper);
        bytes memory nc = abi.encodeWithSelector(AeroStakeVault.ChainNotConfigured.selector, ARB);
        vm.expectRevert(nc);
        vault.allocateChains(PRIMARY, _chains1(ARB, 0, type(uint32).max));
        vm.expectRevert(nc);
        vault.allocateGauges(PRIMARY, ARB, _gl3(0), 50_000_000);
        vm.expectRevert(nc);
        vault.emergencyDeallocate(PRIMARY, ARB, 50_000_000);
        vm.expectRevert(nc);
        vault.claimRewards(PRIMARY, _claim(ARB, makeAddr("arbVault"), 50_000_000));
        vm.stopPrank();

        // OP: closed, configured. Votes refused; emergencyDeallocate only at >= 8M.
        vm.startPrank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotAllowed.selector, OP));
        vault.allocateGauges(PRIMARY, OP, _gl3(99e18), 8_000_000);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, OP, 7_999_999));
        vault.emergencyDeallocate(PRIMARY, OP, 7_999_999);
        vault.emergencyDeallocate(PRIMARY, OP, 8_000_000);
        vm.stopPrank();
        assertEq(voter.lastGasLimit(), 8_000_000);
    }

    /// R3-I1, fixed: a routine Safe update that restates a chain with emergencyMinGasLimit 0 (or below
    /// minGasLimit) used to drop the R2-1 emergency floor back to the ordinary 500k floor silently. It is now refused,
    /// and the 8M emergency floor stays in force.
    function test_R3_I1_chainUpdateCannotDropTheEmergencyFloor() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 500_000));
        vault.emergencyDeallocate(PRIMARY, ETH, 500_000);

        // e.g. the Safe tightens ETH's ceiling and leaves the new field at its zero default.
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: ETH,
            allowed: true,
            minBps: 0,
            maxBps: 3000,
            minGasLimit: 500_000,
            emergencyMinGasLimit: 0
        });
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);
        l[0].emergencyMinGasLimit = 499_999;
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 500_000));
        vault.emergencyDeallocate(PRIMARY, ETH, 500_000); // still refused
        (,,, uint32 g, uint32 eg) = vault.chainLimits(ETH);
        assertEq(g, 500_000);
        assertEq(eg, 8_000_000);
    }

    /*//////////////////////////////////////////////////////////////
                         R2-5: SETTER SPLIT
    //////////////////////////////////////////////////////////////*/

    function test_R3_setterSplitBoundsEventsAndAccess() public {
        // Old setLimits checks, now spread over both setters, are all still there.
        vm.startPrank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(0, 100);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(10_001, 100);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(10_000, 501);
        vault.setGlobalLimits(1, 500);
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _u(0, true, 1, 1);
        vm.expectRevert(AeroStakeVault.BadChainId.selector);
        vault.setChainLimits(l);
        l[0] = _u(ETH, true, 1, 1);
        l[0].minBps = 5001;
        l[0].maxBps = 5000;
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);
        l[0].minBps = 0;
        l[0].maxBps = 10_001;
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);

        // setChainLimits never emits LimitsSet nor touches the globals; an empty list is a no-op.
        l[0] = _u(ETH, true, 600_000, 9_000_000);
        vm.recordLogs();
        vault.setChainLimits(l);
        vault.setChainLimits(new AeroStakeVault.ChainLimitUpdate[](0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(
            logs[0].topics[0],
            keccak256("ChainLimitSet(uint256,bool,uint16,uint16,uint32,uint32)"),
            "only ChainLimitSet"
        );
        assertEq(vault.gaugeCapBps(), 1);
        assertEq(vault.maxMergeFeeBps(), 500);
        (bool allowed,,, uint32 minGas, uint32 emGas) = vault.chainLimits(ETH);
        assertTrue(allowed);
        assertEq(minGas, 600_000);
        assertEq(emGas, 9_000_000);
        vm.stopPrank();

        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotSafe.selector);
        vault.setChainLimits(l);
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotSafe.selector);
        vault.setGlobalLimits(10_000, 100);
    }

    /*//////////////////////////////////////////////////////////////
                         R2-3: RECIPIENT EDGES
    //////////////////////////////////////////////////////////////*/

    function test_R3_recipientCountEdges() public {
        address r = makeAddr("r");
        address r2 = makeAddr("r2");
        vm.startPrank(safe);
        vm.expectRevert(AeroStakeVault.BadChainId.selector);
        vault.setRewardRecipient(0, r);
        vault.setRewardRecipient(ETH, r);
        vault.setRewardRecipient(ETH, r); // same again: no double count
        assertEq(vault.recipientChains(r), 1);
        vault.setRewardRecipient(type(uint256).max, r);
        assertEq(vault.recipientChains(r), 2);
        vault.setRewardRecipient(ETH, r2); // re-point
        assertEq(vault.recipientChains(r), 1);
        assertEq(vault.recipientChains(r2), 1);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, r));
        vault.setKeeper(r);
        vault.setRewardRecipient(type(uint256).max, address(0)); // clear
        assertEq(vault.recipientChains(r), 0);
        vault.setKeeper(r); // freed
        vault.setRewardRecipient(ETH, address(0));
        vault.setRewardRecipient(ETH, address(0)); // clearing an empty slot is harmless
        assertEq(vault.recipientChains(r2), 0);
        assertEq(vault.recipientChains(address(0)), 0);
        vm.stopPrank();
    }

    /// The Safe may be a recipient; after a handover the old Safe is just an address, still counted, so it cannot
    /// become a role until the new Safe re-points its chains.
    function test_R3_safeAsRecipientAcrossHandover() public {
        vm.prank(safe);
        vault.setRewardRecipient(ETH, safe);
        assertEq(vault.recipientChains(safe), 1);
        address s2 = address(new Dummy());
        vm.prank(safe);
        vault.proposeSafe(s2);
        vm.prank(s2);
        vault.acceptSafe();
        vm.startPrank(s2);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, safe));
        vault.setKeeper(safe);
        vault.setRewardRecipient(ETH, s2);
        vault.setKeeper(safe); // old Safe freed
        vm.stopPrank();
        assertEq(vault.recipientChains(safe), 0);
        assertEq(vault.recipientChains(s2), 1);
    }
}
