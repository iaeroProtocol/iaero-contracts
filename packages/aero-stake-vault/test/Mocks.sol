// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IVotingEscrow, IVoter} from "../src/interfaces/IAero.sol";

interface IERC721ReceiverLike {
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata data)
        external
        returns (bytes4);
}

/// A contract address with no behaviour beyond accepting ETH (stands in for a Safe).
contract Dummy {
    receive() external payable {}
}

/// A contract that rejects ETH.
contract NoEthReceiver {}

/// Minimal sAERO escrow: ERC-721 ownership, single-token approvals cleared on transfer, `safeTransferFrom` calls the
/// receiver hook with operator = msg.sender (OpenZeppelin v5 behaviour), and a VPM-only `rebalance`.
contract MockVotingEscrow {
    address public VOTER;
    mapping(uint256 => address) internal _owners;
    mapping(uint256 => address) internal _approved;
    mapping(uint256 => IVotingEscrow.StakedBalance) internal _staked;
    /// Every (tokenId, approved) pair ever set, for "no approval except the source" checks.
    uint256[] public approvalLogIds;
    address[] public approvalLogTo;

    constructor(address voter) {
        VOTER = voter;
    }

    function setVoterAddress(address voter) external {
        VOTER = voter;
    }

    function mint(address to, uint256 id, uint128 amount) external {
        _owners[id] = to;
        _staked[id] = IVotingEscrow.StakedBalance({amount: amount, end: 0, isPermanent: true});
    }

    function setStakedAmount(uint256 id, uint128 amount) external {
        _staked[id].amount = amount;
    }

    function burn(uint256 id) external {
        delete _owners[id];
        delete _approved[id];
    }

    function ownerOf(uint256 id) public view returns (address o) {
        o = _owners[id];
        require(o != address(0), "ERC721NonexistentToken");
    }

    function getApproved(uint256 id) external view returns (address) {
        ownerOf(id);
        return _approved[id];
    }

    function approve(address to, uint256 id) external {
        require(msg.sender == ownerOf(id), "ERC721InvalidApprover");
        _approved[id] = to;
        approvalLogIds.push(id);
        approvalLogTo.push(to);
    }

    function approvalLogLength() external view returns (uint256) {
        return approvalLogIds.length;
    }

    function isAuthorized(address spender, uint256 id) public view returns (bool) {
        address o = _owners[id];
        return spender != address(0) && o != address(0) && (spender == o || _approved[id] == spender);
    }

    function transferFrom(address from, address to, uint256 id) public {
        require(ownerOf(id) == from, "ERC721IncorrectOwner");
        require(isAuthorized(msg.sender, id), "ERC721InsufficientApproval");
        _owners[id] = to;
        delete _approved[id];
    }

    function safeTransferFrom(address from, address to, uint256 id) external {
        transferFrom(from, to, id);
        if (to.code.length > 0) {
            require(
                IERC721ReceiverLike(to).onERC721Received(msg.sender, from, id, "") == 0x150b7a02,
                "ERC721InvalidReceiver"
            );
        }
    }

    function staked(uint256 id) external view returns (IVotingEscrow.StakedBalance memory) {
        return _staked[id];
    }

    /// The VPM's call into the escrow: needs approval or ownership of the source, like `rebalanceUnderlying`.
    function rebalance(uint256 src, uint256 dst, uint128 amount, uint128 credited) external {
        require(isAuthorized(msg.sender, src), "ERC721InsufficientApproval");
        _staked[src].amount -= amount;
        _staked[dst].amount += credited;
    }
}

