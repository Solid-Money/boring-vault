// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {SolidSpendLensV3} from "src/spend-module/v3/SolidSpendLensV3.sol";
import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {SolidCashModuleV2Setters} from "src/spend-module/v2/SolidCashModuleV2Setters.sol";
import {UnifiedAvailability} from "src/spend-module/v2/SolidSpendLens.sol";
import {Mode} from "src/spend-module/v2/SolidCashTypes.sol";

import {MockSafe} from "../mocks/MockSafe.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {V3MigrationFixture} from "./V3MigrationFixture.sol";

/**
 * @notice The authorize read on a chain running v2 and v3 side by side.
 *
 * @dev What must hold: every Safe is routed to the core that will actually execute (v3 only when it
 *      is not inert), a v3 Safe's escrow is reported whether or not the caller passed its tokens,
 *      and a quote never counts collateral that `_lockOne` would skip at the per-Safe bound.
 */
contract LensV3Test is V3MigrationFixture {
    SolidSpendLensV3 internal lens;

    function setUp() public override {
        super.setUp();
        lens = new SolidSpendLensV3(address(v2), address(module));
    }

    // ========================================= ROUTING =========================================

    function test_cohort_routesToTheCoreThatExecutes() external {
        assertEq(lens.cohortOf(address(safe)), lens.COHORT_V3(), "v3 Safe");
        assertEq(lens.cohortOf(address(mover)), lens.COHORT_V2(), "v2 Safe");
        assertEq(lens.cohortOf(address(new MockSafe())), lens.COHORT_NONE(), "unregistered Safe");

        _move(mover);
        assertEq(lens.cohortOf(address(mover)), lens.COHORT_V3(), "moved Safe");

        // Re-enabling v2 makes v3 inert. The Safe still belongs to v3 (its state lives there, v2's
        // copy is stale), so it is NOT routed back to v2: it is declined until fixed.
        mover.enableModule(address(v2));
        assertEq(lens.cohortOf(address(mover)), lens.COHORT_V3_INERT(), "inert v3 routed elsewhere");

        // Same for a Safe that disabled v3 and went back to v2 without deregistering here.
        mover.disableModule(address(module));
        assertEq(lens.cohortOf(address(mover)), lens.COHORT_V3_INERT(), "revoked v3 routed to v2");
    }

    /// @dev An inert answer is a decline that says why, so the app can offer the right fix.
    function test_inert_saysWhyAndQuotesNothing() external {
        _move(mover);
        mover.enableModule(address(v2));

        UnifiedAvailability memory a = lens.availableToSpendWith(address(mover), _one(address(usdt)));
        assertEq(a.cohort, lens.COHORT_V3_INERT(), "cohort");
        assertTrue(a.registered, "registered");
        assertTrue(a.moduleEnabled, "v3 still enabled: the fix is disabling v2");
        assertEq(a.debit.spendableUsd, 0, "quoted while inert");

        mover.disableModule(address(module));
        a = lens.availableToSpendWith(address(mover), _one(address(usdt)));
        assertFalse(a.moduleEnabled, "v3 disabled: the fix is re-enabling v3");
    }

    /// @dev v3 stops on v2's switches (`_requireNotPaused`), so its quote must too.
    function test_v3Quote_mirrorsV2Switches() external {
        vm.prank(guardian);
        SolidCashModuleV2Setters(address(v2)).setSafePaused(address(safe), true);
        UnifiedAvailability memory a = lens.availableToSpendWith(address(safe), _one(address(usdt)));
        assertEq(a.cohort, lens.COHORT_V3(), "cohort");
        assertTrue(a.safePausedFlag, "v2 hold not mirrored");
        assertEq(a.debit.spendableUsd, 0, "held Safe quoted");

        vm.prank(guardian);
        SolidCashModuleV2Setters(address(v2)).setSafePaused(address(safe), false);
        vm.prank(owner);
        SolidCashModuleV2Setters(address(v2)).pause();
        a = lens.availableToSpendWith(address(safe), _one(address(usdt)));
        assertTrue(a.modulePaused, "v2 global pause not mirrored");
        assertEq(a.debit.spendableUsd, 0, "paused core quoted");
    }

    /// @dev `spend` settles only in band; a capped price must not be quoted, nor read as a dead feed.
    function test_outOfBandPrice_notQuoted_butNotUnusable() external {
        provider.setPrice(address(usdt), 1.05e6); // above USDT's 1.02 ceiling

        address[] memory both = new address[](2);
        both[0] = address(usdt);
        both[1] = address(soUSD);
        UnifiedAvailability memory a = lens.availableToSpendWith(address(safe), both);

        assertFalse(a.debit.perToken[0].priceUsable, "capped price reported usable");
        assertEq(a.debit.perToken[0].valueUsd, 0, "capped price quoted");
        assertFalse(a.debit.anyPriceUnusable, "a capped price read as a dead feed");
        assertGt(a.debit.perToken[1].valueUsd, 0, "the in-band token stopped quoting");

        // And execution agrees.
        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.PriceOutOfBand.selector);
        module.spend(address(safe), bytes32("oob"), _one(address(usdt)), _oneAmount(10e6));
    }

    function test_constructor_requiresV3sOwnPredecessor() external {
        vm.expectRevert(SolidSpendLensV3.InvalidInput.selector);
        new SolidSpendLensV3(makeAddr("notV2"), address(module));

        vm.expectRevert(SolidSpendLensV3.InvalidInput.selector);
        new SolidSpendLensV3(address(0), address(module));
    }

    function test_unregistered_returnsAnEmptyAnswer() external {
        UnifiedAvailability memory a = lens.availableToSpendWith(address(new MockSafe()), _one(address(usdt)));
        assertEq(a.cohort, lens.COHORT_NONE(), "cohort");
        assertFalse(a.registered, "registered");
        assertEq(a.debit.spendableUsd, 0, "spendable");
    }

    // ========================================= FIGURES =========================================

    function test_v3_debitFigures() external {
        UnifiedAvailability memory a = lens.availableToSpendWith(address(safe), _one(address(usdt)));
        assertEq(a.cohort, lens.COHORT_V3(), "cohort");
        // 100k USDT held, clamped by the 25k daily window.
        assertEq(a.debit.spendableUsd, DAILY, "spendable");
        assertEq(uint8(a.activeMode), uint8(Mode.Debit), "mode");
    }

    /// @dev The escrowed soUSD is reported though the caller only passed USDT.
    function test_v3_reportsEscrowTheCallerDidNotPass() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(soUSD)));

        UnifiedAvailability memory a = lens.availableToSpendWith(address(safe), _one(address(usdt)));
        assertEq(a.credit.perCollateral.length, 1, "escrow entry missing");
        assertEq(a.credit.perCollateral[0].token, address(soUSD), "wrong escrow token");
        assertEq(a.credit.perCollateral[0].amount, module.collateralOf(address(safe), address(soUSD)), "amount");
        assertEq(a.credit.debtUsd, 1_000e6, "debt");
    }

    /// @dev At the per-Safe bound a NEW token's loose balance is not quotable: execution would skip it.
    function test_v3_quoteMirrorsTheEscrowBound() external {
        MockToken x = new MockToken("X", "X", 6);
        provider.setPrice(address(x), 1e6);
        vm.prank(owner);
        module.allowToken(address(x), _collateralConfig());
        x.mint(address(safe), 10_000e6);

        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(soUSD)));

        vm.prank(owner);
        module.setMaxEscrowedTokens(1);
        uint256 atBound = lens.availableToSpendWith(address(safe), _one(address(x))).credit.prospectiveCollateralUsd;
        assertEq(atBound, 0, "skipped token quoted");

        vm.prank(owner);
        module.setMaxEscrowedTokens(2);
        uint256 underBound = lens.availableToSpendWith(address(safe), _one(address(x))).credit.prospectiveCollateralUsd;
        assertGt(underBound, 0, "lockable token not quoted");

        // An already-escrowed token stays quotable at the bound.
        vm.prank(owner);
        module.setMaxEscrowedTokens(1);
        uint256 escrowedLoose =
            lens.availableToSpendWith(address(safe), _one(address(soUSD))).credit.prospectiveCollateralUsd;
        assertGt(escrowedLoose, 0, "escrowed token's loose balance dropped at the bound");
    }

    /// @dev A v2 Safe reads the same as the v2 lens would: through v2's own getters.
    function test_v2_figuresComeFromV2() external {
        UnifiedAvailability memory a = lens.availableToSpendWith(address(mover), _one(address(usdt)));
        assertEq(a.cohort, lens.COHORT_V2(), "cohort");
        assertEq(a.debit.spendableUsd, 10_000e6, "v2 window not applied");
        assertEq(a.limit.dailyLimit, 10_000e6, "v2 limit");
    }
}
