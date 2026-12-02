// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Vm} from "@forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {SolidCashModuleV2} from "src/spend-module/v2/SolidCashModuleV2.sol";
import {SolidCashModuleV2Setters} from "src/spend-module/v2/SolidCashModuleV2Setters.sol";
import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {SolidCashModuleV3} from "src/spend-module/v3/SolidCashModuleV3.sol";
import {SolidCashModuleV3Setters} from "src/spend-module/v3/SolidCashModuleV3Setters.sol";
import {SolidCashModuleV3Accounts} from "src/spend-module/v3/SolidCashModuleV3Accounts.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {SpendingLimit} from "src/spend-module/libraries/SpendingLimitLib.sol";
import {Mode, Params} from "src/spend-module/v2/SolidCashTypes.sol";

import {MockSafe} from "../mocks/MockSafe.sol";
import {V3MigrationFixture} from "./V3MigrationFixture.sol";

/**
 * @notice Moving a Safe from the live v2 core onto v3, exactly as the app's Stocks batch does it:
 *         withdraw v2 escrow, disable v2, enable v3, `registerSafe` on v3, `acceptTerms`.
 *
 * @dev Runs against a REAL `SolidCashModuleV2` as the predecessor, because the whole point is that
 *      v3 reads v2's own getters correctly. What must hold:
 *
 *        - the move is invisible: mode, any armed switch (with its clock), caps and
 *          spent-this-window all arrive, so moving is neither a reset nor a fresh daily window;
 *        - the move is refused while v2 holds an obligation or a hold for the Safe (debt, an armed
 *          withdrawal, a fraud/arrears pause) or is still enabled beside v3;
 *        - inheritance happens once: a returning v3 Safe keeps v3's own record;
 *        - re-enabling v2 by hand makes v3 inert, and v2 keeps working.
 */
