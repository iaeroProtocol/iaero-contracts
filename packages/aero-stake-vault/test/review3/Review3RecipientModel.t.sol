// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {AeroStakeVault} from "../../src/AeroStakeVault.sol";
import {Dummy, MockVotingEscrow, MockVoter, MockFactoryRegistry, MockLeafVoter} from "../Mocks.sol";

// Review 3 (confirmation of 9c4adc4): `recipientChains` and the R2-3 role/recipient separation, fuzzed against a
// reference model. The handler predicts, for every call, whether the vault must accept or refuse it (a wrong refusal
// would brick a rotation; a wrong acceptance would let a role become a recipient), and the invariants compare every
// counter and every recipient slot with the model. Adopted unchanged as a regression suite.
//   forge test --mc Review3RecipientModelTest

contract RecipientModelHandler is Test {
    AeroStakeVault public vault;
    address[] public pool; // every address the fuzzer uses (EOAs, contracts, 0)
    uint256[] public chainIds; // chain ids the fuzzer uses, including 0 and one huge id

    mapping(uint256 => address) public mRecipient; // model: chain -> recipient
    mapping(address => uint256) public mCount; // model: address -> chains paying it

    uint256 public violations;
    string public lastViolation;
    uint256 public okSetRecipient;
    uint256 public okRoleSet;
    uint256 public refusedRoleSetForRecipient;
    uint256 public safeChanges;

    constructor(AeroStakeVault v, address[] memory p, uint256[] memory c) {
        vault = v;
        pool = p;
        chainIds = c;
    }

    function poolLength() external view returns (uint256) {
        return pool.length;
    }

    function chainLength() external view returns (uint256) {
        return chainIds.length;
    }

    function _flag(string memory why) internal {
        ++violations;
        lastViolation = why;
    }

    function _pick(uint256 seed) internal view returns (address) {
        // Bias towards the live roles and the Safe, so the conflict branches are hit often.
        uint256 r = seed % 10;
        if (r == 0) return vault.keeper();
        if (r == 1) return vault.recoveryKeyA();
        if (r == 2) return vault.recoveryKeyB();
        if (r == 3) return vault.depositor();
        if (r == 4) return vault.safe();
        return pool[(seed / 10) % pool.length];
    }

    function _isRole(address a) internal view returns (bool) {
        return a != address(0)
            && (a == vault.keeper() || a == vault.recoveryKeyA() || a == vault.recoveryKeyB() || a == vault.depositor());
    }

    function _separate(address s, address a, address b, address k, address d) internal pure returns (bool) {
        address[5] memory r = [s, a, b, k, d];
        for (uint256 i; i < 5; ++i) {
            if (r[i] == address(0)) continue;
            for (uint256 j = i + 1; j < 5; ++j) {
                if (r[i] == r[j]) return false;
            }
        }
        return true;
    }

    function _notRecipient(address a) internal view returns (bool) {
        return a == address(0) || mCount[a] == 0;
    }

    function setRecipient(uint256 chainSeed, uint256 addrSeed, bool zero) external {
        uint256 chainId = chainIds[chainSeed % chainIds.length];
        address r = zero ? address(0) : _pick(addrSeed);
        bool expectOk = chainId != 0 && (r == address(0) || !_isRole(r));
        address s = vault.safe();
        vm.prank(s);
        try vault.setRewardRecipient(chainId, r) {
            if (!expectOk) _flag("setRewardRecipient accepted a role or chain 0");
            address old = mRecipient[chainId];
            if (old != address(0)) --mCount[old];
            if (r != address(0)) ++mCount[r];
            mRecipient[chainId] = r;
            ++okSetRecipient;
        } catch {
            if (expectOk) _flag("setRewardRecipient wrongly refused");
        }
    }

    function setKeeper(uint256 seed, bool zero) external {
        address k = zero ? address(0) : _pick(seed);
        bool expectOk = _separate(vault.safe(), vault.recoveryKeyA(), vault.recoveryKeyB(), k, vault.depositor())
            && _notRecipient(k);
        bool recipientOnly = _separate(vault.safe(), vault.recoveryKeyA(), vault.recoveryKeyB(), k, vault.depositor())
            && !_notRecipient(k);
        vm.prank(vault.safe());
        try vault.setKeeper(k) {
            if (!expectOk) _flag("setKeeper accepted a recipient or a role clash");
            ++okRoleSet;
        } catch {
            if (expectOk) _flag("setKeeper wrongly refused");
            if (recipientOnly) ++refusedRoleSetForRecipient;
        }
    }

    function setDepositor(uint256 seed, bool zero) external {
        address d = zero ? address(0) : _pick(seed);
        bool expectOk =
            _separate(vault.safe(), vault.recoveryKeyA(), vault.recoveryKeyB(), vault.keeper(), d) && _notRecipient(d);
        vm.prank(vault.safe());
        try vault.setDepositor(d) {
            if (!expectOk) _flag("setDepositor accepted a recipient or a role clash");
            ++okRoleSet;
        } catch {
            if (expectOk) _flag("setDepositor wrongly refused");
        }
    }

    function setKeys(uint256 aSeed, uint256 bSeed) external {
        address a = _pick(aSeed);
        address b = _pick(bSeed);
        address p = vault.pendingSafe();
        bool expectOk = a != address(0) && b != address(0) && a != b
            && _separate(vault.safe(), a, b, vault.keeper(), vault.depositor()) && _notRecipient(a) && _notRecipient(b)
            && a != p && b != p;
        vm.prank(vault.safe());
        try vault.setRecoveryKeys(a, b) {
            if (!expectOk) _flag("setRecoveryKeys accepted a recipient or a role clash");
            ++okRoleSet;
        } catch {
            if (expectOk) _flag("setRecoveryKeys wrongly refused");
        }
    }

    /// Hand the Safe over (normal path), or recover it (keys path); the counters must not care who the Safe is.
    function changeSafe(uint256 seed, bool viaRecovery) external {
        address target = pool[seed % pool.length];
        if (target.code.length == 0) return;
        if (viaRecovery) {
            vm.prank(vault.recoveryKeyA());
            try vault.proposeRecovery(target) {}
            catch {
                return;
            }
            uint64 id = vault.recoveryNonce();
            vm.prank(vault.recoveryKeyB());
            vault.confirmRecovery(target, id);
            vm.warp(block.timestamp + 14 days + (seed % (30 days)));
            vm.prank(target);
            vault.acceptRecovery();
        } else {
            vm.prank(vault.safe());
            try vault.proposeSafe(target) {}
            catch {
                return;
            }
            vm.prank(target);
            vault.acceptSafe();
        }
        if (vault.safe() != target) _flag("safe change failed");
        ++safeChanges;
    }
}

