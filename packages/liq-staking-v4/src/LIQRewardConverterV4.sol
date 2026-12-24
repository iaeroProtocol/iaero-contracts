// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IUSDCRewardSink {
    function rewardToken() external view returns (IERC20);
    function notifyRewardAmount(uint256 amount) external;
}

import {ISwapPolicy, SwapRoute, RouteExecutor} from "./RouteExecutor.sol";

interface IWETH is IERC20 {
    function deposit() external payable;
}

interface IAggregator {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice Converter for the already-split LIQ reward leg. It makes no additional split.
/// @dev V4 restores the configurable iAERO oracle policy; LIQ sink/reserve logic is retained.
/// This is a new trust model and source review, not the prior mandatory-oracle M03 closure.
contract LIQRewardConverterV4 is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Mode {
        NONE,
        FIXED,
        FEED
    }

    struct Rule {
        Mode mode;
        uint8 decimals;
        uint16 lossBps;
        uint32 maxAge;
        address feed;
        address feed2;
        uint256 fixedUsd; // 1e18 USD per whole token; USDC output is divided by its own reference.
    }

    struct Swap {
        address token;
        uint256 amount;
        uint256 minimum;
        uint256 gasLimit;
        SwapRoute route;
    }

    IUSDCRewardSink public immutable staking;
    IERC20 public immutable USDC;
    IWETH public immutable WETH;
    address public immutable retiredReserve;
    address public immutable sequencer;
    ISwapPolicy public immutable swapPolicy;
    uint256 public constant DELAY = 2 days;
    uint256 public constant WINDOW = 7 days;
    uint256 public constant MAX_SWAPS = 32;
    uint256 public minPushUSDC = 1e6;
    bool public bootstrap = true;
    bool public requireOracle; // Same owner-configurable default as the working iAERO converter.
    uint256 public keeperCount;
    uint256 public funderCount;
    uint256 public configuredRuleCount = 1; // Built-in USDC reference.
    mapping(address => bool) public keepers;
    mapping(address => bool) public allowedFunders;
    mapping(address => bool) public frozen;
    mapping(address => uint256) public retiredAt;
    mapping(address => Rule) public rules;
    mapping(address => bool) public configured;
    mapping(bytes32 => uint256) public queuedAt;
    mapping(address => mapping(uint256 => uint256)) public rewardsForEpoch;
    mapping(address => uint256) public totalReceived;

    error InvalidConfiguration();
    error NotAuthorized();
    error BadFunding();
    error NotExecutable();
    error OracleUnavailable();
    error NotSelf();

    event Funded(address indexed token, uint256 indexed epoch, uint256 requested, uint256 received);
    event Converted(address indexed token, uint256 amount, uint256 usdc, uint256 floor);
    event ConversionFailed(address indexed token, uint256 amount);
    event Pushed(uint256 usdc);
    event PushFailed(uint256 usdc);
    event ChangeQueued(bytes32 indexed hash, uint256 executableAt);
    event RuleSet(address indexed token, Rule rule);
    event KeeperSet(address indexed keeper, bool allowed);
    event FunderSet(address indexed funder, bool allowed);
    event Frozen(address indexed token, bool frozen);
    event Retired(address indexed token, uint256 at);
    event Released(address indexed token, uint256 amount);
    event OracleRequired(bool required);
    event MinPushSet(uint256 amount);
    event BootstrapSealed();

    constructor(
        address staking_,
        address retiredReserve_,
        address weth_,
        address policy_,
        address sequencer_,
        address owner_
    ) Ownable(owner_) {
        if (
            staking_.code.length == 0 || retiredReserve_ == address(0) || weth_.code.length == 0
                || policy_.code.length == 0
        ) revert InvalidConfiguration();
        staking = IUSDCRewardSink(staking_);
        USDC = staking.rewardToken();
        WETH = IWETH(weth_);
        retiredReserve = retiredReserve_;
        if (address(USDC) == address(0) || address(USDC) == weth_ || address(USDC) == staking_) {
            revert InvalidConfiguration();
        }
        swapPolicy = ISwapPolicy(policy_);
        if (sequencer_ != address(0) && sequencer_.code.length == 0) revert InvalidConfiguration();
        sequencer = sequencer_;

        configured[address(USDC)] = true;
        rules[address(USDC)] = Rule(Mode.FIXED, 6, 0, 1 days, address(0), address(0), 1e18);
        _pause();
    }

    function isRetired(address token) public view returns (bool) {
        return token == address(staking) || retiredAt[token] != 0;
    }

    /// @notice Compatibility with the deployed harvester keeper's funding audit.
    /// This groups intake records only; users receive the common USDC stream.
    function currentEpoch() public view returns (uint256) {
        return block.timestamp / 1 weeks * 1 weeks;
    }

