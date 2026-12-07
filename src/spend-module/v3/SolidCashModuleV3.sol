// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {UUPSUpgradeable} from "@oz/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import {SpendingLimit} from "../libraries/SpendingLimitLib.sol";
import {SpendingLimitLibV2} from "../v2/libraries/SpendingLimitLibV2.sol";
import {LiquidationInput, SolidCreditMathLib} from "../v2/libraries/SolidCreditMathLib.sol";
import {BookedSpend, LiquidationSizing, Mode, PendingWithdrawal, SafeConfig, TokenConfig} from "../v2/SolidCashTypes.sol";

import {SolidCashStorageV3} from "./SolidCashStorageV3.sol";

/**
 * @title SolidCashModuleV3
 * @notice One Safe module serving every card funding mode, with no cap on how many tokens can be
 *         spendable or used as collateral, behind a UUPS proxy. Replaces `SolidCashModuleV2`
 *         per-user and opt-in; v2 stays live for everyone who has not moved.
 *
 * @dev **What changed from v2, and nothing else did.**
 *
 *        1. **No token cap.** v2 walked its whole allowlist (capped at 24) on every credit spend,
 *           withdrawal, liquidation and authorize read. v3 keeps a per-Safe set of the tokens that
 *           Safe actually has escrowed and walks only that, bounded per Safe by
 *           `maxEscrowedTokens`. The list itself is an unbounded set used for enumeration only.
 *        2. **Upgradeable.** UUPS, upgradeable by the owner alone, and the owner is a 48h
 *           timelock. v2 was sealed, which is exactly why lifting its cap needed a new core and a
 *           user migration; v3 does not repeat that.
 *        3. **Three halves behind one proxy** (see `SolidCashStorageV3`), because the
 *           upgrade machinery and the new state do not fit two contracts under EIP-170.
 *        4. **Migration from v2** at registration: mode, caps and spent-this-window carry over.
 *
 *      Every value path below is v2's, with the same caps, bands, delays, rounding and refund
 *      semantics. Two v2 gates are made stricter because v2 runs beside v3: v2's global pause and
 *      per-Safe holds also stop v3, and a card operation v2 already booked cannot be booked again
 *      here (see `predecessor`). Four things differ from v2 because v2's version could be abused:
 *
 *        - **A Safe's payment is pulled, not observed.** v2 asks the Safe to transfer and takes a
 *          rise in the treasury's balance as proof. Anything else that pays the treasury during
 *          the call satisfies that, so here the module moves the tokens itself (`_collectFromSafe`).
 *        - **No repayment inside a v2 call**, where v2 would count it too (`_requirePredecessorIdle`).
 *        - **Unpriceable dust does not shield a position** from liquidation (`_capacityAtCeiling`).
 *        - **The forced-debt figure falls as the debt is repaid** (`_reduceDebt`), so one old
 *          forced spend is not a permanent grace period.
 *
 *      The security model is v2's:
 *
 *        - **The destination is never a parameter.** `spend` reaches only the immutable
 *          `settlementTreasury`; `spendCredit` reaches only this contract's escrow.
 *        - **Liquidation is Solid-only** (`LIQUIDATOR_ROLE` -> `SolidLiquidatorV3`, which forwards
 *          to the treasury), because `bookForcedSpend` can create debt with no collateral behind it.
 *        - **The backend never acts on user assets**: `repayFromSafe` / `repayFromCollateral` are
 *          not granted to any backend key.
 *
 *      **Upgrade authority.** `_authorizeUpgrade` checks `owner` directly, never the authority, so
 *      no role can ever be granted the power to replace this code. Ownership moves only by the
 *      two-step `transferOwnership` / `acceptOwnership`, also owner-only.
 *
 * @custom:oz-upgrades-unsafe-allow state-variable-immutable external-library-linking delegatecall
 */
