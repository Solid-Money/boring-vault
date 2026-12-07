// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {SolidSpendLensV3} from "src/spend-module/v3/SolidSpendLensV3.sol";
import {ISolidCashModuleV2Predecessor} from "src/spend-module/v3/interfaces/ISolidCashModuleV2Predecessor.sol";
import {UnifiedAvailability} from "src/spend-module/v2/SolidSpendLens.sol";
import {Mode} from "src/spend-module/v2/SolidCashTypes.sol";

import {MockToken} from "../mocks/MockToken.sol";
import {V3Fixture} from "./V3Fixture.sol";
import {V3MigrationFixture} from "./V3MigrationFixture.sol";

/**
 * @notice The four places v3 deliberately differs from v2 because v2's version could be abused, each
 *         pinned on its own so an edit that restores v2's behaviour fails here.
 *
 * @dev What must hold:
 *        - a Safe's payment is a transfer the module executes, never one it infers: a Safe that
 *          reports success and grants nothing settles nothing, and no allowance is left behind;
 *        - the forced-debt figure follows the debt down, and a reversal is counted once;
 *        - a token that cannot be priced shields a position from liquidation only when, at its
 *          ceiling, it could be what keeps the position healthy;
 *        - the lens reads a token passed twice once.
 */
contract HardeningV3Test is V3Fixture {
    // ========================================= SETTLEMENT IS PULLED =========================================

    function test_spend_pullsFromTheSafe_andLeavesNoAllowance() external {
        uint256 safeBefore = usdt.balanceOf(address(safe));
        uint256 treasuryBefore = usdt.balanceOf(treasury);

        vm.prank(spender);
        module.spend(address(safe), bytes32("d"), _pref(address(usdt)), _amount(100e6));

        assertEq(safeBefore - usdt.balanceOf(address(safe)), 100e6, "the Safe did not pay");
        assertEq(usdt.balanceOf(treasury) - treasuryBefore, 100e6, "the treasury was not paid");
        assertEq(usdt.allowance(address(safe), address(module)), 0, "an allowance was left standing");
        assertEq(usdt.balanceOf(address(module)), 0, "the payment stopped in the module");
    }

    /// @dev The Safe says the call succeeded and grants nothing. Nothing is settled on its word.
    function test_spend_refusesASafeThatGrantsNothing() external {
        safe.setExecLiesAboutSuccess(true);

        vm.prank(spender);
        vm.expectRevert(SolidCashStorageV3.SettlementShortfall.selector);
        module.spend(address(safe), bytes32("d"), _pref(address(usdt)), _amount(100e6));
    }

    function test_repayFromSafe_pullsTheDebtAndNoMore() external {
        _borrow(1_000e6);
        uint256 safeBefore = soUSD.balanceOf(address(safe));
        uint256 treasuryBefore = soUSD.balanceOf(treasury);

        // Offers five times what is owed.
        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), 5_000e6);

        assertEq(module.debtUsd(address(safe)), 0, "debt");
        assertEq(safeBefore - soUSD.balanceOf(address(safe)), 1_000e6, "pulled more than the debt");
        assertEq(soUSD.balanceOf(treasury) - treasuryBefore, 1_000e6, "the treasury was not paid");
        assertEq(soUSD.allowance(address(safe), address(module)), 0, "an allowance was left standing");
    }

    function test_repayFromSafe_refusesASafeThatGrantsNothing() external {
        _borrow(1_000e6);
        safe.setExecLiesAboutSuccess(true);

        vm.prank(address(safe));
        vm.expectRevert(SolidCashStorageV3.SettlementShortfall.selector);
        module.repayFromSafe(address(safe), address(soUSD), 1_000e6);

        assertEq(module.debtUsd(address(safe)), 1_000e6, "debt fell without a payment");
    }

    // ========================================= FORCED-DEBT FIGURE =========================================

    /// @dev In v2 only a reversal moved the figure, so repaying a forced spend left it for good.
    function test_forcedDebt_isZeroOnceTheDebtIsRepaid() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("f"), 1_000e6, _pref(address(soUSD)));
        assertEq(module.forcedDebtUsd(address(safe)), 1_000e6, "setup: forced figure");

        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), 1_000e6);

        assertEq(module.debtUsd(address(safe)), 0, "debt");
        assertEq(module.forcedDebtUsd(address(safe)), 0, "a repaid forced spend still reads as owed");
    }

    /// @dev A repayment counts against ordinary debt first; the figure is capped at what is left.
    function test_forcedDebt_isCappedAtWhatIsStillOwed() external {
        _borrow(1_000e6);
        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("f"), 1_000e6, _pref(address(soUSD)));

        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), 500e6);
        assertEq(module.forcedDebtUsd(address(safe)), 1_000e6, "ordinary debt was not repaid first");

        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), 1_000e6);
        assertEq(module.debtUsd(address(safe)), 500e6, "debt");
        assertEq(module.forcedDebtUsd(address(safe)), 500e6, "the figure reads above the debt");
    }

    /// @dev The cap and the reversal's own subtraction must not both take the same dollars off.
    function test_forcedDebt_unwindIsCountedOnce() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("f"), 1_000e6, _pref(address(soUSD)));

        vm.prank(creditSpender);
        module.reverseSpend(address(safe), bytes32("f"), bytes32("r"), 300e6);
        assertEq(module.debtUsd(address(safe)), 700e6, "debt after the reversal");
        assertEq(module.forcedDebtUsd(address(safe)), 700e6, "the reversal was taken off twice");

        vm.prank(creditSpender);
        module.adjustBookedSpend(address(safe), bytes32("f"), 600e6, _pref(address(soUSD)));
        assertEq(module.debtUsd(address(safe)), 300e6, "debt after the adjustment");
        assertEq(module.forcedDebtUsd(address(safe)), 300e6, "the adjustment was taken off twice");
    }

    // ========================================= UNPRICEABLE COLLATERAL =========================================

    /**
     * @dev A dollar of a second token is escrowed beside the real collateral, and its feed goes
     *      down. Under v2's rule that alone made the position unliquidatable, whatever its size.
     */
    function test_liquidation_unpriceableDustDoesNotShieldAPosition() external {
        MockToken dust = _listCollateral("DUST");
        dust.mint(address(safe), 1e6);

        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("dust"), 0.5e6, _pref(address(dust)));
        assertGt(module.collateralOf(address(safe), address(dust)), 0, "setup: the dust is escrowed");

        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("main"), 10_000e6, _pref(address(soUSD)));

        provider.setUsable(address(dust), false);
        _starveAndBookForced(10_000e6);

        assertEq(module.unhealthySince(address(safe)), block.timestamp, "dust kept the grace clock from starting");

        skip(GRACE + 1);
        uint256 debtBefore = module.debtUsd(address(safe));

        vm.prank(liquidationOperator);
        liquidator.liquidate(address(safe), address(soUSD), 1_000e6, address(soUSD));

        assertEq(debtBefore - module.debtUsd(address(safe)), 1_000e6, "dust shielded the position");
    }

    /// @dev The protection itself stands: a holding that could carry the position still blocks.
    function test_liquidation_unpriceableHoldingThatCouldCarryThePosition_stillBlocks() external {
        _borrow(10_000e6);
        _starveAndBookForced(10_000e6);
        skip(GRACE + 1);

        provider.setUsable(address(soUSD), false);

        vm.prank(liquidationOperator);
        vm.expectRevert(SolidCashStorageV3.PositionNotFullyPriced.selector);
        liquidator.liquidate(address(safe), address(soUSD), 1_000e6, address(soUSD));
    }

    /// @dev Nor does its clock start: at its ceiling, the unpriced collateral covers the debt.
    function test_pokeHealth_doesNotStampWhenTheUnpricedHoldingCouldCarryIt() external {
        _borrow(10_000e6);
        provider.setUsable(address(soUSD), false);

        module.pokeHealth(address(safe));

        assertEq(module.unhealthySince(address(safe)), 0, "stamped a position its unpriced collateral could carry");
    }

    // ========================================= LENS =========================================

    function test_lens_readsARepeatedTokenOnce() external {
        SolidSpendLensV3 lens = new SolidSpendLensV3(address(0), address(module));
        _setMode(Mode.Credit);

        address[] memory twice = new address[](2);
        twice[0] = address(soUSD);
        twice[1] = address(soUSD);

        UnifiedAvailability memory once = lens.availableToSpendWith(address(safe), _pref(address(soUSD)));
        UnifiedAvailability memory repeated = lens.availableToSpendWith(address(safe), twice);

        assertGt(once.credit.prospectiveCollateralUsd, 0, "setup: loose soUSD is quotable");
        assertEq(repeated.debit.perToken.length, 1, "the repeat was listed");
        assertEq(
            repeated.credit.prospectiveCollateralUsd,
            once.credit.prospectiveCollateralUsd,
            "a token passed twice was counted twice"
        );
    }

    // ========================================= HELPERS =========================================

    function _borrow(uint256 amountUsd) internal {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c"), amountUsd, _pref(address(soUSD)));
    }

    /// @dev Empties the Safe's loose balance, then books a forced spend nothing can back.
    function _starveAndBookForced(uint256 amountUsd) internal {
        // Read first: a call made while evaluating the arguments would consume the prank.
        uint256 loose = soUSD.balanceOf(address(safe));
        vm.prank(address(safe));
        soUSD.transfer(outsider, loose);

        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("forced"), amountUsd, _pref(address(soUSD)));
        assertLt(module.healthFactor(address(safe)), WAD, "setup: position should be under water");
    }

    function _listCollateral(string memory symbol) internal returns (MockToken token) {
        token = new MockToken(symbol, symbol, 6);
        provider.setPrice(address(token), 1e6);
        vm.prank(owner);
        module.allowToken(address(token), _collateralConfig());
    }

    function _amount(uint256 amount) internal pure returns (uint256[] memory list) {
        list = new uint256[](1);
        list[0] = amount;
    }
}

