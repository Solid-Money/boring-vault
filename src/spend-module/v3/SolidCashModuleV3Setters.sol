// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Authority} from "@solmate/auth/Auth.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import {SolidCashConfigLib} from "../v2/libraries/SolidCashConfigLib.sol";
import {SolidCreditMathLib} from "../v2/libraries/SolidCreditMathLib.sol";
import {ISolidPriceProviderV2} from "../v2/interfaces/ISolidPriceProviderV2.sol";
import {Params, PendingTokenConfig, SafeConfig, TokenConfig} from "../v2/SolidCashTypes.sol";

import {SolidCashStorageV3} from "./SolidCashStorageV3.sol";

/**
 * @title SolidCashModuleV3Setters
 * @notice The administration half of `SolidCashModuleV3`: initialization, ownership, the guardian's
 *         switches, every owner configuration, the repay paths and the limit waivers. Reached only
 *         through the core's fallback, by `delegatecall`, so it runs on the proxy's storage with the
 *         original `msg.sender`.
 *
 * @dev Everything here is v2's `SolidCashModuleV2Setters` with the same semantics, except:
 *        - `allowToken` / `disallowToken` maintain an unbounded set instead of a 24-slot array;
 *        - `writeOffBadDebt` checks the Safe's escrowed set instead of walking the whole list;
 *        - ownership is two-step, and `transferOwnership` / `setAuthority` stay owner-only;
 *        - `initialize` and `setMaxEscrowedTokens` are new.
 *
 *      Selectors it does not implement are forwarded on to `SolidCashModuleV3Accounts`.
 *
 * @custom:oz-upgrades-unsafe-allow state-variable-immutable external-library-linking delegatecall
 */
