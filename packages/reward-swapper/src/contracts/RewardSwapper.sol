// contracts/RewardSwapper.sol
// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/* ----------------------------- Router interfaces -------------------------- */
interface IAeroRouter {
    struct Route { address from; address to; bool stable; address factory; }
    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        Route[] calldata routes,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts);
}

interface IUniV3Router {
    // Base SwapRouter02 struct (No deadline)
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }
    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

/* ---------------------------------- WETH ---------------------------------- */
interface IWETH is IERC20 {
    function deposit() external payable;
    function withdraw(uint256) external;
}

/* --------------------------------- Permit2 -------------------------------- */
interface IPermit2 {
    struct TokenPermissions {
        address token;
        uint256 amount;
    }
    struct PermitSingle {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
        address spender;
    }
    function permit(
        address owner,
        PermitSingle calldata permitSingle,
        bytes calldata signature
    ) external;
    function transferFrom(
        address from,
        address to,
        uint160 amount,
        address token
    ) external;
}

/* ---------------------------- RewardSwapper core -------------------------- */
contract RewardSwapper is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    enum RouterKind { AERODROME, UNIV3, AGGREGATOR }

    address public aeroRouter;
    address public aeroFactory;
    address public uniV3Router;
    address public agg0x;
    address public agg1inch;
    address public aggOdos;
    address public permit2;
    address public aggAllowanceHolder; 

    IWETH   public weth;

    mapping(address => bool) public callers;
    mapping(address => bool) public allowedOutToken;
    mapping(address => uint256) public dustFloor;
    mapping(address => mapping(bytes4 => bool)) public allowedSelectors;
    
    uint256 public constant MAX_STEPS = 32;

    event CallersSet(address indexed who, bool allowed);
    event RoutersSet(address aero, address factory, address uniV3, address zrx, address oneInch, address odos);
    event Permit2Set(address permit2);
    event WETHSet(address weth);
    event AllowedOutTokenSet(address indexed token, bool allowed);
    event DustFloorSet(address indexed token, uint256 minAmount);
    event AllowedSelectorSet(address indexed router, bytes4 indexed selector, bool allowed);
    event SwapExecuted(uint8 kind, address indexed tokenIn, address indexed outToken, uint256 inAmt, uint256 outAmt);
    event PlanExecuted(address indexed caller, address indexed recipient, uint256 steps, uint256 totalOutAmt);

    modifier onlyCaller() { require(msg.sender == owner() || callers[msg.sender], "not allowed"); _; }

    constructor(address[] memory _allowedOutTokens) Ownable(msg.sender) {
        for (uint256 i = 0; i < _allowedOutTokens.length; i++) {
            allowedOutToken[_allowedOutTokens[i]] = true;
            emit AllowedOutTokenSet(_allowedOutTokens[i], true);
        }
    }

    /* --------------------------------- Admin -------------------------------- */
    function setCallers(address[] calldata who, bool allowed) external onlyOwner {
        for (uint256 i = 0; i < who.length; i++) { callers[who[i]] = allowed; emit CallersSet(who[i], allowed); }
    }

    function setAggAllowanceHolder(address _holder) external onlyOwner {
        aggAllowanceHolder = _holder;
    }

    function setRouters(
        address _aeroRouter,
        address _aeroFactory,
        address _uniV3Router,
        address _agg0x,
        address _agg1inch,
        address _aggOdos
    ) external onlyOwner {
        require(_aeroRouter != address(0) && _aeroFactory != address(0) && _uniV3Router != address(0), "core routers=0");
        aeroRouter = _aeroRouter;
        aeroFactory = _aeroFactory;
        uniV3Router = _uniV3Router;
        agg0x = _agg0x;
        agg1inch = _agg1inch;
        aggOdos = _aggOdos;
        emit RoutersSet(_aeroRouter, _aeroFactory, _uniV3Router, _agg0x, _agg1inch, _aggOdos);
    }

    function setPermit2(address _permit2) external onlyOwner {
        require(_permit2 != address(0), "permit2=0");
        permit2 = _permit2;
        emit Permit2Set(_permit2);
    }

    function setWETH(address _weth) external onlyOwner {
        require(_weth != address(0), "weth=0");
        weth = IWETH(_weth);
        emit WETHSet(_weth);
    }

    function setAllowedOutTokens(address[] calldata tokens, bool allowed) external onlyOwner {
        for (uint256 i = 0; i < tokens.length; i++) {
            require(tokens[i] != address(0), "token=0");
            allowedOutToken[tokens[i]] = allowed;
            emit AllowedOutTokenSet(tokens[i], allowed);
        }
    }

    function setDustFloors(address[] calldata tokens, uint256[] calldata mins) external onlyOwner {
        require(tokens.length == mins.length, "len mismatch");
        for (uint256 i = 0; i < tokens.length; i++) {
            require(tokens[i] != address(0), "token=0");
            dustFloor[tokens[i]] = mins[i];
            emit DustFloorSet(tokens[i], mins[i]);
        }
    }

    function setAllowedSelectors(
        address router,
        bytes4[] calldata selectors,
        bool allowed
    ) external onlyOwner {
        require(router != address(0), "router=0");
        for (uint256 i = 0; i < selectors.length; i++) {
            allowedSelectors[router][selectors[i]] = allowed;
            emit AllowedSelectorSet(router, selectors[i], allowed);
        }
    }

    /* --------------------------------- Types -------------------------------- */
    struct Step {
        RouterKind kind;
        address    tokenIn;
        address    outToken;
        bool       useAll;
        uint256    amountIn;
        uint256    quotedIn;
        uint256    quotedOut;
        uint16     slippageBps;
        bytes      data;
    }

    struct PullStep {
        RouterKind kind;
        address    tokenIn;
        address    outToken;
        bool       useAll;
        uint256    amountIn;
        uint256    quotedIn;
        uint256    quotedOut;
        uint16     slippageBps;
        bytes      data;
        bool       viaPermit2;
        bytes      permitSig;
        uint256    permitAmount;
        uint256    permitDeadline;
        uint256    permitNonce;
    }

    struct ExecOpts { uint256 minTotalOut; bool allowPartial; }

    /* ---------------------- Plan: tokens already in contract ---------------- */
    function executePlan(Step[] calldata plan, address recipient)
        external
        onlyCaller
        returns (uint256 totalOut)
    {
        return executePlanAdvanced(plan, recipient, ExecOpts({ minTotalOut: 0, allowPartial: false }));
    }

    function executePlanAdvanced(Step[] calldata plan, address recipient, ExecOpts memory opts)
        public nonReentrant onlyCaller returns (uint256 totalOut)
    {
        require(recipient != address(0) && recipient != address(this), "recipient");
        require(plan.length > 0, "empty plan");
        require(plan.length <= MAX_STEPS, "plan too long");
        for (uint256 i = 0; i < plan.length; i++) {
            if (opts.allowPartial) { (bool ok, uint256 out) = _executeOneTry(plan[i], recipient); if (ok) totalOut += out; }
            else { totalOut += _executeOne(plan[i], recipient); }
        }
        if (opts.minTotalOut > 0) require(totalOut >= opts.minTotalOut, "total slippage");
        emit PlanExecuted(msg.sender, recipient, plan.length, totalOut);
    }

    /* ------------------- Plan: pull tokens from msg.sender ------------------ */

    function executePlanFromCaller(PullStep[] calldata plan, address recipient)
        external returns (uint256 totalOut)
    {
        return executePlanFromCallerAdvanced(plan, recipient, ExecOpts({ minTotalOut: 0, allowPartial: false }));
    }

    function executePlanFromCallerAdvanced(PullStep[] calldata plan, address recipient, ExecOpts memory opts)
        public nonReentrant returns (uint256 totalOut)
    {
        require(recipient != address(0) && recipient != address(this), "recipient");
        require(plan.length > 0, "empty plan");
        require(plan.length <= MAX_STEPS, "plan too long");
        address owner_ = msg.sender;
        for (uint256 i = 0; i < plan.length; i++) {
            PullStep calldata s = plan[i];
            require(allowedOutToken[s.outToken], "outToken !allowed");

            uint256 pullAmt = s.useAll ? IERC20(s.tokenIn).balanceOf(owner_) : s.amountIn;
            if (pullAmt == 0) continue;
            uint256 floor = dustFloor[s.tokenIn];
            if (floor > 0 && pullAmt < floor) continue;

            uint256 balBefore = IERC20(s.tokenIn).balanceOf(address(this));
            if (s.viaPermit2) {
                require(permit2 != address(0), "permit2=0");
                require(pullAmt <= type(uint160).max, "Permit2: amount too large");
                IPermit2(permit2).permit(
                    owner_,
                    IPermit2.PermitSingle({ permitted: IPermit2.TokenPermissions({ token: s.tokenIn, amount: s.permitAmount }),
                                            nonce: s.permitNonce, deadline: s.permitDeadline, spender: address(this) }),
                    s.permitSig
                );
                IPermit2(permit2).transferFrom(owner_, address(this), uint160(pullAmt), s.tokenIn);
            } else {
                IERC20(s.tokenIn).safeTransferFrom(owner_, address(this), pullAmt);
            }
            uint256 actualReceived = IERC20(s.tokenIn).balanceOf(address(this)) - balBefore;
            if (actualReceived == 0) continue;

            Step memory step = Step({
                kind: s.kind,
                tokenIn: s.tokenIn,
                outToken: s.outToken,
                useAll: false,
                amountIn: actualReceived,
                quotedIn: s.quotedIn,
                quotedOut: s.quotedOut,
                slippageBps: s.slippageBps,
                data: s.data
            });
            if (opts.allowPartial) { (bool ok, uint256 out) = _executeOneTry(step, recipient); if (ok) totalOut += out; }
            else { totalOut += _executeOne(step, recipient); }
        }
        if (opts.minTotalOut > 0) require(totalOut >= opts.minTotalOut, "total slippage");
        emit PlanExecuted(msg.sender, recipient, plan.length, totalOut);
    }

    /* ------------------- Plan: wrap ETH from msg.value then swap ------------- */
    
    // [FIX] onlyCaller added (Critical Fix Verified)
    function executePlanFromCallerWithETH(PullStep[] calldata plan, address recipient)
        external payable nonReentrant onlyCaller returns (uint256 totalOut)
    {
        require(address(weth) != address(0), "weth=0");
        require(recipient != address(0) && recipient != address(this), "recipient");
        if (msg.value > 0) { weth.deposit{value: msg.value}(); }
        require(plan.length > 0, "empty plan");
        require(plan.length <= MAX_STEPS, "plan too long");
        for (uint256 i = 0; i < plan.length; i++) {
            PullStep calldata s = plan[i];
            require(allowedOutToken[s.outToken], "outToken !allowed");
            uint256 useAmt = s.useAll ? IERC20(s.tokenIn).balanceOf(address(this)) : s.amountIn;
            if (useAmt == 0) continue;
            uint256 floor = dustFloor[s.tokenIn];
            if (floor > 0 && useAmt < floor) continue;

            Step memory step = Step({
                kind: s.kind,
                tokenIn: s.tokenIn,
                outToken: s.outToken,
                useAll: false,
                amountIn: useAmt,
                quotedIn: s.quotedIn,
                quotedOut: s.quotedOut,
                slippageBps: s.slippageBps,
                data: s.data
            });
            totalOut += _executeOne(step, recipient);
        }
        emit PlanExecuted(msg.sender, recipient, plan.length, totalOut);
    }

    // [FIX] onlyCaller added (Critical Fix Verified)
    function executePlanFromCallerWithETHAdvanced(
        PullStep[] calldata plan,
        address recipient,
        ExecOpts memory opts
    ) external payable nonReentrant onlyCaller returns (uint256 totalOut) {
        require(address(weth) != address(0), "weth=0");
        require(recipient != address(0) && recipient != address(this), "recipient");
        require(plan.length > 0, "empty plan");
        require(plan.length <= MAX_STEPS, "plan too long");
        uint256 preW = weth.balanceOf(address(this));
        if (msg.value > 0) { weth.deposit{value: msg.value}(); }

        for (uint256 i = 0; i < plan.length; i++) {
            PullStep calldata s = plan[i];
            require(allowedOutToken[s.outToken], "outToken !allowed");
            uint256 useAmt = s.useAll ? IERC20(s.tokenIn).balanceOf(address(this)) : s.amountIn;
            if (useAmt == 0) continue;
            uint256 floor = dustFloor[s.tokenIn];
            if (floor > 0 && useAmt < floor) continue;

            Step memory step = Step({
                kind: s.kind,
                tokenIn: s.tokenIn,
                outToken: s.outToken,
                useAll: false,
                amountIn: useAmt,
                quotedIn: s.quotedIn,
                quotedOut: s.quotedOut,
                slippageBps: s.slippageBps,
                data: s.data
            });
            if (opts.allowPartial) { (bool ok, uint256 out) = _executeOneTry(step, recipient); if (ok) totalOut += out; }
            else { totalOut += _executeOne(step, recipient); }
        }
        if (opts.minTotalOut > 0) require(totalOut >= opts.minTotalOut, "total slippage");
        
        uint256 postW = weth.balanceOf(address(this));
        if (postW > preW) {
            uint256 excess = postW - preW;
            weth.withdraw(excess);
            (bool ok, ) = payable(msg.sender).call{value: excess}("");
            require(ok, "refund fail");
        }

        emit PlanExecuted(msg.sender, recipient, plan.length, totalOut);
    }

    /* ----------------------------- Internal core ---------------------------- */

    function _executeOne(Step memory s, address recipient) internal returns (uint256 outAmt) {
        require(allowedOutToken[s.outToken], "outToken !allowed");
        require(s.tokenIn != s.outToken, "self-swap");
        require(s.slippageBps <= 10_000, "slip>100%");

        uint256 inAmt = s.useAll ? IERC20(s.tokenIn).balanceOf(address(this)) : s.amountIn;
        if (inAmt == 0) return 0;
        uint256 floor = dustFloor[s.tokenIn]; if (floor > 0 && inAmt < floor) return 0;
        require(s.quotedIn > 0 && s.quotedOut > 0, "bad quote");
        uint256 minQuotedIn = (inAmt * 9500) / 10_000;
        uint256 maxQuotedIn = (inAmt * 10500) / 10_000;
        require(s.quotedIn >= minQuotedIn && s.quotedIn <= maxQuotedIn, "quotedIn mismatch");

        uint256 expectedOut = (s.quotedOut * inAmt) / s.quotedIn;
        uint256 minOut = (expectedOut * (10_000 - s.slippageBps)) / 10_000;
        uint256 beforeOut = IERC20(s.outToken).balanceOf(address(this));
        
        address routerUsed;
        if (s.kind == RouterKind.AERODROME) {
            require(aeroRouter != address(0), "aeroRouter=0");
            routerUsed = aeroRouter;
            IAeroRouter.Route[] memory routes = abi.decode(s.data, (IAeroRouter.Route[]));
            IERC20(s.tokenIn).forceApprove(aeroRouter, inAmt);
            IAeroRouter(aeroRouter).swapExactTokensForTokens(inAmt, minOut, routes, address(this), block.timestamp);
        } else if (s.kind == RouterKind.UNIV3) {
            require(uniV3Router != address(0), "uniV3Router=0");
            routerUsed = uniV3Router;
            bytes memory path = abi.decode(s.data, (bytes));
            IERC20(s.tokenIn).forceApprove(uniV3Router, inAmt);
            IUniV3Router(uniV3Router).exactInput(
                IUniV3Router.ExactInputParams({
                    path: path,
                    recipient: address(this),
                    amountIn: inAmt,
                    amountOutMinimum: minOut
                })
            );
        } else {
            (address router, bytes memory callData) = abi.decode(s.data, (address, bytes));
            require(router == agg0x || router == agg1inch || router == aggOdos, "router !whitelisted");
            require(callData.length >= 4, "callData too short");
            bytes4 selector; assembly { selector := mload(add(callData, 32)) }
            require(allowedSelectors[router][selector], "selector !whitelisted");
            
            // [FIX] 0x v2 Support: Use AllowanceHolder if set, otherwise fallback to router
            address spender = (aggAllowanceHolder != address(0) && router == agg0x) ? aggAllowanceHolder : router;
            routerUsed = spender; // Ensure we reset the correct address (spender)

            IERC20(s.tokenIn).forceApprove(spender, inAmt);
            (bool ok, ) = router.call{value: 0}(callData);
            require(ok, "agg swap fail");
        }

        // [FIX] Reset allowance (Medium Audit Fix)
        if (routerUsed != address(0)) {
            IERC20(s.tokenIn).forceApprove(routerUsed, 0);
        }

        uint256 afterOut = IERC20(s.outToken).balanceOf(address(this));
        outAmt = afterOut - beforeOut;
        require(outAmt >= minOut, "slippage");
        IERC20(s.outToken).safeTransfer(recipient, outAmt);
        emit SwapExecuted(uint8(s.kind), s.tokenIn, s.outToken, inAmt, outAmt);
    }

    function _executeOneTry(Step memory s, address recipient) internal returns (bool ok, uint256 outAmt) {
        uint256 inAmt = s.useAll ? IERC20(s.tokenIn).balanceOf(address(this)) : s.amountIn;
        if (inAmt == 0) return (false, 0);
        uint256 floor = dustFloor[s.tokenIn];
        if (floor > 0 && inAmt < floor) return (false, 0);
        if (!(allowedOutToken[s.outToken]) || s.quotedIn == 0 || s.quotedOut == 0 || s.slippageBps > 10_000 || s.tokenIn == s.outToken) return (false, 0);
        uint256 minQuotedIn = (inAmt * 9500) / 10_000; uint256 maxQuotedIn = (inAmt * 10500) / 10_000;
        if (!(s.quotedIn >= minQuotedIn && s.quotedIn <= maxQuotedIn)) return (false, 0);

        uint256 expectedOut = (s.quotedOut * inAmt) / s.quotedIn;
        uint256 minOut = (expectedOut * (10_000 - s.slippageBps)) / 10_000;
        uint256 beforeOut = IERC20(s.outToken).balanceOf(address(this));
        
        address routerUsed;
        if (s.kind == RouterKind.AERODROME) {
            if (aeroRouter == address(0)) return (false, 0);
            IAeroRouter.Route[] memory routes = abi.decode(s.data, (IAeroRouter.Route[]));
            
            if (!_tryApprove(s.tokenIn, aeroRouter, inAmt)) return (false, 0);
            routerUsed = aeroRouter;

            try IAeroRouter(aeroRouter).swapExactTokensForTokens(inAmt, minOut, routes, address(this), block.timestamp) {
            } catch {
                IERC20(s.tokenIn).forceApprove(aeroRouter, 0);
                return (false, 0);
            }
        } else if (s.kind == RouterKind.UNIV3) {
            if (uniV3Router == address(0)) return (false, 0);
            bytes memory path = abi.decode(s.data, (bytes));
            
            if (!_tryApprove(s.tokenIn, uniV3Router, inAmt)) return (false, 0);
            routerUsed = uniV3Router;

            try IUniV3Router(uniV3Router).exactInput(
                IUniV3Router.ExactInputParams({
                    path: path,
                    recipient: address(this),
                    amountIn: inAmt,
                    amountOutMinimum: minOut
                })
            ) {
            } catch {
                IERC20(s.tokenIn).forceApprove(uniV3Router, 0);
                return (false, 0);
            }
        } else {
            (address router, bytes memory callData) = abi.decode(s.data, (address, bytes));
            if (!(router == agg0x || router == agg1inch || router == aggOdos)) return (false, 0);
            if (callData.length < 4) return (false, 0);
            bytes4 selector; assembly { selector := mload(add(callData, 32)) }
            if (!allowedSelectors[router][selector]) return (false, 0);
            
            // [FIX] 0x v2 Support
            address spender = (aggAllowanceHolder != address(0) && router == agg0x) ? aggAllowanceHolder : router;
            
            if (!_tryApprove(s.tokenIn, spender, inAmt)) return (false, 0);
            routerUsed = spender; // Use spender for reset

            (bool okCall, ) = router.call{value: 0}(callData);
            if (!okCall) { 
                IERC20(s.tokenIn).forceApprove(spender, 0); 
                return (false, 0);
            }
        }

        // [FIX] Reset allowance (Medium Audit Fix)
        if (routerUsed != address(0)) {
            IERC20(s.tokenIn).forceApprove(routerUsed, 0);
        }

        uint256 afterOut = IERC20(s.outToken).balanceOf(address(this));
        outAmt = afterOut - beforeOut;
        if (outAmt < minOut) return (false, 0);
        IERC20(s.outToken).safeTransfer(recipient, outAmt);
        emit SwapExecuted(uint8(s.kind), s.tokenIn, s.outToken, inAmt, outAmt);
        return (true, outAmt);
    }

    function _tryApprove(address token, address spender, uint256 amount) internal returns (bool) {
        (bool success, bytes memory ret) = token.call(abi.encodeWithSelector(IERC20.approve.selector, spender, amount));
        if (success && (ret.length == 0 || abi.decode(ret, (bool)))) {
            return true;
        }
        (success, ret) = token.call(abi.encodeWithSelector(IERC20.approve.selector, spender, 0));
        if (!success || (ret.length > 0 && !abi.decode(ret, (bool)))) {
            return false;
        }
        (success, ret) = token.call(abi.encodeWithSelector(IERC20.approve.selector, spender, amount));
        if (success && (ret.length == 0 || abi.decode(ret, (bool)))) {
            return true;
        }
        return false;
    }

    /* -------------------------------- Views & Utils ------------------------- */
    function isAllowedSelector(address router, bytes4 selector) external view returns (bool) {
        return allowedSelectors[router][selector];
    }

    function getAllowedSelectors(address router, bytes4[] calldata selectors) external view returns (bool[] memory ok) {
        ok = new bool[](selectors.length);
        for (uint256 i=0;i<selectors.length;i++) ok[i] = allowedSelectors[router][selectors[i]];
    }

    function rescueERC20(address token, address to, uint256 amount) external onlyOwner {
        require(to != address(0), "to=0");
        IERC20(token).safeTransfer(to, amount);
    }

    receive() external payable {}
}