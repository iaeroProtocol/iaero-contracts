// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {StakedIAERO} from "./StakedIAERO.sol";
import {ISwapPolicy, SwapRoute, RouteExecutor} from "./RouteExecutor.sol";

/// @dev Morpho IOracle convention: loan-token raw units per collateral raw unit, scaled by 1e36.
/// [EXTERNAL: morpho-org/morpho-blue IOracle; verify the chosen production feed.]
interface IIAeroUsdcOracle {
    function price() external view returns (uint256);
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
    function updatedAt() external view returns (uint256);
}

/// @notice Transferable basket of staked iAERO and its accumulated USDC, for a USDC Morpho market.
/// @dev [DECISION 2026-11-02] Reinvest only current-share USDC through bounded routes. Ordinary xiAERO
///      holders still claim USDC separately; this optional compounding vault reinvests their yield.
///      [S1018-c2-01/c2-02] Entry contributes receipts AND proportional USDC, including
///      pending yield. It performs no oracle-priced exchange between basket assets.
///      A full exit retains the basket's entry ratio for the rest of that block.
///      Same-block re-entry must restore its USDC even after prior credits are paid,
///      so a flash borrower cannot recreate the shares while retaining their USDC.
///      A later block may restart an empty basket without the old ratio: no shares
///      remain, and atomic flash loans cannot span that boundary. This also avoids
///      carrying a final dust exit's rounded USDC ratio into every future issuance.
///      Redemption returns
///      proportional xiAERO and reserves a separate USDC claim: a USDC outage cannot
///      block principal redemption. These basket shares are ERC20, not ERC4626.
///      `price()` is a conservative Morpho oracle: principal at its injected market
///      price plus harvested, unreserved USDC. Unharvested rewards and direct donations
///      do not increase its price. It is valid only with the configured USDC loan asset.
contract CompoundingVault is ERC20, ERC20Permit, Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    StakedIAERO public immutable stream;
    IERC20 public immutable receipt;
    IERC20 public immutable USDC;
    IIAeroUsdcOracle public immutable underlyingOracle;
    uint8 public constant UNDERLYING_QUOTE_DECIMALS = 24; // 36 + USDC(6) - receipt(18)
    uint256 public immutable minUnderlyingQuote;
    uint256 public immutable maxUnderlyingQuote;
    uint256 public immutable maxOracleAgeSecs;
    bytes32 public immutable oracleDescriptionHash;
    bytes32 public immutable underlyingOracleCodeHash;

    // [DECISION 2026-11-02] Only the compounding shares are supported Morpho collateral.
    // Entry contributes pro-rata unconverted USDC; exits reserve it without needing a swap.
    ISwapPolicy public immutable swapPolicy;
    uint256 public totalCompoundedUSDC;
    uint256 public totalCompoundedReceipts;
    uint256 public lastPoolSupply;
    mapping(address => bool) public keepers;
    mapping(address => uint256) public keeperReadyAt;
    bool public bootstrap = true;
    uint256 public constant DELAY = 2 days;
    uint256 public constant WINDOW = 7 days;

    error NotKeeper();
    error OperationInProgress();

    event Compounded(uint256 usdcSpent, uint256 receiptsAdded);
    event KeeperSet(address indexed keeper, bool allowed);
    event KeeperQueued(address indexed keeper, uint256 executableAt);
    event BootstrapSealed();

    uint256 public accountedReceipts;
    uint256 public totalHarvested;
    uint256 public totalPaid;
    uint256 public totalContributedUSDC;
    uint256 public totalRecycledUSDC;
    uint256 public unassignedUSDC;
    uint256 public unassignedHarvestedUSDC;
    uint256 public lastPoolReceipts;
    uint256 public lastPoolUSDC;
    uint256 public lastPoolHarvestedUSDC;
    uint256 public lastEmptyBlock;
    uint256 public reservedUSDC;
    uint256 public reservedHarvestedUSDC;
    mapping(address => uint256) public claimableUSDC;

    error ZeroAmount();
    error InvalidAddress();
    error InvalidTokens();
    error InvalidOracle();
    error Slippage();
    error TransferMismatch();
    error ProtectedToken();
    error InsufficientHarvestedUSDC();
    error RecycleWindowTooShort();
    error RenounceDisabled();

    event Wrapped(address indexed sender, address indexed receiver, uint256 receipts, uint256 shares);
    event Redeemed(
        address indexed sender, address indexed receiver, uint256 shares, uint256 receipts, uint256 usdcCredit
    );
    event Harvested(uint256 amount);
    event USDCClaimed(address indexed account, address indexed receiver, uint256 amount);
    event USDCContributed(address indexed sender, uint256 amount);
    event UnassignedRecycled(uint256 amount);

    constructor(
        address stream_,
        address oracle_,
        address owner_,
        uint256 minQuote_,
        uint256 maxQuote_,
        uint256 maxAge_,
        bytes32 descriptionHash_,
        address policy_
    ) ERC20("Compounding Staked iAERO", "aXiAERO") ERC20Permit("Compounding Staked iAERO") Ownable(owner_) {
        if (stream_.code.length == 0 || oracle_.code.length == 0) revert InvalidAddress();
        stream = StakedIAERO(stream_);
        receipt = IERC20(stream_);
        USDC = stream.rewardToken();
        if (
            IERC20Metadata(stream_).decimals() != 18 || IERC20Metadata(address(stream.stakingToken())).decimals() != 18
                || IERC20Metadata(address(USDC)).decimals() != 6 || address(USDC) == stream_
        ) revert InvalidTokens();
        underlyingOracle = IIAeroUsdcOracle(oracle_);
        if (minQuote_ == 0 || maxQuote_ < minQuote_ || maxAge_ == 0 || descriptionHash_ == bytes32(0)) {
            revert InvalidOracle();
        }
        minUnderlyingQuote = minQuote_;
        maxUnderlyingQuote = maxQuote_;
        maxOracleAgeSecs = maxAge_;
        oracleDescriptionHash = descriptionHash_;
        underlyingOracleCodeHash = oracle_.codehash;
        _quote();
        if (policy_.code.length == 0) revert InvalidAddress();
        swapPolicy = ISwapPolicy(policy_);
    }

    /// @notice All USDC attributable to outstanding shares, including unharvested earnings.
    /// Reserved redemption credits belong to their recipients and are excluded.
    function pooledUSDC() public view returns (uint256) {
        return totalHarvested + totalContributedUSDC + stream.earned(address(this)) - totalPaid - totalCompoundedUSDC
            - totalRecycledUSDC - reservedUSDC - unassignedUSDC;
    }

    function previewWrap(uint256 amount) public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply != 0) return Math.mulDiv(amount, supply, accountedReceipts);
        if (lastPoolReceipts != 0 && lastEmptyBlock == block.number) {
            return Math.mulDiv(amount, lastPoolSupply, lastPoolReceipts);
        }
        return amount;
    }

    /// @notice USDC required in addition to `amount` receipts. Round upward so an
    /// entrant cannot dilute existing holders by repeatedly depositing dust.
    function previewWrapUSDC(uint256 amount) public view returns (uint256) {
        if (totalSupply() == 0) {
            return lastPoolReceipts == 0 || lastEmptyBlock != block.number
                ? 0
                : Math.mulDiv(amount, lastPoolUSDC, lastPoolReceipts, Math.Rounding.Ceil);
        }
        return Math.mulDiv(amount, pooledUSDC(), accountedReceipts, Math.Rounding.Ceil);
    }

    function wrap(uint256 amount, uint256 maxUSDC, uint256 minShares, address receiver)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 shares)
    {
        if (amount == 0) revert ZeroAmount();
        if (receiver == address(0) || receiver == address(this) || receiver == address(stream)) revert InvalidAddress();
        if (totalSupply() == 0) {
            // Yield accumulated on donated receipts before any shares existed is
            // ownerless; a first entrant cannot acquire it through the 1:1 branch.
            unassignedUSDC += pooledUSDC();
            unassignedHarvestedUSDC = totalHarvested + totalContributedUSDC - totalPaid - totalCompoundedUSDC
                - totalRecycledUSDC - reservedHarvestedUSDC;
        }
        shares = previewWrap(amount);
        uint256 usdc = previewWrapUSDC(amount);
        if (usdc > maxUSDC) revert Slippage();
        if (shares == 0 || shares < minShares) revert Slippage();
        uint256 beforeBalance = receipt.balanceOf(address(this));
        receipt.safeTransferFrom(msg.sender, address(this), amount);
        if (receipt.balanceOf(address(this)) - beforeBalance != amount) revert TransferMismatch();
        if (usdc != 0) {
            beforeBalance = USDC.balanceOf(address(this));
            USDC.safeTransferFrom(msg.sender, address(this), usdc);
            if (USDC.balanceOf(address(this)) - beforeBalance != usdc) revert TransferMismatch();
            totalContributedUSDC += usdc;
            emit USDCContributed(msg.sender, usdc);
        }
        accountedReceipts += amount;
        _mint(receiver, shares);
        emit Wrapped(msg.sender, receiver, amount, shares);
    }

    function previewRedeem(uint256 shares) public view returns (uint256 receipts, uint256 usdcCredit) {
        uint256 supply = totalSupply();
        if (supply == 0) return (0, 0);
        receipts = Math.mulDiv(accountedReceipts, shares, supply);
        usdcCredit = Math.mulDiv(pooledUSDC(), shares, supply);
    }

    /// @notice Burns the caller's shares. No USDC transfer, harvest or price oracle is required.
    function redeem(uint256 shares, uint256 minReceipts, uint256 minUSDC, address receiver)
        external
        nonReentrant
        returns (uint256 receipts, uint256 usdcCredit)
    {
        if (shares == 0) revert ZeroAmount();
        if (receiver == address(0) || receiver == address(this) || receiver == address(stream)) revert InvalidAddress();
        uint256 supply = totalSupply();
        (receipts, usdcCredit) = previewRedeem(shares);
        if (receipts < minReceipts || usdcCredit < minUSDC) revert Slippage();
        // Reserve the same proportional share of already-harvested USDC. Treating a
        // mixed harvested/pending credit as wholly harvested can transiently depress
        // the Morpho price of every remaining holder when an unrelated holder exits.
        uint256 freeHarvested = totalHarvested + totalContributedUSDC - totalPaid - totalCompoundedUSDC
            - totalRecycledUSDC - reservedHarvestedUSDC - unassignedHarvestedUSDC;
        uint256 harvestedCredit = Math.mulDiv(freeHarvested, shares, supply);
        if (shares == supply) {
            // [S1018-c2-01] Claims must not clear this within the block: that would
            // re-enable claim->rewrap inside a collateral flash loan. A subsequent
            // block has no outstanding shares and may safely start a new basket.
            lastPoolSupply = supply;
            lastPoolReceipts = accountedReceipts;
            lastPoolUSDC = usdcCredit;
            lastPoolHarvestedUSDC = harvestedCredit;
            lastEmptyBlock = block.number;
        }
        _burn(msg.sender, shares);
        accountedReceipts -= receipts;
        reservedUSDC += usdcCredit;
        reservedHarvestedUSDC += harvestedCredit;
        claimableUSDC[receiver] += usdcCredit;
        receipt.safeTransfer(receiver, receipts);
        emit Redeemed(msg.sender, receiver, shares, receipts, usdcCredit);
    }

    function harvestUSDC() external nonReentrant returns (uint256) {
        return _harvest(false);
    }

    function _harvest(bool bestEffort) private returns (uint256 amount) {
        uint256 expected = stream.earned(address(this));
        if (expected == 0) return 0;
        uint256 beforeBalance = USDC.balanceOf(address(this));
        try stream.getReward() {}
        catch (bytes memory reason) {
            if (bestEffort) return 0;
            assembly ("memory-safe") {
                revert(add(reason, 32), mload(reason))
            }
        }
        amount = USDC.balanceOf(address(this)) - beforeBalance;
        if (amount != expected) revert TransferMismatch();
        totalHarvested += amount;
        // getReward transfers all currently earned USDC, funding every redemption
        // credit that was previously backed by pending stream rewards.
        reservedHarvestedUSDC = reservedUSDC;
        unassignedHarvestedUSDC = unassignedUSDC;
        emit Harvested(amount);
    }

    function claimUSDC(address receiver) external nonReentrant returns (uint256 amount) {
        if (receiver == address(0) || receiver == address(this)) revert InvalidAddress();
        amount = claimableUSDC[msg.sender];
        if (amount == 0) revert ZeroAmount();
        _harvest(true);
        if (amount > reservedHarvestedUSDC) amount = reservedHarvestedUSDC;
        if (amount == 0) revert InsufficientHarvestedUSDC();
        claimableUSDC[msg.sender] -= amount;
        reservedUSDC -= amount;
        reservedHarvestedUSDC -= amount;
        totalPaid += amount;
        USDC.safeTransfer(receiver, amount);
        emit USDCClaimed(msg.sender, receiver, amount);
    }

    function recycleUnassignedUSDC() external nonReentrant returns (uint256 amount) {
        uint256 finish = stream.periodFinish();
        if (block.timestamp < finish && finish - block.timestamp < stream.rewardsDuration() / 2) {
            revert RecycleWindowTooShort();
        }
        _harvest(false);
        if (totalSupply() == 0) {
            unassignedUSDC += pooledUSDC();
            unassignedHarvestedUSDC = unassignedUSDC;
        }
        amount = unassignedUSDC;
        if (amount == 0) revert ZeroAmount();
        unassignedUSDC = 0;
        unassignedHarvestedUSDC = 0;
        totalRecycledUSDC += amount;
        USDC.safeTransfer(address(stream), amount);
        stream.syncSurplus();
        emit UnassignedRecycled(amount);
    }

    /// @notice Morpho oracle, for this wrapper as collateral and THIS USDC as loan token.
    /// [EXTERNAL] The underlying iAERO/USDC feed must price actual market liquidity;
    /// permanent AERO backing does not guarantee redemption of iAERO into AERO.
    function price() external view returns (uint256 value) {
        if (_reentrancyGuardEntered()) revert OperationInProgress();
        uint256 quote = _quote();
        uint256 supply = totalSupply();
        if (supply == 0) {
            if (lastPoolReceipts == 0 || lastEmptyBlock != block.number) return quote;
            return Math.mulDiv(lastPoolReceipts, quote, lastPoolSupply)
                + Math.mulDiv(lastPoolHarvestedUSDC, 1e36, lastPoolSupply);
        }
        uint256 liquid = totalHarvested + totalContributedUSDC - totalPaid - totalCompoundedUSDC - totalRecycledUSDC;
        uint256 freeUSDC = liquid - reservedHarvestedUSDC - unassignedHarvestedUSDC;
        value = Math.mulDiv(accountedReceipts, quote, supply) + Math.mulDiv(freeUSDC, 1e36, supply);
        if (value == 0) revert InvalidOracle();
    }

    /// @notice Convert only cash belonging to current shares; never reserved exit credits.
    /// Existing sweep routes are used with this vault as payer and recipient.
    function compound(uint256 amount, uint256 minIAERO, uint256 maxLossBps, SwapRoute calldata route)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 gained)
    {
        if (!keepers[msg.sender]) revert NotKeeper();
        if (totalSupply() == 0 || amount == 0 || maxLossBps > 200) revert ZeroAmount();
        _harvest(false);
        uint256 free = totalHarvested + totalContributedUSDC - totalPaid - totalCompoundedUSDC - totalRecycledUSDC
            - reservedHarvestedUSDC - unassignedHarvestedUSDC;
        if (amount > free) revert InsufficientHarvestedUSDC();
        uint256 referenceOut = Math.mulDiv(amount, 1e36, _quote());
        uint256 floor = Math.mulDiv(referenceOut, 10000 - maxLossBps, 10000);
        if (minIAERO > floor) floor = minIAERO;
        if (floor == 0) revert Slippage();
        IERC20 iaero = stream.stakingToken();
        gained = RouteExecutor.execute(swapPolicy, USDC, iaero, amount, floor, route);
        uint256 beforeReceipts = receipt.balanceOf(address(this));
        iaero.forceApprove(address(stream), gained);
        stream.stake(gained);
        iaero.forceApprove(address(stream), 0);
        if (receipt.balanceOf(address(this)) - beforeReceipts != gained) revert TransferMismatch();
        totalCompoundedUSDC += amount;
        totalCompoundedReceipts += gained;
        accountedReceipts += gained;
        emit Compounded(amount, gained);
    }

    function setKeeper(address keeper, bool allowed) external onlyOwner {
        if (keeper == address(0)) revert InvalidAddress();
        uint256 at = keeperReadyAt[keeper];
        if (allowed && !bootstrap && (at == 0 || block.timestamp < at || block.timestamp > at + WINDOW)) {
            revert NotKeeper();
        }
        delete keeperReadyAt[keeper];
        keepers[keeper] = allowed;
        emit KeeperSet(keeper, allowed);
    }

    function queueKeeper(address keeper) external onlyOwner {
        if (keeper == address(0)) revert InvalidAddress();
        keeperReadyAt[keeper] = block.timestamp + DELAY;
        emit KeeperQueued(keeper, block.timestamp + DELAY);
    }

    function sealBootstrap() external onlyOwner {
        if (!bootstrap) revert NotKeeper();
        bootstrap = false;
        emit BootstrapSealed();
    }

    function _quote() private view returns (uint256 quote) {
        if (
            address(underlyingOracle).codehash != underlyingOracleCodeHash
                || underlyingOracle.decimals() != UNDERLYING_QUOTE_DECIMALS
                || keccak256(bytes(underlyingOracle.description())) != oracleDescriptionHash
        ) revert InvalidOracle();
        uint256 at = underlyingOracle.updatedAt();
        if (at == 0 || at > block.timestamp || block.timestamp - at > maxOracleAgeSecs) revert InvalidOracle();
        quote = underlyingOracle.price();
        if (quote < minUnderlyingQuote || quote > maxUnderlyingQuote) revert InvalidOracle();
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (to == address(this)) revert ProtectedToken();
        super._update(from, to, amount);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function recoverERC20(address token, address receiver, uint256 amount) external onlyOwner nonReentrant {
        if (receiver == address(0)) revert InvalidAddress();
        if (token == address(receipt) || token == address(USDC) || token == address(this)) revert ProtectedToken();
        IERC20(token).safeTransfer(receiver, amount);
    }

    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }
}