contract MigrationV3Test is V3MigrationFixture {
    event SafeMigrated(
        address indexed safe, address indexed from, Mode mode, uint64 incomingModeStartTime, bool limitInherited
    );
    event TermsAccepted(address indexed account, bytes32 indexed termsHash);

    // ========================================= THE MOVE =========================================

    function test_move_carriesModeCapsAndSpentThisWindow() external {
        // Spend on v2 so there is something in the window to carry.
        vm.prank(spender);
        v2.spend(address(mover), bytes32("v2-1"), _one(address(usdt)), _oneAmount(1_500e6));
        _v2SetMode(Mode.Credit);

        SpendingLimit memory before = SolidCashModuleV2Setters(address(v2)).applicableSpendingLimit(address(mover));
        assertEq(before.spentToday, 1_500e6, "precondition: spent on v2");

        // `_move` inlined: the expectation binds to the next call, which must be `registerSafe`.
        mover.disableModule(address(v2));
        mover.enableModule(address(module));
        vm.expectEmit(true, true, false, true, address(module));
        emit SafeMigrated(address(mover), address(v2), Mode.Credit, 0, true);
        vm.prank(address(mover));
        module.registerSafe(0, 0, 0);

        assertTrue(module.isRegistered(address(mover)), "not registered on v3");
        assertEq(uint8(module.getMode(address(mover))), uint8(Mode.Credit), "credit mode not carried");

        SpendingLimit memory l = module.applicableSpendingLimit(address(mover));
        assertEq(l.dailyLimit, 10_000e6, "daily cap not carried");
        assertEq(l.monthlyLimit, 100_000e6, "monthly cap not carried");
        assertEq(l.spentToday, 1_500e6, "spent-today reset by the move: a fresh daily window");
        assertEq(l.spentThisMonth, 1_500e6, "spent-this-month reset by the move");
        assertEq(l.timezoneOffset, 3600, "timezone not carried");
        assertEq(l.dailyRenewalTimestamp, before.dailyRenewalTimestamp, "daily window re-anchored");

        // Credit works at once on v3: the mode delay was already waited out on v2.
        vm.prank(creditSpender);
        module.spendCredit(address(mover), bytes32("v3-1"), 1_000e6, _pref(address(soUSD)));
        assertEq(module.debtUsd(address(mover)), 1_000e6, "credit spend on the moved Safe");
    }

    /// @dev The daily window binds across the move: what was spent on v2 counts against v3.
    function test_move_windowBindsAcrossCores() external {
        vm.prank(spender);
        v2.spend(address(mover), bytes32("v2-1"), _one(address(usdt)), _oneAmount(9_500e6));

        _move(mover);

        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.ExceedsAvailableLimit.selector);
        module.spend(address(mover), bytes32("v3-1"), _one(address(usdt)), _oneAmount(1_000e6));

        vm.prank(spender);
        module.spend(address(mover), bytes32("v3-2"), _one(address(usdt)), _oneAmount(500e6));
    }

    function test_move_carriesAnArmedSwitchWithItsClock() external {
        Params memory p = _params();
        p.modeDelay = 1 days;
        vm.prank(owner);
        SolidCashModuleV2Setters(address(v2)).setParams(p);
        vm.prank(owner);
        module.setParams(p);

        _v2SetMode(Mode.Credit);
        uint64 maturesAt = v2.incomingModeStartTime(address(mover));
        assertGt(maturesAt, block.timestamp, "precondition: switch armed on v2");

        vm.warp(block.timestamp + 6 hours);
        _move(mover);

        assertEq(uint8(module.getMode(address(mover))), uint8(Mode.Debit), "armed switch applied early");
        assertEq(uint8(module.getIncomingMode(address(mover))), uint8(Mode.Credit), "armed switch lost");
        assertEq(module.incomingModeStartTime(address(mover)), maturesAt, "delay restarted or shortened");

        vm.warp(maturesAt);
        assertEq(uint8(module.getMode(address(mover))), uint8(Mode.Credit), "switch did not mature on v3");
    }

    function test_move_clampsInheritedCapsToV3Ceilings() external {
        Params memory p = _params();
        p.maxPerTxUsd = 2_000e6;
        p.maxDailyLimitUsd = 5_000e6;
        p.defaultDailyLimitUsd = 5_000e6;
        vm.prank(owner);
        module.setParams(p);

        _move(mover);

        assertEq(module.applicableSpendingLimit(address(mover)).dailyLimit, 5_000e6, "cap above v3's ceiling");
    }

    // ========================================= REFUSALS =========================================

    function test_move_refusedWithV2Debt() external {
        _v2SetMode(Mode.Credit);
        vm.prank(creditSpender);
        v2.spendCredit(address(mover), bytes32("v2-credit"), 1_000e6, _pref(address(soUSD)));

        mover.disableModule(address(v2));
        mover.enableModule(address(module));

        vm.prank(address(mover));
        vm.expectRevert(SolidCashStorageV3.PredecessorHasDebt.selector);
        module.registerSafe(0, 0, 0);
    }

    function test_move_refusedWhileHeldOnV2() external {
        vm.prank(guardian);
        SolidCashModuleV2Setters(address(v2)).setSafePaused(address(mover), true);

        mover.disableModule(address(v2));
        mover.enableModule(address(module));

        vm.prank(address(mover));
        vm.expectRevert(SolidCashStorageV3.PredecessorSafePaused.selector);
        module.registerSafe(0, 0, 0);
    }

    function test_move_refusedWithAnArmedV2Withdrawal() external {
        // Escrow on v2, repay to zero, then arm a withdrawal and leave it armed.
        _v2SetMode(Mode.Credit);
        vm.prank(creditSpender);
        v2.spendCredit(address(mover), bytes32("v2-credit"), 1_000e6, _pref(address(soUSD)));
        vm.prank(address(mover));
        SolidCashModuleV2Setters(address(v2)).repayFromSafe(address(mover), address(soUSD), 2_000e6);
        vm.prank(address(mover));
        v2.requestCollateralWithdrawal(address(soUSD), 1e6);

        mover.disableModule(address(v2));
        mover.enableModule(address(module));

        vm.prank(address(mover));
        vm.expectRevert(SolidCashStorageV3.PredecessorWithdrawalPending.selector);
        module.registerSafe(0, 0, 0);
    }

    function test_move_refusedWhileV2StillEnabled() external {
        mover.enableModule(address(module));

        vm.prank(address(mover));
        vm.expectRevert(SolidCashStorageV3.LegacyModuleStillEnabled.selector);
        module.registerSafe(0, 0, 0);
    }

    // ========================================= ONCE ONLY =========================================

    function test_inheritanceHappensOnlyOnce() external {
        _v2SetMode(Mode.Credit);
        _move(mover);

        vm.prank(address(mover));
        module.setMode(Mode.Debit);
        vm.prank(address(mover));
        module.deregisterSafe();

        // Re-registering keeps v3's own record and does not re-import v2's Credit mode.
        vm.prank(address(mover));
        module.registerSafe(0, 0, 0);
        assertEq(uint8(module.getMode(address(mover))), uint8(Mode.Debit), "v2 mode re-inherited");
    }

    function test_newSafe_registersFreshWithItsArguments() external {
        MockSafe fresh = new MockSafe();
        fresh.enableModule(address(module));

        vm.recordLogs();
        vm.prank(address(fresh));
        module.registerSafe(2_000e6, 20_000e6, -3600);

        SpendingLimit memory l = module.applicableSpendingLimit(address(fresh));
        assertEq(l.dailyLimit, 2_000e6, "argument ignored for a Safe with nothing to inherit");
        assertEq(l.timezoneOffset, -3600, "timezone argument ignored");
        assertEq(uint8(module.getMode(address(fresh))), uint8(Mode.Debit), "fresh Safe not in Debit");

        // Read once: `getRecordedLogs` drains the buffer.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 migrated = keccak256("SafeMigrated(address,address,uint8,uint64,bool)");
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != migrated, "a fresh Safe reported as migrated");
        }
    }

    /**
     * @dev The regression this guards: v2's limit reader rolls an EMPTY record's window forward, so a
     *      Safe that never touched v2 still reads back with a non-zero renewal timestamp. Using that
     *      as the "has a v2 record" marker seeded every new Safe with zero caps.
     */
    function test_newSafe_isNotSeededWithZeroCaps() external {
        MockSafe fresh = new MockSafe();
        fresh.enableModule(address(module));

        vm.prank(address(fresh));
        module.registerSafe(0, 0, 0);

        SpendingLimit memory l = module.applicableSpendingLimit(address(fresh));
        assertEq(l.dailyLimit, DAILY, "new Safe did not get the default daily cap");
        assertEq(l.monthlyLimit, MONTHLY, "new Safe did not get the default monthly cap");
    }

    /// @dev A v2 user who chose zero caps keeps them: inheriting must not hand back the defaults.
    function test_move_keepsAUserChosenZeroCap() external {
        vm.prank(address(mover));
        v2.decreaseSpendingLimit(0, 0);

        _move(mover);

        SpendingLimit memory l = module.applicableSpendingLimit(address(mover));
        assertEq(l.dailyLimit, 0, "a user-lowered cap was raised by moving");
        assertEq(l.monthlyLimit, 0, "a user-lowered cap was raised by moving");
    }

    // ========================================= COEXISTENCE =========================================

    /// @dev Re-enabling v2 by hand makes v3 refuse to act, and v2 still works: fail closed toward v2.
    function test_reEnablingV2_makesV3Inert() external {
        _move(mover);
        mover.enableModule(address(v2));

        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.LegacyModuleStillEnabled.selector);
        module.spend(address(mover), bytes32("v3-1"), _one(address(usdt)), _oneAmount(100e6));

        assertTrue(module.isLegacyEnabledOn(address(mover)), "legacy state not reported");

        vm.prank(spender);
        v2.spend(address(mover), bytes32("v2-after"), _one(address(usdt)), _oneAmount(100e6));
    }

    // ========================================= TERMS =========================================

    function test_acceptTerms_needsNoRegistration() external {
        MockSafe stranger = new MockSafe();

        vm.expectEmit(true, true, false, true, address(module));
        emit TermsAccepted(address(stranger), TERMS);
        vm.prank(address(stranger));
        module.acceptTerms(TERMS);

        assertEq(module.acceptedTerms(address(stranger)), TERMS, "terms hash not recorded");
        assertFalse(module.isRegistered(address(stranger)), "accepting terms registered the Safe");
    }

    function test_acceptTerms_refusesZero() external {
        vm.prank(address(mover));
        vm.expectRevert(SolidCashStorageV3.InvalidInput.selector);
        module.acceptTerms(bytes32(0));
    }

    /// @dev The whole app batch in one go: what the passkey signs, in its order.
    function test_appBatch_endToEnd() external {
        _v2SetMode(Mode.Credit);

        mover.disableModule(address(v2));
        mover.enableModule(address(module));
        vm.startPrank(address(mover));
        module.registerSafe(10_000e6, 100_000e6, 3600);
        module.acceptTerms(TERMS);
        vm.stopPrank();

        assertTrue(module.isRegistered(address(mover)), "batch did not register");
        assertEq(module.acceptedTerms(address(mover)), TERMS, "batch did not record terms");
        assertEq(uint8(module.getMode(address(mover))), uint8(Mode.Credit), "batch lost the mode");
    }

    // ========================================= CONFIGURATION ORDER =========================================

    /// @dev A core whose ceilings are still zero would seed or clamp limits to zero. It refuses instead.
    function test_registration_refusedBeforeConfiguration() external {
        SolidCashModuleV3Accounts a = new SolidCashModuleV3Accounts(treasury, v1Module, address(v2));
        SolidCashModuleV3Setters st = new SolidCashModuleV3Setters(address(a), treasury, v1Module, address(v2));
        SolidCashModuleV3 c = new SolidCashModuleV3(address(st), treasury, v1Module, address(v2));
        ISolidCashModuleV3 bare = ISolidCashModuleV3(
            address(
                new ERC1967Proxy(
                    address(c),
                    abi.encodeCall(SolidCashModuleV3Setters.initialize, (owner, address(authority), address(provider)))
                )
            )
        );

        MockSafe fresh = new MockSafe();
        fresh.enableModule(address(bare));
        vm.prank(address(fresh));
        vm.expectRevert(SolidCashStorageV3.InvalidInput.selector);
        bare.registerSafe(0, 0, 0);
    }
}
