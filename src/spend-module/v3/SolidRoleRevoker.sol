// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Authority} from "@solmate/auth/Auth.sol";
import {RolesAuthority} from "@solmate/auth/authorities/RolesAuthority.sol";

/**
 * @title SolidRoleRevoker
 * @notice The guardian's fast path for cutting a key off the cash core: it removes any user from any
 *         role on the core's `RolesAuthority` instantly, and it can never grant anything.
 *
 * @dev **Why it exists.** The `RolesAuthority` is owned by the 48h timelock, because whoever can write
 *      it can grant itself every role, the 8h configuration tier and `liquidate` included. That makes
 *      every change to it wait 48 hours, revocation too, so a leaked backend key would keep working
 *      for 48 hours. Pausing does not close that gap: refunds (`reverseSpend`, a downward
 *      `adjustBookedSpend`) deliberately keep flowing while paused, and a leaked credit-spender key
 *      could use them to write the credit book down.
 *
 *      **How.** Installed as the `RolesAuthority`'s own `authority`, this contract answers `canCall`
 *      with true for exactly one triple: itself, that authority, `setUserRole`. Its only entry point
 *      fixes `enabled` to false, so the guardian can remove a role and never add one.
 *      `setRoleCapability`, `setPublicCapability`, `setAuthority` and `transferOwnership` stay with
 *      the owner (the 48h timelock).
 *
 *      Revoking fails closed, as pausing does: the worst a compromised guardian can do with it is
 *      stop cards until the timelock re-grants, which it could already do by pausing. Replacing the
 *      guardian, or removing this path, is the timelock's `setAuthority`.
 *
 *      **Operating it.** Keep a standby spender key granted beside the live one. If the live key
 *      leaks, revoke it here and switch the backend to the standby: no outage and no 48h wait.
 */
contract SolidRoleRevoker is Authority {
    /// @notice The authority this contract may remove roles on.
    RolesAuthority public immutable rolesAuthority;

    /// @notice The only caller of `revoke`.
    address public immutable guardian;

    event RoleRevoked(address indexed user, uint8 indexed role, address indexed by);

    error InvalidInput();
    error NotGuardian();

    constructor(RolesAuthority rolesAuthority_, address guardian_) {
        if (address(rolesAuthority_) == address(0) || guardian_ == address(0)) revert InvalidInput();
        rolesAuthority = rolesAuthority_;
        guardian = guardian_;
    }

    /// @notice Removes `user` from `role`, effective immediately. Guardian only; cannot grant.
    function revoke(address user, uint8 role) external {
        if (msg.sender != guardian) revert NotGuardian();
        rolesAuthority.setUserRole(user, role, false);
        emit RoleRevoked(user, role, msg.sender);
    }

    /// @notice True only for this contract calling `setUserRole` on `rolesAuthority`.
    function canCall(address user, address target, bytes4 functionSig) external view returns (bool) {
        return user == address(this) && target == address(rolesAuthority)
            && functionSig == RolesAuthority.setUserRole.selector;
    }
}