contract Review3RecipientModelTest is Test {
    AeroStakeVault vault;
    RecipientModelHandler handler;

    function setUp() public {
        MockVoter voter = new MockVoter();
        MockVotingEscrow ve = new MockVotingEscrow(address(voter));
        voter.setVe(ve);
        MockFactoryRegistry registry = new MockFactoryRegistry();
        MockLeafVoter leaf = new MockLeafVoter(address(registry));
        address[] memory p = new address[](11);
        for (uint256 i; i < 6; ++i) {
            p[i] = makeAddr(string.concat("eoa", vm.toString(i)));
        }
        for (uint256 i; i < 4; ++i) {
            p[6 + i] = address(new Dummy());
        }
        p[10] = address(0);
        uint256[] memory c = new uint256[](7);
        (c[0], c[1], c[2], c[3], c[4], c[5], c[6]) = (0, block.chainid, 1, 10, 42_161, 4663, type(uint256).max);
        vault = new AeroStakeVault(
            AeroStakeVault.Config({
                votingEscrow: address(ve),
                voter: address(voter),
                leafVoter: address(leaf),
                factoryRegistry: address(registry),
                primaryId: 1584,
                baseChainId: block.chainid,
                safe: p[6],
                recoveryKeyA: p[0],
                recoveryKeyB: p[1],
                keeper: p[2],
                gaugeCapBps: 10_000,
                maxMergeFeeBps: 100
            }),
            new AeroStakeVault.ChainLimitUpdate[](0)
        );
        handler = new RecipientModelHandler(vault, p, c);
        targetContract(address(handler));
    }

    function afterInvariant() public view {
        console2.log("setRecipient ok / role sets ok", handler.okSetRecipient(), handler.okRoleSet());
        console2.log(
            "role sets refused for recipient / safe changes",
            handler.refusedRoleSetForRecipient(),
            handler.safeChanges()
        );
    }

    function invariant_noModelViolation() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());
    }

    /// recipientChains(x) == |{c : rewardRecipient(c) == x}| for every address, and every slot equals the model.
    function invariant_countersMatchModel() public view {
        uint256 nAddr = handler.poolLength();
        uint256 nChain = handler.chainLength();
        address[5] memory roles =
            [vault.safe(), vault.recoveryKeyA(), vault.recoveryKeyB(), vault.keeper(), vault.depositor()];
        for (uint256 i; i < nAddr + 5; ++i) {
            address a = i < nAddr ? handler.pool(i) : roles[i - nAddr];
            uint256 real;
            for (uint256 j; j < nChain; ++j) {
                if (a != address(0) && vault.rewardRecipient(handler.chainIds(j)) == a) ++real;
            }
            assertEq(vault.recipientChains(a), a == address(0) ? 0 : real, "recipientChains drifted from the slots");
            assertEq(vault.recipientChains(a), handler.mCount(a), "recipientChains drifted from the model");
        }
        for (uint256 j; j < nChain; ++j) {
            uint256 c = handler.chainIds(j);
            address r = vault.rewardRecipient(c);
            assertEq(r, handler.mRecipient(c), "recipient slot differs from the model");
            if (r != address(0)) {
                assertTrue(
                    r != vault.keeper() && r != vault.recoveryKeyA() && r != vault.recoveryKeyB()
                        && r != vault.depositor(),
                    "a role is a reward recipient"
                );
            }
        }
        assertEq(vault.rewardRecipient(0), address(0), "chain 0 has a recipient");
    }
}
