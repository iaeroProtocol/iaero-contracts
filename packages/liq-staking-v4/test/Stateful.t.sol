// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {Token} from "./mocks/Mocks.sol";
import {LIQStakingUSDC} from "../src/LIQStakingUSDC.sol";

contract LIQHandler is Test {
    LIQStakingUSDC public core;
    Token public liq;
    Token public usdc;
    address[4] public users = [address(0x10), address(0x11), address(0x12), address(0x13)];

    constructor(LIQStakingUSDC c, Token l, Token u) {
        core = c;
        liq = l;
        usdc = u;
    }

    function stake(uint256 who, uint96 amount) public {
        address user = users[who % 4];
        uint256 size = bound(amount, 1e18, 20_000_000e18);
        liq.mint(user, size);
        vm.startPrank(user);
        liq.approve(address(core), size);
        core.stake(size);
        vm.stopPrank();
    }

    function withdraw(uint256 who, uint96 amount) public {
        address user = users[who % 4];
        uint256 size = core.balanceOf(user);
        if (size == 0 || block.timestamp < core.unlockTime(user)) return;
        vm.prank(user);
        core.withdraw(bound(amount, 1, size));
    }

    function claim(uint256 who) public {
        vm.prank(users[who % 4]);
        core.getReward();
    }

    function advance(uint32 seconds_) public {
        vm.warp(vm.getBlockTimestamp() + bound(seconds_, 1, 10 days));
    }

    function notify(uint64 amount) public {
        if (core.totalStaked() == 0) return;
        uint256 size = bound(amount, 1e6, 10_000e6);
        usdc.mint(address(this), size);
        usdc.approve(address(core), size);
        core.notifyRewardAmount(size);
    }
}

contract LIQStatefulTest is StdInvariant, Test {
    LIQStakingUSDC core;
    Token liq;
    Token usdc;
    LIQHandler handler;

    function setUp() public {
        vm.warp(1794400000);
        liq = new Token("LIQ", 18);
        usdc = new Token("USDC", 6);
        core = new LIQStakingUSDC(address(liq), address(usdc), address(this));
        core.unpause();
        handler = new LIQHandler(core, liq, usdc);
        core.setNotifier(address(handler), true);
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = handler.stake.selector;
        selectors[1] = handler.withdraw.selector;
        selectors[2] = handler.claim.selector;
        selectors[3] = handler.advance.selector;
        selectors[4] = handler.notify.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function invariantPrincipalAndRewardSolvency() public view {
        uint256 stakes;
        uint256 earned;
        for (uint256 i; i < 4; ++i) {
            address u = handler.users(i);
            stakes += core.balanceOf(u);
            earned += core.earned(u);
            assertLt(core.rewardRemainder(u), core.PRECISION());
        }
        assertEq(stakes, core.totalStaked());
        assertEq(liq.balanceOf(address(core)), stakes);
        assertLe(core.totalPaid(), core.totalNotified());
        assertEq(usdc.balanceOf(address(core)) + core.totalPaid(), core.totalNotified());
        assertLe(earned, usdc.balanceOf(address(core)));
    }
}
