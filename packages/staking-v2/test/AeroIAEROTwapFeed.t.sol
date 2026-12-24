// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AeroIAEROTwapFeed} from "../src/AeroIAEROTwapFeed.sol";
import {TickPriceMath} from "../src/TickPriceMath.sol";
import {PairPriceOracle} from "../src/PairPriceOracle.sol";
import {Token, Feed} from "./mocks/Mocks.sol";

contract AeroUSDMock is Feed {
    bool public wrongDescription;
    function description() external view returns (string memory) { return wrongDescription ? "Wrong / USD" : "AERO / USD"; }
    function setDescriptionWrong(bool value_) external { wrongDescription = value_; }
    function setDecimals(uint8 value_) external { decimals = value_; }
}

contract CLObservationMock {
    address public token0;
    address public token1;
    uint128 public liquidity = 2e24;
    uint128 public historicalLiquidity = 2e24;
    uint32 public observedAt;
    int24 public tick;
    int56 public remainder;
    bool public unlocked = true;
    bool public initialized = true;
    bool public historyAvailable = true;
    bool public malformed;
    bool public zeroLiquidityDelta;
    constructor(address a, address b) { token0 = a; token1 = b; observedAt = uint32(block.timestamp - 60); }
    function setTick(int24 value_, int56 remainder_) external { tick = value_; remainder = remainder_; }
    function setLiquidity(uint128 current_, uint128 historical_) external { liquidity = current_; historicalLiquidity = historical_; }
    function setObservation(uint32 at_, bool initialized_) external { observedAt = at_; initialized = initialized_; }
    function setUnlocked(bool value_) external { unlocked = value_; }
    function setHistory(bool available_, bool malformed_, bool zeroDelta_) external { historyAvailable = available_; malformed = malformed_; zeroLiquidityDelta = zeroDelta_; }
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, bool) { return (uint160(1 << 96), tick, 0, 2, 2, unlocked); }
    function observations(uint256) external view returns (uint32, int56, uint160, bool) { return (observedAt, 0, 0, initialized); }
    function observe(uint32[] calldata ages) external view returns (int56[] memory ticks, uint160[] memory secondsPerLiquidity) {
        require(historyAvailable, "OLD");
        ticks = new int56[](malformed ? 1 : 2);
        secondsPerLiquidity = new uint160[](malformed ? 1 : 2);
        if (!malformed) {
            ticks[1] = int56(int256(tick) * int256(uint256(ages[0]))) + remainder;
            secondsPerLiquidity[1] = zeroLiquidityDelta ? 0 : uint160((uint256(ages[0]) << 128) / historicalLiquidity);
        }
    }
}

contract TickPriceHarness { function quote(int24 tick) external pure returns (uint256) { return TickPriceMath.quote(tick); } }

