// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AeroIAEROChainlinkFreshTwapFeed} from "../src/AeroIAEROChainlinkFreshTwapFeed.sol";
import {PairPriceOracle} from "../src/PairPriceOracle.sol";
import {Token, Feed} from "./mocks/Mocks.sol";
import {AeroUSDMock, CLObservationMock, TickPriceHarness} from "./AeroIAEROTwapFeed.t.sol";

contract ChainlinkFreshTwapFeedTest is Test {
    Token iaero;
    Token aero;
    AeroUSDMock usd;
    Feed sequencer;
    CLObservationMock pool;
    AeroIAEROChainlinkFreshTwapFeed feed;
    TickPriceHarness math;
    uint256 anchor;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(100);
        anchor = block.timestamp - 30 days;
        iaero = new Token("iAERO", 18);
        aero = new Token("AERO", 18);
        usd = new AeroUSDMock();
        sequencer = new Feed();
        sequencer.set(0, block.timestamp);
        pool = new CLObservationMock(address(iaero), address(aero));
        math = new TickPriceHarness();
        feed = deploy(1800, 86400, 1e24, anchor);
    }

    function deploy(uint32 window, uint32 maxAge, uint128 liquidity, uint256 origin)
        internal returns (AeroIAEROChainlinkFreshTwapFeed)
    {
        return new AeroIAEROChainlinkFreshTwapFeed(
            address(iaero), address(aero), address(pool), address(usd), address(sequencer),
            window, maxAge, liquidity, origin
        );
    }

    function price() internal view returns (uint256) {
        (, int256 answer,,,) = feed.latestRoundData();
        return uint256(answer);
    }

    function refreshAt(uint256 timestamp) internal {
        vm.warp(timestamp);
        usd.set(1e8, timestamp);
        sequencer.set(0, timestamp);
        sequencer.setStart(timestamp - 7200);
    }

    function testFreshnessTimestampIsActualChainlinkRoundTime() public view {
        (uint80 round, int256 answer, uint256 start, uint256 at, uint80 answered) = feed.latestRoundData();
        assertEq(answer, 1e8);
        assertEq(feed.decimals(), 8);
        assertEq(round, block.number);
        assertEq(answered, round);
        assertLe(start, at);
        assertEq(at, block.timestamp);
    }

    function testAWeekWithoutPoolWritesStillPricesWithFreshChainlinkRound() public {
        pool.setObservation(uint32(block.timestamp - 7 days), true);
        assertEq(price(), 1e8);
        (,,, uint256 at,) = feed.latestRoundData();
        assertEq(at, block.timestamp);
    }

    function testDeploymentDoesNotRequireARecentTrade() public {
        pool.setObservation(uint32(block.timestamp - 7 days), true);
        feed = deploy(1800, 86400, 1e24, anchor);
        assertEq(price(), 1e8);
    }

    function testQuietPoolRemainsReadableAsTimePassesAndChainlinkUpdates() public {
        uint32 observedAt = pool.observedAt();
        refreshAt(block.timestamp + 14 days);
        assertEq(price(), 1e8);
        assertEq(pool.observedAt(), observedAt);
    }

    function testReadingDoesNotRefreshChainlinkTimestamp() public {
        usd.set(1e8, block.timestamp - 18 hours);
        (,,, uint256 at,) = feed.latestRoundData();
        assertEq(at, block.timestamp - 18 hours);
        vm.warp(block.timestamp + 10);
        (,,, uint256 later,) = feed.latestRoundData();
        assertEq(later, at);
    }

    function testStaleAEROStillFailsEvenWithNewPoolObservation() public {
        pool.setObservation(uint32(block.timestamp), true);
        usd.set(1e8, block.timestamp - 86401);
        vm.expectRevert(AeroIAEROChainlinkFreshTwapFeed.PriceUnavailable.selector);
        feed.latestRoundData();
    }

    function testExactChainlinkFreshnessBoundaryIsAccepted() public {
        usd.set(1e8, block.timestamp - 86400);
        assertEq(price(), 1e8);
    }

    function testFutureAndIncompleteAERORoundsFail() public {
        usd.set(1e8, block.timestamp + 1);
        vm.expectRevert(); feed.latestRoundData();
        usd.set(1e8, block.timestamp); usd.setAnswered(0);
        vm.expectRevert(); feed.latestRoundData();
    }

    function testZeroAndNegativeAEROPricesFail() public {
        usd.set(0, block.timestamp); vm.expectRevert(); feed.latestRoundData();
        usd.set(-1, block.timestamp); vm.expectRevert(); feed.latestRoundData();
    }

    function testNormalPegMovementChangesPriceInsteadOfFailingFreshness() public {
        pool.setTick(1859, 0);
        assertEq(price(), math.quote(1859) / 1e10);
        pool.setTick(-2232, 0);
        assertEq(price(), math.quote(-2232) / 1e10);
    }

    function testAEROUSDAndPoolExchangeRateBothAffectPrice() public {
        pool.setTick(1859, 0); usd.set(59615599, block.timestamp);
        assertEq(price(), Math.mulDiv(math.quote(1859), 596155990000000000, 1e28));
    }

    function testReversedPoolOrderPreservesPrice() public {
        pool.setTick(1859, 0); uint256 first = price();
        pool = new CLObservationMock(address(aero), address(iaero)); pool.setTick(-1859, 0);
        feed = deploy(1800, 86400, 1e24, anchor);
        assertEq(price(), first);
    }

    function testBothTokenOrdersRoundConservatively() public {
        pool.setTick(-2, 1); assertEq(price(), math.quote(-2) / 1e10);
        pool = new CLObservationMock(address(aero), address(iaero)); pool.setTick(1, 1);
        feed = deploy(1800, 86400, 1e24, anchor);
        assertEq(price(), math.quote(-2) / 1e10);
        pool.setTick(-2, 1); assertEq(price(), math.quote(1) / 1e10);
    }

    function testPairUsesOlderOfAEROAndUSDCChainlinkTimestamps() public {
        pool.setObservation(uint32(block.timestamp - 7 days), true);
        Feed usdc = new Feed(); usdc.set(1e8, block.timestamp - 18 hours);
        PairPriceOracle pair = new PairPriceOracle(address(feed), address(usdc), address(sequencer), 86400);
        assertEq(pair.price(), 1e24);
        assertEq(pair.updatedAt(), block.timestamp - 18 hours);
    }

    function testPairStillRejectsStaleUSDC() public {
        Feed usdc = new Feed();
        PairPriceOracle pair = new PairPriceOracle(address(feed), address(usdc), address(sequencer), 86400);
        usdc.set(1e8, block.timestamp - 86401);
        vm.expectRevert(); pair.price();
    }

    function testMetadataChangesFail() public {
        usd.setDecimals(9); vm.expectRevert(); feed.latestRoundData(); usd.setDecimals(8);
        usd.setDescriptionWrong(true); vm.expectRevert(); feed.latestRoundData(); usd.setDescriptionWrong(false);
        iaero.setDecimals(6); vm.expectRevert(); feed.latestRoundData();
    }

    function testSequencerDownAndGracePeriodFail() public {
        sequencer.set(1, block.timestamp); vm.expectRevert(); feed.latestRoundData();
        sequencer.set(0, block.timestamp); sequencer.setStart(block.timestamp - 3600);
        vm.expectRevert(); feed.latestRoundData();
        sequencer.setStart(block.timestamp - 3601); assertEq(price(), 1e8);
    }

    function testInvalidSequencerTimestampsFail() public {
        sequencer.setStart(0); vm.expectRevert(); feed.latestRoundData();
        sequencer.setStart(block.timestamp + 1); vm.expectRevert(); feed.latestRoundData();
        sequencer.setStart(block.timestamp - 7200); sequencer.set(0, 0);
        vm.expectRevert(); feed.latestRoundData();
    }

    function testUninitializedAndLockedPoolFail() public {
        pool.setObservation(uint32(block.timestamp), false); vm.expectRevert(); feed.latestRoundData();
        pool.setObservation(uint32(block.timestamp), true); pool.setUnlocked(false);
        vm.expectRevert(); feed.latestRoundData();
    }

    function testCurrentAndHistoricalLiquidityStillRequired() public {
        pool.setLiquidity(1e23, 2e24); vm.expectRevert(); feed.latestRoundData();
        pool.setLiquidity(2e24, 1e23); vm.expectRevert(); feed.latestRoundData();
    }

    function testMissingHistoryNeverFallsBackToSpotOrPeg() public {
        pool.setHistory(false, false, false); vm.expectRevert(); feed.latestRoundData();
    }

    function testMalformedHistoryAndZeroLiquidityDeltaFail() public {
        pool.setHistory(true, true, false); vm.expectRevert(); feed.latestRoundData();
        pool.setHistory(true, false, true); vm.expectRevert(); feed.latestRoundData();
    }

    function testChangedPoolCodeFails() public {
        vm.etch(address(pool), hex"00"); vm.expectRevert(); feed.latestRoundData();
    }

    function testFuturePoolTimestampIsRefusedWithoutARecentTradeRequirement() public {
        pool.setObservation(uint32(block.timestamp + 1), true);
        vm.expectRevert(); feed.latestRoundData();
    }

    function testObservationBeforeClockAnchorIsRefused() public {
        pool.setObservation(uint32(anchor - 1), true);
        vm.expectRevert(); feed.latestRoundData();
    }

    function testNativeClockRolloverRetainsFreshChainlinkTime() public {
        refreshAt((uint256(1) << 32) + 100);
        pool.setObservation(uint32(block.timestamp - 60), true);
        (,,, uint256 at,) = feed.latestRoundData();
        assertEq(at, block.timestamp); assertEq(price(), 1e8);
    }

    function testWindowSpanningClockRolloverAndInitializedRawZeroAreReadable() public {
        refreshAt((uint256(1) << 32) + 30);
        pool.setObservation(0, true);
        assertEq(price(), 1e8);
        (,,, uint256 at,) = feed.latestRoundData(); assertEq(at, block.timestamp);
    }

    function testFutureTimestampAcrossNativeClockRolloverFails() public {
        refreshAt((uint256(1) << 32) - 30);
        pool.setObservation(uint32(vm.getBlockTimestamp() + 60), true);
        vm.expectRevert(); feed.latestRoundData();
        refreshAt((uint256(1) << 32) + 30);
        pool.setObservation(uint32(vm.getBlockTimestamp() + 60), true);
        vm.expectRevert(); feed.latestRoundData();
    }

    function testFullNativeClockEraCannotAliasAnOldObservation() public {
        uint256 deadline = feed.validUntil();
        assertEq(deadline, anchor + (uint256(1) << 32));
        refreshAt(deadline - 1); pool.setObservation(uint32(block.timestamp - 60), true);
        assertEq(price(), 1e8);
        refreshAt(deadline); vm.expectRevert(); feed.latestRoundData();
    }

    function testDeploymentWithSameInputsHasSameRuntimeAtDifferentTimes() public {
        bytes32 initialHash = address(feed).codehash;
        vm.warp(block.timestamp + 10);
        AeroIAEROChainlinkFreshTwapFeed second = deploy(1800, 86400, 1e24, anchor);
        assertEq(address(second).codehash, initialHash);
    }

    function testBadConstructorParametersFail() public {
        vm.expectRevert(); deploy(299, 86400, 1e24, anchor);
        vm.expectRevert(); deploy(86401, 86400, 1e24, anchor);
        vm.expectRevert(); deploy(1800, 0, 1e24, anchor);
        vm.expectRevert(); deploy(1800, 86401, 1e24, anchor);
        vm.expectRevert(); deploy(1800, 86400, 0, anchor);
        vm.expectRevert(); deploy(1800, 86400, 1e24, 0);
        vm.expectRevert(); deploy(1800, 86400, 1e24, block.timestamp + 1);
    }

    function testMismatchedPoolTokensFail() public {
        pool = new CLObservationMock(address(iaero), address(usd));
        vm.expectRevert(); deploy(1800, 86400, 1e24, anchor);
    }

    function testOutOfRangeAndZeroRoundedPricesFail() public {
        pool.setTick(887273, 0); vm.expectRevert(); feed.latestRoundData();
        pool.setTick(-887272, 0); vm.expectRevert(); feed.latestRoundData();
    }

    function testFuzzPegMovesRemainMarketPrices(int24 raw) public {
        int24 tick = int24(bound(int256(raw), -20000, 20000));
        pool.setTick(tick, 0);
        assertEq(price(), math.quote(tick) / 1e10);
    }
}
