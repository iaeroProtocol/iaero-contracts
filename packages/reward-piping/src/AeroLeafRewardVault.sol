// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ILeafVoter} from "./interfaces/ILeafVoter.sol";
import {TokenSend} from "./TokenSend.sol";

/// @title AeroLeafRewardVault
/// @notice Leaf operator for one Aero stake on a chain other than Base. Anyone may trigger a claim into this vault.
///         The keeper sends what it holds to Rift order deposit addresses, which swap it to USDC delivered to the
///         RewardsHarvester on Base. The owner can pause, change the keeper and recover funds.
/// @dev TRUST: a Rift deposit address is a one-time address from Rift's API, so this contract cannot check where an
///      order delivers. The keeper checks each order with Rift before paying; a compromised keeper key can send
///      away whatever the vault holds, plus anything still claimable on this chain (claims are open to anyone). The
///      keeper therefore claims and pays out every run, so that is about one day's rewards on this chain, and the
///      owner, the keeper or a separate guardian (e.g. a monitor) can pause at once.
contract AeroLeafRewardVault {
    using TokenSend for address;

    ILeafVoter public immutable LEAF_VOTER;
    uint256 public immutable TOKEN_ID;

    address public owner;
    address public pendingOwner;
    address public keeper;
    address public guardian;
    bool public paused;

    event Claimed(address indexed caller, uint256 feeClaims, uint256 incentiveClaims);
    event Paid(address indexed token, uint256 amount, address indexed depositAddress, bytes32 indexed orderRef);
    event Rescued(address indexed token, uint256 amount, address indexed to);
    event KeeperSet(address indexed keeper);
    event GuardianSet(address indexed guardian);
    event PausedSet(bool paused, address indexed by);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error ZeroAddress();
    error ZeroTokenId();
    error ZeroAmount();
    error NotOwner();
    error NotKeeper();
    error NotPendingOwner();
    error IsPaused();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(ILeafVoter leafVoter, uint256 tokenId, address owner_, address keeper_) {
        if (address(leafVoter) == address(0) || owner_ == address(0)) revert ZeroAddress();
        if (tokenId == 0) revert ZeroTokenId();
        LEAF_VOTER = leafVoter;
        TOKEN_ID = tokenId;
        owner = owner_;
        keeper = keeper_;
        emit OwnershipTransferred(address(0), owner_);
        emit KeeperSet(keeper_);
    }

    /// @notice Aero pays WETH rewards as raw ETH inside the claim call, and Rift refunds ETH orders here: never reverts.
    receive() external payable {}

    /// @notice Claims the stake's fees and incentives on this chain into this vault.
    function claim(ILeafVoter.FeeClaim[] calldata feeClaims, ILeafVoter.IncentiveClaim[] calldata incentiveClaims)
        external
    {
        LEAF_VOTER.claimRewards(TOKEN_ID, address(this), feeClaims, incentiveClaims);
        emit Claimed(msg.sender, feeClaims.length, incentiveClaims.length);
    }

    /// @notice Pays a Rift order: sends `amount` of `token` (address(0) for ETH) to the order's deposit address.
    /// @param orderRef Rift's order id, recorded in the event for reconciliation.
    function pay(address token, uint256 amount, address depositAddress, bytes32 orderRef) external {
        if (msg.sender != keeper) revert NotKeeper();
        if (paused) revert IsPaused();
        if (depositAddress == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        _send(token, depositAddress, amount);
        emit Paid(token, amount, depositAddress, orderRef);
    }

    /// @notice Owner recovery of any token or ETH, paused or not.
    function rescue(address token, uint256 amount, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        _send(token, to, amount);
        emit Rescued(token, amount, to);
    }

    function setKeeper(address keeper_) external onlyOwner {
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    /// @notice A guardian can only pause: a monitor can stop payments without holding the keeper key.
    function setGuardian(address guardian_) external onlyOwner {
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    /// @notice The keeper or guardian may pause (e.g. on a Rift anomaly); only the owner may unpause.
    function setPaused(bool paused_) external {
        if (msg.sender != owner && !(paused_ && (msg.sender == keeper || msg.sender == guardian))) revert NotOwner();
        paused = paused_;
        emit PausedSet(paused_, msg.sender);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    function _send(address token, address to, uint256 amount) internal {
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else if (!token.tryTransfer(to, amount)) {
            revert TransferFailed();
        }
    }
}
