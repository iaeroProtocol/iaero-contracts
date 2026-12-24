// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Conservative 18-decimal quote for the CL price base 1.0001^tick.
/// Exponentiation by squaring uses 36 decimal places. Positive powers round
/// down; reciprocal denominators round up, so the final quote never rounds up.
library TickPriceMath {
    uint256 private constant SCALE = 1e36;
    int24 internal constant MAX_TICK = 887272;
    error InvalidTick();

    function quote(int24 tick) internal pure returns (uint256) {
        if (tick < -MAX_TICK || tick > MAX_TICK) revert InvalidTick();
        bool reciprocal = tick < 0;
        uint256 power = uint256(int256(reciprocal ? -tick : tick));
        uint256 value = SCALE;
        uint256 factor = SCALE + SCALE / 10000;
        Math.Rounding rounding = reciprocal ? Math.Rounding.Ceil : Math.Rounding.Floor;
        while (power != 0) {
            if ((power & 1) != 0) value = Math.mulDiv(value, factor, SCALE, rounding);
            power >>= 1;
            if (power != 0) factor = Math.mulDiv(factor, factor, SCALE, rounding);
        }
        return reciprocal ? Math.mulDiv(1e18, SCALE, value) : value / 1e18;
    }
}
