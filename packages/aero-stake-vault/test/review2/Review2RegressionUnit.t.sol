// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {AeroStakeVault} from "../../src/AeroStakeVault.sol";
import {IVoter, ILeafVoter} from "../../src/interfaces/IAero.sol";
import {Dummy, MockVotingEscrow, MockVoter, MockFactoryRegistry, MockLeafVoter} from "../Mocks.sol";

// Independent review 2 (pass 2, round 2) of 692caf3: its unit PoCs (sAERO/MigrationDocs/evidence/2026-10-26/
// stake-vault-review-2/poc/Review2Unit.t.sol) turned into regression tests. R2-1, R2-3 and R2-4 now assert the fixed
// behaviour; the "sound" checks are kept as they were (one extended with a recipient rotation).
//   forge test --mc Review2RegressionUnitTest -vv

/// Same code as AeroStakeVault._isContract, run with deliberately dirty memory past the free pointer, to check the
/// compiler cleans the bytes1 before the comparison (it does: the low 31 bytes of the mload are garbage).
contract IsContractHarness {
    function check(address account, bool dirty) external view returns (bool) {
        if (dirty) {
            assembly ("memory-safe") {
                let p := mload(0x40)
                mstore(p, not(0))
            }
        }
        if (account.code.length == 0) return false;
        bytes1 first;
        assembly ("memory-safe") {
            let p := mload(0x40)
            extcodecopy(account, p, 0, 1)
            first := mload(p)
        }
        return first != 0xef;
    }
}

