// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// The parts of Aero's deployed Base contracts that AeroStakeVault calls, copied as minimal interfaces.
// Source: the Sourcify full-match reassembly of the deployed Base contracts kept at
//   sAERO/MigrationDocs/evidence/2026-10-21/deployed-aero-audit/inputs/deployed-tree/V3/src
// (VotingEscrow 0xBF79…3915, Voter 0x49d7…31e6, LeafVoter 0x3824…4078, FactoryRegistry 0x7b2A…8F3E and
// VoterPaymentsModule 0xBe8e…AA79 are full matches; see provenance.json there). Citations below are
// `<path under V3/src>:<line>`. Struct field order is load-bearing: it fixes the function selectors.

/// @notice Aero's sAERO VotingEscrow (an OpenZeppelin v5 ERC721Enumerable).
interface IVotingEscrow {
    /// [source: interfaces/core/IVotingEscrow.sol:39]
    struct StakedBalance {
        uint128 amount;
        uint48 end;
        bool isPermanent;
    }

    /// [source: interfaces/core/IVotingEscrow.sol:87]
    struct SourceDelta {
        uint256 tokenId;
        uint128 amount;
    }

    // ERC-721 (OpenZeppelin v5, core/VotingEscrow.sol:6,38). A transfer clears the token's single approval.
    function ownerOf(uint256 tokenId) external view returns (address);
    function getApproved(uint256 tokenId) external view returns (address);
    function approve(address to, uint256 tokenId) external;
    function transferFrom(address from, address to, uint256 tokenId) external;
    function safeTransferFrom(address from, address to, uint256 tokenId) external;

    /// [source: interfaces/core/IVotingEscrow.sol:470; core/VotingEscrow.sol:523]
    function staked(uint256 tokenId) external view returns (StakedBalance memory);

    /// [source: interfaces/core/IVotingEscrow.sol:413]
    function VOTER() external view returns (address);
}

/// @notice Aero's LeafVoter claim legs, shared by the root `ClaimRewardsParams`.
interface ILeafVoter {
    /// [source: interfaces/voter/ILeafVoter.sol:140]
    struct FeeClaim {
        address votingRewardsManager;
        uint256 maxCheckpoints;
    }

    /// [source: interfaces/voter/ILeafVoter.sol:151]
    struct IncentiveClaim {
        address votingRewardsManager;
        uint256 programId;
        uint256 maxCheckpoints;
    }

    /// [source: interfaces/voter/ILeafVoter.sol:846; voter/LeafVoter.sol:439]
    function isActivated(address gauge) external view returns (bool);

    /// [source: interfaces/voter/ILeafVoter.sol:784; voter/LeafVoter.sol:54]
    function FACTORY_REGISTRY() external view returns (address);
}

/// @notice Aero's root Voter (Base). Every entry below checks `VotingEscrow.isAuthorized(msg.sender, tokenId)`
///         [source: voter/Voter.sol:75-78].
interface IVoter {
    /// [source: interfaces/voter/IVoterCommon.sol:34-40]
    enum ChainStatus {
        None,
        Active,
        Paused,
        Suspended,
        Sunset
    }

    /// [source: interfaces/voter/IVoterCommon.sol:53]
    struct Point {
        int128 bias;
        int128 slope;
        uint48 ts;
        uint128 permanentStakeBalance;
    }

    /// [source: interfaces/voter/IVoterCommon.sol:66]
    struct GaugeAllocation {
        address gauge;
        uint128 allocated;
        bytes data;
    }

    /// [source: interfaces/voter/IVoter.sol:77]
    struct ChainAllocationDispatch {
        uint256 chainId;
        uint128 delta;
        uint256 gasLimit;
        uint256 value;
    }

    /// [source: interfaces/voter/IVoter.sol:93]
    struct GaugeAllocationDispatch {
        uint256 chainId;
        uint256 gasLimit;
        uint256 value;
        GaugeAllocation[] gauges;
    }