/// Root Voter stand-in: authorizes like the real one (owner or approved), records the last call, and can refund
/// part of the value to the refund recipient (to exercise re-entrancy). It books chain deltas out of CHAIN0
/// (saturating, without Aero's own checks), returns a Base DEALLOC to CHAIN0 in the same call as Aero's local leaf does,
/// and drains a chain on `emergencyDeallocate`, so the vault's events can be checked against real-looking state.
contract MockVoter {
    address constant DEALLOC = address(uint160(uint256(keccak256("DROMOS_DEALLOC_GAUGE"))));

    MockVotingEscrow public ve;
    mapping(uint256 => mapping(uint256 => uint128)) public allocationChainAmounts;
    mapping(uint256 => uint128) public committedOf;
    mapping(uint256 => IVoter.ChainStatus) public statusOf;

    bytes4 public lastSelector;
    uint256 public lastTokenId;
    uint256 public lastChainId;
    uint256 public lastLength;
    uint256 public lastGaugeLists;
    uint256 public lastGasLimit;
    address public lastRefund;
    address public lastOperator;
    uint256 public lastValue;
    uint256 public calls;
    uint256 public refundAmount;

    function setVe(MockVotingEscrow v) external {
        ve = v;
    }

    function setBooking(uint256 id, uint256 chainId, uint128 amount) external {
        allocationChainAmounts[id][chainId] = amount;
    }

    function setCommitted(uint256 id, uint128 c) external {
        committedOf[id] = c;
    }

    function setRefundAmount(uint256 a) external {
        refundAmount = a;
    }

    function setStatus(uint256 chainId, IVoter.ChainStatus s) external {
        statusOf[chainId] = s;
    }

    function tokenStates(uint256 id) external view returns (uint128, uint48, uint48, bool) {
        return (committedOf[id], 0, 0, true);
    }

    /// Same selector and ABI as `IVoter.chainStates`: 12 static words (Point + 8 uints), all zero here, then the
    /// status. Encoded by hand to keep the 10-value return off the stack.
    function chainStates(uint256 chainId) external view {
        uint256 st = uint256(statusOf[chainId]);
        assembly {
            let p := mload(0x40)
            for { let i := 0 } lt(i, 12) { i := add(i, 1) } { mstore(add(p, mul(i, 32)), 0) }
            mstore(add(p, 384), st)
            return(p, 416)
        }
    }

    modifier authorized(uint256 id) {
        require(ve.isAuthorized(msg.sender, id), "NotAuthorized");
        _;
    }

    function allocateChains(uint256 id, IVoter.ChainAllocationDispatch[] calldata d, address refund)
        external
        payable
        authorized(id)
    {
        _book(id, d);
        _record(this.allocateChains.selector, id, 0, d.length, refund);
    }

    function allocateGauges(
        uint256 id,
        uint256 chainId,
        IVoter.GaugeAllocation[] calldata g,
        uint256 gasLimit,
        address refund
    ) external payable authorized(id) {
        lastGasLimit = gasLimit;
        _returnBaseDealloc(id, chainId, g);
        _record(this.allocateGauges.selector, id, chainId, g.length, refund);
    }

    function allocate(
        uint256 id,
        IVoter.ChainAllocationDispatch[] calldata d,
        IVoter.GaugeAllocationDispatch[] calldata g,
        address refund
    ) external payable authorized(id) {
        _book(id, d);
        for (uint256 i; i < g.length; ++i) {
            _returnBaseDealloc(id, g[i].chainId, g[i].gauges);
        }
        lastGaugeLists = g.length;
        _record(this.allocate.selector, id, 0, d.length, refund);
    }

    function claimRewards(uint256 id, IVoter.ClaimRewardsParams[] calldata p, address refund)
        external
        payable
        authorized(id)
    {
        _record(this.claimRewards.selector, id, 0, p.length, refund);
    }

    function setOperator(uint256 id, uint256 chainId, address operator, uint256 gasLimit, address refund)
        external
        payable
        authorized(id)
    {
        lastOperator = operator;
        lastGasLimit = gasLimit;
        _record(this.setOperator.selector, id, chainId, 0, refund);
    }

    function emergencyDeallocate(uint256 id, uint256 chainId, uint256 gasLimit, address refund)
        external
        payable
        authorized(id)
    {
        allocationChainAmounts[id][0] += allocationChainAmounts[id][chainId];
        allocationChainAmounts[id][chainId] = 0;
        lastGasLimit = gasLimit;
        _record(this.emergencyDeallocate.selector, id, chainId, 0, refund);
    }

    function _book(uint256 id, IVoter.ChainAllocationDispatch[] calldata d) internal {
        for (uint256 i; i < d.length; ++i) {
            uint128 idle = allocationChainAmounts[id][0];
            allocationChainAmounts[id][0] = idle > d[i].delta ? idle - d[i].delta : 0;
            allocationChainAmounts[id][d[i].chainId] += d[i].delta;
        }
    }

    function _returnBaseDealloc(uint256 id, uint256 chainId, IVoter.GaugeAllocation[] calldata g) internal {
        if (chainId != block.chainid) return;
        for (uint256 i; i < g.length; ++i) {
            if (g[i].gauge != DEALLOC) continue;
            uint128 booked = allocationChainAmounts[id][chainId];
            uint128 back = g[i].allocated < booked ? g[i].allocated : booked;
            allocationChainAmounts[id][chainId] = booked - back;
            allocationChainAmounts[id][0] += back;
        }
    }

    function _record(bytes4 sel, uint256 id, uint256 chainId, uint256 len, address refund) internal {
        lastSelector = sel;
        lastTokenId = id;
        lastChainId = chainId;
        lastLength = len;
        lastRefund = refund;
        lastValue = msg.value;
        ++calls;
        if (refundAmount != 0) {
            (bool ok,) = refund.call{value: refundAmount}("");
            ok;
        }
    }
}

