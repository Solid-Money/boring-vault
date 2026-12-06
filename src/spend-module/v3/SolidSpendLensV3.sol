// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Mode, Params, TokenConfig} from "../v2/SolidCashTypes.sol";
import {
    CreditAvailability,
    DebitAvailability,
    ISolidCashModuleV2Read,
    TokenAvailability,
    UnifiedAvailability
} from "../v2/SolidSpendLens.sol";

/// @dev The v2 read surface, plus the v3 reads the lens needs.
interface ISolidCashModuleV3Read is ISolidCashModuleV2Read {
    /// @dev The interest index as of now. v2 has the same getter, so either core answers it.
    function currentIndex() external view returns (uint256);
    function escrowedTokensOf(address safe) external view returns (address[] memory);
    function maxEscrowedTokens() external view returns (uint8);
    function predecessor() external view returns (address);
}

/**
 * @title SolidSpendLensV3
 * @notice The authorize path's single read for a chain running both the v2 and the v3 cash cores:
 *         "may this card transaction proceed, for how much, and out of which assets?", in one
 *         `eth_call`, for whichever core operates the Safe.
 *
 * @dev **Same output as `SolidSpendLens`.** `UnifiedAvailability` is the v2 lens' struct, field for
 *      field, so the backend decodes a v3 answer with the decoder it already has. The only new
 *      value is `cohort == COHORT_V3`, which tells the backend to route execution to the v3 core.
 *
 *      **One code path for both cores.** v3 keeps every v2 read with its v2 signature, so the
 *      debit and credit figures are computed by the same functions for either core, parameterised
 *      by which core to ask. The one difference is collateral enumeration: a v3 Safe's escrow is
 *      read from the core's own per-Safe set (`escrowedTokensOf`), so a token the caller did not
 *      think to pass can never be missing from its credit figures; a v2 Safe is read as the v2 lens
 *      reads it, over the tokens passed.
 *
 *      **Routing.** A Safe registered on v3 belongs to v3 until it deregisters there: it is
 *      `COHORT_V3` when v3 can act on it, and `COHORT_V3_INERT` when it cannot (v3 disabled, or a
 *      legacy module re-enabled beside it). It is never routed to v2, even though v2 may still hold
 *      its old registration: its debt, escrow, limits and holds live on v3, and v2's copy is stale,
 *      so serving it there would open a second credit line, a fresh spending window and a way
 *      around a v3 hold. Only a Safe not registered on v3 is read as v2's lens reads it.
 *
 *      **Order matters for a v3 quote.** v3 skips a token it does not already escrow once the Safe
 *      holds `maxEscrowedTokens` distinct escrows, and it opens slots in the order the spend's
 *      `collateralPreference` lists tokens. This lens hands out the free slots in the order of
 *      `tokens`, so for a v3 Safe the caller must pass `tokens` in the order the spend will lock
 *      them; any other order can quote a token execution would then skip.
 *
 *      As with v2's lens, every input comes from the core and the core is authoritative: a drift
 *      here can only cost an unnecessary decline, never an approval the core would refuse.
 */