contract Review2RegressionUnitTest is Test {
    uint256 constant PRIMARY = 1584;
    uint256 constant SECOND = 2001;
    uint256 constant ETH = 1;
    uint256 constant OP = 10;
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

    function setUp() public {
        BASE = block.chainid;
        voter = new MockVoter();
        ve = new MockVotingEscrow(address(voter));
        voter.setVe(ve);
        registry = new MockFactoryRegistry();
        leaf = new MockLeafVoter(address(registry));
        safe = address(new Dummy());
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](2);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: BASE,
            allowed: true,
            minBps: 0,
            maxBps: 10_000,
            minGasLimit: 0,
            emergencyMinGasLimit: 0
        });
        l[1] = AeroStakeVault.ChainLimitUpdate({
            chainId: ETH,
            allowed: true,
            minBps: 0,
            maxBps: 10_000,
            minGasLimit: 500_000,
            emergencyMinGasLimit: 8_000_000
        });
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
        ve.mint(safe, PRIMARY, 1000e18);
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), PRIMARY);
        voter.setCommitted(PRIMARY, 1000e18);
        voter.setBooking(PRIMARY, BASE, 900e18);
        voter.setBooking(PRIMARY, ETH, 100e18);
        vm.deal(keeper, 10 ether);
    }

    function _claim(uint256 chainId, address recipient) internal pure returns (IVoter.ClaimRewardsParams[] memory p) {
        p = new IVoter.ClaimRewardsParams[](1);
        p[0].chainId = chainId;
        p[0].recipient = recipient;
        p[0].gasLimit = 500_000;
        p[0].feeClaims = new ILeafVoter.FeeClaim[](1);
        p[0].feeClaims[0] = ILeafVoter.FeeClaim({votingRewardsManager: address(0xBEEF), maxCheckpoints: 10});
    }

    /// R2-3, fixed: no role can be a reward recipient, in either order, so the keeper can never claim to itself.
    function test_R2U_rewardRecipientCannotBeTheKeeper() public {
        vm.startPrank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, keeper));
        vault.setRewardRecipient(BASE, keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, keyA));
        vault.setRewardRecipient(ETH, keyA);
        // The reverse order is caught too: a recipient first, then that address as keeper.
        address harvester = makeAddr("harvesterKey");
        vault.setRewardRecipient(BASE, harvester);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, harvester));
        vault.setKeeper(harvester);
        vm.stopPrank();
        assertEq(vault.keeper(), keeper);
    }

    /// R2-1, fixed: a chain the vault has no floors for is unconfigured, and no keeper message goes there; on a
    /// configured chain emergencyDeallocate needs the higher emergency floor.
    function test_R2U_emergencyDeallocateNeedsAConfiguredFloor() public {
        voter.setBooking(PRIMARY, OP, 0);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotConfigured.selector, OP));
        vault.emergencyDeallocate(PRIMARY, OP, 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotConfigured.selector, OP));
        vault.emergencyDeallocate(PRIMARY, OP, 50_000_000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 500_000));
        vault.emergencyDeallocate(PRIMARY, ETH, 500_000);
        vm.prank(keeper);
        vault.emergencyDeallocate(PRIMARY, ETH, 8_000_000);
        assertEq(voter.lastGasLimit(), 8_000_000);
    }

    /// R2-4, fixed: a confirmed recovery lapses 30 days after its 14-day delay; years later it cannot be accepted.
    function test_R2U_confirmedRecoveryLapses() public {
        address target = address(new Dummy());
        vm.prank(keyA);
        vault.proposeRecovery(target);
        vm.prank(keyB);
        vault.confirmRecovery(target, 1);
        // R3-I3: the error reports the first second at which the recovery can no longer be accepted.
        uint256 lapsedAt = block.timestamp + 44 days + 1;
        vm.warp(block.timestamp + 3 * 365 days);
        vm.prank(target);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryLapsed.selector, lapsedAt));
        vault.acceptRecovery();
        assertEq(vault.safe(), safe);
    }

    /// Sound: the compiler cleans the bytes1 before comparing, so dirty memory cannot turn 0xEF code into a contract.
    function test_R2U_isContractIgnoresDirtyMemory() public {
        IsContractHarness h = new IsContractHarness();
        address ef = makeAddr("ef");
        vm.etch(ef, hex"ef");
        address delegated = makeAddr("delegated");
        vm.etch(delegated, abi.encodePacked(hex"ef0100", address(h)));
        assertFalse(h.check(ef, true));
        assertFalse(h.check(delegated, true));
        assertTrue(h.check(address(h), true));
        assertFalse(h.check(makeAddr("eoa"), true));
    }

    /// Sound: every legitimate rotation the brief lists can be done in one Safe batch, in the right order.
    function test_R2U_rotationsThatMustNotBrick() public {
        vm.startPrank(safe);
        vault.setDepositor(dep);
        // Swap keeper and depositor.
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, dep));
        vault.setKeeper(dep);
        vault.setDepositor(address(0));
        vault.setKeeper(dep);
        vault.setDepositor(keeper);
        assertEq(vault.keeper(), dep);
        assertEq(vault.depositor(), keeper);
        // Rotate a recovery key to the old keeper address.
        address newKeeper = makeAddr("newKeeper");
        vault.setKeeper(newKeeper);
        vault.setDepositor(address(0));
        vault.setRecoveryKeys(dep, keyB);
        assertEq(vault.recoveryKeyA(), dep);
        // Hand over to a Safe that is a recovery key: rotate the key away first.
        address contractKey = address(new Dummy());
        vault.setRecoveryKeys(contractKey, keyB);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, contractKey));
        vault.proposeSafe(contractKey);
        vault.setRecoveryKeys(keyA, keyB);
        vault.proposeSafe(contractKey);
        vm.stopPrank();
        vm.prank(contractKey);
        vault.acceptSafe();
        assertEq(vault.safe(), contractKey);
        // R2-3 rotation: make the current reward recipient the keeper and the old keeper a recipient, in one batch.
        address oldKeeper = vault.keeper();
        address harvester = makeAddr("harvester");
        vm.startPrank(contractKey);
        vault.setRewardRecipient(BASE, harvester);
        vault.setRewardRecipient(BASE, address(0)); // free the harvester
        vault.setKeeper(harvester);
        vault.setRewardRecipient(BASE, oldKeeper); // the old keeper is no longer a role
        vm.stopPrank();
        assertEq(vault.keeper(), harvester);
        assertEq(vault.rewardRecipient(BASE), oldKeeper);
    }

    /// Sound: a recovery target that is also the pending handover can take over either way, and each path clears
    /// the other.
    function test_R2U_targetIsAlsoPendingSafe() public {
        address s2 = address(new Dummy());
        vm.prank(safe);
        vault.proposeSafe(s2);
        vm.prank(keyA);
        vault.proposeRecovery(s2);
        vm.prank(keyB);
        vault.confirmRecovery(s2, 1);
        uint256 snap = vm.snapshotState();
        vm.prank(s2);
        vault.acceptSafe();
        (address pendingTarget,,,) = vault.recovery();
        assertEq(pendingTarget, address(0), "handover cancelled the recovery");
        vm.revertToState(snap);
        vm.warp(block.timestamp + 14 days);
        vm.prank(s2);
        vault.acceptRecovery();
        assertEq(vault.pendingSafe(), address(0), "recovery cleared the handover");
        vm.prank(s2);
        vm.expectRevert(AeroStakeVault.NotPendingSafe.selector);
        vault.acceptSafe();
    }
}
