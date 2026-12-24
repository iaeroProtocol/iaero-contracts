// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {SystemFixture} from "./System.t.sol";
import {StakedIAERO} from "../src/StakedIAERO.sol";
import {CompoundingVault} from "../src/CompoundingVault.sol";
import {Token, ReferenceOracle, Router} from "./mocks/Mocks.sol";
import {SwapRoute} from "../src/RouteExecutor.sol";

contract Handler is Test {
    StakedIAERO core;
    CompoundingVault vault;
    Token iaero;
    Token usdc;
    ReferenceOracle oracle;
    Router router;
    address[3] public actors = [address(0xa11ce), address(0xb0b), address(0xcafe)];
    uint256 public actions;

    constructor(StakedIAERO c, CompoundingVault v, Token i, Token u, ReferenceOracle o, Router r) {
        core = c;
        vault = v;
        iaero = i;
        usdc = u;
        oracle = o;
        router = r;
    }

    function advance(uint32 raw) external {
        vm.warp(vm.getBlockTimestamp() + bound(raw, 1, 1 days));
        oracle.set(1e24, vm.getBlockTimestamp());
        actions++;
    }

    function stake(uint8 who, uint96 raw) external {
        address a = actors[who % 3];
        uint256 amount = bound(raw, 1, 1000e18);
        iaero.mint(a, amount);
        vm.startPrank(a);
        iaero.approve(address(core), type(uint256).max);
        core.stake(amount);
        vm.stopPrank();
        actions++;
    }

    function fund(uint64 raw) external {
        uint256 amount = bound(raw, 1e6, 1000e6);
        usdc.mint(address(this), amount);
        usdc.approve(address(core), amount);
        if (core.totalSupply() > 0) core.notifyRewardAmount(amount);
        actions++;
    }

    function move(uint8 who, uint96 raw) external {
        address a = actors[who % 3];
        uint256 bal = core.balanceOf(a);
        if (bal == 0) return;
        vm.prank(a);
        core.transfer(actors[(uint256(who) + 1) % 3], bound(raw, 1, bal));
        actions++;
    }

    function wrap(uint8 who, uint96 raw) external {
        address a = actors[who % 3];
        uint256 bal = core.balanceOf(a);
        if (bal == 0) return;
        uint256 amount = bound(raw, 1, bal);
        uint256 cash = vault.previewWrapUSDC(amount);
        usdc.mint(a, cash);
        vm.startPrank(a);
        core.approve(address(vault), amount);
        usdc.approve(address(vault), cash);
        try vault.wrap(amount, cash, 0, a) {} catch {}
        vm.stopPrank();
        actions++;
    }

    function redeem(uint8 who, uint96 raw) external {
        address a = actors[who % 3];
        uint256 bal = vault.balanceOf(a);
        if (bal == 0) return;
        vm.prank(a);
        vault.redeem(bound(raw, 1, bal), 0, 0, a);
        actions++;
    }

    function claim(uint8 who) external {
        address a = actors[who % 3];
        vm.startPrank(a);
        core.getReward();
        if (vault.claimableUSDC(a) > 0) try vault.claimUSDC(a) {} catch {}
        vm.stopPrank();
        actions++;
    }

    function compound() external {
        if (vault.totalSupply() == 0) return;
        try vault.harvestUSDC() {}
        catch {
            return;
        }
        uint256 cash = vault.pooledUSDC();
        if (cash == 0) return;
        SwapRoute memory r = SwapRoute(
            address(router),
            abi.encodeCall(Router.swap, (address(usdc), address(iaero), cash, cash * 1e12, address(vault))),
            vm.getBlockTimestamp() + 300
        );
        vault.compound(cash, cash * 1e12, 200, r);
        actions++;
    }

    function withdraw(uint8 who, uint96 raw) external {
        address a = actors[who % 3];
        uint256 bal = core.balanceOf(a);
        if (bal == 0) return;
        vm.prank(a);
        core.withdraw(bound(raw, 1, bal));
        actions++;
    }
}

contract InvariantsTest is StdInvariant, SystemFixture {
    Handler internal handler;

    function setUp() public override {
        SystemFixture.setUp();
        handler = new Handler(core, vault, iaero, usdc, oracle, router);
        core.setNotifier(address(handler), true);
        vault.queueKeeper(address(handler));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vault.setKeeper(address(handler), true);
        targetContract(address(handler));
    }

    function invariantCorePrincipalAndCashAreCovered() public view {
        assertEq(iaero.balanceOf(address(core)), core.totalSupply());
        assertLe(core.totalPaid(), core.totalNotified());
        uint256 earned =
            core.earned(alice) + core.earned(bob) + core.earned(address(0xcafe)) + core.earned(address(vault));
        assertLe(earned, usdc.balanceOf(address(core)));
    }

    function invariantVaultAssetsAndExitLiabilitiesAreCovered() public view {
        assertEq(core.balanceOf(address(vault)), vault.accountedReceipts());
        uint256 cash = vault.totalHarvested() + vault.totalContributedUSDC() - vault.totalPaid()
            - vault.totalCompoundedUSDC() - vault.totalRecycledUSDC();
        assertEq(cash, usdc.balanceOf(address(vault)));
        assertLe(vault.reservedHarvestedUSDC(), cash);
        assertEq(
            vault.claimableUSDC(alice) + vault.claimableUSDC(bob) + vault.claimableUSDC(address(0xcafe)),
            vault.reservedUSDC()
        );
        assertEq(vault.balanceOf(alice) + vault.balanceOf(bob) + vault.balanceOf(address(0xcafe)), vault.totalSupply());
    }
}
