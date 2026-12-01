// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {SolidCashModuleV2Setters} from "src/spend-module/v2/SolidCashModuleV2Setters.sol";
import {SpendingLimit} from "src/spend-module/libraries/SpendingLimitLib.sol";
import {Mode} from "src/spend-module/v2/SolidCashTypes.sol";

import {V3MigrationFixture} from "./V3MigrationFixture.sol";

/**
 * @notice v2 and v3 run side by side on Base, and a Safe that moved stays registered on v2. These are
 *         the places the two must agree. Every rule is enforced one-way, by v3 reading v2: v2 is
 *         sealed and cannot read v3.
 *
 * @dev What must hold:
 *        - v2's global pause and per-Safe hold stop v3 too, because ops' tooling targets v2;
 *        - neither switch closes the user's exits (repay, then withdraw);
 *        - a card operation booked on v2 cannot be booked again on v3 (no double charge on retry);
 *        - deregistering from v2 before moving is neither a fresh spending window nor a cap raise.
 */
contract CrossCoreV3Test is V3MigrationFixture {
    // ========================================= v2's SWITCHES BIND v3 =========================================

    function test_v2GlobalPause_stopsV3() external {
        _setMode(Mode.Smart);
        vm.prank(owner);
        SolidCashModuleV2Setters(address(v2)).pause();

        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.Paused.selector);
        module.spend(address(safe), bytes32("d"), _one(address(usdt)), _oneAmount(10e6));

        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.Paused.selector);
        module.spendCredit(address(safe), bytes32("c"), 10e6, _pref(address(soUSD)));

        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.Paused.selector);
        module.bookForcedSpend(address(safe), bytes32("f"), 10e6, _pref(address(soUSD)));

        vm.prank(owner);
        SolidCashModuleV2Setters(address(v2)).unpause();
        vm.prank(spender);
        module.spend(address(safe), bytes32("d"), _one(address(usdt)), _oneAmount(10e6));
    }

    function test_v2Hold_stopsV3() external {
        vm.prank(guardian);
        SolidCashModuleV2Setters(address(v2)).setSafePaused(address(safe), true);

        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.SafeIsPaused.selector);
        module.spend(address(safe), bytes32("d"), _one(address(usdt)), _oneAmount(10e6));

        // A hold on one Safe touches no other.
        _move(mover);
        vm.prank(spender);
        module.spend(address(mover), bytes32("m"), _one(address(usdt)), _oneAmount(10e6));

        vm.prank(guardian);
        SolidCashModuleV2Setters(address(v2)).setSafePaused(address(safe), false);
        vm.prank(spender);
        module.spend(address(safe), bytes32("d"), _one(address(usdt)), _oneAmount(10e6));
    }

    /// @dev The escape hatch survives both v2 switches: a debtor repays, then withdraws.
    function test_exitsStayOpen_underV2Switches() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c"), 1_000e6, _pref(address(soUSD)));

        vm.prank(owner);
        SolidCashModuleV2Setters(address(v2)).pause();
        vm.prank(guardian);
        SolidCashModuleV2Setters(address(v2)).setSafePaused(address(safe), true);

        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), type(uint128).max);
        assertEq(module.debtUsd(address(safe)), 0, "repay blocked by a v2 switch");

        vm.prank(address(safe));
        module.withdrawCollateral(address(soUSD), type(uint256).max);
        assertEq(module.collateralOf(address(safe), address(soUSD)), 0, "withdrawal blocked by a v2 switch");
    }

    // ========================================= REPLAY ACROSS CORES =========================================

    function test_txIdBookedOnV2_refusedOnV3() external {
        vm.prank(spender);
        v2.spend(address(mover), bytes32("dup"), _one(address(usdt)), _oneAmount(10e6));

        _move(mover);

        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.TransactionAlreadyBooked.selector);
        module.spend(address(mover), bytes32("dup"), _one(address(usdt)), _oneAmount(10e6));

        vm.prank(address(mover));
        module.setMode(Mode.Credit);

        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.TransactionAlreadyBooked.selector);
        module.spendCredit(address(mover), bytes32("dup"), 10e6, _pref(address(soUSD)));

        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.TransactionAlreadyBooked.selector);
        module.bookForcedSpend(address(mover), bytes32("dup"), 10e6, _pref(address(soUSD)));

        // A fresh id books normally.
        vm.prank(creditSpender);
        module.bookForcedSpend(address(mover), bytes32("fresh"), 10e6, _pref(address(soUSD)));
        assertEq(module.debtUsd(address(mover)), 10e6, "fresh booking");
    }

    // ========================================= DEREGISTERING FIRST =========================================

    /**
     * @dev The mover spends on v2, deregisters there, then registers on v3 asking for higher caps. v2
     *      keeps its limit record, and v3 treats the Safe exactly as v2 treats a returning one.
     */
    function test_deregisteredFromV2First_keepsItsWindowAndCaps() external {
        vm.prank(spender);
        v2.spend(address(mover), bytes32("d1"), _one(address(usdt)), _oneAmount(6_000e6));

        _deregisterFromV2AndRegisterOnV3(25_000e6, 250_000e6);

        SpendingLimit memory l = module.applicableSpendingLimit(address(mover));
        assertEq(l.spentToday, 6_000e6, "deregistering first reset the daily window");
        assertEq(l.spentThisMonth, 6_000e6, "deregistering first reset the monthly window");
        assertEq(l.dailyLimit, 10_000e6, "deregistering first raised the daily cap");
        assertEq(l.monthlyLimit, 100_000e6, "deregistering first raised the monthly cap");

        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.ExceedsAvailableLimit.selector);
        module.spend(address(mover), bytes32("d2"), _one(address(usdt)), _oneAmount(4_001e6));

        vm.prank(spender);
        module.spend(address(mover), bytes32("d3"), _one(address(usdt)), _oneAmount(4_000e6));
    }

    /// @dev Nothing spent is still a returning Safe on v2, so its caps do not rise either.
    function test_deregisteredFromV2First_nothingSpent_stillKeepsItsCaps() external {
        _deregisterFromV2AndRegisterOnV3(25_000e6, 250_000e6);

        SpendingLimit memory l = module.applicableSpendingLimit(address(mover));
        assertEq(l.dailyLimit, 10_000e6, "daily cap");
        assertEq(l.monthlyLimit, 100_000e6, "monthly cap");
        assertEq(l.spentToday, 0, "spent");
    }

    /// @dev Lower caps than before are taken as asked: the returning-Safe rule only ever lowers.
    function test_deregisteredFromV2First_canLowerItsCaps() external {
        _deregisterFromV2AndRegisterOnV3(5_000e6, 50_000e6);

        SpendingLimit memory l = module.applicableSpendingLimit(address(mover));
        assertEq(l.dailyLimit, 5_000e6, "daily cap");
        assertEq(l.monthlyLimit, 50_000e6, "monthly cap");
    }

    // ========================================= HELPERS =========================================

    function _deregisterFromV2AndRegisterOnV3(uint256 daily, uint256 monthly) internal {
        vm.prank(address(mover));
        v2.deregisterSafe();
        mover.disableModule(address(v2));
        mover.enableModule(address(module));

        vm.prank(address(mover));
        module.registerSafe(daily, monthly, 0);
        assertTrue(module.isRegistered(address(mover)), "registration");
    }
}