contract SolidCashModuleV3Setters is SolidCashStorageV3 {
    using Math for uint256;
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    /// @notice The Safe-actions-and-views half every unknown selector is forwarded to.
    address public immutable accounts;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _accounts, address _settlementTreasury, address _v1Module, address _predecessor)
        SolidCashStorageV3(_settlementTreasury, _v1Module, _predecessor)
    {
        _requireNextHalf(_accounts, ACCOUNTS_ID);
        accounts = _accounts;
    }

    function _halfId() internal pure override returns (bytes32) {
        return SETTERS_ID;
    }

    // ========================================= INITIALIZATION =========================================

    /**
     * @notice One-time setup of a fresh proxy. Called by `ERC1967Proxy`'s constructor, atomically
     *         with deployment, so there is no window in which someone else could initialise it.
     * @dev Leaves `Params` zeroed, which makes every spend fail (`maxPerTxUsd == 0`) until the
     *      owner configures them: a half-configured core declines rather than lends.
     * @param owner_ Owner: the 48h timelock from the first block. The deploy script configures
     *        through a temporary role on the authority instead, so ownership never sits with an EOA
     * @param authority_ The `RolesAuthority` granting spender, guardian and liquidator roles
     * @param priceProvider_ The `SolidPriceProviderV2` proxy
     */
    function initialize(address owner_, address authority_, address priceProvider_)
        external
        onlyDelegated
        initializer
    {
        if (owner_ == address(0) || authority_ == address(0) || priceProvider_ == address(0)) revert InvalidInput();
        __ReentrancyGuard_init();

        CashStorage storage s = _s();
        s.owner = owner_;
        s.authority = Authority(authority_);
        s.priceProvider = ISolidPriceProviderV2(priceProvider_);
        // Both must be non-zero before any debt can exist; a zero timestamp would make the first
        // accrual compound from the epoch.
        s.interestIndex = WAD;
        s.lastAccrualTimestamp = uint64(block.timestamp);
        s.maxEscrowedTokens = DEFAULT_MAX_ESCROWED_TOKENS;

        emit OwnershipTransferred(address(0), owner_);
        emit AuthorityUpdated(owner_, Authority(authority_));
        emit PriceProviderSet(priceProvider_);
        emit MaxEscrowedTokensSet(DEFAULT_MAX_ESCROWED_TOKENS);
    }

    // ========================================= OWNERSHIP =========================================

    /**
     * @notice Starts handing the module to a new owner. **Owner only, never grantable.**
     * @dev The owner is the one address that can upgrade this contract, so it must not be reachable
     *      through the authority, and a mistyped address must not be final: the transfer completes
     *      only when `newOwner` calls `acceptOwnership`. Passing zero cancels a pending transfer.
     */
    function transferOwnership(address newOwner) external onlyDelegated {
        _requireOwner();
        _s().pendingOwner = newOwner;
        emit OwnershipTransferStarted(msg.sender, newOwner);
    }

    /// @notice Completes a transfer started by `transferOwnership`. Callable only by the new owner.
    function acceptOwnership() external onlyDelegated {
        CashStorage storage s = _s();
        address newOwner = s.pendingOwner;
        if (msg.sender != newOwner || newOwner == address(0)) revert Unauthorized();
        address previousOwner = s.owner;
        s.owner = newOwner;
        s.pendingOwner = address(0);
        emit OwnershipTransferred(previousOwner, newOwner);
    }

    /**
     * @notice Replaces the authority contract. **Owner only, never grantable.**
     * @dev solmate lets the current authority authorise its own replacement, so a role granted this
     *      selector could install an authority that grants itself everything. Every capability here
     *      is downstream of which authority answers `canCall`, so that belongs to the owner alone.
     */
    function setAuthority(Authority newAuthority) external onlyDelegated {
        _requireOwner();
        _s().authority = newAuthority;
        emit AuthorityUpdated(msg.sender, newAuthority);
    }

    // ========================================= GUARDIAN =========================================

    /// @notice Halts both spend paths. Exits, repays and liquidation stay open.
    function pause() external onlyDelegated requiresAuth {
        _s().isPaused = true;
        emit PausedSet(true);
    }

    function unpause() external onlyDelegated requiresAuth {
        _s().isPaused = false;
        emit PausedSet(false);
    }

    /// @notice Halts or resumes spending for one Safe. Exits and repays stay open.
    function setSafePaused(address safe, bool paused) external onlyDelegated requiresAuth {
        _s().safePaused[safe] = paused;
        emit SafePausedSet(safe, paused);
    }

    /// @notice Halts or resumes one token, immediately. Capacity-preserving by design.
    function setTokenPaused(address token, bool paused) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (s.tokenConfig[token].tokenDecimals == 0) revert TokenNotAllowed();
        s.tokenPaused[token] = paused;
        emit TokenPausedSet(token, paused);
    }

    /// @notice Halts or resumes seizures. Repay, deleverage and withdrawal stay open.
    function setLiquidationsPaused(bool paused) external onlyDelegated requiresAuth {
        _s().liquidationsPaused = paused;
        emit LiquidationsPausedSet(paused);
    }

    /// @notice Allows or refuses a token as INCOMING payment against debt.
    function setRepayTender(address token, bool allowed) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (s.tokenConfig[token].tokenDecimals == 0) revert TokenNotAllowed();
        s.repayTender[token] = allowed;
        emit RepayTenderSet(token, allowed);
    }

    /// @notice Sets the fee `repayFromCollateral` charges for one token. Held strictly below the bonus.
    function setCollateralRepayFee(address token, uint16 feeBps) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        TokenConfig storage cfg = s.tokenConfig[token];
        if (cfg.tokenDecimals == 0) revert TokenNotAllowed();
        if (feeBps != 0 && feeBps >= cfg.liquidationBonusBps) revert InvalidInput();
        s.collateralRepayFeeBps[token] = feeBps;
        emit CollateralRepayFeeSet(token, feeBps);
    }

    // ========================================= OWNER CONFIGURATION =========================================

    /**
     * @notice Allowlists a token, with its full risk parameter set. **No cap on how many.**
     * @dev The list is an enumeration set that no value path walks, so its length costs nothing at
     *      spend time. `tokenDecimals` is read from the token, and the price band is mandatory.
     *
     *      **The token must not rebase** (escrow is attributed in `collateralOf`, and
     *      `rescueUnaccounted` sweeps `balance - totalCollateral`), and must not take a fee or call
     *      back on transfer. Neither is detectable on-chain, so both are preconditions of listing.
     */
    function allowToken(address token, TokenConfig calldata config) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (token == address(0)) revert InvalidInput();
        if (s.tokenConfig[token].tokenDecimals != 0) revert TokenAlreadyAllowed();

        uint8 decimals = IERC20Metadata(token).decimals();
        if (decimals == 0 || decimals > 36) revert TokenDecimalsMismatch();
        if (config.tokenDecimals != decimals) revert TokenDecimalsMismatch();
        SolidCashConfigLib.validateTokenConfig(config);

        s.tokenConfig[token] = config;
        s.allowedTokens.add(token);

        emit TokenAllowed(token, config);
    }

    /**
     * @notice Updates a token's risk parameters: risk-reducing changes at once, risk-increasing ones
     *         after `paramChangeDelay`, exactly as v2.
     */
    function updateToken(address token, TokenConfig calldata config) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        TokenConfig memory current = s.tokenConfig[token];
        if (current.tokenDecimals == 0) revert TokenNotAllowed();
        if (config.tokenDecimals != current.tokenDecimals) revert TokenDecimalsMismatch();
        SolidCashConfigLib.validateTokenConfig(config);

        if (SolidCashConfigLib.isRiskIncreasing(current, config)) {
            uint64 activationTime = uint64(block.timestamp) + s.params.paramChangeDelay;
            s.pendingTokenConfig[token] = PendingTokenConfig(activationTime, config);
            emit TokenConfigScheduled(token, config, activationTime);
        } else {
            s.tokenConfig[token] = config;
            delete s.pendingTokenConfig[token];
            emit TokenConfigApplied(token, config);
        }
    }

    /**
     * @notice Applies a matured risk-increasing change. Permissionless once ready.
     * @dev Under the shared guard, so it cannot run from inside a guarded operation (a Safe's own
     *      code during a collateral pull, say), where that operation has already memoized prices
     *      read under the old band and would finish its checks against a mix of old and new.
     */
    function commitTokenConfig(address token) external onlyDelegated nonReentrant {
        CashStorage storage s = _s();
        PendingTokenConfig memory pending = s.pendingTokenConfig[token];
        if (pending.activationTime == 0) revert NoPendingConfig();
        if (block.timestamp < pending.activationTime) revert ConfigNotReady();
        if (s.tokenConfig[token].tokenDecimals != pending.cfg.tokenDecimals) revert TokenDecimalsMismatch();

        s.tokenConfig[token] = pending.cfg;
        delete s.pendingTokenConfig[token];

        emit TokenConfigApplied(token, pending.cfg);
    }

    /// @notice Cancels a scheduled risk-increasing change.
    function cancelTokenConfig(address token) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (s.pendingTokenConfig[token].activationTime == 0) revert NoPendingConfig();
        delete s.pendingTokenConfig[token];
        emit TokenConfigCancelled(token);
    }

    /**
     * @notice Removes a token from the list entirely. Blocked while any Safe still has it escrowed,
     *         because deleting the config would erase what liquidation capacity is computed from.
     * @dev With no cap there is no slot pressure, so the routine way to retire collateral is
     *      `updateToken` with `collateral: false` (delayed), which stops new pledging and leaves
     *      existing escrow valued. This is only for full removal once nothing is escrowed.
     */
    function disallowToken(address token) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (s.tokenConfig[token].tokenDecimals == 0) revert TokenNotAllowed();
        if (s.totalCollateral[token] != 0) revert TokenStillEscrowed();

        delete s.tokenConfig[token];
        delete s.pendingTokenConfig[token];
        // A re-allowlisted token starts from a clean slate: no stale pause, tender bit or fee.
        delete s.tokenPaused[token];
        delete s.repayTender[token];
        delete s.collateralRepayFeeBps[token];
        s.allowedTokens.remove(token);

        emit TokenDisallowed(token);
    }

    /// @notice Replaces the price provider. Every price it returns is still band-checked here.
    function setPriceProvider(address _priceProvider) external onlyDelegated requiresAuth {
        if (_priceProvider == address(0)) revert InvalidInput();
        _s().priceProvider = ISolidPriceProviderV2(_priceProvider);
        emit PriceProviderSet(_priceProvider);
    }

    /// @notice Sets the borrow rate. Accrues first, so a new rate never reprices elapsed time.
    function setBorrowApyPerSecond(uint64 apyPerSecond) external onlyDelegated requiresAuth {
        if (apyPerSecond > MAX_BORROW_APY_PER_SECOND) revert InvalidInput();
        _accrue();
        CashStorage storage s = _s();
        emit BorrowApySet(s.borrowApyPerSecond, apyPerSecond);
        s.borrowApyPerSecond = apyPerSecond;
    }

    /// @notice Sets every org-wide cap, delay and sizing parameter.
    function setParams(Params calldata p) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        SolidCashConfigLib.validateParams(p, s.params.paramChangeDelay);
        s.params = p;
        emit ParamsSet(p);
    }

    /**
     * @notice Sets how many distinct tokens one Safe may hold in escrow at once.
     * @dev The per-Safe bound that keeps every position walk (and so every liquidation) inside a
     *      block, hard-capped at `MAX_ESCROWED_TOKENS_CEILING`. Lowering it never drops anything
     *      already escrowed: a Safe above the new bound keeps its escrows and only stops adding new
     *      ones, so it can apply immediately in either direction.
     */
    function setMaxEscrowedTokens(uint8 maxEscrowedTokens_) external onlyDelegated requiresAuth {
        if (maxEscrowedTokens_ == 0 || maxEscrowedTokens_ > MAX_ESCROWED_TOKENS_CEILING) revert InvalidInput();
        _s().maxEscrowedTokens = maxEscrowedTokens_;
        emit MaxEscrowedTokensSet(maxEscrowedTokens_);
    }

    /// @notice Arms a reduction of `paramChangeDelay`, effective after the CURRENT `paramChangeDelay`.
    function requestParamChangeDelayReduction(uint64 newDelay) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (newDelay >= s.params.paramChangeDelay) revert InvalidInput();
        if (newDelay < s.params.liquidationGracePeriod) revert InvalidInput();
        uint64 activationTime = uint64(block.timestamp) + s.params.paramChangeDelay;
        s.pendingParamChangeDelay = newDelay;
        s.paramChangeDelayReadyAt = activationTime;
        emit ParamChangeDelayReductionRequested(newDelay, activationTime);
    }

    /// @notice Applies a matured reduction. Permissionless once ready.
    function commitParamChangeDelayReduction() external onlyDelegated {
        CashStorage storage s = _s();
        uint64 readyAt = s.paramChangeDelayReadyAt;
        if (readyAt == 0) revert NoPendingConfig();
        if (block.timestamp < readyAt) revert ConfigNotReady();

        uint64 newDelay = s.pendingParamChangeDelay;
        if (newDelay < s.params.liquidationGracePeriod) revert InvalidInput();

        s.params.paramChangeDelay = newDelay;
        s.pendingParamChangeDelay = 0;
        s.paramChangeDelayReadyAt = 0;

        emit ParamChangeDelaySet(newDelay);
    }

    /// @notice Disarms a pending reduction. Immediate.
    function cancelParamChangeDelayReduction() external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (s.paramChangeDelayReadyAt == 0) revert NoPendingConfig();
        s.pendingParamChangeDelay = 0;
        s.paramChangeDelayReadyAt = 0;
        emit ParamChangeDelayReductionCancelled();
    }

    /**
     * @notice Sweeps tokens held here that belong to no Safe, to the treasury. Bounded by
     *         `balance - totalCollateral`, so it provably cannot move a user's escrow.
     */
    function rescueUnaccounted(address token) external onlyDelegated requiresAuth nonReentrant {
        uint256 accounted = _s().totalCollateral[token];
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance <= accounted) revert AmountZero();

        uint256 surplus = balance - accounted;
        IERC20(token).safeTransfer(settlementTreasury, surplus);

        emit UnaccountedRescued(token, surplus);
    }

    // ========================================= REPAY =========================================

    /**
     * @notice Repays a Safe's debt from the caller's own tokens. Permissionless, never paused, and
     *         only the amount actually needed is pulled.
     * @dev All three repay paths pay the treasury v2 also settles to, so none of them runs inside
     *      a v2 call (`_requirePredecessorIdle`): v2 would take the payment for its own.
     */
    function repay(address safe, address token, uint256 amount) external onlyDelegated nonReentrant {
        if (amount == 0) revert AmountZero();
        _requirePredecessorIdle();
        SafeConfig storage $ = _s().safeConfig[safe];

        _accrue();
        PriceMemo memory m = _newMemo(safe);
        (uint256 amountUsd, uint256 tokenAmount) = _sizeRepay($, token, amount, m);

        _reduceDebtOrRevert($, amountUsd);
        IERC20(token).safeTransferFrom(msg.sender, settlementTreasury, tokenAmount);

        _refreshHealthStamp(safe, $, m);
        emit Repaid(safe, token, tokenAmount, amountUsd, msg.sender);
    }

    /**
     * @notice Repays a Safe's debt from that Safe's own loose balance.
     * @dev Callable by the Safe, or by a role holder; **no backend key is granted it**, so in
     *      practice only the Safe calls it. Capped at the debt, and the tokens are pulled by this
     *      contract (`_collectFromSafe`): the debt falls only if the Safe's own tokens moved.
     */
    function repayFromSafe(address safe, address token, uint256 amount) external onlyDelegated nonReentrant {
        _requireSafeOrCreditSpender(safe);
        if (amount == 0) revert AmountZero();
        _requirePredecessorIdle();
        SafeConfig storage $ = _s().safeConfig[safe];

        _accrue();

        uint256 loose = IERC20(token).balanceOf(safe);
        if (amount > loose) amount = loose;
        PriceMemo memory m = _newMemo(safe);
        (uint256 amountUsd, uint256 tokenAmount) = _sizeRepay($, token, amount, m);

        _reduceDebtOrRevert($, amountUsd);
        _collectFromSafe(safe, token, tokenAmount);

        _refreshHealthStamp(safe, $, m);
        emit Repaid(safe, token, tokenAmount, amountUsd, safe);
    }

    /**
     * @notice Repays a Safe's debt out of its own escrowed collateral. The user's deleverage button.
     * @dev No backend key is granted it, so there is no auto-deleverage. Spent at par plus the
     *      token's fee (always below the liquidation bonus); the post-op health check is a bug net.
     */
    function repayFromCollateral(address safe, address token, uint256 amountUsd) external onlyDelegated nonReentrant {
        _requireSafeOrCreditSpender(safe);
        _requirePredecessorIdle();
        SafeConfig storage $ = _s().safeConfig[safe];

        _accrue();
        uint256 debt = _debtOf($);
        if (debt == 0) revert NoDebt();
        if (amountUsd > debt) amountUsd = debt;
        if (amountUsd == 0) revert AmountZero();

        uint256 tokenAmount;
        uint256 feeAmount;
        PriceMemo memory m = _newMemo(safe);
        (tokenAmount, feeAmount, amountUsd) = _sizeCollateralRepay(safe, token, amountUsd, m);

        (uint256 hfBefore,) = _healthFactor(safe, $, m);

        _debitCollateral(safe, token, tokenAmount);
        _reduceDebtOrRevert($, amountUsd);
        IERC20(token).safeTransfer(settlementTreasury, tokenAmount);

        (uint256 hfAfter,) = _healthFactor(safe, $, m);
        if (hfBefore >= WAD && hfAfter < hfBefore) revert HealthWorsened();

        _refreshHealthStamp(safe, $, m);
        emit RepaidFromCollateral(safe, token, tokenAmount, amountUsd);
        if (feeAmount != 0) emit CollateralRepayFeeCharged(safe, token, feeAmount);
    }

    /**
     * @dev `_reduceDebt` for the repay paths, which take value from the payer: refuses a payment
     *      too small to retire one normalized unit. Below `interestIndex / WAD` USD units the debt
     *      rounds to no change at all, and the tokens would still have been taken.
     */
    function _reduceDebtOrRevert(SafeConfig storage $, uint256 amountUsd) private {
        uint256 before = $.normalizedDebt;
        _reduceDebt($, amountUsd);
        if ($.normalizedDebt == before) revert AmountZero();
    }

    /// @dev `repayFromCollateral`'s sizing, split out only to keep that function under the stack limit.
    function _sizeCollateralRepay(address safe, address token, uint256 amountUsd, PriceMemo memory m)
        private
        view
        returns (uint256 tokenAmount, uint256 feeAmount, uint256 creditedUsd)
    {
        uint256 price;
        uint256 unit;
        uint256 available;
        uint256 feeBps;
        {
            CashStorage storage s = _s();
            TokenConfig storage cfg = s.tokenConfig[token];
            if (cfg.tokenDecimals == 0) revert TokenNotAllowed();

            // Re-capped at the bonus here: lowering the bonus applies at once and must not leave the fee above it.
            feeBps = Math.min(s.collateralRepayFeeBps[token], cfg.liquidationBonusBps);
            price = _settlementPrice(token, cfg, m);
            unit = 10 ** cfg.tokenDecimals;
            available = s.collateralOf[safe][token];
        }

        return SolidCreditMathLib.sizeCollateralRepay(amountUsd, price, unit, available, feeBps);
    }

    /// @dev Shared repay sizing: tender only, unpaused only, valued DOWN and clamped to the debt.
    function _sizeRepay(SafeConfig storage $, address token, uint256 amount, PriceMemo memory m)
        private
        view
        returns (uint256 amountUsd, uint256 tokenAmount)
    {
        if (amount == 0) revert AmountZero();

        CashStorage storage s = _s();
        TokenConfig storage cfg = s.tokenConfig[token];
        if (cfg.tokenDecimals == 0) revert TokenNotAllowed();
        if (s.tokenPaused[token]) revert TokenIsPaused();
        if (!s.repayTender[token]) revert TokenNotTender();

        uint256 debt = _debtOf($);
        if (debt == 0) revert NoDebt();

        return SolidCreditMathLib.sizeRepay(amount, _settlementPrice(token, cfg, m), 10 ** cfg.tokenDecimals, debt);
    }

    // ========================================= LIMIT WAIVER =========================================

    /// @notice Requests the org-wide spending-limit waiver, effective after `paramChangeDelay`.
    function requestWaiveLimits() external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        uint64 activationTime = uint64(block.timestamp) + s.params.paramChangeDelay;
        s.limitsWaiveAt = activationTime;
        emit LimitsWaiveRequested(activationTime);
    }

    /// @notice Restores the org-wide limits, immediately. Also disarms a pending waiver.
    function restoreLimits() external onlyDelegated requiresAuth {
        _s().limitsWaiveAt = 0;
        emit LimitsRestored();
    }

    /// @notice Requests a waiver for one Safe, effective after `limitWaiveDelay`.
    function requestWaiveSafeLimits(address safe) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        if (!s.safeConfig[safe].registered) revert NotRegistered();
        uint64 activationTime = uint64(block.timestamp) + s.params.limitWaiveDelay;
        s.safeLimitsWaiveAt[safe] = activationTime;
        emit SafeLimitsWaiveRequested(safe, activationTime);
    }

    /// @notice Restores one Safe's limits, immediately. Also disarms a pending waiver.
    function restoreSafeLimits(address safe) external onlyDelegated requiresAuth {
        _s().safeLimitsWaiveAt[safe] = 0;
        emit SafeLimitsRestored(safe);
    }

    /**
     * @notice Writes off debt a position can no longer cover. Refuses while the Safe still holds any
     *         escrow, so it can never substitute for liquidation.
     */
    function writeOffBadDebt(address safe) external onlyDelegated requiresAuth {
        CashStorage storage s = _s();
        SafeConfig storage $ = s.safeConfig[safe];
        _accrue();

        if (s.escrowedTokens[safe].length() != 0) revert TokenStillEscrowed();

        uint256 debt = _debtOf($);
        if (debt == 0) revert NoDebt();
        _reduceDebt($, debt);
        $.forcedDebtUsd = 0;
        $.unhealthySince = 0;

        emit BadDebtWrittenOff(safe, debt);
    }

    // ========================================= DISPATCH =========================================

    /// @dev Forwards anything this half does not implement to the accounts half, by `delegatecall`.
    // solhint-disable-next-line no-complex-fallback
    fallback() external {
        if (address(this) == _self) revert NotDelegated();
        _forward(accounts);
    }
}
