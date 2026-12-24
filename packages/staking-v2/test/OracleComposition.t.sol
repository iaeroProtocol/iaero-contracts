// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {SystemFixture} from "./System.t.sol";
import {AeroUSDMock, CLObservationMock} from "./AeroIAEROTwapFeed.t.sol";
import {Token, Feed} from "./mocks/Mocks.sol";
import {AeroIAEROTwapFeed} from "../src/AeroIAEROTwapFeed.sol";
import {PairPriceOracle} from "../src/PairPriceOracle.sol";
import {CompoundingVault} from "../src/CompoundingVault.sol";
import {SwapRoute} from "../src/RouteExecutor.sol";
import {IMorpho, MarketParams, Id} from "./fixtures/IMorpho.sol";

/// Actual reviewed Morpho creation bytecode, using the complete new composite
/// rather than the original fixture's synthetic ReferenceOracle.
contract OracleCompositionTest is SystemFixture {
    AeroUSDMock aeroUSD;
    Feed usdcUSD;
    CLObservationMock marketPool;
    AeroIAEROTwapFeed composite;
    PairPriceOracle pair;

    function setUp() public override {
        super.setUp();
        Token aero = new Token("AERO", 18);
        aeroUSD = new AeroUSDMock(); usdcUSD = new Feed();
        Feed sequencer = new Feed(); sequencer.set(0, block.timestamp);
        marketPool = new CLObservationMock(address(iaero), address(aero));
        composite = new AeroIAEROTwapFeed(
            address(iaero), address(aero), address(marketPool), address(aeroUSD), address(sequencer),
            1800, 86400, 86400, 1e24
        );
        pair = new PairPriceOracle(address(composite), address(usdcUSD), address(sequencer), 86400);
        vault = new CompoundingVault(
            address(core), address(pair), address(this), 0.1e24, 10e24, 86400,
            keccak256("iAERO / USDC"), address(policy)
        );
        vault.setKeeper(keeper, true); vault.sealBootstrap();
    }

    function market() internal returns (IMorpho morpho, MarketParams memory params, Id id) {
        bytes memory creation = abi.encodePacked(
            vm.parseJsonBytes(vm.readFile("test/fixtures/Morpho.json"), ".bytecode.object"), abi.encode(address(this))
        );
        address deployed;
        assembly { deployed := create(0, add(creation, 32), mload(creation)) }
        assertGt(deployed.code.length, 0);
        morpho = IMorpho(deployed);
        morpho.enableIrm(address(0)); morpho.enableLltv(0.5e18);
        params = MarketParams(address(usdc), address(vault), address(vault), address(0), 0.5e18);
        morpho.createMarket(params); id = Id.wrap(keccak256(abi.encode(params)));
        usdc.approve(deployed, type(uint256).max);
        morpho.supply(params, 100_000e6, 0, address(this), "");
    }

    function testActualMorphoNewCompositeCompoundsWithoutBorrowerClaimsAndLiquidatesPriceFall() public {
        wrap(alice, 1000e18);
        (IMorpho morpho, MarketParams memory params, Id id) = market();
        vm.startPrank(alice);
        vault.approve(address(morpho), type(uint256).max);
        morpho.supplyCollateral(params, 1000e18, alice, "");
        morpho.borrow(params, 400e6, 0, alice, alice);
        vm.stopPrank();
        uint256 initialPrice = vault.price();
        core.notifyRewardAmount(600e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        aeroUSD.set(1e8, vm.getBlockTimestamp()); usdcUSD.set(1e8, vm.getBlockTimestamp());
        marketPool.setObservation(uint32(vm.getBlockTimestamp() - 60), true);
        vault.harvestUSDC();
        uint256 cash = vault.pooledUSDC();
        SwapRoute memory r = route(address(usdc), address(iaero), cash, cash * 1e12, address(vault));
        vm.prank(keeper); vault.compound(cash, cash * 1e12, 200, r);
        assertGt(vault.price(), initialPrice);
        assertEq(morpho.position(id, alice).collateral, 1000e18);
        assertEq(vault.claimableUSDC(address(morpho)), 0);
        vm.prank(alice); morpho.borrow(params, 140e6, 0, alice, alice);
        vm.prank(bob); core.getReward();
        assertEq(core.balanceOf(bob), 1000e18); // Ordinary cash staking retains principal.
        vm.expectRevert(); morpho.liquidate(params, alice, 100e18, 0, "");
        aeroUSD.set(0.5e8, vm.getBlockTimestamp());
        morpho.liquidate(params, alice, 100e18, 0, "");
        assertGt(vault.balanceOf(address(this)), 0);
    }

    function testCompositeOutageRefusesRiskOperationsButAllowsRepaymentAndPrincipalExit() public {
        wrap(alice, 1000e18);
        (IMorpho morpho, MarketParams memory params,) = market();
        vm.startPrank(alice);
        vault.approve(address(morpho), type(uint256).max);
        morpho.supplyCollateral(params, 1000e18, alice, "");
        morpho.borrow(params, 400e6, 0, alice, alice);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 86401);
        vm.expectRevert(); vault.price();
        vm.startPrank(alice);
        vm.expectRevert(); morpho.borrow(params, 1, 0, alice, alice);
        vm.stopPrank();
        vm.expectRevert(); morpho.liquidate(params, alice, 100e18, 0, "");
        core.pause(); vault.pause();
        vm.startPrank(alice);
        usdc.approve(address(morpho), type(uint256).max);
        morpho.repay(params, 400e6, 0, alice, "");
        morpho.withdrawCollateral(params, 1000e18, alice, alice);
        vault.redeem(1000e18, 1000e18, 0, alice);
        uint256 beforePrincipal = iaero.balanceOf(alice);
        core.withdraw(1000e18);
        assertEq(iaero.balanceOf(alice), beforePrincipal + 1000e18);
        vm.stopPrank();
    }
}
