// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {ISafe} from "src/spend-module/interfaces/ISafe.sol";
import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {SolidSpendLensV3} from "src/spend-module/v3/SolidSpendLensV3.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {Mode, TokenConfig} from "src/spend-module/v2/SolidCashTypes.sol";

import {MockToken} from "../mocks/MockToken.sol";
import {V3Fixture} from "./V3Fixture.sol";

/**
 * @notice A Safe that, while executing the module's collateral pull, first tries to commit a token's
 *         matured configuration, and records how that attempt ended. Otherwise a plain Safe.
 */
contract CommitDuringPullSafe {
    mapping(address => bool) public isModuleEnabled;

    ISolidCashModuleV3 public module;
    address public token;
    bool public armed;
    bool public attempted;
    bytes public commitRevertData;

    function enableModule(address m) external {
        isModuleEnabled[m] = true;
        module = ISolidCashModuleV3(m);
    }

    function arm(address t) external {
        token = t;
        armed = true;
    }

    function execTransactionFromModule(address to, uint256 value, bytes calldata data, ISafe.Operation)
        external
        returns (bool ok)
    {
        if (armed) {
            armed = false;
            attempted = true;
            (bool committed, bytes memory ret) =
                address(module).call(abi.encodeCall(ISolidCashModuleV3.commitTokenConfig, (token)));
            if (!committed) commitRevertData = ret;
        }
        (ok,) = to.call{value: value}(data);
    }
}

/**
 * @notice CodeRabbit's review of the v3 core on PR #15 (Dec 1-2 2026), the findings that held up, each
 *         pinned on its own.
 *
 * @dev What must hold:
 *        - a refund of a forced booking that was already repaid does not strip the protection of a
 *          different forced booking that is still outstanding;
 *        - a Safe that left credit takes no new credit debt through an adjustment, and can still
 *          have a booking adjusted down;
 *        - a token's matured configuration cannot be committed from inside a guarded operation;
 *        - a repayment too small to retire anything takes nothing;
 *        - a dust balance never takes an escrow slot, so the next preferred token still locks;
 *        - spending the lens' quoted credit headroom never trips a debt cap on the core's rounding.
 */
