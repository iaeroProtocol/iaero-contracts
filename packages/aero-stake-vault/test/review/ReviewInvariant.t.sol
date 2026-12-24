// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {AeroStakeVault} from "../../src/AeroStakeVault.sol";
import {IVoter} from "../../src/interfaces/IAero.sol";
import {Dummy, MockVotingEscrow, MockVoter, MockFactoryRegistry, MockLeafVoter, MockVPM} from "../Mocks.sol";

// Independent review (pass 2): stateful invariants on the builder's mocks. Copied from the review's PoCs
// (sAERO/MigrationDocs/evidence/2026-10-26/stake-vault-review-1/poc/ReviewInvariant.t.sol); the only change is the
// new `minGasLimit` field of ChainLimitUpdate. Random sequences of deposits, forced
// transfers, rescues, merges (honest VPM, random fee up to the ceiling, plus hostile modes), keeper votes and Safe
// re-sends. Expected to PASS (these are the properties the design claims).
//   forge test --mc ReviewInvariantTest

contract Handler is Test {
    AeroStakeVault public vault;
    MockVotingEscrow public ve;
    MockVoter public voter;
    MockVPM public vpm;
    address public safe;
    address public keeper;
    address public dep;
    address public stranger = address(0xBAD);
    uint256 public constant PRIMARY = 1584;
    uint256 public nextId = 5000;
    uint256[] public allIds;
    uint256 public lastPrimary;
    address[] public gaugeList;

    constructor(
        AeroStakeVault v,
        MockVotingEscrow e,
        MockVoter vo,
        MockVPM m,
        address s,
        address k,
        address d,
        address[] memory gs
    ) {
        vault = v;
        ve = e;
        voter = vo;
        vpm = m;
        safe = s;
        keeper = k;
        dep = d;
        gaugeList = gs;
        allIds.push(PRIMARY);
        lastPrimary = ve.staked(PRIMARY).amount;
    }

    function allIdsLength() external view returns (uint256) {
        return allIds.length;
    }

    function deposit(uint128 amount) external {
        amount = uint128(bound(amount, 1e18, 1e24));
        uint256 id = ++nextId;
        ve.mint(dep, id, amount);
        allIds.push(id);
        vm.prank(dep);
        ve.safeTransferFrom(dep, address(vault), id);
    }

    function forceIn(uint128 amount) external {
        amount = uint128(bound(amount, 1e18, 1e24));
        uint256 id = ++nextId;
        ve.mint(stranger, id, amount);
        allIds.push(id);
        vm.prank(stranger);
        ve.transferFrom(stranger, address(vault), id);
    }

    function rescue(uint256 seed) external {
        uint256 id = allIds[seed % allIds.length];
        if (ve.ownerOf(id) != address(vault)) return;
        if (id == PRIMARY) return; // keep the primary in to exercise merges
        vm.prank(safe);
        vault.rescueNFT(id);
    }

    function resend(uint256 seed) external {
        uint256 id = allIds[seed % allIds.length];
        if (ve.ownerOf(id) != safe) return;
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), id);
    }

    function merge(uint256 seed, uint128 part, uint256 feePips, uint8 modeRaw) external {
        uint256[] memory held = vault.heldTokenIds();
        if (held.length < 2) return;
        uint256 id = held[seed % held.length];
        if (id == PRIMARY) return;
        uint128 amt = ve.staked(id).amount;
        if (amt == 0) return;
        part = uint128(bound(part, 1, amt));
        vpm.setFeePips(bound(feePips, 0, 20_000)); // up to 2%: half of these must be refused (ceiling 1%)
        vpm.setMode(MockVPM.Mode(bound(modeRaw, 0, 2)), stranger); // Honest, StealNft, Drain
        vm.prank(keeper);
        try vault.merge(id, part, 0) {} catch {}
        vpm.setMode(MockVPM.Mode.Honest, address(0));
    }

    function vote(uint256 seed) external {
        uint256[] memory held = vault.heldTokenIds();
        if (held.length == 0) return;
        uint256 id = held[seed % held.length];
        IVoter.GaugeAllocation[] memory g = new IVoter.GaugeAllocation[](5);
        for (uint256 i; i < 5; ++i) {
            g[i] = IVoter.GaugeAllocation({gauge: gaugeList[i], allocated: 1e18, data: ""});
        }
        vm.prank(keeper);
        try vault.allocateGauges(id, block.chainid, g, 0) {} catch {}
    }

    function trackPrimary() external {
        lastPrimary = ve.staked(PRIMARY).amount;
    }
}