contract SolidCashModuleV3 is SolidCashStorageV3, UUPSUpgradeable {
    using Math for uint256;
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;
    using SpendingLimitLibV2 for SpendingLimit;

    /// @notice The configuration half every unknown selector is forwarded to.
    address public immutable setters;

    /**
     * @param _setters `SolidCashModuleV3Setters`, built with the same immutables as this contract
     * @param _settlementTreasury Immutable, and the only possible destination of user value
     * @param _v1Module `SolidCashModule` v1, or zero where none exists
     * @param _predecessor The `SolidCashModuleV2` core this replaces, or zero
     * @custom:oz-upgrades-unsafe-allow constructor
     */
    constructor(address _setters, address _settlementTreasury, address _v1Module, address _predecessor)
        SolidCashStorageV3(_settlementTreasury, _v1Module, _predecessor)
    {
        _requireNextHalf(_setters, SETTERS_ID);
        setters = _setters;
        // The repay paths fail closed on anything but v2's idle answer, so a predecessor that
        // does not give it must be refused here, not discovered at a user's first repayment.
        _requireIdle(_predecessor);
    }

    function _halfId() internal pure override returns (bytes32) {
        return CORE_ID;
    }

    // ========================================= UPGRADE =========================================

    /**
     * @dev **Owner only, never grantable.** The owner is the 48h timelock, so every code change is
     *      public for 48 hours before it can run. Inside that window a debt-free user can always
     *      leave: `disableModule`, and `withdrawCollateral` at zero debt needs no price and no pause.
     *      A user WITH debt must repay first, and repaying needs a usable, in-band price for the
     *      repay token, so for them the window is only as good as the oracle during it.
     *
     *      **The new implementation must be a core of this family** (`cashHalfId() == CORE_ID`).
     *      OpenZeppelin only checks that it is UUPS, and any UUPS contract passes that: pointing the
     *      proxy at, say, the price provider's implementation would leave an `_authorizeUpgrade` no
     *      one can satisfy and an initializer that can never run again, freezing every escrow for
     *      good. The identity also names the storage namespace, so a core built for different
     *      storage is refused too. A half (setters, accounts) answers with its own identity and is
     *      refused; a proxy is refused by OpenZeppelin's `proxiableUUID` check.
     */
    function _authorizeUpgrade(address newImplementation) internal view override {
        _requireOwner();
        // Low-level, so a contract without the getter (or an address without code) fails with the
        // same clear error rather than empty revert data.
        (bool ok, bytes memory ret) =
            newImplementation.staticcall(abi.encodeWithSelector(SolidCashStorageV3.cashHalfId.selector));
        if (!ok || ret.length != 32 || abi.decode(ret, (bytes32)) != CORE_ID) revert ImplementationMismatch();
    }

    // ========================================= DEBIT SPEND =========================================

    /**
     * @notice Sells `amountsUsd` of value from `safe` across `tokens`, to the settlement treasury.
     * @dev Permitted in `Debit` and `Smart`. Replay state and the limit are written before any
     *      external call, so a hostile token hook cannot re-enter into a second debit.
     */
    function spend(address safe, bytes32 txId, address[] calldata tokens, uint256[] calldata amountsUsd)
        external
        requiresAuth
        nonReentrant
        returns (uint256[] memory tokenAmounts)
    {
        SafeConfig storage $ = _requireSpendable(safe);
        _requirePath($, Mode.Debit);

        uint256 length = tokens.length;
        if (length == 0) revert InvalidInput();
        if (length != amountsUsd.length) revert ArrayLengthMismatch();
        if (length > MAX_TOKENS) revert TooManyTokens();
        _requireNoDuplicates(tokens);

        uint256 totalUsd;
        for (uint256 i = 0; i < length; ++i) {
            if (amountsUsd[i] == 0) revert AmountZero();
            totalUsd += amountsUsd[i];
        }

        _bookOperation(safe, txId, totalUsd, false);

        tokenAmounts = new uint256[](length);
        for (uint256 i = 0; i < length; ++i) {
            tokenAmounts[i] = _settleDebitToken(safe, txId, tokens[i], amountsUsd[i]);
        }

        emit Spend(safe, txId, totalUsd);
    }

    /**
     * @dev Moves one token's share of a debit spend. This contract pulls it from the Safe to the
     *      treasury itself (`_collectFromSafe`), so success is never taken from the Safe's return
     *      value, nor from a balance something else can move.
     */
    function _settleDebitToken(address safe, bytes32 txId, address token, uint256 amountUsd)
        private
        returns (uint256 tokenAmount)
    {
        CashStorage storage s = _s();
        TokenConfig storage cfg = s.tokenConfig[token];
        if (!cfg.spendable) revert TokenNotSpendable();
        if (s.tokenPaused[token]) revert TokenIsPaused();

        uint256 price = _settlementPrice(token, cfg);

        // Round up: the treasury is never short of the USD it owes the card network.
        tokenAmount = amountUsd.mulDiv(10 ** cfg.tokenDecimals, price, Math.Rounding.Ceil);
        if (tokenAmount == 0) revert AmountZero();

        _collectFromSafe(safe, token, tokenAmount);

        emit SpendToken(safe, txId, token, amountUsd, tokenAmount, price);
    }

    // ========================================= CREDIT SPEND =========================================

    /**
     * @notice Books `amountUsd` of USD debt against `safe`, locking only the shortfall of collateral
     *         needed to back it.
     * @dev Permitted in `Credit` and `Smart`. Replay state, the limit and the debt are written
     *      before the first collateral pull; a shortfall reverts the whole transaction.
     * @param collateralPreference Tokens to lock from, in order. At most `MAX_TOKENS`
     */
    function spendCredit(address safe, bytes32 txId, uint256 amountUsd, address[] calldata collateralPreference)
        external
        requiresAuth
        nonReentrant
    {
        SafeConfig storage $ = _requireSpendable(safe);
        _requirePath($, Mode.Credit);
        if (amountUsd == 0) revert AmountZero();
        if (collateralPreference.length == 0) revert InvalidInput();
        if (collateralPreference.length > MAX_TOKENS) revert TooManyTokens();
        _requireNoDuplicates(collateralPreference);

        _accrue();
        _bookOperation(safe, txId, amountUsd, true);
        _addDebt($, amountUsd);

        _requireDebtCaps($, safe);
        PriceMemo memory m = _newMemo(safe);
        _lockForShortfall(safe, $, collateralPreference, true, m);

        // The hard bound, at each token's real LTV.
        (uint256 power,,) = _positionValue(safe, m);
        if (_debtOf($) > power) revert ExceedsBorrowingPower();

        _refreshHealthStamp(safe, $, m);
        emit CreditSpend(safe, txId, amountUsd, _s().interestIndex);
    }

    /**
     * @notice Records a spend Wirex processed regardless of our answer (`is_mandatory`).
     * @dev Exempt from the borrowing-power check and from nothing else: both pauses,
     *      `maxForcedSpendUsd`, both debt caps and the rolling window (recorded) all apply. The
     *      module's enabled state is deliberately not re-checked: a mandatory authorization must
     *      stay recordable for a user who has revoked the module.
     */
    function bookForcedSpend(address safe, bytes32 txId, uint256 amountUsd, address[] calldata collateralPreference)
        external
        requiresAuth
        nonReentrant
    {
        CashStorage storage s = _s();
        SafeConfig storage $ = s.safeConfig[safe];
        if (!$.registered) revert NotRegistered();
        _requireNotPaused(safe);
        _requirePath($, Mode.Credit);
        if (amountUsd == 0) revert AmountZero();
        if (amountUsd > s.params.maxForcedSpendUsd) revert ExceedsForcedSpendCap();
        _requireFreshTxId(safe, txId);
        if (collateralPreference.length > MAX_TOKENS) revert TooManyTokens();
        _requireNoDuplicates(collateralPreference);

        _accrue();
        uint72 amount = _toU72(amountUsd);
        s.booked[safe][txId] = BookedSpend(amount, amount, 0, true, true, true);
        _addDebt($, amountUsd);
        $.forcedDebtUsd += amountUsd;
        s.safeLimit[safe].recordSpend(amountUsd);

        _requireDebtCaps($, safe);

        PriceMemo memory m = _newMemo(safe);
        _lockForShortfall(safe, $, collateralPreference, false, m);

        _refreshHealthStamp(safe, $, m);
        emit ForcedSpendBooked(safe, txId, amountUsd, true);
    }

    /**
     * @notice Reconciles a booked spend against the settled amount (tip, FX, partial capture).
     * @dev An increase re-runs the pause, mode, debt-cap and borrowing-power checks a credit
     *      spend runs (not the spending limit or the module-enabled check: it settles a booking that
     *      already passed them); a decrease is a plain debt reduction, never below what has been
     *      reversed, and open in any mode. Bounded against the ORIGINAL authorization so repeated
     *      adjustments cannot ratchet.
     */
    function adjustBookedSpend(
        address safe,
        bytes32 txId,
        uint256 newAmountUsd,
        address[] calldata collateralPreference
    ) external requiresAuth nonReentrant {
        CashStorage storage s = _s();
        SafeConfig storage $ = s.safeConfig[safe];
        BookedSpend memory record = s.booked[safe][txId];
        if (!record.exists) revert TransactionNotBooked();
        if (!record.isCredit) revert WrongMode();

        uint256 from = record.bookedUsd;
        uint256 original = record.originalUsd;
        uint256 ceiling = original + original.mulDiv(s.params.maxAdjustmentBps, MAX_BPS, Math.Rounding.Floor);
        if (newAmountUsd > ceiling || newAmountUsd < record.reversedUsd) revert InvalidInput();

        _accrue();
        s.booked[safe][txId].bookedUsd = _toU72(newAmountUsd);
        PriceMemo memory m = _newMemo(safe);

        if (newAmountUsd > from) {
            // Risk-increasing: honours the guardian's switches and the Safe's mode like the spend
            // paths. A Safe that left credit takes no new credit debt, a capture's top-up included,
            // exactly as `bookForcedSpend` refuses it: the backend collects that delta as a debit.
            _requireNotPaused(safe);
            _requirePath($, Mode.Credit);

            uint256 delta = newAmountUsd - from;
            _addDebt($, delta);
            if (record.isForced) $.forcedDebtUsd += delta;
            _requireDebtCaps($, safe);
            if (collateralPreference.length > MAX_TOKENS) revert TooManyTokens();
            _requireNoDuplicates(collateralPreference);
            _lockForShortfall(safe, $, collateralPreference, true, m);
            (uint256 power,,) = _positionValue(safe, m);
            if (_debtOf($) > power) revert ExceedsBorrowingPower();
        } else if (newAmountUsd < from) {
            // The forced figure follows the debt down inside `_reduceDebt`; see there for why a
            // forced booking's decrease is not subtracted from it directly.
            _reduceDebt($, from - newAmountUsd);
        }

        _refreshHealthStamp(safe, $, m);
        emit BookedSpendAdjusted(safe, txId, from, newAmountUsd);
    }

    /**
     * @notice Undoes part or all of a credit spend: refund, reversal, settle rejection, expiry.
     * @dev Reduces debt and moves no token, bounded by the booking, with a single-use `reversalId`.
     */
    function reverseSpend(address safe, bytes32 txId, bytes32 reversalId, uint256 amountUsd)
        external
        requiresAuth
        nonReentrant
    {
        CashStorage storage s = _s();
        if (amountUsd == 0) revert AmountZero();
        if (s.reversalConsumed[safe][reversalId]) revert ReversalAlreadyConsumed();

        BookedSpend memory record = s.booked[safe][txId];
        if (!record.exists) revert TransactionNotBooked();
        if (!record.isCredit) revert WrongMode();
        if (uint256(record.reversedUsd) + amountUsd > record.bookedUsd) revert ReversalExceedsBooked();

        _accrue();
        s.reversalConsumed[safe][reversalId] = true;
        s.booked[safe][txId].reversedUsd = _toU72(uint256(record.reversedUsd) + amountUsd);

        SafeConfig storage $ = s.safeConfig[safe];
        // The forced figure follows the debt down inside `_reduceDebt`.
        _reduceDebt($, amountUsd);
        _refreshHealthStamp(safe, $, _newMemo(safe));

        emit SpendReversed(safe, txId, reversalId, amountUsd);
    }

    // ========================================= LIQUIDATION =========================================

    /**
     * @notice Re-evaluates a Safe's liquidation grace stamp. Permissionless, moves no value.
     * @dev Without it a position that drifts unhealthy while idle (interest accrues with no action)
     *      could never start its grace clock. It can neither manufacture nor postpone a liquidation.
     */
    function pokeHealth(address safe) external {
        _refreshHealthStamp(safe, _s().safeConfig[safe], _newMemo(safe));
    }

    /**
     * @notice Liquidates an unhealthy position: the caller retires debt and receives collateral plus
     *         a bonus. **`LIQUIDATOR_ROLE` only** (granted to `SolidLiquidatorV3`), atomic.
     * @dev As v2: Solid-only because `bookForcedSpend` can create unbacked debt; the grace period
     *      applies above `graceFloorHf` and always to forced debt; `liquidationsPaused` blocks it.
     *      One rule is narrower than v2's: unpriceable collateral blocks a liquidation only when,
     *      counted at its ceiling, it could make the position healthy (`_requireLiquidatable`).
     *      The escrowed set bounds the position walk, so a liquidation's gas is bounded too.
     */
    function liquidate(address safe, address repayToken, uint256 repayAmountUsd, address collateralToken)
        external
        requiresAuth
        nonReentrant
    {
        if (_s().liquidationsPaused) revert LiquidationsArePaused();

        SafeConfig storage $ = _s().safeConfig[safe];
        _accrue();

        uint256 debt = _debtOf($);
        if (debt == 0) revert NoDebt();

        PriceMemo memory m = _newMemo(safe);
        _requireLiquidatable(safe, $, debt, m);

        LiquidationSizing memory z = _sizeLiquidation(safe, repayToken, collateralToken, repayAmountUsd, debt, m);

        // State first, then value movement.
        _debitCollateral(safe, collateralToken, z.seized);
        _reduceDebt($, z.repaidUsd);

        IERC20(repayToken).safeTransferFrom(msg.sender, settlementTreasury, z.repayTokenAmount);
        IERC20(collateralToken).safeTransfer(msg.sender, z.seized);

        _refreshHealthStamp(safe, $, m);
        emit Liquidated(safe, msg.sender, collateralToken, z.repaidUsd, z.seized);
    }

    /**
     * @dev The eligibility half of `liquidate`. Forced debt never takes the deep-crash shortcut.
     *
     *      A position holding a token with no usable in-band price is refused only while that token
     *      could be what keeps it healthy: it is counted at its ceiling, and the position must be
     *      short even so (`_capacityAtCeiling`). Every later test then runs on that generous figure.
     *      The seizure itself still needs strict in-band prices for both of its tokens.
     */
    function _requireLiquidatable(address safe, SafeConfig storage $, uint256 debt, PriceMemo memory m)
        private
        view
    {
        (, uint256 capacity, bool fullyPriced) = _positionValue(safe, m);
        if (!fullyPriced) {
            capacity = _capacityAtCeiling(safe, m);
            if (capacity >= debt) revert PositionNotFullyPriced();
        }
        if (capacity >= debt) revert NotLiquidatable();

        uint64 stamp = $.unhealthySince;
        if (stamp == 0) revert LiquidationGraceNotElapsed();

        if (block.timestamp >= uint256(stamp) + _s().params.liquidationGracePeriod) return;

        if ($.forcedDebtUsd == 0 && capacity.mulDiv(WAD, debt, Math.Rounding.Floor) < _s().params.graceFloorHf) {
            return;
        }

        revert LiquidationGraceNotElapsed();
    }

    /// @dev Reads and validates every input the arithmetic needs, then hands off to the library.
    function _sizeLiquidation(
        address safe,
        address repayToken,
        address collateralToken,
        uint256 repayAmountUsd,
        uint256 debt,
        PriceMemo memory m
    ) private view returns (LiquidationSizing memory) {
        CashStorage storage s = _s();
        TokenConfig storage cCfg = s.tokenConfig[collateralToken];
        if (cCfg.tokenDecimals == 0) revert TokenNotAllowed();
        TokenConfig storage rCfg = s.tokenConfig[repayToken];
        if (rCfg.tokenDecimals == 0) revert TokenNotAllowed();
        // The collateral leg ignores the pause (a paused token still counts toward capacity); the
        // repay leg refuses a token the guardian has declared suspect.
        if (s.tokenPaused[repayToken]) revert TokenIsPaused();

        return SolidCreditMathLib.sizeLiquidation(
            LiquidationInput({
                debt: debt,
                requestedUsd: repayAmountUsd,
                closeBps: debt <= s.params.minPositionUsd ? MAX_BPS : s.params.closeFactorBps,
                cPrice: _settlementPrice(collateralToken, cCfg, m),
                cUnit: 10 ** cCfg.tokenDecimals,
                bonusNum: uint256(MAX_BPS) + cCfg.liquidationBonusBps,
                available: s.collateralOf[safe][collateralToken],
                rPrice: _settlementPrice(repayToken, rCfg, m),
                rUnit: 10 ** rCfg.tokenDecimals
            })
        );
    }

    // ========================================= COLLATERAL OUT =========================================

    /**
     * @notice Withdraws collateral immediately. Only valid at zero debt.
     * @dev **Requires no price at all** and is never blocked by any pause, and works after the user
     *      has revoked this module: the escape hatch that stops an oracle outage, a pause or a bad
     *      upgrade announcement from trapping a debt-free user's collateral.
     */
    function withdrawCollateral(address token, uint256 amount) external nonReentrant {
        CashStorage storage s = _s();
        SafeConfig storage $ = s.safeConfig[msg.sender];
        _accrue();
        if ($.normalizedDebt != 0) revert HasDebt();
        if (amount == 0) revert AmountZero();

        uint256 available = s.collateralOf[msg.sender][token];
        if (amount > available) amount = available;
        if (amount == 0) revert AmountZero();

        _debitCollateral(msg.sender, token, amount);
        IERC20(token).safeTransfer(msg.sender, amount);

        emit CollateralWithdrawn(msg.sender, token, amount);
    }

    /**
     * @notice Executes a matured withdrawal. Permissionless once ready; pays only the Safe.
     * @dev The LTV bound is re-checked AFTER the release, because debt and prices move in between.
     */
    function processCollateralWithdrawal(address safe) external nonReentrant {
        CashStorage storage s = _s();
        PendingWithdrawal memory req = s.pendingWithdrawal[safe];
        if (req.readyAt == 0) revert NoPendingWithdrawal();
        if (block.timestamp < req.readyAt) revert WithdrawalNotReady();

        _accrue();
        delete s.pendingWithdrawal[safe];

        uint256 available = s.collateralOf[safe][req.token];
        uint256 amount = req.amount > available ? available : req.amount;
        if (amount == 0) revert AmountZero();

        _debitCollateral(safe, req.token, amount);
        IERC20(req.token).safeTransfer(safe, amount);

        SafeConfig storage $ = s.safeConfig[safe];
        PriceMemo memory m = _newMemo(safe);
        uint256 debt = _debtOf($);
        if (debt != 0) {
            (uint256 power,,) = _positionValue(safe, m);
            if (debt > power) revert ExceedsBorrowingPower();
        }

        _refreshHealthStamp(safe, $, m);
        emit CollateralWithdrawn(safe, req.token, amount);
    }

    // ========================================= DISPATCH =========================================

    /**
     * @dev Forwards anything the core does not implement to the setters half, by `delegatecall`,
     *      so it runs with this proxy's storage and the original `msg.sender` / `msg.sig`.
     *
     *      Refuses unless running under the proxy: called on the implementation itself, the halves
     *      would operate on the implementation's own empty storage, which moves nothing but emits
     *      events that ops tooling would read as real changes.
     */
    // solhint-disable-next-line no-complex-fallback
    fallback() external {
        if (address(this) == _self) revert NotDelegated();
        _forward(setters);
    }
}
