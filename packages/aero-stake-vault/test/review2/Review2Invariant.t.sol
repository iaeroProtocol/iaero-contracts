// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {AeroStakeVault} from "../../src/AeroStakeVault.sol";
import {Dummy, MockVotingEscrow, MockVoter, MockFactoryRegistry, MockLeafVoter} from "../Mocks.sol";

// Independent review 2 (pass 2, round 2) of 692caf3: stateful fuzzing of the recovery / handover / role state
// machine after the I-1 and I-10 rework and the L-2 role separation. Copied from the review's PoCs
// (sAERO/MigrationDocs/evidence/2026-10-26/stake-vault-review-2/poc/Review2Invariant.t.sol), extended for the
// review-2 fixes: an accept after the 30-day window (R2-4) is a violation, and the handler also sets reward
// recipients, which must never be a role (R2-3).
//   forge test --mc Review2InvariantTest

contract RecoveryHandler is Test {
    AeroStakeVault public vault;
    address[] public eoas; // key / keeper / depositor candidates, and callers
    address[] public contracts; // Safe and target candidates (some 0xEF)

    // Ghost mirror of the one pending recovery.
    bool public gActive;
    uint64 public gId;
    address public gTarget;
    address public gProposer;
    address public gConfirmer;
    uint256 public gConfirmedAt;
    address public gSafe;

    uint256 public violations;
    string public lastViolation;
    uint256 public accepted;
    uint256 public handovers;

    constructor(AeroStakeVault v, address[] memory e, address[] memory c) {
        vault = v;
        eoas = e;
        contracts = c;
        gSafe = v.safe();
    }

    function _pickAny(uint256 seed) internal view returns (address) {
        uint256 n = eoas.length + contracts.length + 3;
        uint256 i = seed % n;
        if (i < eoas.length) return eoas[i];
        i -= eoas.length;
        if (i < contracts.length) return contracts[i];
        i -= contracts.length;
        if (i == 0) return vault.safe();
        if (i == 1) return vault.recoveryKeyA();
        return vault.recoveryKeyB();
    }

    function _flag(string memory why) internal {
        ++violations;
        lastViolation = why;
    }

    function _checkSafeUnchanged(string memory where) internal {
        if (vault.safe() != gSafe) _flag(where);
    }

    function _key(uint256 seed) internal view returns (address) {
        return seed % 2 == 0 ? vault.recoveryKeyA() : vault.recoveryKeyB();
    }

    function propose(uint256 callerSeed, uint256 targetSeed) external {
        address caller = callerSeed % 5 == 0 ? _pickAny(callerSeed / 5) : _key(callerSeed / 5);
        address target = targetSeed % 3 == 0 ? _pickAny(targetSeed / 3) : contracts[(targetSeed / 3) % contracts.length];
        vm.prank(caller);
        try vault.proposeRecovery(target) {
            if (caller != vault.recoveryKeyA() && caller != vault.recoveryKeyB()) _flag("non-key proposed");
            gActive = true;
            gId = vault.recoveryNonce();
            gTarget = target;
            gProposer = caller;
            gConfirmer = address(0);
            gConfirmedAt = 0;
        } catch {}
        _checkSafeUnchanged("propose changed safe");
    }

    function confirm(uint256 callerSeed, uint256 targetSeed, uint64 idDelta, bool useLatest) external {
        address other = gProposer == vault.recoveryKeyA() ? vault.recoveryKeyB() : vault.recoveryKeyA();
        address caller = callerSeed % 4 == 0 ? _pickAny(callerSeed / 4) : other;
        address target = useLatest ? gTarget : _pickAny(targetSeed);
        uint64 id = useLatest ? gId : gId - uint64(bound(idDelta, 0, gId));
        vm.prank(caller);
        try vault.confirmRecovery(target, id) {
            if (!gActive || target != gTarget || id != gId || caller == gProposer || gConfirmedAt != 0) {
                _flag("bad confirm accepted");
            }
            if (caller != vault.recoveryKeyA() && caller != vault.recoveryKeyB()) _flag("non-key confirmed");
            gConfirmer = caller;
            gConfirmedAt = block.timestamp;
        } catch {}
        _checkSafeUnchanged("confirm changed safe");
    }

    function accept(uint256 callerSeed, uint256 warpBy, bool asTarget) external {
        vm.warp(block.timestamp + (warpBy % 3 == 0 ? bound(warpBy, 0, 20 days) : 14 days + warpBy % 2));
        address caller = asTarget ? gTarget : _pickAny(callerSeed);
        vm.prank(caller);
        try vault.acceptRecovery() {
            if (!gActive || caller != gTarget || gConfirmedAt == 0 || block.timestamp < gConfirmedAt + 14 days) {
                _flag("bad accept");
            }
            if (block.timestamp > gConfirmedAt + 44 days) _flag("accepted after the window lapsed");
            if (gConfirmer == gProposer || gConfirmer == address(0)) _flag("accepted without two keys");
            if (vault.safe() != gTarget) _flag("accept did not install target");
            gSafe = gTarget;
            gActive = false;
            ++accepted;
        } catch {
            _checkSafeUnchanged("failed accept changed safe");
        }
    }

    function cancel(uint256 callerSeed) external {
        if (callerSeed % 3 != 0) return;
        address caller = _pickAny(callerSeed / 3);
        vm.prank(caller);
        try vault.cancelRecovery() {
            if (caller != gSafe) _flag("non-safe cancelled");
            gActive = false;
        } catch {}
        _checkSafeUnchanged("cancel changed safe");
    }

    function rotateKeys(uint256 aSeed, uint256 bSeed, uint256 callerSeed) external {
        if (callerSeed % 5 > 1) return;
        address caller = callerSeed % 4 == 0 ? _pickAny(callerSeed) : vault.safe();
        address a = _pickAny(aSeed);
        address b = _pickAny(bSeed);
        vm.prank(caller);
        try vault.setRecoveryKeys(a, b) {
            if (caller != gSafe) _flag("non-safe rotated keys");
            gActive = false;
        } catch {}
        _checkSafeUnchanged("rotate changed safe");
    }

    function proposeSafe(uint256 targetSeed, uint256 callerSeed) external {
        address caller = callerSeed % 4 == 0 ? _pickAny(callerSeed) : vault.safe();
        address target = targetSeed % 7 == 0 ? address(0) : _pickAny(targetSeed);
        vm.prank(caller);
        try vault.proposeSafe(target) {
            if (caller != gSafe) _flag("non-safe proposed handover");
        } catch {}
        _checkSafeUnchanged("proposeSafe changed safe");
    }

    function acceptSafe(uint256 callerSeed, bool asPending) external {
        address pending = vault.pendingSafe();
        address caller = asPending ? pending : _pickAny(callerSeed);
        vm.prank(caller);
        try vault.acceptSafe() {
            if (caller != pending || pending == address(0)) _flag("bad handover");
            gSafe = caller;
            gActive = false;
            ++handovers;
        } catch {
            _checkSafeUnchanged("failed acceptSafe changed safe");
        }
    }

    function setKeeper(uint256 seed, uint256 callerSeed) external {
        address caller = callerSeed % 4 == 0 ? _pickAny(callerSeed) : vault.safe();
        address k = seed % 5 == 0 ? address(0) : _pickAny(seed);
        vm.prank(caller);
        try vault.setKeeper(k) {
            if (caller != gSafe) _flag("non-safe set keeper");
        } catch {}
        _checkSafeUnchanged("setKeeper changed safe");
    }

    function setRecipient(uint256 seed, bool onBase) external {
        address r = seed % 5 == 0 ? address(0) : _pickAny(seed);
        vm.prank(vault.safe());
        try vault.setRewardRecipient(onBase ? block.chainid : 1, r) {} catch {}
        _checkSafeUnchanged("setRecipient changed safe");
    }

    function setDepositor(uint256 seed, uint256 callerSeed) external {
        address caller = callerSeed % 4 == 0 ? _pickAny(callerSeed) : vault.safe();
        address d = seed % 5 == 0 ? address(0) : _pickAny(seed);
        vm.prank(caller);
        try vault.setDepositor(d) {
            if (caller != gSafe) _flag("non-safe set depositor");
        } catch {}
        _checkSafeUnchanged("setDepositor changed safe");
    }
}

