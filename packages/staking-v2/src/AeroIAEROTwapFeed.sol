// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {TickPriceMath} from "./TickPriceMath.sol";

interface IAeroCLObservationPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function liquidity() external view returns (uint128);
    // [VERIFIED: deployed Base CL pool 0x361D...08EB, finalized block 53451809]
    // Aero's slot0 has six outputs; there is no Uniswap feeProtocol field.
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, bool);
    function observations(uint256 index) external view returns (uint32, int56, uint160, bool);
    function observe(uint32[] calldata secondsAgos) external view returns (int56[] memory, uint160[] memory);
}

interface IAeroUSDReference {
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice Latest-value iAERO/USD reference: CL iAERO/AERO tick average times an
/// injected Chainlink-style AERO/USD reference. This is a composite adapter,
/// not a Chainlink-published iAERO feed or a historical round archive.
/// @dev Configuration, market liquidity and AERO migration applicability require
/// independent risk approval. No spot-price or backing-value fallback exists.
contract AeroIAEROTwapFeed {
    IAeroCLObservationPool public immutable pool;
    IAeroUSDReference public immutable aeroUSD;
    IAeroUSDReference public immutable sequencer;
    IERC20Metadata public immutable iAERO;
    IERC20Metadata public immutable AERO;
    bytes32 public immutable poolCodeHash;
    uint8 public immutable referenceDecimals;
    bool public immutable iaeroIsToken0;
    uint32 public immutable twapWindow;
    uint32 public immutable maxPoolAge;
    uint32 public immutable maxFeedAge;
    uint128 public immutable minLiquidity;
    uint256 public immutable deployedAt;
    uint256 public immutable validUntil;

    error InvalidConfiguration();
    error PriceUnavailable();

    constructor(
        address iaero_,
        address aero_,
        address pool_,
        address aeroUSD_,
        address sequencer_,
        uint32 window_,
        uint32 poolAge_,
        uint32 feedAge_,
        uint128 liquidity_
    ) {
        if (
            iaero_.code.length == 0 || aero_.code.length == 0 || pool_.code.length == 0
                || aeroUSD_.code.length == 0 || sequencer_.code.length == 0 || iaero_ == aero_
                || window_ < 300 || window_ > 1 days || poolAge_ == 0 || poolAge_ > 1 days || feedAge_ == 0
                || feedAge_ > 1 days || liquidity_ == 0
        ) revert InvalidConfiguration();
        iAERO = IERC20Metadata(iaero_);
        AERO = IERC20Metadata(aero_);
        pool = IAeroCLObservationPool(pool_);
        aeroUSD = IAeroUSDReference(aeroUSD_);
        sequencer = IAeroUSDReference(sequencer_);
        if (iAERO.decimals() != 18 || AERO.decimals() != 18) revert InvalidConfiguration();
        address zero = pool.token0();
        address one = pool.token1();
        if (!((zero == iaero_ && one == aero_) || (zero == aero_ && one == iaero_))) {
            revert InvalidConfiguration();
        }
        iaeroIsToken0 = zero == iaero_;
        poolCodeHash = pool_.codehash;
        referenceDecimals = aeroUSD.decimals();
        if (referenceDecimals > 36) revert InvalidConfiguration();
        twapWindow = window_;
        maxPoolAge = poolAge_;
        maxFeedAge = feedAge_;
        minLiquidity = liquidity_;
        deployedAt = block.timestamp;
        // An accepted initial observation cannot alias a fresh timestamp after
        // an entire native clock era. Expire before that ambiguity is possible.
        validUntil = block.timestamp + (uint256(1) << 32) - poolAge_;
        _read();
    }

    function decimals() external pure returns (uint8) { return 8; }

    function description() external pure returns (string memory) {
        return "iAERO / USD (Aero CL TWAP x Chainlink)";
    }

    /// @dev Round identifiers are composite observation blocks, not upstream
    /// Chainlink phase/round identifiers. updatedAt is the oldest source time;
    /// a current read never makes an old feed or pool observation fresh.
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        (uint256 value, uint256 at) = _read();
        roundId = uint80(block.number);
        if (roundId == 0) revert PriceUnavailable();
        answer = int256(value);
        updatedAt = at;
        uint256 start = block.timestamp - twapWindow;
        startedAt = start < at ? start : at;
        answeredInRound = roundId;
    }

