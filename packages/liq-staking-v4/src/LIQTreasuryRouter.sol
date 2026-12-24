// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface ILIQConverter {
    function notifyRewardAmount(address token, uint256 amount) external payable;
    function retiredReserve() external view returns (address);
}

/// @notice Splits the existing Harvester's protocol leg 80% LIQ / 20% treasury.
/// @dev Failed LIQ funding remains reserved here and is never split a second time.
contract LIQTreasuryRouter is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    address public immutable harvester;
    address public immutable treasury;
    address public immutable converter;
    address public immutable liqReserve;
    uint256 public constant RESCUE_DELAY = 2 days;
    uint256 public constant RESCUE_WINDOW = 7 days;

    struct ReserveRescue {
        uint256 amount;
        uint256 expectedPending;
        uint256 executableAt;
    }

    mapping(address => ReserveRescue) public reserveRescues;
    mapping(address => uint256) public releasedLIQ;
    mapping(address => uint256) public receivedAtReserve;
    mapping(address => uint256) public pendingLIQ;
    uint256 public constant MAX_BATCH = 32;

    error Unauthorized();
    error InvalidConfiguration();
    error ReserveDeficit();

    event LIQRescueQueued(address indexed token, uint256 amount, uint256 expectedPending, uint256 executableAt);
    event LIQRescueCancelled(address indexed token);
    event LIQReserveReleased(address indexed token, address indexed reserve, uint256 debited, uint256 received);
    event Distributed(address indexed token, uint256 liqShare, uint256 treasuryShare);
    event LIQFundingDeferred(address indexed token, uint256 amount);
    event LIQFunded(address indexed token, uint256 amount);
    event DistributionSkipped(address indexed token);

    constructor(address harvester_, address treasury_, address converter_, address owner_) Ownable(owner_) {
        if (
            harvester_.code.length == 0 || treasury_ == address(0) || converter_.code.length == 0
                || treasury_ == address(this) || treasury_ == converter_
        ) revert InvalidConfiguration();
        harvester = harvester_;
        treasury = treasury_;
        converter = converter_;
        address reserve = ILIQConverter(converter_).retiredReserve();
        if (reserve == address(0) || reserve == address(this) || reserve == converter_) revert InvalidConfiguration();
        liqReserve = reserve;
    }

    modifier onlySource() {
        if (msg.sender != harvester && msg.sender != owner()) revert Unauthorized();
        _;
    }

    function distribute(address token) external onlySource nonReentrant {
        _distribute(token);
    }

    function distributeMultiple(address[] calldata tokens) external onlySource nonReentrant {
        if (tokens.length > MAX_BATCH) revert InvalidConfiguration();
        for (uint256 i; i < tokens.length; ++i) {
            try this.distributeOne(tokens[i]) {}
            catch {
                emit DistributionSkipped(tokens[i]);
            }
        }
    }

    function distributeOne(address token) external {
        if (msg.sender != address(this)) revert Unauthorized();
        _distribute(token);
    }

    function _distribute(address token) private {
        uint256 balance = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        uint256 reserved = pendingLIQ[token];
        if (balance < reserved) revert ReserveDeficit();
        uint256 fresh = balance - reserved;
        uint256 liqShare = fresh * 8000 / 10000;
        uint256 treasuryShare = fresh - liqShare;
        pendingLIQ[token] = reserved + liqShare;
        if (treasuryShare != 0) {
            if (token == address(0)) {
                (bool ok,) = payable(treasury).call{value: treasuryShare}("");
                if (!ok) revert InvalidConfiguration();
            } else {
                IERC20(token).safeTransfer(treasury, treasuryShare);
            }
        }
        // Self-call isolates a failing approval/reset or hostile token as well as notify.
        uint256 amount = pendingLIQ[token];
        if (amount != 0) {
            try this.fundLIQ(token, amount) {
                pendingLIQ[token] = 0;
                _cancelRescue(token);
            } catch {
                emit LIQFundingDeferred(token, amount);
            }
        }
        emit Distributed(token, liqShare, treasuryShare);
    }

    /// @notice Queue only an already accounted LIQ liability, never unsplit fresh receipts.
    /// @dev The immutable LIQ reserve may share the Safe address with treasury, but this
    /// transfer is wholly LIQ-owned and is logged separately. It must never be re-split.
    function queueLIQRescue(address token, uint256 amount) external onlyOwner nonReentrant {
        uint256 reserved = pendingLIQ[token];
        if (_balance(token, address(this)) < reserved) revert ReserveDeficit();
        if (amount == 0 || amount > reserved) revert InvalidConfiguration();
        uint256 at = block.timestamp + RESCUE_DELAY;
        reserveRescues[token] = ReserveRescue(amount, reserved, at);
        emit LIQRescueQueued(token, amount, reserved, at);
    }

    function cancelLIQRescue(address token) external onlyOwner {
        _cancelRescue(token);
    }

    function _cancelRescue(address token) private {
        if (reserveRescues[token].executableAt != 0) {
            delete reserveRescues[token];
            emit LIQRescueCancelled(token);
        }
    }

    /// @notice Anyone can execute a matured queue; the destination cannot be chosen.
    /// @dev Exact source debit protects the remaining reserve and fresh receipts. A
    /// receiver-side tax is recorded as the difference between debited and received.
    function releaseLIQReserve(address token) external nonReentrant {
        ReserveRescue memory request = reserveRescues[token];
        uint256 reserved = pendingLIQ[token];
        if (
            request.executableAt == 0 || block.timestamp < request.executableAt
                || block.timestamp > request.executableAt + RESCUE_WINDOW || reserved != request.expectedPending
                || request.amount > reserved
        ) revert InvalidConfiguration();
        uint256 beforeSource = _balance(token, address(this));
        if (beforeSource < reserved) revert ReserveDeficit();
        uint256 beforeReserve = _balance(token, liqReserve);
        delete reserveRescues[token];
        pendingLIQ[token] = reserved - request.amount;
        if (token == address(0)) {
            (bool ok,) = payable(liqReserve).call{value: request.amount}("");
            if (!ok) revert InvalidConfiguration();
        } else {
            IERC20(token).safeTransfer(liqReserve, request.amount);
        }
        uint256 afterSource = _balance(token, address(this));
        uint256 afterReserve = _balance(token, liqReserve);
        if (
            afterSource > beforeSource || beforeSource - afterSource != request.amount || afterReserve <= beforeReserve
                || afterReserve - beforeReserve > request.amount
        ) revert InvalidConfiguration();
        uint256 received = afterReserve - beforeReserve;
        releasedLIQ[token] += request.amount;
        receivedAtReserve[token] += received;
        emit LIQReserveReleased(token, liqReserve, request.amount, received);
    }

    function _balance(address token, address account) private view returns (uint256) {
        return token == address(0) ? account.balance : IERC20(token).balanceOf(account);
    }

    function fundLIQ(address token, uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        uint256 beforeBalance = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        if (token == address(0)) {
            ILIQConverter(converter).notifyRewardAmount{value: amount}(token, amount);
        } else {
            IERC20(token).forceApprove(converter, amount);
            ILIQConverter(converter).notifyRewardAmount(token, amount);
            IERC20(token).forceApprove(converter, 0);
        }
        uint256 afterBalance = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        if (afterBalance > beforeBalance || beforeBalance - afterBalance != amount) revert ReserveDeficit();
        emit LIQFunded(token, amount);
    }

    function renounceOwnership() public view override onlyOwner {
        revert Unauthorized();
    }

    receive() external payable {}
}