    // Intake deliberately stays open during a converter pause. Rejection by the
    // harvester's destination would otherwise activate its treasury fallback.
    function notifyRewardAmount(address token, uint256 amount) external payable nonReentrant {
        if (!allowedFunders[msg.sender] && msg.sender != owner()) revert NotAuthorized();
        if (amount == 0 || isRetired(token)) revert BadFunding();
        uint256 received;
        if (token == address(0)) {
            if (msg.value != amount) revert BadFunding();
            uint256 beforeBalance = WETH.balanceOf(address(this));
            WETH.deposit{value: amount}();
            received = WETH.balanceOf(address(this)) - beforeBalance;
        } else {
            if (msg.value != 0 || token.code.length == 0) revert BadFunding();
            uint256 beforeBalance = IERC20(token).balanceOf(address(this));
            IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
            received = IERC20(token).balanceOf(address(this)) - beforeBalance;
        }
        if (received == 0) revert BadFunding();
        uint256 epoch = currentEpoch();
        rewardsForEpoch[token][epoch] += amount;
        totalReceived[token] += received;
        emit Funded(token, epoch, amount, received);
        if (token == address(USDC) && !paused()) _push();
    }

    function convert(Swap[] calldata swaps) external nonReentrant whenNotPaused {
        if (!keepers[msg.sender] || swaps.length == 0 || swaps.length > MAX_SWAPS) revert NotAuthorized();
        for (uint256 i; i < swaps.length; ++i) {
            if (swaps[i].gasLimit < 100_000 || swaps[i].gasLimit > 6_000_000) revert NotExecutable();
            try this.convertOne{gas: swaps[i].gasLimit}(swaps[i]) {}
            catch {
                emit ConversionFailed(swaps[i].token, swaps[i].amount);
            }
        }
        _push();
    }

    function convertOne(Swap calldata swap) external returns (uint256 gained) {
        if (msg.sender != address(this)) revert NotSelf();
        if (
            swap.token == address(USDC) || swap.token == address(0) || isRetired(swap.token) || frozen[swap.token]
                || swap.amount == 0 || swap.minimum == 0
        ) revert NotExecutable();
        uint256 floor = oracleFloor(swap.token, swap.amount);
        if (swap.minimum > floor) floor = swap.minimum;
        gained = RouteExecutor.execute(swapPolicy, IERC20(swap.token), USDC, swap.amount, floor, swap.route);
        emit Converted(swap.token, swap.amount, gained, floor);
    }

    function oracleFloor(address token, uint256 amount) public view returns (uint256) {
        Rule memory rule = rules[token];
        uint8 actualDecimals = IERC20Metadata(token).decimals();
        if (!configured[token]) {
            if (actualDecimals > 36 || requireOracle) revert OracleUnavailable();
            return 0;
        }
        if (rule.decimals > 36 || IERC20Metadata(token).decimals() != rule.decimals) revert OracleUnavailable();
        if (rule.mode == Mode.NONE) {
            if (requireOracle) revert OracleUnavailable();
            return 0; // Explicit keeper-priced long tail; route minimum is still mandatory.
        }
        _sequencerCheck();
        uint256 inputPrice = _price(rule);
        uint256 usdcPrice = _price(rules[address(USDC)]);
        uint256 usd = Math.mulDiv(amount, inputPrice, 10 ** rule.decimals);
        uint256 output = Math.mulDiv(usd, 1e6, usdcPrice);
        uint256 floor = Math.mulDiv(output, 10000 - rule.lossBps, 10000);
        if (floor == 0) revert OracleUnavailable();
        return floor;
    }

    function _price(Rule memory rule) private view returns (uint256 p) {
        if (rule.mode == Mode.FIXED) return rule.fixedUsd;
        if (rule.mode != Mode.FEED) revert OracleUnavailable();
        p = _feed(rule.feed, rule.maxAge);
        if (rule.feed2 != address(0)) p = Math.mulDiv(p, _feed(rule.feed2, rule.maxAge), 1e18);
        if (p == 0) revert OracleUnavailable();
    }

    function _feed(address feed, uint256 maxAge) private view returns (uint256) {
        (uint80 round, int256 answer,, uint256 at, uint80 answered) = IAggregator(feed).latestRoundData();
        uint8 decimals = IAggregator(feed).decimals();
        if (
            answer <= 0 || round == 0 || answered < round || at == 0 || at > block.timestamp
                || block.timestamp - at > maxAge || decimals > 36
        ) revert OracleUnavailable();
        return Math.mulDiv(uint256(answer), 1e18, 10 ** decimals);
    }

    function _sequencerCheck() private view {
        if (sequencer == address(0)) return;
        (, int256 answer, uint256 started, uint256 at,) = IAggregator(sequencer).latestRoundData();
        if (
            answer != 0 || started == 0 || started > block.timestamp || at == 0 || at > block.timestamp
                || block.timestamp - started <= 1 hours
        ) revert OracleUnavailable();
    }

