// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {DepositTestBase} from "./DepositTestBase.sol";
import {AeroStakeDeposit} from "../src/AeroStakeDeposit.sol";
import {AeroStakeVault} from "./vendor/vault/AeroStakeVault.sol";
import {
    MockAero,
    MockMintable,
    MockVoter,
    MockVotingEscrow,
    MockLeafVoter,
    MockLegacyVault,
    SafeStandIn,
    V5Reference
} from "./mocks/Mocks.sol";

struct Wiring {
    AeroStakeDeposit dep;
    AeroStakeVault vault;
    MockVotingEscrow ve;
    MockVoter voter;
    MockLeafVoter leaf;
    MockAero aero;
    MockMintable iaero;
    MockMintable liq;
    MockLegacyVault legacy;
    SafeStandIn safe;
    address liqHolder;
}

/// Drives random deposits, stray transfers, Safe rescues and re-deposit attempts, predecessor (V5) mints, LIQ burns,
/// pauses and time, and checks every deposit against V5Reference and the intake rules as it goes.
contract DepositHandler is Test {
    uint256 constant LIQ_CAP = 100_000_000e18;
    uint256 constant BASE = 8453;
    uint256 constant ETH = 1;
    uint256 constant RH = 4663;
    uint256 constant OP = 10;

    AeroStakeDeposit public dep;
    AeroStakeVault public vault;
    MockVotingEscrow public ve;
    MockVoter public voter;
    MockLeafVoter public leaf;
    MockAero public aero;
    MockMintable public iaero;
    MockMintable public liq;
    MockLegacyVault public legacy;
    SafeStandIn public safe;
    address public safeOwner;
    address public liqHolder;

    address[] public users;
    uint256[] public creditedIds;
    mapping(uint256 => uint256) public creditedAmount;
    uint256[] public strayIds;

    uint256 public ghostPrincipal;
    uint256 public ghostIAeroTreasury;
    uint256 public ghostLiq;
    uint256 public scheduleViolations;
    uint256 public intakeViolations;
    uint256 public reCredits;
    uint256 public deposits;

    constructor(Wiring memory w, address owner_) {
        safeOwner = owner_;
        dep = w.dep;
        vault = w.vault;
        ve = w.ve;
        voter = w.voter;
        leaf = w.leaf;
        aero = w.aero;
        iaero = w.iaero;
        liq = w.liq;
        legacy = w.legacy;
        safe = w.safe;
        liqHolder = w.liqHolder;
        for (uint256 i; i < 4; ++i) {
            users.push(makeAddr(string(abi.encodePacked("user", vm.toString(i)))));
        }
    }

    // ------------------------------------------------------------------ deposits

    function depositAero(uint256 userSeed, uint256 amountSeed, bool withMin) external {
        address u = users[userSeed % users.length];
        uint256 amount = bound(amountSeed, 0, 10_000_001e18);
        aero.mint(u, amount);
        vm.prank(u);
        aero.approve(address(dep), amount);
        bool inRange = amount >= 1e18 && amount <= 10_000_000e18;
        V5Reference.Out memory r = V5Reference.deposit(amount, dep.totalLIQMinted(), liq.totalSupply(), LIQ_CAP);
        uint256 minLiq = withMin ? r.liqToUser : 0;
        Snap memory before_ = _snap(u);
        vm.prank(u);
        try dep.depositAero(amount, minLiq) returns (uint256 id) {
            if (!inRange || dep.paused() || r.reverts) ++intakeViolations;
            _checkMint(u, before_, r);
            _credit(id, amount);
        } catch {
            if (inRange && !dep.paused() && !r.reverts) ++intakeViolations;
        }
    }

    /// shape: 0 permanent, 1 live decaying, 2 expired. booking: 0 none, 1 Base, 2 Ethereum + Robinhood, 3 OP (closed).
    function depositStake(
        uint256 userSeed,
        uint256 amountSeed,
        uint8 shape,
        uint8 booking,
        bool setOperator,
        bool approveIt
    ) external {
        address u = users[userSeed % users.length];
        uint128 amount = uint128(bound(amountSeed, 0.5e18, 5_000_000e18));
        shape %= 3;
        booking %= 4;
        uint256 id = ve.tokenId() + 1;
        uint48 end = shape == 0 ? 0 : (shape == 1 ? uint48(block.timestamp + 1 weeks) : uint48(block.timestamp));
        ve.mintStake(u, id, amount, end, shape == 0);
        if (booking == 1) voter.book(id, BASE, amount / 2);
        if (booking == 2) {
            voter.book(id, ETH, amount / 3);
            voter.book(id, RH, amount / 3);
        }
        if (booking == 3) voter.book(id, OP, 1);
        if (setOperator) leaf.setOperator(id, u);
        if (approveIt) {
            vm.prank(u);
            ve.approve(address(dep), id);
        }
        // A live stake must hold at least MIN_STAKE_DEPOSIT, 5,000 AERO (owner ruling 31 Oct).
        bool acceptable = amount >= 5_000e18 && shape != 2 && booking != 3 && !setOperator && approveIt;
        V5Reference.Out memory r = V5Reference.deposit(amount, dep.totalLIQMinted(), liq.totalSupply(), LIQ_CAP);
        Snap memory before_ = _snap(u);
        vm.prank(u);
        try dep.depositStake(id, 0) {
            if (!acceptable || dep.paused() || r.reverts) ++intakeViolations;
            if (!ve.staked(id).isPermanent) ++intakeViolations;
            _checkMint(u, before_, r);
            _credit(id, amount);
        } catch {
            if (acceptable && !dep.paused() && !r.reverts) ++intakeViolations;
        }
    }

    // ------------------------------------------------------------------ Safe

    function strayTransfer(uint256 userSeed, uint256 amountSeed) external {
        address u = users[userSeed % users.length];
        uint256 id = ve.tokenId() + 1;
        ve.mintStake(u, id, uint128(bound(amountSeed, 1e18, 1_000_000e18)), 0, true);
        vm.prank(u);
        ve.transferFrom(u, address(dep), id);
        strayIds.push(id);
    }

    function sweep() external {
        if (strayIds.length == 0) return;
        uint256 id = strayIds[strayIds.length - 1];
        vm.prank(safeOwner);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.sweepStake, (id)));
        strayIds.pop();
    }

    /// The Safe rescues a credited stake and tries to deposit it (must fail: SafeCannotDeposit); it hands it to a user,
    /// who tries too (must fail: AlreadyCredited); the user gives it back and the Safe returns it to the vault.
    function rescueAndRetry(uint256 idx, uint256 userSeed) external {
        if (creditedIds.length == 0) return;
        uint256 id = creditedIds[idx % creditedIds.length];
        address u = users[userSeed % users.length];
        vm.startPrank(safeOwner);
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.rescueNFT, (id)));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.approve, (address(dep), id)));
        try safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.depositStake, (id, 0))) {
            ++reCredits;
        } catch {}
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.transferFrom, (address(safe), u, id)));
        vm.stopPrank();
        vm.startPrank(u);
        ve.approve(address(dep), id);
        try dep.depositStake(id, 0) {
            ++reCredits;
        } catch {}
        ve.transferFrom(u, address(safe), id);
        vm.stopPrank();
        vm.prank(safeOwner);
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.safeTransferFrom, (address(safe), address(vault), id)));
    }

    /// Review 3: the Safe can block only stakes it or the vault holds. It blocks a fresh stake of its own (a protocol
    /// stake) or a credited one in the vault, and trying to block a user's stake must revert. A blocked stake later
    /// handed to a user cannot be deposited. Blocking mints nothing (the iAERO invariant).
    function blockAndTry(uint256 userSeed, uint256 amountSeed, bool credited_) external {
        address u = users[userSeed % users.length];
        uint256[] memory ids = new uint256[](1);
        if (credited_ && creditedIds.length != 0) {
            ids[0] = creditedIds[amountSeed % creditedIds.length];
            vm.prank(safeOwner);
            safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
            return;
        }
        // A user's own stake cannot be blocked.
        uint256 theirs = ve.tokenId() + 1;
        ve.mintStake(u, theirs, uint128(bound(amountSeed, 1e18, 1_000_000e18)), 0, true);
        ids[0] = theirs;
        vm.prank(safeOwner);
        try safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids))) {
            ++intakeViolations;
        } catch {}
        // A protocol stake: held by the Safe, blocked, then (wrongly) handed to the user: still refused.
        uint256 id = ve.tokenId() + 1;
        ve.mintStake(address(safe), id, uint128(bound(amountSeed, 1e18, 1_000_000e18)), 0, true);
        ids[0] = id;
        vm.startPrank(safeOwner);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.blockStakes, (ids)));
        safe.exec(address(ve), abi.encodeCall(MockVotingEscrow.transferFrom, (address(safe), u, id)));
        vm.stopPrank();
        vm.startPrank(u);
        ve.approve(address(dep), id);
        try dep.depositStake(id, 0) {
            ++intakeViolations;
        } catch {}
        vm.stopPrank();
    }

    /// Paused about a quarter of the time, so most deposits run.
    function setPaused(uint8 seed) external {
        vm.prank(safeOwner);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (seed % 4 == 0)));
    }

    // ------------------------------------------------------------------ outside world

    /// V5 (if it were reopened) mints more LIQ: its counter and the LIQ supply grow together.
    function predecessorMints(uint256 amountSeed) external {
        uint256 room = LIQ_CAP - liq.totalSupply();
        uint256 amount = bound(amountSeed, 0, room < 3_000_000e18 ? room : 3_000_000e18);
        legacy.setCounter(legacy.totalLIQMinted() + amount);
        if (amount == 0) return;
        vm.prank(safeOwner);
        safe.exec(address(liq), abi.encodeCall(MockMintable.mint, (liqHolder, amount)));
    }

    function burnLiq(uint256 amountSeed) external {
        uint256 bal = liq.balanceOf(liqHolder);
        uint256 amount = bound(amountSeed, 0, bal);
        if (amount == 0) return;
        vm.prank(liqHolder);
        liq.burn(amount);
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 0, 30 days));
    }

    // ------------------------------------------------------------------ helpers and views

    struct Snap {
        uint256 iUser;
        uint256 iTreasury;
        uint256 lUser;
        uint256 lTreasury;
    }

    function _snap(address u) internal view returns (Snap memory s) {
        address t = dep.treasury();
        s = Snap(iaero.balanceOf(u), iaero.balanceOf(t), liq.balanceOf(u), liq.balanceOf(t));
    }

    function _checkMint(address u, Snap memory b, V5Reference.Out memory r) internal {
        address t = dep.treasury();
        if (
            iaero.balanceOf(u) - b.iUser != r.iAeroToUser || iaero.balanceOf(t) - b.iTreasury != r.iAeroToTreasury
                || liq.balanceOf(u) - b.lUser != r.liqToUser || liq.balanceOf(t) - b.lTreasury != r.liqToTreasury
                || dep.totalLIQMinted() != r.newCounter
        ) ++scheduleViolations;
        ghostIAeroTreasury += r.iAeroToTreasury;
        ghostLiq += r.liqToUser + r.liqToTreasury;
    }

    function _credit(uint256 id, uint256 amount) internal {
        creditedIds.push(id);
        creditedAmount[id] = amount;
        ghostPrincipal += amount;
        ++deposits;
    }

    function creditedCount() external view returns (uint256) {
        return creditedIds.length;
    }

    function strayCount() external view returns (uint256) {
        return strayIds.length;
    }
}

