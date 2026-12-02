// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {ISafe} from "src/spend-module/interfaces/ISafe.sol";

/**
 * @notice Minimal stand-in for Safe 1.4.1's module-execution surface.
 * @dev Reproduces the two behaviours the spend module actually depends on: an enabled-module
 *      registry, and `execTransactionFromModule` returning `false` on inner failure rather than
 *      bubbling the revert. The latter is exactly the trap `SolidCashModule.spend` guards against
 *      with its balance-delta assertion, so the mock must not "helpfully" bubble.
 */
contract MockSafe {
    mapping(address => bool) public isModuleEnabled;

    /// @notice Forces `execTransactionFromModule` to report failure, for testing the failure path.
    bool public execAlwaysFails;

    /// @notice Swallows the inner call entirely but still reports success, simulating a Safe or
    ///         token that lies about the transfer having happened.
    bool public execLiesAboutSuccess;

    function enableModule(address module) external {
        isModuleEnabled[module] = true;
    }

    function disableModule(address module) external {
        isModuleEnabled[module] = false;
    }

    function setExecAlwaysFails(bool value) external {
        execAlwaysFails = value;
    }

    function setExecLiesAboutSuccess(bool value) external {
        execLiesAboutSuccess = value;
    }

    error MockSafe__NotAModule(address caller);
    error MockSafe__UnsupportedOperation();

    /// @dev Like Safe 1.4.1, a caller that is not an enabled module is refused (the real Safe reverts
    ///      with GS104), so revocation is enforced at the Safe boundary and not only by the module's own
    ///      preflight. Only `Call` is supported: a settlement that switched to `DelegateCall` must fail
    ///      here rather than pass as a plain transfer.
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, ISafe.Operation operation)
        external
        returns (bool success)
    {
        if (!isModuleEnabled[msg.sender]) revert MockSafe__NotAModule(msg.sender);
        if (operation != ISafe.Operation.Call) revert MockSafe__UnsupportedOperation();

        if (execAlwaysFails) return false;
        if (execLiesAboutSuccess) return true;

        (success,) = to.call{value: value}(data);
    }

    receive() external payable {}
}