contract SolidSpendLensV3 {
    using Math for uint256;

    uint8 public constant COHORT_NONE = 0;
    uint8 public constant COHORT_V1 = 1;
    uint8 public constant COHORT_V2 = 2;
    /// @notice v2 with v1 still enabled: v2 is inert and this lens has no v1 to route to.
    uint8 public constant COHORT_BOTH = 3;
    uint8 public constant COHORT_V3 = 4;
    /**
     * @notice Registered on v3, but v3 cannot act: the user disabled it, or re-enabled a legacy
     *         module beside it. Declined until the user fixes it; `moduleEnabled` says which.
     */
    uint8 public constant COHORT_V3_INERT = 5;

    uint256 private constant WAD = 1e18;

    /// @notice The v2 core, or zero on a chain with no v2. Always v3's own `predecessor`.
    ISolidCashModuleV2Read public immutable v2;
    ISolidCashModuleV3Read public immutable v3;

    error InvalidInput();

    constructor(address _v2, address _v3) {
        if (_v3 == address(0)) revert InvalidInput();
        // The lens mirrors v3's own reads of its predecessor (pauses, holds), so it must read the
        // same contract v3 does.
        if (ISolidCashModuleV3Read(_v3).predecessor() != _v2) revert InvalidInput();
        v2 = ISolidCashModuleV2Read(_v2);
        v3 = ISolidCashModuleV3Read(_v3);
    }

    /// @notice The authorize read over each core's whole token list. Prefer `availableToSpendWith`.
    function availableToSpend(address safe) public view returns (UnifiedAvailability memory) {
        address[] memory whole;
        return _availableToSpend(safe, whole, false);
    }

    /**
     * @notice `availableToSpend` restricted to the tokens the caller knows the Safe holds.
     * @dev The authorize path's read. Its cost scales with `tokens`, not with how many tokens either
     *      core lists, which is what keeps it inside Wirex's budget however long v3's list grows.
     *      Only ever narrower than the core's own view, so it can cost a decline, never an approval
     *      the core would refuse. A v3 Safe's escrowed tokens are always included regardless. A
     *      token passed more than once is read once, at its first position.
     *
     *      For a v3 Safe, pass `tokens` in the order the spend will lock them (its
     *      `collateralPreference`): free escrow slots are handed out in this order. See the header.
     */
    function availableToSpendWith(address safe, address[] calldata tokens)
        external
        view
        returns (UnifiedAvailability memory)
    {
        return _availableToSpend(safe, tokens, true);
    }

    /// @notice `availableToSpend` for many Safes, for reconciliation and ops sweeps. Not for authorize.
    function availableToSpendBatch(address[] calldata safes)
        external
        view
        returns (UnifiedAvailability[] memory data)
    {
        data = new UnifiedAvailability[](safes.length);
        for (uint256 i = 0; i < safes.length; ++i) {
            data[i] = availableToSpend(safes[i]);
        }
    }

    /// @notice Which core operates `safe`. See the contract header for the precedence.
    function cohortOf(address safe) public view returns (uint8) {
        if (v3.isRegistered(safe)) {
            return v3.isModuleEnabledOn(safe) && !v3.isLegacyEnabledOn(safe) ? COHORT_V3 : COHORT_V3_INERT;
        }
        if (address(v2) != address(0) && v2.isRegistered(safe) && v2.isModuleEnabledOn(safe)) {
            return v2.isLegacyEnabledOn(safe) ? COHORT_BOTH : COHORT_V2;
        }
        return COHORT_NONE;
    }

    function _availableToSpend(address safe, address[] memory tokens, bool restricted)
        private
        view
        returns (UnifiedAvailability memory data)
    {
        data.cohort = cohortOf(safe);
        data.blockNumber = block.number;
        data.blockTimestamp = block.timestamp;

        if (data.cohort == COHORT_V3_INERT) {
            // Nothing is spendable; say why, so the app can offer the right fix.
            data.registered = true;
            data.moduleEnabled = v3.isModuleEnabledOn(safe);
            return data;
        }

        ISolidCashModuleV2Read core;
        if (data.cohort == COHORT_V3) core = v3;
        else if (data.cohort == COHORT_V2) core = v2;
        else return data;

        // The core's own list is a set. A caller's list is whatever was passed, and both cores
        // refuse a token named twice at execution, so counting one twice here could only quote
        // value a spend would not find.
        tokens = restricted ? _withoutRepeats(tokens) : core.allowedTokens();
        Params memory p = core.getParams();

        data.moduleEnabled = true;
        data.registered = true;
        data.modulePaused = core.isPaused();
        data.safePausedFlag = core.safePaused(safe);
        if (data.cohort == COHORT_V3 && address(v2) != address(0)) {
            // v3 also stops on v2's global pause and per-Safe hold (`_requireNotPaused`).
            data.modulePaused = data.modulePaused || v2.isPaused();
            data.safePausedFlag = data.safePausedFlag || v2.safePaused(safe);
        }
        data.activeMode = core.getMode(safe);
        data.incomingMode = core.getIncomingMode(safe);
        data.incomingModeStartTime = core.incomingModeStartTime(safe);
        data.limit = core.applicableSpendingLimit(safe);
        data.limitsWaived = core.limitsWaived(safe);

        bool paused = data.modulePaused || data.safePausedFlag;
        data.debit = _debit(core, safe, tokens, p, paused, data.limitsWaived);

        if (data.cohort == COHORT_V3) {
            // v3 skips a token it does not already escrow once the Safe holds `maxEscrowedTokens`
            // distinct escrows, so only that many new tokens' loose balances are quotable.
            address[] memory escrowed = v3.escrowedTokensOf(safe);
            uint256 max = v3.maxEscrowedTokens();
            uint256 newSlots = max > escrowed.length ? max - escrowed.length : 0;
            data.credit = _credit(core, safe, escrowed, tokens, p, paused, data.limitsWaived, newSlots);
        } else {
            data.credit = _credit(core, safe, tokens, tokens, p, paused, data.limitsWaived, type(uint256).max);
        }
    }

    /// @dev `tokens` with every repeat of an earlier entry dropped, order kept. Quadratic, over a
    ///      list the authorize path keeps to the handful of tokens one Safe holds.
    function _withoutRepeats(address[] memory tokens) private pure returns (address[] memory unique) {
        unique = new address[](tokens.length);
        uint256 count;
        for (uint256 i = 0; i < tokens.length; ++i) {
            bool seen;
            for (uint256 j = 0; j < count; ++j) {
                if (unique[j] == tokens[i]) {
                    seen = true;
                    break;
                }
            }
            if (!seen) unique[count++] = tokens[i];
        }
        assembly ("memory-safe") {
            mstore(unique, count)
        }
    }

    // ========================================= DEBIT =========================================

    function _debit(
        ISolidCashModuleV2Read core,
        address safe,
        address[] memory tokens,
        Params memory p,
        bool paused,
        bool waived
    ) private view returns (DebitAvailability memory d) {
        // A waived Safe is bounded only by what it holds.
        d.maxPerTxUsd = waived ? type(uint256).max : p.maxPerTxUsd;
        d.limitRemainingUsd = waived ? type(uint256).max : core.maxCanSpendUsd(safe);

        d.perToken = new TokenAvailability[](tokens.length);

        uint256 totalUsd;
        for (uint256 i = 0; i < tokens.length; ++i) {
            TokenConfig memory cfg = core.getTokenConfig(tokens[i]);
            (uint256 price, bool usable, bool inBand) = core.getPriceUsd(tokens[i]);
            uint256 balance = IERC20(tokens[i]).balanceOf(safe);

            // `spend` settles only at an in-band price, so a capped one is not quotable. It is NOT
            // an unusable price, though: `anyPriceUnusable` keeps v2's meaning (a dead feed), so
            // one token trading above its ceiling declines only what it would have funded.
            bool quotable = usable && inBand;
            uint256 valueUsd;
            if (quotable && cfg.spendable && !core.tokenPaused(tokens[i]) && balance != 0) {
                // The haircut is quote-only, so a quote is never more generous than `spend`.
                valueUsd = balance.mulDiv(price, 10 ** cfg.tokenDecimals, Math.Rounding.Floor).mulDiv(
                    10_000 - cfg.haircutBps, 10_000, Math.Rounding.Floor
                );
                totalUsd += valueUsd;
            } else if (!usable && balance != 0) {
                d.anyPriceUnusable = true;
            }

            d.perToken[i] = TokenAvailability(tokens[i], balance, quotable ? price : 0, quotable, valueUsd);
        }

        if (paused) return d;

        if (totalUsd > p.dustFloorUsd) totalUsd -= p.dustFloorUsd;
        else totalUsd = 0;

        d.spendableUsd = totalUsd < d.limitRemainingUsd ? totalUsd : d.limitRemainingUsd;
    }

    // ========================================= CREDIT =========================================

    /**
     * @param escrowed The tokens whose escrowed balances to report: the core's own set on v3, the
     *        passed tokens on v2
     * @param loose The tokens whose LOOSE balances may be locked at the next spend, in the order the
     *        caller would prefer them locked
     * @param newSlots How many tokens not yet escrowed the core would still accept; tokens beyond
     *        that are not quoted, because execution would skip them
     */
    function _credit(
        ISolidCashModuleV2Read core,
        address safe,
        address[] memory escrowed,
        address[] memory loose,
        Params memory p,
        bool paused,
        bool waived,
        uint256 newSlots
    ) private view returns (CreditAvailability memory c) {
        (c.borrowingPowerUsd, c.liquidationCapacityUsd, c.fullyPriced) = core.positionValue(safe);
        c.debtUsd = core.debtUsd(safe);
        c.healthFactorWad = core.healthFactor(safe);
        c.liquidatable = c.healthFactorWad < WAD;
        c.unhealthySince = core.unhealthySince(safe);

        c.perCollateral = new TokenAvailability[](escrowed.length);
        for (uint256 i = 0; i < escrowed.length; ++i) {
            c.perCollateral[i] = _escrowedEntry(core, safe, escrowed[i]);
            c.collateralUsd += c.perCollateral[i].valueUsd;
        }

        for (uint256 i = 0; i < loose.length; ++i) {
            (uint256 gain, bool locks) = _prospective(core, safe, loose[i]);
            if (!locks) continue;
            if (core.collateralOf(safe, loose[i]) == 0) {
                if (newSlots == 0) continue;
                --newSlots;
            }
            c.prospectiveCollateralUsd += gain;
        }

        if (paused) return c;
        c.availableToBorrowUsd = _borrowable(core, safe, c, p, waived);
    }

    function _escrowedEntry(ISolidCashModuleV2Read core, address safe, address token)
        private
        view
        returns (TokenAvailability memory entry)
    {
        TokenConfig memory cfg = core.getTokenConfig(token);
        (uint256 price, bool usable,) = core.getPriceUsd(token);
        uint256 amount = core.collateralOf(safe, token);

        uint256 valueUsd;
        if (usable && amount != 0) valueUsd = amount.mulDiv(price, 10 ** cfg.tokenDecimals, Math.Rounding.Floor);

        entry = TokenAvailability(token, amount, usable ? price : 0, usable, valueUsd);
    }

    /**
     * @dev Power a LOOSE balance would add if locked, at the same buffered ratio `_lockOne` uses,
     *      and whether `_lockOne` would lock it at all. `locks` mirrors `_lockOne`'s own skips (not
     *      collateral, paused, no usable in-band price, nothing loose, or a balance worth no power
     *      at the token's real LTV), so a token takes one of the free escrow slots in `_credit`
     *      exactly when execution would spend one on it. `gain` can be zero while `locks` is true,
     *      because it is quoted at the lower buffered ratio: such a token still takes a slot.
     */
    function _prospective(ISolidCashModuleV2Read core, address safe, address token)
        private
        view
        returns (uint256 gain, bool locks)
    {
        TokenConfig memory cfg = core.getTokenConfig(token);
        if (!cfg.collateral || core.tokenPaused(token)) return (0, false);
        (uint256 price, bool usable, bool inBand) = core.getPriceUsd(token);
        if (!usable || !inBand) return (0, false);

        uint256 balance = IERC20(token).balanceOf(safe);
        if (balance == 0) return (0, false);

        uint256 looseUsd = balance.mulDiv(price, 10 ** cfg.tokenDecimals, Math.Rounding.Floor);
        locks = looseUsd.mulDiv(cfg.ltv, WAD, Math.Rounding.Floor) != 0;
        gain = looseUsd.mulDiv(core.effectiveTargetLtv(token), WAD, Math.Rounding.Floor);
    }

    /**
     * @dev Borrow headroom, clamped by every cap that still binds. A waiver lifts the per-Safe debt
     *      cap and the rolling windows, never the collateral requirement or `maxGlobalDebtUsd`.
     */
    function _borrowable(
        ISolidCashModuleV2Read core,
        address safe,
        CreditAvailability memory c,
        Params memory p,
        bool waived
    ) private view returns (uint256) {
        uint256 power = c.borrowingPowerUsd + c.prospectiveCollateralUsd;
        if (power <= c.debtUsd) return 0;
        uint256 headroom = power - c.debtUsd;

        // The core stores debt normalized UP and reads it back UP, so booking `x` can raise the
        // debt it then checks against each cap by up to `x + ceil(index / WAD)`. The caps' room is
        // quoted net of that, so spending the quoted maximum never trips `ExceedsSafeDebtCap` or
        // `ExceedsGlobalDebtCap`.
        uint256 slack = ISolidCashModuleV3Read(address(core)).currentIndex().ceilDiv(WAD);

        uint256 room;
        if (!waived) {
            if (c.debtUsd + slack >= p.maxDebtPerSafeUsd) return 0;
            room = p.maxDebtPerSafeUsd - c.debtUsd - slack;
            if (headroom > room) headroom = room;
        }

        uint256 total = core.totalDebtUsd();
        if (total + slack >= p.maxGlobalDebtUsd) return 0;
        room = p.maxGlobalDebtUsd - total - slack;
        if (headroom > room) headroom = room;

        if (waived) return headroom;

        room = core.maxCanSpendUsd(safe);
        return headroom < room ? headroom : room;
    }
}
