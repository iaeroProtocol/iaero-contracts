// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ILeafVoter} from "../src/interfaces/ILeafVoter.sol";

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    bool public failTransfers;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setFail(bool f) external {
        failTransfers = f;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (failTransfers) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// Returns nothing from transfer, like USDT on Ethereum.
contract MockNoReturnERC20 {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }
}

/// Reverts on every call.
contract MockRevertingToken {
    function balanceOf(address) external pure returns (uint256) {
        return 1;
    }

    function transfer(address, uint256) external pure returns (bool) {
        revert("nope");
    }
}

contract MockWETH {
    mapping(address => uint256) public balanceOf;

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// Pays a fixed set of rewards (ETH and tokens) to the recipient, only for the registered operator.
contract MockLeafVoter {
    address public operator;
    uint256 public tokenId;
    uint256 public ethReward;
    MockERC20 public token;
    uint256 public tokenReward;
    address public lastRecipient;

    constructor(uint256 tokenId_, MockERC20 token_) payable {
        tokenId = tokenId_;
        token = token_;
    }

    function setOperator(address op) external {
        operator = op;
    }

    function setRewards(uint256 eth, uint256 amount) external {
        ethReward = eth;
        tokenReward = amount;
    }

    function claimRewards(
        uint256 tokenId_,
        address recipient,
        ILeafVoter.FeeClaim[] calldata,
        ILeafVoter.IncentiveClaim[] calldata
    ) external {
        require(msg.sender == operator, "NotAuthorized");
        require(tokenId_ == tokenId, "tokenId");
        lastRecipient = recipient;
        if (tokenReward != 0) token.mint(recipient, tokenReward);
        if (ethReward != 0) {
            (bool ok,) = recipient.call{value: ethReward}("");
            require(ok, "eth");
        }
    }

    receive() external payable {}
}

/// Tries to re-enter the forwarder from inside a token transfer.
contract ReentrantToken {
    mapping(address => uint256) public balanceOf;
    address public target;
    bytes public data;

    function arm(address target_, bytes calldata data_) external {
        target = target_;
        data = data_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        if (target != address(0)) {
            address t = target;
            target = address(0);
            (bool ok,) = t.call(data);
            ok;
        }
        return true;
    }
}

contract MockVotingEscrow {
    mapping(uint256 => address) public ownerOf;

    function setOwner(uint256 id, address o) external {
        ownerOf[id] = o;
    }
}

/// transfer moves funds and returns a configurable raw payload (e.g. 2, or (true, x) as 64 bytes).
contract MockOddReturnToken {
    mapping(address => uint256) public balanceOf;
    bytes public payload;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setPayload(bytes calldata p) external {
        payload = p;
    }

    function transfer(address to, uint256 amount) external returns (bytes memory) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        bytes memory p = payload;
        assembly {
            return(add(p, 32), mload(p))
        }
    }
}

/// Refuses any single transfer above `cap` (an anti-whale per-transfer limit).
contract MockCappedToken {
    mapping(address => uint256) public balanceOf;
    uint256 public immutable cap;

    constructor(uint256 cap_) {
        cap = cap_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(amount <= cap, "over cap");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}
