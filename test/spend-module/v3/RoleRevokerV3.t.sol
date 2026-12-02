// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Auth, Authority} from "@solmate/auth/Auth.sol";
import {RolesAuthority} from "@solmate/auth/authorities/RolesAuthority.sol";

import {SolidRoleRevoker} from "src/spend-module/v3/SolidRoleRevoker.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {Mode} from "src/spend-module/v2/SolidCashTypes.sol";

import {V3Fixture} from "./V3Fixture.sol";

/**
 * @notice The guardian's fast path for cutting a leaked key, installed exactly as the Base deploy
 *         installs it: as the `RolesAuthority`'s own authority.
 *
 * @dev What must hold:
 *        - a revoked key stops at once, on every selector, including the refund paths a pause leaves
 *          open (`reverseSpend`), which is the reason this exists;
 *        - only the guardian can revoke, and nothing can be GRANTED through this path, directly or
 *          through the authority's other admin functions;
 *        - the owner (the 48h timelock in production) keeps full control, and can retire the path.
 */
contract RoleRevokerV3Test is V3Fixture {
    SolidRoleRevoker internal revoker;

    function setUp() public override {
        super.setUp();
        revoker = new SolidRoleRevoker(authority, guardian);
        vm.prank(owner);
        authority.setAuthority(revoker);
    }

    function test_guardianRevokes_keyStopsAtOnce() external {
        _setMode(Mode.Smart);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c"), 1_000e6, _pref(address(soUSD)));

        vm.prank(guardian);
        revoker.revoke(creditSpender, CREDIT_SPENDER_ROLE);
        assertFalse(authority.doesUserHaveRole(creditSpender, CREDIT_SPENDER_ROLE), "role kept");

        // The refund path stays open under a pause; it does not stay open to a revoked key.
        vm.prank(creditSpender);
        vm.expectRevert("UNAUTHORIZED");
        module.reverseSpend(address(safe), bytes32("c"), bytes32("r"), 1_000e6);

        vm.prank(creditSpender);
        vm.expectRevert("UNAUTHORIZED");
        module.spendCredit(address(safe), bytes32("c2"), 1e6, _pref(address(soUSD)));

        // Every other key keeps working: revoking is surgical, unlike a pause.
        vm.prank(spender);
        module.spend(address(safe), bytes32("d"), _pref(address(usdt)), _amounts(10e6));
        assertEq(module.debtUsd(address(safe)), 1_000e6, "the revoked key's booking moved");
    }

    function test_revoke_onlyGuardian() external {
        vm.prank(outsider);
        vm.expectRevert(SolidRoleRevoker.NotGuardian.selector);
        revoker.revoke(creditSpender, CREDIT_SPENDER_ROLE);

        // The owner revokes on the authority itself; the fast path is the guardian's alone.
        vm.prank(owner);
        vm.expectRevert(SolidRoleRevoker.NotGuardian.selector);
        revoker.revoke(creditSpender, CREDIT_SPENDER_ROLE);
    }

    function test_revoker_canNeverGrant() external {
        // The guardian cannot reach the authority's admin functions itself.
        vm.startPrank(guardian);
        vm.expectRevert("UNAUTHORIZED");
        authority.setUserRole(guardian, CREDIT_SPENDER_ROLE, true);
        vm.expectRevert("UNAUTHORIZED");
        authority.setRoleCapability(GUARDIAN_ROLE, address(module), ISolidCashModuleV3.setParams.selector, true);
        vm.expectRevert("UNAUTHORIZED");
        authority.setPublicCapability(address(module), ISolidCashModuleV3.spend.selector, true);
        vm.expectRevert("UNAUTHORIZED");
        authority.transferOwnership(guardian);
        vm.expectRevert();
        authority.setAuthority(Authority(address(0)));
        vm.stopPrank();

        // The revoker answers true for exactly one triple: itself, the authority, `setUserRole`.
        address a = address(authority);
        bytes4 setUserRole = RolesAuthority.setUserRole.selector;
        assertTrue(revoker.canCall(address(revoker), a, setUserRole), "its own revoke path");
        assertFalse(revoker.canCall(guardian, a, setUserRole), "the guardian directly");
        assertFalse(revoker.canCall(address(revoker), a, RolesAuthority.setRoleCapability.selector), "capabilities");
        assertFalse(revoker.canCall(address(revoker), a, RolesAuthority.setPublicCapability.selector), "public");
        assertFalse(revoker.canCall(address(revoker), a, Auth.setAuthority.selector), "setAuthority");
        assertFalse(revoker.canCall(address(revoker), a, Auth.transferOwnership.selector), "transferOwnership");
        assertFalse(revoker.canCall(address(revoker), address(module), setUserRole), "another target");
    }

    function test_owner_keepsFullControl() external {
        vm.prank(guardian);
        revoker.revoke(creditSpender, CREDIT_SPENDER_ROLE);

        // Re-granting is the owner's alone.
        vm.prank(owner);
        authority.setUserRole(creditSpender, CREDIT_SPENDER_ROLE, true);
        assertTrue(authority.doesUserHaveRole(creditSpender, CREDIT_SPENDER_ROLE), "owner could not re-grant");

        // And the owner can retire the fast path.
        vm.prank(owner);
        authority.setAuthority(Authority(address(0)));
        vm.prank(guardian);
        vm.expectRevert("UNAUTHORIZED");
        revoker.revoke(creditSpender, CREDIT_SPENDER_ROLE);
    }

    function test_constructor_refusesZero() external {
        vm.expectRevert(SolidRoleRevoker.InvalidInput.selector);
        new SolidRoleRevoker(RolesAuthority(address(0)), guardian);

        vm.expectRevert(SolidRoleRevoker.InvalidInput.selector);
        new SolidRoleRevoker(authority, address(0));
    }

    function _amounts(uint256 amount) internal pure returns (uint256[] memory list) {
        list = new uint256[](1);
        list[0] = amount;
    }
}
