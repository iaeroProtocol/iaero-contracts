// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {AeroRewardForwarder} from "../src/AeroRewardForwarder.sol";
import {AeroLeafRewardVault} from "../src/AeroLeafRewardVault.sol";
import {ILeafVoter, IWETH, IVotingEscrowOwner} from "../src/interfaces/ILeafVoter.sol";
import {
    MockERC20,
    MockNoReturnERC20,
    MockRevertingToken,
    MockWETH,
    MockLeafVoter,
    ReentrantToken,
    MockVotingEscrow,
    MockOddReturnToken,
    MockCappedToken
} from "./Mocks.sol";

contract ForwarderUnitTest is Test {
    uint256 constant ID = 1584;
    address harvester = makeAddr("harvester");
    MockERC20 token;
    MockWETH weth;
    MockLeafVoter voter;
    MockVotingEscrow ve;
    address stakeOwner = makeAddr("stakeOwner");
    /// The forwarder's admin (the protocol Safe on Base): a constructor argument, never the deployer.
    address admin = makeAddr("admin");
    AeroRewardForwarder fwd;
    ILeafVoter.FeeClaim[] fees;
    ILeafVoter.IncentiveClaim[] incs;

    function setUp() public {
        token = new MockERC20();
        weth = new MockWETH();
        voter = new MockLeafVoter{value: 100 ether}(ID, token);
        ve = new MockVotingEscrow();
        ve.setOwner(ID, stakeOwner);
        fwd = _deploy(ILeafVoter(address(voter)), ID, harvester, address(weth), address(ve), stakeOwner);
        voter.setOperator(address(fwd));
    }

    function _deploy(ILeafVoter v, uint256 id, address h, address w, address e, address o)
        internal
        returns (AeroRewardForwarder)
    {
        return _deploy(v, id, h, w, e, o, admin);
    }

    function _deploy(ILeafVoter v, uint256 id, address h, address w, address e, address o, address a)
        internal
        returns (AeroRewardForwarder)
    {
        return new AeroRewardForwarder(v, id, h, IWETH(w), IVotingEscrowOwner(e), o, a);
    }

    function _list(address a) internal pure returns (address[] memory l) {
        l = new address[](1);
        l[0] = a;
    }

    function test_constructorRejectsZeros() public {
        ILeafVoter v = ILeafVoter(address(voter));
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        _deploy(ILeafVoter(address(0)), ID, harvester, address(weth), address(ve), stakeOwner);
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        _deploy(v, ID, address(0), address(weth), address(ve), stakeOwner);
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        _deploy(v, ID, harvester, address(0), address(ve), stakeOwner);
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        _deploy(v, ID, harvester, address(weth), address(0), stakeOwner);
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        _deploy(v, ID, harvester, address(weth), address(ve), address(0));
        vm.expectRevert(AeroRewardForwarder.ZeroTokenId.selector);
        _deploy(v, 0, harvester, address(weth), address(ve), stakeOwner);
    }

    function test_harvestStopsWhenStakeChangesHands() public {
        voter.setRewards(1 ether, 10);
        address next = makeAddr("nextOwner");
        ve.setOwner(ID, next);
        vm.expectRevert(abi.encodeWithSelector(AeroRewardForwarder.StakeOwnerChanged.selector, next));
        fwd.harvest(fees, incs, _list(address(token)));
        // Leftovers already here still flush, and only to the harvester.
        token.mint(address(fwd), 3);
        fwd.forward(_list(address(token)));
        assertEq(token.balanceOf(harvester), 3);
        ve.setOwner(ID, stakeOwner);
        fwd.harvest(fees, incs, _list(address(token)));
        assertEq(token.balanceOf(harvester), 13);
    }

    function test_heldWethAlwaysForwarded() public {
        vm.deal(address(this), 5);
        weth.deposit{value: 5}();
        weth.transfer(address(fwd), 5);
        fwd.forward(new address[](0));
        assertEq(weth.balanceOf(harvester), 5);
    }

    function test_oddReturnValuesNeverRevert() public {
        MockOddReturnToken two = new MockOddReturnToken();
        two.mint(address(fwd), 4);
        two.setPayload(abi.encode(uint256(2)));
        MockOddReturnToken wide = new MockOddReturnToken();
        wide.mint(address(fwd), 6);
        wide.setPayload(abi.encode(true, uint256(7)));
        MockOddReturnToken short = new MockOddReturnToken();
        short.mint(address(fwd), 8);
        short.setPayload(hex"01");
        address[] memory l = new address[](3);
        l[0] = address(two);
        l[1] = address(wide);
        l[2] = address(short);
        vm.expectEmit(true, false, false, true, address(fwd));
        emit AeroRewardForwarder.ForwardFailed(address(two), 4);
        vm.expectEmit(true, false, false, true, address(fwd));
        emit AeroRewardForwarder.Forwarded(address(wide), 6);
        vm.expectEmit(true, false, false, true, address(fwd));
        emit AeroRewardForwarder.ForwardFailed(address(short), 8);
        fwd.forward(l);
        assertEq(wide.balanceOf(harvester), 6, "(true, x) counts as success");
    }

    function testFuzz_harvestSendsEverythingToHarvester(address caller, uint96 eth, uint128 amount) public {
        vm.assume(caller != address(0));
        eth = uint96(bound(eth, 0, 100 ether));
        voter.setRewards(eth, amount);
        vm.prank(caller);
        fwd.harvest(fees, incs, _list(address(token)));
        assertEq(voter.lastRecipient(), address(fwd), "claims to itself");
        assertEq(token.balanceOf(harvester), amount);
        assertEq(weth.balanceOf(harvester), eth, "ETH arrives as WETH");
        assertEq(harvester.balance, 0, "never raw ETH");
        assertEq(address(fwd).balance, 0);
        assertEq(token.balanceOf(address(fwd)), 0);
    }

    function test_forwardIsPermissionlessAndOnlyToHarvester() public {
        token.mint(address(fwd), 5);
        vm.deal(address(fwd), 7);
        vm.prank(makeAddr("anyone"));
        fwd.forward(_list(address(token)));
        assertEq(token.balanceOf(harvester), 5);
        assertEq(weth.balanceOf(harvester), 7);
    }

    function test_failingTokensDoNotBlockOthers() public {
        MockRevertingToken bad = new MockRevertingToken();
        MockERC20 refusing = new MockERC20();
        refusing.mint(address(fwd), 3);
        refusing.setFail(true);
        MockNoReturnERC20 usdt = new MockNoReturnERC20();
        usdt.mint(address(fwd), 9);
        token.mint(address(fwd), 4);
        address[] memory l = new address[](5);
        l[0] = address(bad);
        l[1] = address(refusing);
        l[2] = address(usdt);
        l[3] = address(token);
        l[4] = makeAddr("eoa-not-a-token");
        vm.expectEmit(true, false, false, true, address(fwd));
        emit AeroRewardForwarder.ForwardFailed(address(bad), 1);
        vm.expectEmit(true, false, false, true, address(fwd));
        emit AeroRewardForwarder.ForwardFailed(address(refusing), 3);
        fwd.forward(l);
        assertEq(usdt.balanceOf(harvester), 9, "no-return token moves");
        assertEq(token.balanceOf(harvester), 4);
        assertEq(refusing.balanceOf(address(fwd)), 3, "refused stays put");
    }

    function test_reentrancyOnlyMovesToHarvester() public {
        ReentrantToken r = new ReentrantToken();
        r.mint(address(fwd), 10);
        token.mint(address(fwd), 6);
        r.arm(address(fwd), abi.encodeCall(AeroRewardForwarder.forward, (_list(address(token)))));
        address[] memory l = new address[](2);
        l[0] = address(r);
        l[1] = address(token);
        fwd.forward(l);
        assertEq(r.balanceOf(harvester), 10);
        assertEq(token.balanceOf(harvester), 6);
    }

    function test_harvestRevertsWhenNotOperator() public {
        voter.setOperator(address(0));
        vm.expectRevert(bytes("NotAuthorized"));
        fwd.harvest(fees, incs, _list(address(token)));
    }

    function test_forwardPartMovesCappedTokenInParts() public {
        MockCappedToken capped = new MockCappedToken(100);
        capped.mint(address(fwd), 110); // 90 claimed + 20 donated: over the per-transfer cap
        address[] memory l = new address[](1);
        l[0] = address(capped);
        vm.expectEmit(true, false, false, true, address(fwd));
        emit AeroRewardForwarder.ForwardFailed(address(capped), 110);
        fwd.forward(l);
        assertEq(capped.balanceOf(address(fwd)), 110, "whole-balance forward is stuck");
        vm.prank(makeAddr("anyone"));
        fwd.forwardPart(address(capped), 100);
        fwd.forwardPart(address(capped), 100); // clamped to the 10 left
        assertEq(capped.balanceOf(harvester), 110);
        assertEq(capped.balanceOf(address(fwd)), 0);
    }

    function testFuzz_forwardPartOnlyToHarvester(address caller, uint128 held, uint128 amount) public {
        vm.assume(caller != address(0));
        // Degenerate callers (S1023H-lead-01): the harvester receives what moves and the forwarder keeps the rest, so
        // neither can show "the caller got nothing"; Forge's own addresses cannot be pranked meaningfully.
        vm.assume(caller != harvester && caller != address(fwd));
        assumeNotForgeAddress(caller);
        token.mint(address(fwd), held);
        vm.prank(caller);
        fwd.forwardPart(address(token), amount);
        uint256 moved = amount > held ? held : amount;
        assertEq(token.balanceOf(harvester), moved);
        assertEq(token.balanceOf(address(fwd)), uint256(held) - moved);
        assertEq(token.balanceOf(caller), 0);
    }

    function test_forwardPartNeverReverts() public {
        MockRevertingToken bad = new MockRevertingToken();
        vm.expectEmit(true, false, false, true, address(fwd));
        emit AeroRewardForwarder.ForwardFailed(address(bad), 1);
        fwd.forwardPart(address(bad), 5); // balanceOf says 1; transfer reverts
        fwd.forwardPart(makeAddr("eoa"), 5); // no code: nothing to do
        fwd.forwardPart(address(token), 0);
    }

    function test_receiveAcceptsEth() public {
        (bool ok,) = address(fwd).call{value: 1 ether}("");
        assertTrue(ok);
    }

    // ---- the settable expected owner and its admin (forwarder v2, owner 3 Nov 2026) ----

    /// Review L-2 (the reviewer's AdminHarvestProbe): the admin's own harvest is held to the same owner check.
    function test_adminHarvestStillChecksTheOwner() public {
        address other = makeAddr("newOwner");
        voter.setRewards(1 ether, 10);
        ve.setOwner(ID, other);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(AeroRewardForwarder.StakeOwnerChanged.selector, other));
        fwd.harvest(fees, incs, _list(address(token)));
    }

    /// Review I-1: the ABI is exactly these functions (read from this build's artifact), so a function added under
    /// any name, an admin sweep say, fails here.
    function test_abiIsExactlyTheseFunctions() public view {
        string[14] memory want = [
            "EXPECTED_OWNER()",
            "HARVESTER()",
            "LEAF_VOTER()",
            "TOKEN_ID()",
            "VOTING_ESCROW()",
            "WETH()",
            "acceptOwnership()",
            "forward(address[])",
            "forwardPart(address,uint256)",
            "harvest((address,uint256)[],(address,uint256,uint256)[],address[])",
            "owner()",
            "pendingOwner()",
            "setExpectedOwner(address)",
            "transferOwnership(address)"
        ];
        string memory json = vm.readFile("out/AeroRewardForwarder.sol/AeroRewardForwarder.json");
        // The artifact is the build under test: its runtime has the deployed forwarder's length.
        assertEq(vm.parseJsonBytes(json, ".deployedBytecode.object").length, address(fwd).code.length, "stale artifact");
        string[] memory got = vm.parseJsonKeys(json, ".methodIdentifiers");
        assertEq(got.length, want.length, "number of functions");
        for (uint256 i; i < want.length; ++i) {
            bool found;
            for (uint256 j; j < got.length; ++j) {
                if (keccak256(bytes(got[j])) == keccak256(bytes(want[i]))) found = true;
            }
            assertTrue(found, want[i]);
        }
    }

    /// Setting the expected owner leaves a pending admin hand-over as it was (review mutant C7).
    function test_setExpectedOwnerKeepsAPendingAdmin() public {
        address next = makeAddr("nextAdmin");
        vm.startPrank(admin);
        fwd.transferOwnership(next);
        fwd.setExpectedOwner(makeAddr("stakeVault"));
        vm.stopPrank();
        assertEq(fwd.pendingOwner(), next);
        vm.prank(next);
        fwd.acceptOwnership();
        assertEq(fwd.owner(), next);
    }

    function test_constructorSetsAdminAndExpectedOwner() public {
        vm.expectEmit(true, true, false, true);
        emit AeroRewardForwarder.ExpectedOwnerSet(address(0), stakeOwner);
        vm.expectEmit(true, true, false, true);
        emit AeroRewardForwarder.OwnershipTransferred(address(0), admin);
        AeroRewardForwarder f =
            _deploy(ILeafVoter(address(voter)), ID, harvester, address(weth), address(ve), stakeOwner, admin);
        assertEq(f.owner(), admin);
        assertTrue(f.owner() != address(this), "never the deployer");
        assertEq(f.pendingOwner(), address(0));
        assertEq(f.EXPECTED_OWNER(), stakeOwner);
        assertEq(fwd.owner(), admin);
        assertEq(fwd.EXPECTED_OWNER(), stakeOwner);
    }

    function test_constructorRejectsZeroAdminAndZeroExpectedOwner() public {
        ILeafVoter v = ILeafVoter(address(voter));
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        _deploy(v, ID, harvester, address(weth), address(ve), stakeOwner, address(0));
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        _deploy(v, ID, harvester, address(weth), address(ve), address(0), admin);
    }

    function testFuzz_onlyAdminSetsExpectedOwner(address caller, address next) public {
        vm.assume(caller != admin);
        vm.prank(caller);
        vm.expectRevert(AeroRewardForwarder.NotOwner.selector);
        fwd.setExpectedOwner(next);
        assertEq(fwd.EXPECTED_OWNER(), stakeOwner);
    }

    function test_setExpectedOwnerRefusesTheStakeOwnerAndAPendingAdmin() public {
        address next = makeAddr("nextAdmin");
        vm.prank(admin);
        fwd.transferOwnership(next);
        for (uint256 i; i < 3; ++i) {
            address who = i == 0 ? stakeOwner : i == 1 ? next : harvester;
            vm.prank(who);
            vm.expectRevert(AeroRewardForwarder.NotOwner.selector);
            fwd.setExpectedOwner(who);
        }
        assertEq(fwd.EXPECTED_OWNER(), stakeOwner);
    }

    function test_setExpectedOwnerRejectsZero() public {
        vm.prank(admin);
        vm.expectRevert(AeroRewardForwarder.ZeroAddress.selector);
        fwd.setExpectedOwner(address(0));
        assertEq(fwd.EXPECTED_OWNER(), stakeOwner);
    }

    function test_setExpectedOwnerEmitsPreviousAndNext() public {
        address vault = makeAddr("stakeVault");
        address other = makeAddr("other");
        vm.expectEmit(true, true, false, true, address(fwd));
        emit AeroRewardForwarder.ExpectedOwnerSet(stakeOwner, vault);
        vm.prank(admin);
        fwd.setExpectedOwner(vault);
        assertEq(fwd.EXPECTED_OWNER(), vault);
        vm.expectEmit(true, true, false, true, address(fwd));
        emit AeroRewardForwarder.ExpectedOwnerSet(vault, other);
        vm.prank(admin);
        fwd.setExpectedOwner(other);
        assertEq(fwd.EXPECTED_OWNER(), other);
    }

    /// The stake moves into the vault and back (its rescueNFT): harvest follows the expected owner the admin sets.
    function test_harvestFollowsTheExpectedOwner() public {
        address vault = makeAddr("stakeVault");
        voter.setRewards(1 ether, 10);
        ve.setOwner(ID, vault);
        vm.expectRevert(abi.encodeWithSelector(AeroRewardForwarder.StakeOwnerChanged.selector, vault));
        fwd.harvest(fees, incs, _list(address(token)));
        vm.prank(admin);
        fwd.setExpectedOwner(vault);
        vm.prank(makeAddr("stranger"));
        fwd.harvest(fees, incs, _list(address(token)));
        assertEq(token.balanceOf(harvester), 10);
        assertEq(weth.balanceOf(harvester), 1 ether);
        // Back to the old owner: the old owner is refused until the admin names it again.
        ve.setOwner(ID, stakeOwner);
        vm.expectRevert(abi.encodeWithSelector(AeroRewardForwarder.StakeOwnerChanged.selector, stakeOwner));
        fwd.harvest(fees, incs, _list(address(token)));
        vm.prank(admin);
        fwd.setExpectedOwner(stakeOwner);
        fwd.harvest(fees, incs, _list(address(token)));
        assertEq(token.balanceOf(harvester), 20);
        assertEq(weth.balanceOf(harvester), 2 ether);
    }

    /// Set ahead of a move (in the same Safe batch, say): the current owner is refused until the stake arrives.
    function test_expectedOwnerSetBeforeTheMove() public {
        address vault = makeAddr("stakeVault");
        voter.setRewards(0, 10);
        vm.prank(admin);
        fwd.setExpectedOwner(vault);
        vm.expectRevert(abi.encodeWithSelector(AeroRewardForwarder.StakeOwnerChanged.selector, stakeOwner));
        fwd.harvest(fees, incs, _list(address(token)));
        ve.setOwner(ID, vault);
        fwd.harvest(fees, incs, _list(address(token)));
        assertEq(token.balanceOf(harvester), 10);
    }

    function test_ownershipIsTwoStep() public {
        address next = makeAddr("nextAdmin");
        address later = makeAddr("laterAdmin");
        vm.prank(stakeOwner);
        vm.expectRevert(AeroRewardForwarder.NotOwner.selector);
        fwd.transferOwnership(next);

        vm.expectEmit(true, true, false, true, address(fwd));
        emit AeroRewardForwarder.OwnershipTransferStarted(admin, next);
        vm.prank(admin);
        fwd.transferOwnership(next);
        assertEq(fwd.owner(), admin, "unchanged until accepted");
        assertEq(fwd.pendingOwner(), next);

        // A wrong acceptor, the admin itself included, is refused.
        for (uint256 i; i < 2; ++i) {
            vm.prank(i == 0 ? later : admin);
            vm.expectRevert(AeroRewardForwarder.NotPendingOwner.selector);
            fwd.acceptOwnership();
        }

        // A second call replaces the pending owner: the first can no longer accept.
        vm.expectEmit(true, true, false, true, address(fwd));
        emit AeroRewardForwarder.OwnershipTransferStarted(admin, later);
        vm.prank(admin);
        fwd.transferOwnership(later);
        assertEq(fwd.pendingOwner(), later);
        vm.prank(next);
        vm.expectRevert(AeroRewardForwarder.NotPendingOwner.selector);
        fwd.acceptOwnership();

        vm.expectEmit(true, true, false, true, address(fwd));
        emit AeroRewardForwarder.OwnershipTransferred(admin, later);
        vm.prank(later);
        fwd.acceptOwnership();
        assertEq(fwd.owner(), later);
        assertEq(fwd.pendingOwner(), address(0));

        // The old admin has no power left; the new one has it.
        vm.startPrank(admin);
        vm.expectRevert(AeroRewardForwarder.NotOwner.selector);
        fwd.setExpectedOwner(admin);
        vm.expectRevert(AeroRewardForwarder.NotOwner.selector);
        fwd.transferOwnership(admin);
        vm.stopPrank();
        vm.prank(later);
        fwd.setExpectedOwner(next);
        assertEq(fwd.EXPECTED_OWNER(), next);
    }

    function test_transferOwnershipToZeroCancels() public {
        address next = makeAddr("nextAdmin");
        vm.startPrank(admin);
        fwd.transferOwnership(next);
        fwd.transferOwnership(address(0));
        vm.stopPrank();
        assertEq(fwd.pendingOwner(), address(0));
        vm.prank(next);
        vm.expectRevert(AeroRewardForwarder.NotPendingOwner.selector);
        fwd.acceptOwnership();
        assertEq(fwd.owner(), admin, "still the admin: there is no renounce");
    }

    /// No renounce and none of the usual ways out: each of these reverts (the forwarder has no fallback).
    function test_noRenounceAndNoWayOut() public {
        token.mint(address(fwd), 5);
        vm.deal(address(fwd), 7);
        address a = makeAddr("anywhere");
        bytes[] memory calls = _strangerCalls(a, 5);
        vm.startPrank(admin);
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = address(fwd).call(calls[i]);
            assertFalse(ok, string(abi.encodePacked("call ", vm.toString(i), " exists")));
        }
        vm.stopPrank();
        assertEq(token.balanceOf(address(fwd)), 5);
        assertEq(address(fwd).balance, 7);
        assertEq(fwd.owner(), admin);
    }

    /// Whatever the admin calls, with any argument, in any order: the admin and the address it names get nothing,
    /// and every token and wei the forwarder held or claimed is still there or with the harvester (as WETH).
    function testFuzz_adminCannotMoveFundsElsewhere(uint256 picks, address a, uint256 n) public {
        vm.assume(a != harvester && a != address(fwd) && a != address(voter));
        vm.assume(a != address(token) && a != address(weth) && a != address(ve));
        token.mint(address(fwd), 5);
        vm.deal(address(fwd), 7);
        voter.setRewards(1 ether, 10);
        uint256 adminEth = admin.balance;
        uint256 aEth = a.balance;
        bytes[] memory admins = new bytes[](6);
        admins[0] = abi.encodeCall(AeroRewardForwarder.setExpectedOwner, (a));
        admins[1] = abi.encodeCall(AeroRewardForwarder.setExpectedOwner, (stakeOwner));
        admins[2] = abi.encodeCall(AeroRewardForwarder.transferOwnership, (a));
        admins[3] = abi.encodeCall(AeroRewardForwarder.forward, (_list(address(token))));
        admins[4] = abi.encodeCall(AeroRewardForwarder.forwardPart, (address(token), n));
        admins[5] = abi.encodeCall(
            AeroRewardForwarder.harvest,
            (new ILeafVoter.FeeClaim[](0), new ILeafVoter.IncentiveClaim[](0), _list(address(token)))
        );
        bytes[] memory others = _strangerCalls(a, n);
        uint256 harvests;
        for (uint256 i; i < 4; ++i) {
            uint256 k = (picks >> (8 * i)) % (admins.length + others.length);
            bytes memory data = k < admins.length ? admins[k] : others[k - admins.length];
            vm.prank(i == 3 ? a : admin); // the last call by the named address (a pending owner, say)
            (bool ok,) = address(fwd).call(data);
            if (ok && k == 5) ++harvests;
        }
        vm.prank(a);
        (bool accepted,) = address(fwd).call(abi.encodeCall(AeroRewardForwarder.acceptOwnership, ()));
        accepted; // a pending admin's acceptance moves nothing either
        assertEq(token.balanceOf(admin) + token.balanceOf(a), 0, "tokens out");
        assertEq(weth.balanceOf(admin) + weth.balanceOf(a), 0, "weth out");
        assertEq(admin.balance, adminEth, "admin eth");
        assertEq(a.balance, aEth, "named eth");
        assertEq(harvester.balance, 0, "never raw ETH");
        assertEq(token.balanceOf(address(fwd)) + token.balanceOf(harvester), 5 + 10 * harvests, "tokens kept");
        assertEq(
            address(fwd).balance + weth.balanceOf(address(fwd)) + weth.balanceOf(harvester),
            7 + 1 ether * harvests,
            "eth kept"
        );
    }

    /// Calls a forwarder with an owner often has and this one must not: each must revert.
    function _strangerCalls(address a, uint256 n) internal view returns (bytes[] memory c) {
        c = new bytes[](10);
        c[0] = abi.encodeWithSignature("renounceOwnership()");
        c[1] = abi.encodeWithSignature("rescue(address,uint256,address)", address(token), n, a);
        c[2] = abi.encodeWithSignature("rescueETH(uint256,address)", n, a);
        c[3] = abi.encodeWithSignature("withdraw(address,uint256)", address(token), n);
        c[4] = abi.encodeWithSignature("sweep(address,address)", address(token), a);
        c[5] = abi.encodeWithSignature(
            "execute(address,uint256,bytes)", address(token), 0, abi.encodeWithSelector(0xa9059cbb, a, n)
        );
        c[6] = abi.encodeWithSignature("setHarvester(address)", a);
        c[7] = abi.encodeWithSignature("upgradeTo(address)", a);
        c[8] = abi.encodeWithSignature("setOperator(address)", a);
        c[9] = abi.encodeWithSignature("claim(uint256,address)", ID, a);
    }
}

