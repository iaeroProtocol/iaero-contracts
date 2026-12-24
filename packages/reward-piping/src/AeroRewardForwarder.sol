// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ILeafVoter, IWETH, IVotingEscrowOwner} from "./interfaces/ILeafVoter.sol";
import {TokenSend} from "./TokenSend.sol";

/// @title AeroRewardForwarder
/// @notice Leaf operator for one Aero stake on the chain where the protocol's RewardsHarvester lives (Base).
///         Anyone may trigger a claim. Everything claimed, and any ETH this contract holds, can only ever go to
///         HARVESTER: no function sends anywhere else, and HARVESTER is immutable.
///         One setting can change: the stake owner `harvest` expects (EXPECTED_OWNER). Only the admin (`owner`, the
///         protocol Safe) can change it, with `setExpectedOwner`, and the admin can hand its role on in two steps.
///         There is no other setter: the admin cannot move funds or change the destination, and it calls `harvest`,
///         `forward` and `forwardPart` like anyone else.
/// @dev The stake owner makes this contract the token's operator with root `Voter.setOperator(tokenId, chainId,
///      operator, 0, refund)`. An operator can also re-allocate the stake on the leaf, but only while the chain has
///      local voting enabled (it is off on Base), and this contract has no code path that calls it.
///      Aero keeps a leaf operator when the stake changes hands, so `harvest` only works while EXPECTED_OWNER still
///      owns the stake on the (local) VotingEscrow: a new owner's rewards are never claimed into this harvester
///      unless the admin names that owner.
///      Why the setter: the stake moves between the protocol Safe and the protocol's AeroStakeVault (into the vault,
///      and back with the vault's Safe-only `rescueNFT`), and every move keeps this operator. With a fixed expected
///      owner each move needed a new forwarder; now the admin points this one at the stake's new owner instead.
///      What the admin can do with it: stop `harvest` (by naming an address that does not own the stake: the rewards
///      then wait on the gauges), or let `harvest` claim for whoever owns the stake now, always into HARVESTER. A new
///      owner who does not want that stops it at once by setting another operator: a stake's owner sets its operators.
///      To retire this forwarder, the stake owner sets another operator (or zero); to change the destination,
///      deploy a new one.
contract AeroRewardForwarder {
    using TokenSend for address;

    ILeafVoter public immutable LEAF_VOTER;
    uint256 public immutable TOKEN_ID;
    address public immutable HARVESTER;
    IWETH public immutable WETH;
    IVotingEscrowOwner public immutable VOTING_ESCROW;

    /// @notice The admin: it can only call `setExpectedOwner` and `transferOwnership`.
    address public owner;
    /// @notice The admin-to-be until it calls `acceptOwnership`; zero when there is none.
    address public pendingOwner;
    /// @dev Read through EXPECTED_OWNER() (the getter's name from when it was immutable, kept for the tools that read it).
    address private _expectedOwner;

    event Claimed(address indexed caller, uint256 feeClaims, uint256 incentiveClaims);
    event Forwarded(address indexed token, uint256 amount);
    event ForwardFailed(address indexed token, uint256 amount);
    event ExpectedOwnerSet(address indexed previous, address indexed next);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error ZeroAddress();
    error ZeroTokenId();
    error StakeOwnerChanged(address owner);
    error NotOwner();
    error NotPendingOwner();

    /// @param expectedOwner The stake owner `harvest` requires at first.
    /// @param owner_ The admin, passed explicitly (the protocol Safe), never the deployer.
    constructor(
        ILeafVoter leafVoter,
        uint256 tokenId,
        address harvester,
        IWETH weth,
        IVotingEscrowOwner votingEscrow,
        address expectedOwner,
        address owner_
    ) {
        if (
            address(leafVoter) == address(0) || harvester == address(0) || address(weth) == address(0)
                || address(votingEscrow) == address(0) || expectedOwner == address(0) || owner_ == address(0)
        ) revert ZeroAddress();
        if (tokenId == 0) revert ZeroTokenId();
        LEAF_VOTER = leafVoter;
        TOKEN_ID = tokenId;
        HARVESTER = harvester;
        WETH = weth;
        VOTING_ESCROW = votingEscrow;
        _expectedOwner = expectedOwner;
        owner = owner_;
        emit ExpectedOwnerSet(address(0), expectedOwner);
        emit OwnershipTransferred(address(0), owner_);
    }

    /// @notice Aero pays WETH rewards as raw ETH, inside the claim call: this must never revert.
    receive() external payable {}

    /// @notice The stake owner `harvest` requires: it reverts `StakeOwnerChanged` while anyone else owns the stake.
    function EXPECTED_OWNER() external view returns (address) {
        return _expectedOwner;
    }

    /// @notice Claims the stake's fees and incentives here, then forwards `tokens` (and all ETH, as WETH) to HARVESTER.
    /// @dev Claim legs follow LeafVoter's rules: maxCheckpoints > 0 and programId in 1..incentiveCount, or the whole
    ///      call reverts. A token missing from `tokens` stays here until the next forward.
    function harvest(
        ILeafVoter.FeeClaim[] calldata feeClaims,
        ILeafVoter.IncentiveClaim[] calldata incentiveClaims,
        address[] calldata tokens
    ) external {
        address stakeOwner = VOTING_ESCROW.ownerOf(TOKEN_ID);
        if (stakeOwner != _expectedOwner) revert StakeOwnerChanged(stakeOwner);
        LEAF_VOTER.claimRewards(TOKEN_ID, address(this), feeClaims, incentiveClaims);
        emit Claimed(msg.sender, feeClaims.length, incentiveClaims.length);
        _forward(tokens);
    }

    /// @notice Forwards this contract's whole balance of each of `tokens`, and all ETH and WETH, to HARVESTER.
    function forward(address[] calldata tokens) external {
        _forward(tokens);
    }

    /// @notice Forwards up to `amount` of `token` to HARVESTER. For tokens that cannot move their whole balance in one
    ///         transfer (a per-transfer cap, a fee charged on top): the balance can leave in parts. Same fixed
    ///         destination as `forward`; anyone may call it.
    function forwardPart(address token, uint256 amount) external {
        uint256 held = token.balanceOfSelf();
        if (amount > held) amount = held;
        if (amount == 0) return;
        if (token.tryTransfer(HARVESTER, amount)) emit Forwarded(token, amount);
        else emit ForwardFailed(token, amount);
    }

    /// @notice Admin only: the stake owner `harvest` requires from now on (e.g. the vault once the stake is in it).
    ///         It moves no funds and claims nothing.
    function setExpectedOwner(address next) external {
        if (msg.sender != owner) revert NotOwner();
        if (next == address(0)) revert ZeroAddress();
        emit ExpectedOwnerSet(_expectedOwner, next);
        _expectedOwner = next;
    }

    /// @notice Admin only: step one of handing the admin role on; a new call replaces the pending owner and zero
    ///         cancels it. There is no renounce: the role always has a holder.
    function transferOwnership(address newOwner) external {
        if (msg.sender != owner) revert NotOwner();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Step two: the pending owner takes the admin role.
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    function _forward(address[] calldata tokens) internal {
        uint256 eth = address(this).balance;
        if (eth != 0) WETH.deposit{value: eth}();
        _send(address(WETH));
        for (uint256 i; i < tokens.length; ++i) {
            _send(tokens[i]);
        }
    }

    /// @dev A token that fails to move is reported and skipped, so one bad token cannot block the rest.
    function _send(address token) internal {
        uint256 amount = token.balanceOfSelf();
        if (amount == 0) return;
        if (token.tryTransfer(HARVESTER, amount)) emit Forwarded(token, amount);
        else emit ForwardFailed(token, amount);
    }
}
