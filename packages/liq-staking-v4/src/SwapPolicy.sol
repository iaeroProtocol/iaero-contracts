// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ISwapPolicy} from "./RouteExecutor.sol";

/// @notice Additions wait two days; removing a route is immediate.
/// Bootstrap additions are explicit and permanently disabled by sealBootstrap.
contract SwapPolicy is Ownable2Step, ISwapPolicy {
    uint256 public constant DELAY = 2 days;
    uint256 public constant WINDOW = 7 days;
    bool public bootstrap = true;
    uint256 public allowedRouteCount;
    mapping(address => mapping(bytes4 => bool)) public allowed;
    mapping(bytes32 => uint256) public queuedAt;

    error InvalidPolicy();

    event RouteQueued(address indexed target, bytes4 selector, uint256 executableAt);
    event RouteSet(address indexed target, bytes4 selector, bool enabled);
    event BootstrapSealed();

    constructor(address owner_) Ownable(owner_) {}

    function queue(address target, bytes4 selector) external onlyOwner {
        if (target.code.length == 0 || selector == bytes4(0)) revert InvalidPolicy();
        uint256 at = block.timestamp + DELAY;
        queuedAt[keccak256(abi.encode(target, selector))] = at;
        emit RouteQueued(target, selector, at);
    }

    function enable(address target, bytes4 selector) external onlyOwner {
        if (target.code.length == 0 || selector == bytes4(0)) revert InvalidPolicy();
        bytes32 key = keccak256(abi.encode(target, selector));
        uint256 at = queuedAt[key];
        if (!bootstrap && (at == 0 || block.timestamp < at || block.timestamp > at + WINDOW)) revert InvalidPolicy();
        delete queuedAt[key];
        if (!allowed[target][selector]) ++allowedRouteCount;
        allowed[target][selector] = true;
        emit RouteSet(target, selector, true);
    }

    function disable(address target, bytes4 selector) external onlyOwner {
        if (allowed[target][selector]) --allowedRouteCount;
        delete allowed[target][selector];
        delete queuedAt[keccak256(abi.encode(target, selector))];
        emit RouteSet(target, selector, false);
    }

    function sealBootstrap() external onlyOwner {
        if (!bootstrap) revert InvalidPolicy();
        bootstrap = false;
        emit BootstrapSealed();
    }

    function renounceOwnership() public view override onlyOwner {
        revert InvalidPolicy();
    }
}
