// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice The part of Aero's LeafVoter (0x382409fad8503FbCdbB27A4211551fa03e884078 on every chain) these contracts use.
/// @dev Shapes copied from dromos-labs/metadex-public V3/src/interfaces/voter/ILeafVoter.sol (FeeClaim :140-143,
///      IncentiveClaim :151-155, claimRewards :535-540). `claimRewards` is open to the token's leaf operator and
///      sends everything claimed to `recipient`; a registered VotingRewardsManager's revert bubbles and reverts the
///      whole call. WETH rewards arrive as raw ETH (VotingRewardsManager unwraps the chain's wrapped native).
interface ILeafVoter {
    struct FeeClaim {
        address votingRewardsManager;
        uint256 maxCheckpoints;
    }

    struct IncentiveClaim {
        address votingRewardsManager;
        uint256 programId;
        uint256 maxCheckpoints;
    }

    function claimRewards(
        uint256 tokenId,
        address recipient,
        FeeClaim[] calldata feeClaims,
        IncentiveClaim[] calldata incentiveClaims
    ) external;
}

interface IWETH {
    function deposit() external payable;
}

/// @notice Aero's VotingEscrow (0xBF7977E1521e9a3032bf7243Ee4712f311f13915 on Base, the root chain).
interface IVotingEscrowOwner {
    function ownerOf(uint256 tokenId) external view returns (address);
}
