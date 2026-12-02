// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Initializable} from "@oz/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@oz/proxy/utils/UUPSUpgradeable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {SolidCashModuleV3} from "src/spend-module/v3/SolidCashModuleV3.sol";
import {SolidCashModuleV3Setters} from "src/spend-module/v3/SolidCashModuleV3Setters.sol";
import {SolidCashModuleV3Accounts} from "src/spend-module/v3/SolidCashModuleV3Accounts.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {SpendingLimit} from "src/spend-module/libraries/SpendingLimitLib.sol";
import {Mode, Params} from "src/spend-module/v2/SolidCashTypes.sol";

import {MockToken} from "../mocks/MockToken.sol";
import {V3Fixture} from "./V3Fixture.sol";

/// @dev A well-formed UUPS contract that is not a cash core: OpenZeppelin alone would accept it.
contract UnrelatedUups is UUPSUpgradeable {
    function _authorizeUpgrade(address) internal override {}
}

/**
 * @notice Who can change v3's code, and that nothing else can: initialization, the inert
 *         implementations, the halves' construction checks, and the owner-only UUPS upgrade.
 *
 * @dev The properties pinned here are the ones that make an upgradeable custody contract safe:
 *        - the proxy is initialised once, atomically, and no implementation can ever be;
 *        - code in the setters and accounts halves never runs except under the proxy;
 *        - only the right half, built for the same deployment, can be wired in as the next hop;
 *        - only the owner can upgrade, no grant on the authority changes that, and only to a core
 *          of this family: never a half, an unrelated UUPS contract or an address without code;
 *        - an upgrade keeps every byte of state.
 *
 *      What this suite cannot show is that a FUTURE implementation's layout matches: it upgrades
 *      between two builds of the same source. `StorageLayoutV3` pins the layout field by field; once
 *      the Base proxy exists, every upgrade should also be rehearsed on a Base fork of the live proxy.
 */