    function _read() private view returns (uint256 value, uint256 at) {
        if (block.timestamp < deployedAt || block.timestamp >= validUntil) revert PriceUnavailable();
        (, int256 status, uint256 recoveredAt, uint256 seqAt,) = sequencer.latestRoundData();
        if (
            status != 0 || recoveredAt == 0 || recoveredAt > block.timestamp || seqAt == 0
                || seqAt > block.timestamp || block.timestamp - recoveredAt <= 1 hours
        ) revert PriceUnavailable();
        if (
            address(pool).codehash != poolCodeHash || iAERO.decimals() != 18 || AERO.decimals() != 18
                || aeroUSD.decimals() != referenceDecimals
                || keccak256(bytes(aeroUSD.description())) != keccak256("AERO / USD")
        ) revert PriceUnavailable();
        (uint80 round, int256 usd,, uint256 feedAt, uint80 answered) = aeroUSD.latestRoundData();
        if (
            round == 0 || answered < round || usd <= 0 || feedAt == 0 || feedAt > block.timestamp
                || block.timestamp - feedAt > maxFeedAge
        ) revert PriceUnavailable();

        (,, uint16 index,,, bool unlocked) = pool.slot0();
        (uint32 poolAt,,, bool initialized) = pool.observations(index);
        // The native oracle clock wraps modulo 2^32. Reconstruct the most recent
        // full-width observation time, retaining age rather than refreshing it.
        uint32 poolAge;
        unchecked { poolAge = uint32(block.timestamp) - poolAt; }
        if (
            !unlocked || !initialized || poolAge > maxPoolAge || uint256(poolAge) > block.timestamp
                || pool.liquidity() < minLiquidity
                || block.timestamp < twapWindow
        ) revert PriceUnavailable();
        uint256 poolTime = block.timestamp - poolAge;
        if (poolTime == 0) revert PriceUnavailable();
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapWindow;
        (int56[] memory ticks, uint160[] memory liquidities) = pool.observe(secondsAgos);
        if (ticks.length != 2 || liquidities.length != 2) revert PriceUnavailable();
        int56 delta;
        uint160 liquidityDelta;
        unchecked { delta = ticks[1] - ticks[0]; liquidityDelta = liquidities[1] - liquidities[0]; }
        if (liquidityDelta == 0) revert PriceUnavailable();
        // [VERIFIED: CL cumulative seconds-per-liquidity uses Q128 precision.]
        uint256 harmonicLiquidity = uint256(twapWindow) * type(uint160).max / (uint256(liquidityDelta) << 32);
        if (harmonicLiquidity < minLiquidity || harmonicLiquidity > type(uint128).max) revert PriceUnavailable();

        int256 period = int256(uint256(twapWindow));
        int256 average = int256(delta) / period;
        int256 remainder = int256(delta) % period;
        if (iaeroIsToken0) {
            if (remainder < 0) average--;
        } else {
            if (remainder > 0) average++;
            average = -average;
        }
        if (average < -887272 || average > 887272) revert PriceUnavailable();
        uint256 aeroPerIAERO = TickPriceMath.quote(int24(average));
        uint256 usdWad = Math.mulDiv(uint256(usd), 1e18, 10 ** referenceDecimals);
        value = Math.mulDiv(aeroPerIAERO, usdWad, 1e28);
        if (value == 0 || value > uint256(type(int256).max)) revert PriceUnavailable();
        at = feedAt < poolTime ? feedAt : poolTime;
    }
}
