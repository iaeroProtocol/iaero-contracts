// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";

import {ERC20}     from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20}    from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {EpochStakingDistributor} from "../src/legacy/EpochStakingDistributor.sol";
import {StiAERO}                 from "../src/legacy/stiAero.sol";
import {iAEROAutoUSDCVault, IRewardSwapper} from "../src/legacy/iAEROAutoUSDCVault.sol";

// ============================================================================
// Test doubles
// ============================================================================

contract TestERC20 is ERC20 {
    uint8 private immutable _dec;
    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) { _dec = d; }
    function decimals() public view override returns (uint8) { return _dec; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

/// @dev Simulates the deployed RewardSwapper interface, converting any input
///      token to USDC at a configurable per-token rate (in USDC wei per input wei).
contract MockRewardSwapper {
    using SafeERC20 for IERC20;

    address public immutable USDC;
    /// @dev rate[tokenIn] = USDC out per 1e18 input.
    mapping(address => uint256) public rate;
    /// @dev If true, the next swap reverts. Used for failure tests.
    bool public failNext;
    /// @dev If true, behave as if token has no route (return 0).
    mapping(address => bool) public unsupported;

    constructor(address _usdc) { USDC = _usdc; }

    function setRate(address tokenIn, uint256 r) external { rate[tokenIn] = r; }
    function setFailNext(bool v) external { failNext = v; }
    function setUnsupported(address t, bool v) external { unsupported[t] = v; }

    function executePlanFromCallerAdvanced(
        IRewardSwapper.PullStep[] calldata plan,
        address recipient,
        IRewardSwapper.ExecOpts memory opts
    ) external returns (uint256 totalOut) {
        if (failNext) { failNext = false; revert("mock: planned failure"); }
        for (uint256 i = 0; i < plan.length; i++) {
            address tin = plan[i].tokenIn;
            uint256 amt = plan[i].amountIn;
            if (amt == 0) continue;
            IERC20(tin).safeTransferFrom(msg.sender, address(this), amt);
            if (unsupported[tin]) {
                if (!opts.allowPartial) revert("mock: unsupported");
                continue;
            }
            uint256 out = (amt * rate[tin]) / 1e18;
            // Mint USDC out (test rig is the owner of USDC)
            TestERC20(USDC).mint(recipient, out);
            totalOut += out;
        }
        if (opts.minTotalOut > 0 && totalOut < opts.minTotalOut) revert("mock: slippage");
    }
}

// ============================================================================
// Test suite
// ============================================================================

contract iAEROAutoUSDCVaultTest is Test {
    using SafeERC20 for IERC20;

    // --- Actors ---
    address admin   = makeAddr("admin");
    address keeper  = makeAddr("keeper");
    address alice   = makeAddr("alice");
    address bob     = makeAddr("bob");
    address carol   = makeAddr("carol");
    address attacker= makeAddr("attacker");

    // --- Contracts ---
    TestERC20 iAERO;
    TestERC20 USDC;
    TestERC20 bribeA;
    TestERC20 bribeB;
    EpochStakingDistributor dist;
    StiAERO                 stiAero;
    MockRewardSwapper       swapper;
    iAEROAutoUSDCVault      vault;

    uint256 constant WEEK = 7 days;

    function setUp() public {
        // Deploy tokens
        iAERO  = new TestERC20("iAERO", "iAERO", 18);
        USDC   = new TestERC20("USDC",  "USDC", 6);
        bribeA = new TestERC20("Bribe-A", "BRBA", 18);
        bribeB = new TestERC20("Bribe-B", "BRBB", 18);

        // Deploy upstream distributor (real contract, mock iAERO)
        dist = new EpochStakingDistributor(address(iAERO));

        // Deploy and wire the real stiAERO receipt token, matching production.
        // Without this wiring, the rescue-stiAERO test path can't be exercised.
        stiAero = new StiAERO(address(this));
        stiAero.grantRole(stiAero.MINTER_ROLE(), address(dist));
        stiAero.grantRole(stiAero.BURNER_ROLE(), address(dist));
        dist.setReceiptToken(address(stiAero));

        // Deploy mock swapper
        swapper = new MockRewardSwapper(address(USDC));
        swapper.setRate(address(bribeA), 5e5);    // 1 bribeA -> 0.5 USDC
        swapper.setRate(address(bribeB), 2e6);    // 1 bribeB -> 2.0 USDC

        // Deploy vault
        vault = new iAEROAutoUSDCVault(
            address(iAERO),
            address(USDC),
            address(dist),
            address(swapper),
            admin,
            keeper
        );

        // Allow vault (and us) to fund the distributor with reward tokens
        dist.setAllowedFunder(address(this), true);

        // Seed test actors with iAERO
        iAERO.mint(alice, 1000e18);
        iAERO.mint(bob,   1000e18);
        iAERO.mint(carol, 1000e18);
        iAERO.mint(attacker, 1000e18);

        // Approvals
        vm.prank(alice);    iAERO.approve(address(vault), type(uint256).max);
        vm.prank(bob);      iAERO.approve(address(vault), type(uint256).max);
        vm.prank(carol);    iAERO.approve(address(vault), type(uint256).max);
        vm.prank(attacker); iAERO.approve(address(vault), type(uint256).max);

        // Warp to a clean epoch boundary so semantics are deterministic
        vm.warp((block.timestamp / WEEK) * WEEK + WEEK);
    }

    // ============================================================
    // Helpers
    // ============================================================

    function _epoch(uint256 t) internal pure returns (uint256) { return (t / WEEK) * WEEK; }

    function _fundReward(address token, uint256 epoch, uint256 amount) internal {
        TestERC20(token).mint(address(this), amount);
        TestERC20(token).approve(address(dist), amount);
        dist.notifyRewardForEpoch(token, epoch, amount);
    }

    function _swapStep(address tin, uint256 amt) internal view returns (IRewardSwapper.PullStep memory s) {
        s.kind = IRewardSwapper.RouterKind.AGGREGATOR;
        s.tokenIn  = tin;
        s.outToken = address(USDC);
        s.useAll   = false;
        s.amountIn = amt;
        s.quotedIn = amt;
        s.quotedOut = (amt * swapper.rate(tin)) / 1e18;
        s.slippageBps = 30;
        s.data = "";
        s.viaPermit2 = false;
        s.permitSig  = "";
        s.permitAmount = 0;
        s.permitDeadline = 0;
        s.permitNonce = 0;
    }

    function _singleSwapPlan(address tin, uint256 amt)
        internal view returns (IRewardSwapper.PullStep[] memory plan)
    {
        plan = new IRewardSwapper.PullStep[](1);
        plan[0] = _swapStep(tin, amt);
    }

    function _emptyPlan() internal pure returns (IRewardSwapper.PullStep[] memory plan) {
        plan = new IRewardSwapper.PullStep[](0);
    }

    function _singleTokenList(address t) internal pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = t;
    }

    // ============================================================
    // Constructor
    // ============================================================

    function test_constructor_setsImmutables() public view {
        assertEq(address(vault.iAERO()),     address(iAERO));
        assertEq(address(vault.USDC()),      address(USDC));
        assertEq(address(vault.epochDist()), address(dist));
        assertEq(address(vault.swapper()),   address(swapper));
        assertTrue(vault.hasRole(vault.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(vault.hasRole(vault.KEEPER_ROLE(), keeper));
    }

    function test_constructor_rejectsWrongIAERO() public {
        // Build a "rogue" distributor configured for a different iAERO contract.
        TestERC20 otherIAERO = new TestERC20("Other-iAERO", "OIAERO", 18);
        EpochStakingDistributor otherDist = new EpochStakingDistributor(address(otherIAERO));

        // Constructing the vault with the real iAERO but a dist pointing at
        // otherIAERO must fail — typo defense at deploy time.
        vm.expectRevert(iAEROAutoUSDCVault.WrongIAERO.selector);
        new iAEROAutoUSDCVault(
            address(iAERO),
            address(USDC),
            address(otherDist),
            address(swapper),
            admin,
            keeper
        );
    }

    function test_constructor_rejectsZeroAddress() public {
        vm.expectRevert(iAEROAutoUSDCVault.ZeroAddress.selector);
        new iAEROAutoUSDCVault(address(0), address(USDC), address(dist), address(swapper), admin, keeper);

        vm.expectRevert(iAEROAutoUSDCVault.ZeroAddress.selector);
        new iAEROAutoUSDCVault(address(iAERO), address(0), address(dist), address(swapper), admin, keeper);

        vm.expectRevert(iAEROAutoUSDCVault.ZeroAddress.selector);
        new iAEROAutoUSDCVault(address(iAERO), address(USDC), address(0), address(swapper), admin, keeper);

        vm.expectRevert(iAEROAutoUSDCVault.ZeroAddress.selector);
        new iAEROAutoUSDCVault(address(iAERO), address(USDC), address(dist), address(0), admin, keeper);

        vm.expectRevert(iAEROAutoUSDCVault.ZeroAddress.selector);
        new iAEROAutoUSDCVault(address(iAERO), address(USDC), address(dist), address(swapper), address(0), keeper);

        vm.expectRevert(iAEROAutoUSDCVault.ZeroAddress.selector);
        new iAEROAutoUSDCVault(address(iAERO), address(USDC), address(dist), address(swapper), admin, address(0));
    }

    function test_constructor_grantsIAEROApprovalToDistributor() public view {
        assertEq(iAERO.allowance(address(vault), address(dist)), type(uint256).max);
    }

    // ============================================================
    // Deposit
    // ============================================================

    function test_deposit_mintsShares1to1AndStakesDownstream() public {
        vm.prank(alice);
        vault.deposit(100e18);

        assertEq(vault.sharesOf(alice), 100e18);
        assertEq(vault.totalShares(),   100e18);
        assertEq(dist.balanceOf(address(vault)), 100e18);
        assertEq(iAERO.balanceOf(address(vault)), 0);   // all staked through
    }

    function test_deposit_zeroReverts() public {
        vm.expectRevert(iAEROAutoUSDCVault.ZeroAmount.selector);
        vm.prank(alice); vault.deposit(0);
    }

    function test_deposit_paused_reverts() public {
        vm.prank(admin); vault.pause();
        vm.prank(alice);
        vm.expectRevert(); // Pausable: paused
        vault.deposit(100e18);
    }

    function test_deposit_pushesCheckpoint() public {
        vm.prank(alice); vault.deposit(100e18);
        assertEq(vault.userCheckpointsLength(alice), 1);
        assertEq(vault.supplyCheckpointsLength(), 1);
    }

    // ============================================================
    // Withdraw
    // ============================================================

    function test_withdraw_burnsSharesAndReturnsIAERO() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.prank(alice); vault.withdraw(40e18);

        assertEq(vault.sharesOf(alice), 60e18);
        assertEq(vault.totalShares(),   60e18);
        assertEq(iAERO.balanceOf(alice), 1000e18 - 60e18);
        assertEq(dist.balanceOf(address(vault)), 60e18);
    }

    function test_withdraw_isInstant() public {
        vm.prank(alice); vault.deposit(100e18);
        uint256 before = iAERO.balanceOf(alice);
        vm.prank(alice); vault.withdraw(100e18);
        assertEq(iAERO.balanceOf(alice), before + 100e18);
    }

    function test_withdraw_zeroReverts() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.expectRevert(iAEROAutoUSDCVault.ZeroAmount.selector);
        vm.prank(alice); vault.withdraw(0);
    }

    function test_withdraw_insufficientReverts() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.expectRevert(iAEROAutoUSDCVault.InsufficientShares.selector);
        vm.prank(alice); vault.withdraw(101e18);
    }

    function test_withdraw_worksWhilePaused() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.prank(admin); vault.pause();
        // Withdraw must remain open — emergency exit
        vm.prank(alice); vault.withdraw(100e18);
        assertEq(vault.sharesOf(alice), 0);
    }

    // ============================================================
    // Harvest (happy path)
    // ============================================================

    function test_harvest_singleEpoch_singleToken() public {
        // Alice deposits 100 iAERO BEFORE epoch boundary
        vm.prank(alice); vault.deposit(100e18);
        uint256 epoch1 = vault.totalSupplyAtEpochStart(_epoch(block.timestamp));  // sanity

        // Advance to NEXT epoch — N starts now, alice has full balance at its start.
        vm.warp(block.timestamp + WEEK);
        uint256 targetEpoch = _epoch(block.timestamp) - WEEK;  // the epoch that just ended

        // Distributor receives 100 bribeA for the epoch that just ended.
        // alice is the sole staker, so vault claims all 100.
        _fundReward(address(bribeA), targetEpoch, 100e18);

        // Move forward so targetEpoch is in the past relative to currentEpoch.
        vm.warp(block.timestamp + WEEK + 1);

        // Keeper harvests
        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;  // sweep all
        vm.prank(keeper);
        vault.harvest(targetEpoch, _singleTokenList(address(bribeA)), plan, 40e6, true);

        // 100 bribeA * 0.5 = 50 USDC accrued to targetEpoch
        assertEq(vault.usdcForEpoch(targetEpoch), 50e6);
        assertTrue(vault.epochFinalized(targetEpoch));

        // Alice claims
        uint256[] memory ee = new uint256[](1); ee[0] = targetEpoch;
        vm.prank(alice); vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), 50e6);
        epoch1; // silence unused
    }

    function test_harvest_proRataAcrossUsers() public {
        // Alice 30, Bob 70 → 30/70 split
        vm.prank(alice); vault.deposit(30e18);
        vm.prank(bob);   vault.deposit(70e18);

        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;

        _fundReward(address(bribeA), e, 200e18);   // → 100 USDC after swap
        vm.warp(block.timestamp + WEEK + 1);

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 200e18);
        plan[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeA)), plan, 90e6, true);

        assertEq(vault.usdcForEpoch(e), 100e6);

        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        vm.prank(bob);   vault.claimUSDC(ee);

        // 30/100 of 100 USDC = 30 USDC ; 70/100 = 70 USDC
        assertEq(USDC.balanceOf(alice), 30e6);
        assertEq(USDC.balanceOf(bob),   70e6);
    }

    function test_harvest_midEpochDepositGetsNoRewardsForCurrentEpoch() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);     // epoch N starts; alice at full balance at start

        // Bob deposits 1 second after epoch N starts → balanceAt(N) = 0 for bob
        vm.warp(block.timestamp + 1);
        vm.prank(bob); vault.deposit(100e18);

        // Advance into epoch N+1 so we can harvest epoch N
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;

        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);

        // Alice was the only one at epochStart(N), so she gets all
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        vm.prank(bob);   vault.claimUSDC(ee);   // bob: 0 USDC entitled, no transfer
        assertEq(USDC.balanceOf(alice), 50e6);
        assertEq(USDC.balanceOf(bob),   0);
    }

    function test_harvest_idempotent_claim() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);

        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        uint256 firstBal = USDC.balanceOf(alice);

        // Second claim should transfer nothing
        vm.prank(alice); vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), firstBal);
    }

    function test_harvest_batchedCalls_finalizeOnLast() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        _fundReward(address(bribeB), e,  50e18);
        vm.warp(block.timestamp + WEEK + 1);

        // First call: claim bribeA, swap, do NOT finalize
        IRewardSwapper.PullStep[] memory planA = _singleSwapPlan(address(bribeA), 100e18);
        planA[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeA)), planA, 40e6, false);
        assertFalse(vault.epochFinalized(e));
        assertEq(vault.usdcForEpoch(e), 50e6);

        // Second call: claim bribeB, swap, finalize
        IRewardSwapper.PullStep[] memory planB = _singleSwapPlan(address(bribeB), 50e18);
        planB[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeB)), planB, 90e6, true);
        assertTrue(vault.epochFinalized(e));
        // 50 (from bribeA) + 100 (from bribeB at 2.0 rate) = 150 USDC
        assertEq(vault.usdcForEpoch(e), 150e6);
    }

    function test_harvest_directUSDCReward_alsoBucketed() public {
        // If USDC itself is delivered as a reward token, it's claimed but NOT swapped.
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;

        // Distributor receives 25 USDC directly
        USDC.mint(address(this), 25e6);
        USDC.approve(address(dist), 25e6);
        dist.notifyRewardForEpoch(address(USDC), e, 25e6);

        vm.warp(block.timestamp + WEEK + 1);

        // Empty swap plan, just claim
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(USDC)), _emptyPlan(), 0, true);

        assertEq(vault.usdcForEpoch(e), 25e6);
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), 25e6);
    }

    function test_harvest_unsupportedTokenExcludedFromPlan_accumulatesRaw() public {
        // Realistic keeper behavior: filter tokens with no swap route out of the
        // swap plan but still claim them from the distributor. They accumulate
        // as raw tokens in the vault and can be rescued/swapped later by admin.
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);   // good token
        _fundReward(address(bribeB), e,  20e18);   // no swap route
        vm.warp(block.timestamp + WEEK + 1);

        // Plan only swaps bribeA; bribeB is claimed but left as raw token.
        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;

        address[] memory toks = new address[](2);
        toks[0] = address(bribeA);
        toks[1] = address(bribeB);

        vm.prank(keeper);
        vault.harvest(e, toks, plan, 40e6, true);

        // 100 bribeA → 50 USDC. bribeB claimed but unswapped — sits raw in vault.
        assertEq(vault.usdcForEpoch(e), 50e6);
        assertEq(bribeB.balanceOf(address(vault)), 20e18);

        // Admin can rescue the stuck bribeB
        vm.prank(admin);
        vault.rescue(address(bribeB), admin, 20e18);
        assertEq(bribeB.balanceOf(admin), 20e18);
    }

    // ============================================================
    // Harvest (access control + validation)
    // ============================================================

    function test_harvest_keeperOnly() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;

        vm.prank(attacker);
        vm.expectRevert(); // AccessControlUnauthorizedAccount
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);
    }

    function test_harvest_futureEpochReverts() public {
        vm.prank(alice); vault.deposit(100e18);
        uint256 e = _epoch(block.timestamp);  // current = future for harvest purposes
        vm.prank(keeper);
        vm.expectRevert(iAEROAutoUSDCVault.FutureEpoch.selector);
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);
    }

    function test_harvest_finalizedEpochReverts() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;

        vm.prank(keeper);
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);

        vm.prank(keeper);
        vm.expectRevert(iAEROAutoUSDCVault.AlreadyFinalized.selector);
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);
    }

    function test_harvest_noStakersAtEpochReverts() public {
        // No deposits yet, but we move past an epoch
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;
        vm.prank(keeper);
        vm.expectRevert(iAEROAutoUSDCVault.NoStakersAtEpoch.selector);
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);
    }

    function test_harvest_tokensCapEnforced() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;

        address[] memory toks = new address[](51);
        for (uint256 i = 0; i < 51; i++) toks[i] = address(bribeA);

        vm.prank(keeper);
        vm.expectRevert(iAEROAutoUSDCVault.TooManyItems.selector);
        vault.harvest(e, toks, _emptyPlan(), 0, true);
    }

    function test_harvest_rejectsNonUSDCOutToken() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 1);
        plan[0].outToken = address(bribeB);  // wrong out token

        vm.prank(keeper);
        vm.expectRevert(iAEROAutoUSDCVault.OutputNotUSDC.selector);
        vault.harvest(e, new address[](0), plan, 0, true);
    }

    function test_harvest_rejectsUSDCAsInput() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(USDC), 1);

        vm.prank(keeper);
        vm.expectRevert(iAEROAutoUSDCVault.InputIsUSDC.selector);
        vault.harvest(e, new address[](0), plan, 0, true);
    }

    function test_harvest_rejectsPermit2() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 1);
        plan[0].viaPermit2 = true;

        vm.prank(keeper);
        vm.expectRevert(iAEROAutoUSDCVault.Permit2NotSupported.selector);
        vault.harvest(e, new address[](0), plan, 0, true);
    }

    function test_harvest_slippageFloorEnforced() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);

        // 100 bribeA * 0.5 = 50 USDC. We demand 100 USDC → must revert.
        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;

        vm.prank(keeper);
        vm.expectRevert();  // bubbles up "mock: slippage" string
        vault.harvest(e, _singleTokenList(address(bribeA)), plan, 100e6, true);
    }

    // --- Strand-vs-rollback invariant (premise for keeping MIN_USDC_PCT > 0) ---
    // These model the keeper's claim-first design: a Phase-1 claim pulls raw tokens
    // into the vault, then a Phase-2 swap-only harvest runs the plan. What happens
    // to a FAILING leg depends entirely on the aggregate minUSDC floor.

    function test_harvest_swapRevertUnderFloor_tokensStayInVault() public {
        // Floor too high for the achievable output → the whole swap reverts and the
        // transferFrom rolls back, so BOTH tokens stay in the VAULT (recoverable by
        // the sweep) and nothing is stranded in the swapper. This is exactly why the
        // keeper must NOT drop the per-chunk floor to 0.
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);   // good: 100 * 0.5 = 50 USDC
        _fundReward(address(bribeB), e,  20e18);   // will be marked unsupported (fails)
        vm.warp(block.timestamp + WEEK + 1);

        // Phase 1: claim-only (no swaps, no floor) — pulls both raw tokens into vault.
        address[] memory toks = new address[](2);
        toks[0] = address(bribeA);
        toks[1] = address(bribeB);
        vm.prank(keeper);
        vault.harvest(e, toks, _emptyPlan(), 0, false);
        assertEq(bribeA.balanceOf(address(vault)), 100e18, "phase1: bribeA in vault");
        assertEq(bribeB.balanceOf(address(vault)),  20e18, "phase1: bribeB in vault");

        // Phase 2: swap-only plan; bribeB fails. Demand 60 USDC but only 50 achievable
        // → aggregate floor trips → whole harvest reverts.
        swapper.setUnsupported(address(bribeB), true);
        IRewardSwapper.PullStep[] memory plan = new IRewardSwapper.PullStep[](2);
        plan[0] = _swapStep(address(bribeA), 100e18);
        plan[1] = _swapStep(address(bribeB),  20e18);
        vm.prank(keeper);
        vm.expectRevert(); // "mock: slippage" (aggregate minUSDC floor)
        vault.harvest(e, new address[](0), plan, 60e6, false);

        // Rolled back: both tokens still in the VAULT, nothing stranded in the
        // swapper, no USDC banked.
        assertEq(bribeA.balanceOf(address(vault)),   100e18, "bribeA rolled back to vault");
        assertEq(bribeB.balanceOf(address(vault)),    20e18, "bribeB rolled back to vault");
        assertEq(bribeA.balanceOf(address(swapper)),      0, "no strand in swapper (A)");
        assertEq(bribeB.balanceOf(address(swapper)),      0, "no strand in swapper (B)");
        assertEq(vault.usdcForEpoch(e),                   0, "no USDC banked on revert");
    }

    function test_harvest_swapCommitsWithFailedLeg_strandsInSwapper() public {
        // The DANGER the floor guards against: if the floor is low enough that the
        // GOOD legs alone satisfy it, the harvest COMMITS and the failed leg's token
        // is left STRANDED in the swapper (pulled via transferFrom, swap skipped) —
        // unreachable by the vault sweep. Demonstrates why MIN_USDC_PCT=0 is unsafe.
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        _fundReward(address(bribeB), e,  20e18);
        vm.warp(block.timestamp + WEEK + 1);

        address[] memory toks = new address[](2);
        toks[0] = address(bribeA);
        toks[1] = address(bribeB);
        vm.prank(keeper);
        vault.harvest(e, toks, _emptyPlan(), 0, false);

        swapper.setUnsupported(address(bribeB), true);
        IRewardSwapper.PullStep[] memory plan = new IRewardSwapper.PullStep[](2);
        plan[0] = _swapStep(address(bribeA), 100e18);
        plan[1] = _swapStep(address(bribeB),  20e18);

        // Floor 40 USDC: bribeA alone yields 50 >= 40, so the batch COMMITS.
        vm.prank(keeper);
        vault.harvest(e, new address[](0), plan, 40e6, false);

        assertEq(vault.usdcForEpoch(e),                50e6, "good leg banked");
        assertEq(bribeA.balanceOf(address(vault)),        0, "bribeA swapped out of vault");
        assertEq(bribeB.balanceOf(address(vault)),        0, "bribeB pulled out of vault");
        assertEq(bribeB.balanceOf(address(swapper)),  20e18, "bribeB STRANDED in swapper");
    }

    function test_harvest_pausedReverts() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;

        vm.prank(admin); vault.pause();
        vm.prank(keeper);
        vm.expectRevert(); // Pausable
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);
    }

    // ============================================================
    // Claim
    // ============================================================

    function test_claim_paysCorrectAmount() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper); vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);

        assertEq(vault.previewUSDC(alice, e), 50e6);
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), 50e6);
        assertEq(vault.previewUSDC(alice, e), 0);
    }

    function test_claim_aftermathOfWithdraw_stillPays() public {
        // Alice deposits, epoch passes (qualifies for rewards), then withdraws BEFORE claiming
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper); vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);

        // Withdraw all iAERO
        vm.prank(alice); vault.withdraw(100e18);
        assertEq(vault.sharesOf(alice), 0);

        // Still entitled to her epoch-N USDC (snapshot was at epoch start)
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), 50e6);
    }

    function test_claim_tooManyEpochsReverts() public {
        uint256[] memory ee = new uint256[](51);
        vm.prank(alice);
        vm.expectRevert(iAEROAutoUSDCVault.TooManyItems.selector);
        vault.claimUSDC(ee);
    }

    function test_claim_worksWhilePaused() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);
        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper); vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);

        vm.prank(admin); vault.pause();
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);  // must succeed even when paused
        assertEq(USDC.balanceOf(alice), 50e6);
    }

    // ============================================================
    // Admin / rescue
    // ============================================================

    function test_pause_adminOnly() public {
        vm.prank(attacker);
        vm.expectRevert();
        vault.pause();
    }

    function test_rescue_blocksProtectedTokens() public {
        // Donate some bribeA to the vault, prove admin can rescue
        bribeA.mint(address(vault), 1e18);
        vm.prank(admin);
        vault.rescue(address(bribeA), admin, 1e18);
        assertEq(bribeA.balanceOf(admin), 1e18);

        // Cannot rescue iAERO
        iAERO.mint(address(vault), 1e18);
        vm.prank(admin);
        vm.expectRevert(iAEROAutoUSDCVault.Protected.selector);
        vault.rescue(address(iAERO), admin, 1e18);

        // Cannot rescue USDC
        USDC.mint(address(vault), 1e6);
        vm.prank(admin);
        vm.expectRevert(iAEROAutoUSDCVault.Protected.selector);
        vault.rescue(address(USDC), admin, 1e6);
    }

    // ============================================================
    // Unfinalize (admin recovery from keeper griefing)
    // ============================================================

    function test_unfinalize_reopensEpochForFurtherHarvest() public {
        // Simulate the keeper-griefing scenario: keeper finalizes epoch 5 with
        // an empty plan, locking the rewards in the upstream distributor. Then
        // admin unfinalizes and a healthy keeper completes the harvest.

        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);

        // Compromised keeper finalizes with no claims, no swaps
        vm.prank(keeper);
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);
        assertTrue(vault.epochFinalized(e));
        assertEq(vault.usdcForEpoch(e), 0);

        // Without unfinalize, the rewards would be stuck. With unfinalize:
        vm.prank(admin); vault.unfinalize(e);
        assertFalse(vault.epochFinalized(e));

        // Re-harvest normally
        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);
        assertEq(vault.usdcForEpoch(e), 50e6);
        assertTrue(vault.epochFinalized(e));

        // Alice claims her full share
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), 50e6);
    }

    function test_unfinalize_topUpAfterPriorClaim_paysDelta() public {
        // Two-user case demonstrating the claim math handles incremental
        // top-ups without double-paying. The whole flow stays within the
        // upstream's same funding window — late funding is only practical
        // within nowEpoch / nowEpoch-WEEK per EpochStakingDistributor.

        vm.prank(alice); vault.deposit(30e18);
        vm.prank(bob);   vault.deposit(70e18);
        vm.warp(block.timestamp + WEEK);            // we're now at epochStart(N+1)
        uint256 e = _epoch(block.timestamp) - WEEK; // e = epochStart(N) — just-completed epoch
        _fundReward(address(bribeA), e, 100e18);    // → 50 USDC; allowed (e == nowEpoch - WEEK)

        // Harvest immediately (no extra warp — we stay in epoch N+1 to keep
        // the funding window open for the top-up below)
        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);
        assertEq(vault.usdcForEpoch(e), 50e6);

        // Both claim their initial share
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        vm.prank(bob);   vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), 15e6);  // 30/100 * 50
        assertEq(USDC.balanceOf(bob),   35e6);  // 70/100 * 50

        // Late top-up funding for the same epoch (still within the window)
        _fundReward(address(bribeA), e, 50e18);     // → 25 USDC

        // Admin unfinalizes, keeper re-harvests
        vm.prank(admin); vault.unfinalize(e);
        IRewardSwapper.PullStep[] memory plan2 = _singleSwapPlan(address(bribeA), 50e18);
        plan2[0].useAll = true;
        vm.prank(keeper);
        vault.harvest(e, _singleTokenList(address(bribeA)), plan2, 20e6, true);
        assertEq(vault.usdcForEpoch(e), 75e6);

        // Each user claims the delta — claim math is incremental, no double-pay
        vm.prank(alice); vault.claimUSDC(ee);
        vm.prank(bob);   vault.claimUSDC(ee);
        // Final balances: alice 30/100 * 75 = 22.5; bob 70/100 * 75 = 52.5
        assertEq(USDC.balanceOf(alice), 22_500_000);
        assertEq(USDC.balanceOf(bob),   52_500_000);
    }

    function test_unfinalize_revertsIfNotFinalized() public {
        vm.prank(admin);
        vm.expectRevert(iAEROAutoUSDCVault.NotFinalized.selector);
        vault.unfinalize(_epoch(block.timestamp) - WEEK);
    }

    function test_unfinalize_adminOnly() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK + 1);
        uint256 e = _epoch(block.timestamp) - WEEK;
        vm.prank(keeper);
        vault.harvest(e, new address[](0), _emptyPlan(), 0, true);

        vm.prank(attacker);
        vm.expectRevert();
        vault.unfinalize(e);
    }

    function test_rescue_blocksStiAEROReceiptToken() public {
        // Alice deposits → vault is minted stiAERO by the upstream distributor.
        // If admin could rescue it, the next withdraw would brick (upstream tries
        // to burn stiAERO the vault no longer has).
        vm.prank(alice); vault.deposit(100e18);
        assertEq(stiAero.balanceOf(address(vault)), 100e18);

        vm.prank(admin);
        vm.expectRevert(iAEROAutoUSDCVault.Protected.selector);
        vault.rescue(address(stiAero), admin, 100e18);

        // Confirms the bricking we're preventing: withdrawal still works
        vm.prank(alice); vault.withdraw(100e18);
        assertEq(stiAero.balanceOf(address(vault)), 0);
    }

    function test_rescue_nonAdminReverts() public {
        bribeA.mint(address(vault), 1e18);
        vm.prank(attacker);
        vm.expectRevert();
        vault.rescue(address(bribeA), attacker, 1e18);
    }

    // ============================================================
    // Donation defense
    // ============================================================

    function test_donation_USDC_doesNotInflateAnyEpoch() public {
        vm.prank(alice); vault.deposit(100e18);
        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;

        // Attacker donates 1,000,000 USDC directly to the vault
        USDC.mint(attacker, 1_000_000e6);
        vm.prank(attacker); USDC.transfer(address(vault), 1_000_000e6);

        // Distributor still gets a real reward
        _fundReward(address(bribeA), e, 100e18);
        vm.warp(block.timestamp + WEEK + 1);

        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), 100e18);
        plan[0].useAll = true;
        vm.prank(keeper); vault.harvest(e, _singleTokenList(address(bribeA)), plan, 40e6, true);

        // Only the legit 50 USDC is bucketed; donation is excluded from `gained`
        assertEq(vault.usdcForEpoch(e), 50e6);

        // Alice claims her real share
        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        assertEq(USDC.balanceOf(alice), 50e6);

        // The donated USDC stays in the vault, claimable by NO ONE.
        assertEq(USDC.balanceOf(address(vault)), 1_000_000e6);
    }

    function test_donation_iAERO_doesNotInflateShares() public {
        vm.prank(alice); vault.deposit(100e18);

        // Attacker donates iAERO directly to the vault (bypassing deposit())
        iAERO.mint(attacker, 999e18);
        vm.prank(attacker); iAERO.transfer(address(vault), 999e18);

        // sharesOf remains 100, totalShares remains 100 — no inflation
        assertEq(vault.sharesOf(alice), 100e18);
        assertEq(vault.totalShares(),   100e18);
        // The donated iAERO sits unstaked in the vault (1:1 invariant unbroken downstream)
        assertEq(iAERO.balanceOf(address(vault)), 999e18);
        assertEq(dist.balanceOf(address(vault)),  100e18);
    }

    // ============================================================
    // Fuzz: pro-rata math correctness
    // ============================================================

    function testFuzz_proRataSplit(uint96 aliceAmt, uint96 bobAmt, uint96 rewardAmt) public {
        aliceAmt = uint96(bound(uint256(aliceAmt), 1e15, 1000e18));
        bobAmt   = uint96(bound(uint256(bobAmt),   1e15, 1000e18));
        rewardAmt= uint96(bound(uint256(rewardAmt),1e15, 10_000e18));

        iAERO.mint(alice, aliceAmt);
        iAERO.mint(bob,   bobAmt);
        vm.prank(alice); vault.deposit(aliceAmt);
        vm.prank(bob);   vault.deposit(bobAmt);

        vm.warp(block.timestamp + WEEK);
        uint256 e = _epoch(block.timestamp) - WEEK;
        _fundReward(address(bribeA), e, rewardAmt);
        vm.warp(block.timestamp + WEEK + 1);

        uint256 expectedUsdc = (uint256(rewardAmt) * 5e5) / 1e18;
        IRewardSwapper.PullStep[] memory plan = _singleSwapPlan(address(bribeA), rewardAmt);
        plan[0].useAll = true;
        vm.prank(keeper); vault.harvest(e, _singleTokenList(address(bribeA)), plan, 0, true);

        uint256[] memory ee = new uint256[](1); ee[0] = e;
        vm.prank(alice); vault.claimUSDC(ee);
        vm.prank(bob);   vault.claimUSDC(ee);

        uint256 ttl = USDC.balanceOf(alice) + USDC.balanceOf(bob);
        // ≤ 2 wei rounding diff per claim (truncation always rounds down)
        assertLe(expectedUsdc - ttl, 2);

        // Ratio holds (within rounding)
        uint256 totalShares = uint256(aliceAmt) + uint256(bobAmt);
        uint256 aExpected = (expectedUsdc * aliceAmt) / totalShares;
        uint256 bExpected = (expectedUsdc * bobAmt)   / totalShares;
        assertLe(_absDiff(USDC.balanceOf(alice), aExpected), 1);
        assertLe(_absDiff(USDC.balanceOf(bob),   bExpected), 1);
    }

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : b - a;
    }
}
