// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Minimal token moves that tolerate tokens returning nothing (USDT) and report failure instead of reverting.
library TokenSend {
    /// @return ok True when `token.transfer(to, amount)` succeeded: the call did not revert and returned either nothing
    ///         or a first word equal to 1. Never reverts.
    function tryTransfer(address token, address to, uint256 amount) internal returns (bool ok) {
        if (token.code.length == 0) return false;
        bytes memory ret;
        (ok, ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (ok && ret.length != 0) ok = ret.length >= 32 && _firstWord(ret) == 1;
    }

    /// @return bal This contract's balance of `token`, or 0 when the call fails or returns less than one word.
    function balanceOfSelf(address token) internal view returns (uint256 bal) {
        if (token.code.length == 0) return 0;
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(0x70a08231, address(this)));
        if (ok && ret.length >= 32) bal = _firstWord(ret);
    }

    function _firstWord(bytes memory ret) private pure returns (uint256 w) {
        assembly {
            w := mload(add(ret, 32))
        }
    }
}
