// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Authority} from "@solmate/auth/Auth.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import {ISafe} from "../interfaces/ISafe.sol";
import {SpendingLimit} from "../libraries/SpendingLimitLib.sol";
import {SolidCashConfigLib} from "../v2/libraries/SolidCashConfigLib.sol";
import {SpendingLimitLibV2} from "../v2/libraries/SpendingLimitLibV2.sol";
import {ISolidPriceProviderV2} from "../v2/interfaces/ISolidPriceProviderV2.sol";
import {
    BookedSpend,
    Mode,
    Params,
    PendingTokenConfig,
    PendingWithdrawal,
    SafeConfig,
    TokenConfig
} from "../v2/SolidCashTypes.sol";

import {SolidCashStorageV3} from "./SolidCashStorageV3.sol";
import {ISolidCashModuleV2Predecessor} from "./interfaces/ISolidCashModuleV2Predecessor.sol";

/**
 * @title SolidCashModuleV3Accounts
 * @notice The Safe-owner half of `SolidCashModuleV3`: registration (with migration from v2), mode
 *         switches, withdrawal requests, spending limits, terms acceptance, and every read. Reached
 *         through the core and setters fallbacks, by `delegatecall`.
 *
 * @dev Every Safe-owner action here identifies the Safe as `msg.sender`, so owner consent is
 *      structural: the Safe's owners signed the user operation that made the call.
 *
 *      Every v2 read keeps its v2 name and signature, so the app and the backend read a v3 Safe with
 *      the ABI they already have. `acceptTerms`, `escrowedTokensOf`, `maxEscrowedTokens`,
 *      `acceptedTerms`, `pendingOwner`, the paginated list read and `cashHalfId` (on every half) are
 *      the only additions.
 *
 * @custom:oz-upgrades-unsafe-allow state-variable-immutable external-library-linking
 */
