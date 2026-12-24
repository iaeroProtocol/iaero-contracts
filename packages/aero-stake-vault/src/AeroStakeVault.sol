// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {
    IVotingEscrow,
    IVoter,
    ILeafVoter,
    IFactoryRegistry,
    IVoterPaymentsModule,
    IERC721Transfer
} from "./interfaces/IAero.sol";

/// @title AeroStakeVault
/// @notice Holds the iAERO protocol's Aero stakes (sAERO NFTs, primary #1584) on Base so a keeper can re-vote them
///         within Safe-set limits, without Safe signatures, and merge extra stakes into the primary.
///         A stake leaves only to `safe` (rescue) or into the primary (merge). There is no generic call, no
///         delegatecall, no upgrade path and no standing ERC-721 approval.
/// @dev Citations are `<path under V3/src>:<line>` in the deployed Aero source (see interfaces/IAero.sol).
///      Aero lets an owner OR an approved address vote, set operators, downgrade and withdraw a stake
///      [source: voter/Voter.sol:75-78; core/VotingEscrow.sol:332-338, 851-855], so approval is custody: the vault
///      owns its stakes and approves nobody, except the merge module for one source inside one `merge` call.
contract AeroStakeVault {
    /*//////////////////////////////////////////////////////////////
                                 TYPES
    //////////////////////////////////////////////////////////////*/

    /// @param allowed The keeper may vote on this chain at all.
    /// @param minBps Floor on the chain's share of a stake's booked AERO, enforced when a gauge list returns votes
    ///        to CHAIN0 through DEALLOC_GAUGE.
    /// @param maxBps Ceiling on the chain's share, enforced when `allocateChains` adds to it.
    /// @param minGasLimit Smallest destination gas a keeper message to this chain may carry; ignored on Base,
    ///        which is delivered in-process. Zero off Base means the chain is unconfigured and no keeper message
    ///        may go there. It only blocks absurd values: the keeper must still simulate each leaf delivery and pick
    ///        the gas limit per message.
    /// @param emergencyMinGasLimit Floor for `emergencyDeallocate`, whose unwind touches every gauge of the stake on
    ///        the leaf; the higher of the two floors applies to that message. Off Base, when `minGasLimit` is set,
    ///        it must be at least `minGasLimit` (review R3-I1). It too only blocks absurd values: the unwind's cost
    ///        grows the longer the gauges go without a vote, so the keeper simulates it for its delivery time (R3-L1).
    struct ChainLimit {
        bool allowed;
        uint16 minBps;
        uint16 maxBps;
        uint32 minGasLimit;
        uint32 emergencyMinGasLimit;
    }

    struct ChainLimitUpdate {
        uint256 chainId;
        bool allowed;
        uint16 minBps;
        uint16 maxBps;
        uint32 minGasLimit;
        uint32 emergencyMinGasLimit;
    }

    struct Config {
        address votingEscrow;
        address voter;
        address leafVoter;
        address factoryRegistry;
        uint256 primaryId;
        uint256 baseChainId;
        address safe;
        address recoveryKeyA;
        address recoveryKeyB;
        address keeper;
        uint16 gaugeCapBps;
        uint16 maxMergeFeeBps;
    }

    /// @param newSafe Proposed replacement for `safe`; zero when nothing is pending.
    /// @param id Number of this proposal; every proposal gets a new one, and a confirmation must name it.
    /// @param proposer The recovery key that proposed it; only the other key can confirm.
    /// @param confirmedAt When the other key confirmed; zero while unconfirmed. `newSafe` may accept 14 days later.
    struct Recovery {
        address newSafe;
        uint64 id;
        address proposer;
        uint64 confirmedAt;
    }

    /// @notice Why a pending recovery ended without completing.
    enum CancelReason {
        SafeCancelled,
        Replaced,
        KeysRotated,
        SafeHandover
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    uint256 public constant RECOVERY_DELAY = 14 days;
    /// @notice A confirmed recovery can be accepted only within this long after its delay ends; then it lapses.
    uint256 public constant RECOVERY_WINDOW = 30 days;
    /// @notice Hard bound on `maxMergeFeeBps`, so a mistaken setting cannot let a merge lose more than 5%.
    uint16 public constant MAX_MERGE_FEE_BPS = 500;
    uint256 internal constant BPS = 10_000;
    /// @notice Aero's idle sink: weight voted here earns nothing. [source: libraries/ProtocolConstants.sol:10-12]
    address public constant ZERO_GAUGE = address(0);
    /// @notice Aero's "return this weight to CHAIN0" gauge-list entry. [source: libraries/ProtocolConstants.sol:37-41]
    address public constant DEALLOC_GAUGE = address(uint160(uint256(keccak256("DROMOS_DEALLOC_GAUGE"))));

    /*//////////////////////////////////////////////////////////////
                               IMMUTABLES
    //////////////////////////////////////////////////////////////*/

    IVotingEscrow public immutable VOTING_ESCROW;
    IVoter public immutable VOTER;
    ILeafVoter public immutable LEAF_VOTER;
    IFactoryRegistry public immutable FACTORY_REGISTRY;
    uint256 public immutable PRIMARY_ID;
    /// @notice Base, the root chain. Its leaf is root-colocated (`chainId == block.chainid`) and is the only one
    ///         whose gauges can be checked on chain. [source: libraries/AllocationLogicLibrary.sol:462-471]
    uint256 public immutable BASE_CHAIN_ID;

    /*//////////////////////////////////////////////////////////////
                                 STATE
    //////////////////////////////////////////////////////////////*/

    address public safe;
    address public pendingSafe;
    address public recoveryKeyA;
    address public recoveryKeyB;
    address public keeper;
    address public depositor;
    Recovery public recovery;
    /// @notice Id of the most recent recovery proposal.
    uint64 public recoveryNonce;

    /// @notice Largest share one gauge may take of a chain's voted AERO, in bps (10,000 = no cap).
    uint16 public gaugeCapBps;
    /// @notice Largest VPM fee a merge may lose, in bps of the merged amount; at most MAX_MERGE_FEE_BPS.
    uint16 public maxMergeFeeBps;
    mapping(uint256 chainId => ChainLimit) public chainLimits;
    mapping(uint256 chainId => address) public rewardRecipient;
    /// @notice How many chains pay `account` as their reward recipient (so a role can never also be a recipient).
    mapping(address account => uint256 chains) public recipientChains;
    IVoterPaymentsModule public vpm;

    uint256[] private _held;
    mapping(uint256 tokenId => uint256 indexPlusOne) private _heldIndex;

    bool private transient _locked;

    /*//////////////////////////////////////////////////////////////
                              EVENTS
    //////////////////////////////////////////////////////////////*/

    event StakeReceived(uint256 indexed tokenId, address indexed operator, address indexed from);
    event StakeRemoved(uint256 indexed tokenId);
    event NFTRescued(address indexed collection, uint256 indexed tokenId, address indexed to);
    event TokenRescued(address indexed token, uint256 amount, address indexed to);
    event ETHRescued(uint256 amount, address indexed to);
    event KeeperSet(address indexed keeper);
    event DepositorSet(address indexed depositor);
    event RecoveryKeysSet(address indexed keyA, address indexed keyB);
    event LimitsSet(uint16 gaugeCapBps, uint16 maxMergeFeeBps);
    event ChainLimitSet(
        uint256 indexed chainId,
        bool allowed,
        uint16 minBps,
        uint16 maxBps,
        uint32 minGasLimit,
        uint32 emergencyMinGasLimit
    );
    event RewardRecipientSet(uint256 indexed chainId, address indexed recipient);
    event VpmSet(address indexed vpm);
    event LeafOperatorSet(uint256 indexed tokenId, uint256 indexed chainId, address indexed operator, uint256 value);
    event SafeProposed(address indexed newSafe);
    event SafeChanged(address indexed oldSafe, address indexed newSafe);
    event RecoveryProposed(uint64 indexed id, address indexed proposer, address indexed newSafe);
    event RecoveryConfirmed(
        uint64 indexed id, address indexed confirmer, address indexed newSafe, uint256 acceptableAt
    );
    event RecoveryCancelled(uint64 indexed id, address indexed newSafe, address indexed by, CancelReason reason);
    event RecoveryAccepted(uint64 indexed id, address indexed newSafe);

    // Keeper events. Every call that moves votes says what moved, so monitoring can page on it (review L-1):
    // `dealloc` is AERO a gauge list returns to CHAIN0, `kept` what stays on that chain once the call (and, off Base,
    // the return message) lands, `idle` the stake's CHAIN0 booking right after the call, and `booked` a chain's
    // booking right after an `allocateChains` leg.
    event GaugesAllocated(
        uint256 indexed tokenId,
        uint256 indexed chainId,
        uint256 gauges,
        uint256 dealloc,
        uint256 kept,
        uint256 idle,
        uint256 value
    );
    event ChainBooked(uint256 indexed tokenId, uint256 indexed chainId, uint128 delta, uint256 booked);
    event ChainsAllocated(uint256 indexed tokenId, uint256 chains, uint256 idle, uint256 value);
    event Allocated(uint256 indexed tokenId, uint256 chains, uint256 gaugeLists, uint256 idle, uint256 value);
    event Reanchored(uint256 indexed tokenId);
    event EmergencyDeallocated(
        uint256 indexed tokenId, uint256 indexed chainId, uint256 amount, uint256 idle, uint256 value
    );
    event LeafOperatorCleared(uint256 indexed tokenId, uint256 indexed chainId, uint256 value);
    event RewardsClaimed(uint256 indexed tokenId, uint256 chains, uint256 value);
    event Merged(uint256 indexed sourceId, uint128 amount, uint256 primaryIncrease, uint256 primaryIdle);

    /*//////////////////////////////////////////////////////////////
                              ERRORS
    //////////////////////////////////////////////////////////////*/

    error ZeroAddress();
    error ZeroTokenId();
    error ZeroAmount();
    error WrongBaseChain();
    error WiringMismatch();
    error NotAContract(address account);
    error BadRecoveryKeys();
    error RoleConflict(address account);
    error BadLimits();
    error BadChainId();
    error NotSafe();
    error NotKeeper();
    error NotRecoveryKey();
    error NotPendingSafe();
    error NotRecoveryTarget();
    error Reentrancy();
    error NotVotingEscrow();
    error SenderNotAllowed(address operator);
    error NotHeld(uint256 tokenId);
    error NotOwned(uint256 tokenId);
    error TransferFailed();
    error BadNewSafe(address newSafe);
    error NoRecoveryPending();
    error RecoveryMismatch(address pending, uint64 id);
    error SameRecoveryKey();
    error RecoveryAlreadyConfirmed();
    error RecoveryNotConfirmed();
    error RecoveryTooEarly(uint256 acceptableAt);
    error ChainNotAllowed(uint256 chainId);
    error GasLimitTooLow(uint256 chainId, uint256 gasLimit);
    error ChainNotConfigured(uint256 chainId);
    /// @param lapsedAt The first second at which the recovery can no longer be accepted.
    error RecoveryLapsed(uint256 lapsedAt);
    error NotAscending();
    error ZeroGaugeEntry();
    error GaugeDataNotEmpty();
    error GaugeNotLive(address gauge);
    error GaugeOverCap();
    error BelowChainMin(uint256 chainId);
    error AboveChainMax(uint256 chainId);
    error WrongRecipient(uint256 chainId);
    error PrimaryOperatorLocked();
    error VpmNotSet();
    error SourceIsPrimary();
    error SourceLost(uint256 sourceId);
    error MergeShortfall(uint256 primaryIncrease);

    /*//////////////////////////////////////////////////////////////
                              MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier onlySafe() {
        if (msg.sender != safe) revert NotSafe();
        _;
    }

    /// @dev A revoked (zero) keeper matches no caller.
    modifier onlyKeeper() {
        if (msg.sender != keeper || msg.sender == address(0)) revert NotKeeper();
        _;
    }

    modifier onlyRecoveryKey() {
        if (msg.sender != recoveryKeyA && msg.sender != recoveryKeyB) revert NotRecoveryKey();
        _;
    }

    /// @dev Every Aero send hands control to the refund recipient [source: voter/Voter.sol:165-166, 694-712], and
    ///      the merge calls the Safe-set VPM, so nothing re-enters the vault while one of its calls runs.
    modifier nonReentrant() {
        if (_locked) revert Reentrancy();
        _locked = true;
        _;
        _locked = false;
    }

    /*//////////////////////////////////////////////////////////////
                             CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(Config memory c, ChainLimitUpdate[] memory chains) {
        if (
            c.votingEscrow == address(0) || c.voter == address(0) || c.leafVoter == address(0)
                || c.factoryRegistry == address(0)
        ) revert ZeroAddress();
        if (c.primaryId == 0) revert ZeroTokenId();
        // Base's leaf is the root-colocated one, so gate 2 below must run for exactly `block.chainid`.
        if (c.baseChainId != block.chainid) revert WrongBaseChain();
        // A mis-wired registry or voter would make every check below read the wrong contract.
        if (IVotingEscrow(c.votingEscrow).VOTER() != c.voter) revert WiringMismatch();
        if (ILeafVoter(c.leafVoter).FACTORY_REGISTRY() != c.factoryRegistry) revert WiringMismatch();
        if (!_isContract(c.safe)) revert NotAContract(c.safe);
        _requireKeys(c.recoveryKeyA, c.recoveryKeyB);
        _requireSeparate(c.safe, c.recoveryKeyA, c.recoveryKeyB, c.keeper, address(0));

        VOTING_ESCROW = IVotingEscrow(c.votingEscrow);
        VOTER = IVoter(c.voter);
        LEAF_VOTER = ILeafVoter(c.leafVoter);
        FACTORY_REGISTRY = IFactoryRegistry(c.factoryRegistry);
        PRIMARY_ID = c.primaryId;
        BASE_CHAIN_ID = c.baseChainId;

        safe = c.safe;
        recoveryKeyA = c.recoveryKeyA;
        recoveryKeyB = c.recoveryKeyB;
        keeper = c.keeper;
        emit SafeChanged(address(0), c.safe);
        emit RecoveryKeysSet(c.recoveryKeyA, c.recoveryKeyB);
        emit KeeperSet(c.keeper);
        _setGlobalLimits(c.gaugeCapBps, c.maxMergeFeeBps);
        _setChainLimits(chains);
    }

    /*//////////////////////////////////////////////////////////////
                                INTAKE
    //////////////////////////////////////////////////////////////*/

    /// @notice Accepts a stake sent with `VotingEscrow.safeTransferFrom` by the Safe or the depositor.
    /// @dev `operator` is the caller of `safeTransferFrom` (OpenZeppelin v5 ERC721). Anything forced in another way
    ///      (plain `transferFrom`) is not held, so the keeper cannot touch it, but `rescueNFT` still returns it.
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata)
        external
        nonReentrant
        returns (bytes4)
    {
        if (msg.sender != address(VOTING_ESCROW)) revert NotVotingEscrow();
        if (operator != safe && (operator != depositor || operator == address(0))) revert SenderNotAllowed(operator);
        if (_heldIndex[tokenId] == 0) {
            _held.push(tokenId);
            _heldIndex[tokenId] = _held.length;
        }
        emit StakeReceived(tokenId, operator, from);
        return this.onERC721Received.selector;
    }

    /*//////////////////////////////////////////////////////////////
                               SAFE: ASSETS
    //////////////////////////////////////////////////////////////*/

    /// @notice Sends a stake this vault owns (held or not) to `safe`, immediately. Its votes and leaf operators stay
    ///         on the stake [source: voter/Voter.sol:731-736 reads the stake by id; interfaces/voter/IVoter.sol:828-830].
    /// @dev `transferFrom`, not `safeTransferFrom`: delivery to the Safe must never depend on its fallback handler.
    function rescueNFT(uint256 tokenId) external onlySafe nonReentrant {
        _rescueNFT(address(VOTING_ESCROW), tokenId);
    }

    /// @notice Sends any ERC-721 this vault owns to `safe`.
    function rescueERC721(address collection, uint256 tokenId) external onlySafe nonReentrant {
        _rescueNFT(collection, tokenId);
    }

    function rescueToken(address token, uint256 amount) external onlySafe nonReentrant {
        address to = safe;
        // A call to an address without code "succeeds", so require code first. Tolerates tokens that return
        // nothing; a `false` return or a revert fails the rescue.
        if (token.code.length == 0) revert NotAContract(token);
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!ok || (ret.length != 0 && (ret.length < 32 || abi.decode(ret, (uint256)) != 1))) revert TransferFailed();
        emit TokenRescued(token, amount, to);
    }

    /// @notice The vault has no `receive`; this returns ETH forced in (or left by a payable call) to `safe`.
    function rescueETH(uint256 amount) external onlySafe nonReentrant {
        address to = safe;
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
        emit ETHRescued(amount, to);
    }

    /*//////////////////////////////////////////////////////////////
                             SAFE: SETTINGS
    //////////////////////////////////////////////////////////////*/

    /// @notice Zero revokes the keeper. The keeper must be a different address from the Safe, both recovery keys and
    ///         the depositor, so one stolen hot key never holds two roles.
    function setKeeper(address newKeeper) external onlySafe {
        _requireSeparate(safe, recoveryKeyA, recoveryKeyB, newKeeper, depositor);
        _requireNotRecipient(newKeeper);
        keeper = newKeeper;
        emit KeeperSet(newKeeper);
    }

    /// @notice The future iAERO deposit contract; zero closes deposits. Kept apart from every other role.
    function setDepositor(address newDepositor) external onlySafe {
        _requireSeparate(safe, recoveryKeyA, recoveryKeyB, keeper, newDepositor);
        _requireNotRecipient(newDepositor);
        depositor = newDepositor;
        emit DepositorSet(newDepositor);
    }

    /// @notice Replaces both recovery keys and cancels any pending recovery (it was approved by the old keys).
    function setRecoveryKeys(address keyA, address keyB) external onlySafe {
        _requireKeys(keyA, keyB);
        _requireSeparate(safe, keyA, keyB, keeper, depositor);
        _requireNotRecipient(keyA);
        _requireNotRecipient(keyB);
        if (keyA == pendingSafe || keyB == pendingSafe) revert RoleConflict(pendingSafe);
        _cancelRecovery(CancelReason.KeysRotated);
        recoveryKeyA = keyA;
        recoveryKeyB = keyB;
        emit RecoveryKeysSet(keyA, keyB);
    }

    /// @notice Sets the per-gauge cap and the merge fee bound. Kept apart from `setChainLimits` so that changing a
    ///         chain can never rewrite these by accident.
    function setGlobalLimits(uint16 newGaugeCapBps, uint16 newMaxMergeFeeBps) external onlySafe {
        _setGlobalLimits(newGaugeCapBps, newMaxMergeFeeBps);
    }

    /// @notice Sets the listed chains' limits; chains not listed keep theirs. Each entry replaces the chain's whole
    ///         record, so restate both gas floors; off Base an emergency floor below the chain floor reverts.
    function setChainLimits(ChainLimitUpdate[] memory chains) external onlySafe {
        _setChainLimits(chains);
    }

    /// @notice The only address claims for `chainId` may pay to; zero disables claims there. Never the keeper, a
    ///         recovery key or the depositor (gate 7: rewards never go to a role's key).
    function setRewardRecipient(uint256 chainId, address recipient) external onlySafe {
        if (chainId == 0) revert BadChainId();
        if (recipient != address(0)) {
            if (recipient == keeper || recipient == recoveryKeyA || recipient == recoveryKeyB || recipient == depositor)
            {
                revert RoleConflict(recipient);
            }
            ++recipientChains[recipient];
        }
        address old = rewardRecipient[chainId];
        if (old != address(0)) --recipientChains[old];
        rewardRecipient[chainId] = recipient;
        emit RewardRecipientSet(chainId, recipient);
    }

    /// @notice The VoterPaymentsModule used by `merge`; zero disables merging.
    function setVpm(address newVpm) external onlySafe {
        if (newVpm != address(0) && !_isContract(newVpm)) revert NotAContract(newVpm);
        vpm = IVoterPaymentsModule(newVpm);
        emit VpmSet(newVpm);
    }

    /// @notice Points a stake's leaf operator on `chainId` (zero clears it). Safe-only for any non-zero operator: a
    ///         leaf operator can claim the stake's rewards to any recipient [source: voter/LeafVoter.sol:214-227],
    ///         bypassing `rewardRecipient`.
    /// @dev Base needs `gasLimit` 0 and no value; other chains need the Hyperlane fee as value
    ///      [source: libraries/AllocationLogicLibrary.sol:469-471]. Aero refunds the excess to `safe`.
    function setLeafOperator(uint256 tokenId, uint256 chainId, address operator, uint256 gasLimit)
        external
        payable
        onlySafe
        nonReentrant
    {
        if (VOTING_ESCROW.ownerOf(tokenId) != address(this)) revert NotOwned(tokenId);
        VOTER.setOperator{value: msg.value}(tokenId, chainId, operator, gasLimit, msg.sender);
        emit LeafOperatorSet(tokenId, chainId, operator, msg.value);
    }

    /// @notice Step one of a normal handover; zero cancels a pending one. The new Safe must be a contract.
    function proposeSafe(address newSafe) external onlySafe {
        if (newSafe != address(0)) _requireNewSafe(newSafe);
        pendingSafe = newSafe;
        emit SafeProposed(newSafe);
    }

    /// @notice Step two, by the proposed Safe. Cancels any pending recovery, which targeted the old Safe's loss.
    function acceptSafe() external {
        address newSafe = pendingSafe;
        if (msg.sender != newSafe || newSafe == address(0)) revert NotPendingSafe();
        _requireNewSafe(newSafe);
        _cancelRecovery(CancelReason.SafeHandover);
        _changeSafe(newSafe);
    }

    /// @notice The Safe can cancel a recovery at any step until the new Safe accepts, even after the delay.
    function cancelRecovery() external onlySafe {
        if (recovery.newSafe == address(0)) revert NoRecoveryPending();
        _cancelRecovery(CancelReason.SafeCancelled);
    }

    /*//////////////////////////////////////////////////////////////
                               RECOVERY
    //////////////////////////////////////////////////////////////*/

    /// @notice Key A or key B proposes a new Safe. Any earlier proposal (confirmed or not) is replaced, and the new
    ///         one gets a new id, so it needs both keys again.
    function proposeRecovery(address newSafe) external onlyRecoveryKey {
        _requireNewSafe(newSafe);
        _cancelRecovery(CancelReason.Replaced);
        uint64 id = ++recoveryNonce;
        recovery = Recovery({newSafe: newSafe, id: id, proposer: msg.sender, confirmedAt: 0});
        emit RecoveryProposed(id, msg.sender, newSafe);
    }

    /// @notice The other key confirms, naming the Safe and the proposal id it saw, and starts the 14-day clock.
    /// @dev Naming both stops a confirmation meant for one proposal from arming another: a swapped target, or the
    ///      same target re-proposed after the Safe cancelled it.
    function confirmRecovery(address newSafe, uint64 id) external onlyRecoveryKey {
        Recovery memory r = recovery;
        if (r.newSafe == address(0)) revert NoRecoveryPending();
        if (r.newSafe != newSafe || r.id != id) revert RecoveryMismatch(r.newSafe, r.id);
        if (msg.sender == r.proposer) revert SameRecoveryKey();
        if (r.confirmedAt != 0) revert RecoveryAlreadyConfirmed();
        recovery.confirmedAt = uint64(block.timestamp);
        emit RecoveryConfirmed(id, msg.sender, newSafe, block.timestamp + RECOVERY_DELAY);
    }

    /// @notice The proposed Safe itself completes the recovery, from 14 to 44 days after confirmation (inclusive).
    ///         Calling it proves the target can act; a wrong or unusable target never takes over. The Safe can cancel
    ///         until this runs. Past the window the recovery has lapsed and needs a new proposal and confirmation.
    function acceptRecovery() external {
        Recovery memory r = recovery;
        if (r.newSafe == address(0)) revert NoRecoveryPending();
        if (msg.sender != r.newSafe) revert NotRecoveryTarget();
        if (r.confirmedAt == 0) revert RecoveryNotConfirmed();
        uint256 acceptableAt = uint256(r.confirmedAt) + RECOVERY_DELAY;
        if (block.timestamp < acceptableAt) revert RecoveryTooEarly(acceptableAt);
        // Not open forever: after the window a fresh proposal and confirmation are needed.
        if (block.timestamp > acceptableAt + RECOVERY_WINDOW) {
            revert RecoveryLapsed(acceptableAt + RECOVERY_WINDOW + 1);
        }
        _requireNewSafe(r.newSafe);
        delete recovery;
        // A handover the lost Safe had proposed must not survive the recovery.
        if (pendingSafe != address(0)) {
            pendingSafe = address(0);
            emit SafeProposed(address(0));
        }
        emit RecoveryAccepted(r.id, r.newSafe);
        _changeSafe(r.newSafe);
    }

    /*//////////////////////////////////////////////////////////////
                                KEEPER
    //////////////////////////////////////////////////////////////*/

    /// @notice Re-votes one chain of a held stake. A full overwrite: the list must add up exactly to the chain's
    ///         booked AERO [source: libraries/AllocationLogicLibrary.sol:1384-1385], which Aero checks.
    /// @dev Base deliveries run in this transaction, so a running cooldown reverts here
    ///      [source: libraries/LeafAllocationLibrary.sol:93-96, 748-765; bridge/RootLocalAdapter.sol:39-50].
    ///      Other chains: value pays Hyperlane (plus Aero's return cost when DEALLOC_GAUGE is listed
    ///      [source: bridge/RootMessageOrchestrator.sol:65-68]); Aero refunds the rest to the keeper.
    function allocateGauges(
        uint256 tokenId,
        uint256 chainId,
        IVoter.GaugeAllocation[] calldata gauges,
        uint256 gasLimit
    ) external payable onlyKeeper nonReentrant {
        _requireHeld(tokenId);
        (uint256 dealloc, uint256 kept) = _checkGauges(tokenId, chainId, gauges);
        _requireGas(chainId, gasLimit, false);
        VOTER.allocateGauges{value: msg.value}(tokenId, chainId, gauges, gasLimit, msg.sender);
        emit GaugesAllocated(tokenId, chainId, gauges.length, dealloc, kept, _idle(tokenId), msg.value);
    }

    /// @notice Adds CHAIN0-parked AERO of a held stake to chains (additive; Aero cannot reduce here)
    ///         [source: interfaces/voter/IVoter.sol:534-545; libraries/AllocationLogicLibrary.sol:641-689].
    function allocateChains(uint256 tokenId, IVoter.ChainAllocationDispatch[] calldata chainDispatches)
        external
        payable
        onlyKeeper
        nonReentrant
    {
        _requireHeld(tokenId);
        _checkChains(tokenId, chainDispatches);
        VOTER.allocateChains{value: msg.value}(tokenId, chainDispatches, msg.sender);
        _emitBooked(tokenId, chainDispatches);
        emit ChainsAllocated(tokenId, chainDispatches.length, _idle(tokenId), msg.value);
    }

    /// @notice Aero's combined call: chain deltas first, then gauge lists checked against the new budgets
    ///         [source: voter/Voter.sol:193-241]. Same checks as the two separate calls.
    function allocate(
        uint256 tokenId,
        IVoter.ChainAllocationDispatch[] calldata chainDispatches,
        IVoter.GaugeAllocationDispatch[] calldata gaugeDispatches
    ) external payable onlyKeeper nonReentrant {
        _requireHeld(tokenId);
        _checkChains(tokenId, chainDispatches);
        uint256 n = gaugeDispatches.length;
        uint256[] memory dealloc = new uint256[](n);
        uint256[] memory kept = new uint256[](n);
        uint256 prevChainId;
        for (uint256 i; i < n; ++i) {
            uint256 chainId = gaugeDispatches[i].chainId;
            if (chainId <= prevChainId) revert NotAscending();
            prevChainId = chainId;
            // The chain phase moves only CHAIN0 into chains, so `committed` (the share base) is the same here.
            (dealloc[i], kept[i]) = _checkGauges(tokenId, chainId, gaugeDispatches[i].gauges);
            _requireGas(chainId, gaugeDispatches[i].gasLimit, false);
        }
        VOTER.allocate{value: msg.value}(tokenId, chainDispatches, gaugeDispatches, msg.sender);
        _emitBooked(tokenId, chainDispatches);
        uint256 idle = _idle(tokenId);
        for (uint256 i; i < n; ++i) {
            IVoter.GaugeAllocationDispatch calldata g = gaugeDispatches[i];
            emit GaugesAllocated(tokenId, g.chainId, g.gauges.length, dealloc[i], kept[i], idle, g.value);
        }
        emit Allocated(tokenId, chainDispatches.length, n, idle, msg.value);
    }

    /// @notice An empty `allocateChains` with no value: Aero's re-anchor for a changed stake shape, which otherwise
    ///         blocks `allocateGauges` with `StaleShape` [source: interfaces/voter/IVoter.sol:431-437; voter/Voter.sol:153-154].
    function reanchor(uint256 tokenId) external onlyKeeper nonReentrant {
        _requireHeld(tokenId);
        VOTER.allocateChains(tokenId, new IVoter.ChainAllocationDispatch[](0), msg.sender);
        emit Reanchored(tokenId);
    }

    /// @notice Pulls a held stake's whole booking off a `Suspended` chain back to CHAIN0. Aero gates it on the
    ///         chain being Suspended and on governance's per-suspension switch [source: voter/Voter.sol:416-456].
    ///         It moves weight only to CHAIN0, so no share floor applies. The leaf's unwind touches every gauge of the
    ///         stake and never expires [source: interfaces/voter/IVoterCommon.sol:137-150; libraries/
    ///         LeafAllocationLibrary.sol:260-284], so it must carry at least the chain's emergency gas floor.
    function emergencyDeallocate(uint256 tokenId, uint256 chainId, uint256 gasLimit)
        external
        payable
        onlyKeeper
        nonReentrant
    {
        _requireHeld(tokenId);
        _requireGas(chainId, gasLimit, true);
        uint256 amount = VOTER.allocationChainAmounts(tokenId, chainId);
        VOTER.emergencyDeallocate{value: msg.value}(tokenId, chainId, gasLimit, msg.sender);
        emit EmergencyDeallocated(tokenId, chainId, amount, _idle(tokenId), msg.value);
    }

    /// @notice Clears (sets to zero, never anything else) the leaf operator of a held stake other than the primary,
    ///         on an allowed chain: a deposited stake may carry an operator its previous owner set, which survives the
    ///         transfer and can claim that stake's rewards anywhere [source: interfaces/voter/IVoter.sol:828-830;
    ///         voter/LeafVoter.sol:214-227]. The newest operator message wins on the leaf
    ///         [source: bridge/LeafMessageOrchestrator.sol:319-332]. The primary's operators are the Safe's alone.
    function clearLeafOperator(uint256 tokenId, uint256 chainId, uint256 gasLimit)
        external
        payable
        onlyKeeper
        nonReentrant
    {
        if (tokenId == PRIMARY_ID) revert PrimaryOperatorLocked();
        _requireHeld(tokenId);
        if (!chainLimits[chainId].allowed) revert ChainNotAllowed(chainId);
        _requireGas(chainId, gasLimit, false);
        VOTER.setOperator{value: msg.value}(tokenId, chainId, address(0), gasLimit, msg.sender);
        emit LeafOperatorCleared(tokenId, chainId, msg.value);
    }

    /// @notice Claims a held stake's rewards; every leg must pay the Safe-set recipient for its chain (gate 7).
    /// @dev Aero fixes the recipient per leg at dispatch [source: libraries/AllocationLogicLibrary.sol:176-198].
    function claimRewards(uint256 tokenId, IVoter.ClaimRewardsParams[] calldata params)
        external
        payable
        onlyKeeper
        nonReentrant
    {
        _requireHeld(tokenId);
        for (uint256 i; i < params.length; ++i) {
            uint256 chainId = params[i].chainId;
            address want = rewardRecipient[chainId];
            if (want == address(0) || want == msg.sender || params[i].recipient != want) revert WrongRecipient(chainId);
            _requireGas(chainId, params[i].gasLimit, false);
        }
        VOTER.claimRewards{value: msg.value}(tokenId, params, msg.sender);
        emit RewardsClaimed(tokenId, params.length, msg.value);
    }

    /// @notice Merges `amount` of a held stake into the primary through the VPM.
    /// @dev Aero preconditions [source: vpm/VoterPaymentsModule.sol:129-173, 277-310; core/VotingEscrow.sol:355-436;
    ///      libraries/AllocationLogicLibrary.sol:562-619]: the caller and the VPM must both be authorized for the
    ///      source (the vault owns it; it approves the VPM for that one token, here only); `amount` must sit idle on
    ///      the source's CHAIN0 (else `InsufficientChain0Allocation`); a fee is taken off the top into tokenId 0, so
    ///      the primary gains less than `amount`; an emptied source keeps its NFT at zero stake (no burn path).
    ///      The primary itself is only credited, never approved.
    function merge(uint256 sourceId, uint128 amount, uint256 minPrimaryIncrease) external onlyKeeper nonReentrant {
        IVoterPaymentsModule module = vpm;
        if (address(module) == address(0)) revert VpmNotSet();
        if (sourceId == PRIMARY_ID) revert SourceIsPrimary();
        if (amount == 0) revert ZeroAmount();
        _requireHeld(sourceId);
        _requireHeld(PRIMARY_ID);

        uint256 before = VOTING_ESCROW.staked(PRIMARY_ID).amount;
        VOTING_ESCROW.approve(address(module), sourceId);
        IVotingEscrow.SourceDelta[] memory sources = new IVotingEscrow.SourceDelta[](1);
        sources[0] = IVotingEscrow.SourceDelta({tokenId: sourceId, amount: amount});
        module.depositIntoNFT(sources, PRIMARY_ID, address(this));

        // The source must still be ours (cleared approval) or gone; owned by anyone else means it was taken.
        address sourceOwner = _ownerOrZero(sourceId);
        if (sourceOwner == address(this)) {
            VOTING_ESCROW.approve(address(0), sourceId);
            if (VOTING_ESCROW.staked(sourceId).amount == 0) _removeHeld(sourceId);
        } else if (sourceOwner == address(0)) {
            _removeHeld(sourceId);
        } else {
            revert SourceLost(sourceId);
        }

        // Bounds the VPM fee two ways: the keeper's quote, and the Safe's ceiling (so a stolen keeper key cannot
        // pass zero and let a raised fee burn principal).
        uint256 increase = VOTING_ESCROW.staked(PRIMARY_ID).amount - before;
        if (increase < minPrimaryIncrease || increase * BPS < uint256(amount) * (BPS - maxMergeFeeBps)) {
            revert MergeShortfall(increase);
        }
        emit Merged(sourceId, amount, increase, _idle(PRIMARY_ID));
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    function heldTokenIds() external view returns (uint256[] memory) {
        return _held;
    }

    function isHeld(uint256 tokenId) external view returns (bool) {
        return _heldIndex[tokenId] != 0;
    }

    /*//////////////////////////////////////////////////////////////
                               INTERNAL
    //////////////////////////////////////////////////////////////*/

    function _checkChains(uint256 tokenId, IVoter.ChainAllocationDispatch[] calldata chainDispatches) internal view {
        // Share base: the AERO the Voter books for the stake across all chains, CHAIN0 included; Σ per-chain
        // amounts equals it [source: interfaces/voter/IVoter.sol:907-913]. `allocateChains` leaves it unchanged
        // [source: libraries/AllocationLogicLibrary.sol:679-685].
        uint256 committed;
        uint256 prevChainId;
        for (uint256 i; i < chainDispatches.length; ++i) {
            IVoter.ChainAllocationDispatch calldata d = chainDispatches[i];
            if (d.chainId <= prevChainId) revert NotAscending();
            prevChainId = d.chainId;
            ChainLimit memory limit = chainLimits[d.chainId];
            if (!limit.allowed) revert ChainNotAllowed(d.chainId);
            _requireGas(d.chainId, d.gasLimit, false);
            // A zero delta is Aero's refresh poke: it moves no weight, so it is not held to the ceiling.
            if (d.delta == 0) continue;
            if (committed == 0) committed = _committed(tokenId);
            // Aero adds the delta to the chain's booking [source: libraries/AllocationLogicLibrary.sol:741-747].
            uint256 next = uint256(VOTER.allocationChainAmounts(tokenId, d.chainId)) + d.delta;
            if (next * BPS > uint256(limit.maxBps) * committed) revert AboveChainMax(d.chainId);
        }
    }

    /// @return dealloc AERO the list returns to CHAIN0 (its DEALLOC_GAUGE entry, or zero).
    /// @return voted AERO that stays on the chain: every other entry.
    function _checkGauges(uint256 tokenId, uint256 chainId, IVoter.GaugeAllocation[] calldata gauges)
        internal
        view
        returns (uint256 dealloc, uint256 voted)
    {
        ChainLimit memory limit = chainLimits[chainId];
        if (!limit.allowed) revert ChainNotAllowed(chainId);
        bool onBase = chainId == BASE_CHAIN_ID;
        // Aero needs Σ entries == the chain's booking, so `voted` (all entries but DEALLOC_GAUGE) is exactly what
        // stays on the chain once the call succeeds.
        uint256 largest;
        address prev;
        for (uint256 i; i < gauges.length; ++i) {
            IVoter.GaugeAllocation calldata g = gauges[i];
            // Weight on ZERO_GAUGE earns nothing [source: libraries/LeafAllocationLibrary.sol:966-969, 1197-1199].
            // Aero rejects zero amounts [source: libraries/AllocationLogicLibrary.sol:1379], so no entry at all.
            if (g.gauge == ZERO_GAUGE) revert ZeroGaugeEntry();
            if (g.gauge <= prev) revert NotAscending();
            prev = g.gauge;
            // Opaque payload for the gauge's reward contract [source: interfaces/rewards/IVotingRewardsManager.sol:115];
            // unused today, so the keeper may not send one.
            if (g.data.length != 0) revert GaugeDataNotEmpty();
            if (g.gauge == DEALLOC_GAUGE) {
                dealloc = g.allocated;
                continue;
            }
            if (onBase) _requireLiveBaseGauge(g.gauge);
            voted += g.allocated;
            if (g.allocated > largest) largest = g.allocated;
        }
        if (largest * BPS > uint256(gaugeCapBps) * voted) revert GaugeOverCap();
        // A return to CHAIN0 must leave the chain at or above its floor. Exceptions, for a lone DEALLOC_GAUGE (a full
        // exit of the chain) only: a non-primary stake, since merging needs the amount idle on CHAIN0
        // [source: libraries/AllocationLogicLibrary.sol:562-566]; and any stake on a chain Aero has put in Sunset,
        // which accepts nothing else and where weight earns nothing
        // [source: libraries/AllocationLogicLibrary.sol:786-795, 900-901].
        if (dealloc != 0 && voted * BPS < uint256(limit.minBps) * _committed(tokenId)) {
            if (gauges.length != 1 || (tokenId == PRIMARY_ID && !_isSunset(chainId))) revert BelowChainMin(chainId);
        }
    }

    /// @dev Gate 2 on Base. The leaf books weight only on a registered, activated gauge with a non-zero emission cap;
    ///      anything else silently parks on ZERO_GAUGE and its share goes to surplus
    ///      [source: libraries/LeafAllocationLibrary.sol:975-986]. `isActivated` implies registered
    ///      [source: libraries/LeafAllocationLibrary.sol:298-340]. The registry round trip pins the pool's current
    ///      gauge, as the off-chain check does.
    function _requireLiveBaseGauge(address gauge) internal view {
        if (!LEAF_VOTER.isActivated(gauge) || FACTORY_REGISTRY.emissionCap(gauge) == 0) revert GaugeNotLive(gauge);
        address target = FACTORY_REGISTRY.gaugeToTarget(gauge);
        if (target == address(0) || FACTORY_REGISTRY.targetToGauge(target) != gauge) revert GaugeNotLive(gauge);
    }

    /// @dev Aero only requires a non-zero gas limit off the root chain [source: libraries/AllocationLogicLibrary.sol:
    ///      469-471]. An underfunded AllocateChain still books at root at once and never expires
    ///      [source: interfaces/voter/IVoterCommon.sol:86-104], so a 1-gas message could freeze that chain's votes.
    ///      A chain with no floor set is unconfigured: nothing goes there. `emergency` adds the emergency floor.
    function _requireGas(uint256 chainId, uint256 gasLimit, bool emergency) internal view {
        if (chainId == BASE_CHAIN_ID) return;
        ChainLimit memory limit = chainLimits[chainId];
        if (limit.minGasLimit == 0) revert ChainNotConfigured(chainId);
        uint256 floor = limit.minGasLimit;
        if (emergency && limit.emergencyMinGasLimit > floor) floor = limit.emergencyMinGasLimit;
        if (gasLimit < floor) revert GasLimitTooLow(chainId, gasLimit);
    }

    /// @dev [source: interfaces/voter/IVoter.sol:929-943; interfaces/voter/IVoterCommon.sol:34-40]
    function _isSunset(uint256 chainId) internal view returns (bool) {
        (,,,,,,,,, IVoter.ChainStatus status) = VOTER.chainStates(chainId);
        return status == IVoter.ChainStatus.Sunset;
    }

    function _emitBooked(uint256 tokenId, IVoter.ChainAllocationDispatch[] calldata chainDispatches) internal {
        for (uint256 i; i < chainDispatches.length; ++i) {
            uint256 chainId = chainDispatches[i].chainId;
            emit ChainBooked(tokenId, chainId, chainDispatches[i].delta, VOTER.allocationChainAmounts(tokenId, chainId));
        }
    }

    function _committed(uint256 tokenId) internal view returns (uint256 committed) {
        (committed,,,) = VOTER.tokenStates(tokenId);
    }

    function _idle(uint256 tokenId) internal view returns (uint256) {
        return VOTER.allocationChainAmounts(tokenId, 0);
    }

    function _requireHeld(uint256 tokenId) internal view {
        if (_heldIndex[tokenId] == 0 || VOTING_ESCROW.ownerOf(tokenId) != address(this)) revert NotHeld(tokenId);
    }

    function _ownerOrZero(uint256 tokenId) internal view returns (address owner) {
        try VOTING_ESCROW.ownerOf(tokenId) returns (address o) {
            owner = o;
        } catch {}
    }

    function _removeHeld(uint256 tokenId) internal {
        uint256 index = _heldIndex[tokenId];
        if (index == 0) return;
        uint256 last = _held[_held.length - 1];
        _held[index - 1] = last;
        _heldIndex[last] = index;
        _held.pop();
        delete _heldIndex[tokenId];
        emit StakeRemoved(tokenId);
    }

    function _rescueNFT(address collection, uint256 tokenId) internal {
        if (collection == address(VOTING_ESCROW)) _removeHeld(tokenId);
        address to = safe;
        IERC721Transfer(collection).transferFrom(address(this), to, tokenId);
        emit NFTRescued(collection, tokenId, to);
    }

    function _setGlobalLimits(uint16 newGaugeCapBps, uint16 newMaxMergeFeeBps) internal {
        if (newGaugeCapBps == 0 || newGaugeCapBps > BPS || newMaxMergeFeeBps > MAX_MERGE_FEE_BPS) revert BadLimits();
        gaugeCapBps = newGaugeCapBps;
        maxMergeFeeBps = newMaxMergeFeeBps;
        emit LimitsSet(newGaugeCapBps, newMaxMergeFeeBps);
    }

    function _setChainLimits(ChainLimitUpdate[] memory chains) internal {
        for (uint256 i; i < chains.length; ++i) {
            ChainLimitUpdate memory u = chains[i];
            if (u.chainId == 0) revert BadChainId();
            if (u.minBps > u.maxBps || u.maxBps > BPS) revert BadLimits();
            // Off Base, a configured chain's emergency floor may not sit below its ordinary floor, so restating a
            // chain cannot silently drop it (review R3-I1). An unconfigured chain (floor 0) always passes.
            if (u.chainId != BASE_CHAIN_ID && u.emergencyMinGasLimit < u.minGasLimit) revert BadLimits();
            chainLimits[u.chainId] = ChainLimit({
                allowed: u.allowed,
                minBps: u.minBps,
                maxBps: u.maxBps,
                minGasLimit: u.minGasLimit,
                emergencyMinGasLimit: u.emergencyMinGasLimit
            });
            emit ChainLimitSet(u.chainId, u.allowed, u.minBps, u.maxBps, u.minGasLimit, u.emergencyMinGasLimit);
        }
    }

    function _requireNotRecipient(address account) internal view {
        if (account != address(0) && recipientChains[account] != 0) revert RoleConflict(account);
    }

    function _requireKeys(address keyA, address keyB) internal pure {
        if (keyA == address(0) || keyB == address(0) || keyA == keyB) revert BadRecoveryKeys();
    }

    /// @dev The Safe, both recovery keys, the keeper and the depositor must be five different addresses (an unset
    ///      keeper or depositor, zero, is exempt), so one stolen key never holds two roles (review L-2).
    function _requireSeparate(address s, address keyA, address keyB, address k, address d) internal pure {
        address[5] memory roles = [s, keyA, keyB, k, d];
        for (uint256 i; i < 5; ++i) {
            if (roles[i] == address(0)) continue;
            for (uint256 j = i + 1; j < 5; ++j) {
                if (roles[i] == roles[j]) revert RoleConflict(roles[i]);
            }
        }
    }

    function _requireNewSafe(address newSafe) internal view {
        if (
            !_isContract(newSafe) || newSafe == safe || newSafe == recoveryKeyA || newSafe == recoveryKeyB
                || newSafe == keeper || newSafe == depositor
        ) revert BadNewSafe(newSafe);
    }

    /// @dev Code that does not start with 0xEF. EIP-3541 forbids deploying such code, so it rules out an EIP-7702
    ///      delegated EOA (0xef0100 ‖ implementation; a single key behind it) and Base's native-asset tokens (0xef).
    function _isContract(address account) internal view returns (bool) {
        if (account.code.length == 0) return false;
        bytes1 first;
        assembly ("memory-safe") {
            let p := mload(0x40)
            extcodecopy(account, p, 0, 1)
            first := mload(p)
        }
        return first != 0xef;
    }

    function _cancelRecovery(CancelReason reason) internal {
        Recovery memory r = recovery;
        if (r.newSafe == address(0)) return;
        delete recovery;
        emit RecoveryCancelled(r.id, r.newSafe, msg.sender, reason);
    }

    function _changeSafe(address newSafe) internal {
        address old = safe;
        safe = newSafe;
        pendingSafe = address(0);
        emit SafeChanged(old, newSafe);
    }
}