    function push() external nonReentrant whenNotPaused {
        if (!keepers[msg.sender] && msg.sender != owner()) revert NotAuthorized();
        _push();
    }

    function _push() private {
        uint256 amount = USDC.balanceOf(address(this));
        if (amount < minPushUSDC) return;
        USDC.forceApprove(address(staking), amount);
        try staking.notifyRewardAmount(amount) {
            if (USDC.balanceOf(address(this)) != 0) revert BadFunding();
            emit Pushed(amount);
        } catch {
            emit PushFailed(amount);
        }
        USDC.forceApprove(address(staking), 0);
    }

    function queueChange(bytes32 hash) external onlyOwner {
        if (hash == bytes32(0)) revert InvalidConfiguration();
        queuedAt[hash] = block.timestamp + DELAY;
        emit ChangeQueued(hash, block.timestamp + DELAY);
    }

    function _consume(bytes32 hash) private {
        if (bootstrap) return;
        uint256 at = queuedAt[hash];
        if (at == 0 || block.timestamp < at || block.timestamp > at + WINDOW) revert InvalidConfiguration();
        delete queuedAt[hash];
    }

    function setRule(address token, Rule calldata rule) external onlyOwner {
        if (
            token.code.length == 0 || token == address(staking) || rule.decimals > 36
                || IERC20Metadata(token).decimals() != rule.decimals || rule.lossBps > 1000 || rule.maxAge == 0
                || rule.maxAge > 7 days || (rule.mode == Mode.FIXED && rule.fixedUsd == 0)
                || (token == address(USDC) && (rule.mode == Mode.NONE || rule.lossBps != 0))
        ) revert InvalidConfiguration();
        Rule memory old = rules[token];
        bool tightening = old.mode == rule.mode && old.feed == rule.feed && old.feed2 == rule.feed2
            && old.decimals == rule.decimals && old.fixedUsd == rule.fixedUsd && rule.lossBps <= old.lossBps
            && rule.maxAge <= old.maxAge;
        if (!tightening) _consume(keccak256(abi.encode("rule", token, rule)));
        if (rule.mode == Mode.FEED) {
            _sequencerCheck();
            _price(rule);
        }
        if (!configured[token]) ++configuredRuleCount;
        rules[token] = rule;
        configured[token] = true;
        emit RuleSet(token, rule);
    }

    function setKeeper(address keeper, bool allowed) external onlyOwner {
        if (keeper == address(0)) revert InvalidConfiguration();
        if (allowed) _consume(keccak256(abi.encode("keeper", keeper, true)));
        if (keepers[keeper] != allowed) {
            if (allowed) ++keeperCount;
            else --keeperCount;
        }
        keepers[keeper] = allowed;
        emit KeeperSet(keeper, allowed);
    }

    function setFunder(address funder, bool allowed) external onlyOwner {
        if (funder == address(0)) revert InvalidConfiguration();
        if (allowed) _consume(keccak256(abi.encode("funder", funder, true)));
        if (allowedFunders[funder] != allowed) {
            if (allowed) ++funderCount;
            else --funderCount;
        }
        allowedFunders[funder] = allowed;
        emit FunderSet(funder, allowed);
    }

    function setRequireOracle(bool required) external onlyOwner {
        if (!required) _consume(keccak256(abi.encode("requireOracle", false)));
        requireOracle = required;
        emit OracleRequired(required);
    }

    /// @notice Commitment used by the immutable migration checklist.
    function ruleHash(address token) external view returns (bytes32) {
        return keccak256(abi.encode(rules[token]));
    }

    function setFrozen(address token, bool value) external onlyOwner {
        frozen[token] = value;
        emit Frozen(token, value);
    }

    function setMinPushUSDC(uint256 amount) external onlyOwner {
        if (amount == 0) revert InvalidConfiguration();
        minPushUSDC = amount;
        emit MinPushSet(amount);
    }

    function setRetired(address token, bool value) external onlyOwner {
        if (token == address(USDC) || token == address(staking)) revert InvalidConfiguration();
        if (value) {
            if (retiredAt[token] == 0) retiredAt[token] = block.timestamp;
        } else {
            _consume(keccak256(abi.encode("unretire", token)));
            delete retiredAt[token];
        }
        emit Retired(token, retiredAt[token]);
    }

    function releaseRetired(address token) external nonReentrant {
        if (
            token == address(0) || token == address(USDC) || retiredAt[token] == 0
                || block.timestamp < retiredAt[token] + DELAY
        ) revert NotExecutable();
        uint256 amount = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(retiredReserve, amount); // Already belongs to LIQ: never re-split.
        emit Released(token, amount);
    }

    function sealBootstrap() external onlyOwner {
        if (!bootstrap) revert InvalidConfiguration();
        bootstrap = false;
        emit BootstrapSealed();
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function renounceOwnership() public view override onlyOwner {
        revert InvalidConfiguration();
    }
}