contract ReviewInvariantTest is Test {
    MockVotingEscrow ve;
    MockVoter voter;
    MockFactoryRegistry registry;
    MockLeafVoter leaf;
    AeroStakeVault vault;
    MockVPM vpm;
    Handler h;
    address safe;
    uint256 primaryFloor;

    function setUp() public {
        voter = new MockVoter();
        ve = new MockVotingEscrow(address(voter));
        voter.setVe(ve);
        registry = new MockFactoryRegistry();
        leaf = new MockLeafVoter(address(registry));
        safe = address(new Dummy());
        address keeper = makeAddr("keeper");
        address dep = makeAddr("dep");
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: block.chainid,
            allowed: true,
            minBps: 6000,
            maxBps: 10000,
            minGasLimit: 0,
            emergencyMinGasLimit: 0
        });
        vault = new AeroStakeVault(
            AeroStakeVault.Config({
                votingEscrow: address(ve),
                voter: address(voter),
                leafVoter: address(leaf),
                factoryRegistry: address(registry),
                primaryId: 1584,
                baseChainId: block.chainid,
                safe: safe,
                recoveryKeyA: makeAddr("keyA"),
                recoveryKeyB: makeAddr("keyB"),
                keeper: keeper,
                gaugeCapBps: 2000,
                maxMergeFeeBps: 100
            }),
            l
        );
        address[] memory gs = new address[](5);
        for (uint256 i; i < 5; ++i) {
            gs[i] = address(uint160(0x1000 + i));
            registry.setGauge(gs[i], address(uint160(0x9000 + i)), 1e18);
            leaf.setActivated(gs[i], true);
        }
        ve.mint(safe, 1584, 1000e18);
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), 1584);
        vpm = new MockVPM(ve);
        vm.prank(safe);
        vault.setVpm(address(vpm));
        vm.prank(safe);
        vault.setDepositor(dep);
        h = new Handler(vault, ve, voter, vpm, safe, keeper, dep, gs);
        primaryFloor = 1000e18;
        targetContract(address(h));
    }

    /// Every held stake is owned by the vault, the held set has no duplicates, and isHeld matches it.
    function invariant_heldSetConsistent() public view {
        uint256[] memory held = vault.heldTokenIds();
        for (uint256 i; i < held.length; ++i) {
            assertEq(ve.ownerOf(held[i]), address(vault), "held but not owned");
            assertTrue(vault.isHeld(held[i]));
            for (uint256 j = i + 1; j < held.length; ++j) {
                assertTrue(held[i] != held[j], "duplicate");
            }
        }
    }

    /// No vault-owned stake carries an approval between calls; stakes never leave except to the Safe.
    function invariant_noStandingApprovalAndOnlySafeExits() public view {
        uint256 n = h.allIdsLength();
        for (uint256 i; i < n; ++i) {
            uint256 id = h.allIds(i);
            address o = ve.ownerOf(id);
            if (o == address(vault)) assertEq(ve.getApproved(id), address(0), "standing approval");
            assertTrue(o == address(vault) || o == safe, "stake left to a third party");
        }
    }

    /// The primary never shrinks and the vault never holds ETH.
    function invariant_primaryMonotoneNoEth() public view {
        assertGe(ve.staked(1584).amount, primaryFloor);
        assertEq(address(vault).balance, 0);
    }
}
