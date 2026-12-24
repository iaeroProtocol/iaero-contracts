// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {AeroStakeDeposit} from "../src/AeroStakeDeposit.sol";

/// Reads reasons/AeroStakeDeposit.reasons.v4.json (the table the front end ships) and renders an entry for an Issue
/// exactly as its `placeholders` section says, so a test can assert the text a user would see.
abstract contract ReasonsTable is Test {
    string internal table;

    function _loadTable() internal {
        table = vm.readFile(string.concat(vm.projectRoot(), "/reasons/AeroStakeDeposit.reasons.v4.json"));
    }

    function _path(AeroStakeDeposit.Reason r, string memory field) internal pure returns (string memory) {
        return string.concat(".reasons[", vm.toString(uint256(r) - 1), "].", field);
    }

    function _entryString(AeroStakeDeposit.Reason r, string memory field) internal view returns (string memory) {
        return vm.parseJsonString(table, _path(r, field));
    }

    /// The entry, or its first variant whose `when` matches the issue (as `howToUse` says).
    function _chosen(AeroStakeDeposit.Issue memory i) internal view returns (string memory base) {
        base = string.concat(".reasons[", vm.toString(uint256(i.reason) - 1), "]");
        string memory vs = string.concat(base, ".variants");
        uint256 n = _arrayLength(vs);
        for (uint256 k; k < n; ++k) {
            string memory v = string.concat(vs, "[", vm.toString(k), "]");
            if (_matches(v, i)) return v;
        }
    }

    function _matches(string memory v, AeroStakeDeposit.Issue memory i) internal view returns (bool) {
        string memory w = string.concat(v, ".when");
        if (vm.keyExistsJson(table, string.concat(w, ".chainStatus"))) {
            if (vm.parseJsonUint(table, string.concat(w, ".chainStatus")) != i.chainStatus) return false;
        }
        if (vm.keyExistsJson(table, string.concat(w, ".chainId"))) {
            if (vm.parseJsonUint(table, string.concat(w, ".chainId")) != i.chainId) return false;
        }
        return true;
    }

    /// The instruction a front end shows for `i`, as the table defines it (variant applied).
    function _instruction(AeroStakeDeposit.Issue memory i, address caller) internal view returns (string memory) {
        return _render(vm.parseJsonString(table, string.concat(_chosen(i), ".instruction")), i, caller);
    }

    function _chosenString(AeroStakeDeposit.Issue memory i, string memory field) internal view returns (string memory) {
        return vm.parseJsonString(table, string.concat(_chosen(i), ".", field));
    }

    /// Asserts the table's entry for `i.reason`: its code, error signature and selector match the contract's error,
    /// its instruction renders to `expected`, and every step, wait and technical line renders completely.
    function _assertEntry(
        AeroStakeDeposit.Issue memory i,
        address caller,
        bytes4 selector,
        string memory errorSig,
        string memory expected
    ) internal view {
        assertEq(vm.parseJsonUint(table, _path(i.reason, "code")), uint256(i.reason), "table: code");
        assertEq(_entryString(i.reason, "error"), errorSig, "table: error signature");
        assertEq(bytes4(keccak256(bytes(errorSig))), selector, "table: signature vs contract error");
        assertEq(_entryString(i.reason, "selector"), vm.toString(abi.encodePacked(selector)), "table: selector");
        assertEq(_instruction(i, caller), expected, "table: instruction");
        // The text shown (the matching variant, or the entry) and every variant render completely.
        _assertRendersAt(_chosen(i), i, caller);
        string memory base = string.concat(".reasons[", vm.toString(uint256(i.reason) - 1), "]");
        _assertRendersAt(base, i, caller);
        uint256 n = _arrayLength(string.concat(base, ".variants"));
        for (uint256 k; k < n; ++k) {
            _assertRendersAt(string.concat(base, ".variants[", vm.toString(k), "]"), i, caller);
        }
    }

    function _assertRendersAt(string memory at, AeroStakeDeposit.Issue memory i, address caller) internal view {
        _assertComplete(_render(vm.parseJsonString(table, string.concat(at, ".instruction")), i, caller));
        _assertRenders(vm.parseJsonStringArray(table, string.concat(at, ".steps")), i, caller, true);
        _assertRenders(vm.parseJsonStringArray(table, string.concat(at, ".technical")), i, caller, false);
        _assertComplete(_render(vm.parseJsonString(table, string.concat(at, ".wait")), i, caller));
        _assertComplete(_render(vm.parseJsonString(table, string.concat(at, ".fee")), i, caller));
    }

    function _assertRenders(string[] memory lines, AeroStakeDeposit.Issue memory i, address caller, bool nonEmpty)
        internal
        view
    {
        if (nonEmpty) assertGt(lines.length, 0, "table: no steps");
        for (uint256 k; k < lines.length; ++k) {
            _assertComplete(_render(lines[k], i, caller));
        }
    }

    function _assertComplete(string memory s) internal pure {
        bytes memory b = bytes(s);
        assertGt(b.length, 0, "table: empty text");
        for (uint256 k; k < b.length; ++k) {
            assertTrue(b[k] != "{" && b[k] != "}", string.concat("table: unrendered placeholder in: ", s));
        }
    }

    function _render(string memory t, AeroStakeDeposit.Issue memory i, address caller)
        internal
        view
        returns (string memory)
    {
        t = vm.replace(t, "{tokenId}", vm.toString(i.tokenId));
        t = vm.replace(t, "{chainId}", vm.toString(i.chainId));
        t = vm.replace(t, "{chainName}", _chainName(i.chainId));
        t = vm.replace(t, "{amountWei}", vm.toString(i.amount));
        t = vm.replace(t, "{amount}", _tokens(i.amount));
        t = vm.replace(t, "{limit}", _tokens(i.limit));
        t = vm.replace(t, "{time}", _utc(i.time));
        t = vm.replace(t, "{readyAt}", i.readyAt == 0 ? "now" : _utc(i.readyAt));
        t = vm.replace(t, "{account}", vm.toString(i.account));
        t = vm.replace(t, "{caller}", vm.toString(caller));
        return t;
    }

    function _chainName(uint256 chainId) internal view returns (string memory) {
        uint256 n = _arrayLength(".chains");
        for (uint256 k; k < n; ++k) {
            string memory base = string.concat(".chains[", vm.toString(k), "]");
            if (vm.parseJsonUint(table, string.concat(base, ".id")) == chainId) {
                return vm.parseJsonString(table, string.concat(base, ".name"));
            }
        }
        return string.concat("chain ", vm.toString(chainId));
    }

    function _arrayLength(string memory key) internal view returns (uint256 n) {
        while (vm.keyExistsJson(table, string.concat(key, "[", vm.toString(n), "]"))) ++n;
    }

    /// 18-decimal amount in whole tokens, trailing zeros trimmed.
    function _tokens(uint256 v) internal pure returns (string memory) {
        string memory whole = _dec(v / 1e18);
        uint256 frac = v % 1e18;
        if (frac == 0) return whole;
        bytes memory f = bytes(_dec(frac + 1e18)); // "1" followed by 18 digits
        uint256 end = f.length;
        while (f[end - 1] == "0") --end;
        bytes memory out = new bytes(end - 1);
        for (uint256 k = 1; k < end; ++k) {
            out[k - 1] = f[k];
        }
        return string.concat(whole, ".", string(out));
    }

    function _dec(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        bytes memory b;
        while (v != 0) {
            b = abi.encodePacked(bytes1(uint8(48 + (v % 10))), b);
            v /= 10;
        }
        return string(b);
    }

    /// Unix seconds as "YYYY-MM-DD HH:MM UTC" (days-from-civil inverse, proleptic Gregorian).
    function _utc(uint256 t) internal pure returns (string memory) {
        uint256 z = t / 86_400 + 719_468;
        uint256 era = z / 146_097;
        uint256 doe = z - era * 146_097;
        uint256 yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        uint256 d = doy - (153 * mp + 2) / 5 + 1;
        uint256 m = mp < 10 ? mp + 3 : mp - 9;
        uint256 y = yoe + era * 400 + (m <= 2 ? 1 : 0);
        uint256 secs = t % 86_400;
        return string.concat(
            _dec(y), "-", _two(m), "-", _two(d), " ", _two(secs / 3600), ":", _two((secs % 3600) / 60), " UTC"
        );
    }

    function _two(uint256 v) internal pure returns (string memory) {
        return v < 10 ? string.concat("0", _dec(v)) : _dec(v);
    }
}