contract LeafVaultUnitTest is Test {
    uint256 constant ID = 1584;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address deposit = makeAddr("riftDeposit");
    MockERC20 token;
    MockLeafVoter voter;
    AeroLeafRewardVault vault;
    ILeafVoter.FeeClaim[] fees;
    ILeafVoter.IncentiveClaim[] incs;

    function setUp() public {
        token = new MockERC20();
        voter = new MockLeafVoter{value: 100 ether}(ID, token);
        vault = new AeroLeafRewardVault(ILeafVoter(address(voter)), ID, owner, keeper);
        voter.setOperator(address(vault));
    }

    function test_constructor() public {
        assertEq(vault.owner(), owner);
        assertEq(vault.keeper(), keeper);
        vm.expectRevert(AeroLeafRewardVault.ZeroAddress.selector);
        new AeroLeafRewardVault(ILeafVoter(address(voter)), ID, address(0), keeper);
        vm.expectRevert(AeroLeafRewardVault.ZeroTokenId.selector);
        new AeroLeafRewardVault(ILeafVoter(address(voter)), 0, owner, keeper);
    }

    function test_claimIsPermissionlessIntoVault() public {
        voter.setRewards(2 ether, 50);
        vm.prank(makeAddr("anyone"));
        vault.claim(fees, incs);
        assertEq(voter.lastRecipient(), address(vault));
        assertEq(address(vault).balance, 2 ether);
        assertEq(token.balanceOf(address(vault)), 50);
    }

    function test_payOnlyKeeper() public {
        token.mint(address(vault), 10);
        vm.expectRevert(AeroLeafRewardVault.NotKeeper.selector);
        vault.pay(address(token), 10, deposit, bytes32("o1"));
        vm.prank(owner);
        vm.expectRevert(AeroLeafRewardVault.NotKeeper.selector);
        vault.pay(address(token), 10, deposit, bytes32("o1"));
        vm.prank(keeper);
        vm.expectEmit(true, true, true, true, address(vault));
        emit AeroLeafRewardVault.Paid(address(token), 10, deposit, bytes32("o1"));
        vault.pay(address(token), 10, deposit, bytes32("o1"));
        assertEq(token.balanceOf(deposit), 10);
    }

    function test_payEthAndNoReturnToken() public {
        vm.deal(address(vault), 3 ether);
        MockNoReturnERC20 usdt = new MockNoReturnERC20();
        usdt.mint(address(vault), 8);
        vm.startPrank(keeper);
        vault.pay(address(0), 3 ether, deposit, bytes32("eth"));
        vault.pay(address(usdt), 8, deposit, bytes32("usdt"));
        vm.stopPrank();
        assertEq(deposit.balance, 3 ether);
        assertEq(usdt.balanceOf(deposit), 8);
    }

    function test_payRejects() public {
        token.mint(address(vault), 10);
        vm.startPrank(keeper);
        vm.expectRevert(AeroLeafRewardVault.ZeroAddress.selector);
        vault.pay(address(token), 10, address(0), 0);
        vm.expectRevert(AeroLeafRewardVault.ZeroAmount.selector);
        vault.pay(address(token), 0, deposit, 0);
        vm.expectRevert(AeroLeafRewardVault.TransferFailed.selector);
        vault.pay(address(token), 11, deposit, 0); // more than held: the mock reverts on underflow
        token.setFail(true);
        vm.expectRevert(AeroLeafRewardVault.TransferFailed.selector);
        vault.pay(address(token), 10, deposit, 0);
        vm.expectRevert(AeroLeafRewardVault.TransferFailed.selector);
        vault.pay(address(0), 1 ether, deposit, 0); // no ETH held
        vm.stopPrank();
    }

    function test_pauseRules() public {
        token.mint(address(vault), 10);
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.setPaused(true);
        vm.prank(keeper);
        vault.setPaused(true);
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.IsPaused.selector);
        vault.pay(address(token), 10, deposit, 0);
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.setPaused(false);
        // Claims and owner rescue still work while paused.
        voter.setRewards(0, 5);
        vault.claim(fees, incs);
        vm.prank(owner);
        vault.rescue(address(token), 15, owner);
        assertEq(token.balanceOf(owner), 15);
        vm.prank(owner);
        vault.setPaused(false);
        assertFalse(vault.paused());
    }

    function test_guardianCanOnlyPause() public {
        address g = makeAddr("guardian");
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.setGuardian(g);
        vm.prank(owner);
        vault.setGuardian(g);
        vm.prank(g);
        vault.setPaused(true);
        assertTrue(vault.paused());
        vm.prank(g);
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.setPaused(false);
        token.mint(address(vault), 1);
        vm.prank(g);
        vm.expectRevert(AeroLeafRewardVault.NotKeeper.selector);
        vault.pay(address(token), 1, deposit, 0);
        vm.prank(g);
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.rescue(address(token), 1, g);
    }

    function test_rescueAndKeeperChangeOnlyOwner() public {
        vm.deal(address(vault), 1 ether);
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.rescue(address(0), 1 ether, keeper);
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.setKeeper(keeper);
        vm.prank(owner);
        vm.expectRevert(AeroLeafRewardVault.ZeroAddress.selector);
        vault.rescue(address(0), 1 ether, address(0));
        address k2 = makeAddr("k2");
        vm.prank(owner);
        vault.setKeeper(k2);
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.NotKeeper.selector);
        vault.pay(address(0), 1, deposit, 0);
        vm.prank(owner);
        vault.rescue(address(0), 1 ether, owner);
        assertEq(owner.balance, 1 ether);
    }

    function test_ownershipIsTwoStep() public {
        address next = makeAddr("next");
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.NotOwner.selector);
        vault.transferOwnership(next);
        vm.prank(owner);
        vault.transferOwnership(next);
        assertEq(vault.owner(), owner, "unchanged until accepted");
        vm.prank(keeper);
        vm.expectRevert(AeroLeafRewardVault.NotPendingOwner.selector);
        vault.acceptOwnership();
        vm.prank(next);
        vault.acceptOwnership();
        assertEq(vault.owner(), next);
        assertEq(vault.pendingOwner(), address(0));
    }

    function test_receiveAcceptsEth() public {
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
    }
}