contract MockFactoryRegistry {
    mapping(address => uint128) public emissionCap;
    mapping(address => address) public gaugeToTarget;
    mapping(address => address) public targetToGauge;

    function setGauge(address gauge, address pool, uint128 cap) external {
        emissionCap[gauge] = cap;
        gaugeToTarget[gauge] = pool;
        targetToGauge[pool] = gauge;
    }

    function setEmissionCap(address gauge, uint128 cap) external {
        emissionCap[gauge] = cap;
    }

    function setGaugeToTarget(address gauge, address pool) external {
        gaugeToTarget[gauge] = pool;
    }

    function setTargetToGauge(address pool, address gauge) external {
        targetToGauge[pool] = gauge;
    }
}

contract MockLeafVoter {
    address public FACTORY_REGISTRY;
    mapping(address => bool) public isActivated;

    constructor(address registry) {
        FACTORY_REGISTRY = registry;
    }

    function setActivated(address gauge, bool on) external {
        isActivated[gauge] = on;
    }
}

interface IReenterTarget {
    function poke() external;
}

/// VPM stand-in. Honest mode checks the caller's authority over the source like the real module, takes `feePips`
/// (1e6 = 100%) off the top and credits the rest to the destination through the escrow (which checks the VPM's own
/// approval). The other modes model a hostile module the Safe set by mistake.
contract MockVPM {
    enum Mode {
        Honest,
        StealNft,
        Drain,
        BurnSource,
        CallBack
    }

    MockVotingEscrow public ve;
    uint256 public feePips;
    Mode public mode;
    address public attacker;
    IReenterTarget public callBack;

    bool public restricted;

    error NotRegistered();

    address public sourceApprovalSeen;
    address public primaryApprovalSeen;
    address public recipientSeen;
    uint256 public calls;

    constructor(MockVotingEscrow v) {
        ve = v;
    }

    function setFeePips(uint256 f) external {
        feePips = f;
    }

    function setMode(Mode m, address a) external {
        mode = m;
        attacker = a;
    }

    function setCallBack(IReenterTarget t) external {
        callBack = t;
    }

    function setRestricted(bool r) external {
        restricted = r;
    }

    function depositIntoNFT(IVotingEscrow.SourceDelta[] calldata sources, uint256 dst, address recipient)
        external
        returns (uint256[] memory minted)
    {
        if (restricted) revert NotRegistered();
        ++calls;
        uint256 src = sources[0].tokenId;
        uint128 amount = sources[0].amount;
        require(ve.isAuthorized(msg.sender, src), "NotApprovedByOwner");
        sourceApprovalSeen = ve.getApproved(src);
        primaryApprovalSeen = ve.getApproved(dst);
        recipientSeen = recipient;
        if (mode == Mode.StealNft) {
            ve.transferFrom(ve.ownerOf(src), attacker, src);
            return minted;
        }
        if (mode == Mode.Drain) {
            ve.rebalance(src, dst, amount, 0);
            return minted;
        }
        uint128 fee = uint128(uint256(amount) * feePips / 1e6);
        ve.rebalance(src, dst, amount, amount - fee);
        if (mode == Mode.BurnSource) ve.burn(src);
        if (mode == Mode.CallBack) callBack.poke();
    }
}

/// A keeper contract that tries to re-enter the vault whenever it receives ETH or is poked.
contract ReentrantKeeper {
    address public vault;
    uint256 public tokenId;
    bytes public lastError;
    bool public reentered;

    function setVault(address v, uint256 id) external {
        vault = v;
        tokenId = id;
    }

    function act(bytes calldata data) external payable {
        (bool ok, bytes memory ret) = vault.call{value: msg.value}(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function _tryReenter() internal {
        (bool ok, bytes memory ret) = vault.call(abi.encodeWithSignature("reanchor(uint256)", tokenId));
        if (ok) reentered = true;
        else lastError = ret;
    }

    function poke() external {
        _tryReenter();
    }

    receive() external payable {
        _tryReenter();
    }
}

contract MockERC20 {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

contract MockNoReturnERC20 {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function transfer(address to, uint256 a) external {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
    }
}

contract MockFalseERC20 {
    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }
}

contract MockERC721 {
    mapping(uint256 => address) public ownerOf;

    function mint(address to, uint256 id) external {
        ownerOf[id] = to;
    }

    function transferFrom(address from, address to, uint256 id) external {
        require(ownerOf[id] == from && msg.sender == from, "not owner");
        ownerOf[id] = to;
    }
}
