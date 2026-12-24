// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// The parts of the contracts AeroStakeDeposit calls, as minimal interfaces. Aero citations are
// `<path under V3/src>:<line>` in the deployed source kept at
//   sAERO/MigrationDocs/evidence/2026-10-21/deployed-aero-audit/inputs/deployed-tree/V3/src
// "OZ ERC721" is OpenZeppelin's ERC721.sol as bundled in the VotingEscrow's Sourcify record there
// (sourcify/0xbf7977e1521e9a3032bf7243ee4712f311f13915.json). "vault" is
// aero-stake-vault/contracts/src/AeroStakeVault.sol; "V5" is protocol/contracts/PermalockVault_V5.sol.
// Struct field order is load-bearing: it fixes the ABI.

/// @notice Aero's sAERO VotingEscrow (an OpenZeppelin v5 ERC721Enumerable). [SETTLED at source]
interface IAeroVotingEscrow {
    /// [source: interfaces/core/IVotingEscrow.sol:39]
    struct StakedBalance {
        uint128 amount;
        uint48 end;
        bool isPermanent;
    }

    // ERC-721 (OZ ERC721). `safeTransferFrom` passes its caller to the receiver as `operator` (OZ ERC721:128-136);
    // a transfer clears the token's approval (OZ ERC721:216-227).
    function ownerOf(uint256 tokenId) external view returns (address);
    function getApproved(uint256 tokenId) external view returns (address);
    function isApprovedForAll(address owner, address operator) external view returns (bool);
    function safeTransferFrom(address from, address to, uint256 tokenId) external;

    /// [source: core/VotingEscrow.sol:523-525]
    function staked(uint256 tokenId) external view returns (StakedBalance memory);

    /// @dev Mints to the caller with `_mint` (no receiver hook), pulls exactly `value` of TOKEN from the caller, takes
    ///      no fee, parks it on the Voter's CHAIN0. Permanent needs `stakingWeeks == 0`.
    ///      [source: core/VotingEscrow.sol:186-207, 671-696, 901-909]
    function createStake(uint128 value, uint48 stakingWeeks, bool isPermanent) external returns (uint256 tokenId);

    /// @dev Owner or approved; reverts on a permanent or expired stake; amount unchanged; the Voter re-anchors.
    ///      [source: core/VotingEscrow.sol:313-329, 851-855]
    function upgradeToPermanentStake(uint256 tokenId) external;

    /// [source: core/VotingEscrow.sol:78, 81]
    function TOKEN() external view returns (address);
    function VOTER() external view returns (address);
}

/// @notice Aero's root Voter (Base): read-only here.
interface IAeroVoter {
    /// [source: interfaces/voter/IVoterCommon.sol:53]
    struct Point {
        int128 bias;
        int128 slope;
        uint48 ts;
        uint128 permanentStakeBalance;
    }

    /// @dev `status` is Aero's ChainStatus: 0 None, 1 Active, 2 Paused, 3 Suspended, 4 Sunset
    ///      [source: interfaces/voter/IVoterCommon.sol:34-40; interfaces/voter/IVoter.sol:929-943].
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
            uint8 status
        );

    /// [source: interfaces/voter/IVoter.sol:874]
    function CHAIN0() external view returns (uint256);

    /// @dev Chains the token has a non-zero booking on, CHAIN0 included. [source: interfaces/voter/IVoter.sol:1070-1076]
    function allocationChainIds(uint256 tokenId) external view returns (uint256[] memory);

    /// @dev AERO booked per (token, chain); Σ over chains == committed. [source: interfaces/voter/IVoter.sol:907-913]
    function allocationChainAmounts(uint256 tokenId, uint256 chainId) external view returns (uint128);

    /// [source: interfaces/voter/IVoter.sol:1103-1106]
    function tokenStates(uint256 tokenId)
        external
        view
        returns (uint128 committed, uint48 lastStakeEnd, uint48 lastAllocated, bool isPermanent);
}

/// @notice Aero's Base LeafVoter: read-only here.
interface IAeroLeafVoter {
    /// [source: voter/LeafVoter.sol:434-436]
    function operator(uint256 tokenId) external view returns (address);

    /// @dev `lastAllocated` is the token's last gauge vote on this leaf; votes (a DEALLOC included) revert
    ///      `CooldownActive` until `allocationCooldown` has passed [source: libraries/LeafAllocationLibrary.sol:90-96,
    ///      744-765]. [source: interfaces/voter/ILeafVoter.sol:114-119, 894-897]
    function tokenStates(uint256 tokenId)
        external
        view
        returns (address operator, uint48 lastAllocated, bool canVoteForZeroCapGauges, uint128 chainAllocation);

    /// [source: interfaces/voter/ILeafVoter.sol:945]
    function allocationCooldown() external view returns (uint48);
}

/// @notice The deployed AeroStakeVault (Base 0xA21c…2de2): the views this contract reads.
interface IAeroStakeVault {
    function VOTING_ESCROW() external view returns (address);
    function VOTER() external view returns (address);
    function LEAF_VOTER() external view returns (address);
    function PRIMARY_ID() external view returns (uint256);
    function BASE_CHAIN_ID() external view returns (uint256);
    function safe() external view returns (address);
    function depositor() external view returns (address);
    function isHeld(uint256 tokenId) external view returns (bool);
    /// [vault:39-45, 136]
    function chainLimits(uint256 chainId)
        external
        view
        returns (bool allowed, uint16 minBps, uint16 maxBps, uint32 minGasLimit, uint32 emergencyMinGasLimit);
}

/// @notice iAERO and LIQ (OpenZeppelin ERC20 + AccessControl; `mint` needs MINTER_ROLE, a non-zero recipient and a
///         non-zero amount; LIQ also caps at MAX_SUPPLY). [protocol/contracts/iAEROToken.sol:29-34, LIQToken.sol:29-36]
interface IMintableToken {
    function mint(address to, uint256 amount) external;
    function totalSupply() external view returns (uint256);
    function decimals() external view returns (uint8);
    /// OpenZeppelin AccessControl [iAEROToken.sol:13-14, LIQToken.sol:13-14].
    function MINTER_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @notice The Aero token's views used by the AERO pre-checks.
interface IERC20View {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
}

interface ILIQToken is IMintableToken {
    function MAX_SUPPLY() external view returns (uint256);
}

/// @notice The previous holder of the LIQ schedule: PermalockVault_V5 [V5:58-71], or an earlier AeroStakeDeposit.
interface ILIQSchedule {
    function totalLIQMinted() external view returns (uint256);
    function baseEmissionRate() external view returns (uint256);
    function HALVING_STEP() external view returns (uint256);
    function TREASURY_LIQ_BPS() external view returns (uint256);
    function LIQ() external view returns (address);
    function iAERO() external view returns (address);
}