contract Review2InvariantTest is Test {
    AeroStakeVault vault;
    RecoveryHandler handler;

    function setUp() public {
        MockVoter voter = new MockVoter();
        MockVotingEscrow ve = new MockVotingEscrow(address(voter));
        voter.setVe(ve);
        MockFactoryRegistry registry = new MockFactoryRegistry();
        MockLeafVoter leaf = new MockLeafVoter(address(registry));
        address[] memory e = new address[](5);
        for (uint256 i; i < 5; ++i) {
            e[i] = makeAddr(string.concat("eoa", vm.toString(i)));
        }
        address[] memory c = new address[](6);
        for (uint256 i; i < 4; ++i) {
            c[i] = address(new Dummy());
        }
        c[4] = makeAddr("delegated7702");
        vm.etch(c[4], abi.encodePacked(hex"ef0100", address(c[0])));
        c[5] = makeAddr("nativeAsset");
        vm.etch(c[5], hex"ef");
        vault = new AeroStakeVault(
            AeroStakeVault.Config({
                votingEscrow: address(ve),
                voter: address(voter),
                leafVoter: address(leaf),
                factoryRegistry: address(registry),
                primaryId: 1584,
                baseChainId: block.chainid,
                safe: c[0],
                recoveryKeyA: e[0],
                recoveryKeyB: e[1],
                keeper: e[2],
                gaugeCapBps: 10_000,
                maxMergeFeeBps: 100
            }),
            new AeroStakeVault.ChainLimitUpdate[](0)
        );
        handler = new RecoveryHandler(vault, e, c);
        targetContract(address(handler));
    }

    /// Reachability: the fuzzer must actually complete recoveries and handovers, or the invariants prove little.
    function afterInvariant() public {
        totalAccepted += handler.accepted();
        totalHandovers += handler.handovers();
        console2.log("recoveries accepted / handovers so far", totalAccepted, totalHandovers);
    }

    uint256 totalAccepted;
    uint256 totalHandovers;

    function _code0(address a) internal view returns (bool okContract) {
        bytes memory code = a.code;
        okContract = code.length > 0 && code[0] != 0xef;
    }

    function invariant_noGhostViolation() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());
        assertEq(vault.safe(), handler.gSafe());
    }

    function invariant_rolesSeparateAndSafeIsAContract() public view {
        address s = vault.safe();
        address a = vault.recoveryKeyA();
        address b = vault.recoveryKeyB();
        address k = vault.keeper();
        address d = vault.depositor();
        assertTrue(_code0(s), "safe is a non-0xEF contract");
        assertTrue(a != address(0) && b != address(0) && a != b);
        assertTrue(s != a && s != b);
        if (k != address(0)) assertTrue(k != s && k != a && k != b && k != d);
        if (d != address(0)) assertTrue(d != s && d != a && d != b);
        // R2-3: no role is ever a reward recipient, whatever the order of calls.
        for (uint256 i; i < 2; ++i) {
            address r = vault.rewardRecipient(i == 0 ? block.chainid : 1);
            if (r != address(0)) assertTrue(r != a && r != b && r != k && r != d, "a role is a reward recipient");
        }
        address p = vault.pendingSafe();
        if (p != address(0)) assertTrue(p != a && p != b && p != s);
        (address t,, address proposer, uint64 confirmedAt) = vault.recovery();
        if (t != address(0)) {
            assertTrue(t != a && t != b && t != s, "target is not a key or the safe");
            assertTrue(proposer == a || proposer == b, "proposer is a current key");
            assertLe(confirmedAt, block.timestamp);
        }
    }
}