/**
 * @notice v3's repay paths beside a real v2. They pay the treasury v2 also settles to, and v2 takes
 *         a rise in that balance during one of its own calls as its Safe's payment, so v3 does not
 *         repay while v2 is mid-call. Idle, v2 must not get in the way of an exit.
 */
contract HardeningCrossCoreV3Test is V3MigrationFixture {
    function setUp() public override {
        super.setUp();
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("c"), 3_000e6, _pref(address(soUSD)));
    }

    function test_repayPaths_runBesideAnIdlePredecessor() external {
        soUSD.mint(outsider, 1_000e6);
        vm.startPrank(outsider);
        soUSD.approve(address(module), 1_000e6);
        module.repay(address(safe), address(soUSD), 1_000e6);
        vm.stopPrank();

        vm.prank(address(safe));
        module.repayFromCollateral(address(safe), address(soUSD), 1_000e6);

        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), 1_000e6);

        assertEq(module.debtUsd(address(safe)), 0, "an idle v2 blocked a repayment");
    }

    /// @dev v2's guard answers `ReentrancyGuardReentrantCall` while one of its calls is in flight.
    function test_repayPaths_refuseWhileThePredecessorIsMidCall() external {
        _mockPredecessorAnswer(abi.encodeWithSignature("ReentrancyGuardReentrantCall()"));
        _expectEveryRepayPathBusy();
    }

    /// @dev Anything but the idle answer is refused: the check fails closed.
    function test_repayPaths_refuseAnAnswerTheyDoNotRecognise() external {
        _mockPredecessorAnswer("");
        _expectEveryRepayPathBusy();
    }

    function _mockPredecessorAnswer(bytes memory revertData) internal {
        bytes memory probe = abi.encodeWithSelector(
            ISolidCashModuleV2Predecessor.processCollateralWithdrawal.selector, address(module)
        );
        vm.mockCallRevert(address(v2), probe, revertData);
    }

    function _expectEveryRepayPathBusy() internal {
        soUSD.mint(outsider, 1_000e6);
        vm.startPrank(outsider);
        soUSD.approve(address(module), 1_000e6);
        vm.expectRevert(SolidCashStorageV3.PredecessorBusy.selector);
        module.repay(address(safe), address(soUSD), 1_000e6);
        vm.stopPrank();

        vm.prank(address(safe));
        vm.expectRevert(SolidCashStorageV3.PredecessorBusy.selector);
        module.repayFromCollateral(address(safe), address(soUSD), 1_000e6);

        vm.prank(address(safe));
        vm.expectRevert(SolidCashStorageV3.PredecessorBusy.selector);
        module.repayFromSafe(address(safe), address(soUSD), 1_000e6);

        assertEq(module.debtUsd(address(safe)), 3_000e6, "a refused repayment moved the debt");
    }
}
