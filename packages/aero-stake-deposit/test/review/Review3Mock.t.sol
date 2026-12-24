// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DepositTestBase} from "../DepositTestBase.sol";
import {AeroStakeDeposit} from "../../src/AeroStakeDeposit.sol";
import {AeroStakeVault} from "../vendor/vault/AeroStakeVault.sol";
import {MockMintable} from "../mocks/Mocks.sol";

/// Review 2 (confirmation round) mutant killers, adopted as regression tests: every issue at once fits the list (R21,
/// R22), #1584 in the vault is PrimaryStake (R8), and only Base's code 18 carries a Base cooldown time (R16).
contract Review3MockTest is DepositTestBase {
    function _everythingGlobalWrong() internal {
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.setPaused, (true)));
        safe.exec(address(vault), abi.encodeCall(AeroStakeVault.setDepositor, (makeAddr("otherDepositor"))));
        safe.exec(address(iaero), abi.encodeCall(MockMintable.revokeRole, (MINTER_ROLE, address(dep))));
        safe.exec(address(liq), abi.encodeCall(MockMintable.revokeRole, (MINTER_ROLE, address(dep))));
        _setLiqSupply(LIQ_CAP);
    }

    function test_r3_maxStakeIssues() public {
        uint256 id = _stake(alice, 0.9e18, 0, true);
        voter.book(id, OP, 0.3e18);
        voter.book(id, UNCONFIGURED, 0.3e18);
        voter.book(id, ETH, 0.1e18);
        voter.setCommitted(id, 5e18);
        leaf.setOperator(id, bob);
        vm.prank(alice);
        ve.approve(address(0), id);
        _everythingGlobalWrong();
        AeroStakeDeposit.Issue[] memory list = _issues(id, address(safe));
        assertEq(list.length, 13);
        uint8[13] memory want = [1, 3, 4, 4, 25, 11, 14, 17, 18, 18, 19, 20, 21];
        for (uint256 k; k < 13; ++k) {
            assertEq(uint256(list[k].reason), want[k]);
        }
        vm.expectRevert(AeroStakeDeposit.DepositsPaused.selector);
        safe.exec(address(dep), abi.encodeCall(AeroStakeDeposit.depositStake, (id, 0)));
    }

    function test_r3_maxAeroIssues() public {
        _everythingGlobalWrong();
        AeroStakeDeposit.Issue[] memory a = dep.checkAeroDeposit(address(safe), 20_000_000e18);
        assertEq(a.length, 9);
        uint8[9] memory want = [1, 3, 4, 4, 25, 6, 7, 8, 21];
        for (uint256 k; k < 9; ++k) {
            assertEq(uint256(a[k].reason), want[k]);
        }
    }

    /// R16 killer: a non-Base code 18 carries no Base cooldown time.
    function test_r3_code18OffBase_noReadyAt() public {
        uint256 id = _stake(alice, 10_000e18, 0, true);
        voter.book(id, OP, 400e18);
        leaf.setLastAllocated(id, uint48(block.timestamp - 3600));
        AeroStakeDeposit.Issue[] memory list = _issues(id, alice);
        assertEq(uint256(list[0].reason), 18);
        assertEq(list[0].readyAt, 0);
    }

    /// R8 killer with mocks: #1584 in the vault is PrimaryStake.
    function test_r3_primaryInVault() public {
        ve.mintStake(address(safe), PRIMARY, 1000e18, 0, true);
        safe.exec(address(ve), abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", address(safe), address(vault), PRIMARY));
        assertEq(uint256(_issues(PRIMARY, alice)[0].reason), 12);
    }

    /// R21 killer (added by the author): the stake worst case needs every booked chain unreachable and nothing on
    /// CHAIN0, so the chain list holds only unreachable chains: 5 global + owner + small + mismatch + 2 chains +
    /// operator + approval + cap = 13 = 11 + chains, against a capacity of 13 + chains.
    function test_r3_maxStakeIssues_nothingOnChain0() public {
        uint256 id = _stake(alice, 0.9e18, 0, true);
        voter.book(id, OP, 0.45e18);
        voter.book(id, UNCONFIGURED, 0.45e18); // CHAIN0 now empty, so it leaves the chain list
        assertEq(voter.allocationChainIds(id).length, 2);
        voter.setCommitted(id, 5e18);
        leaf.setOperator(id, bob);
        vm.prank(alice);
        ve.approve(address(0), id);
        _everythingGlobalWrong();
        AeroStakeDeposit.Issue[] memory list = _issues(id, address(safe));
        assertEq(list.length, 13);
        uint8[13] memory want = [1, 3, 4, 4, 25, 11, 14, 17, 18, 18, 19, 20, 21];
        for (uint256 k; k < 13; ++k) {
            assertEq(uint256(list[k].reason), want[k]);
        }
    }
}
