// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

struct SwapRoute {
    address target;
    bytes data;
    uint256 deadline;
}

interface ISwapPolicy {
    function allowed(address target, bytes4 selector) external view returns (bool);
}

/// @notice Shared execution boundary for RewardSwapper and native Aero MetaRouter.
/// [SETTLED: frontend e5ec63b src/live/sweep.ts tradeRequest / encodeNativeSweeps]
/// Only the exact input is approved, output is measured at the owning contract,
/// and neither a keeper nor the router receives discretion over principal.
library RouteExecutor {
    using SafeERC20 for IERC20;

    error InvalidRoute();
    error RouteFailed();
    error WrongDelta();

    function execute(
        ISwapPolicy policy,
        IERC20 input,
        IERC20 output,
        uint256 amount,
        uint256 floor,
        SwapRoute calldata route
    ) internal returns (uint256 gained) {
        if (
            amount == 0 || floor == 0 || address(input) == address(output) || route.data.length < 4
                || route.data.length > 80_000 || route.target.code.length == 0 || route.deadline < block.timestamp
                || route.deadline > block.timestamp + 10 minutes || !policy.allowed(route.target, bytes4(route.data[:4]))
        ) revert InvalidRoute();
        uint256 beforeInput = input.balanceOf(address(this));
        uint256 beforeOutput = output.balanceOf(address(this));
        input.forceApprove(route.target, amount);
        // Do not copy arbitrary router revert/return bytes into memory.
        bool success;
        address target = route.target;
        bytes memory callData = route.data;
        assembly ("memory-safe") {
            success := call(gas(), target, 0, add(callData, 32), mload(callData), 0, 0)
        }
        if (!success) revert RouteFailed();
        input.forceApprove(route.target, 0);
        uint256 afterInput = input.balanceOf(address(this));
        uint256 afterOutput = output.balanceOf(address(this));
        if (afterInput > beforeInput || beforeInput - afterInput != amount || afterOutput < beforeOutput) {
            revert WrongDelta();
        }
        gained = afterOutput - beforeOutput;
        if (gained < floor) revert WrongDelta();
    }
}
