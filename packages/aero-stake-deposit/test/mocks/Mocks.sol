// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// Test stand-ins. Each models the behaviour of the real contract that AeroStakeDeposit relies on, with the source
// it mirrors named. The real AeroStakeVault (an exact copy, test/vendor/vault) is used with them.

interface IERC721ReceiverLike {
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata data)
        external
        returns (bytes4);
}

/// The Aero root token: a plain ERC20 (Solady: `transferFrom` spends the allowance unless it is max, returns true).
/// `shortBy` makes `transferFrom` deliver less than asked, to exercise the balance check.
contract MockAero {
    string public constant name = "Aero";
    string public constant symbol = "AERO";
    uint8 public decimals = 18;
    uint256 public totalSupply;
    uint256 public shortBy;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function setDecimals(uint8 d) external {
        decimals = d;
    }

    function setShortBy(uint256 s) external {
        shortBy = s;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) {
            require(a >= amount, "InsufficientAllowance");
            allowance[from][msg.sender] = a - amount;
        }
        uint256 delivered = amount - (shortBy > amount ? amount : shortBy);
        _move(from, to, delivered);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal {
        require(to != address(0), "ZeroAddress");
        require(balanceOf[from] >= amount, "InsufficientBalance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

/// iAERO / LIQ: OpenZeppelin ERC20 + AccessControl as in protocol/contracts/iAEROToken.sol:29-34 and
/// LIQToken.sol:29-36. `mint` needs MINTER_ROLE, a non-zero recipient and a non-zero amount; with a cap set, the
/// supply may not pass it. Records what each minter minted. `hook` lets a test re-enter from inside `mint`.
contract MockMintable {
    bytes32 public MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;

    uint8 public decimals = 18;
    uint256 public immutable cap;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(bytes32 => mapping(address => bool)) public hasRole;
    mapping(address => uint256) public mintedBy;
    address public hookTarget;
    bytes public hookData;

    constructor(uint256 cap_, address admin) {
        cap = cap_;
        hasRole[DEFAULT_ADMIN_ROLE][admin] = true;
    }

    function MAX_SUPPLY() external view returns (uint256) {
        require(cap != 0, "no cap");
        return cap;
    }

    function setDecimals(uint8 d) external {
        decimals = d;
    }

    function setMinterRoleId(bytes32 r) external {
        MINTER_ROLE = r;
    }

    function setHook(address target, bytes calldata data) external {
        hookTarget = target;
        hookData = data;
    }

    function grantRole(bytes32 role, address account) external {
        require(hasRole[DEFAULT_ADMIN_ROLE][msg.sender], "AccessControlUnauthorizedAccount");
        hasRole[role][account] = true;
    }

    function revokeRole(bytes32 role, address account) external {
        require(hasRole[DEFAULT_ADMIN_ROLE][msg.sender], "AccessControlUnauthorizedAccount");
        hasRole[role][account] = false;
    }

    function mint(address to, uint256 amount) external {
        require(hasRole[keccak256("MINTER_ROLE")][msg.sender], "AccessControlUnauthorizedAccount");
        require(to != address(0), "Mint to zero address");
        require(amount > 0, "Zero amount");
        if (cap != 0) require(totalSupply + amount <= cap, "Max supply exceeded");
        totalSupply += amount;
        balanceOf[to] += amount;
        mintedBy[msg.sender] += amount;
        if (hookTarget != address(0)) {
            (bool ok, bytes memory ret) = hookTarget.call(hookData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function burn(uint256 amount) external {
        require(amount > 0, "Zero amount");
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
    }
}

/// Root Voter stand-in: per-token committed and per-chain bookings, with the chain set kept like
/// `allocationChainIds` (non-zero bookings only, CHAIN0 included) [libraries/AllocationLogicLibrary.sol:880-888].
/// `park` is the VotingEscrow's `parkOnChain0`: books `staked - committed` onto CHAIN0 [IVoter.sol:681-689].
contract MockVoter {
    struct Point {
        int128 bias;
        int128 slope;
        uint48 ts;
        uint128 permanentStakeBalance;
    }

    uint256 public constant CHAIN0 = 0;
    address public ve;
    /// Aero ChainStatus per chain [IVoterCommon.sol:34-40]; unset reads as Active here.
    mapping(uint256 => uint8) internal _status;
    mapping(uint256 => uint128) public committedOf;
    mapping(uint256 => mapping(uint256 => uint128)) public allocationChainAmounts;
    mapping(uint256 => uint256[]) internal _chainIds;
    mapping(uint256 => uint256) public parks;

    function setVe(address v) external {
        ve = v;
    }

    function park(uint256 id, uint128 staked) external {
        require(msg.sender == ve, "NotVotingEscrow");
        parks[id]++;
        uint128 c = committedOf[id];
        if (staked > c) {
            _set(id, CHAIN0, allocationChainAmounts[id][CHAIN0] + (staked - c));
            committedOf[id] = staked;
        }
    }

    /// Test helper: moves `amount` of the token's CHAIN0 booking onto `chainId` (an allocateChains at root).
    function book(uint256 id, uint256 chainId, uint128 amount) external {
        uint128 idle = allocationChainAmounts[id][CHAIN0];
        require(idle >= amount, "InsufficientChain0Allocation");
        _set(id, CHAIN0, idle - amount);
        _set(id, chainId, allocationChainAmounts[id][chainId] + amount);
    }

    function setCommitted(uint256 id, uint128 c) external {
        committedOf[id] = c;
    }

    function setStatus(uint256 chainId, uint8 status) external {
        _status[chainId] = status;
    }

    function chainStates(uint256 chainId)
        external
        view
        returns (Point memory p, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint256, uint8)
    {
        uint8 st = _status[chainId];
        return (p, 0, 0, 0, 0, 0, 0, 0, 0, st == 0 ? 1 : st);
    }

    function allocationChainIds(uint256 id) external view returns (uint256[] memory) {
        return _chainIds[id];
    }

    function tokenStates(uint256 id) external view returns (uint128, uint48, uint48, bool) {
        return (committedOf[id], 0, 0, true);
    }

    function _set(uint256 id, uint256 chainId, uint128 amount) internal {
        allocationChainAmounts[id][chainId] = amount;
        uint256[] storage s = _chainIds[id];
        uint256 n = s.length;
        uint256 at = type(uint256).max;
        for (uint256 i; i < n; ++i) {
            if (s[i] == chainId) at = i;
        }
        if (amount == 0 && at != type(uint256).max) {
            s[at] = s[n - 1];
            s.pop();
        } else if (amount != 0 && at == type(uint256).max) {
            s.push(chainId);
        }
    }
}

/// sAERO VotingEscrow stand-in with OpenZeppelin v5 ERC721 semantics: owner, single approval (cleared on transfer),
/// operator approvals, `safeTransferFrom` calling the receiver hook with operator = msg.sender and reverting for a
/// receiver without one [OZ ERC721:115-136, 164-168, 216-227]. `createStake` and `upgradeToPermanentStake` follow
/// core/VotingEscrow.sol:186-207, 313-329. Logs every transfer.
contract MockVotingEscrow {
    struct StakedBalance {
        uint128 amount;
        uint48 end;
        bool isPermanent;
    }

    struct TransferLog {
        address from;
        address to;
        uint256 id;
        address by;
    }

    address public immutable TOKEN;
    address public VOTER;
    uint256 public tokenId;
    mapping(uint256 => address) internal _owners;
    mapping(address => uint256) public balanceOf;
    mapping(uint256 => address) internal _approved;
    mapping(address => mapping(address => bool)) public isApprovedForAll;
    mapping(uint256 => StakedBalance) internal _staked;
    TransferLog[] public transfers;
    /// When set, the next transfer of this id also changes its amount (to exercise the post-transfer check).
    uint256 public mutateId;
    uint128 public mutateTo;
    /// When set, a transfer of this id makes the stake decaying again (amount unchanged).
    uint256 public unpermId;
    /// When true, `upgradeToPermanentStake` returns without changing anything.
    bool public upgradeNoop;

    constructor(address token, address voter) {
        TOKEN = token;
        VOTER = voter;
    }

    function setVoter(address v) external {
        VOTER = v;
    }

    function setMutation(uint256 id, uint128 to) external {
        mutateId = id;
        mutateTo = to;
    }

    function setUnpermanentOnTransfer(uint256 id) external {
        unpermId = id;
    }

    function setUpgradeNoop(bool v) external {
        upgradeNoop = v;
    }

    // ---- ERC-721 ----

    function ownerOf(uint256 id) public view returns (address o) {
        o = _owners[id];
        require(o != address(0), "ERC721NonexistentToken");
    }

    function getApproved(uint256 id) external view returns (address) {
        ownerOf(id);
        return _approved[id];
    }

    function approve(address to, uint256 id) external {
        address o = ownerOf(id);
        require(msg.sender == o || isApprovedForAll[o][msg.sender], "ERC721InvalidApprover");
        _approved[id] = to;
    }

    function setApprovalForAll(address operator, bool approved) external {
        isApprovedForAll[msg.sender][operator] = approved;
    }

    function isAuthorized(address spender, uint256 id) public view returns (bool) {
        address o = _owners[id];
        return spender != address(0) && o != address(0)
            && (spender == o || isApprovedForAll[o][spender] || _approved[id] == spender);
    }

    function transferFrom(address from, address to, uint256 id) public {
        require(to != address(0), "ERC721InvalidReceiver");
        require(isAuthorized(msg.sender, id), "ERC721InsufficientApproval");
        require(_owners[id] == from, "ERC721IncorrectOwner");
        delete _approved[id];
        balanceOf[from]--;
        balanceOf[to]++;
        _owners[id] = to;
        transfers.push(TransferLog({from: from, to: to, id: id, by: msg.sender}));
        if (mutateId == id && mutateId != 0) _staked[id].amount = mutateTo;
        if (unpermId == id && unpermId != 0) {
            _staked[id].isPermanent = false;
            _staked[id].end = uint48(block.timestamp + 52 weeks);
        }
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        transferFrom(from, to, id);
        if (to.code.length > 0) {
            try IERC721ReceiverLike(to).onERC721Received(msg.sender, from, id, "") returns (bytes4 r) {
                require(r == 0x150b7a02, "ERC721InvalidReceiver");
            } catch (bytes memory reason) {
                if (reason.length == 0) revert("ERC721InvalidReceiver");
                assembly {
                    revert(add(reason, 32), mload(reason))
                }
            }
        }
    }

    function transferCount() external view returns (uint256) {
        return transfers.length;
    }

    // ---- stakes ----

    function staked(uint256 id) external view returns (StakedBalance memory) {
        return _staked[id];
    }

    function createStake(uint128 value, uint48 stakingWeeks, bool isPermanent) external returns (uint256 id) {
        require(value != 0, "ZeroAmount");
        require(!(isPermanent && stakingWeeks > 0), "StakingPeriodNotAllowed");
        uint48 end = isPermanent ? 0 : uint48((block.timestamp / 1 weeks) * 1 weeks + uint256(stakingWeeks) * 1 weeks);
        require(isPermanent || end > block.timestamp, "StakingPeriodNotInFuture");
        id = ++tokenId;
        _owners[id] = msg.sender; // `_mint`: no receiver hook
        balanceOf[msg.sender]++;
        _staked[id] = StakedBalance({amount: value, end: end, isPermanent: isPermanent});
        (bool ok, bytes memory ret) =
            TOKEN.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, address(this), value));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "SafeERC20FailedOperation");
        MockVoter(VOTER).park(id, value);
    }

    function upgradeToPermanentStake(uint256 id) external {
        require(isAuthorized(msg.sender, id), "ERC721InsufficientApproval");
        if (upgradeNoop) return;
        StakedBalance memory s = _staked[id];
        require(!s.isPermanent, "PermanentStake");
        require(s.end > block.timestamp, "StakeExpired");
        _staked[id] = StakedBalance({amount: s.amount, end: 0, isPermanent: true});
        MockVoter(VOTER).park(id, s.amount);
    }

    /// The VPM's split (`rebalanceUnderlying` with a mint leg) in one call: needs authority over `src`, takes `amount`
    /// off it and mints a NEW id with the same shape to `recipient`, without a receiver hook
    /// [core/VotingEscrow.sol:355-436, 761-776].
    function split(uint256 src, uint128 amount, address recipient) external returns (uint256 id) {
        require(isAuthorized(msg.sender, src), "ERC721InsufficientApproval");
        StakedBalance memory s = _staked[src];
        _staked[src].amount = s.amount - amount;
        id = ++tokenId;
        _owners[id] = recipient;
        balanceOf[recipient]++;
        _staked[id] = StakedBalance({amount: amount, end: s.end, isPermanent: s.isPermanent});
        MockVoter(VOTER).park(id, amount);
    }

    /// Test helper: removes a token. Aero never burns stakes; this only pins the contract's check order.
    function burnForTest(uint256 id) external {
        address o = _owners[id];
        delete _owners[id];
        delete _approved[id];
        if (o != address(0)) balanceOf[o]--;
    }

    /// Test helper: a stake that exists with a given shape and owner (as if created long ago), parked on CHAIN0.
    function mintStake(address to, uint256 id, uint128 amount, uint48 end, bool isPermanent) external {
        require(_owners[id] == address(0), "exists");
        if (id > tokenId) tokenId = id;
        _owners[id] = to;
        balanceOf[to]++;
        _staked[id] = StakedBalance({amount: amount, end: end, isPermanent: isPermanent});
        if (amount != 0) MockVoter(VOTER).park(id, amount);
    }
}

/// Base LeafVoter stand-in: `operator(id)`, `tokenStates(id)` and `allocationCooldown()`
/// [voter/LeafVoter.sol:434-436; interfaces/voter/ILeafVoter.sol:894-897, 945], and the registry the vault checks.
contract MockLeafVoter {
    address public immutable FACTORY_REGISTRY;
    uint48 public allocationCooldown = 169_200; // live Base value, 27 Oct 2026
    mapping(uint256 => address) public operator;
    mapping(uint256 => uint48) public lastAllocated;

    constructor(address registry) {
        FACTORY_REGISTRY = registry;
    }

    function setOperator(uint256 id, address op) external {
        operator[id] = op;
    }

    function setLastAllocated(uint256 id, uint48 t) external {
        lastAllocated[id] = t;
    }

    function tokenStates(uint256 id) external view returns (address, uint48, bool, uint128) {
        return (operator[id], lastAllocated[id], false, 0);
    }
}

/// PermalockVault_V5's LIQ-schedule surface [V5:58-71, 179-183] with a settable counter.
contract MockLegacyVault {
    uint256 public totalLIQMinted;
    uint256 public baseEmissionRate = 1e18;
    uint256 public HALVING_STEP = 5_000_000 * 1e18;
    uint256 public TREASURY_LIQ_BPS = 2_000;
    address public LIQ;
    address public iAERO;

    constructor(address liq, address iaero) {
        LIQ = liq;
        iAERO = iaero;
    }

    function setCounter(uint256 c) external {
        totalLIQMinted = c;
    }

    function setSchedule(uint256 rate, uint256 step, uint256 bps, address liq, address iaero) external {
        baseEmissionRate = rate;
        HALVING_STEP = step;
        TREASURY_LIQ_BPS = bps;
        LIQ = liq;
        iAERO = iaero;
    }
}

/// A contract that executes calls for its deployer: stands in for the protocol Safe.
contract SafeStandIn {
    address public immutable owner = msg.sender;

    function exec(address to, bytes calldata data) external payable returns (bytes memory) {
        require(msg.sender == owner, "owner");
        (bool ok, bytes memory ret) = to.call{value: msg.value}(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }
}

/// A vault look-alike for wiring and hand-off failure tests: configurable views, a receiver hook that accepts all.
contract FakeVault {
    address public VOTING_ESCROW;
    address public VOTER;
    address public LEAF_VOTER;
    uint256 public PRIMARY_ID = 1584;
    uint256 public BASE_CHAIN_ID;
    address public safe;
    address public depositor;
    bool public holds = true;

    constructor(address ve, address voter, address leaf, uint256 baseChainId, address safe_) {
        VOTING_ESCROW = ve;
        VOTER = voter;
        LEAF_VOTER = leaf;
        BASE_CHAIN_ID = baseChainId;
        safe = safe_;
    }

    function setDepositor(address d) external {
        depositor = d;
    }

    function setHolds(bool h) external {
        holds = h;
    }

    function setVoter(address v) external {
        VOTER = v;
    }

    function isHeld(uint256) external view returns (bool) {
        return holds;
    }

    function chainLimits(uint256 chainId) external view returns (bool, uint16, uint16, uint32, uint32) {
        return (chainId == BASE_CHAIN_ID, 0, 10_000, 0, 0);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return 0x150b7a02;
    }
}

/// A plain contract with code.
contract Dummy {}

/// PermalockVault_V5's LIQ arithmetic, ported line for line for differential tests [V5:240-241, 513-518, 654-671,
/// 760-768]. Pure: takes the counter and LIQ supply, returns what V5 would mint and its new counter.
library V5Reference {
    uint256 internal constant PROTOCOL_FEE_BPS = 500;
    uint256 internal constant BPS_BASE = 10_000;
    uint256 internal constant TREASURY_LIQ_BPS = 2_000;
    uint256 internal constant HALVING_STEP = 5_000_000 * 1e18;
    uint256 internal constant BASE_EMISSION_RATE = 1e18;

    struct Out {
        uint256 iAeroToUser;
        uint256 iAeroToTreasury;
        uint256 liqToUser;
        uint256 liqToTreasury;
        uint256 newCounter;
        bool reverts; // "LIQ cap reached"
    }

    function calculateLIQAmount(uint256 counter, uint256 iAeroAmount) internal pure returns (uint256) {
        uint256 halvings = counter / HALVING_STEP;
        if (halvings > 100) halvings = 100;
        uint256 currentRate = BASE_EMISSION_RATE >> halvings;
        return (iAeroAmount * currentRate) / 1e18;
    }

    function deposit(uint256 amount, uint256 counter, uint256 liqSupply, uint256 maxSupply)
        internal
        pure
        returns (Out memory o)
    {
        o.iAeroToTreasury = (amount * PROTOCOL_FEE_BPS) / BPS_BASE;
        o.iAeroToUser = amount - o.iAeroToTreasury;
        o.newCounter = counter;
        uint256 liqToUser = calculateLIQAmount(counter, o.iAeroToUser);
        if (liqToUser > 0) {
            uint256 remaining = maxSupply - liqSupply;
            if (remaining == 0) {
                o.reverts = true;
                return o;
            }
            uint256 denom = BPS_BASE + TREASURY_LIQ_BPS;
            uint256 maxUserMint = (remaining * BPS_BASE) / denom;
            if (liqToUser > maxUserMint) liqToUser = maxUserMint;
            if (liqToUser == 0) return o;
            o.liqToUser = liqToUser;
            o.liqToTreasury = (liqToUser * TREASURY_LIQ_BPS) / BPS_BASE;
            o.newCounter = counter + o.liqToUser + o.liqToTreasury;
        }
    }
}