    /// [source: interfaces/voter/IVoter.sol:109]
    struct ClaimRewardsParams {
        uint256 chainId;
        uint256 gasLimit;
        uint256 value;
        address recipient;
        ILeafVoter.FeeClaim[] feeClaims;
        ILeafVoter.IncentiveClaim[] incentiveClaims;
    }

    /// [source: interfaces/voter/IVoter.sol:546; voter/Voter.sol:148]
    function allocateChains(
        uint256 tokenId,
        ChainAllocationDispatch[] calldata chainDispatches,
        address refundRecipient
    ) external payable;

    /// [source: interfaces/voter/IVoter.sol:569; voter/Voter.sol:170]
    function allocateGauges(
        uint256 tokenId,
        uint256 chainId,
        GaugeAllocation[] calldata gauges,
        uint256 gasLimit,
        address refundRecipient
    ) external payable;

    /// [source: interfaces/voter/IVoter.sol:590; voter/Voter.sol:193]
    function allocate(
        uint256 tokenId,
        ChainAllocationDispatch[] calldata chainDispatches,
        GaugeAllocationDispatch[] calldata gaugeDispatches,
        address refundRecipient
    ) external payable;

    /// [source: interfaces/voter/IVoter.sol:610; voter/Voter.sol:297]
    function claimRewards(uint256 tokenId, ClaimRewardsParams[] calldata claimRewardsParams, address refundRecipient)
        external
        payable;

    /// [source: interfaces/voter/IVoter.sol:837; voter/Voter.sol:570]
    function setOperator(uint256 tokenId, uint256 chainId, address operator, uint256 gasLimit, address refundRecipient)
        external
        payable;

    /// @dev Suspended chains only, and only once governance enabled it for this suspension; pulls the whole
    ///      booking back to CHAIN0 at root at once. [source: interfaces/voter/IVoter.sol:673; voter/Voter.sol:416-456]
    function emergencyDeallocate(uint256 tokenId, uint256 chainId, uint256 gasLimit, address refundRecipient)
        external
        payable;

    /// [source: interfaces/voter/IVoter.sol:929-943]
    function chainStates(uint256 chainId)
        external
        view
        returns (
            Point memory point,
            uint256 ceiling,
            uint256 totalRedeemed,
            uint256 reportedSurplus,
            uint256 cumulativeSuspendedSurplus,
            uint256 surplusSpent,
            uint256 lastIndex,
            uint256 lastTimeIndex,
            uint256 donatedBuffer,
            ChainStatus status
        );

    /// @dev AERO booked per (tokenId, chainId); Σ over chains (CHAIN0 = 0 included) == tokenStates.committed.
    /// [source: interfaces/voter/IVoter.sol:907-913]
    function allocationChainAmounts(uint256 tokenId, uint256 chainId) external view returns (uint128);

    /// [source: interfaces/voter/IVoter.sol:1103]
    function tokenStates(uint256 tokenId)
        external
        view
        returns (uint128 committed, uint48 lastStakeEnd, uint48 lastAllocated, bool isPermanent);
}

/// @notice Aero's FactoryRegistry on Base (the LeafVoter's FACTORY_REGISTRY).
interface IFactoryRegistry {
    /// [source: interfaces/factories/IFactoryRegistry.sol:413; factories/FactoryRegistry.sol:437-445]
    function emissionCap(address gauge) external view returns (uint128);

    /// [source: interfaces/factories/IFactoryRegistry.sol:463]
    function gaugeToTarget(address gauge) external view returns (address);

    /// [source: interfaces/factories/IFactoryRegistry.sol:472]
    function targetToGauge(address target) external view returns (address);
}

/// @notice Aero's VoterPaymentsModule: the merge path.
interface IVoterPaymentsModule {
    /// [source: interfaces/vpm/IVoterPaymentsModule.sol:134; vpm/VoterPaymentsModule.sol:129-173]
    function depositIntoNFT(IVotingEscrow.SourceDelta[] calldata sources, uint256 destinationId, address recipient)
        external
        returns (uint256[] memory mintedIds);
}

/// @notice Any ERC-721 collection, for rescuing stray NFTs.
interface IERC721Transfer {
    function transferFrom(address from, address to, uint256 tokenId) external;
}
