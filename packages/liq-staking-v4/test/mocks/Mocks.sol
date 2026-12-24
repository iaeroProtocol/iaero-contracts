// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract Token is ERC20, ERC20Permit {
    uint8 private unit;
    bool public blocked;
    uint256 public feeBps;

    constructor(string memory name_, uint8 decimals_) ERC20(name_, name_) ERC20Permit(name_) {
        unit = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return unit;
    }

    function setDecimals(uint8 d) external {
        unit = d;
    }

    function setBlocked(bool b) external {
        blocked = b;
    }

    function setFee(uint256 fee) external {
        feeBps = fee;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 amount) internal virtual override {
        if (from != address(0) && to != address(0)) {
            require(!blocked, "token unavailable");
            if (feeBps != 0) {
                uint256 fee = amount * feeBps / 10000;
                super._update(from, address(0), fee);
                amount -= fee;
            }
        }
        super._update(from, to, amount);
    }
}

contract WrappedToken is Token {
    constructor() Token("WETH", 18) {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }
}

contract ReferenceOracle {
    uint256 public value = 1e24;
    uint256 public timestamp;
    bool public unavailable;

    constructor() {
        timestamp = block.timestamp;
    }

    function set(uint256 v, uint256 at) external {
        value = v;
        timestamp = at;
    }

    function setUnavailable(bool b) external {
        unavailable = b;
    }

    function price() external view returns (uint256) {
        require(!unavailable, "oracle unavailable");
        return value;
    }

    function decimals() external pure returns (uint8) {
        return 24;
    }

    function description() external pure returns (string memory) {
        return "iAERO / USDC";
    }

    function updatedAt() external view returns (uint256) {
        return timestamp;
    }
}

contract Feed {
    uint8 public decimals = 8;
    int256 public value = 1e8;
    uint256 public at;
    uint256 public start;
    uint80 public round = 1;
    uint80 public answered = 1;

    constructor() {
        at = block.timestamp;
        start = block.timestamp - 2 hours;
    }

    function set(int256 v, uint256 timestamp) external {
        value = v;
        at = timestamp;
    }

    function setStart(uint256 v) external {
        start = v;
    }

    function setAnswered(uint80 a) external {
        answered = a;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (round, value, start, at, answered);
    }
}

contract Router {
    bool public fail;
    bool public callbackFailed;
    address public callback;
    bytes public callbackData;

    function setFail(bool f) external {
        fail = f;
    }

    function setCallback(address target, bytes calldata data) external {
        callback = target;
        callbackData = data;
    }

    function swap(address input, address output, uint256 amount, uint256 received, address receiver) external {
        require(!fail, "route unavailable");
        IERC20(input).transferFrom(msg.sender, address(this), amount);
        if (callback != address(0)) {
            (bool ok,) = callback.call(callbackData);
            callbackFailed = !ok;
        }
        Token(output).mint(receiver, received);
    }
}

contract Treasury {
    mapping(address => uint256) public calls;

    function distribute(address token) external {
        calls[token]++;
    }
}

contract LegacyVault {
    address public immutable AERO;
    address public immutable iAERO;
    address public immutable treasury;

    constructor(address a, address i, address t) {
        AERO = a;
        iAERO = i;
        treasury = t;
    }

    function primaryNFT() external pure returns (uint256) {
        return 1584;
    }

    function sweepERC20(address[] calldata tokens, address to) external returns (uint256[] memory amounts) {
        amounts = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            amounts[i] = IERC20(tokens[i]).balanceOf(address(this));
            IERC20(tokens[i]).transfer(to, amounts[i]);
        }
    }

    function sweepETH(address to) external returns (uint256 amount) {
        amount = address(this).balance;
        (bool ok,) = to.call{value: amount}("");
        require(ok);
    }

    receive() external payable {}
}
