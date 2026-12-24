// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RewardSwapper} from "src/contracts/RewardSwapper.sol";

contract MockToken is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory name_, string memory symbol_, uint8 dec_) ERC20(name_, symbol_) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockWETH is MockToken {
    constructor() MockToken("Wrapped Ether", "WETH", 18) {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "eth fail");
    }
}

contract MockAggregator {
    uint256 public outAmount;
    bool public shouldRevert;

    function setOutAmount(uint256 amt) external {
        outAmount = amt;
    }

    function setShouldRevert(bool v) external {
        shouldRevert = v;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn) external {
        require(!shouldRevert, "mock agg revert");
        require(IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn), "pull fail");
        require(IERC20(tokenOut).transfer(msg.sender, outAmount), "push fail");
    }
}

contract RewardSwapperUnitTest is Test {
    RewardSwapper internal swapper;
    MockToken internal tokenIn;
    MockToken internal usdc;
    MockWETH internal weth;
    MockAggregator internal agg;

    address internal caller = address(0xCAFE);
    address internal recipient = address(0xBEEF);
    address internal stranger = address(0xBAD);

    function setUp() public {
        tokenIn = new MockToken("Reward", "RWD", 18);
        usdc = new MockToken("USD Coin", "USDC", 6);
        weth = new MockWETH();
        agg = new MockAggregator();

        address[] memory allowedOuts = new address[](1);
        allowedOuts[0] = address(usdc);
        swapper = new RewardSwapper(allowedOuts);

        swapper.setRouters(
            address(0x1001),
            address(0x1002),
            address(0x1003),
            address(agg),
            address(0),
            address(0)
        );
        swapper.setWETH(address(weth));

        bytes4[] memory sels = new bytes4[](1);
        sels[0] = MockAggregator.swap.selector;
        swapper.setAllowedSelectors(address(agg), sels, true);

        address[] memory callers = new address[](1);
        callers[0] = caller;
        swapper.setCallers(callers, true);

        usdc.mint(address(agg), 1_000_000e6);
    }

    function test_constructorSetsAllowedOutToken() public view {
        assertTrue(swapper.allowedOutToken(address(usdc)));
        assertFalse(swapper.allowedOutToken(address(tokenIn)));
    }

    function test_executePlanRequiresCaller() public {
        RewardSwapper.Step[] memory plan = new RewardSwapper.Step[](1);
        plan[0] = RewardSwapper.Step({
            kind: RewardSwapper.RouterKind.AGGREGATOR,
            tokenIn: address(tokenIn),
            outToken: address(usdc),
            useAll: true,
            amountIn: 0,
            quotedIn: 1e18,
            quotedOut: 100e6,
            slippageBps: 100,
            data: abi.encode(address(agg), abi.encodeWithSelector(MockAggregator.swap.selector, address(tokenIn), address(usdc), 1e18))
        });

        vm.prank(stranger);
        vm.expectRevert(bytes("not allowed"));
        swapper.executePlan(plan, recipient);
    }

    function test_executePlanWithETHRequiresCaller() public {
        vm.deal(stranger, 1 ether);
        RewardSwapper.PullStep[] memory plan = new RewardSwapper.PullStep[](0);

        vm.prank(stranger);
        vm.expectRevert(bytes("not allowed"));
        swapper.executePlanFromCallerWithETH{value: 1 ether}(plan, stranger);
    }

    function test_executePlanViaAggregator() public {
        tokenIn.mint(address(swapper), 10e18);
        agg.setOutAmount(250e6);

        bytes memory cd = abi.encodeWithSelector(
            MockAggregator.swap.selector,
            address(tokenIn),
            address(usdc),
            10e18
        );
        RewardSwapper.Step[] memory plan = new RewardSwapper.Step[](1);
        plan[0] = RewardSwapper.Step({
            kind: RewardSwapper.RouterKind.AGGREGATOR,
            tokenIn: address(tokenIn),
            outToken: address(usdc),
            useAll: true,
            amountIn: 0,
            quotedIn: 10e18,
            quotedOut: 250e6,
            slippageBps: 100,
            data: abi.encode(address(agg), cd)
        });

        vm.prank(caller);
        uint256 out = swapper.executePlan(plan, recipient);
        assertEq(out, 250e6);
        assertEq(usdc.balanceOf(recipient), 250e6);
        assertEq(tokenIn.balanceOf(address(swapper)), 0);
    }

    function test_executePlanEnforcesSlippageFloor() public {
        tokenIn.mint(address(swapper), 10e18);
        agg.setOutAmount(200e6);

        bytes memory cd = abi.encodeWithSelector(
            MockAggregator.swap.selector,
            address(tokenIn),
            address(usdc),
            10e18
        );
        RewardSwapper.Step[] memory plan = new RewardSwapper.Step[](1);
        plan[0] = RewardSwapper.Step({
            kind: RewardSwapper.RouterKind.AGGREGATOR,
            tokenIn: address(tokenIn),
            outToken: address(usdc),
            useAll: true,
            amountIn: 0,
            quotedIn: 10e18,
            quotedOut: 250e6,
            slippageBps: 100, // minOut = 247.5e6 > 200e6
            data: abi.encode(address(agg), cd)
        });

        vm.prank(caller);
        vm.expectRevert(bytes("slippage"));
        swapper.executePlan(plan, recipient);
    }

    function test_executePlanBlocksUnlistedSelector() public {
        tokenIn.mint(address(swapper), 1e18);

        bytes memory cd = abi.encodeWithSelector(bytes4(0xdeadbeef));
        RewardSwapper.Step[] memory plan = new RewardSwapper.Step[](1);
        plan[0] = RewardSwapper.Step({
            kind: RewardSwapper.RouterKind.AGGREGATOR,
            tokenIn: address(tokenIn),
            outToken: address(usdc),
            useAll: true,
            amountIn: 0,
            quotedIn: 1e18,
            quotedOut: 10e6,
            slippageBps: 100,
            data: abi.encode(address(agg), cd)
        });

        vm.prank(caller);
        vm.expectRevert(bytes("selector !whitelisted"));
        swapper.executePlan(plan, recipient);
    }

    function test_executePlanFromCallerPullsAndSwaps() public {
        tokenIn.mint(stranger, 5e18);
        agg.setOutAmount(120e6);

        vm.prank(stranger);
        tokenIn.approve(address(swapper), 5e18);

        bytes memory cd = abi.encodeWithSelector(
            MockAggregator.swap.selector,
            address(tokenIn),
            address(usdc),
            5e18
        );
        RewardSwapper.PullStep[] memory plan = new RewardSwapper.PullStep[](1);
        plan[0] = RewardSwapper.PullStep({
            kind: RewardSwapper.RouterKind.AGGREGATOR,
            tokenIn: address(tokenIn),
            outToken: address(usdc),
            useAll: false,
            amountIn: 5e18,
            quotedIn: 5e18,
            quotedOut: 120e6,
            slippageBps: 100,
            data: abi.encode(address(agg), cd),
            viaPermit2: false,
            permitSig: "",
            permitAmount: 0,
            permitDeadline: 0,
            permitNonce: 0
        });

        vm.prank(stranger);
        uint256 out = swapper.executePlanFromCaller(plan, recipient);
        assertEq(out, 120e6);
        assertEq(usdc.balanceOf(recipient), 120e6);
        assertEq(tokenIn.balanceOf(stranger), 0);
    }

    function test_dustFloorSkipsSmallBalances() public {
        address[] memory toks = new address[](1);
        toks[0] = address(tokenIn);
        uint256[] memory floors = new uint256[](1);
        floors[0] = 2e18;
        swapper.setDustFloors(toks, floors);

        tokenIn.mint(address(swapper), 1e18);
        agg.setOutAmount(50e6);

        bytes memory cd = abi.encodeWithSelector(
            MockAggregator.swap.selector,
            address(tokenIn),
            address(usdc),
            1e18
        );
        RewardSwapper.Step[] memory plan = new RewardSwapper.Step[](1);
        plan[0] = RewardSwapper.Step({
            kind: RewardSwapper.RouterKind.AGGREGATOR,
            tokenIn: address(tokenIn),
            outToken: address(usdc),
            useAll: true,
            amountIn: 0,
            quotedIn: 1e18,
            quotedOut: 50e6,
            slippageBps: 100,
            data: abi.encode(address(agg), cd)
        });

        vm.prank(caller);
        uint256 out = swapper.executePlan(plan, recipient);
        assertEq(out, 0);
        assertEq(tokenIn.balanceOf(address(swapper)), 1e18);
    }

    function test_rescueERC20OnlyOwner() public {
        tokenIn.mint(address(swapper), 7e18);

        vm.prank(stranger);
        vm.expectRevert();
        swapper.rescueERC20(address(tokenIn), stranger, 7e18);

        swapper.rescueERC20(address(tokenIn), recipient, 7e18);
        assertEq(tokenIn.balanceOf(recipient), 7e18);
    }
}