contract SolidCashModuleV3Accounts is SolidCashStorageV3 {
    using Math for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;
    using SpendingLimitLibV2 for SpendingLimit;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _settlementTreasury, address _v1Module, address _predecessor)
        SolidCashStorageV3(_settlementTreasury, _v1Module, _predecessor)
    {}

    function _halfId() internal pure override returns (bytes32) {
        return ACCOUNTS_ID;
    }

    // ========================================= REGISTRATION =========================================

    /**
     * @notice Opts a Safe into card spending on v3. Must be called **by the Safe itself**.
     * @dev Safe 1.4.1 has no module-setup callback, so onboarding is a batched owner-signed user
     *      operation, and because `msg.sender` is the Safe, consent is structural.
     *
     *      **Migration.** A Safe arriving from `predecessor` (v2) must have disabled it in the same
     *      batch (`_requireNoLegacy`), may not carry v2 debt, an armed v2 withdrawal or a v2 fraud
     *      hold, and on its first v3 registration brings its mode, any armed mode switch, its caps
     *      and its spent-this-window with it. So moving cores is invisible to the user, does not
     *      open a fresh daily window, and does not re-delay a credit mode already waited for. The
     *      arguments are only used when there is nothing to inherit.
     *
     *      A Safe that deregistered from v2 BEFORE moving is treated the way v2 itself treats a
     *      returning Safe: v2 keeps its limit record, so spending in the current windows still
     *      counts here and the caps are the lower of the arguments and its old ones.
     *
     *      A returning v3 Safe keeps what it has already spent here, exactly as in v2.
     */
    function registerSafe(uint256 dailyLimitUsd, uint256 monthlyLimitUsd, int256 timezoneOffset)
        external
        onlyDelegated
    {
        CashStorage storage s = _s();
        SafeConfig storage $ = s.safeConfig[msg.sender];
        if ($.registered) revert AlreadyRegistered();

        // The treasury receives every settlement, so letting it register would let a spend be
        // "settled" by a pull from the treasury to itself, with nothing moving.
        if (msg.sender == settlementTreasury) revert TreasuryCannotRegister();
        if (!ISafe(msg.sender).isModuleEnabled(address(this))) revert ModuleNotEnabled();
        _requireNoLegacy(msg.sender);
        // A core whose org ceilings are still zero is not configured; registering against it would
        // seed (or clamp an inherited) limit to zero.
        if (s.params.maxDailyLimitUsd == 0) revert InvalidInput();

        $.registered = true;
        $.mode = Mode.Debit;

        SpendingLimit storage limit = s.safeLimit[msg.sender];
        bool inherited;
        if (predecessor != address(0)) {
            inherited = _migrateFromPredecessor(msg.sender, $, limit, limit.dailyRenewalTimestamp == 0);
        }

        if (!inherited) {
            if (dailyLimitUsd == 0) dailyLimitUsd = s.params.defaultDailyLimitUsd;
            if (monthlyLimitUsd == 0) monthlyLimitUsd = s.params.defaultMonthlyLimitUsd;
            if (dailyLimitUsd > s.params.maxDailyLimitUsd) revert ExceedsOrgDailyCeiling();
            if (monthlyLimitUsd > s.params.maxMonthlyLimitUsd) revert ExceedsOrgMonthlyCeiling();

            // A returning Safe keeps what it has already spent and cannot raise its cap this way.
            limit.seedForRegistration(dailyLimitUsd, monthlyLimitUsd, timezoneOffset);
        }

        emit SafeRegistered(msg.sender, limit.dailyLimit, limit.monthlyLimit, limit.timezoneOffset);
    }

    /**
     * @dev Refuses a Safe the predecessor still holds an obligation or a hold for, then, on the
     *      Safe's first v3 registration only, copies its mode and limit state across.
     *
     *      **Why every registration checks, but only the first inherits.** The refusals keep a Safe
     *      from owing on, or being frozen on, one core while it spends on another, whenever it
     *      arrives. Inheritance is only for the first arrival: after that v3 has its own record of
     *      what the Safe spent, and a Safe that bounced back to v2 and returned keeps v3's.
     *
     *      **Trust.** The predecessor is the sealed v2 core: its code cannot change, and the state
     *      copied here (mode, armed switch, spending limit) is written there only by the Safe
     *      itself, so no key other than the Safe's own owners can shape what arrives.
     * @return limitInherited Whether the Safe's caps and windows were written from the predecessor
     */
    function _migrateFromPredecessor(
        address safe,
        SafeConfig storage $,
        SpendingLimit storage limit,
        bool firstRegistration
    ) private returns (bool limitInherited) {
        ISolidCashModuleV2Predecessor p = ISolidCashModuleV2Predecessor(predecessor);

        // A fraud or arrears hold on v2 must not be stepped around by moving cores.
        if (p.safePaused(safe)) revert PredecessorSafePaused();
        // A Safe must never owe on two cores at once.
        if (p.debtUsd(safe) != 0) revert PredecessorHasDebt();
        // An armed v2 withdrawal is v2 business the move batch cancels first.
        if (p.getPendingWithdrawal(safe).readyAt != 0) revert PredecessorWithdrawalPending();

        if (!firstRegistration) return false;

        // Only a Safe REGISTERED on the predecessor has mode and caps to carry. The predecessor's
        // limit reader cannot answer this: it rolls an empty record's window forward, so a Safe that
        // was never there still reads back with a non-zero renewal timestamp. Registration is what
        // seeds the record, so `isRegistered` is the marker.
        if (!p.isRegistered(safe)) {
            // Deregistering from v2 keeps v2's limit record, and v2 would treat the Safe as
            // returning. So does v3: the record is staged here, and `registerSafe` then re-seeds it
            // through the returning-Safe path, which keeps the spending and takes the lower caps.
            // Deregistering first is therefore neither a fresh window nor a cap raise.
            //
            // A never-registered Safe's rolled record reads zero caps and zero spending, and must
            // never be staged (it would be seeded with zero caps), so staging needs a cap or some
            // spending. The one record that cannot be told apart, a deregistered Safe with zero
            // caps and nothing spent, registers fresh: it has no window to reset.
            SpendingLimit memory kept = p.applicableSpendingLimit(safe);
            if (kept.dailyLimit != 0 || kept.monthlyLimit != 0 || kept.spentToday != 0 || kept.spentThisMonth != 0) {
                _writeInheritedLimit(limit, kept);
                emit SafeMigrated(safe, predecessor, Mode.Debit, 0, true);
            }
            return false;
        }

        // `getMode` already applies a matured switch; an unmatured one is carried with its clock,
        // so a delay the user is part-way through is neither restarted nor skipped.
        Mode mode = p.getMode(safe);
        $.mode = mode;
        $.incomingMode = mode;
        uint64 armedAt;
        uint64 at = p.incomingModeStartTime(safe);
        if (at > block.timestamp) {
            Mode next = p.getIncomingMode(safe);
            if (next != mode) {
                $.incomingMode = next;
                $.incomingModeStartTime = at;
                armedAt = at;
            }
        }

        _writeInheritedLimit(limit, p.applicableSpendingLimit(safe));
        emit SafeMigrated(safe, predecessor, mode, armedAt, true);
        return true;
    }

    /**
     * @dev Writes a predecessor's limit record, with every matured transition already applied by the
     *      predecessor's own reader, clamped to THIS core's org ceilings. Spent amounts and renewal
     *      timestamps are copied untouched, which is what makes the move neither a reset nor a fresh
     *      window; a pending increase keeps its activation time, so its delay is not restarted.
     */
    function _writeInheritedLimit(SpendingLimit storage limit, SpendingLimit memory l) private {
        Params storage p = _s().params;
        uint256 daily = Math.min(l.dailyLimit, p.maxDailyLimitUsd);
        uint256 monthly = Math.min(l.monthlyLimit, p.maxMonthlyLimitUsd);
        if (daily > monthly) daily = monthly;

        limit.dailyLimit = daily;
        limit.monthlyLimit = monthly;
        limit.spentToday = l.spentToday;
        limit.spentThisMonth = l.spentThisMonth;
        limit.pendingDailyLimit = Math.min(l.pendingDailyLimit, p.maxDailyLimitUsd);
        limit.pendingMonthlyLimit = Math.min(l.pendingMonthlyLimit, p.maxMonthlyLimitUsd);
        limit.dailyRenewalTimestamp = l.dailyRenewalTimestamp;
        limit.monthlyRenewalTimestamp = l.monthlyRenewalTimestamp;
        limit.dailyLimitActivationTime = l.dailyLimitActivationTime;
        limit.monthlyLimitActivationTime = l.monthlyLimitActivationTime;
        limit.timezoneOffset = l.timezoneOffset;
    }

    /**
     * @notice Clears a leaving Safe's state. Must be called by the Safe, at zero debt and zero escrow.
     * @dev Keeps `safeLimit`: the rolling window is what a returning Safe must not be able to wipe.
     */
    function deregisterSafe() external onlyDelegated {
        CashStorage storage s = _s();
        SafeConfig storage $ = s.safeConfig[msg.sender];
        if (!$.registered) revert NotRegistered();
        if ($.normalizedDebt != 0) revert HasDebt();
        if (s.escrowedTokens[msg.sender].length() != 0) revert TokenStillEscrowed();

        delete s.safeConfig[msg.sender];
        delete s.pendingWithdrawal[msg.sender];

        emit SafeDeregistered(msg.sender);
    }

    /**
     * @notice Records that the calling account accepted the terms identified by `termsHash`.
     * @dev Moves nothing and needs no registration: a Safe with no card here accepts the Stocks
     *      terms on its own. Put in the same user operation as the move, the owners' signature covers
     *      the exact terms version, and the latest hash is kept on-chain beside the event.
     */
    function acceptTerms(bytes32 termsHash) external onlyDelegated {
        if (termsHash == bytes32(0)) revert InvalidInput();
        _s().acceptedTerms[msg.sender] = termsHash;
        emit TermsAccepted(msg.sender, termsHash);
    }

    // ========================================= MODE =========================================

    /**
     * @notice Switches the calling Safe's funding mode. Down-rank (de-risking) is immediate; up-rank
     *         waits `modeDelay`. Asking for the stored mode while a switch is armed cancels it.
     */
    function setMode(Mode mode) external onlyDelegated onlyRegisteredSafe {
        SafeConfig storage $ = _s().safeConfig[msg.sender];

        uint64 armedAt = $.incomingModeStartTime;
        if (armedAt != 0 && block.timestamp < armedAt && mode == $.mode) {
            emit ModeSet(msg.sender, $.incomingMode, mode, uint64(block.timestamp));
            $.incomingMode = mode;
            $.incomingModeStartTime = 0;
            return;
        }

        Mode from = _currentMode($);
        if (mode == from) revert InvalidInput();

        // Flush a matured switch so later reads do not depend on the clock.
        if ($.incomingModeStartTime != 0 && block.timestamp >= $.incomingModeStartTime) {
            $.mode = $.incomingMode;
            $.incomingModeStartTime = 0;
        }

        // `uint8(mode)` is the risk rank (`Mode` is declared least-reach first).
        if (uint8(mode) < uint8(from)) {
            $.mode = mode;
            $.incomingMode = mode;
            $.incomingModeStartTime = 0;
            emit ModeSet(msg.sender, from, mode, uint64(block.timestamp));
        } else {
            uint64 effectiveAt = uint64(block.timestamp) + _s().params.modeDelay;
            $.incomingMode = mode;
            $.incomingModeStartTime = effectiveAt;
            emit ModeSet(msg.sender, from, mode, effectiveAt);
        }
    }

    // ========================================= COLLATERAL WITHDRAWAL =========================================

    /**
     * @notice Arms a collateral withdrawal for a Safe that still carries debt. One at a time.
     * @dev The delay only stops a withdrawal racing an in-flight `spendCredit` that counted the same
     *      escrow. `processCollateralWithdrawal` (core) re-checks the LTV after release.
     */
    function requestCollateralWithdrawal(address token, uint256 amount) external onlyDelegated onlyRegisteredSafe {
        CashStorage storage s = _s();
        if (amount == 0) revert AmountZero();
        if (amount > s.collateralOf[msg.sender][token]) revert InvalidInput();
        if (s.pendingWithdrawal[msg.sender].readyAt != 0) revert WithdrawalPending();

        uint64 readyAt = uint64(block.timestamp) + s.params.collateralWithdrawDelay;
        s.pendingWithdrawal[msg.sender] = PendingWithdrawal(token, readyAt, amount);

        emit CollateralWithdrawRequested(msg.sender, token, amount, readyAt);
    }

    /// @notice Disarms an armed withdrawal.
    function cancelCollateralWithdrawal() external onlyDelegated {
        CashStorage storage s = _s();
        if (s.pendingWithdrawal[msg.sender].readyAt == 0) revert NoPendingWithdrawal();
        delete s.pendingWithdrawal[msg.sender];
        emit CollateralWithdrawCancelled(msg.sender);
    }

    // ========================================= SPENDING LIMITS =========================================

    /// @notice Lowers the caller Safe's caps, effective immediately. Cancels any pending increase.
    function decreaseSpendingLimit(uint256 dailyLimitUsd, uint256 monthlyLimitUsd)
        external
        onlyDelegated
        onlyRegisteredSafe
    {
        _s().safeLimit[msg.sender].decrease(dailyLimitUsd, monthlyLimitUsd);
        emit SpendingLimitDecreased(msg.sender, dailyLimitUsd, monthlyLimitUsd);
    }

    /// @notice Requests higher caps, effective after `limitRaiseDelay`.
    function requestSpendingLimitIncrease(uint256 dailyLimitUsd, uint256 monthlyLimitUsd)
        external
        onlyDelegated
        onlyRegisteredSafe
    {
        CashStorage storage s = _s();
        if (dailyLimitUsd > s.params.maxDailyLimitUsd) revert ExceedsOrgDailyCeiling();
        if (monthlyLimitUsd > s.params.maxMonthlyLimitUsd) revert ExceedsOrgMonthlyCeiling();

        uint64 delay = s.params.limitRaiseDelay;
        s.safeLimit[msg.sender].requestIncrease(dailyLimitUsd, monthlyLimitUsd, delay);

        emit SpendingLimitIncreaseRequested(msg.sender, dailyLimitUsd, monthlyLimitUsd, uint64(block.timestamp) + delay);
    }

    /// @notice Disarms a pending limit increase.
    function cancelPendingSpendingLimitIncrease() external onlyDelegated onlyRegisteredSafe {
        _s().safeLimit[msg.sender].cancelPendingIncrease();
        emit SpendingLimitIncreaseCancelled(msg.sender);
    }

    // ========================================= VIEWS: ACCESS =========================================

    function owner() external view onlyDelegated returns (address) {
        return _s().owner;
    }

    function pendingOwner() external view onlyDelegated returns (address) {
        return _s().pendingOwner;
    }

    function authority() external view onlyDelegated returns (Authority) {
        return _s().authority;
    }

    function isAuthorized(address user, bytes4 functionSig) external view onlyDelegated returns (bool) {
        return _isAuthorized(user, functionSig);
    }

    // ========================================= VIEWS: TOKENS =========================================

    function priceProvider() external view onlyDelegated returns (ISolidPriceProviderV2) {
        return _s().priceProvider;
    }

    /// @notice Every listed token. Unbounded; see `allowedTokensPage` for a bounded read.
    function allowedTokens() external view onlyDelegated returns (address[] memory) {
        return _s().allowedTokens.values();
    }

    function allowedTokensLength() external view onlyDelegated returns (uint256) {
        return _s().allowedTokens.length();
    }

    /// @notice Up to `limit` listed tokens starting at `offset`, in set order.
    function allowedTokensPage(uint256 offset, uint256 limit) external view onlyDelegated returns (address[] memory page) {
        EnumerableSet.AddressSet storage set = _s().allowedTokens;
        uint256 length = set.length();
        if (offset >= length) return page;
        // Compared against the remainder so a huge `limit` cannot overflow `offset + limit`.
        uint256 end = limit > length - offset ? length : offset + limit;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; ++i) {
            page[i - offset] = set.at(i);
        }
    }

    function getTokenConfig(address token) external view onlyDelegated returns (TokenConfig memory) {
        return _s().tokenConfig[token];
    }

    function getPendingTokenConfig(address token) external view onlyDelegated returns (PendingTokenConfig memory) {
        return _s().pendingTokenConfig[token];
    }

    function tokenPaused(address token) external view onlyDelegated returns (bool) {
        return _s().tokenPaused[token];
    }

    function repayTender(address token) external view onlyDelegated returns (bool) {
        return _s().repayTender[token];
    }

    function collateralRepayFeeBps(address token) external view onlyDelegated returns (uint16) {
        return _s().collateralRepayFeeBps[token];
    }

    function totalCollateral(address token) external view onlyDelegated returns (uint256) {
        return _s().totalCollateral[token];
    }

    /**
     * @notice The price this module would use for `token`, and whether it is acceptable.
     * @return price Capped at this module's ceiling; zero when unusable
     * @return usable False when the feed is down, stale by this module's bound, or below the floor
     * @return inBand False when capped, in which case every value-moving path refuses
     */
    function getPriceUsd(address token) external view onlyDelegated returns (uint256 price, bool usable, bool inBand) {
        return _price(token, _s().tokenConfig[token]);
    }

    /// @notice The buffered LTV `spendCredit` sizes collateral at, so quotes never exceed execution.
    function effectiveTargetLtv(address token) external view onlyDelegated returns (uint256) {
        CashStorage storage s = _s();
        return uint256(s.tokenConfig[token].ltv).mulDiv(s.params.targetLtvBps, MAX_BPS, Math.Rounding.Floor);
    }

    // ========================================= VIEWS: SAFES =========================================

    function isRegistered(address safe) external view onlyDelegated returns (bool) {
        return _s().safeConfig[safe].registered;
    }

    /// @notice Whether this module is enabled on `safe`; false for an address that cannot answer.
    function isModuleEnabledOn(address safe) external view onlyDelegated returns (bool) {
        return SolidCashConfigLib.tolerantIsModuleEnabled(safe, address(this));
    }

    /**
     * @notice Whether a module that makes v3 inert (v1 or the predecessor) is enabled on `safe`;
     *         false for an address that cannot answer.
     */
    function isLegacyEnabledOn(address safe) external view onlyDelegated returns (bool) {
        return (v1Module != address(0) && SolidCashConfigLib.tolerantIsModuleEnabled(safe, v1Module))
            || (predecessor != address(0) && SolidCashConfigLib.tolerantIsModuleEnabled(safe, predecessor));
    }

    function safePaused(address safe) external view onlyDelegated returns (bool) {
        return _s().safePaused[safe];
    }

    /// @notice The Safe's effective mode, honouring a matured pending switch.
    function getMode(address safe) external view onlyDelegated returns (Mode) {
        return _currentMode(_s().safeConfig[safe]);
    }

    /// @notice The mode an armed switch moves to, or the current mode when none is armed.
    function getIncomingMode(address safe) external view onlyDelegated returns (Mode) {
        SafeConfig storage $ = _s().safeConfig[safe];
        return $.incomingModeStartTime == 0 ? $.mode : $.incomingMode;
    }

    function incomingModeStartTime(address safe) external view onlyDelegated returns (uint64) {
        return _s().safeConfig[safe].incomingModeStartTime;
    }

    function unhealthySince(address safe) external view onlyDelegated returns (uint64) {
        return _s().safeConfig[safe].unhealthySince;
    }

    function forcedDebtUsd(address safe) external view onlyDelegated returns (uint256) {
        return _s().safeConfig[safe].forcedDebtUsd;
    }

    function collateralOf(address safe, address token) external view onlyDelegated returns (uint256) {
        return _s().collateralOf[safe][token];
    }

    /// @notice The tokens `safe` currently has escrowed, i.e. exactly those with a non-zero balance.
    function escrowedTokensOf(address safe) external view onlyDelegated returns (address[] memory) {
        return _s().escrowedTokens[safe].values();
    }

    function booked(address safe, bytes32 txId)
        external
        view
        onlyDelegated
        returns (uint72 originalUsd, uint72 bookedUsd, uint72 reversedUsd, bool isCredit, bool isForced, bool exists)
    {
        BookedSpend memory r = _s().booked[safe][txId];
        return (r.originalUsd, r.bookedUsd, r.reversedUsd, r.isCredit, r.isForced, r.exists);
    }

    function reversalConsumed(address safe, bytes32 reversalId) external view onlyDelegated returns (bool) {
        return _s().reversalConsumed[safe][reversalId];
    }

    function getPendingWithdrawal(address safe) external view onlyDelegated returns (PendingWithdrawal memory) {
        return _s().pendingWithdrawal[safe];
    }

    function acceptedTerms(address account) external view onlyDelegated returns (bytes32) {
        return _s().acceptedTerms[account];
    }

    /**
     * @notice A Safe's position, valued by this module's own rules over its escrowed set.
     * @return powerUsd Borrowing power: eligible collateral, weighted by each token's ltv
     * @return capacityUsd Liquidation capacity: ALL escrowed collateral, weighted by each threshold
     * @return fullyPriced False when any escrowed token cannot be priced
     */
    function positionValue(address safe)
        external
        view
        onlyDelegated
        returns (uint256 powerUsd, uint256 capacityUsd, bool fullyPriced)
    {
        return _positionValue(safe, _newMemo(safe));
    }

    /// @notice WAD health factor; `type(uint256).max` without debt. Reads low when a feed is down.
    function healthFactor(address safe) external view onlyDelegated returns (uint256) {
        (uint256 hf,) = _healthFactor(safe, _s().safeConfig[safe], _newMemo(safe));
        return hf;
    }

    /// @notice Remaining headroom under the Safe's caps and the live org ceilings.
    function maxCanSpendUsd(address safe) external view onlyDelegated returns (uint256) {
        return _maxCanSpendUsd(safe);
    }

    /// @notice The Safe's limit state with all matured transitions applied.
    function applicableSpendingLimit(address safe) external view onlyDelegated returns (SpendingLimit memory) {
        return SpendingLimitLibV2.currentLimit(_s().safeLimit[safe]);
    }

    function limitsWaived(address safe) external view onlyDelegated returns (bool) {
        return _limitsWaived(safe);
    }

    function safeLimitsWaiveAt(address safe) external view onlyDelegated returns (uint64) {
        return _s().safeLimitsWaiveAt[safe];
    }

    // ========================================= VIEWS: BOOK =========================================

    /// @notice The Safe's debt in 6-decimal USD, including accrued interest. Rounds UP.
    function debtUsd(address safe) external view onlyDelegated returns (uint256) {
        return _debtOf(_s().safeConfig[safe]);
    }

    /// @notice Total outstanding debt across every Safe, in 6-decimal USD.
    function totalDebtUsd() external view onlyDelegated returns (uint256) {
        return _totalDebtUsd();
    }

    function currentIndex() external view onlyDelegated returns (uint256) {
        return _currentIndex();
    }

    function interestIndex() external view onlyDelegated returns (uint256) {
        return _s().interestIndex;
    }

    function lastAccrualTimestamp() external view onlyDelegated returns (uint64) {
        return _s().lastAccrualTimestamp;
    }

    function borrowApyPerSecond() external view onlyDelegated returns (uint64) {
        return _s().borrowApyPerSecond;
    }

    function totalNormalizedDebt() external view onlyDelegated returns (uint256) {
        return _s().totalNormalizedDebt;
    }

    // ========================================= VIEWS: CONFIGURATION =========================================

    function getParams() external view onlyDelegated returns (Params memory) {
        return _s().params;
    }

    function isPaused() external view onlyDelegated returns (bool) {
        return _s().isPaused;
    }

    function liquidationsPaused() external view onlyDelegated returns (bool) {
        return _s().liquidationsPaused;
    }

    function limitsWaiveAt() external view onlyDelegated returns (uint64) {
        return _s().limitsWaiveAt;
    }

    function pendingParamChangeDelay() external view onlyDelegated returns (uint64) {
        return _s().pendingParamChangeDelay;
    }

    function paramChangeDelayReadyAt() external view onlyDelegated returns (uint64) {
        return _s().paramChangeDelayReadyAt;
    }

    function maxEscrowedTokens() external view onlyDelegated returns (uint8) {
        return _s().maxEscrowedTokens;
    }
}