contract AeroIAEROTwapFeedTest is Test {
    Token iaero;
    Token aero;
    AeroUSDMock usd;
    Feed sequencer;
    CLObservationMock pool;
    AeroIAEROTwapFeed feed;
    TickPriceHarness math;
    uint32 constant WINDOW = 1800;

    function setUp() public {
        vm.warp(1_800_000_000); vm.roll(100);
        iaero = new Token("iAERO", 18); aero = new Token("AERO", 18);
        usd = new AeroUSDMock(); sequencer = new Feed(); sequencer.set(0, block.timestamp);
        pool = new CLObservationMock(address(iaero), address(aero));
        math = new TickPriceHarness(); feed = deploy(WINDOW, 3600, 86400, 1e24);
    }

    function deploy(uint32 window, uint32 poolAge, uint32 feedAge, uint128 liquidity) internal returns (AeroIAEROTwapFeed) {
        return new AeroIAEROTwapFeed(address(iaero), address(aero), address(pool), address(usd), address(sequencer), window, poolAge, feedAge, liquidity);
    }
    function price() internal view returns (uint256 value) { (, int256 answer,,,) = feed.latestRoundData(); return uint256(answer); }

    function testOneAEROAtOneUSDReturnsEightDecimalIAEROQuote() public view {
        (uint80 round, int256 answer, uint256 start, uint256 at, uint80 answered) = feed.latestRoundData();
        assertEq(answer, 1e8); assertEq(feed.decimals(), 8); assertEq(round, block.number); assertEq(answered, round); assertLe(start, at); assertEq(at, block.timestamp - 60);
    }
    function testAEROUSDAndIAEROExchangeRateBothAffectPrice() public {
        pool.setTick(1859, 0); usd.set(59615599, block.timestamp);
        assertEq(price(), Math.mulDiv(math.quote(1859), 596155990000000000, 1e28));
    }
    function testReversedPoolOrderQuotesTheSameUnderlying() public {
        pool.setTick(1859, 0); uint256 first = price();
        pool = new CLObservationMock(address(aero), address(iaero)); pool.setTick(-1859, 0);
        feed = deploy(WINDOW, 3600, 86400, 1e24); assertEq(price(), first);
    }
    function testNegativeFractionRoundsDownForToken0() public { pool.setTick(-2, 1); assertEq(price(), math.quote(-2) / 1e10); }
    function testPositiveFractionRoundsDownForToken0() public { pool.setTick(1, 1); assertEq(price(), math.quote(1) / 1e10); }
    function testInversePositiveFractionRoundsDown() public {
        pool = new CLObservationMock(address(aero), address(iaero)); pool.setTick(1, 1); feed = deploy(WINDOW, 3600, 86400, 1e24);
        assertEq(price(), math.quote(-2) / 1e10);
    }
    function testInverseNegativeFractionRoundsDown() public {
        pool = new CLObservationMock(address(aero), address(iaero)); pool.setTick(-2, 1); feed = deploy(WINDOW, 3600, 86400, 1e24);
        assertEq(price(), math.quote(1) / 1e10);
    }
    function testOldestSourceTimestampIsNotRefreshedByARead() public {
        usd.set(1e8, block.timestamp - 18 hours);
        (,,, uint256 at,) = feed.latestRoundData(); assertEq(at, block.timestamp - 18 hours);
        vm.warp(block.timestamp + 10); (,,, uint256 later,) = feed.latestRoundData(); assertEq(later, at);
    }
    function testComposesWithExistingPairPriceOracleAndUSDCReference() public {
        Feed usdc = new Feed(); usdc.set(1e8, block.timestamp - 18 hours);
        PairPriceOracle pair = new PairPriceOracle(address(feed), address(usdc), address(sequencer), 86400);
        assertEq(pair.price(), 1e24); assertEq(pair.decimals(), 24); assertEq(pair.updatedAt(), block.timestamp - 18 hours);
    }
    function testStaleAEROFeedFailsWithoutRefreshingItsTimestamp() public { usd.set(1e8, block.timestamp - 86401); vm.expectRevert(); feed.latestRoundData(); }
    function testExactFeedFreshnessBoundaryIsAccepted() public { usd.set(1e8, block.timestamp - 86400); assertEq(price(), 1e8); }
    function testFutureAERORoundFails() public { usd.set(1e8, block.timestamp + 1); vm.expectRevert(); feed.latestRoundData(); }
    function testIncompleteRoundFails() public { usd.setAnswered(0); vm.expectRevert(); feed.latestRoundData(); }
    function testZeroAndNegativeAnswersFail() public {
        usd.set(0, block.timestamp); vm.expectRevert(); feed.latestRoundData();
        usd.set(-1, block.timestamp); vm.expectRevert(); feed.latestRoundData();
    }
    function testChangedFeedMetadataFails() public {
        usd.setDecimals(9); vm.expectRevert(); feed.latestRoundData(); usd.setDecimals(8);
        usd.setDescriptionWrong(true); vm.expectRevert(); feed.latestRoundData();
    }
    function testChangedTokenDecimalsFail() public { iaero.setDecimals(6); vm.expectRevert(); feed.latestRoundData(); }
    function testSequencerDownAndRecoveryGraceFail() public {
        sequencer.set(1, block.timestamp); vm.expectRevert(); feed.latestRoundData(); sequencer.set(0, block.timestamp);
        sequencer.setStart(block.timestamp - 3600); vm.expectRevert(); feed.latestRoundData();
        sequencer.setStart(block.timestamp - 3601); assertEq(price(), 1e8);
    }
    function testInvalidSequencerTimestampsFail() public {
        sequencer.setStart(0); vm.expectRevert(); feed.latestRoundData();
        sequencer.setStart(block.timestamp + 1); vm.expectRevert(); feed.latestRoundData();
    }
    function testStaleAndFuturePoolObservationFail() public {
        pool.setObservation(uint32(block.timestamp - 3601), true); vm.expectRevert(); feed.latestRoundData();
        pool.setObservation(uint32(block.timestamp + 1), true); vm.expectRevert(); feed.latestRoundData();
    }
    function rollover(uint256 timestamp) internal {
        vm.warp(timestamp);
        usd.set(1e8, timestamp); sequencer.set(0, timestamp); sequencer.setStart(timestamp - 7200);
    }
    function testFreshObservationAfterNativeClockRolloverRetainsFullTimestamp() public {
        rollover((uint256(1) << 32) + 100);
        pool.setObservation(uint32(vm.getBlockTimestamp() - 60), true);
        (,,, uint256 at,) = feed.latestRoundData(); assertEq(at, vm.getBlockTimestamp() - 60);
        assertEq(price(), 1e8);
    }
    function testWindowSpanningNativeClockRolloverIsReadable() public {
        rollover((uint256(1) << 32) + 30);
        pool.setObservation(uint32(vm.getBlockTimestamp() - 60), true);
        (,,, uint256 at,) = feed.latestRoundData(); assertEq(at, vm.getBlockTimestamp() - 60);
    }
    function testInitializedZeroRawTimestampAtRolloverIsValid() public {
        rollover((uint256(1) << 32) + 30); pool.setObservation(0, true);
        (,,, uint256 at,) = feed.latestRoundData(); assertEq(at, uint256(1) << 32);
        pool.setObservation(0, false); vm.expectRevert(); feed.latestRoundData();
    }
    function testDeploymentAfterRolloverComposesWithExistingPair() public {
        rollover((uint256(1) << 32) + 30); pool.setObservation(0, true);
        feed = deploy(WINDOW, 3600, 86400, 1e24);
        Feed usdc = new Feed();
        PairPriceOracle pair = new PairPriceOracle(address(feed), address(usdc), address(sequencer), 86400);
        assertEq(pair.price(), 1e24); assertEq(pair.updatedAt(), uint256(1) << 32);
    }
    function testStaleObservationAcrossRolloverStillFails() public {
        rollover((uint256(1) << 32) + 30);
        pool.setObservation(uint32(vm.getBlockTimestamp() - 3601), true);
        vm.expectRevert(); feed.latestRoundData();
    }
    function testFutureObservationOnEitherSideOfRolloverStillFails() public {
        rollover((uint256(1) << 32) - 30); pool.setObservation(uint32(vm.getBlockTimestamp() + 60), true);
        vm.expectRevert(); feed.latestRoundData();
        rollover((uint256(1) << 32) + 30); pool.setObservation(uint32(vm.getBlockTimestamp() + 60), true);
        vm.expectRevert(); feed.latestRoundData();
    }
    function testAncientUnwrappedPoolObservationDoesNotBecomeFreshAtRollover() public {
        rollover((uint256(1) << 32) + 30); pool.setObservation(1_800_000_000, true);
        vm.expectRevert(); feed.latestRoundData();
    }
    function testAncientSameModuloObservationCannotPassAfterOneWholeEra() public {
        uint256 originalAt = vm.getBlockTimestamp();
        // Leave the native pool point untouched; refresh only the full-width feeds.
        rollover(originalAt + (uint256(1) << 32));
        vm.expectRevert(); feed.latestRoundData();
    }
    function testExplicitLifetimeBoundaryRefusesAmbiguousEraEvenWithFreshInputs() public {
        uint256 deadline = feed.validUntil();
        assertEq(deadline, feed.deployedAt() + (uint256(1) << 32) - feed.maxPoolAge());
        rollover(deadline - 1); pool.setObservation(uint32(vm.getBlockTimestamp() - 60), true);
        assertEq(price(), 1e8);
        rollover(deadline); pool.setObservation(uint32(vm.getBlockTimestamp() - 60), true);
        vm.expectRevert(); feed.latestRoundData();
    }
    function testUninitializedAndLockedPoolFail() public {
        pool.setObservation(uint32(block.timestamp), false); vm.expectRevert(); feed.latestRoundData();
        pool.setObservation(uint32(block.timestamp), true); pool.setUnlocked(false); vm.expectRevert(); feed.latestRoundData();
    }
    function testCurrentAndHistoricalLiquidityMustBothPass() public {
        pool.setLiquidity(1e23, 2e24); vm.expectRevert(); feed.latestRoundData();
        pool.setLiquidity(2e24, 1e23); vm.expectRevert(); feed.latestRoundData();
    }
    function testMissingHistoryDoesNotFallBackToSpot() public { pool.setHistory(false, false, false); vm.expectRevert(); feed.latestRoundData(); }
    function testMalformedHistoryAndZeroLiquidityDeltaFail() public {
        pool.setHistory(true, true, false); vm.expectRevert(); feed.latestRoundData();
        pool.setHistory(true, false, true); vm.expectRevert(); feed.latestRoundData();
    }
    function testOutOfRangeAndZeroRoundedPriceFail() public {
        pool.setTick(887273, 0); vm.expectRevert(); feed.latestRoundData();
        pool.setTick(-887272, 0); vm.expectRevert(); feed.latestRoundData();
    }
    function testPoolCodeChangeFails() public { vm.etch(address(pool), hex"00"); vm.expectRevert(); feed.latestRoundData(); }
    function testConstructorRejectsInvalidPolicyAndMismatchedTokens() public {
        vm.expectRevert(); deploy(299, 3600, 86400, 1e24); vm.expectRevert(); deploy(86401, 3600, 86400, 1e24);
        vm.expectRevert(); deploy(WINDOW, 0, 86400, 1e24); vm.expectRevert(); deploy(WINDOW, 3600, 86401, 1e24); vm.expectRevert(); deploy(WINDOW, 3600, 86400, 0);
        pool = new CLObservationMock(address(iaero), address(usd)); vm.expectRevert(); deploy(WINDOW, 3600, 86400, 1e24);
    }
    function testIndependentDecimalReferenceVectorsNeverRoundUp() public view {
        string memory vectors = vm.readFile("test/fixtures/aero-tick-quotes.json");
        uint256 count = vm.parseJsonUint(vectors, ".count");
        for (uint256 i; i < count; i++) {
            string memory path = string.concat(".cases[", vm.toString(i), "]");
            int24 tick = int24(vm.parseJsonInt(vectors, string.concat(path, ".tick")));
            uint256 expected = vm.parseUint(vm.parseJsonString(vectors, string.concat(path, ".floor")));
            uint256 value = math.quote(tick); assertLe(value, expected); assertLe(expected - value, expected / 1e24 + 2);
        }
    }
    function testFuzzReciprocalQuotesCannotCreateValue(int24 raw) public view {
        int24 tick = int24(bound(int256(raw), -887272, 887272));
        assertLe(math.quote(tick) * math.quote(-tick), 1e36);
    }
}
