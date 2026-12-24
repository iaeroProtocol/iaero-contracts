// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, stdStorage, StdStorage} from "forge-std/Test.sol";
import {AeroStakeVault} from "../src/AeroStakeVault.sol";
import {IVoter, ILeafVoter} from "../src/interfaces/IAero.sol";
import {
    Dummy,
    NoEthReceiver,
    MockVotingEscrow,
    MockVoter,
    MockFactoryRegistry,
    MockLeafVoter,
    MockVPM,
    ReentrantKeeper,
    IReenterTarget,
    MockERC20,
    MockNoReturnERC20,
    MockFalseERC20,
    MockERC721
} from "./Mocks.sol";

/// Unit tests against mocks. Base here is the test chain (block.chainid), as the constructor requires.
contract VaultUnitTest is Test {
    using stdStorage for StdStorage;

    uint256 constant PRIMARY = 1584;
    uint256 constant SECOND = 2001;
    uint256 constant THIRD = 2002;
    uint256 constant ETH = 1;
    uint256 constant RH = 4663;
    uint256 constant OP = 10; // a chain Aero has; not allowed in the vault
    uint256 BASE;

    MockVotingEscrow ve;
    MockVoter voter;
    MockFactoryRegistry registry;
    MockLeafVoter leaf;
    AeroStakeVault vault;
    address safe;
    address keyA = makeAddr("keyA");
    address keyB = makeAddr("keyB");
    address keeper = makeAddr("keeper");
    address stranger = makeAddr("stranger");
    address dep = makeAddr("depositor");
    address[] gauges;
    address DEALLOC;

    function setUp() public {
        BASE = block.chainid;
        voter = new MockVoter();
        ve = new MockVotingEscrow(address(voter));
        voter.setVe(ve);
        registry = new MockFactoryRegistry();
        leaf = new MockLeafVoter(address(registry));
        safe = address(new Dummy());
        vault = new AeroStakeVault(_config(), _limits());
        DEALLOC = vault.DEALLOC_GAUGE();
        for (uint256 i; i < 10; ++i) {
            address g = address(uint160(0x1000 + i));
            gauges.push(g);
            registry.setGauge(g, address(uint160(0x9000 + i)), 1e18);
            leaf.setActivated(g, true);
        }
        ve.mint(safe, PRIMARY, 1000e18);
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), PRIMARY);
        // #1584's shape: 85% Base, 10% Ethereum, 5% Robinhood, nothing idle.
        voter.setCommitted(PRIMARY, 1000e18);
        voter.setBooking(PRIMARY, BASE, 850e18);
        voter.setBooking(PRIMARY, ETH, 100e18);
        voter.setBooking(PRIMARY, RH, 50e18);
        vm.deal(keeper, 10 ether);
        vm.deal(safe, 10 ether);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _config() internal view returns (AeroStakeVault.Config memory) {
        return AeroStakeVault.Config({
            votingEscrow: address(ve),
            voter: address(voter),
            leafVoter: address(leaf),
            factoryRegistry: address(registry),
            primaryId: PRIMARY,
            baseChainId: block.chainid,
            safe: safe,
            recoveryKeyA: keyA,
            recoveryKeyB: keyB,
            keeper: keeper,
            gaugeCapBps: 2000,
            maxMergeFeeBps: 100
        });
    }

    function _limits() internal view returns (AeroStakeVault.ChainLimitUpdate[] memory l) {
        l = new AeroStakeVault.ChainLimitUpdate[](3);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: ETH,
            allowed: true,
            minBps: 0,
            maxBps: 3000,
            minGasLimit: 1,
            emergencyMinGasLimit: 1
        });
        l[1] = AeroStakeVault.ChainLimitUpdate({
            chainId: RH,
            allowed: true,
            minBps: 0,
            maxBps: 2000,
            minGasLimit: 1,
            emergencyMinGasLimit: 1
        });
        l[2] = AeroStakeVault.ChainLimitUpdate({
            chainId: block.chainid,
            allowed: true,
            minBps: 6000,
            maxBps: 10000,
            minGasLimit: 0,
            emergencyMinGasLimit: 0
        });
    }

    function _deploy(AeroStakeVault.Config memory c, AeroStakeVault.ChainLimitUpdate[] memory l)
        internal
        returns (AeroStakeVault)
    {
        return new AeroStakeVault(c, l);
    }

    /// `n` of the mock gauges, `each` AERO apiece, ascending.
    function _gl(uint256 n, uint256 each) internal view returns (IVoter.GaugeAllocation[] memory g) {
        g = new IVoter.GaugeAllocation[](n);
        for (uint256 i; i < n; ++i) {
            g[i] = IVoter.GaugeAllocation({gauge: gauges[i], allocated: uint128(each), data: ""});
        }
    }

    function _glAmounts(uint256[] memory amounts) internal view returns (IVoter.GaugeAllocation[] memory g) {
        g = new IVoter.GaugeAllocation[](amounts.length);
        for (uint256 i; i < amounts.length; ++i) {
            g[i] = IVoter.GaugeAllocation({gauge: gauges[i], allocated: uint128(amounts[i]), data: ""});
        }
    }

    /// Appends a DEALLOC_GAUGE entry (it sorts after every mock gauge).
    function _withDealloc(IVoter.GaugeAllocation[] memory g, uint256 amount)
        internal
        view
        returns (IVoter.GaugeAllocation[] memory out)
    {
        out = new IVoter.GaugeAllocation[](g.length + 1);
        for (uint256 i; i < g.length; ++i) {
            out[i] = g[i];
            assertLt(uint160(g[i].gauge), uint160(DEALLOC));
        }
        out[g.length] = IVoter.GaugeAllocation({gauge: DEALLOC, allocated: uint128(amount), data: ""});
    }

    function _lone(address gauge, uint256 amount) internal pure returns (IVoter.GaugeAllocation[] memory g) {
        g = new IVoter.GaugeAllocation[](1);
        g[0] = IVoter.GaugeAllocation({gauge: gauge, allocated: uint128(amount), data: ""});
    }

    function _chains1(uint256 chainId, uint256 delta)
        internal
        pure
        returns (IVoter.ChainAllocationDispatch[] memory d)
    {
        d = new IVoter.ChainAllocationDispatch[](1);
        d[0] = IVoter.ChainAllocationDispatch({chainId: chainId, delta: uint128(delta), gasLimit: 1, value: 0});
    }

    function _claim(uint256 chainId, address recipient) internal view returns (IVoter.ClaimRewardsParams memory p) {
        p.chainId = chainId;
        p.gasLimit = chainId == BASE ? 0 : 1;
        p.recipient = recipient;
        p.feeClaims = new ILeafVoter.FeeClaim[](1);
        p.feeClaims[0] = ILeafVoter.FeeClaim({votingRewardsManager: address(0xBEEF), maxCheckpoints: 10});
    }

    function _deposit(uint256 id, uint128 amount) internal {
        if (vault.depositor() != dep) {
            vm.prank(safe);
            vault.setDepositor(dep);
        }
        ve.mint(dep, id, amount);
        vm.prank(dep);
        ve.safeTransferFrom(dep, address(vault), id);
    }

    function _setLimits(uint16 cap, uint16 fee) internal {
        vm.prank(safe);
        vault.setGlobalLimits(cap, fee);
    }

    function _setChain(uint256 chainId, bool allowed, uint16 minBps, uint16 maxBps) internal {
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: chainId,
            allowed: allowed,
            minBps: minBps,
            maxBps: maxBps,
            // Remote chains need a floor to count as configured; 1 keeps the older tests' gas values valid.
            minGasLimit: chainId == BASE ? 0 : 1,
            emergencyMinGasLimit: chainId == BASE ? 0 : 1
        });
        vm.prank(safe);
        vault.setChainLimits(l);
    }

    function _newSafe() internal returns (address) {
        return address(new Dummy());
    }

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    function test_constructor_setsState() public view {
        assertEq(address(vault.VOTING_ESCROW()), address(ve));
        assertEq(address(vault.VOTER()), address(voter));
        assertEq(address(vault.LEAF_VOTER()), address(leaf));
        assertEq(address(vault.FACTORY_REGISTRY()), address(registry));
        assertEq(vault.PRIMARY_ID(), PRIMARY);
        assertEq(vault.BASE_CHAIN_ID(), block.chainid);
        assertEq(vault.safe(), safe);
        assertEq(vault.recoveryKeyA(), keyA);
        assertEq(vault.recoveryKeyB(), keyB);
        assertEq(vault.keeper(), keeper);
        assertEq(vault.depositor(), address(0));
        assertEq(vault.gaugeCapBps(), 2000);
        assertEq(vault.maxMergeFeeBps(), 100);
        (bool allowed, uint16 minBps, uint16 maxBps,,) = vault.chainLimits(BASE);
        assertTrue(allowed);
        assertEq(minBps, 6000);
        assertEq(maxBps, 10000);
        (allowed,,,,) = vault.chainLimits(OP);
        assertFalse(allowed);
        assertEq(vault.ZERO_GAUGE(), address(0));
        assertEq(vault.DEALLOC_GAUGE(), address(uint160(uint256(keccak256("DROMOS_DEALLOC_GAUGE")))));
        assertEq(vault.RECOVERY_DELAY(), 14 days);
    }

    function test_constructor_rejectsZeroAddresses() public {
        AeroStakeVault.ChainLimitUpdate[] memory l = _limits();
        AeroStakeVault.Config memory c = _config();
        c.votingEscrow = address(0);
        vm.expectRevert(AeroStakeVault.ZeroAddress.selector);
        _deploy(c, l);
        c = _config();
        c.voter = address(0);
        vm.expectRevert(AeroStakeVault.ZeroAddress.selector);
        _deploy(c, l);
        c = _config();
        c.leafVoter = address(0);
        vm.expectRevert(AeroStakeVault.ZeroAddress.selector);
        _deploy(c, l);
        c = _config();
        c.factoryRegistry = address(0);
        vm.expectRevert(AeroStakeVault.ZeroAddress.selector);
        _deploy(c, l);
        c = _config();
        c.primaryId = 0;
        vm.expectRevert(AeroStakeVault.ZeroTokenId.selector);
        _deploy(c, l);
    }

    function test_constructor_rejectsWrongBaseChain() public {
        AeroStakeVault.Config memory c = _config();
        c.baseChainId = block.chainid + 1;
        vm.expectRevert(AeroStakeVault.WrongBaseChain.selector);
        _deploy(c, _limits());
    }

    function test_constructor_rejectsWiringMismatch() public {
        AeroStakeVault.Config memory c = _config();
        c.voter = address(new MockVoter());
        vm.expectRevert(AeroStakeVault.WiringMismatch.selector);
        _deploy(c, _limits());
        c = _config();
        c.factoryRegistry = address(new MockFactoryRegistry());
        vm.expectRevert(AeroStakeVault.WiringMismatch.selector);
        _deploy(c, _limits());
    }

    function test_constructor_rejectsSafeWithoutCode() public {
        AeroStakeVault.Config memory c = _config();
        c.safe = stranger;
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotAContract.selector, stranger));
        _deploy(c, _limits());
    }

    function test_constructor_rejectsBadKeys() public {
        AeroStakeVault.ChainLimitUpdate[] memory l = _limits();
        address[2][3] memory bad = [[address(0), keyB], [keyA, address(0)], [keyA, keyA]];
        for (uint256 i; i < bad.length; ++i) {
            AeroStakeVault.Config memory c = _config();
            c.recoveryKeyA = bad[i][0];
            c.recoveryKeyB = bad[i][1];
            vm.expectRevert(AeroStakeVault.BadRecoveryKeys.selector);
            _deploy(c, l);
        }
        // A key equal to the Safe or the keeper: one address would hold two roles.
        address[2][4] memory clash = [[safe, keyB], [keyA, safe], [keeper, keyB], [keyA, keeper]];
        address[4] memory who = [safe, safe, keeper, keeper];
        for (uint256 i; i < clash.length; ++i) {
            AeroStakeVault.Config memory c = _config();
            c.recoveryKeyA = clash[i][0];
            c.recoveryKeyB = clash[i][1];
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, who[i]));
            _deploy(c, l);
        }
    }

    function test_constructor_rejectsBadLimits() public {
        AeroStakeVault.Config memory c = _config();
        c.gaugeCapBps = 0;
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        _deploy(c, _limits());
        c.gaugeCapBps = 10_001;
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        _deploy(c, _limits());
        c = _config();
        c.maxMergeFeeBps = 501; // one over the 5% hard bound
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        _deploy(c, _limits());

        AeroStakeVault.ChainLimitUpdate[] memory l = _limits();
        l[0].chainId = 0;
        vm.expectRevert(AeroStakeVault.BadChainId.selector);
        _deploy(_config(), l);
        l = _limits();
        l[0].minBps = 3001; // > maxBps 3000
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        _deploy(_config(), l);
        l = _limits();
        l[0].maxBps = 10_001;
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        _deploy(_config(), l);
    }

    function test_constructor_acceptsBoundaryLimitsAndZeroKeeper() public {
        AeroStakeVault.Config memory c = _config();
        c.gaugeCapBps = 10_000;
        c.maxMergeFeeBps = 500; // the hard bound
        c.keeper = address(0);
        AeroStakeVault.ChainLimitUpdate[] memory l = _limits();
        l[0].minBps = 3000; // == maxBps
        AeroStakeVault v = _deploy(c, l);
        assertEq(v.keeper(), address(0));
        // Nobody is the keeper.
        vm.prank(address(0));
        vm.expectRevert(AeroStakeVault.NotKeeper.selector);
        v.reanchor(PRIMARY);
    }

    /*//////////////////////////////////////////////////////////////
                              ROLE GATES
    //////////////////////////////////////////////////////////////*/

    function _safeCalls() internal view returns (bytes[] memory c) {
        c = new bytes[](14);
        c[0] = abi.encodeCall(vault.rescueNFT, (PRIMARY));
        c[1] = abi.encodeCall(vault.rescueERC721, (address(ve), PRIMARY));
        c[2] = abi.encodeCall(vault.rescueToken, (address(1), 1));
        c[3] = abi.encodeCall(vault.rescueETH, (1));
        c[4] = abi.encodeCall(vault.setKeeper, (stranger));
        c[5] = abi.encodeCall(vault.setDepositor, (stranger));
        c[6] = abi.encodeCall(vault.setRecoveryKeys, (address(7), address(8)));
        c[7] = abi.encodeCall(vault.setGlobalLimits, (uint16(10_000), uint16(500)));
        c[8] = abi.encodeCall(vault.setRewardRecipient, (BASE, stranger));
        c[9] = abi.encodeCall(vault.setVpm, (address(0)));
        c[10] = abi.encodeCall(vault.setLeafOperator, (PRIMARY, BASE, stranger, 0));
        c[11] = abi.encodeCall(vault.proposeSafe, (address(0)));
        c[12] = abi.encodeCall(vault.cancelRecovery, ());
        c[13] = abi.encodeCall(vault.setChainLimits, (new AeroStakeVault.ChainLimitUpdate[](0)));
    }

    function _keeperCalls() internal view returns (bytes[] memory c) {
        c = new bytes[](8);
        c[0] = abi.encodeCall(vault.allocateGauges, (PRIMARY, BASE, _gl(5, 170e18), 0));
        c[1] = abi.encodeCall(vault.allocateChains, (PRIMARY, _chains1(ETH, 0)));
        c[2] = abi.encodeCall(vault.allocate, (PRIMARY, _chains1(ETH, 0), new IVoter.GaugeAllocationDispatch[](0)));
        c[3] = abi.encodeCall(vault.reanchor, (PRIMARY));
        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](1);
        p[0] = _claim(BASE, stranger);
        c[4] = abi.encodeCall(vault.claimRewards, (PRIMARY, p));
        c[5] = abi.encodeCall(vault.merge, (SECOND, uint128(1), 0));
        c[6] = abi.encodeCall(vault.emergencyDeallocate, (PRIMARY, ETH, 500_000));
        c[7] = abi.encodeCall(vault.clearLeafOperator, (SECOND, ETH, 500_000));
    }

    function test_safeOnlyFunctions() public {
        bytes[] memory c = _safeCalls();
        address[4] memory callers = [stranger, keeper, keyA, keyB];
        for (uint256 i; i < c.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                vm.prank(callers[j]);
                (bool ok, bytes memory ret) = address(vault).call(c[i]);
                assertFalse(ok, "safe-only call succeeded");
                assertEq(bytes4(ret), AeroStakeVault.NotSafe.selector, "wrong error");
            }
        }
    }

    function test_keeperOnlyFunctions() public {
        bytes[] memory c = _keeperCalls();
        address[4] memory callers = [stranger, safe, keyA, dep];
        for (uint256 i; i < c.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                vm.prank(callers[j]);
                (bool ok, bytes memory ret) = address(vault).call(c[i]);
                assertFalse(ok, "keeper-only call succeeded");
                assertEq(bytes4(ret), AeroStakeVault.NotKeeper.selector, "wrong error");
            }
        }
    }

    function test_recoveryKeyOnlyFunctions() public {
        address s2 = _newSafe();
        bytes[2] memory c =
            [abi.encodeCall(vault.proposeRecovery, (s2)), abi.encodeCall(vault.confirmRecovery, (s2, uint64(1)))];
        address[3] memory callers = [stranger, safe, keeper];
        for (uint256 i; i < c.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                vm.prank(callers[j]);
                (bool ok, bytes memory ret) = address(vault).call(c[i]);
                assertFalse(ok);
                assertEq(bytes4(ret), AeroStakeVault.NotRecoveryKey.selector);
            }
        }
    }

    function test_revokedKeeperCannotAct() public {
        vm.prank(safe);
        vault.setKeeper(address(0));
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotKeeper.selector);
        vault.reanchor(PRIMARY);
    }

    function test_setKeeperAndDepositorEmit() public {
        vm.expectEmit(address(vault));
        emit AeroStakeVault.KeeperSet(stranger);
        vm.prank(safe);
        vault.setKeeper(stranger);
        assertEq(vault.keeper(), stranger);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.DepositorSet(dep);
        vm.prank(safe);
        vault.setDepositor(dep);
        assertEq(vault.depositor(), dep);
    }

    /*//////////////////////////////////////////////////////////////
                                INTAKE
    //////////////////////////////////////////////////////////////*/

    function test_intake_fromSafe() public {
        assertTrue(vault.isHeld(PRIMARY));
        uint256[] memory held = vault.heldTokenIds();
        assertEq(held.length, 1);
        assertEq(held[0], PRIMARY);
        assertEq(ve.ownerOf(PRIMARY), address(vault));

        ve.mint(safe, SECOND, 5e18);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.StakeReceived(SECOND, safe, safe);
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), SECOND);
        assertTrue(vault.isHeld(SECOND));
    }

    function test_intake_fromSafeAsOperatorOfAnotherOwner() public {
        address user = makeAddr("user");
        ve.mint(user, SECOND, 5e18);
        vm.prank(user);
        ve.approve(safe, SECOND);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.StakeReceived(SECOND, safe, user);
        vm.prank(safe);
        ve.safeTransferFrom(user, address(vault), SECOND);
        assertTrue(vault.isHeld(SECOND));
    }

    function test_intake_fromDepositor() public {
        _deposit(SECOND, 5e18);
        assertTrue(vault.isHeld(SECOND));
        assertEq(vault.heldTokenIds().length, 2);
    }

    function test_intake_rejectsDepositorWhenUnsetOrRevoked() public {
        ve.mint(dep, SECOND, 5e18);
        vm.prank(dep);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.SenderNotAllowed.selector, dep));
        ve.safeTransferFrom(dep, address(vault), SECOND);

        vm.prank(safe);
        vault.setDepositor(dep);
        vm.prank(safe);
        vault.setDepositor(address(0));
        vm.prank(dep);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.SenderNotAllowed.selector, dep));
        ve.safeTransferFrom(dep, address(vault), SECOND);
    }

    function test_intake_rejectsStrangersAndKeeper() public {
        address[2] memory who = [stranger, keeper];
        for (uint256 i; i < who.length; ++i) {
            ve.mint(who[i], 3000 + i, 5e18);
            vm.prank(who[i]);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.SenderNotAllowed.selector, who[i]));
            ve.safeTransferFrom(who[i], address(vault), 3000 + i);
        }
    }

    function test_intake_rejectsOtherCallers() public {
        // A direct call, or another collection's hook, even naming the Safe as operator.
        vm.prank(stranger);
        vm.expectRevert(AeroStakeVault.NotVotingEscrow.selector);
        vault.onERC721Received(safe, safe, SECOND, "");
        MockVotingEscrow other = new MockVotingEscrow(address(voter));
        other.mint(safe, SECOND, 1);
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.NotVotingEscrow.selector);
        other.safeTransferFrom(safe, address(vault), SECOND);
    }

    function test_plainTransferIsNotHeldButRescuable() public {
        ve.mint(stranger, SECOND, 5e18);
        vm.prank(stranger);
        ve.transferFrom(stranger, address(vault), SECOND);
        assertEq(ve.ownerOf(SECOND), address(vault));
        assertFalse(vault.isHeld(SECOND));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, SECOND));
        vault.reanchor(SECOND);
        vm.prank(safe);
        vault.rescueNFT(SECOND);
        assertEq(ve.ownerOf(SECOND), safe);
    }

    function test_heldSetSwapAndPop() public {
        _deposit(SECOND, 5e18);
        _deposit(THIRD, 5e18);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.StakeRemoved(SECOND);
        vm.prank(safe);
        vault.rescueNFT(SECOND);
        uint256[] memory held = vault.heldTokenIds();
        assertEq(held.length, 2);
        assertEq(held[0], PRIMARY);
        assertEq(held[1], THIRD);
        vm.prank(safe);
        vault.rescueNFT(PRIMARY);
        held = vault.heldTokenIds();
        assertEq(held.length, 1);
        assertEq(held[0], THIRD);
        // Back in through the Safe: held again.
        vm.prank(safe);
        ve.safeTransferFrom(safe, address(vault), PRIMARY);
        assertTrue(vault.isHeld(PRIMARY));
        assertEq(vault.heldTokenIds().length, 2);
    }

    /*//////////////////////////////////////////////////////////////
                                RESCUE
    //////////////////////////////////////////////////////////////*/

    function test_rescueNFT_toSafeOnly() public {
        vm.expectEmit(address(vault));
        emit AeroStakeVault.NFTRescued(address(ve), PRIMARY, safe);
        vm.prank(safe);
        vault.rescueNFT(PRIMARY);
        assertEq(ve.ownerOf(PRIMARY), safe);
        assertFalse(vault.isHeld(PRIMARY));
        // Not owned any more: the escrow refuses.
        vm.prank(safe);
        vm.expectRevert(bytes("ERC721IncorrectOwner"));
        vault.rescueNFT(PRIMARY);
    }

    function test_rescueERC721_otherCollectionAndEscrow() public {
        MockERC721 nft = new MockERC721();
        nft.mint(address(vault), 7);
        vm.prank(safe);
        vault.rescueERC721(address(nft), 7);
        assertEq(nft.ownerOf(7), safe);
        vm.prank(safe);
        vault.rescueERC721(address(ve), PRIMARY);
        assertEq(ve.ownerOf(PRIMARY), safe);
        assertFalse(vault.isHeld(PRIMARY));
    }

    function test_rescueToken() public {
        MockERC20 t = new MockERC20();
        t.mint(address(vault), 100);
        vm.prank(safe);
        vault.rescueToken(address(t), 60);
        assertEq(t.balanceOf(safe), 60);
        MockNoReturnERC20 n = new MockNoReturnERC20();
        n.mint(address(vault), 5);
        vm.prank(safe);
        vault.rescueToken(address(n), 5);
        assertEq(n.balanceOf(safe), 5);
        MockFalseERC20 f = new MockFalseERC20();
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.TransferFailed.selector);
        vault.rescueToken(address(f), 1);
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.TransferFailed.selector);
        vault.rescueToken(address(t), 41); // more than held: the token reverts
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotAContract.selector, stranger));
        vault.rescueToken(stranger, 1);
    }

    function test_rescueETH() public {
        (bool ok,) = address(vault).call{value: 1}("");
        assertFalse(ok, "vault must not accept plain ETH");
        vm.deal(address(vault), 3 ether);
        uint256 before = safe.balance;
        vm.prank(safe);
        vault.rescueETH(2 ether);
        assertEq(safe.balance - before, 2 ether);
        assertEq(address(vault).balance, 1 ether);
    }

    function test_rescueETH_revertsWhenSafeRejectsEth() public {
        AeroStakeVault.Config memory c = _config();
        c.safe = address(new NoEthReceiver());
        AeroStakeVault v = _deploy(c, _limits());
        vm.deal(address(v), 1 ether);
        vm.prank(c.safe);
        vm.expectRevert(AeroStakeVault.TransferFailed.selector);
        v.rescueETH(1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                               SETTINGS
    //////////////////////////////////////////////////////////////*/

    function test_setLimits_boundariesAndUnlistedChainsKept() public {
        _setLimits(10_000, 500);
        assertEq(vault.gaugeCapBps(), 10_000);
        assertEq(vault.maxMergeFeeBps(), 500);
        _setLimits(1, 0);
        assertEq(vault.gaugeCapBps(), 1);
        assertEq(vault.maxMergeFeeBps(), 0);
        vm.startPrank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(0, 0);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(10_001, 0);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(1, 501);
        vm.stopPrank();
        _setChain(OP, true, 10_000, 10_000);
        (bool allowed, uint16 minBps, uint16 maxBps,,) = vault.chainLimits(OP);
        assertTrue(allowed);
        assertEq(minBps, 10_000);
        assertEq(maxBps, 10_000);
        // Base untouched by an update that does not list it.
        (allowed, minBps, maxBps,,) = vault.chainLimits(BASE);
        assertTrue(allowed);
        assertEq(minBps, 6000);
        assertEq(maxBps, 10_000);
    }

    function test_setRewardRecipient() public {
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadChainId.selector);
        vault.setRewardRecipient(0, stranger);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RewardRecipientSet(BASE, stranger);
        vm.prank(safe);
        vault.setRewardRecipient(BASE, stranger);
        assertEq(vault.rewardRecipient(BASE), stranger);
    }

    function test_setVpm() public {
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotAContract.selector, stranger));
        vault.setVpm(stranger);
        MockVPM module = new MockVPM(ve);
        vm.prank(safe);
        vault.setVpm(address(module));
        assertEq(address(vault.vpm()), address(module));
        assertTrue(address(module) != address(0));
        vm.prank(safe);
        vault.setVpm(address(0));
        assertEq(address(vault.vpm()), address(0));
    }

    function test_setLeafOperator_refundsSafe() public {
        vm.expectEmit(address(vault));
        emit AeroStakeVault.LeafOperatorSet(PRIMARY, ETH, stranger, 0.01 ether);
        vm.prank(safe);
        vault.setLeafOperator{value: 0.01 ether}(PRIMARY, ETH, stranger, 300_000);
        assertEq(voter.lastSelector(), MockVoter.setOperator.selector);
        assertEq(voter.lastTokenId(), PRIMARY);
        assertEq(voter.lastChainId(), ETH);
        assertEq(voter.lastOperator(), stranger);
        assertEq(voter.lastGasLimit(), 300_000);
        assertEq(voter.lastValue(), 0.01 ether);
        assertEq(voter.lastRefund(), safe);
        // Clearing works too.
        vm.prank(safe);
        vault.setLeafOperator(PRIMARY, BASE, address(0), 0);
        assertEq(voter.lastOperator(), address(0));
    }

    function test_setLeafOperator_requiresOwnership() public {
        ve.mint(stranger, SECOND, 1);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotOwned.selector, SECOND));
        vault.setLeafOperator(SECOND, BASE, stranger, 0);
    }

    /*//////////////////////////////////////////////////////////////
                             SAFE HANDOVER
    //////////////////////////////////////////////////////////////*/

    function test_handover_twoStep() public {
        address s2 = _newSafe();
        vm.expectEmit(address(vault));
        emit AeroStakeVault.SafeProposed(s2);
        vm.prank(safe);
        vault.proposeSafe(s2);
        assertEq(vault.pendingSafe(), s2);
        vm.prank(stranger);
        vm.expectRevert(AeroStakeVault.NotPendingSafe.selector);
        vault.acceptSafe();
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.NotPendingSafe.selector);
        vault.acceptSafe();
        vm.expectEmit(address(vault));
        emit AeroStakeVault.SafeChanged(safe, s2);
        vm.prank(s2);
        vault.acceptSafe();
        assertEq(vault.safe(), s2);
        assertEq(vault.pendingSafe(), address(0));
        // The old Safe is powerless; rescues now go to the new one.
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.NotSafe.selector);
        vault.rescueNFT(PRIMARY);
        vm.prank(s2);
        vault.rescueNFT(PRIMARY);
        assertEq(ve.ownerOf(PRIMARY), s2);
    }

    function test_proposeSafe_rejectsAndCancels() public {
        vm.startPrank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, stranger));
        vault.proposeSafe(stranger); // no code
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, safe));
        vault.proposeSafe(safe);
        vm.stopPrank();
        // A recovery key with code cannot become the Safe either.
        address codeKey = _newSafe();
        vm.prank(safe);
        vault.setRecoveryKeys(codeKey, keyB);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, codeKey));
        vault.proposeSafe(codeKey);

        address s2 = _newSafe();
        vm.prank(safe);
        vault.proposeSafe(s2);
        vm.prank(safe);
        vault.proposeSafe(address(0));
        assertEq(vault.pendingSafe(), address(0));
        vm.prank(s2);
        vm.expectRevert(AeroStakeVault.NotPendingSafe.selector);
        vault.acceptSafe();
    }

    function test_setRecoveryKeys_validatesAndCancels() public {
        address s2 = _newSafe();
        uint64 id = _propose(keyA, s2);
        vm.startPrank(safe);
        vm.expectRevert(AeroStakeVault.BadRecoveryKeys.selector);
        vault.setRecoveryKeys(address(0), keyB);
        vm.expectRevert(AeroStakeVault.BadRecoveryKeys.selector);
        vault.setRecoveryKeys(keyA, keyA);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, safe));
        vault.setRecoveryKeys(safe, keyB);
        address s3 = _newSafe();
        vault.proposeSafe(s3);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, s3));
        vault.setRecoveryKeys(s3, keyB); // would block the pending handover
        address c = makeAddr("keyC");
        address d = makeAddr("keyD");
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryCancelled(id, s2, safe, AeroStakeVault.CancelReason.KeysRotated);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryKeysSet(c, d);
        vault.setRecoveryKeys(c, d);
        vm.stopPrank();
        (address pending,,,) = vault.recovery();
        assertEq(pending, address(0));
    }

    /*//////////////////////////////////////////////////////////////
                           ROLE SEPARATION (L-2)
    //////////////////////////////////////////////////////////////*/

    function test_roles_constructorKeepsKeeperApart() public {
        address[3] memory clash = [safe, keyA, keyB];
        for (uint256 i; i < clash.length; ++i) {
            AeroStakeVault.Config memory c = _config();
            c.keeper = clash[i];
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, clash[i]));
            _deploy(c, _limits());
        }
    }

    function test_roles_setKeeper() public {
        vm.prank(safe);
        vault.setDepositor(dep);
        address[4] memory clash = [safe, keyA, keyB, dep];
        for (uint256 i; i < clash.length; ++i) {
            vm.prank(safe);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, clash[i]));
            vault.setKeeper(clash[i]);
        }
        vm.prank(safe);
        vault.setKeeper(address(0)); // revoking is always allowed
        vm.prank(safe);
        vault.setKeeper(stranger);
        assertEq(vault.keeper(), stranger);
    }

    function test_roles_setDepositor() public {
        address[4] memory clash = [safe, keyA, keyB, keeper];
        for (uint256 i; i < clash.length; ++i) {
            vm.prank(safe);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, clash[i]));
            vault.setDepositor(clash[i]);
        }
        vm.prank(safe);
        vault.setDepositor(dep);
        vm.prank(safe);
        vault.setDepositor(address(0)); // closing deposits is always allowed
        assertEq(vault.depositor(), address(0));
    }

    function test_roles_setRecoveryKeys() public {
        vm.prank(safe);
        vault.setDepositor(dep);
        address c = makeAddr("keyC");
        address[3] memory clash = [keeper, dep, safe];
        for (uint256 i; i < clash.length; ++i) {
            vm.prank(safe);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, clash[i]));
            vault.setRecoveryKeys(c, clash[i]);
            vm.prank(safe);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, clash[i]));
            vault.setRecoveryKeys(clash[i], c);
        }
    }

    function test_roles_newSafeCannotBeKeeperOrDepositor() public {
        // Contracts in those roles, so only role separation can refuse them.
        address k = _newSafe();
        address d = _newSafe();
        vm.startPrank(safe);
        vault.setKeeper(k);
        vault.setDepositor(d);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, k));
        vault.proposeSafe(k);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, d));
        vault.proposeSafe(d);
        vm.stopPrank();
        vm.prank(keyA);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, k));
        vault.proposeRecovery(k);
        vm.prank(keyA);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, d));
        vault.proposeRecovery(d);
    }

    /*//////////////////////////////////////////////////////////////
                        0xEF CODE IS NOT A SAFE (I-3)
    //////////////////////////////////////////////////////////////*/

    function _delegatedEoa(string memory name) internal returns (address eoa) {
        eoa = makeAddr(name);
        // EIP-7702 delegation designator: 0xef0100 || implementation (23 bytes on the EOA).
        vm.etch(eoa, abi.encodePacked(hex"ef0100", address(new Dummy())));
        assertEq(eoa.code.length, 23);
    }

    function test_efCode_rejectedEverywhereASafeIsNamed() public {
        address delegated = _delegatedEoa("delegatedEoa");
        address nativeAsset = makeAddr("nativeAssetToken");
        vm.etch(nativeAsset, hex"ef"); // Base native-asset tokens are the single byte 0xef
        address[2] memory bad = [delegated, nativeAsset];
        for (uint256 i; i < bad.length; ++i) {
            AeroStakeVault.Config memory c = _config();
            c.safe = bad[i];
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotAContract.selector, bad[i]));
            _deploy(c, _limits());
            vm.prank(safe);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, bad[i]));
            vault.proposeSafe(bad[i]);
            vm.prank(keyA);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, bad[i]));
            vault.proposeRecovery(bad[i]);
            vm.prank(safe);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotAContract.selector, bad[i]));
            vault.setVpm(bad[i]);
        }
        // A real contract still passes.
        address real = _newSafe();
        vm.prank(safe);
        vault.proposeSafe(real);
        assertEq(vault.pendingSafe(), real);
    }

    /*//////////////////////////////////////////////////////////////
                               RECOVERY
    //////////////////////////////////////////////////////////////*/

    function _propose(address key, address s) internal returns (uint64 id) {
        vm.prank(key);
        vault.proposeRecovery(s);
        id = vault.recoveryNonce();
    }

    function _confirm(address key, address s, uint64 id) internal {
        vm.prank(key);
        vault.confirmRecovery(s, id);
    }

    function test_recovery_happyPath_exactDelayBoundary() public {
        address s2 = _newSafe();
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryProposed(1, keyA, s2);
        uint64 id = _propose(keyA, s2);
        assertEq(id, 1);
        // Not acceptable before confirmation.
        vm.prank(s2);
        vm.expectRevert(AeroStakeVault.RecoveryNotConfirmed.selector);
        vault.acceptRecovery();

        uint256 t0 = block.timestamp;
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryConfirmed(id, keyB, s2, t0 + 14 days);
        _confirm(keyB, s2, id);
        (address pending, uint64 rid, address proposer, uint64 confirmedAt) = vault.recovery();
        assertEq(pending, s2);
        assertEq(rid, id);
        assertEq(proposer, keyA);
        assertEq(confirmedAt, t0);

        vm.warp(t0 + 14 days - 1);
        vm.prank(s2);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryTooEarly.selector, t0 + 14 days));
        vault.acceptRecovery();

        // A handover the (lost) Safe had proposed must not survive.
        address s3 = _newSafe();
        vm.prank(safe);
        vault.proposeSafe(s3);

        vm.warp(t0 + 14 days);
        // Only the target can complete it, proving it can act; neither key can.
        address[3] memory notTarget = [keyA, keyB, stranger];
        for (uint256 i; i < notTarget.length; ++i) {
            vm.prank(notTarget[i]);
            vm.expectRevert(AeroStakeVault.NotRecoveryTarget.selector);
            vault.acceptRecovery();
        }
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryAccepted(id, s2);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.SafeChanged(safe, s2);
        vm.prank(s2);
        vault.acceptRecovery();
        assertEq(vault.safe(), s2);
        assertEq(vault.pendingSafe(), address(0));
        (pending,,,) = vault.recovery();
        assertEq(pending, address(0));
        vm.prank(s3);
        vm.expectRevert(AeroStakeVault.NotPendingSafe.selector);
        vault.acceptSafe();

        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.NotSafe.selector);
        vault.rescueNFT(PRIMARY);
        vm.prank(s2);
        vault.rescueNFT(PRIMARY);
        assertEq(ve.ownerOf(PRIMARY), s2);
        // Done: nothing left to accept.
        vm.prank(s2);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.acceptRecovery();
    }

    function test_recovery_keyBProposes_keyAConfirms() public {
        address s2 = _newSafe();
        uint64 id = _propose(keyB, s2);
        _confirm(keyA, s2, id);
        vm.warp(block.timestamp + 14 days);
        vm.prank(s2);
        vault.acceptRecovery();
        assertEq(vault.safe(), s2);
    }

    function test_recovery_sameKeyCannotConfirm() public {
        address s2 = _newSafe();
        uint64 id = _propose(keyA, s2);
        vm.prank(keyA);
        vm.expectRevert(AeroStakeVault.SameRecoveryKey.selector);
        vault.confirmRecovery(s2, id);
    }

    function test_recovery_reconfirmReverts() public {
        address s2 = _newSafe();
        uint64 id = _propose(keyA, s2);
        _confirm(keyB, s2, id);
        vm.warp(block.timestamp + 1 days);
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.RecoveryAlreadyConfirmed.selector);
        vault.confirmRecovery(s2, id); // cannot restart (or extend) the clock
    }

    function test_recovery_confirmMustNameTheProposedSafeAndId() public {
        address x = _newSafe();
        address y = _newSafe();
        uint64 idX = _propose(keyA, x);
        // A swaps the proposal while B's confirmation of X is in flight: B's tx must not confirm Y.
        uint64 idY = _propose(keyA, y);
        assertEq(idY, idX + 1);
        vm.prank(keyB);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryMismatch.selector, y, idY));
        vault.confirmRecovery(x, idX);
        vm.prank(keyB);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryMismatch.selector, y, idY));
        vault.confirmRecovery(y, idX); // right Safe, stale id
        vm.prank(keyB);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryMismatch.selector, y, idY));
        vault.confirmRecovery(x, idY); // right id, wrong Safe
        (address pending,,, uint64 confirmedAt) = vault.recovery();
        assertEq(pending, y);
        assertEq(confirmedAt, 0);
        _confirm(keyB, y, idY);
    }

    /// I-1: a confirmation built for a proposal the Safe vetoed cannot arm a re-proposal of the same Safe.
    function test_recovery_staleConfirmationCannotArmAReproposal() public {
        address x = _newSafe();
        uint64 first = _propose(keyA, x);
        vm.prank(safe);
        vault.cancelRecovery();
        uint64 second = _propose(keyA, x);
        assertTrue(second != first);
        vm.prank(keyB);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryMismatch.selector, x, second));
        vault.confirmRecovery(x, first);
        (,,, uint64 confirmedAt) = vault.recovery();
        assertEq(confirmedAt, 0, "the re-proposal is not armed");
    }

    function test_recovery_confirmWithoutProposalReverts() public {
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.confirmRecovery(address(1), 1);
    }

    function test_recovery_replacedAfterConfirmNeedsBothKeysAgain() public {
        address x = _newSafe();
        address y = _newSafe();
        uint64 idX = _propose(keyA, x);
        _confirm(keyB, x, idX);
        vm.warp(block.timestamp + 14 days);
        // Either key replacing the proposal resets it, even after the delay ran out.
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryCancelled(idX, x, keyB, AeroStakeVault.CancelReason.Replaced);
        uint64 idY = _propose(keyB, y);
        vm.prank(x);
        vm.expectRevert(AeroStakeVault.NotRecoveryTarget.selector);
        vault.acceptRecovery();
        vm.prank(y);
        vm.expectRevert(AeroStakeVault.RecoveryNotConfirmed.selector);
        vault.acceptRecovery();
        // B proposed this time, so only A can confirm, and a fresh 14 days run.
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.SameRecoveryKey.selector);
        vault.confirmRecovery(y, idY);
        uint256 t1 = block.timestamp;
        _confirm(keyA, y, idY);
        vm.warp(t1 + 14 days - 1);
        vm.prank(y);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryTooEarly.selector, t1 + 14 days));
        vault.acceptRecovery();
        vm.warp(t1 + 14 days);
        vm.prank(y);
        vault.acceptRecovery();
        assertEq(vault.safe(), y);
    }

    function test_recovery_safeCancelsAtEveryStep() public {
        address s2 = _newSafe();
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.cancelRecovery();
        // Before confirmation.
        uint64 id = _propose(keyA, s2);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryCancelled(id, s2, safe, AeroStakeVault.CancelReason.SafeCancelled);
        vm.prank(safe);
        vault.cancelRecovery();
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.confirmRecovery(s2, id);
        // After confirmation.
        id = _propose(keyA, s2);
        _confirm(keyB, s2, id);
        vm.prank(safe);
        vault.cancelRecovery();
        // After the delay, before the new Safe accepts.
        id = _propose(keyA, s2);
        _confirm(keyB, s2, id);
        vm.warp(block.timestamp + 30 days);
        vm.prank(safe);
        vault.cancelRecovery();
        vm.prank(s2);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.acceptRecovery();
        assertEq(vault.safe(), safe);
    }

    function test_recovery_keysRotatedMidFlight() public {
        address s2 = _newSafe();
        uint64 id = _propose(keyA, s2);
        _confirm(keyB, s2, id);
        address c = makeAddr("keyC");
        address d = makeAddr("keyD");
        vm.prank(safe);
        vault.setRecoveryKeys(c, d);
        vm.warp(block.timestamp + 14 days);
        vm.prank(s2);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.acceptRecovery();
        vm.prank(keyA);
        vm.expectRevert(AeroStakeVault.NotRecoveryKey.selector);
        vault.proposeRecovery(s2);
        // A key kept across a rotation still has to start over.
        vm.prank(safe);
        vault.setRecoveryKeys(c, keyB);
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.confirmRecovery(s2, id);
    }

    function test_recovery_safeHandoverMidFlightCancels() public {
        address s2 = _newSafe();
        address s3 = _newSafe();
        uint64 id = _propose(keyA, s2);
        _confirm(keyB, s2, id);
        vm.prank(safe);
        vault.proposeSafe(s3);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.RecoveryCancelled(id, s2, s3, AeroStakeVault.CancelReason.SafeHandover);
        vm.prank(s3);
        vault.acceptSafe();
        vm.warp(block.timestamp + 14 days);
        vm.prank(s2);
        vm.expectRevert(AeroStakeVault.NoRecoveryPending.selector);
        vault.acceptRecovery();
        assertEq(vault.safe(), s3);
    }

    function test_recovery_targetCheckedAgainAtAccept() public {
        // The Safe makes the (still pending) target its keeper: accepting would merge two roles, so it is refused.
        address s2 = _newSafe();
        uint64 id = _propose(keyA, s2);
        _confirm(keyB, s2, id);
        vm.prank(safe);
        vault.setKeeper(s2);
        vm.warp(block.timestamp + 14 days);
        vm.prank(s2);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, s2));
        vault.acceptRecovery();
    }

    function test_recovery_proposeRejectsBadTargets() public {
        address codeKey = _newSafe();
        vm.prank(safe);
        vault.setRecoveryKeys(codeKey, keyB);
        address[4] memory bad = [address(0), stranger, safe, codeKey];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(keyB);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BadNewSafe.selector, bad[i]));
            vault.proposeRecovery(bad[i]);
        }
    }

    /*//////////////////////////////////////////////////////////////
                         KEEPER: allocateGauges
    //////////////////////////////////////////////////////////////*/

    function test_allocateGauges_base_forwardsAndRefundsKeeper() public {
        vm.expectEmit(address(vault));
        emit AeroStakeVault.GaugesAllocated(PRIMARY, BASE, 5, 0, 850e18, 0, 0);
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _gl(5, 170e18), 0);
        assertEq(voter.lastSelector(), MockVoter.allocateGauges.selector);
        assertEq(voter.lastTokenId(), PRIMARY);
        assertEq(voter.lastChainId(), BASE);
        assertEq(voter.lastLength(), 5);
        assertEq(voter.lastGasLimit(), 0);
        assertEq(voter.lastRefund(), keeper);
    }

    function test_allocateGauges_leafChain_forwardsValue_noGate2() public {
        // Ethereum gauges cannot be checked on Base: unknown, unactivated addresses pass the vault.
        IVoter.GaugeAllocation[] memory g = new IVoter.GaugeAllocation[](5);
        for (uint256 i; i < 5; ++i) {
            g[i] = IVoter.GaugeAllocation({gauge: address(uint160(0x5000 + i)), allocated: 20e18, data: ""});
        }
        vm.prank(keeper);
        vault.allocateGauges{value: 0.02 ether}(PRIMARY, ETH, g, 400_000);
        assertEq(voter.lastValue(), 0.02 ether);
        assertEq(voter.lastGasLimit(), 400_000);
        assertEq(voter.lastRefund(), keeper);
        assertEq(address(vault).balance, 0);
    }

    function test_allocateGauges_requiresHeldAndOwned() public {
        ve.mint(safe, SECOND, 1e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, SECOND));
        vault.allocateGauges(SECOND, BASE, _gl(5, 1), 0);
        vm.prank(safe);
        vault.rescueNFT(PRIMARY);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, PRIMARY));
        vault.allocateGauges(PRIMARY, BASE, _gl(5, 170e18), 0);
    }

    function test_allocateGauges_chainNotAllowed() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotAllowed.selector, OP));
        vault.allocateGauges(PRIMARY, OP, _gl(5, 1), 1);
        _setChain(ETH, false, 0, 3000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotAllowed.selector, ETH));
        vault.allocateGauges(PRIMARY, ETH, _withDealloc(new IVoter.GaugeAllocation[](0), 100e18), 1);
    }

    function test_allocateGauges_notAscending() public {
        IVoter.GaugeAllocation[] memory g = _gl(6, 100e18);
        g[3].gauge = g[2].gauge; // duplicate
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotAscending.selector);
        vault.allocateGauges(PRIMARY, BASE, g, 0);
        g = _gl(6, 100e18);
        (g[1].gauge, g[2].gauge) = (g[2].gauge, g[1].gauge); // descending pair
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotAscending.selector);
        vault.allocateGauges(PRIMARY, BASE, g, 0);
    }

    function test_allocateGauges_zeroGaugeEntry() public {
        IVoter.GaugeAllocation[] memory g = _gl(6, 100e18);
        g[0].gauge = address(0);
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.ZeroGaugeEntry.selector);
        vault.allocateGauges(PRIMARY, ETH, g, 1);
    }

    function test_allocateGauges_dataMustBeEmpty() public {
        IVoter.GaugeAllocation[] memory g = _gl(5, 170e18);
        g[4].data = hex"01";
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.GaugeDataNotEmpty.selector);
        vault.allocateGauges(PRIMARY, BASE, g, 0);
        IVoter.GaugeAllocation[] memory d = _withDealloc(_gl(5, 20e18), 0);
        d[5].allocated = 0;
        d[5].data = hex"00";
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.GaugeDataNotEmpty.selector);
        vault.allocateGauges(PRIMARY, ETH, d, 1);
    }

    function test_allocateGauges_baseGate2() public {
        IVoter.GaugeAllocation[] memory g = _gl(5, 170e18);
        address x = gauges[2];

        leaf.setActivated(x, false);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GaugeNotLive.selector, x));
        vault.allocateGauges(PRIMARY, BASE, g, 0);
        leaf.setActivated(x, true);

        registry.setEmissionCap(x, 0);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GaugeNotLive.selector, x));
        vault.allocateGauges(PRIMARY, BASE, g, 0);
        registry.setEmissionCap(x, 1);

        address pool = registry.gaugeToTarget(x);
        registry.setGaugeToTarget(x, address(0));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GaugeNotLive.selector, x));
        vault.allocateGauges(PRIMARY, BASE, g, 0);
        registry.setGaugeToTarget(x, pool);

        registry.setTargetToGauge(pool, address(0xdead)); // the pool has a newer gauge
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GaugeNotLive.selector, x));
        vault.allocateGauges(PRIMARY, BASE, g, 0);
        registry.setTargetToGauge(pool, x);

        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, g, 0);
    }

    function test_allocateGauges_capExactBoundary() public {
        // 5 x exactly 20% passes.
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _gl(5, 170e18), 0);
        // One wei over 20% fails.
        uint256[] memory a = new uint256[](5);
        a[0] = 170e18 + 1;
        a[1] = 170e18 - 1;
        a[2] = 170e18;
        a[3] = 170e18;
        a[4] = 170e18;
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.GaugeOverCap.selector);
        vault.allocateGauges(PRIMARY, BASE, _glAmounts(a), 0);
        // Four gauges can never satisfy a 20% cap; one gauge needs a 100% cap.
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.GaugeOverCap.selector);
        vault.allocateGauges(PRIMARY, BASE, _gl(4, 212.5e18), 0);
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.GaugeOverCap.selector);
        vault.allocateGauges(PRIMARY, BASE, _gl(1, 850e18), 0);
        _setLimits(10_000, 100);
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _gl(1, 850e18), 0);
    }

    function test_allocateGauges_deallocKeepsChainAtMinExactly() public {
        // Base 850 of 1000, floor 60%: returning 250 leaves exactly 600 (60%).
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _withDealloc(_gl(6, 100e18), 250e18), 0);
        // Returning one more wei leaves 59.99..%.
        uint256[] memory a = new uint256[](6);
        for (uint256 i; i < 6; ++i) {
            a[i] = 100e18;
        }
        a[5] = 100e18 - 1;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, BASE));
        vault.allocateGauges(PRIMARY, BASE, _withDealloc(_glAmounts(a), 250e18 + 1), 0);
    }

    function test_allocateGauges_primaryCannotFullyExitAFlooredChain() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, BASE));
        vault.allocateGauges(PRIMARY, BASE, _lone(DEALLOC, 850e18), 0);
        // Ethereum has no floor: a full exit is fine.
        vm.prank(keeper);
        vault.allocateGauges{value: 0.01 ether}(PRIMARY, ETH, _lone(DEALLOC, 100e18), 400_000);
        assertEq(voter.lastValue(), 0.01 ether);
    }

    function test_allocateGauges_secondaryMayFullyExitForMerge() public {
        _deposit(SECOND, 100e18);
        voter.setCommitted(SECOND, 100e18);
        voter.setBooking(SECOND, BASE, 100e18);
        // A lone DEALLOC of the whole booking: allowed for a non-primary stake despite Base's floor.
        vm.prank(keeper);
        vault.allocateGauges(SECOND, BASE, _lone(DEALLOC, 100e18), 0);
        // A partial return still respects the floor: 50 left of 100 is under 60%.
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, BASE));
        vault.allocateGauges(SECOND, BASE, _withDealloc(_gl(5, 10e18), 50e18), 0);
        vm.prank(keeper);
        vault.allocateGauges(SECOND, BASE, _withDealloc(_gl(5, 12e18), 40e18), 0);
    }

    function test_allocateGauges_emptyList() public {
        // Valid only when the chain booking is zero (Aero checks); the vault adds nothing.
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, new IVoter.GaugeAllocation[](0), 0);
        assertEq(voter.lastLength(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                         KEEPER: allocateChains
    //////////////////////////////////////////////////////////////*/

    function test_allocateChains_forwardsAndRefundsKeeper() public {
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](2);
        d[0] = IVoter.ChainAllocationDispatch({chainId: ETH, delta: 50e18, gasLimit: 300_000, value: 0.01 ether});
        d[1] = IVoter.ChainAllocationDispatch({chainId: RH, delta: 0, gasLimit: 300_000, value: 0.01 ether});
        vm.expectEmit(address(vault));
        emit AeroStakeVault.ChainsAllocated(PRIMARY, 2, 0, 0.02 ether);
        vm.prank(keeper);
        vault.allocateChains{value: 0.02 ether}(PRIMARY, d);
        assertEq(voter.lastSelector(), MockVoter.allocateChains.selector);
        assertEq(voter.lastLength(), 2);
        assertEq(voter.lastValue(), 0.02 ether);
        assertEq(voter.lastRefund(), keeper);
    }

    function test_allocateChains_chainNotAllowed() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotAllowed.selector, OP));
        vault.allocateChains(PRIMARY, _chains1(OP, 0));
    }

    function test_allocateChains_notAscending() public {
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](2);
        d[0] = IVoter.ChainAllocationDispatch({chainId: RH, delta: 0, gasLimit: 1, value: 0});
        d[1] = IVoter.ChainAllocationDispatch({chainId: ETH, delta: 0, gasLimit: 1, value: 0});
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotAscending.selector);
        vault.allocateChains(PRIMARY, d);
        d[1].chainId = RH; // duplicate
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotAscending.selector);
        vault.allocateChains(PRIMARY, d);
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotAscending.selector);
        vault.allocateChains(PRIMARY, _chains1(0, 0)); // CHAIN0
    }

    function test_allocateChains_maxExactBoundary() public {
        // Ethereum 100 of 1000 booked, ceiling 30%: +200 reaches exactly 30%.
        vm.prank(keeper);
        vault.allocateChains(PRIMARY, _chains1(ETH, 200e18));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.AboveChainMax.selector, ETH));
        vault.allocateChains(PRIMARY, _chains1(ETH, 200e18 + 1));
    }

    function test_allocateChains_zeroDeltaPokeAboveCeilingAllowed() public {
        _setChain(ETH, true, 0, 500); // Ethereum already holds 10% > 5%
        vm.prank(keeper);
        vault.allocateChains(PRIMARY, _chains1(ETH, 0));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.AboveChainMax.selector, ETH));
        vault.allocateChains(PRIMARY, _chains1(ETH, 1));
    }

    function test_allocateChains_requiresHeld() public {
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, SECOND));
        vault.allocateChains(SECOND, _chains1(ETH, 0));
    }

    /*//////////////////////////////////////////////////////////////
                            KEEPER: allocate
    //////////////////////////////////////////////////////////////*/

    function _gaugeDispatch(uint256 chainId, IVoter.GaugeAllocation[] memory g)
        internal
        view
        returns (IVoter.GaugeAllocationDispatch memory)
    {
        // Remote legs carry gas 1, the unit limits' floor; Base needs none.
        return
            IVoter.GaugeAllocationDispatch({chainId: chainId, gasLimit: chainId == BASE ? 0 : 1, value: 0, gauges: g});
    }

    function test_allocate_forwardsAndRefundsKeeper() public {
        IVoter.GaugeAllocationDispatch[] memory gd = new IVoter.GaugeAllocationDispatch[](2);
        gd[0] = _gaugeDispatch(ETH, _gl(5, 40e18));
        gd[1] = _gaugeDispatch(BASE, _gl(5, 170e18));
        // ETH before BASE only when ETH (1) < BASE (31337): true for the test chain.
        assertLt(ETH, BASE);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.Allocated(PRIMARY, 1, 2, 0, 0.03 ether);
        vm.prank(keeper);
        vault.allocate{value: 0.03 ether}(PRIMARY, _chains1(ETH, 100e18), gd);
        assertEq(voter.lastSelector(), MockVoter.allocate.selector);
        assertEq(voter.lastGaugeLists(), 2);
        assertEq(voter.lastValue(), 0.03 ether);
        assertEq(voter.lastRefund(), keeper);
    }

    function test_allocate_appliesChainAndGaugeChecks() public {
        IVoter.GaugeAllocationDispatch[] memory gd = new IVoter.GaugeAllocationDispatch[](1);
        gd[0] = _gaugeDispatch(BASE, _gl(5, 170e18));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.AboveChainMax.selector, ETH));
        vault.allocate(PRIMARY, _chains1(ETH, 200e18 + 1), gd);

        leaf.setActivated(gauges[0], false);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GaugeNotLive.selector, gauges[0]));
        vault.allocate(PRIMARY, new IVoter.ChainAllocationDispatch[](0), gd);
        leaf.setActivated(gauges[0], true);

        gd[0] = _gaugeDispatch(OP, _gl(5, 1));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotAllowed.selector, OP));
        vault.allocate(PRIMARY, new IVoter.ChainAllocationDispatch[](0), gd);

        gd[0] = _gaugeDispatch(BASE, _withDealloc(_gl(5, 100e18), 350e18)); // leaves 50%
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, BASE));
        vault.allocate(PRIMARY, new IVoter.ChainAllocationDispatch[](0), gd);
    }

    function test_allocate_gaugeDispatchesNotAscending() public {
        IVoter.GaugeAllocationDispatch[] memory gd = new IVoter.GaugeAllocationDispatch[](2);
        gd[0] = _gaugeDispatch(ETH, _gl(5, 20e18));
        gd[1] = _gaugeDispatch(ETH, _gl(5, 20e18));
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.NotAscending.selector);
        vault.allocate(PRIMARY, new IVoter.ChainAllocationDispatch[](0), gd);
    }

    /*//////////////////////////////////////////////////////////////
                       KEEPER: reanchor / claims
    //////////////////////////////////////////////////////////////*/

    function test_reanchor_isEmptyAllocateChainsWithoutValue() public {
        vm.expectEmit(address(vault));
        emit AeroStakeVault.Reanchored(PRIMARY);
        vm.prank(keeper);
        vault.reanchor(PRIMARY);
        assertEq(voter.lastSelector(), MockVoter.allocateChains.selector);
        assertEq(voter.lastLength(), 0);
        assertEq(voter.lastValue(), 0);
        assertEq(voter.lastRefund(), keeper);
    }

    function test_claimRewards_recipientMustMatch() public {
        address fwd = makeAddr("forwarder");
        address ethVault = makeAddr("ethVault");
        vm.startPrank(safe);
        vault.setRewardRecipient(BASE, fwd);
        vault.setRewardRecipient(ETH, ethVault);
        vm.stopPrank();

        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](2);
        p[0] = _claim(ETH, ethVault);
        p[1] = _claim(BASE, fwd);
        vm.prank(keeper);
        vault.claimRewards{value: 0.01 ether}(PRIMARY, p);
        assertEq(voter.lastSelector(), MockVoter.claimRewards.selector);
        assertEq(voter.lastLength(), 2);
        assertEq(voter.lastValue(), 0.01 ether);
        assertEq(voter.lastRefund(), keeper);

        p[1].recipient = keeper;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.WrongRecipient.selector, BASE));
        vault.claimRewards(PRIMARY, p);

        // No recipient set for Robinhood: no claim there, whatever the leg says (zero included).
        IVoter.ClaimRewardsParams[] memory r = new IVoter.ClaimRewardsParams[](1);
        r[0] = _claim(RH, address(0));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.WrongRecipient.selector, RH));
        vault.claimRewards(PRIMARY, r);

        // The Safe switching a recipient off blocks claims there.
        vm.prank(safe);
        vault.setRewardRecipient(ETH, address(0));
        p[1].recipient = fwd;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.WrongRecipient.selector, ETH));
        vault.claimRewards(PRIMARY, p);
    }

    function test_claimRewards_requiresHeld() public {
        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](1);
        p[0] = _claim(BASE, address(1));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, SECOND));
        vault.claimRewards(SECOND, p);
    }

    /*//////////////////////////////////////////////////////////////
                             KEEPER: merge
    //////////////////////////////////////////////////////////////*/

    MockVPM m;

    function _mergeSetup(uint128 amount, uint256 feePips) internal {
        _deposit(SECOND, amount);
        m = new MockVPM(ve);
        m.setFeePips(feePips);
        vm.prank(safe);
        vault.setVpm(address(m));
    }

    function test_merge_movesNetIntoPrimary_clearsApproval_dropsEmptiedSource() public {
        _mergeSetup(100e18, 5000); // 0.5% fee; cap 1%
        uint256 logBefore = ve.approvalLogLength();
        vm.expectEmit(address(vault));
        emit AeroStakeVault.StakeRemoved(SECOND);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.Merged(SECOND, 100e18, 99.5e18, 0);
        vm.prank(keeper);
        vault.merge(SECOND, 100e18, 99.5e18);
        assertEq(ve.staked(PRIMARY).amount, 1099.5e18);
        assertEq(ve.staked(SECOND).amount, 0);
        // The VPM was approved for the source during the call, never for the primary.
        assertEq(m.sourceApprovalSeen(), address(m));
        assertEq(m.primaryApprovalSeen(), address(0));
        assertEq(m.recipientSeen(), address(vault));
        assertEq(ve.getApproved(SECOND), address(0));
        assertEq(ve.getApproved(PRIMARY), address(0));
        // Exactly two approvals happened: VPM on the source, then zero on the source.
        assertEq(ve.approvalLogLength() - logBefore, 2);
        assertEq(ve.approvalLogIds(logBefore), SECOND);
        assertEq(ve.approvalLogTo(logBefore), address(m));
        assertEq(ve.approvalLogIds(logBefore + 1), SECOND);
        assertEq(ve.approvalLogTo(logBefore + 1), address(0));
        // The emptied shell stays in the vault (Aero never burns it) but is no longer held.
        assertEq(ve.ownerOf(SECOND), address(vault));
        assertFalse(vault.isHeld(SECOND));
        vm.prank(safe);
        vault.rescueNFT(SECOND);
        assertEq(ve.ownerOf(SECOND), safe);
    }

    function test_merge_partialKeepsSourceHeld() public {
        _mergeSetup(100e18, 0);
        vm.prank(keeper);
        vault.merge(SECOND, 40e18, 40e18);
        assertTrue(vault.isHeld(SECOND));
        assertEq(ve.staked(SECOND).amount, 60e18);
        assertEq(ve.staked(PRIMARY).amount, 1040e18);
        assertEq(ve.getApproved(SECOND), address(0));
    }

    function test_merge_minPrimaryIncreaseEnforced() public {
        _mergeSetup(100e18, 5000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.MergeShortfall.selector, 99.5e18));
        vault.merge(SECOND, 100e18, 99.5e18 + 1);
        vm.prank(keeper);
        vault.merge(SECOND, 100e18, 99.5e18);
    }

    function test_merge_feeCeilingHoldsEvenWithZeroMinimum() public {
        _mergeSetup(100e18, 10_001); // 1.0001% > 1% cap
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.MergeShortfall.selector, 100e18 - 1.0001e18));
        vault.merge(SECOND, 100e18, 0);
        m.setFeePips(10_000); // exactly 1%
        vm.prank(keeper);
        vault.merge(SECOND, 100e18, 0);
        assertEq(ve.staked(PRIMARY).amount, 1099e18);
    }

    function test_merge_preconditions() public {
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.VpmNotSet.selector);
        vault.merge(SECOND, 1, 0);
        _mergeSetup(100e18, 0);
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.SourceIsPrimary.selector);
        vault.merge(PRIMARY, 1, 0);
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.ZeroAmount.selector);
        vault.merge(SECOND, 0, 0);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, THIRD));
        vault.merge(THIRD, 1, 0);
        vm.prank(safe);
        vault.rescueNFT(PRIMARY);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, PRIMARY));
        vault.merge(SECOND, 1, 0);
    }

    function test_merge_restrictedVpmRevertBubbles() public {
        _mergeSetup(100e18, 0);
        m.setRestricted(true);
        vm.prank(keeper);
        vm.expectRevert(MockVPM.NotRegistered.selector);
        vault.merge(SECOND, 100e18, 0);
        assertEq(ve.getApproved(SECOND), address(0));
    }

    function test_merge_vpmTakingTheNftReverts() public {
        _mergeSetup(100e18, 0);
        m.setMode(MockVPM.Mode.StealNft, stranger);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.SourceLost.selector, SECOND));
        vault.merge(SECOND, 100e18, 0);
        assertEq(ve.ownerOf(SECOND), address(vault));
    }

    function test_merge_vpmDrainingTheSourceReverts() public {
        _mergeSetup(100e18, 0);
        m.setMode(MockVPM.Mode.Drain, stranger);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.MergeShortfall.selector, 0));
        vault.merge(SECOND, 100e18, 0);
        assertEq(ve.staked(SECOND).amount, 100e18);
    }

    function test_merge_goneSourceDroppedFromHeld() public {
        _mergeSetup(100e18, 0);
        m.setMode(MockVPM.Mode.BurnSource, address(0));
        vm.prank(keeper);
        vault.merge(SECOND, 100e18, 100e18);
        assertFalse(vault.isHeld(SECOND));
        assertEq(ve.staked(PRIMARY).amount, 1100e18);
    }

    /*//////////////////////////////////////////////////////////////
                              RE-ENTRANCY
    //////////////////////////////////////////////////////////////*/

    function _reentrantKeeper() internal returns (ReentrantKeeper k) {
        k = new ReentrantKeeper();
        k.setVault(address(vault), PRIMARY);
        vm.prank(safe);
        vault.setKeeper(address(k));
        vm.deal(address(k), 1 ether);
    }

    function test_reentrancy_viaRefundRecipient() public {
        ReentrantKeeper k = _reentrantKeeper();
        voter.setRefundAmount(1);
        vm.prank(safe);
        vault.setRewardRecipient(BASE, stranger);
        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](1);
        p[0] = _claim(BASE, stranger);
        bytes[4] memory calls = [
            abi.encodeCall(vault.allocateChains, (PRIMARY, _chains1(ETH, 0))),
            abi.encodeCall(vault.allocateGauges, (PRIMARY, BASE, _gl(5, 170e18), 0)),
            abi.encodeCall(vault.claimRewards, (PRIMARY, p)),
            abi.encodeCall(vault.allocate, (PRIMARY, _chains1(ETH, 0), new IVoter.GaugeAllocationDispatch[](0)))
        ];
        for (uint256 i; i < calls.length; ++i) {
            uint256 n = voter.calls();
            k.act{value: 1}(calls[i]);
            assertEq(voter.calls(), n + 1, "outer call ran once");
            assertFalse(k.reentered(), "re-entered");
            assertEq(bytes4(k.lastError()), AeroStakeVault.Reentrancy.selector, "not the guard");
        }
        // Outside a call the keeper contract can still act.
        k.act(abi.encodeCall(vault.reanchor, (PRIMARY)));
    }

    function test_reentrancy_viaVpmDuringMerge() public {
        _mergeSetup(100e18, 0);
        ReentrantKeeper k = _reentrantKeeper();
        m.setMode(MockVPM.Mode.CallBack, address(0));
        m.setCallBack(IReenterTarget(address(k)));
        k.act(abi.encodeCall(vault.merge, (SECOND, uint128(100e18), uint256(100e18))));
        assertFalse(k.reentered());
        assertEq(bytes4(k.lastError()), AeroStakeVault.Reentrancy.selector);
    }

    /*//////////////////////////////////////////////////////////////
                         REMOTE GAS FLOOR (I-6)
    //////////////////////////////////////////////////////////////*/

    function _setChainGas(uint256 chainId, bool allowed, uint16 minBps, uint16 maxBps, uint32 gas) internal {
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: chainId,
            allowed: allowed,
            minBps: minBps,
            maxBps: maxBps,
            minGasLimit: gas,
            // R3-I1: off Base the emergency floor may not sit below the chain floor.
            emergencyMinGasLimit: gas
        });
        vm.prank(safe);
        vault.setChainLimits(l);
    }

    function _leg(uint256 chainId, uint256 delta, uint256 gas)
        internal
        pure
        returns (IVoter.ChainAllocationDispatch memory)
    {
        return IVoter.ChainAllocationDispatch({chainId: chainId, delta: uint128(delta), gasLimit: gas, value: 0});
    }

    function test_minGas_storedAndReported() public {
        vm.expectEmit(address(vault));
        emit AeroStakeVault.ChainLimitSet(ETH, true, 0, 3000, 500_000, 500_000);
        _setChainGas(ETH, true, 0, 3000, 500_000);
        (,,, uint32 minGas, uint32 emergencyGas) = vault.chainLimits(ETH);
        assertEq(minGas, 500_000);
        assertEq(emergencyGas, 500_000);
    }

    function test_minGas_allocateGaugesRemoteBoundary() public {
        _setChainGas(ETH, true, 0, 3000, 500_000);
        IVoter.GaugeAllocation[] memory g = _gl(5, 20e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.allocateGauges(PRIMARY, ETH, g, 499_999);
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, ETH, g, 500_000);
        assertEq(voter.lastGasLimit(), 500_000);
    }

    function test_minGas_allocateChainsEveryLeg() public {
        _setChainGas(ETH, true, 0, 3000, 500_000);
        _setChainGas(RH, true, 0, 2000, 400_000);
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](2);
        d[0] = _leg(ETH, 0, 500_000);
        d[1] = _leg(RH, 0, 399_999);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, RH, 399_999));
        vault.allocateChains(PRIMARY, d);
        d[0].gasLimit = 1;
        d[1].gasLimit = 400_000;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 1));
        vault.allocateChains(PRIMARY, d);
        d[0].gasLimit = 500_000;
        vm.prank(keeper);
        vault.allocateChains(PRIMARY, d);
    }

    function test_minGas_allocateChainAndGaugeLegs() public {
        _setChainGas(ETH, true, 0, 3000, 500_000);
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](1);
        d[0] = _leg(ETH, 0, 500_000);
        IVoter.GaugeAllocationDispatch[] memory gd = new IVoter.GaugeAllocationDispatch[](1);
        gd[0] = IVoter.GaugeAllocationDispatch({chainId: ETH, gasLimit: 499_999, value: 0, gauges: _gl(5, 20e18)});
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.allocate(PRIMARY, d, gd);
        gd[0].gasLimit = 500_000;
        d[0].gasLimit = 499_999;
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.allocate(PRIMARY, d, gd);
        d[0].gasLimit = 500_000;
        vm.prank(keeper);
        vault.allocate(PRIMARY, d, gd);
    }

    function test_minGas_claimRewardsRemoteLeg() public {
        _setChainGas(ETH, true, 0, 3000, 500_000);
        address fwd = makeAddr("forwarder");
        address ethVault = makeAddr("ethVault");
        vm.startPrank(safe);
        vault.setRewardRecipient(BASE, fwd);
        vault.setRewardRecipient(ETH, ethVault);
        vm.stopPrank();
        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](2);
        p[0] = _claim(ETH, ethVault);
        p[0].gasLimit = 499_999;
        p[1] = _claim(BASE, fwd); // gas 0 on Base
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.claimRewards(PRIMARY, p);
        p[0].gasLimit = 500_000;
        vm.prank(keeper);
        vault.claimRewards(PRIMARY, p);
    }

    function test_minGas_emergencyDeallocateAndClearOperator() public {
        _setChainGas(ETH, true, 0, 3000, 500_000);
        _deposit(SECOND, 10e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.emergencyDeallocate(PRIMARY, ETH, 499_999);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.clearLeafOperator(SECOND, ETH, 499_999);
        vm.prank(keeper);
        vault.emergencyDeallocate(PRIMARY, ETH, 500_000);
        vm.prank(keeper);
        vault.clearLeafOperator(SECOND, ETH, 500_000);
    }

    function test_minGas_baseIsExempt() public {
        _setChainGas(BASE, true, 6000, 10_000, 1_000_000);
        _deposit(SECOND, 10e18);
        vm.startPrank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _gl(5, 170e18), 0);
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](1);
        d[0] = _leg(BASE, 0, 0);
        vault.allocateChains(PRIMARY, d);
        vault.clearLeafOperator(SECOND, BASE, 0);
        vault.emergencyDeallocate(PRIMARY, BASE, 0);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                         SUNSET CHAINS (I-7)
    //////////////////////////////////////////////////////////////*/

    function test_sunset_primaryMayFullyExitDespiteFloor() public {
        _setChain(ETH, true, 500, 3000); // Ethereum holds 10% of the primary; floor 5%
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, ETH));
        vault.allocateGauges(PRIMARY, ETH, _lone(DEALLOC, 100e18), 1);
        voter.setStatus(ETH, IVoter.ChainStatus.Suspended); // only Sunset qualifies
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, ETH));
        vault.allocateGauges(PRIMARY, ETH, _lone(DEALLOC, 100e18), 1);
        voter.setStatus(ETH, IVoter.ChainStatus.Sunset);
        // A partial return on a Sunset chain still respects the floor (Aero would refuse it anyway).
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, ETH));
        vault.allocateGauges(PRIMARY, ETH, _withDealloc(_gl(5, 8e18), 60e18), 1);
        // The lone DEALLOC (Aero's only accepted Sunset list) goes through.
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, ETH, _lone(DEALLOC, 100e18), 1);
        assertEq(voter.lastSelector(), MockVoter.allocateGauges.selector);
    }

    function test_sunset_baseFloorToo() public {
        voter.setStatus(BASE, IVoter.ChainStatus.Sunset);
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _lone(DEALLOC, 850e18), 0);
        assertEq(voter.allocationChainAmounts(PRIMARY, 0), 850e18);
    }

    /*//////////////////////////////////////////////////////////////
                   KEEPER: emergencyDeallocate (I-8)
    //////////////////////////////////////////////////////////////*/

    function test_emergencyDeallocate_forwardsAndReports() public {
        // No "allowed" or floor check: Aero gates it (Suspended + governance switch), and it only returns weight.
        _setChain(ETH, false, 3000, 3000);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.EmergencyDeallocated(PRIMARY, ETH, 100e18, 100e18, 0.01 ether);
        vm.prank(keeper);
        vault.emergencyDeallocate{value: 0.01 ether}(PRIMARY, ETH, 400_000);
        assertEq(voter.lastSelector(), MockVoter.emergencyDeallocate.selector);
        assertEq(voter.lastTokenId(), PRIMARY);
        assertEq(voter.lastChainId(), ETH);
        assertEq(voter.lastGasLimit(), 400_000);
        assertEq(voter.lastValue(), 0.01 ether);
        assertEq(voter.lastRefund(), keeper);
    }

    function test_emergencyDeallocate_requiresHeld() public {
        ve.mint(safe, SECOND, 1e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, SECOND));
        vault.emergencyDeallocate(SECOND, ETH, 400_000);
    }

    /*//////////////////////////////////////////////////////////////
                   KEEPER: clearLeafOperator (I-9.4)
    //////////////////////////////////////////////////////////////*/

    function test_clearLeafOperator_setsZeroAndRefundsKeeper() public {
        _deposit(SECOND, 10e18);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.LeafOperatorCleared(SECOND, ETH, 0.01 ether);
        vm.prank(keeper);
        vault.clearLeafOperator{value: 0.01 ether}(SECOND, ETH, 300_000);
        assertEq(voter.lastSelector(), MockVoter.setOperator.selector);
        assertEq(voter.lastTokenId(), SECOND);
        assertEq(voter.lastChainId(), ETH);
        assertEq(voter.lastOperator(), address(0));
        assertEq(voter.lastGasLimit(), 300_000);
        assertEq(voter.lastValue(), 0.01 ether);
        assertEq(voter.lastRefund(), keeper);
        vm.prank(keeper);
        vault.clearLeafOperator(SECOND, BASE, 0);
        assertEq(voter.lastChainId(), BASE);
    }

    function test_clearLeafOperator_neverThePrimary() public {
        vm.prank(keeper);
        vm.expectRevert(AeroStakeVault.PrimaryOperatorLocked.selector);
        vault.clearLeafOperator(PRIMARY, BASE, 0);
    }

    function test_clearLeafOperator_requiresHeldAndAllowedChain() public {
        ve.mint(safe, THIRD, 1e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.NotHeld.selector, THIRD));
        vault.clearLeafOperator(THIRD, ETH, 300_000);
        _deposit(SECOND, 10e18);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotAllowed.selector, OP));
        vault.clearLeafOperator(SECOND, OP, 300_000);
    }

    /*//////////////////////////////////////////////////////////////
                     VOTE-MOVEMENT EVENTS (L-1a)
    //////////////////////////////////////////////////////////////*/

    function test_events_baseDeallocReportsWhatMoved() public {
        // Base 850 -> 600 kept over 6 gauges, 250 back on CHAIN0 in the same call.
        vm.expectEmit(address(vault));
        emit AeroStakeVault.GaugesAllocated(PRIMARY, BASE, 7, 250e18, 600e18, 250e18, 0);
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _withDealloc(_gl(6, 100e18), 250e18), 0);
    }

    function test_events_remoteDeallocReportsKeptAndIdle() public {
        // Off Base the return lands later: kept is the chain after it lands, idle is still CHAIN0 now.
        vm.expectEmit(address(vault));
        emit AeroStakeVault.GaugesAllocated(PRIMARY, ETH, 1, 100e18, 0, 0, 0.01 ether);
        vm.prank(keeper);
        vault.allocateGauges{value: 0.01 ether}(PRIMARY, ETH, _lone(DEALLOC, 100e18), 1);
    }

    function test_events_chainLegsReportNewBookings() public {
        voter.setBooking(PRIMARY, 0, 150e18);
        voter.setBooking(PRIMARY, BASE, 700e18);
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](2);
        d[0] = _leg(ETH, 100e18, 1);
        d[1] = _leg(RH, 50e18, 1);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.ChainBooked(PRIMARY, ETH, 100e18, 200e18);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.ChainBooked(PRIMARY, RH, 50e18, 100e18);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.ChainsAllocated(PRIMARY, 2, 0, 0);
        vm.prank(keeper);
        vault.allocateChains(PRIMARY, d);
    }

    function test_events_allocateReportsLegsAndLists() public {
        voter.setBooking(PRIMARY, 0, 150e18);
        voter.setBooking(PRIMARY, BASE, 700e18);
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](1);
        d[0] = _leg(BASE, 150e18, 0);
        IVoter.GaugeAllocationDispatch[] memory gd = new IVoter.GaugeAllocationDispatch[](2);
        gd[0] = IVoter.GaugeAllocationDispatch({
            chainId: ETH,
            gasLimit: 1,
            value: 0.01 ether,
            gauges: _lone(DEALLOC, 100e18)
        });
        gd[1] = _gaugeDispatch(BASE, _gl(5, 170e18));
        vm.expectEmit(address(vault));
        emit AeroStakeVault.ChainBooked(PRIMARY, BASE, 150e18, 850e18);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.GaugesAllocated(PRIMARY, ETH, 1, 100e18, 0, 0, 0.01 ether);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.GaugesAllocated(PRIMARY, BASE, 5, 0, 850e18, 0, 0);
        vm.expectEmit(address(vault));
        emit AeroStakeVault.Allocated(PRIMARY, 1, 2, 0, 0.01 ether);
        vm.prank(keeper);
        vault.allocate{value: 0.01 ether}(PRIMARY, d, gd);
    }

    /*//////////////////////////////////////////////////////////////
                     MERGE FEE HARD BOUND (I-4)
    //////////////////////////////////////////////////////////////*/

    function test_mergeFeeCeiling_hardBoundIsFivePercent() public {
        assertEq(vault.MAX_MERGE_FEE_BPS(), 500);
        _setLimits(2000, 500);
        assertEq(vault.maxMergeFeeBps(), 500);
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setGlobalLimits(2000, 501);
        // At the bound, a 5% fee merges and 5.0001% does not, even with a zero minimum.
        _mergeSetup(100e18, 50_001);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.MergeShortfall.selector, 100e18 - 5.0001e18));
        vault.merge(SECOND, 100e18, 0);
        m.setFeePips(50_000);
        vm.prank(keeper);
        vault.merge(SECOND, 100e18, 0);
        assertEq(ve.staked(PRIMARY).amount, 1095e18);
    }

    /*//////////////////////////////////////////////////////////////
               UNCONFIGURED CHAINS AND THE EMERGENCY FLOOR (R2-1)
    //////////////////////////////////////////////////////////////*/

    function _setChainFloors(uint256 chainId, bool allowed, uint32 gas, uint32 emergencyGas) internal {
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = AeroStakeVault.ChainLimitUpdate({
            chainId: chainId,
            allowed: allowed,
            minBps: 0,
            maxBps: allowed ? 10_000 : 0,
            minGasLimit: gas,
            emergencyMinGasLimit: emergencyGas
        });
        vm.prank(safe);
        vault.setChainLimits(l);
    }

    function test_unconfiguredChain_noKeeperMessageGoesThere() public {
        // OP was never given limits: no floor, so it counts as unconfigured, even for emergencyDeallocate.
        (,,, uint32 g,) = vault.chainLimits(OP);
        assertEq(g, 0);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotConfigured.selector, OP));
        vault.emergencyDeallocate(PRIMARY, OP, 10_000_000);
        // Allowed but without a floor: every remote leg is refused.
        _setChainFloors(OP, true, 0, 0);
        _deposit(SECOND, 10e18);
        vm.prank(safe);
        vault.setRewardRecipient(OP, makeAddr("opVault"));
        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](1);
        p[0] = _claim(OP, makeAddr("opVault"));
        p[0].gasLimit = 5_000_000;
        IVoter.ChainAllocationDispatch[] memory d = new IVoter.ChainAllocationDispatch[](1);
        d[0] = _leg(OP, 0, 5_000_000);
        bytes[5] memory calls = [
            abi.encodeCall(vault.allocateGauges, (PRIMARY, OP, _gl(5, 1), 5_000_000)),
            abi.encodeCall(vault.allocateChains, (PRIMARY, d)),
            abi.encodeCall(vault.claimRewards, (PRIMARY, p)),
            abi.encodeCall(vault.clearLeafOperator, (SECOND, OP, 5_000_000)),
            abi.encodeCall(vault.emergencyDeallocate, (PRIMARY, OP, 10_000_000))
        ];
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(keeper);
            (bool ok, bytes memory ret) = address(vault).call(calls[i]);
            assertFalse(ok);
            assertEq(ret, abi.encodeWithSelector(AeroStakeVault.ChainNotConfigured.selector, OP));
        }
        // Base never needs a floor.
        _setChainFloors(BASE, true, 0, 0);
        vm.prank(keeper);
        vault.emergencyDeallocate(PRIMARY, BASE, 0);
    }

    function test_unconfiguredChain_closedChainWithFloorsIsConfigured() public {
        // The deploy script's shape for a registered chain the keeper may not vote on.
        _setChainFloors(OP, false, 500_000, 8_000_000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.ChainNotAllowed.selector, OP));
        vault.allocateGauges(PRIMARY, OP, _gl(5, 1), 500_000);
        // emergencyDeallocate does not need "allowed", only the (emergency) floor.
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, OP, 1));
        vault.emergencyDeallocate(PRIMARY, OP, 1);
        vm.prank(keeper);
        vault.emergencyDeallocate(PRIMARY, OP, 8_000_000);
    }

    function test_emergencyFloor_exactBoundary() public {
        _setChainFloors(ETH, true, 500_000, 8_000_000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 7_999_999));
        vault.emergencyDeallocate(PRIMARY, ETH, 7_999_999);
        vm.prank(keeper);
        vault.emergencyDeallocate(PRIMARY, ETH, 8_000_000);
        assertEq(voter.lastGasLimit(), 8_000_000);
        // Other legs keep the ordinary floor.
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, ETH, _withDealloc(new IVoter.GaugeAllocation[](0), 1), 500_000);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.allocateGauges(PRIMARY, ETH, _withDealloc(new IVoter.GaugeAllocation[](0), 1), 499_999);
    }

    function _floors(uint256 chainId, uint32 gas, uint32 emergencyGas)
        internal
        pure
        returns (AeroStakeVault.ChainLimitUpdate memory)
    {
        return AeroStakeVault.ChainLimitUpdate({
            chainId: chainId,
            allowed: true,
            minBps: 0,
            maxBps: 10_000,
            minGasLimit: gas,
            emergencyMinGasLimit: emergencyGas
        });
    }

    /// R3-I1, fixed: off Base, a configured chain's emergency floor may not sit below its ordinary floor, so
    /// restating a chain (say, to change its bps) cannot silently drop the emergency floor.
    function test_R3I1_emergencyFloorBelowChainFloorRefused() public {
        _setChainFloors(ETH, true, 500_000, 8_000_000);
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _floors(ETH, 500_000, 0);
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);
        // One below the chain floor: refused.
        l[0].emergencyMinGasLimit = 499_999;
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);
        (,,, uint32 g, uint32 eg) = vault.chainLimits(ETH);
        assertEq(g, 500_000);
        assertEq(eg, 8_000_000);
        // Equal to the chain floor: accepted, and the chain floor is then the emergency floor too.
        l[0].emergencyMinGasLimit = 500_000;
        vm.prank(safe);
        vault.setChainLimits(l);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.GasLimitTooLow.selector, ETH, 499_999));
        vault.emergencyDeallocate(PRIMARY, ETH, 499_999);
        vm.prank(keeper);
        vault.emergencyDeallocate(PRIMARY, ETH, 500_000);
    }

    /// The R3-I1 rule binds only configured remote chains: an unconfigured chain (floor 0) and Base are exempt,
    /// and one bad entry reverts the whole update.
    function test_R3I1_ruleScope() public {
        _setChainFloors(OP, false, 0, 0);
        _setChainFloors(OP, false, 0, 8_000_000);
        _setChainFloors(BASE, true, 500_000, 0);
        (,,, uint32 g, uint32 eg) = vault.chainLimits(BASE);
        assertEq(g, 500_000);
        assertEq(eg, 0);
        // Base ignores its stored floors.
        vm.prank(keeper);
        vault.emergencyDeallocate(PRIMARY, BASE, 0);
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](2);
        l[0] = _floors(OP, 500_000, 8_000_000);
        l[1] = _floors(ETH, 500_000, 0);
        vm.prank(safe);
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);
        (,,, g, eg) = vault.chainLimits(OP);
        assertEq(g, 0);
        assertEq(eg, 8_000_000);
    }

    /// The constructor applies the same rule: a remote (500k, 0) entry is refused, Base's (500k, 0) is not.
    function test_R3I1_constructorAppliesTheRule() public {
        AeroStakeVault.ChainLimitUpdate[] memory l = _limits();
        l[0].minGasLimit = 500_000;
        l[0].emergencyMinGasLimit = 0;
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        _deploy(_config(), l);
        l[0].emergencyMinGasLimit = 499_999;
        vm.expectRevert(AeroStakeVault.BadLimits.selector);
        _deploy(_config(), l);
        l[0].emergencyMinGasLimit = 500_000;
        assertEq(l[2].chainId, BASE);
        l[2].minGasLimit = 500_000;
        l[2].emergencyMinGasLimit = 0;
        AeroStakeVault v = _deploy(_config(), l);
        (,,, uint32 g, uint32 eg) = v.chainLimits(BASE);
        assertEq(g, 500_000);
        assertEq(eg, 0);
        (,,, g, eg) = v.chainLimits(ETH);
        assertEq(g, 500_000);
        assertEq(eg, 500_000);
    }

    /// For any remote chain, setChainLimits accepts exactly when the floor is unset or the emergency floor covers it.
    function testFuzz_R3I1_rule(uint256 chainId, uint32 gas, uint32 emergencyGas) public {
        chainId = bound(chainId, 1, type(uint64).max);
        vm.assume(chainId != BASE);
        (,,, uint32 g0, uint32 eg0) = vault.chainLimits(chainId);
        AeroStakeVault.ChainLimitUpdate[] memory l = new AeroStakeVault.ChainLimitUpdate[](1);
        l[0] = _floors(chainId, gas, emergencyGas);
        bool ok = gas == 0 || emergencyGas >= gas;
        vm.prank(safe);
        if (!ok) vm.expectRevert(AeroStakeVault.BadLimits.selector);
        vault.setChainLimits(l);
        // A refused update leaves the chain as it was.
        (,,, uint32 g, uint32 eg) = vault.chainLimits(chainId);
        assertEq(g, ok ? gas : g0);
        assertEq(eg, ok ? emergencyGas : eg0);
    }

    function test_chainLimitsStoreTheEmergencyFloor() public {
        vm.expectEmit(address(vault));
        emit AeroStakeVault.ChainLimitSet(OP, false, 0, 0, 500_000, 8_000_000);
        _setChainFloors(OP, false, 500_000, 8_000_000);
        (bool allowed,,, uint32 g, uint32 eg) = vault.chainLimits(OP);
        assertFalse(allowed);
        assertEq(g, 500_000);
        assertEq(eg, 8_000_000);
    }

    /*//////////////////////////////////////////////////////////////
                  SEPARATE GLOBAL AND CHAIN LIMIT SETTERS (R2-5)
    //////////////////////////////////////////////////////////////*/

    function test_setChainLimits_neverTouchesCapOrFee() public {
        _setLimits(1234, 77);
        _setChainFloors(42_161, true, 500_000, 8_000_000);
        assertEq(vault.gaugeCapBps(), 1234);
        assertEq(vault.maxMergeFeeBps(), 77);
        // And the global setter leaves every chain as it was.
        _setLimits(10_000, 100);
        (bool allowed,,, uint32 g, uint32 eg) = vault.chainLimits(42_161);
        assertTrue(allowed);
        assertEq(g, 500_000);
        assertEq(eg, 8_000_000);
        (allowed,,,,) = vault.chainLimits(BASE);
        assertTrue(allowed);
    }

    /*//////////////////////////////////////////////////////////////
                   REWARD RECIPIENTS ARE NEVER A ROLE (R2-3)
    //////////////////////////////////////////////////////////////*/

    function test_recipients_neverARole() public {
        vm.prank(safe);
        vault.setDepositor(dep);
        address[4] memory roles = [keeper, keyA, keyB, dep];
        for (uint256 i; i < roles.length; ++i) {
            vm.prank(safe);
            vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, roles[i]));
            vault.setRewardRecipient(BASE, roles[i]);
        }
        // The Safe itself, and zero (claims off), are fine.
        vm.prank(safe);
        vault.setRewardRecipient(BASE, safe);
        vm.prank(safe);
        vault.setRewardRecipient(BASE, address(0));
    }

    function test_recipients_aRecipientCannotTakeARole() public {
        address harvester = makeAddr("harvester");
        vm.prank(safe);
        vault.setRewardRecipient(BASE, harvester);
        assertEq(vault.recipientChains(harvester), 1);
        vm.startPrank(safe);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, harvester));
        vault.setKeeper(harvester);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, harvester));
        vault.setDepositor(harvester);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, harvester));
        vault.setRecoveryKeys(harvester, keyB);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, harvester));
        vault.setRecoveryKeys(keyA, harvester);
        vm.stopPrank();
    }

    function test_recipients_countedAcrossChainsSoRotationsWork() public {
        address leafVault = makeAddr("leafVault");
        vm.startPrank(safe);
        vault.setRewardRecipient(ETH, leafVault);
        vault.setRewardRecipient(RH, leafVault);
        vault.setRewardRecipient(RH, leafVault); // same value again: still counted once for RH
        assertEq(vault.recipientChains(leafVault), 2);
        vault.setRewardRecipient(ETH, address(0));
        assertEq(vault.recipientChains(leafVault), 1);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RoleConflict.selector, leafVault));
        vault.setKeeper(leafVault);
        vault.setRewardRecipient(RH, makeAddr("other"));
        assertEq(vault.recipientChains(leafVault), 0);
        // Recipient -> keeper works once it is no longer a recipient (the right order in one Safe batch).
        vault.setKeeper(leafVault);
        assertEq(vault.keeper(), leafVault);
        // Keeper -> recipient works once it is no longer the keeper.
        vault.setKeeper(keeper);
        vault.setRewardRecipient(ETH, leafVault);
        vm.stopPrank();
        assertEq(vault.rewardRecipient(ETH), leafVault);
    }

    function test_claimRewards_neverToTheCaller() public {
        // Defence in depth: even if storage somehow named the keeper as a recipient, the claim is refused.
        stdstore.target(address(vault)).sig("rewardRecipient(uint256)").with_key(BASE).checked_write(keeper);
        assertEq(vault.rewardRecipient(BASE), keeper);
        IVoter.ClaimRewardsParams[] memory p = new IVoter.ClaimRewardsParams[](1);
        p[0] = _claim(BASE, keeper);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.WrongRecipient.selector, BASE));
        vault.claimRewards(PRIMARY, p);
    }

    /*//////////////////////////////////////////////////////////////
                    A CONFIRMED RECOVERY LAPSES (R2-4)
    //////////////////////////////////////////////////////////////*/

    function test_recovery_acceptWindowBoundaries() public {
        address s2 = _newSafe();
        uint64 id = _propose(keyA, s2);
        uint256 t0 = block.timestamp;
        _confirm(keyB, s2, id);
        assertEq(vault.RECOVERY_WINDOW(), 30 days);
        uint256 snap = vm.snapshotState();
        // Last second of the window: still acceptable.
        vm.warp(t0 + 44 days);
        vm.prank(s2);
        vault.acceptRecovery();
        assertEq(vault.safe(), s2);
        vm.revertToState(snap);
        // One second later it has lapsed.
        vm.warp(t0 + 44 days + 1);
        vm.prank(s2);
        vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.RecoveryLapsed.selector, t0 + 44 days + 1));
        vault.acceptRecovery();
        // It cannot be re-armed by confirming again; it needs a new proposal and confirmation.
        vm.prank(keyB);
        vm.expectRevert(AeroStakeVault.RecoveryAlreadyConfirmed.selector);
        vault.confirmRecovery(s2, id);
        uint64 id2 = _propose(keyA, s2);
        uint256 t1 = block.timestamp;
        _confirm(keyB, s2, id2);
        vm.warp(t1 + 14 days);
        vm.prank(s2);
        vault.acceptRecovery();
        assertEq(vault.safe(), s2);
    }

    /*//////////////////////////////////////////////////////////////
                                 FUZZ
    //////////////////////////////////////////////////////////////*/

    /// The cap check accepts a list exactly when its largest entry is at most capBps of its sum.
    function testFuzz_gaugeCap(uint8 nRaw, uint16 capRaw, uint256 seed) public {
        uint256 n = bound(nRaw, 1, 10);
        uint16 cap = uint16(bound(capRaw, 1, 10_000));
        _setLimits(cap, 100);
        uint256[] memory a = new uint256[](n);
        uint256 sum;
        uint256 largest;
        for (uint256 i; i < n; ++i) {
            a[i] = 1 + uint256(keccak256(abi.encode(seed, i))) % 1e27;
            sum += a[i];
            if (a[i] > largest) largest = a[i];
        }
        bool ok = largest * 10_000 <= uint256(cap) * sum;
        if (!ok) vm.expectRevert(AeroStakeVault.GaugeOverCap.selector);
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, BASE, _glAmounts(a), 0);
    }

    /// The chain ceiling accepts a delta exactly when booked + delta <= maxBps of committed.
    function testFuzz_chainMax(uint128 booked, uint128 delta, uint16 maxRaw, uint128 committed) public {
        booked = uint128(bound(booked, 0, 1e30));
        delta = uint128(bound(delta, 1, 1e30));
        committed = uint128(bound(committed, 1, 1e30));
        uint16 maxBps = uint16(bound(maxRaw, 0, 10_000));
        _setChain(ETH, true, 0, maxBps);
        voter.setCommitted(PRIMARY, committed);
        voter.setBooking(PRIMARY, ETH, booked);
        bool ok = (uint256(booked) + delta) * 10_000 <= uint256(maxBps) * committed;
        if (!ok) vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.AboveChainMax.selector, ETH));
        vm.prank(keeper);
        vault.allocateChains(PRIMARY, _chains1(ETH, delta));
    }

    /// A DEALLOC return is accepted exactly when what stays on the chain is at least minBps of committed.
    function testFuzz_deallocFloor(uint128 each, uint128 back, uint16 minRaw, uint128 committed) public {
        each = uint128(bound(each, 1, 1e28));
        back = uint128(bound(back, 1, 1e30));
        committed = uint128(bound(committed, 1, 1e30));
        uint16 minBps = uint16(bound(minRaw, 0, 10_000));
        _setChain(ETH, true, minBps, 10_000);
        voter.setCommitted(PRIMARY, committed);
        bool ok = uint256(each) * 5 * 10_000 >= uint256(minBps) * committed;
        if (!ok) vm.expectRevert(abi.encodeWithSelector(AeroStakeVault.BelowChainMin.selector, ETH));
        vm.prank(keeper);
        vault.allocateGauges(PRIMARY, ETH, _withDealloc(_gl(5, each), back), 1);
    }
}