contract UpgradeAndInitV3Test is V3Fixture {
    /// @dev OpenZeppelin 5's `Initializable` namespace; `_initialized` is the low 64 bits.
    bytes32 internal constant INITIALIZABLE_STORAGE = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    // ========================================= INITIALIZATION =========================================

    function test_initialize_runsOnlyOnce() external {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        module.initialize(outsider, address(authority), address(provider));
        assertEq(module.owner(), owner, "re-initialisation changed the owner");
    }

    function test_implementations_cannotBeInitialized() external {
        // The core has no `initialize`; its fallback refuses to forward outside the proxy.
        vm.expectRevert(SolidCashStorageV3.NotDelegated.selector);
        ISolidCashModuleV3(address(coreImpl)).initialize(outsider, address(authority), address(provider));

        vm.expectRevert(SolidCashStorageV3.NotDelegated.selector);
        settersImpl.initialize(outsider, address(authority), address(provider));
    }

    /// @dev Independent of `onlyDelegated`, which would mask a missing `_disableInitializers()`.
    function test_implementations_haveInitializersDisabled() external {
        address[3] memory impls = [address(coreImpl), address(settersImpl), address(accountsImpl)];
        for (uint256 i = 0; i < impls.length; ++i) {
            uint256 word = uint256(vm.load(impls[i], INITIALIZABLE_STORAGE));
            assertEq(uint64(word), type(uint64).max, "an implementation can still be initialised");
        }
    }

    /// @dev An upgrade cannot smuggle a second initialisation in through its call data.
    function test_upgradeToAndCall_cannotReinitialize() external {
        address next = _newCoreImpl();
        vm.prank(owner);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        module.upgradeToAndCall(
            next, abi.encodeCall(SolidCashModuleV3Setters.initialize, (outsider, address(authority), address(provider)))
        );
        assertEq(_implementation(), address(coreImpl), "upgrade applied despite the revert");
        assertEq(module.owner(), owner, "owner changed");
    }

    function test_implementations_refuseDirectCalls() external {
        vm.expectRevert(SolidCashStorageV3.NotDelegated.selector);
        ISolidCashModuleV3(address(coreImpl)).isRegistered(address(safe));

        vm.expectRevert(SolidCashStorageV3.NotDelegated.selector);
        settersImpl.pause();

        vm.expectRevert(SolidCashStorageV3.NotDelegated.selector);
        accountsImpl.isRegistered(address(safe));

        // The core's own value paths run on the implementation's storage, which has no owner and no
        // authority, so every privileged path fails closed, even for the proxy's owner.
        vm.prank(owner);
        vm.expectRevert("UNAUTHORIZED");
        coreImpl.spendCredit(address(safe), bytes32("x"), 1e6, _pref(address(soUSD)));
    }

    // ========================================= CONSTRUCTION =========================================

    function test_constructor_refusesHalvesBuiltForAnotherDeployment() external {
        SolidCashModuleV3Accounts a = new SolidCashModuleV3Accounts(treasury, v1Module, address(0));

        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        new SolidCashModuleV3Setters(address(a), makeAddr("otherTreasury"), v1Module, address(0));

        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        new SolidCashModuleV3Setters(address(a), treasury, makeAddr("otherV1"), address(0));

        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        new SolidCashModuleV3Setters(address(a), treasury, v1Module, makeAddr("otherPredecessor"));

        SolidCashModuleV3Setters st = new SolidCashModuleV3Setters(address(a), treasury, v1Module, address(0));
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        new SolidCashModuleV3(address(st), makeAddr("otherTreasury"), v1Module, address(0));
    }

    /// @dev The immutables alone cannot tell the halves apart; the identity check can.
    function test_constructor_refusesTheWrongHalf() external {
        // Accounts passed as the setters: the setters' selectors would all be unreachable.
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        new SolidCashModuleV3(address(accountsImpl), treasury, v1Module, address(0));

        // Another core passed as the setters: every unknown selector would recurse.
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        new SolidCashModuleV3(address(coreImpl), treasury, v1Module, address(0));

        // The setters passed as the accounts.
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        new SolidCashModuleV3Setters(address(settersImpl), treasury, v1Module, address(0));
    }

    function test_cashHalfId_namesEachHalf() external {
        bytes32 core = coreImpl.cashHalfId();
        bytes32 setters_ = settersImpl.cashHalfId();
        bytes32 accounts_ = accountsImpl.cashHalfId();
        assertTrue(core != setters_ && core != accounts_ && setters_ != accounts_, "two halves share an identity");
        // Through the proxy, the core answers.
        assertEq(module.cashHalfId(), core, "proxy identity");
    }

    function test_constructor_refusesANextHopWithNoCode() external {
        vm.expectRevert(SolidCashStorageV3.InvalidInput.selector);
        new SolidCashModuleV3(makeAddr("nothing"), treasury, v1Module, address(0));

        vm.expectRevert(SolidCashStorageV3.InvalidInput.selector);
        new SolidCashModuleV3Setters(makeAddr("nothing"), treasury, v1Module, address(0));
    }

    function test_constructor_refusesAZeroTreasury() external {
        vm.expectRevert(SolidCashStorageV3.InvalidInput.selector);
        new SolidCashModuleV3Accounts(address(0), v1Module, address(0));
    }

    // ========================================= UPGRADE AUTHORITY =========================================

    function test_upgrade_onlyOwner() external {
        address next = _newCoreImpl();

        vm.prank(outsider);
        vm.expectRevert(SolidCashStorageV3.Unauthorized.selector);
        module.upgradeToAndCall(next, "");

        vm.prank(owner);
        module.upgradeToAndCall(next, "");
        assertEq(_implementation(), next, "owner could not upgrade");
    }

    /// @dev The upgrade check reads `owner` directly, so no authority configuration can widen it.
    function test_upgrade_notGrantableThroughTheAuthority() external {
        address next = _newCoreImpl();

        vm.prank(owner);
        authority.setRoleCapability(
            CREDIT_SPENDER_ROLE, address(module), ISolidCashModuleV3.upgradeToAndCall.selector, true
        );
        vm.prank(owner);
        authority.setPublicCapability(address(module), ISolidCashModuleV3.upgradeToAndCall.selector, true);

        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.Unauthorized.selector);
        module.upgradeToAndCall(next, "");

        vm.prank(outsider);
        vm.expectRevert(SolidCashStorageV3.Unauthorized.selector);
        module.upgradeToAndCall(next, "");
    }

    /// @dev A pending owner is not an owner: it cannot upgrade before accepting.
    function test_upgrade_pendingOwnerCannotUpgrade() external {
        address next = makeAddr("nextOwner");
        vm.prank(owner);
        module.transferOwnership(next);

        address impl = _newCoreImpl();
        vm.prank(next);
        vm.expectRevert(SolidCashStorageV3.Unauthorized.selector);
        module.upgradeToAndCall(impl, "");
    }

    function test_upgrade_refusesANonUupsImplementation() external {
        address notUups = address(new MockToken("x", "x", 6));

        vm.prank(owner);
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        module.upgradeToAndCall(notUups, "");

        assertEq(_implementation(), address(coreImpl), "proxy pointed at a contract that cannot upgrade");
    }

    /**
     * @dev The case OpenZeppelin's own check misses: a valid UUPS contract that is not a cash core
     *      would be accepted, then nothing could ever satisfy its `_authorizeUpgrade` again and
     *      every escrow would be frozen for good.
     */
    function test_upgrade_refusesAnUnrelatedUupsContract() external {
        address other = address(new UnrelatedUups());

        vm.prank(owner);
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        module.upgradeToAndCall(other, "");

        assertEq(_implementation(), address(coreImpl), "proxy pointed at an unrelated contract");
    }

    function test_upgrade_refusesTheOtherHalves() external {
        vm.startPrank(owner);
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        module.upgradeToAndCall(address(settersImpl), "");

        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        module.upgradeToAndCall(address(accountsImpl), "");
        vm.stopPrank();

        assertEq(_implementation(), address(coreImpl), "proxy pointed at a half");
    }

    function test_upgrade_refusesAnAddressWithoutCode() external {
        vm.prank(owner);
        vm.expectRevert(SolidCashStorageV3.ImplementationMismatch.selector);
        module.upgradeToAndCall(makeAddr("noCode"), "");
    }

    /// @dev Nothing in the module takes ETH; a stray transfer must bounce, not get stuck.
    function test_proxy_refusesValue() external {
        vm.deal(outsider, 1 ether);
        vm.startPrank(outsider);
        (bool plain,) = address(module).call{value: 1 wei}("");
        (bool withCall,) = address(module).call{value: 1 wei}(abi.encodeCall(ISolidCashModuleV3.isPaused, ()));
        vm.stopPrank();
        assertFalse(plain, "accepted a plain transfer");
        assertFalse(withCall, "accepted value with a call");
        assertEq(address(module).balance, 0, "module holds ETH");
    }

    function test_upgradeToAndCall_refusedOnTheImplementation() external {
        vm.prank(owner);
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        coreImpl.upgradeToAndCall(address(coreImpl), "");
    }

    function test_proxiableUUID_onlyOnTheImplementation() external {
        assertEq(coreImpl.proxiableUUID(), ERC1967Utils.IMPLEMENTATION_SLOT, "implementation UUID");

        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        module.proxiableUUID();
    }

    // ========================================= STATE ACROSS AN UPGRADE =========================================

    function test_upgrade_keepsEveryPosition() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("before"), 1_000e6, _pref(address(soUSD)));

        uint256 debt = module.debtUsd(address(safe));
        uint256 escrow = module.collateralOf(address(safe), address(soUSD));
        address[] memory held = module.escrowedTokensOf(address(safe));
        SpendingLimit memory limit = module.applicableSpendingLimit(address(safe));
        Params memory params = module.getParams();

        // Built first: deploying inside the call's arguments would consume the prank.
        address next = _newCoreImpl();
        vm.prank(owner);
        module.upgradeToAndCall(next, "");

        assertEq(module.debtUsd(address(safe)), debt, "debt moved");
        assertEq(module.collateralOf(address(safe), address(soUSD)), escrow, "escrow moved");
        assertEq(module.escrowedTokensOf(address(safe)).length, held.length, "escrowed set moved");
        assertEq(module.applicableSpendingLimit(address(safe)).spentToday, limit.spentToday, "window moved");
        assertEq(module.getParams().maxPerTxUsd, params.maxPerTxUsd, "params moved");
        assertEq(module.owner(), owner, "owner moved");
        assertEq(address(module.authority()), address(authority), "authority moved");
        assertTrue(module.isRegistered(address(safe)), "registration lost");
        assertEq(uint8(module.getMode(address(safe))), uint8(Mode.Credit), "mode lost");

        // And it still works: the replay guard survived, and a new spend books.
        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.TransactionAlreadyBooked.selector);
        module.spendCredit(address(safe), bytes32("before"), 1e6, _pref(address(soUSD)));

        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("after"), 500e6, _pref(address(soUSD)));
        assertEq(module.debtUsd(address(safe)), debt + 500e6, "post-upgrade spend");
    }

    /// @dev The reentrancy guard lives in its own namespace and keeps working across an upgrade.
    function test_upgrade_keepsTheReentrancyGuardUsable() external {
        // Built first: deploying inside the call's arguments would consume the prank.
        address next = _newCoreImpl();
        vm.prank(owner);
        module.upgradeToAndCall(next, "");

        vm.prank(spender);
        module.spend(address(safe), bytes32("d1"), _pref(address(usdt)), _amount(10e6));
        vm.prank(spender);
        module.spend(address(safe), bytes32("d2"), _pref(address(usdt)), _amount(10e6));
    }

    // ========================================= HELPERS =========================================

    function _newCoreImpl() internal returns (address) {
        SolidCashModuleV3Accounts a = new SolidCashModuleV3Accounts(treasury, v1Module, address(0));
        SolidCashModuleV3Setters st = new SolidCashModuleV3Setters(address(a), treasury, v1Module, address(0));
        return address(new SolidCashModuleV3(address(st), treasury, v1Module, address(0)));
    }

    function _implementation() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(module), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _amount(uint256 amount) internal pure returns (uint256[] memory list) {
        list = new uint256[](1);
        list[0] = amount;
    }
}
