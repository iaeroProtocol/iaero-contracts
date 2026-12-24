// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAggregator} from "./RewardConverter.sol";

/// @notice Immutable iAERO/USDC reference adapter, suitable for the vault's
/// underlying price interface. A production iAERO market feed is REQUIRED;
/// protocol AERO backing is not treated as an iAERO redemption guarantee.
/// Both feeds quote whole-token USD values. Select and audit them before launch.
contract PairPriceOracle {
    IAggregator public immutable iaeroUSD;
    IAggregator public immutable usdcUSD;
    IAggregator public immutable sequencer;
    uint8 public immutable iaeroDecimals;
    uint8 public immutable usdcDecimals;
    uint256 public immutable maxAge;

    error InvalidPrice();

    constructor(address iaeroFeed, address usdcFeed, address sequencer_, uint256 age) {
        if (
            iaeroFeed.code.length == 0 || usdcFeed.code.length == 0 || age == 0 || age > 1 days
                || (sequencer_ != address(0) && sequencer_.code.length == 0)
        ) revert InvalidPrice();
        iaeroUSD = IAggregator(iaeroFeed);
        usdcUSD = IAggregator(usdcFeed);
        sequencer = IAggregator(sequencer_);
        iaeroDecimals = iaeroUSD.decimals();
        usdcDecimals = usdcUSD.decimals();
        if (iaeroDecimals > 36 || usdcDecimals > 36) revert InvalidPrice();
        maxAge = age;
        _read();
    }

    function decimals() external pure returns (uint8) {
        return 24;
    }

    function description() external pure returns (string memory) {
        return "iAERO / USDC";
    }

    function updatedAt() external view returns (uint256 at) {
        (,, at) = _read();
    }

    function price() external view returns (uint256 value) {
        (uint256 a, uint256 u,) = _read();
        value = Math.mulDiv(a, 1e24, u);
        if (value == 0) revert InvalidPrice();
    }

    function _read() private view returns (uint256 a, uint256 u, uint256 at) {
        if (address(sequencer) != address(0)) {
            (, int256 answer, uint256 start, uint256 updated,) = sequencer.latestRoundData();
            if (
                answer != 0 || start == 0 || start > block.timestamp || updated == 0 || updated > block.timestamp
                    || block.timestamp - start <= 1 hours
            ) revert InvalidPrice();
        }
        uint256 atA;
        uint256 atU;
        (a, atA) = _feed(iaeroUSD, iaeroDecimals);
        (u, atU) = _feed(usdcUSD, usdcDecimals);
        at = atA < atU ? atA : atU;
    }

    function _feed(IAggregator feed, uint8 expectedDecimals) private view returns (uint256 value, uint256 at) {
        (uint80 round, int256 answer,, uint256 timestamp, uint80 answered) = feed.latestRoundData();
        if (
            feed.decimals() != expectedDecimals || answer <= 0 || round == 0 || answered < round || timestamp == 0
                || timestamp > block.timestamp || block.timestamp - timestamp > maxAge
        ) revert InvalidPrice();
        value = Math.mulDiv(uint256(answer), 1e18, 10 ** expectedDecimals);
        if (value == 0) revert InvalidPrice();
        at = timestamp;
    }
}
