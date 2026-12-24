// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {AeroStakeVault} from "../../src/AeroStakeVault.sol";
import {IVoter, ILeafVoter} from "../../src/interfaces/IAero.sol";
import {Dummy, MockVotingEscrow, MockVoter, MockFactoryRegistry, MockLeafVoter, MockVPM} from "../Mocks.sol";

/// The independent review's unit PoCs (sAERO/MigrationDocs/evidence/2026-10-26/stake-vault-review-1/poc/
/// ReviewUnit.t.sol, against 50592a2), turned into regression tests. Each now asserts the fixed behaviour, except
/// R-L4 (review L-3), which the owner deferred on 26 Oct and which still documents the current behaviour; and R-I2,
/// which is arithmetic the keeper must respect, not a defect.
///   forge test --mc ReviewRegressionUnitTest -vv
contract ReviewRegressionUnitTest is Test {
    uint256 constant PRIMARY = 1584;
    uint256 constant SECOND = 2001;
    uint256 constant THIRD = 2002;
    uint256 constant ETH = 1;
    uint256 constant RH = 4663;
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
    address stranger = makeAddr("stranger");
    address dep = makeAddr("depositor");
    address recipientEth = makeAddr("ethLeafVault");
    address[] gauges;
    address DEALLOC;

    function setUp() public {
        BASE = block.chainid;
        voter = new MockVoter();
        ve = new MockVotingEscrow(address(voter));
        voter.setVe(ve);
        registry = new MockFactoryRegistry();
        leaf = new MockLeafVoter(address(registry));
        safe = address(new Dummy());
        vault = new AeroStakeVault(_config(keeper), _limits());
        DEALLOC = vault.DEALLOC_GAUGE();
        for (uint256 i; i < 10; ++i) {
            address g = address(uint160(0x1000 + i));
            gauges.push(g);
            registry.setGauge(g, address(uint160(0x9000 + i)), 1e18);
            leaf.setActivated(g, true);
        }
        ve.mint(safe, PRIMARY, 1000e18);
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), PRIMARY);
        voter.setCommitted(PRIMARY, 1000e18);
        voter.setBooking(PRIMARY, BASE, 850e18);
        voter.setBooking(PRIMARY, ETH, 100e18);
        voter.setBooking(PRIMARY, RH, 50e18);
        vm.deal(keeper, 10 ether);
    }

    function _limits() internal view returns (AeroStakeVault.ChainLimitUpdate[] memory l) {
        l = new AeroStakeVault.ChainLimitUpdate[](3);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: ETH,
            allowed: true,
            minBps: 0,
            maxBps: 3000,
            minGasLimit: 1,
            emergencyMinGasLimit: 1
        });
        l[1] = AeroStakeVault.ChainLimitUpdate({
            chainId: RH,
            allowed: true,
            minBps: 0,
            maxBps: 2000,
            minGasLimit: 1,
            emergencyMinGasLimit: 1
        });
        l[2] = AeroStakeVault.ChainLimitUpdate({
            chainId: block.chainid,
            allowed: true,
            minBps: 6000,
            maxBps: 10000,
            minGasLimit: 0,
            emergencyMinGasLimit: 0
        });
    }

    function _config(address k) internal view returns (AeroStakeVault.Config memory) {
        return AeroStakeVault.Config({
            votingEscrow: address(ve),
            voter: address(voter),
            leafVoter: address(leaf),
            factoryRegistry: address(registry),
            primaryId: PRIMARY,
            baseChainId: block.chainid,
            safe: safe,
            recoveryKeyA: keyA,
            recoveryKeyB: keyB,
            keeper: k,
            gaugeCapBps: 2000,
            maxMergeFeeBps: 100
        });
    }

    function _glAmounts(uint256[] memory amounts) internal view returns (IVoter.GaugeAllocation[] memory g) {
        g = new IVoter.GaugeAllocation[](amounts.length);
        for (uint256 i; i < amounts.length; ++i) {
            g[i] = IVoter.GaugeAllocation({gauge: gauges[i], allocated: uint128(amounts[i]), data: ""});
        }
    }

    /// R-L3 (review L-2), fixed: the hot keeper key cannot also be a recovery key or the depositor, by any route.
    function test_RL3_keeperCannotAlsoBeARecoveryKey() public {
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, keyA));
        new AeroStakeVault(_config(keyA), new AeroStakeVault.ChainLimitUpdate[](0));
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, keyB));
        vault.setKeeper(keyB);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, keeper));
        vault.setRecoveryKeys(keeper, keyB);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, keeper));
        vault.setDepositor(keeper);
        // The keeper cannot propose a new Safe.
        address evilSafe = address(new Dummy());
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotRecoveryKey.selector);
        vault.proposeRecovery(evilSafe);
    }

    /// R-I1, fixed: a confirmation for a vetoed proposal cannot arm the re-proposal of the same Safe.
    function test_RI1_staleConfirmationCannotArmAReproposal() public {
        address x = address(new Dummy());
        vm.prank(keyA);
        vault.proposeRecovery(x);
        uint64 first = vault.recoveryNonce();
        vm.prank(safe);
        vault.cancelRecovery(); // the Safe's veto
        vm.prank(keyA);
        vault.proposeRecovery(x); // same target again
        uint64 second = vault.recoveryNonce();
        vm.prank(keyB); // B's tx built for the first proposal
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryMismatch.selector, x, second));
        vault.confirmRecovery(x, first);
        (,,, uint64 confirmedAt) = vault.recovery();
        assertEq(confirmedAt, 0, "the vetoed target is not armed");
    }

    /// R-I2, unchanged (documented): at a 20% cap a 5-gauge list fails unless the chain total divides by 5, so the
    /// keeper uses at least 6 gauges whenever a 20% cap is set (the deploy default is no cap).
    function test_RI2_fiveGaugesAtTwentyPercentNeedDivisibleTotal() public {
        uint256 total = 100e18 + 1;
        voter.setBooking(PRIMARY, ETH, uint128(total));
        uint256 q = total / 5;
        uint256[] memory a = new uint256[](5);
        a[0] = q + 1;
        for (uint256 i = 1; i < 5; ++i) {
            a[i] = q;
        }
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.GaugeOverCap.selector);
        vault.allocateGauges(PRIMARY, ETH, _glAmounts(a), 1);
        uint256[] memory b = new uint256[](6);
        uint256 r = total / 6;
        for (uint256 i; i < 6; ++i) {
            b[i] = r;
        }
        b[0] += total - r * 6;
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, ETH, _glAmounts(b), 1);
        assertEq(uint256(242670277838336120988626) % 5, 1); // #1584's live Robinhood booking at block 53,100,538
    }

    /// R-L4 (review L-3), DEFERRED by the owner on 26 Oct until Aero's merge behaviour is known (it may claim the
    /// source's rewards itself). Still documents the current behaviour: rewards on an emptied merge source, or on a
    /// stake forced in with transferFrom, need a Safe rescue round trip.
    function test_RL4_ownedButNotHeldStakesStillNeedARescue() public {
        vm.prank(safe);
        vault.setRewardRecipient(ETH, recipientEth);
        vm.prank(safe);
        vault.setDepositor(dep);
        ve.mint(dep, SECOND, 100e18);
        vm.prank(dep);
        ve.safeTransferFrom(dep, address(vault), SECOND);
        MockVPM m = new MockVPM(ve);
        vm.prank(safe);
        vault.setVpm(address(m));
        vm.prank(keeper);
        vault.merge(SECOND, 100e18, 100e18);
        assertEq(ve.ownerOf(SECOND), address(vault));
        assertFalse(vault.isHeld(SECOND));
        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](1);
        p[0].chainId = ETH;
        p[0].recipient = recipientEth;
        p[0].gasLimit = 1;
        p[0].feeClaims = new ILeafVoter.FeeClaim[](1);
        p[0].feeClaims[0] = ILeafVoter.FeeClaim({votingRewardsManager: address(0xBEEF), maxCheckpoints: 10});
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, SECOND));
        vault.claimRewards(SECOND, p);
        ve.mint(stranger, THIRD, 50e18);
        vm.prank(stranger);
        ve.transferFrom(stranger, address(vault), THIRD);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, THIRD));
        vault.claimRewards(THIRD, p);
        // The round trip that remains: the Safe rescues, claims as owner, and sends it back.
        vm.prank(safe);
        vault.rescueNFT(SECOND);
        assertEq(ve.ownerOf(SECOND), safe);
    }

    /// R-I3, fixed: an EIP-7702 delegated EOA cannot become the Safe.
    function test_RI3_delegatedEoaCannotBecomeTheSafe() public {
        address eoa = makeAddr("singleKeyEoa");
        vm.etch(eoa, abi.encodePacked(hex"ef0100", address(0x1234)));
        assertEq(eoa.code.length, 23);
        vm.prank(keyA);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, eoa));
        vault.proposeRecovery(eoa);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, eoa));
        vault.proposeSafe(eoa);
        assertEq(vault.safe(), safe);
    }

    /// R-I4, fixed: the merge fee ceiling cannot be set above 5%, so a 90% fee can never be accepted.
    function test_RI4_mergeFeeCeilingCannotExceedFivePercent() public {
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(2000, 10_000);
        vm.prank(safe);
        vault.setGlobalLimits(2000, 500);
        vm.prank(safe);
        vault.setDepositor(dep);
        ve.mint(dep, SECOND, 100e18);
        vm.prank(dep);
        ve.safeTransferFrom(dep, address(vault), SECOND);
        MockVPM m = new MockVPM(ve);
        m.setFeePips(900_000); // 90% fee
        vm.prank(safe);
        vault.setVpm(address(m));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.MergeShortfall.selector, 10e18));
        vault.merge(SECOND, 100e18, 0);
        assertEq(ve.staked(PRIMARY).amount, 1000e18);
        assertEq(ve.staked(SECOND).amount, 100e18);
    }

    /// I-10, fixed: the recovery target must itself accept; a wrong target never takes over.
    function test_RI10_onlyTheTargetCompletesRecovery() public {
        address target = address(new Dummy());
        vm.prank(keyA);
        vault.proposeRecovery(target);
        uint64 id = vault.recoveryNonce();
        vm.prank(keyB);
        vault.confirmRecovery(target, id);
        vm.warp(block.timestamp + 14 days);
        vm.prank(keyA);
        vm.expectRevert(AeroStakeVault.NotRecoveryTarget.selector);
        vault.acceptRecovery();
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.NotRecoveryTarget.selector);
        vault.acceptRecovery();
        assertEq(vault.safe(), safe, "until the target acts, nothing changes");
        // The Safe can still cancel at this point.
        vm.prank(safe);
        vault.cancelRecovery();
        vm.prank(target);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.acceptRecovery();
    }
}
