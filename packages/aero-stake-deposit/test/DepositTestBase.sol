// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {AeroStakeDeposit} from "../src/AeroStakeDeposit.sol";
import {AeroStakeVault} from "./vendor/vault/AeroStakeVault.sol";
import {
    MockAero,
    MockMintable,
    MockVoter,
    MockVotingEscrow,
    MockLeafVoter,
    MockLegacyVault,
    SafeStandIn,
    Dummy
} from "./mocks/Mocks.sol";

/// Mock Aero, the real AeroStakeVault (exact copy of the deployed source), mock iAERO/LIQ and a V5 stand-in at V5's
/// live counter; then the go-live batch: MINTER_ROLE on both tokens and `vault.setDepositor`, all by the Safe.
abstract contract DepositTestBase is Test {
    uint256 constant BASE = 8453;
    uint256 constant ETH = 1;
    uint256 constant RH = 4663;
    uint256 constant OP = 10; // registered, closed in the vault
    uint256 constant UNCONFIGURED = 999; // allowed but no gas floor: the keeper cannot reach it
    uint256 constant PRIMARY = 1584;
    uint256 constant V5_COUNTER = 5_234_903_964_034_064_614_635_243; // live, 27 Oct 2026
    uint256 constant LIQ_SUPPLY_LIVE = 33_844_587_368_814_132_086_080_863; // live, 27 Oct 2026
    uint256 constant LIQ_CAP = 100_000_000e18;
    bytes32 constant MINTER_ROLE = keccak256("MINTER_ROLE");

    MockAero aero;
    MockMintable iaero;
    MockMintable liq;
    MockVoter voter;
    MockVotingEscrow ve;
    MockLeafVoter leaf;
    MockLegacyVault legacy;
    SafeStandIn safe;
    AeroStakeVault vault;
    AeroStakeDeposit dep;

    address keyA = makeAddr("keyA");
    address keyB = makeAddr("keyB");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address stranger = makeAddr("stranger");
    address liqHolder = makeAddr("liqHolder");
    address treasury;

    function setUp() public virtual {
        vm.chainId(BASE);
        vm.warp(1_793_000_000); // late Oct 2026
        safe = new SafeStandIn();
        treasury = address(safe);
        aero = new MockAero();
        voter = new MockVoter();
        ve = new MockVotingEscrow(address(aero), address(voter));
        voter.setVe(address(ve));
        leaf = new MockLeafVoter(address(new Dummy()));
        iaero = new MockMintable(0, address(safe));
        liq = new MockMintable(LIQ_CAP, address(safe));

        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](5);
        l[0] = _limit(BASE, true, 0, 0);
        l[1] = _limit(ETH, true, 1_500_000, 8_000_000);
        l[2] = _limit(RH, true, 1_500_000, 8_000_000);
        l[3] = _limit(OP, false, 1_500_000, 8_000_000);
        l[4] = _limit(UNCONFIGURED, true, 0, 0);
        vault = new AeroStakeVault(
            AeroStakeVault.Config({
                votingEscrow: address(ve),
                voter: address(voter),
                leafVoter: address(leaf),
                factoryRegistry: leaf.FACTORY_REGISTRY(),
                primaryId: PRIMARY,
                baseChainId: BASE,
                safe: address(safe),
                recoveryKeyA: keyA,
                recoveryKeyB: keyB,
                keeper: keeper,
                gaugeCapBps: 10_000,
                maxMergeFeeBps: 100
            }),
            l
        );

        legacy = new MockLegacyVault(address(liq), address(iaero));
        legacy.setCounter(V5_COUNTER);
        dep = new AeroStakeDeposit(_config());

        // The live LIQ supply, minted by others before this contract (so the cap math sees the real headroom).
        safe.exec(address(liq), abi.encodeCall(MockMintable.grantRole, (MINTER_ROLE, address(safe))));
        safe.exec(address(liq), abi.encodeCall(MockMintable.mint, (liqHolder, LIQ_SUPPLY_LIVE)));

        _goLive(address(dep));
    }

    function _config() internal view returns (AeroStakeDeposit.Config memory) {
        return AeroStakeDeposit.Config({
            vault: address(vault),
            predecessor: address(legacy),
            iAero: address(iaero),
            liq: address(liq),
            treasury: treasury
        });
    }

    function _limit(uint256 chainId, bool allowed, uint32 minGas, uint32 emergencyGas)
        internal
        pure
        returns (AeroStakeVault.ChainLimitUpdate memory)
    {
        return AeroStakeVault.ChainLimitUpdate({
            chainId: chainId,
            allowed: allowed,
            minBps: 0,
            maxBps: allowed ? 10_000 : 0,
            minGasLimit: minGas,
            emergencyMinGasLimit: emergencyGas
        });
    }

    /// DESIGN.md §10: the Safe's go-live batch.
    function _goLive(address d) internal {
        safe.exec(address(iaero), abi.encodeCall(MockMintable.grantRole, (MINTER_ROLE, d)));
        safe.exec(address(liq), abi.encodeCall(MockMintable.grantRole, (MINTER_ROLE, d)));
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setDepositor, (d)));
    }

    /// A stake made by `user` through createStake, approved to the deposit contract.
    function _stake(address user, uint128 amount, uint48 weeks_, bool permanent) internal returns (uint256 id) {
        aero.mint(user, amount);
        vm.startPrank(user);
        aero.approve(address(ve), amount);
        id = ve.createStake(amount, weeks_, permanent);
        ve.approve(address(dep), id);
        vm.stopPrank();
    }

    function _fundAero(address user, uint256 amount) internal {
        aero.mint(user, amount);
        vm.prank(user);
        aero.approve(address(dep), amount);
    }

    function _depositAero(address user, uint256 amount) internal returns (uint256 id) {
        _fundAero(user, amount);
        vm.prank(user);
        id = dep.depositAero(amount, 0);
    }

    function _depositStake(address user, uint256 id) internal {
        vm.prank(user);
        dep.depositStake(id, 0);
    }

    function _issues(uint256 id, address user) internal view returns (AeroStakeDeposit.Issue[] memory) {
        return dep.checkStake(id, user);
    }

    function _issue(AeroStakeDeposit.Reason r, uint256 tokenId)
        internal
        pure
        returns (AeroStakeDeposit.Issue memory i)
    {
        i.reason = r;
        i.tokenId = tokenId;
    }

    function _assertIssue(AeroStakeDeposit.Issue memory got, AeroStakeDeposit.Issue memory want) internal pure {
        assertEq(uint256(got.reason), uint256(want.reason), "issue: reason");
        assertEq(got.tokenId, want.tokenId, "issue: tokenId");
        assertEq(got.chainId, want.chainId, "issue: chainId");
        assertEq(got.amount, want.amount, "issue: amount");
        assertEq(got.limit, want.limit, "issue: limit");
        assertEq(got.time, want.time, "issue: time");
        assertEq(got.readyAt, want.readyAt, "issue: readyAt");
        assertEq(got.account, want.account, "issue: account");
        assertEq(got.chainStatus, want.chainStatus, "issue: chainStatus");
    }

    function _setLiqSupply(uint256 target) internal {
        uint256 s = liq.totalSupply();
        if (target > s) {
            safe.exec(address(liq), abi.encodeCall(MockMintable.mint, (liqHolder, target - s)));
        } else if (target < s) {
            vm.prank(liqHolder);
            liq.burn(s - target);
        }
    }
}
