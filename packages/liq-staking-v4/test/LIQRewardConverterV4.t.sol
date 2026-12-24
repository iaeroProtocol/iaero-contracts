// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {LIQRewardConverterV4} from "../src/LIQRewardConverterV4.sol";
import {LIQStakingUSDC} from "../src/LIQStakingUSDC.sol";
import {SwapPolicy} from "../src/SwapPolicy.sol";
import {SwapRoute} from "../src/RouteExecutor.sol";
import {Token, WrappedToken, Router, Treasury, Feed} from "./mocks/Mocks.sol";

/// Offline behavioral checks use the unchanged real core, policy and execution
/// library. Token/router doubles supply deterministic fills; this is not a fork
/// test of the deployed native Aero pools. The lead must supply that proof.
contract LIQRewardConverterV4Test is Test {
    LIQRewardConverterV4 converter;
    LIQStakingUSDC core;
    SwapPolicy policy;
    Token liq;
    Token usdc;
    Token input;
    WrappedToken weth;
    Router route;
    Treasury reserve;
    address alice = address(0xA11CE);
    address funder = address(0xF001);
    address outsider = address(0xBAD);

    function setUp() public {
        vm.warp(1794900000);
        liq = new Token("LIQ", 18);
        usdc = new Token("USDC", 6);
        input = new Token("LongTail", 18);
        weth = new WrappedToken();
        route = new Router();
        reserve = new Treasury();
        policy = new SwapPolicy(address(this));
        core = new LIQStakingUSDC(address(liq), address(usdc), address(this));
        converter = _newConverter(address(0));
        core.setNotifier(address(converter), true);
        converter.setKeeper(address(this), true);
        converter.setFunder(funder, true);
        policy.enable(address(route), route.swap.selector);
    }

    function _newConverter(address sequencer) private returns (LIQRewardConverterV4) {
        return new LIQRewardConverterV4(
            address(core), address(reserve), address(weth), address(policy), sequencer, address(this)
        );
    }

    function _activate(bool withStake) private {
        core.unpause();
        converter.unpause();
        if (withStake) _stake();
    }

    function _stake() private {
        liq.mint(alice, 100e18);
        vm.startPrank(alice);
        liq.approve(address(core), 100e18);
        core.stake(100e18);
        vm.stopPrank();
    }

    function _fixed(uint8 decimals_) private pure returns (LIQRewardConverterV4.Rule memory) {
        return LIQRewardConverterV4.Rule(
            LIQRewardConverterV4.Mode.FIXED, decimals_, 500, 1 days, address(0), address(0), 1e18
        );
    }

    function _batch(Token token, uint256 amount, uint256 minimum, uint256 fill)
        private
        view
        returns (LIQRewardConverterV4.Swap[] memory batch)
    {
        batch = new LIQRewardConverterV4.Swap[](1);
        batch[0] = LIQRewardConverterV4.Swap(
            address(token),
            amount,
            minimum,
            1_000_000,
            SwapRoute(
                address(route),
                abi.encodeCall(route.swap, (address(token), address(usdc), amount, fill, address(converter))),
                block.timestamp + 60
            )
        );
    }

    function testConstructionPausedAndLIQWiringCountersRetained() public {
        LIQRewardConverterV4 fresh = _newConverter(address(0));
        assertTrue(fresh.paused());
        assertFalse(fresh.requireOracle());
        assertTrue(fresh.bootstrap());
        assertEq(address(fresh.staking()), address(core));
        assertEq(address(fresh.USDC()), address(usdc));
        assertEq(fresh.retiredReserve(), address(reserve));
        assertEq(address(fresh.swapPolicy()), address(policy));
        assertEq(fresh.keeperCount(), 0);
        assertEq(fresh.funderCount(), 0);
        assertEq(fresh.configuredRuleCount(), 1);
        assertEq(core.rewardsDuration(), 3 days);
        assertEq(core.LOCK_PERIOD(), 7 days);
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        fresh.renounceOwnership();
    }

    function testNoRuleConvertsExactCapToExistingUSDCStreamWithoutResplit() public {
        _activate(true);
        uint256 unlock = core.unlockTime(alice);
        input.mint(address(converter), 1000e18);
        assertFalse(converter.configured(address(input)));
        assertEq(converter.oracleFloor(address(input), 1000e18), 0);
        converter.convert(_batch(input, 1000e18, 300e6, 320e6));
        assertEq(input.balanceOf(address(converter)), 0);
        assertEq(input.balanceOf(address(route)), 1000e18);
        assertEq(usdc.balanceOf(address(core)), 320e6);
        assertEq(core.totalNotified(), 320e6);
        assertEq(usdc.balanceOf(address(converter)), 0);
        assertEq(usdc.balanceOf(address(reserve)), 0);
        assertEq(input.allowance(address(converter), address(route)), 0);
        assertEq(usdc.allowance(address(converter), address(core)), 0);
        assertEq(liq.balanceOf(address(core)), 100e18);
        assertEq(core.balanceOf(alice), 100e18);
        assertEq(core.unlockTime(alice), unlock);
        assertEq(core.rewardsDuration(), 3 days);
        assertEq(core.periodFinish(), block.timestamp + 3 days);
    }

    function testZeroMinimumAndBelowKeeperMinimumCannotSpendNoRuleInput() public {
        _activate(true);
        input.mint(address(converter), 1000e18);
        converter.convert(_batch(input, 1000e18, 0, 1000e6));
        converter.convert(_batch(input, 1000e18, 50e6, 50e6 - 1));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        assertEq(input.balanceOf(address(route)), 0);
        assertEq(core.totalNotified(), 0);
        assertEq(input.allowance(address(converter), address(route)), 0);
        vm.expectRevert(LIQRewardConverterV4.NotSelf.selector);
        converter.convertOne(_batch(input, 1000e18, 50e6, 50e6)[0]);
    }

    function testKnownRuleFloorAndStricterKeeperMinimumRemainMandatory() public {
        converter.setRule(address(input), _fixed(18));
        _activate(true);
        input.mint(address(converter), 1000e18);
        assertFalse(converter.requireOracle());
        assertEq(converter.oracleFloor(address(input), 1000e18), 950e6);
        converter.convert(_batch(input, 1000e18, 1, 950e6 - 1));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        converter.convert(_batch(input, 1000e18, 1000e6, 999e6));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        converter.convert(_batch(input, 1000e18, 1000e6, 1000e6));
        assertEq(input.balanceOf(address(converter)), 0);
        assertEq(core.totalNotified(), 1000e6);
    }

    function testOracleRequirementCanTightenImmediatelyButDisableNeedsDelayedOwnerChange() public {
        converter.setRequireOracle(true);
        converter.sealBootstrap();
        _activate(true);
        input.mint(address(converter), 1000e18);
        vm.expectRevert(LIQRewardConverterV4.OracleUnavailable.selector);
        converter.oracleFloor(address(input), 1000e18);
        converter.convert(_batch(input, 1000e18, 50e6, 50e6));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRequireOracle(false);
        bytes32 change = keccak256(abi.encode("requireOracle", false));
        converter.queueChange(change);
        uint256 at = converter.queuedAt(change);
        vm.warp(at - 1);
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRequireOracle(false);
        vm.warp(at);
        converter.setRequireOracle(false);
        assertFalse(converter.requireOracle());
        assertEq(converter.queuedAt(change), 0);
        converter.convert(_batch(input, 1000e18, 50e6, 50e6));
        assertEq(core.totalNotified(), 50e6);
        converter.setRequireOracle(true); // Tightening never needs a queue.
        assertTrue(converter.requireOracle());
    }

    function testExpiredDisableQueueCannotWeakenOraclePolicy() public {
        converter.setRequireOracle(true);
        converter.sealBootstrap();
        bytes32 change = keccak256(abi.encode("requireOracle", false));
        converter.queueChange(change);
        vm.warp(converter.queuedAt(change) + converter.WINDOW() + 1);
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRequireOracle(false);
        assertTrue(converter.requireOracle());
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, outsider));
        converter.setRequireOracle(false);
    }

    function testExplicitNoneRuleUsesSamePolicyAndCannotReplaceKnownRuleWithoutDelay() public {
        converter.setRule(address(input), _fixed(18));
        converter.sealBootstrap();
        LIQRewardConverterV4.Rule memory none = _fixed(18);
        none.mode = LIQRewardConverterV4.Mode.NONE;
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRule(address(input), none);
        bytes32 change = keccak256(abi.encode("rule", address(input), none));
        converter.queueChange(change);
        vm.warp(converter.queuedAt(change));
        converter.setRule(address(input), none);
        assertEq(converter.configuredRuleCount(), 2);
        assertEq(converter.oracleFloor(address(input), 1e18), 0);
        converter.setRequireOracle(true);
        vm.expectRevert(LIQRewardConverterV4.OracleUnavailable.selector);
        converter.oracleFloor(address(input), 1e18);
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRule(
            address(usdc),
            LIQRewardConverterV4.Rule(LIQRewardConverterV4.Mode.NONE, 6, 0, 1 days, address(0), address(0), 0)
        );
    }

    function testKnownFeedAndTokenUnitFailuresStayClosedWhenOracleIsOptional() public {
        Feed feed = new Feed();
        converter.setRule(
            address(input),
            LIQRewardConverterV4.Rule(LIQRewardConverterV4.Mode.FEED, 18, 500, 1 hours, address(feed), address(0), 0)
        );
        _activate(true);
        input.mint(address(converter), 1000e18);
        vm.warp(block.timestamp + 1 hours + 1);
        converter.convert(_batch(input, 1000e18, 1, 1000e6));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        feed.set(-1, block.timestamp);
        converter.convert(_batch(input, 1000e18, 1, 1000e6));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        feed.set(1e8, block.timestamp);
        input.setDecimals(8);
        converter.convert(_batch(input, 1000e18, 1, 1000e6));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        input.setDecimals(18);
        converter.convert(_batch(input, 1000e18, 1, 1000e6));
        assertEq(core.totalNotified(), 1000e6);
        Token unsupported = new Token("BadUnits", 37);
        vm.expectRevert(LIQRewardConverterV4.OracleUnavailable.selector);
        converter.oracleFloor(address(unsupported), 1);
    }

    function testKnownRulesStillRequireSequencerButNoRulePathMatchesIAEROPolicy() public {
        Feed sequencer = new Feed();
        sequencer.set(1, block.timestamp); // Down.
        LIQRewardConverterV4 c = _newConverter(address(sequencer));
        assertEq(c.oracleFloor(address(input), 1e18), 0); // Exact iAERO early return.
        c.setRule(address(input), _fixed(18));
        vm.expectRevert(LIQRewardConverterV4.OracleUnavailable.selector);
        c.oracleFloor(address(input), 1e18);
    }

    function testRoutePermissionDeadlineAndRecipientCannotBypassMeasuredMinimum() public {
        _activate(true);
        input.mint(address(converter), 1000e18);
        policy.disable(address(route), route.swap.selector);
        converter.convert(_batch(input, 1000e18, 50e6, 50e6));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        policy.enable(address(route), route.swap.selector);
        LIQRewardConverterV4.Swap[] memory batch = _batch(input, 1000e18, 50e6, 50e6);
        batch[0].route.deadline = block.timestamp - 1;
        converter.convert(batch);
        batch[0].route.deadline = block.timestamp + 10 minutes + 1;
        converter.convert(batch);
        batch[0].route.deadline = block.timestamp + 60;
        batch[0].route.data = abi.encodeCall(route.swap, (address(input), address(usdc), 1000e18, 50e6, outsider));
        converter.convert(batch);
        assertEq(input.balanceOf(address(converter)), 1000e18);
        assertEq(usdc.balanceOf(outsider), 0); // Inner failure rolls back the entire fill.
        assertEq(input.allowance(address(converter), address(route)), 0);
        assertEq(core.totalNotified(), 0);
    }

    function testKeeperFunderPermissionsAndCountersRemainIndependentOfOracleSetting() public {
        _activate(false);
        input.mint(outsider, 10e18);
        vm.startPrank(outsider);
        input.approve(address(converter), 10e18);
        vm.expectRevert(LIQRewardConverterV4.NotAuthorized.selector);
        converter.notifyRewardAmount(address(input), 10e18);
        vm.expectRevert(LIQRewardConverterV4.NotAuthorized.selector);
        converter.convert(_batch(input, 10e18, 1, 1));
        vm.stopPrank();
        assertEq(converter.keeperCount(), 1);
        assertEq(converter.funderCount(), 1);
        converter.setKeeper(address(this), true);
        converter.setFunder(funder, true);
        assertEq(converter.keeperCount(), 1);
        assertEq(converter.funderCount(), 1);
        converter.setKeeper(address(this), false);
        converter.setFunder(funder, false);
        assertEq(converter.keeperCount(), 0);
        assertEq(converter.funderCount(), 0);
    }

    function testPausedFundingUsesActualReceiptAndNativeWrappingCounters() public {
        assertTrue(converter.paused());
        input.mint(funder, 100e18);
        input.setFee(500);
        vm.startPrank(funder);
        input.approve(address(converter), 100e18);
        converter.notifyRewardAmount(address(input), 100e18);
        vm.stopPrank();
        assertEq(input.balanceOf(address(converter)), 95e18);
        assertEq(converter.totalReceived(address(input)), 95e18);
        assertEq(converter.rewardsForEpoch(address(input), converter.currentEpoch()), 100e18);
        vm.deal(funder, 1 ether);
        vm.prank(funder);
        converter.notifyRewardAmount{value: 1 ether}(address(0), 1 ether);
        assertEq(weth.balanceOf(address(converter)), 1 ether);
        assertEq(converter.totalReceived(address(0)), 1 ether);
        vm.expectRevert();
        converter.convert(_batch(input, 95e18, 1, 1));
    }

    function testFrozenAndRetiredAssetsKeepLIQReserveAndGovernanceProtections() public {
        _activate(true);
        input.mint(address(converter), 1000e18);
        converter.setFrozen(address(input), true);
        converter.convert(_batch(input, 1000e18, 50e6, 50e6));
        assertEq(input.balanceOf(address(converter)), 1000e18);
        converter.setFrozen(address(input), false);
        converter.setRetired(address(input), true);
        uint256 at = converter.retiredAt(address(input));
        converter.convert(_batch(input, 1000e18, 50e6, 50e6));
        vm.expectRevert(LIQRewardConverterV4.BadFunding.selector);
        converter.notifyRewardAmount(address(input), 1);
        vm.expectRevert(LIQRewardConverterV4.NotExecutable.selector);
        converter.releaseRetired(address(input));
        vm.warp(at + 2 days);
        vm.prank(outsider); // Permissionless release still has a fixed LIQ reserve destination.
        converter.releaseRetired(address(input));
        assertEq(input.balanceOf(address(reserve)), 1000e18);
        assertEq(input.balanceOf(outsider), 0);
        assertEq(reserve.calls(address(input)), 0); // No treasury re-split/distribute call.
        assertTrue(converter.isRetired(address(input)));
        converter.sealBootstrap();
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRetired(address(input), false);
        converter.queueChange(keccak256(abi.encode("unretire", address(input))));
        vm.warp(block.timestamp + 2 days);
        converter.setRetired(address(input), false);
        assertFalse(converter.isRetired(address(input)));
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRetired(address(usdc), true);
        vm.expectRevert(LIQRewardConverterV4.InvalidConfiguration.selector);
        converter.setRetired(address(core), true);
    }

    function testPushFailureRetainsUSDCAndZeroAllowanceUntilExistingPoolHasStake() public {
        _activate(false);
        input.mint(address(converter), 1000e18);
        converter.convert(_batch(input, 1000e18, 50e6, 50e6));
        assertEq(usdc.balanceOf(address(converter)), 50e6);
        assertEq(core.totalNotified(), 0);
        assertEq(usdc.allowance(address(converter), address(core)), 0);
        _stake();
        converter.push();
        assertEq(usdc.balanceOf(address(converter)), 0);
        assertEq(core.totalNotified(), 50e6);
        assertEq(core.balanceOf(alice), 100e18);
        assertEq(core.rewardsDuration(), 3 days);
    }

    function testIsolatedBadFillDoesNotBlockHealthyNoRuleFillAndReentryCannotSpendAgain() public {
        _activate(true);
        Token healthy = new Token("Healthy", 8);
        input.mint(address(converter), 1000e18);
        healthy.mint(address(converter), 1e8);
        LIQRewardConverterV4.Swap[] memory batch = new LIQRewardConverterV4.Swap[](2);
        batch[0] = _batch(input, 1000e18, 50e6, 1)[0];
        batch[1] = _batch(healthy, 1e8, 25e6, 25e6)[0];
        LIQRewardConverterV4.Swap[] memory empty = new LIQRewardConverterV4.Swap[](0);
        route.setCallback(address(converter), abi.encodeCall(converter.convert, (empty)));
        converter.convert(batch);
        assertEq(input.balanceOf(address(converter)), 1000e18);
        assertEq(healthy.balanceOf(address(converter)), 0);
        assertEq(core.totalNotified(), 25e6);
        assertTrue(route.callbackFailed());
        assertEq(input.allowance(address(converter), address(route)), 0);
        assertEq(healthy.allowance(address(converter), address(route)), 0);
    }
}