contract ReviewFollowUpsV3Test is V3Fixture {
    SolidSpendLensV3 internal lens;

    function setUp() public override {
        super.setUp();
        lens = new SolidSpendLensV3(address(0), address(module));
        _setMode(Mode.Credit);
    }

    // ========================================= FORCED-DEBT FIGURE =========================================

    /**
     * @dev Forced booking A is repaid in full, which zeroes the figure. Forced booking B then opens
     *      beside ordinary debt. A late refund of A must leave B's protection in place: subtracting it
     *      by booking took the figure to zero while B was still owed, which opens the deep-crash
     *      liquidation shortcut against B.
     */
    function test_refundOfARepaidForcedBooking_keepsAnotherForcedBookingProtected() external {
        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("A"), 1_000e6, _pref(address(soUSD)));
        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), 1_000e6);
        assertEq(module.forcedDebtUsd(address(safe)), 0, "setup: A repaid");

        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("ordinary"), 2_000e6, _pref(address(soUSD)));
        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("B"), 1_000e6, _pref(address(soUSD)));
        assertEq(module.forcedDebtUsd(address(safe)), 1_000e6, "setup: B outstanding");

        vm.prank(creditSpender);
        module.reverseSpend(address(safe), bytes32("A"), bytes32("refund-A"), 1_000e6);

        assertEq(module.debtUsd(address(safe)), 2_000e6, "the refund was not credited");
        assertEq(module.forcedDebtUsd(address(safe)), 1_000e6, "a refund of A stripped B's protection");
    }

    /// @dev The same through a downward adjustment of the repaid booking.
    function test_downwardAdjustmentOfARepaidForcedBooking_keepsAnotherProtected() external {
        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("A"), 1_000e6, _pref(address(soUSD)));
        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), 1_000e6);

        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("ordinary"), 2_000e6, _pref(address(soUSD)));
        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("B"), 1_000e6, _pref(address(soUSD)));

        vm.prank(creditSpender);
        module.adjustBookedSpend(address(safe), bytes32("A"), 0, _pref(address(soUSD)));

        assertEq(module.debtUsd(address(safe)), 2_000e6, "the adjustment was not credited");
        assertEq(module.forcedDebtUsd(address(safe)), 1_000e6, "an adjustment of A stripped B's protection");
    }

    // ========================================= MODE ON ADJUSTMENT =========================================

    function test_adjustUp_refusedOnceTheSafeLeftCredit_adjustDownStillWorks() external {
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c"), 1_000e6, _pref(address(soUSD)));

        // Down-rank, so immediate.
        _setMode(Mode.Debit);

        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.WrongMode.selector);
        module.adjustBookedSpend(address(safe), bytes32("c"), 1_100e6, _pref(address(soUSD)));

        vm.prank(creditSpender);
        module.adjustBookedSpend(address(safe), bytes32("c"), 900e6, _pref(address(soUSD)));
        assertEq(module.debtUsd(address(safe)), 900e6, "a decrease was refused after the mode switch");
    }

    /// @dev Smart permits the credit path, so it permits a credit adjustment.
    function test_adjustUp_allowedInSmart() external {
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c"), 1_000e6, _pref(address(soUSD)));
        _setMode(Mode.Smart);

        vm.prank(creditSpender);
        module.adjustBookedSpend(address(safe), bytes32("c"), 1_100e6, _pref(address(soUSD)));
        assertEq(module.debtUsd(address(safe)), 1_100e6, "debt");
    }

    // ========================================= COMMIT UNDER THE GUARD =========================================

    function test_commitTokenConfig_cannotRunInsideAGuardedOperation() external {
        CommitDuringPullSafe reentrant = new CommitDuringPullSafe();
        reentrant.enableModule(address(module));
        soUSD.mint(address(reentrant), 10_000e6);
        vm.startPrank(address(reentrant));
        module.registerSafe(0, 0, 0);
        module.setMode(Mode.Credit);
        vm.stopPrank();

        // A matured, risk-increasing change waiting to be committed.
        TokenConfig memory lower = _sousdConfig();
        lower.ltv = 0.85e18;
        vm.prank(owner);
        module.updateToken(address(soUSD), lower);
        skip(GRACE + 1);
        provider.setPrice(address(soUSD), 1e6);

        reentrant.arm(address(soUSD));
        vm.prank(creditSpender);
        module.spendCredit(address(reentrant), bytes32("c"), 1_000e6, _pref(address(soUSD)));

        assertTrue(reentrant.attempted(), "setup: the pull never called the Safe");
        assertEq(
            bytes4(reentrant.commitRevertData()),
            bytes4(keccak256("ReentrancyGuardReentrantCall()")),
            "a commit ran inside spendCredit"
        );
        assertEq(module.getTokenConfig(address(soUSD)).ltv, _sousdConfig().ltv, "the config changed mid-call");

        // Between transactions it is still permissionless.
        vm.prank(outsider);
        module.commitTokenConfig(address(soUSD));
        assertEq(module.getTokenConfig(address(soUSD)).ltv, 0.85e18, "commit");
    }

    // ========================================= REPAYMENTS THAT RETIRE NOTHING =========================================

    /// @dev Above an index of 1, one USD unit normalizes to zero. The payment must not go through.
    function test_repaymentsTooSmallToRetireAnything_takeNothing() external {
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c"), 1_000e6, _pref(address(soUSD)));

        vm.prank(owner);
        module.setBorrowApyPerSecond(20_000_000_000);
        skip(30 days);
        provider.setPrice(address(soUSD), 1e6);
        module.pokeHealth(address(safe));

        uint256 debt = module.debtUsd(address(safe));
        uint256 escrow = module.collateralOf(address(safe), address(soUSD));
        uint256 loose = soUSD.balanceOf(address(safe));

        vm.prank(address(safe));
        vm.expectRevert(SolidCashStorageV3.AmountZero.selector);
        module.repayFromCollateral(address(safe), address(soUSD), 1);

        vm.prank(address(safe));
        vm.expectRevert(SolidCashStorageV3.AmountZero.selector);
        module.repayFromSafe(address(safe), address(soUSD), 1);

        soUSD.mint(outsider, 1);
        vm.startPrank(outsider);
        soUSD.approve(address(module), 1);
        vm.expectRevert(SolidCashStorageV3.AmountZero.selector);
        module.repay(address(safe), address(soUSD), 1);
        vm.stopPrank();

        assertEq(module.debtUsd(address(safe)), debt, "debt");
        assertEq(module.collateralOf(address(safe), address(soUSD)), escrow, "collateral was taken");
        assertEq(soUSD.balanceOf(address(safe)), loose, "loose balance was taken");
    }

    // ========================================= DUST AND ESCROW SLOTS =========================================

    /**
     * @dev One free slot, preference [dust, real]. The dust token's balance is worth no power, so it
     *      must not be locked: locking it took the last slot, the real token was skipped and the spend
     *      reverted `CollateralShortfall`, while the lens had quoted the real token.
     */
    function test_dustDoesNotTakeTheLastEscrowSlot() external {
        MockToken dust = _listCollateral("DUST");
        MockToken real = _listCollateral("REAL");
        dust.mint(address(safe), 1);
        real.mint(address(safe), 10_000e6);

        vm.prank(owner);
        module.setMaxEscrowedTokens(2);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c1"), 100e6, _pref(address(soUSD)));

        uint256 loose = soUSD.balanceOf(address(safe));
        vm.prank(address(safe));
        soUSD.transfer(outsider, loose);

        address[] memory pref = new address[](2);
        pref[0] = address(dust);
        pref[1] = address(real);

        uint256 quoted = lens.availableToSpendWith(address(safe), pref).credit.availableToBorrowUsd;
        assertGe(quoted, 1_000e6, "setup: the lens quotes the real token");

        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c2"), 1_000e6, pref);

        assertEq(module.collateralOf(address(safe), address(dust)), 0, "dust took an escrow slot");
        assertGt(module.collateralOf(address(safe), address(real)), 0, "the real token was skipped");
    }

    // ========================================= LENS HEADROOM VS THE CAPS =========================================

    /// @dev With the index above 1 and the per-Safe cap binding, the quoted maximum must book.
    function test_quotedHeadroom_booksUnderTheDebtCap() external {
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c1"), 1_000e6, _pref(address(soUSD)));

        vm.prank(owner);
        module.setBorrowApyPerSecond(20_000_000_000);
        skip(200 days);
        provider.setPrice(address(soUSD), 1e6);
        provider.setPrice(address(usdt), 1e6);

        uint256 quoted = lens.availableToSpendWith(address(safe), _pref(address(soUSD))).credit.availableToBorrowUsd;
        uint256 debt = module.debtUsd(address(safe));
        assertLt(quoted, 25_000e6 - debt, "setup: the per-Safe cap should bind");

        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c2"), quoted, _pref(address(soUSD)));
        assertLe(module.debtUsd(address(safe)), 25_000e6, "booked above the cap");
    }

    // ========================================= HELPERS =========================================

    function _listCollateral(string memory symbol) internal returns (MockToken token) {
        token = new MockToken(symbol, symbol, 6);
        provider.setPrice(address(token), 1e6);
        vm.prank(owner);
        module.allowToken(address(token), _collateralConfig());
    }
}
