// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title Staked iAERO with streamed USDC rewards
/// @notice Transferable xiAERO is minted and redeemed 1:1 for iAERO. Transfers
/// settle both accounts first: earned USDC stays with the account that earned it.
/// Only new stakes are paused; principal withdrawal never calls the reward token.
/// @dev Derived from the frozen 2026-10-18 StreamingDistributor source recorded
/// in PROVENANCE.json. The existing RewardsHarvesterV2 sends its already-split
/// staker leg to RewardConverter, which delivers USDC to this common stream.
/// Accumulation uses scaled rates and per-account fractional remainders. No
/// Merkle root, reward enumeration, Morpho borrower export or second split exists.
contract StakedIAERO is ERC20, ERC20Permit, ReentrancyGuard, Ownable2Step, Pausable {
    using SafeERC20 for IERC20;

    IERC20 public immutable stakingToken; // iAERO
    IERC20 public immutable rewardToken; // USDC (6 decimals — amounts are raw units)

    // Accumulator precision. 6-decimal USDC against an 18-decimal stake base needs
    // more headroom than 1e18 or the per-second increment floors to zero for large
    // stakes (pass-2 LOW). 1e30 keeps rewardRate*dt/totalStaked >= 1 in practice.
    uint256 public constant PRECISION = 1e30;
    uint256 public constant MAX_REWARDS_DURATION = 30 days;

    // Synthetix accumulator state
    uint256 public rewardRate; // reward units streamed per second (PRECISION-scaled)
    uint256 public periodFinish;
    uint256 public lastUpdateTime;
    uint256 public rewardPerTokenStored; // PRECISION-scaled per staked token
    uint256 public rewardsDuration = 3 days;
    uint256 public totalNotified;
    uint256 public totalPaid;
    uint256 public lastNotifiedAt; // E3 freshness surface
    uint256 public durationChangeAfter;
    uint256 public idleRewardsScaled;
    uint256 public totalSurplusSynced;

    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;

    mapping(address => uint256) public rewardRemainder;

    function totalStaked() public view returns (uint256) {
        return totalSupply();
    }

    mapping(address => bool) public rewardNotifiers; // treasury distributor / swapper / ops

    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardNotified(uint256 amount, uint256 newRate, uint256 periodFinish);
    event RewardsDurationSet(uint256 duration);
    event NotifierSet(address indexed notifier, bool allowed);

    event SurplusSynced(uint256 amount);

    error NothingToSync();
    error TransferMismatch();
    error ZeroAmount();
    error ZeroAddress();
    error NotNotifier();
    error NoStakers();
    error DurationDuringPeriod();
    error RewardTooHigh();
    error ProtectedToken();
    error InvalidToken();
    error InvalidDuration();
    error InvalidReceiptRecipient();
    error RenounceDisabled();

    constructor(address _stakingToken, address _rewardToken, address _owner)
        ERC20("Staked iAERO (USDC)", "xiAERO")
        ERC20Permit("Staked iAERO (USDC)")
        Ownable(_owner)
    {
        if (_stakingToken == address(0) || _rewardToken == address(0)) revert ZeroAddress();
        if (_stakingToken == _rewardToken || _stakingToken.code.length == 0 || _rewardToken.code.length == 0) {
            revert InvalidToken();
        }
        if (IERC20Metadata(_stakingToken).decimals() != 18 || IERC20Metadata(_rewardToken).decimals() != 6) {
            revert InvalidToken();
        }
        stakingToken = IERC20(_stakingToken);
        rewardToken = IERC20(_rewardToken);
    }

    /* --------------------------------- accumulator --------------------------------- */

    modifier updateReward(address account) {
        _accrueReward();
        if (account != address(0)) _checkpointReward(account);
        _;
    }

    function _accrueReward() private {
        // [SA-04] No account owns revenue emitted while the stake base is empty.
        // Track it separately so it can be streamed again without double-counting
        // inflows or taking rewards already earned by departed stakers.
        if (totalSupply() == 0) idleRewardsScaled += (lastTimeRewardApplicable() - lastUpdateTime) * rewardRate;
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
    }

    function _checkpointReward(address account) private {
        uint256 delta = rewardPerTokenStored - userRewardPerTokenPaid[account];
        uint256 balance = balanceOf(account);
        uint256 remainder = mulmod(balance, delta, PRECISION) + rewardRemainder[account];
        rewards[account] += Math.mulDiv(balance, delta, PRECISION) + remainder / PRECISION;
        rewardRemainder[account] = remainder % PRECISION;
        userRewardPerTokenPaid[account] = rewardPerTokenStored;
    }

    /// @dev Includes mint/burn, transferFrom and self/zero transfers. No external calls:
    ///      a blocked USDC transfer cannot block moving or redeeming principal.
    function _update(address from, address to, uint256 amount) internal override {
        // [S1018-c1-01] This contract cannot redeem or claim its own receipt.
        if (to == address(this)) revert InvalidReceiptRecipient();
        _accrueReward();
        if (from != address(0)) _checkpointReward(from);
        if (to != address(0) && to != from) _checkpointReward(to);
        super._update(from, to, amount);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        if (totalSupply() == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + ((lastTimeRewardApplicable() - lastUpdateTime) * rewardRate) / totalSupply();
    }

    function earned(address account) public view returns (uint256) {
        uint256 delta = rewardPerToken() - userRewardPerTokenPaid[account];
        uint256 balance = balanceOf(account);
        return rewards[account] + Math.mulDiv(balance, delta, PRECISION)
            + (mulmod(balance, delta, PRECISION) + rewardRemainder[account]) / PRECISION;
    }

    /* ----------------------------------- actions ----------------------------------- */

    function stake(uint256 amount) external nonReentrant whenNotPaused {
        _stake(msg.sender, amount);
    }

    function stakeFor(address receiver, uint256 amount) external nonReentrant whenNotPaused {
        _stake(receiver, amount);
    }

    function stakeWithPermit(uint256 amount, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
        nonReentrant
        whenNotPaused
    {
        // An already-mined permit must not grief the stake if allowance is sufficient.
        try IERC20Permit(address(stakingToken)).permit(msg.sender, address(this), amount, deadline, v, r, s) {} catch {}
        _stake(msg.sender, amount);
    }

    function _stake(address receiver, uint256 amount) private {
        if (amount == 0) revert ZeroAmount();
        if (receiver == address(0) || receiver == address(this)) revert InvalidReceiptRecipient();
        uint256 beforeBalance = stakingToken.balanceOf(address(this));
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        if (stakingToken.balanceOf(address(this)) - beforeBalance != amount) revert TransferMismatch();
        _mint(receiver, amount);
        emit Staked(receiver, amount);
    }

    /// @dev A reward-token outage or pause cannot trap the principal.
    function withdraw(uint256 amount) public nonReentrant {
        _withdraw(amount, msg.sender);
    }

    function withdrawTo(uint256 amount, address receiver) external nonReentrant {
        _withdraw(amount, receiver);
    }

    function _withdraw(uint256 amount, address receiver) private {
        if (amount == 0) revert ZeroAmount();
        if (receiver == address(0) || receiver == address(this)) revert InvalidReceiptRecipient();
        _burn(msg.sender, amount);
        uint256 beforeBalance = stakingToken.balanceOf(receiver);
        stakingToken.safeTransfer(receiver, amount);
        if (stakingToken.balanceOf(receiver) - beforeBalance != amount) revert TransferMismatch();
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant updateReward(msg.sender) {
        _claim(msg.sender);
    }

    function claim(address receiver) external nonReentrant updateReward(msg.sender) {
        _claim(receiver);
    }

    function _claim(address receiver) private {
        if (receiver == address(0) || receiver == address(this)) revert InvalidReceiptRecipient();
        uint256 reward = rewards[msg.sender];
        if (reward == 0) return;
        rewards[msg.sender] = 0;
        totalPaid += reward;
        uint256 beforeBalance = rewardToken.balanceOf(receiver);
        rewardToken.safeTransfer(receiver, reward);
        if (rewardToken.balanceOf(receiver) - beforeBalance != reward) revert TransferMismatch();
        emit RewardPaid(msg.sender, reward);
    }

    function exit() external {
        uint256 bal = balanceOf(msg.sender);
        if (bal > 0) withdraw(bal);
        getReward();
    }

    /* ------------------------------- reward feeding ------------------------------- */

    /// @notice Feed USDC into the stream. Caller must have transferred/approved the
    ///         amount; we pull it, then extend the stream over `rewardsDuration`.
    function notifyRewardAmount(uint256 amount) external nonReentrant updateReward(address(0)) {
        if (!rewardNotifiers[msg.sender]) revert NotNotifier();
        if (amount == 0) revert ZeroAmount();
        // The keeper retries after the first stake; mid-stream empty intervals are recyclable.
        if (totalSupply() == 0) revert NoStakers();
        uint256 beforeBalance = rewardToken.balanceOf(address(this));
        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        if (rewardToken.balanceOf(address(this)) - beforeBalance != amount) revert TransferMismatch();
        totalNotified += amount;
        uint256 streamed = amount + _takeIdleRewards();
        _startOrExtendStream(streamed, true);
        emit RewardNotified(streamed, rewardRate, periodFinish);
        lastNotifiedAt = block.timestamp;
        durationChangeAfter = periodFinish;
    }

    /// @notice Stream unaccounted USDC transfers without delaying an active stream.
    ///         Existing rewards and rounding dust stay owed; a dust donation cannot push out the finish.
    /// @dev [DECISION: REV-01 / revenue-02, 2026-09-08] Permissionless, no caller payout.
    function syncSurplus() external nonReentrant updateReward(address(0)) returns (uint256 surplus) {
        uint256 owed = totalNotified - totalPaid;
        uint256 balance = rewardToken.balanceOf(address(this));
        uint256 fresh = balance > owed ? balance - owed : 0;
        surplus = fresh + _takeIdleRewards();
        if (surplus == 0) revert NothingToSync();
        if (totalSupply() == 0) revert NoStakers();
        totalNotified += fresh;
        totalSurplusSynced += surplus;
        _startOrExtendStream(surplus, false);
        emit SurplusSynced(surplus);
    }

    /// @notice Whole raw USDC units available to re-stream after an empty interval.
    function recyclableRewards() public view returns (uint256) {
        uint256 scaled = idleRewardsScaled;
        if (totalSupply() == 0) scaled += (lastTimeRewardApplicable() - lastUpdateTime) * rewardRate;
        return scaled / PRECISION;
    }

    function _takeIdleRewards() private returns (uint256 amount) {
        amount = idleRewardsScaled / PRECISION;
        idleRewardsScaled -= amount * PRECISION;
    }

    function _startOrExtendStream(uint256 amount, bool extend) private {
        uint256 window = rewardsDuration;
        if (!extend && block.timestamp < periodFinish) window = periodFinish - block.timestamp;
        uint256 scaled = amount * PRECISION; // headroom for 6-dec USDC over long durations
        if (block.timestamp >= periodFinish) {
            rewardRate = scaled / window;
        } else {
            uint256 remaining = periodFinish - block.timestamp;
            rewardRate = (scaled + remaining * rewardRate) / window;
        }
        // Overflow/solvency guard (Synthetix): rate must be coverable by balance.
        uint256 balance = rewardToken.balanceOf(address(this)) * PRECISION;
        if (rewardRate > balance / window) revert RewardTooHigh();

        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + window;
    }

    /* ----------------------------------- admin ----------------------------------- */

    function setNotifier(address notifier, bool allowed) external onlyOwner {
        rewardNotifiers[notifier] = allowed;
        emit NotifierSet(notifier, allowed);
    }

    function setRewardsDuration(uint256 duration) external onlyOwner {
        // [SA-11] Public dust syncs must not renew the owner's configuration lock.
        // This changes only future schedules, never the running rate/finish.
        if (block.timestamp < durationChangeAfter) revert DurationDuringPeriod();
        if (duration < 1 days) revert InvalidDuration();
        if (duration > MAX_REWARDS_DURATION) revert InvalidDuration();
        rewardsDuration = duration;
        emit RewardsDurationSet(duration);
    }

    /// @dev Pause gates NEW stakes only (F2/F3).
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function recoverERC20(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (token == address(stakingToken) || token == address(rewardToken) || token == address(this)) {
            revert ProtectedToken();
        }
        IERC20(token).safeTransfer(to, amount);
    }

    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }
}