contract InvariantTest is DepositTestBase {
    DepositHandler handler;

    function setUp() public override {
        super.setUp();
        handler = new DepositHandler(
            Wiring({
                dep: dep,
                vault: vault,
                ve: ve,
                voter: voter,
                leaf: leaf,
                aero: aero,
                iaero: iaero,
                liq: liq,
                legacy: legacy,
                safe: safe,
                liqHolder: liqHolder
            }),
            address(this)
        );
        targetContract(address(handler));
    }

    /// The handler does land deposits of both kinds, strays, sweeps and rescue attempts (so the invariants bite).
    function test_handlerSmoke() public {
        handler.depositAero(0, 1000e18, true);
        handler.depositAero(1, 5e17, false); // below the minimum: refused
        handler.depositStake(2, 6000e18, 0, 2, false, true); // permanent, Ethereum + Robinhood: accepted
        handler.depositStake(3, 6000e18, 1, 1, false, true); // live decaying, Base: accepted and upgraded
        handler.depositStake(0, 6000e18, 2, 0, false, true); // expired: refused
        handler.depositStake(1, 6000e18, 0, 3, false, true); // OP booking: refused
        handler.depositStake(2, 6000e18, 0, 0, true, true); // Base operator: refused
        handler.depositStake(3, 6000e18, 0, 0, false, false); // not approved: refused
        handler.depositStake(0, 4999e18, 0, 0, false, true); // under 5,000 AERO: refused (code 28)
        handler.strayTransfer(0, 10e18);
        handler.rescueAndRetry(0, 1);
        handler.predecessorMints(3_000_000e18); // V5 mints again (at most 3M per call) ...
        handler.predecessorMints(3_000_000e18); // ... and crosses 10M: the rate halves
        handler.depositAero(2, 1000e18, true);
        handler.sweep();
        handler.setPaused(0);
        handler.depositAero(3, 1000e18, false); // paused: refused
        handler.setPaused(1);
        handler.blockAndTry(1, 50e18, false); // blocked fresh stake: refused
        handler.blockAndTry(0, 0, true); // a credited one blocked as well: no change
        assertEq(handler.deposits(), 4);
        assertEq(handler.creditedCount(), 4);
        assertEq(handler.strayCount(), 0);
        invariant_iAeroMintedEqualsPrincipal();
        invariant_creditedStakesHeldByVault();
        invariant_stakesOnlyMoveIntoTheVault();
        invariant_liqSchedule();
        invariant_intakeRules();
        assertEq(dep.halvings(), 2);
    }

    /// iAERO minted equals the AERO principal the vault received, exactly; never more.
    function invariant_iAeroMintedEqualsPrincipal() public view {
        assertEq(iaero.mintedBy(address(dep)), handler.ghostPrincipal());
        assertEq(iaero.totalSupply(), handler.ghostPrincipal());
        uint256 held;
        for (uint256 i; i < handler.creditedCount(); ++i) {
            uint256 id = handler.creditedIds(i);
            held += ve.staked(id).amount;
        }
        assertLe(iaero.mintedBy(address(dep)), held);
        assertEq(iaero.balanceOf(treasury), handler.ghostIAeroTreasury());
    }

    /// Every credited stake is owned and held by the vault, permanent, with no approval on it.
    function invariant_creditedStakesHeldByVault() public view {
        for (uint256 i; i < handler.creditedCount(); ++i) {
            uint256 id = handler.creditedIds(i);
            assertEq(ve.ownerOf(id), address(vault));
            assertTrue(vault.isHeld(id));
            assertTrue(ve.staked(id).isPermanent);
            assertEq(ve.staked(id).amount, handler.creditedAmount(id));
            assertEq(ve.getApproved(id), address(0));
            assertTrue(dep.credited(id));
        }
    }

    /// A stake leaves this contract only into the vault, and every stake it moves goes to the vault.
    function invariant_stakesOnlyMoveIntoTheVault() public view {
        uint256 n = ve.transferCount();
        for (uint256 i; i < n; ++i) {
            (address from, address to,, address by) = ve.transfers(i);
            if (by == address(dep) || from == address(dep)) assertEq(to, address(vault));
        }
        // Between calls this contract holds only strays sent with a plain transferFrom, and no AERO.
        assertEq(ve.balanceOf(address(dep)), handler.strayCount());
        assertEq(aero.balanceOf(address(dep)), 0);
    }

    /// The LIQ counter: this contract's LIQ, V5's live counter on top, and every deposit matched V5.
    function invariant_liqSchedule() public view {
        assertEq(handler.scheduleViolations(), 0);
        assertEq(dep.liqMinted(), liq.mintedBy(address(dep)));
        assertEq(dep.liqMinted(), handler.ghostLiq());
        assertEq(dep.totalLIQMinted(), legacy.totalLIQMinted() + dep.liqMinted());
        assertLe(liq.totalSupply(), LIQ_CAP);
    }

    /// Intake outcomes match the rules, and nothing is ever credited twice.
    function invariant_intakeRules() public view {
        assertEq(handler.intakeViolations(), 0);
        assertEq(handler.reCredits(), 0);
    }
}
