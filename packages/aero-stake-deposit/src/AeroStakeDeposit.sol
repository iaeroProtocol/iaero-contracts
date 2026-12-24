// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {
    IAeroVotingEscrow,
    IAeroVoter,
    IAeroLeafVoter,
    IAeroStakeVault,
    IMintableToken,
    IERC20View,
    ILIQToken,
    ILIQSchedule
} from "./interfaces/IDepositDeps.sol";

/// @title AeroStakeDeposit
/// @notice The iAERO deposit contract for the Aero era. A user deposits a sAERO stake or plain AERO; the stake (or a
///         new permanent stake made from the AERO) goes into the AeroStakeVault, and this contract mints iAERO and LIQ
///         by PermalockVault_V5's rules, continuing V5's LIQ halving schedule from V5's live counter.
/// @dev The vault accepts stakes only from its Safe or its `depositor` [vault:328-341]; this contract is that depositor.
///      It never keeps a stake or token between transactions, has no upgrade path, no generic call, no delegatecall,
///      no `receive`, no `onERC721Received`, and no admin function that mints. See DESIGN.md.
///      Every refusal is a specific error carrying what the user needs, and `checkStake` / `checkAeroDeposit` list
///      every issue with a stable `Reason` code and its parameters. The fix for each code is the versioned table
///      reasons/AeroStakeDeposit.reasons.v4.json (`REASONS_VERSION`). Citation keys: interfaces/IDepositDeps.sol.
contract AeroStakeDeposit {
    /*//////////////////////////////////////////////////////////////
                                 TYPES
    //////////////////////////////////////////////////////////////*/

    /// @notice Stable reason codes; append only. The instruction for each is in the reasons table of the same
    ///         `REASONS_VERSION`. Each code maps to the custom error of the same name.
    enum Reason {
        None, //                      0
        DepositsPaused, //            1  -
        DepositsClosed, //            2  -
        DepositContractReplaced, //   3  account = the vault's current depositor
        MintingNotEnabled, //         4  account = the token this contract cannot mint
        AmountTooSmall, //            5  amount, limit = minimum
        AmountTooLarge, //            6  amount, limit = maximum
        AeroBalanceTooLow, //         7  amount, limit = balance
        AeroAllowanceTooLow, //       8  amount, limit = allowance, account = the spender to approve (this contract)
        StakeNotFound, //             9  tokenId
        StakeAlreadyInVault, //      10  tokenId, account = vault
        NotStakeOwner, //            11  tokenId, account = owner
        PrimaryStake, //             12  tokenId
        AlreadyCredited, //          13  tokenId
        StakeTooSmall, //            14  tokenId, amount, limit = minimum
        StakeHasExpired, //          15  tokenId, amount, time = end
        ExpiredStakeHasVotes, //     16  tokenId, chainId, amount = booked there, time = end, readyAt (Base only)
        VoterRecordMismatch, //      17  tokenId, amount = staked, limit = committed
        VotesOnUnreachableChain, //  18  tokenId, chainId, amount = booked there
        BaseOperatorSet, //          19  tokenId, account = operator
        StakeNotApproved, //         20  tokenId, account = the spender to approve (this contract)
        LiqCapReached, //            21  -
        LiqBelowMinimum, //          22  amount = LIQ the user would get, limit = the minimum asked (execution only)
        // Appended in REASONS_VERSION 2 (review 1, 27 Oct):
        StakeInVaultNotCredited, //  23  tokenId, account = vault
        StakeSentToDepositContract, // 24 tokenId, account = this contract
        SafeCannotDeposit, //        25  account = the vault's Safe
        // Appended in REASONS_VERSION 3 (review 2, 27 Oct):
        ProtocolStakeBlocked, //     26  tokenId
        StakeIsEmpty, //             27  tokenId
        // Appended in REASONS_VERSION 4 (owner ruling 31 Oct, v2):
        StakeBelowStakeMinimum //    28  tokenId, amount, limit = minimum
    }

    /// @notice One reason a deposit would be refused, with the fields its instruction uses (unused fields are 0).
    /// @param readyAt For a Base booking: when Base's vote cooldown lets the holder remove it (0 = now).
    /// @param chainStatus For a booking (16, 18) or the Base operator (19): Aero's live status of that chain, which
    ///        decides how it can be fixed: 1 Active, 2 Paused, 3 Suspended, 4 Sunset (0 = not read).
    struct Issue {
        Reason reason;
        uint256 tokenId;
        uint256 chainId;
        uint256 amount;
        uint256 limit;
        uint256 time;
        uint256 readyAt;
        address account;
        uint8 chainStatus;
    }

    /// @param vault The deployed AeroStakeVault; every Aero address is read from it.
    /// @param predecessor The LIQ schedule this contract continues: PermalockVault_V5.
    /// @param iAero The iAERO token.
    /// @param liq The LIQ token.
    /// @param treasury Receives the 5% iAERO fee and the 20% LIQ share. [DECISION D1: immutable; approved 27 Oct]
    struct Config {
        address vault;
        address predecessor;
        address iAero;
        address liq;
        address treasury;
    }

    /*//////////////////////////////////////////////////////////////
                    CONSTANTS: V5's economics, unchanged
    //////////////////////////////////////////////////////////////*/

    /// @notice 5% of each deposit is minted as iAERO to the treasury (owner ruling 27 Oct). [V5:58]
    uint256 public constant PROTOCOL_FEE_BPS = 500;
    uint256 public constant BPS_BASE = 10_000;
    /// @notice The treasury also gets 20% of the user's LIQ. [V5:64]
    uint256 public constant TREASURY_LIQ_BPS = 2_000;
    /// @notice The LIQ rate halves every 5,000,000 LIQ minted. [V5:67]
    uint256 public constant HALVING_STEP = 5_000_000 * 1e18;
    /// @notice At most 100 halvings. [V5:515]
    uint256 public constant MAX_HALVINGS = 100;
    /// @notice 1 LIQ per iAERO before any halving; V5's live value, never changed. [V5:70, 554-559]
    uint256 public constant BASE_EMISSION_RATE = 1e18;
    /// @notice Smallest deposit, for AERO and for a stake's amount. [V5:62] A stake from here up to `MIN_STAKE_DEPOSIT`
    ///         is refused too, with its own code (28).
    uint256 public constant MIN_DEPOSIT = 1e18;
    /// @notice Smallest stake `depositStake` takes (owner ruling 31 Oct): every deposited stake must be worth the vault
    ///         keeper's clearing the leaf operators it may carry on other chains (DESIGN.md §20). `depositAero` keeps
    ///         `MIN_DEPOSIT`: a stake this contract creates has no operator.
    uint256 public constant MIN_STAKE_DEPOSIT = 5_000e18;
    /// @notice Largest plain-AERO deposit; stakes have no maximum, as in V5. [V5:63, 223]
    uint256 public constant MAX_SINGLE_LOCK = 10_000_000 * 1e18;
    /// @notice OpenZeppelin AccessControl role both tokens use for minting [iAEROToken.sol:14, LIQToken.sol:14].
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    /// @notice Version of the reason codes and of the instruction table that explains them.
    uint256 public constant REASONS_VERSION = 4;

    /*//////////////////////////////////////////////////////////////
                               IMMUTABLES
    //////////////////////////////////////////////////////////////*/

    IAeroStakeVault public immutable VAULT;
    IAeroVotingEscrow public immutable VOTING_ESCROW;
    IAeroVoter public immutable VOTER;
    IAeroLeafVoter public immutable LEAF_VOTER;
    /// @notice The Aero token the VotingEscrow stakes (`VotingEscrow.TOKEN()`).
    address public immutable AERO;
    uint256 public immutable PRIMARY_ID;
    uint256 public immutable BASE_CHAIN_ID;
    uint256 public immutable CHAIN0;
    /// @notice The LIQ schedule continued here (V5); its counter is read live on every deposit.
    ILIQSchedule public immutable PREDECESSOR;
    address public immutable iAERO;
    address public immutable LIQ;
    address public immutable treasury;

    /*//////////////////////////////////////////////////////////////
                                 STATE
    //////////////////////////////////////////////////////////////*/

    /// @notice LIQ minted by this contract (user + treasury). `totalLIQMinted()` adds the predecessor's counter.
    uint256 public liqMinted;
    /// @notice Stakes this contract has paid for, or that the Safe blocked; never paid for (again). [DECISION D9]
    ///         A later deposit contract must also check this map (DESIGN.md §12, I-5).
    mapping(uint256 tokenId => bool) public credited;
    /// @notice Stake ids the Safe blocked with `blockStakes`: that id can never be deposited here. The block follows
    ///         the id, not the AERO in it: the VPM can move a stake's AERO into a new id, so the real control is that
    ///         protocol stakes never leave the Safe or the vault. [review 2 R2-L3; review 3 R3-L1]
    mapping(uint256 tokenId => bool) public blocked;
    bool public paused;

    bool private transient _locked;

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    event StakeDeposited(
        address indexed user,
        uint256 indexed tokenId,
        uint256 amount,
        bool upgraded,
        uint256 iAeroToUser,
        uint256 iAeroToTreasury,
        uint256 liqToUser,
        uint256 liqToTreasury
    );
    event AeroDeposited(
        address indexed user,
        uint256 indexed tokenId,
        uint256 amount,
        uint256 iAeroToUser,
        uint256 iAeroToTreasury,
        uint256 liqToUser,
        uint256 liqToTreasury
    );
    /// @notice As V5 [V5:126, 760-768], on the combined counter.
    event HalvingReached(uint256 halvingIndex, uint256 totalMinted);
    event PausedSet(bool paused);
    event StraySwept(uint256 indexed tokenId);
    event StakeBlocked(uint256 indexed tokenId);
    event TokenRescued(address indexed token, uint256 amount, address indexed to);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    // Deposit refusals: one per `Reason`, same name, carrying that reason's fields.
    error DepositsPaused();
    error DepositsClosed();
    error DepositContractReplaced(address currentDepositor);
    error MintingNotEnabled(address token);
    error AmountTooSmall(uint256 amount, uint256 minimum);
    error AmountTooLarge(uint256 amount, uint256 maximum);
    error AeroBalanceTooLow(uint256 amount, uint256 balance);
    error AeroAllowanceTooLow(uint256 amount, uint256 allowance, address spender);
    error StakeNotFound(uint256 tokenId);
    error StakeAlreadyInVault(uint256 tokenId, address vault);
    error NotStakeOwner(uint256 tokenId, address owner, address caller);
    error PrimaryStake(uint256 tokenId);
    error AlreadyCredited(uint256 tokenId);
    error StakeTooSmall(uint256 tokenId, uint256 amount, uint256 minimum);
    error StakeHasExpired(uint256 tokenId, uint256 amount, uint256 endedAt);
    error ExpiredStakeHasVotes(uint256 tokenId, uint256 chainId, uint256 booked, uint256 endedAt, uint256 readyAt);
    error VoterRecordMismatch(uint256 tokenId, uint256 staked, uint256 committed);
    error VotesOnUnreachableChain(uint256 tokenId, uint256 chainId, uint256 booked);
    error BaseOperatorSet(uint256 tokenId, address operator);
    error StakeNotApproved(uint256 tokenId, address spender);
    error LiqCapReached();
    error LiqBelowMinimum(uint256 liqToUser, uint256 minLiqToUser);
    error StakeInVaultNotCredited(uint256 tokenId, address vault);
    error StakeSentToDepositContract(uint256 tokenId);
    error SafeCannotDeposit(address safe);
    error ProtocolStakeBlocked(uint256 tokenId);
    error StakeIsEmpty(uint256 tokenId);
    error StakeBelowStakeMinimum(uint256 tokenId, uint256 amount, uint256 minimum);

    // Should never happen once the checks pass; nothing moves.
    error AeroTransferShort(uint256 received, uint256 expected);
    error HandoffFailed(uint256 tokenId);
    error StakeMismatch(uint256 tokenId);
    error Reentrancy();

    // Admin.
    error NotSafe(address caller, address safe);
    error StakeNotHere(uint256 tokenId, address owner);
    error CannotBlock(uint256 tokenId, address owner);
    error NotAContract(address account);
    error TokenTransferFailed(address token);

    // Deploy-time.
    error ZeroAddress();
    error WrongChain();
    error WiringMismatch();
    error ScheduleMismatch();
    error BadDecimals();
    error BadMinterRole(address token);

    /*//////////////////////////////////////////////////////////////
                               MODIFIERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Every call goes to contracts fixed at deploy and none calls user code during a deposit (DESIGN.md §7);
    ///      the lock is defence in depth.
    modifier nonReentrant() {
        if (_locked) revert Reentrancy();
        _locked = true;
        _;
        _locked = false;
    }

    /// @dev The vault's Safe, read live, so a handover or recovery in the vault carries over. [DECISION D2]
    modifier onlySafe() {
        address s = VAULT.safe();
        if (msg.sender != s) revert NotSafe(msg.sender, s);
        _;
    }

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(Config memory c) {
        if (
            c.vault == address(0) || c.predecessor == address(0) || c.iAero == address(0) || c.liq == address(0)
                || c.treasury == address(0)
        ) revert ZeroAddress();

        IAeroStakeVault vault = IAeroStakeVault(c.vault);
        uint256 baseChainId = vault.BASE_CHAIN_ID();
        if (baseChainId != block.chainid) revert WrongChain();
        IAeroVotingEscrow ve = IAeroVotingEscrow(vault.VOTING_ESCROW());
        address voter = vault.VOTER();
        // The vault checked the same wiring at its deploy [vault:297]; checked again so a wrong `vault` cannot pass.
        if (ve.VOTER() != voter) revert WiringMismatch();
        address aero = ve.TOKEN();
        if (aero == address(0)) revert ZeroAddress();

        // Same schedule as the predecessor: same tokens, step, treasury share and base rate (owner ruling 27 Oct).
        ILIQSchedule p = ILIQSchedule(c.predecessor);
        if (p.LIQ() != c.liq || p.iAERO() != c.iAero) revert ScheduleMismatch();
        if (
            p.HALVING_STEP() != HALVING_STEP || p.TREASURY_LIQ_BPS() != TREASURY_LIQ_BPS
                || p.baseEmissionRate() != BASE_EMISSION_RATE
        ) revert ScheduleMismatch();
        // V5's constants assume 18-decimal tokens [V5:174-177].
        if (
            IMintableToken(c.iAero).decimals() != 18 || IMintableToken(c.liq).decimals() != 18
                || IERC20View(aero).decimals() != 18
        ) revert BadDecimals();
        // The minting pre-check reads this role on both tokens.
        if (IMintableToken(c.iAero).MINTER_ROLE() != MINTER_ROLE) revert BadMinterRole(c.iAero);
        if (IMintableToken(c.liq).MINTER_ROLE() != MINTER_ROLE) revert BadMinterRole(c.liq);

        VAULT = vault;
        VOTING_ESCROW = ve;
        VOTER = IAeroVoter(voter);
        LEAF_VOTER = IAeroLeafVoter(vault.LEAF_VOTER());
        AERO = aero;
        PRIMARY_ID = vault.PRIMARY_ID();
        BASE_CHAIN_ID = baseChainId;
        CHAIN0 = IAeroVoter(voter).CHAIN0();
        PREDECESSOR = p;
        iAERO = c.iAero;
        LIQ = c.liq;
        treasury = c.treasury;
    }

    /*//////////////////////////////////////////////////////////////
                                DEPOSITS
    //////////////////////////////////////////////////////////////*/

    /// @notice Deposits `amount` AERO: locks it into a new permanent stake, sends the stake to the vault, and mints
    ///         iAERO (95% to the caller, 5% to the treasury) and LIQ by V5's schedule.
    /// @dev Reverts with the first issue `checkAeroDeposit(msg.sender, amount)` reports.
    /// @param minLiqToUser Reverts if the caller would get less LIQ (a halving can land first). 0 skips the check.
    /// @return tokenId The new stake, now held by the vault.
    function depositAero(uint256 amount, uint256 minLiqToUser) external nonReentrant returns (uint256 tokenId) {
        Issue[] memory issues = _aeroIssues(msg.sender, amount);
        if (issues.length != 0) _revertWith(issues[0], msg.sender);

        address aero = AERO;
        uint256 before = IERC20View(aero).balanceOf(address(this));
        _call(aero, abi.encodeWithSelector(0x23b872dd, msg.sender, address(this), amount)); // transferFrom
        uint256 received = IERC20View(aero).balanceOf(address(this)) - before;
        if (received != amount) revert AeroTransferShort(received, amount);

        // createStake pulls exactly `amount` from this contract, takes no fee, and mints the NFT here without a
        // receiver hook [source: core/VotingEscrow.sol:186-207, 685]. `amount` <= 1e25 fits uint128.
        _call(aero, abi.encodeWithSelector(0x095ea7b3, address(VOTING_ESCROW), amount)); // approve
        tokenId = VOTING_ESCROW.createStake(uint128(amount), 0, true);
        if (VOTING_ESCROW.ownerOf(tokenId) != address(this)) revert HandoffFailed(tokenId);

        credited[tokenId] = true;
        // Operator = this contract = the vault's depositor [vault:334].
        VOTING_ESCROW.safeTransferFrom(address(this), address(VAULT), tokenId);
        _requireHeld(tokenId, amount);

        (uint256 iAeroToUser, uint256 iAeroToTreasury, uint256 liqToUser, uint256 liqToTreasury) =
            _mintFor(msg.sender, amount, minLiqToUser);
        emit AeroDeposited(msg.sender, tokenId, amount, iAeroToUser, iAeroToTreasury, liqToUser, liqToTreasury);
    }

    /// @notice Deposits the caller's stake `tokenId` (approve this contract for it first). A live decaying stake is
    ///         upgraded to permanent. The stake goes straight from the caller to the vault; this contract never owns
    ///         it. Mints on the stake's full amount, as V5 did [V5:259-314].
    /// @dev Reverts with the first issue `checkStake(tokenId, msg.sender)` reports.
    /// @param minLiqToUser Reverts if the caller would get less LIQ. 0 skips the check.
    function depositStake(uint256 tokenId, uint256 minLiqToUser) external nonReentrant {
        (Issue[] memory issues, IAeroVotingEscrow.StakedBalance memory s) = _stakeIssues(tokenId, msg.sender);
        if (issues.length != 0) _revertWith(issues[0], msg.sender);

        // [DECISION D5] Approved addresses may upgrade; the amount is unchanged and the Voter re-anchors the shape
        // [source: core/VotingEscrow.sol:313-329].
        bool upgraded = !s.isPermanent;
        if (upgraded) VOTING_ESCROW.upgradeToPermanentStake(tokenId);

        credited[tokenId] = true;
        // This contract is the ERC-721 operator, so the vault sees its depositor [OZ ERC721:128-136; vault:334]. The
        // transfer clears the approval and the stake's delegation [OZ ERC721:216-227; core/VotingEscrow.sol:629-641].
        VOTING_ESCROW.safeTransferFrom(msg.sender, address(VAULT), tokenId);
        _requireHeld(tokenId, s.amount);

        (uint256 iAeroToUser, uint256 iAeroToTreasury, uint256 liqToUser, uint256 liqToTreasury) =
            _mintFor(msg.sender, s.amount, minLiqToUser);
        emit StakeDeposited(
            msg.sender, tokenId, s.amount, upgraded, iAeroToUser, iAeroToTreasury, liqToUser, liqToTreasury
        );
    }

    /*//////////////////////////////////////////////////////////////
                                  SAFE
    //////////////////////////////////////////////////////////////*/

    /// @notice Stops (true) or resumes (false) both deposit functions.
    function setPaused(bool newPaused) external onlySafe {
        paused = newPaused;
        emit PausedSet(newPaused);
    }

    /// @notice Sends a stake this contract owns (one sent here by mistake with `transferFrom`, or minted here by a
    ///         VPM leg [source: core/VotingEscrow.sol:761-776]) into the vault. Mints nothing. [DECISION D10]
    function sweepStake(uint256 tokenId) external onlySafe nonReentrant {
        address owner = _ownerOrZero(tokenId);
        if (owner != address(this)) revert StakeNotHere(tokenId, owner);
        VOTING_ESCROW.safeTransferFrom(address(this), address(VAULT), tokenId);
        emit StraySwept(tokenId);
    }

    /// @notice Blocks protocol stake ids so that those ids can never be deposited here, even after they leave the Safe
    ///         (a signer, an old Safe after a handover): sets `blocked` and `credited` for each id. It blocks the id
    ///         only: AERO moved out of it through the VPM lands in a new id. Block-only: nothing unblocks, and it mints
    ///         and moves nothing. [review 2 R2-L3; review 3 R3-L1]
    /// @dev Review 3 R3-L2: every id must be held by the calling Safe or the vault, so a typo, a predicted id or a
    ///      stake outside the Safe and the vault can never be blocked; one bad id reverts the whole call. An id already
    ///      blocked is skipped. A user's stake sent to the vault by mistake can be blocked, so the Safe checks how a
    ///      vault-held id arrived before blocking it (review 4 R4-I2; DESIGN.md §6).
    function blockStakes(uint256[] calldata tokenIds) external onlySafe {
        for (uint256 k; k < tokenIds.length; ++k) {
            uint256 id = tokenIds[k];
            if (blocked[id]) continue;
            address owner = _ownerOrZero(id);
            if (owner != msg.sender && owner != address(VAULT)) revert CannotBlock(id, owner);
            blocked[id] = true;
            credited[id] = true;
            emit StakeBlocked(id);
        }
    }

    /// @notice Sends a token sent here by mistake to the Safe. The contract holds nothing of users' between calls.
    function rescueToken(address token, uint256 amount) external onlySafe nonReentrant {
        if (token.code.length == 0) revert NotAContract(token);
        address to = msg.sender;
        _call(token, abi.encodeWithSelector(0xa9059cbb, to, amount)); // transfer
        emit TokenRescued(token, amount, to);
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Every reason `user` cannot deposit stake `tokenId` now, in the order checked; empty means it would be
    ///         accepted. `depositStake` reverts with the first one. Look up each `reason` in the reasons table.
    function checkStake(uint256 tokenId, address user) external view returns (Issue[] memory issues) {
        (issues,) = _stakeIssues(tokenId, user);
    }

    /// @notice Every reason `user` cannot deposit `amount` AERO now; empty means it would be accepted.
    function checkAeroDeposit(address user, uint256 amount) external view returns (Issue[] memory) {
        return _aeroIssues(user, amount);
    }

    /// @notice What a deposit of `amount` AERO principal would mint now. Reverts `LiqCapReached` where the deposit
    ///         would. Does not check the deposit bounds (`MIN_DEPOSIT`, `MAX_SINGLE_LOCK`, `MIN_STAKE_DEPOSIT`):
    ///         `checkAeroDeposit` and `checkStake` do.
    function previewDeposit(uint256 amount)
        external
        view
        returns (uint256 iAeroToUser, uint256 iAeroToTreasury, uint256 liqToUser, uint256 liqToTreasury)
    {
        iAeroToTreasury = (amount * PROTOCOL_FEE_BPS) / BPS_BASE;
        iAeroToUser = amount - iAeroToTreasury;
        liqToUser = _liqFor(totalLIQMinted(), iAeroToUser);
        if (liqToUser > 0) {
            liqToUser = _capUserLiq(liqToUser);
            liqToTreasury = (liqToUser * TREASURY_LIQ_BPS) / BPS_BASE;
        }
    }

    /// @notice The schedule's counter: the predecessor's (V5's) live counter plus this contract's LIQ.
    function totalLIQMinted() public view returns (uint256) {
        return PREDECESSOR.totalLIQMinted() + liqMinted;
    }

    /// @notice LIQ for `iAeroAmount` of user iAERO at the current counter, before the supply cap. [V5:513-518]
    function calculateLIQAmount(uint256 iAeroAmount) external view returns (uint256) {
        return _liqFor(totalLIQMinted(), iAeroAmount);
    }

    /// @notice LIQ per iAERO (1e18 = 1) at the current counter. [V5:521-525]
    function getCurrentEmissionRate() external view returns (uint256) {
        return _rateAt(totalLIQMinted());
    }

    /// @notice Halvings so far, capped at 100.
    function halvings() external view returns (uint256) {
        return _halvingsAt(totalLIQMinted());
    }

    /// @notice V5-compatible name, so a later deposit contract can name this one as its predecessor.
    function baseEmissionRate() external pure returns (uint256) {
        return BASE_EMISSION_RATE;
    }

    /// @notice The admin: the vault's Safe, read live.
    function safe() external view returns (address) {
        return VAULT.safe();
    }

    /*//////////////////////////////////////////////////////////////
                             INTAKE CHECKS
    //////////////////////////////////////////////////////////////*/

    /// @dev Issues that stop both kinds of deposit.
    function _globalIssues(Issue[] memory list, address user) internal view returns (uint256 n) {
        if (paused) list[n++] = _issue(Reason.DepositsPaused, 0);
        // If the Safe moved the vault's depositor elsewhere, the vault would refuse the stake [vault:334].
        address d = VAULT.depositor();
        if (d == address(0)) {
            list[n++] = _issue(Reason.DepositsClosed, 0);
        } else if (d != address(this)) {
            Issue memory i = _issue(Reason.DepositContractReplaced, 0);
            i.account = d;
            list[n++] = i;
        }
        if (!IMintableToken(iAERO).hasRole(MINTER_ROLE, address(this))) {
            Issue memory i = _issue(Reason.MintingNotEnabled, 0);
            i.account = iAERO;
            list[n++] = i;
        }
        if (!IMintableToken(LIQ).hasRole(MINTER_ROLE, address(this))) {
            Issue memory i = _issue(Reason.MintingNotEnabled, 0);
            i.account = LIQ;
            list[n++] = i;
        }
        // Review L-4: the current Safe never deposits here; protocol stakes go into the vault directly with
        // safeTransferFrom. This only covers stakes while the current Safe holds them: once one leaves the Safe (a
        // signer, an old Safe after a handover), only `blockStakes` refuses its id (review 2 R2-L3), and AERO moved
        // to a new id is not covered at all, so protocol stakes must never leave the Safe or the vault (review 3 R3-L1).
        address s = VAULT.safe();
        if (user == s) {
            Issue memory i = _issue(Reason.SafeCannotDeposit, 0);
            i.account = s;
            list[n++] = i;
        }
    }

    function _aeroIssues(address user, uint256 amount) internal view returns (Issue[] memory list) {
        list = new Issue[](10);
        uint256 n = _globalIssues(list, user);
        if (amount < MIN_DEPOSIT || amount > MAX_SINGLE_LOCK) {
            bool small = amount < MIN_DEPOSIT;
            Issue memory i = _issue(small ? Reason.AmountTooSmall : Reason.AmountTooLarge, 0);
            i.amount = amount;
            i.limit = small ? MIN_DEPOSIT : MAX_SINGLE_LOCK;
            list[n++] = i;
        }
        uint256 balance = IERC20View(AERO).balanceOf(user);
        if (balance < amount) {
            Issue memory i = _issue(Reason.AeroBalanceTooLow, 0);
            i.amount = amount;
            i.limit = balance;
            list[n++] = i;
        }
        uint256 allowance = IERC20View(AERO).allowance(user, address(this));
        if (allowance < amount) {
            Issue memory i = _issue(Reason.AeroAllowanceTooLow, 0);
            i.amount = amount;
            i.limit = allowance;
            i.account = address(this);
            list[n++] = i;
        }
        if (_capBlocks(amount)) list[n++] = _issue(Reason.LiqCapReached, 0);
        _shrink(list, n);
    }

    /// @dev The intake checks of DESIGN.md §3 and §14, in order. Also returns the stake as read. Capacity: 5 global,
    ///      then either 1 stop, or NotStakeOwner + (one per booked chain, or 1 if expired), or NotStakeOwner +
    ///      (StakeTooSmall or StakeBelowStakeMinimum) + VoterRecordMismatch + one per booked chain + operator +
    ///      approval + cap.
    function _stakeIssues(uint256 tokenId, address user)
        internal
        view
        returns (Issue[] memory list, IAeroVotingEscrow.StakedBalance memory s)
    {
        uint256[] memory chainIds = VOTER.allocationChainIds(tokenId);
        list = new Issue[](13 + chainIds.length);
        uint256 n = _globalIssues(list, user);

        address owner = _ownerOrZero(tokenId);
        // These end the check: nothing else about the stake matters.
        Reason stop;
        if (owner == address(0)) stop = Reason.StakeNotFound;
        // #1584 already backs iAERO.
        else if (tokenId == PRIMARY_ID) stop = Reason.PrimaryStake;
        // A stake id the Safe blocked, wherever it is now (review 2 R2-L3).
        else if (blocked[tokenId]) stop = Reason.ProtocolStakeBlocked;
        // Review L-2: in the vault and paid for here, or in the vault without iAERO (a plain transfer to the vault,
        // or a stray swept in): the second needs the team.
        else if (owner == address(VAULT)) stop = credited[tokenId] ? Reason.StakeAlreadyInVault : Reason.StakeInVaultNotCredited;
        // Review L-3: sent to this contract by mistake; only the Safe's sweep moves it.
        else if (owner == address(this)) stop = Reason.StakeSentToDepositContract;
        // Never paid for twice.
        else if (credited[tokenId]) stop = Reason.AlreadyCredited;
        if (stop != Reason.None) {
            Issue memory i = _issue(stop, tokenId);
            // Codes 10, 23 and 24 name where the stake is.
            if (
                stop == Reason.StakeAlreadyInVault || stop == Reason.StakeInVaultNotCredited
                    || stop == Reason.StakeSentToDepositContract
            ) i.account = owner;
            list[n++] = i;
            _shrink(list, n);
            return (list, s);
        }
        // Only the owner turns its own stake into iAERO [V5:261]. The other checks still run, for the owner.
        if (owner != user) {
            Issue memory i = _issue(Reason.NotStakeOwner, tokenId);
            i.account = owner;
            list[n++] = i;
        }

        s = VOTING_ESCROW.staked(tokenId);

        // An expired stake cannot be upgraded [source: core/VotingEscrow.sol:318]. Its owner withdraws it once its
        // whole amount is back on CHAIN0 [source: core/VotingEscrow.sol:283-311], so every booking is an issue.
        if (!s.isPermanent && s.end <= block.timestamp) {
            // An expired stake that holds nothing (withdrawn, or drained through the VPM): `reviveStake` refills it
            // (review 2 R2-I1; review 3 R3-I2) [source: core/VotingEscrow.sol:209-234, 283-311, 914-917].
            if (s.amount == 0) {
                list[n++] = _issue(Reason.StakeIsEmpty, tokenId);
                _shrink(list, n);
                return (list, s);
            }
            bool booked;
            for (uint256 k; k < chainIds.length; ++k) {
                uint256 c = chainIds[k];
                if (c == CHAIN0) continue;
                booked = true;
                Issue memory i = _issue(Reason.ExpiredStakeHasVotes, tokenId);
                i.chainId = c;
                i.amount = VOTER.allocationChainAmounts(tokenId, c);
                i.time = s.end;
                if (c == BASE_CHAIN_ID) i.readyAt = _baseReadyAt(tokenId);
                i.chainStatus = _chainStatus(c);
                list[n++] = i;
            }
            if (!booked) {
                Issue memory i = _issue(Reason.StakeHasExpired, tokenId);
                i.amount = s.amount;
                i.time = s.end;
                list[n++] = i;
            }
            _shrink(list, n);
            return (list, s);
        }

        // V5's minimum [V5:266]; no maximum for stakes. Only for a live stake: an expired one cannot be topped up
        // [source: core/VotingEscrow.sol:241], and its fix (withdraw, deposit AERO) is above (review L-1).
        if (s.amount < MIN_DEPOSIT) {
            Issue memory i = _issue(Reason.StakeTooSmall, tokenId);
            i.amount = s.amount;
            i.limit = MIN_DEPOSIT;
            list[n++] = i;
        } else if (s.amount < MIN_STAKE_DEPOSIT) {
            // Owner ruling 31 Oct: a smaller stake is not worth the keeper's operator clears (DESIGN.md §20).
            Issue memory i = _issue(Reason.StakeBelowStakeMinimum, tokenId);
            i.amount = s.amount;
            i.limit = MIN_STAKE_DEPOSIT;
            list[n++] = i;
        }

        // The Voter books `staked - committed` onto CHAIN0 on every deposit and shape change, so a normal stake has
        // committed == amount [source: interfaces/voter/IVoter.sol:681-689; libraries/AllocationLogicLibrary.sol:333-338].
        (uint128 committed,,,) = VOTER.tokenStates(tokenId);
        if (committed != s.amount) {
            Issue memory i = _issue(Reason.VoterRecordMismatch, tokenId);
            i.amount = s.amount;
            i.limit = committed;
            list[n++] = i;
        }
        // [DECISION D3] Every booked chain must be one the vault keeper can move (review I-9.2). The set holds each
        // chain with a non-zero booking, CHAIN0 included [source: interfaces/voter/IVoter.sol:1070-1076;
        // libraries/AllocationLogicLibrary.sol:880-888]; an AllocateChain books at root at once.
        for (uint256 k; k < chainIds.length; ++k) {
            uint256 c = chainIds[k];
            if (c == CHAIN0 || _reachable(c)) continue;
            Issue memory i = _issue(Reason.VotesOnUnreachableChain, tokenId);
            i.chainId = c;
            i.amount = VOTER.allocationChainAmounts(tokenId, c);
            // Removing votes needs the chain Active or Sunset; on Base it runs in-process, so `readyAt` applies.
            i.chainStatus = _chainStatus(c);
            if (c == BASE_CHAIN_ID) i.readyAt = _baseReadyAt(tokenId);
            list[n++] = i;
        }
        // [DECISION D4] A Base leaf operator survives the transfer and can claim this stake's rewards anywhere
        // [source: voter/LeafVoter.sol:213-227, 434-436]. Base delivers in-process, so this read is complete for
        // Base; remote operators cannot be read from here and are the keeper's to clear (DESIGN.md §3.3).
        address op = LEAF_VOTER.operator(tokenId);
        if (op != address(0)) {
            Issue memory i = _issue(Reason.BaseOperatorSet, tokenId);
            i.account = op;
            // `setOperator` is refused while the chain is Paused [source: voter/Voter.sol:578].
            i.chainStatus = _chainStatus(BASE_CHAIN_ID);
            list[n++] = i;
        }
        // Needed for the upgrade and the transfer [OZ ERC721:164-168].
        if (VOTING_ESCROW.getApproved(tokenId) != address(this) && !VOTING_ESCROW.isApprovedForAll(owner, address(this)))
        {
            Issue memory i = _issue(Reason.StakeNotApproved, tokenId);
            i.account = address(this);
            list[n++] = i;
        }
        if (_capBlocks(s.amount)) list[n++] = _issue(Reason.LiqCapReached, tokenId);
        _shrink(list, n);
    }

    /// @dev Aero's live status of `chainId`. Removing votes needs Active or Sunset [source:
    ///      libraries/AllocationLogicLibrary.sol:439-444, 775]; a Suspended chain only takes `emergencyDeallocate`
    ///      once governance allows it [source: voter/Voter.sol:416-429].
    function _chainStatus(uint256 chainId) internal view returns (uint8 status) {
        (,,,,,,,,, status) = VOTER.chainStates(chainId);
    }

    /// @dev When Base's vote cooldown lets the holder vote (and so remove votes) on Base again; 0 if it already can.
    function _baseReadyAt(uint256 tokenId) internal view returns (uint256) {
        (, uint48 lastAllocated,,) = LEAF_VOTER.tokenStates(tokenId);
        uint256 readyAt = uint256(lastAllocated) + LEAF_VOTER.allocationCooldown();
        return readyAt > block.timestamp ? readyAt : 0;
    }

    /// @dev The vault keeper can message `chainId` only if it is allowed and, off Base, has a gas floor
    ///      [vault:737-739, 807-814].
    function _reachable(uint256 chainId) internal view returns (bool) {
        (bool allowed,,, uint32 minGasLimit,) = VAULT.chainLimits(chainId);
        return allowed && (chainId == BASE_CHAIN_ID || minGasLimit != 0);
    }

    /// @dev True when V5's cap rule would revert a deposit of `amount` principal: LIQ is due but none is left.
    function _capBlocks(uint256 amount) internal view returns (bool) {
        uint256 iAeroToUser = amount - (amount * PROTOCOL_FEE_BPS) / BPS_BASE;
        if (_liqFor(totalLIQMinted(), iAeroToUser) == 0) return false;
        return ILIQToken(LIQ).MAX_SUPPLY() == ILIQToken(LIQ).totalSupply();
    }

    function _issue(Reason reason, uint256 tokenId) internal pure returns (Issue memory i) {
        i.reason = reason;
        i.tokenId = tokenId;
    }

    function _shrink(Issue[] memory list, uint256 n) internal pure {
        assembly ("memory-safe") {
            mstore(list, n)
        }
    }

    /// @dev Reverts with the custom error named after the issue's reason, carrying its fields.
    function _revertWith(Issue memory i, address caller) internal pure {
        Reason r = i.reason;
        if (r == Reason.DepositsPaused) revert DepositsPaused();
        if (r == Reason.DepositsClosed) revert DepositsClosed();
        if (r == Reason.DepositContractReplaced) revert DepositContractReplaced(i.account);
        if (r == Reason.MintingNotEnabled) revert MintingNotEnabled(i.account);
        if (r == Reason.AmountTooSmall) revert AmountTooSmall(i.amount, i.limit);
        if (r == Reason.AmountTooLarge) revert AmountTooLarge(i.amount, i.limit);
        if (r == Reason.AeroBalanceTooLow) revert AeroBalanceTooLow(i.amount, i.limit);
        if (r == Reason.AeroAllowanceTooLow) revert AeroAllowanceTooLow(i.amount, i.limit, i.account);
        if (r == Reason.StakeNotFound) revert StakeNotFound(i.tokenId);
        if (r == Reason.StakeAlreadyInVault) revert StakeAlreadyInVault(i.tokenId, i.account);
        if (r == Reason.NotStakeOwner) revert NotStakeOwner(i.tokenId, i.account, caller);
        if (r == Reason.PrimaryStake) revert PrimaryStake(i.tokenId);
        if (r == Reason.AlreadyCredited) revert AlreadyCredited(i.tokenId);
        if (r == Reason.StakeTooSmall) revert StakeTooSmall(i.tokenId, i.amount, i.limit);
        if (r == Reason.StakeHasExpired) revert StakeHasExpired(i.tokenId, i.amount, i.time);
        if (r == Reason.ExpiredStakeHasVotes) {
            revert ExpiredStakeHasVotes(i.tokenId, i.chainId, i.amount, i.time, i.readyAt);
        }
        if (r == Reason.VoterRecordMismatch) revert VoterRecordMismatch(i.tokenId, i.amount, i.limit);
        if (r == Reason.VotesOnUnreachableChain) revert VotesOnUnreachableChain(i.tokenId, i.chainId, i.amount);
        if (r == Reason.BaseOperatorSet) revert BaseOperatorSet(i.tokenId, i.account);
        if (r == Reason.StakeNotApproved) revert StakeNotApproved(i.tokenId, i.account);
        if (r == Reason.StakeInVaultNotCredited) revert StakeInVaultNotCredited(i.tokenId, i.account);
        if (r == Reason.StakeSentToDepositContract) revert StakeSentToDepositContract(i.tokenId);
        if (r == Reason.SafeCannotDeposit) revert SafeCannotDeposit(i.account);
        if (r == Reason.ProtocolStakeBlocked) revert ProtocolStakeBlocked(i.tokenId);
        if (r == Reason.StakeIsEmpty) revert StakeIsEmpty(i.tokenId);
        if (r == Reason.StakeBelowStakeMinimum) revert StakeBelowStakeMinimum(i.tokenId, i.amount, i.limit);
        revert LiqCapReached(); // the only reason left a check can report
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Nothing is minted unless the vault owns and holds the stake, unchanged and permanent.
    function _requireHeld(uint256 tokenId, uint256 amount) internal view {
        if (VOTING_ESCROW.ownerOf(tokenId) != address(VAULT) || !VAULT.isHeld(tokenId)) revert HandoffFailed(tokenId);
        IAeroVotingEscrow.StakedBalance memory s = VOTING_ESCROW.staked(tokenId);
        if (s.amount != amount || !s.isPermanent) revert StakeMismatch(tokenId);
    }

    /// @dev V5's minting, in V5's order [V5:240-253, 284-296]: iAERO to the user and the treasury, then LIQ.
    function _mintFor(address user, uint256 amount, uint256 minLiqToUser)
        internal
        returns (uint256 iAeroToUser, uint256 iAeroToTreasury, uint256 liqToUser, uint256 liqToTreasury)
    {
        iAeroToTreasury = (amount * PROTOCOL_FEE_BPS) / BPS_BASE;
        iAeroToUser = amount - iAeroToTreasury;
        IMintableToken(iAERO).mint(user, iAeroToUser);
        IMintableToken(iAERO).mint(treasury, iAeroToTreasury);

        uint256 total = totalLIQMinted();
        uint256 liq = _liqFor(total, iAeroToUser);
        if (liq > 0) (liqToUser, liqToTreasury) = _mintLIQWithCapSplit(user, liq, total);
        if (liqToUser < minLiqToUser) revert LiqBelowMinimum(liqToUser, minLiqToUser);
    }

    /// @dev V5's `_mintLIQWithCapSplit` and `_updateLIQSupply` [V5:654-671, 760-768], on the combined counter.
    function _mintLIQWithCapSplit(address user, uint256 liqToUser, uint256 total)
        internal
        returns (uint256, uint256 liqToTreasury)
    {
        liqToUser = _capUserLiq(liqToUser);
        if (liqToUser == 0) return (0, 0);

        ILIQToken(LIQ).mint(user, liqToUser);
        liqToTreasury = (liqToUser * TREASURY_LIQ_BPS) / BPS_BASE;
        if (liqToTreasury > 0) ILIQToken(LIQ).mint(treasury, liqToTreasury);

        uint256 added = liqToUser + liqToTreasury;
        liqMinted += added;
        uint256 newTotal = total + added;
        if (newTotal / HALVING_STEP > total / HALVING_STEP) emit HalvingReached(newTotal / HALVING_STEP, newTotal);
        return (liqToUser, liqToTreasury);
    }

    /// @dev User + treasury must fit under MAX_SUPPLY; with no room left the deposit reverts, as V5's
    ///      `require(remaining > 0, "LIQ cap reached")` does [V5:655-660].
    function _capUserLiq(uint256 liqToUser) internal view returns (uint256) {
        uint256 remaining = ILIQToken(LIQ).MAX_SUPPLY() - ILIQToken(LIQ).totalSupply();
        if (remaining == 0) revert LiqCapReached();
        uint256 maxUserMint = (remaining * BPS_BASE) / (BPS_BASE + TREASURY_LIQ_BPS);
        return liqToUser > maxUserMint ? maxUserMint : liqToUser;
    }

    function _halvingsAt(uint256 total) internal pure returns (uint256 h) {
        h = total / HALVING_STEP;
        if (h > MAX_HALVINGS) h = MAX_HALVINGS;
    }

    function _rateAt(uint256 total) internal pure returns (uint256) {
        return BASE_EMISSION_RATE >> _halvingsAt(total);
    }

    /// @dev [V5:513-518]
    function _liqFor(uint256 total, uint256 iAeroAmount) internal pure returns (uint256) {
        return (iAeroAmount * _rateAt(total)) / 1e18;
    }

    function _ownerOrZero(uint256 tokenId) internal view returns (address owner) {
        try VOTING_ESCROW.ownerOf(tokenId) returns (address o) {
            owner = o;
        } catch {}
    }

    /// @dev Tolerates tokens that return nothing; a `false` return or a revert fails.
    function _call(address token, bytes memory data) internal {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok || (ret.length != 0 && (ret.length < 32 || abi.decode(ret, (uint256)) != 1))) {
            revert TokenTransferFailed(token);
        }
    }
}
