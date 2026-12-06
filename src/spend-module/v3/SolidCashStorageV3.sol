// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Authority} from "@solmate/auth/Auth.sol";
import {Initializable} from "@oz/proxy/utils/Initializable.sol";
import {ReentrancyGuardUpgradeable} from "@oz/utils/ReentrancyGuardUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import {SpendingLimit} from "../libraries/SpendingLimitLib.sol";
import {ISafe} from "../interfaces/ISafe.sol";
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
import {ISolidCashModuleV2Predecessor} from "./interfaces/ISolidCashModuleV2Predecessor.sol";

/**
 * @title SolidCashStorageV3
 * @notice The single declaration of `SolidCashModuleV3`'s storage, immutables, events, errors and
 *         every internal routine more than one of its three halves needs.
 *
 * @dev **Three halves, one proxy.** v3 is v2 with the 24-token cap removed and made upgradeable. It
 *      does not fit one contract under EIP-170, and v2's two halves were already full, so it is
 *      split three ways behind ONE `ERC1967Proxy`:
 *
 *        proxy --delegatecall--> SolidCashModuleV3 (core: value paths, UUPS upgrade)
 *                    fallback --delegatecall--> SolidCashModuleV3Setters (admin, repay)
 *                                 fallback --delegatecall--> SolidCashModuleV3Accounts (Safe actions, views)
 *
 *      Every hop is a `delegatecall`, so all three run with the proxy's storage and the original
 *      `msg.sender` and `msg.sig`. The next hop's address is an IMMUTABLE of the previous half, so
 *      there is no mutable code pointer anywhere: v2's `setSettersImpl` / `sealSetters` hatch is
 *      gone, and the only way to change any code is `upgradeToAndCall`, owner-only (the timelock).
 *
 *      **Why ERC-7201.** A namespaced struct makes the layout independent of inheritance, so a
 *      future implementation can change parents, add a half or reorder code without moving a
 *      slot. OpenZeppelin's `Initializable` and `ReentrancyGuardUpgradeable` use their own
 *      namespaces, so this contract has no sequential storage at all.
 *
 *      **Immutables and delegatecall.** Each half reads its OWN copy of `settlementTreasury`,
 *      `v1Module` and `predecessor`. Each half's constructor therefore checks that the next half
 *      was built with identical values, which preserves "the destination is never a parameter"
 *      across all three without demoting the treasury to mutable storage.
 *
 *      **Each half knows which half it is.** `cashHalfId` names the role and the storage namespace.
 *      Every constructor checks that the next hop is the half it expects, and `_authorizeUpgrade`
 *      checks that a new implementation is a core of this family, so the wrong half, an unrelated
 *      UUPS contract or a core built for different storage can never be wired in.
 *
 *      **The implementations themselves cannot be configured.** The constructor disables
 *      initializers, so no implementation can ever get an owner or an authority, and every
 *      privileged path in it fails closed. The setters' and accounts' functions refuse to run except
 *      under `delegatecall`, and the core's fallback refuses to forward unless it is running under a
 *      proxy. That protects these contracts, not their bytecode: anyone can put their OWN proxy in
 *      front of the core implementation and own that copy. Indexers, the backend and the app must
 *      key on Solid's proxy address, never on bytecode or on the implementation.
 *
 * @custom:oz-upgrades-unsafe-allow state-variable-immutable external-library-linking delegatecall
 */
abstract contract SolidCashStorageV3 is Initializable, ReentrancyGuardUpgradeable {
    using Math for uint256;
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;
    using SpendingLimitLibV2 for SpendingLimit;

    // ========================================= STORAGE LAYOUT =========================================

    /**
     * @notice Everything `SolidCashModuleV3` persists, in one ERC-7201 namespace.
     * @dev **Append-only.** This struct is the storage layout of a live proxy holding user collateral.
     *      A future implementation may add fields at the END and nothing else: no reordering, no
     *      removal, no type change of an existing field, no new field in the middle. A field that
     *      stops being used stays where it is. `test/spend-module/v3/StorageLayoutV3.t.sol` writes a
     *      distinct value into every field's slot and reads it back through the field's getter, so
     *      a violation fails CI rather than corrupting state.
     *
     *      **The layout also depends on structs this file does not own:** `SafeConfig`,
     *      `TokenConfig`, `PendingTokenConfig`, `PendingWithdrawal`, `BookedSpend`, `Params` (v2's
     *      `SolidCashTypes.sol`) and `SpendingLimit` (`libraries/SpendingLimitLib.sol`). Never
     *      reorder, insert into, remove from or retype any of them. Appending a field is safe only
     *      for a struct stored as a mapping value, which then occupies fresh slots; it is never safe
     *      for `Params`, which sits inline here, at the end. New parameters therefore go in a NEW
     *      struct appended after `params`, and `params` itself never grows.
     *
     *      The namespace is deliberately version-free (`solid.storage.CashModule`): an upgrade keeps
     *      the same state, so the name must outlive the "v3" in the contract's name.
     *
     *      The v2 state is carried over field for field, minus the two that only existed to seal a
     *      non-upgradeable contract (`settersImpl`, `settersSealed`), plus:
     *        - `pendingOwner`, for two-step ownership. The owner is the timelock that can upgrade
     *          this contract, so a mistyped transfer would lose upgradeability forever;
     *        - `allowedTokens` as an `EnumerableSet` instead of a capped array (enumeration only);
     *        - `escrowedTokens`, the per-Safe set every position walk iterates instead of the list;
     *        - `maxEscrowedTokens`, the per-Safe bound on that set;
     *        - `acceptedTerms`, the last terms hash each account signed.
     *
     * @custom:storage-location erc7201:solid.storage.CashModule
     */
    struct CashStorage {
        // ---- access control ----
        address owner;
        address pendingOwner;
        Authority authority;
        // ---- pricing ----
        ISolidPriceProviderV2 priceProvider;
        // ---- tokens ----
        EnumerableSet.AddressSet allowedTokens;
        mapping(address token => TokenConfig) tokenConfig;
        mapping(address token => PendingTokenConfig) pendingTokenConfig;
        mapping(address token => bool) tokenPaused;
        mapping(address token => bool) repayTender;
        mapping(address token => uint16 feeBps) collateralRepayFeeBps;
        mapping(address token => uint256) totalCollateral;
        // ---- per Safe ----
        mapping(address safe => SafeConfig) safeConfig;
        mapping(address safe => SpendingLimit) safeLimit;
        mapping(address safe => mapping(address token => uint256)) collateralOf;
        mapping(address safe => EnumerableSet.AddressSet) escrowedTokens;
        mapping(address safe => mapping(bytes32 txId => BookedSpend)) booked;
        mapping(address safe => mapping(bytes32 reversalId => bool)) reversalConsumed;
        mapping(address safe => PendingWithdrawal) pendingWithdrawal;
        mapping(address safe => bool) safePaused;
        mapping(address safe => uint64 waiveAt) safeLimitsWaiveAt;
        mapping(address account => bytes32 termsHash) acceptedTerms;
        // ---- interest ----
        uint256 interestIndex;
        uint256 totalNormalizedDebt;
        uint64 lastAccrualTimestamp;
        uint64 borrowApyPerSecond;
        // ---- org configuration ----
        uint64 pendingParamChangeDelay;
        uint64 paramChangeDelayReadyAt;
        uint64 limitsWaiveAt;
        uint8 maxEscrowedTokens;
        bool isPaused;
        bool liquidationsPaused;
        Params params;
    }

    // ========================================= CONSTANTS =========================================

    uint256 internal constant WAD = 1e18;
    uint16 internal constant MAX_BPS = 10_000;

    /// @dev Health factor reported for a position carrying no debt.
    uint256 internal constant HF_INFINITE = type(uint256).max;

    /// @dev `ln(2)` per year per second: 100% EFFECTIVE per year. See v2's `MAX_BORROW_APY_PER_SECOND`.
    uint64 internal constant MAX_BORROW_APY_PER_SECOND = uint64(693_147_180_559_945_309 / uint256(365 days));

    /**
     * @dev Most tokens one operation may touch. Bounds the quadratic duplicate scan and the gas of
     *      one card transaction. This bounds a call, not the token list: the list is unbounded.
     */
    uint256 internal constant MAX_TOKENS = 8;

    /**
     * @dev Hard ceiling on `maxEscrowedTokens`, the per-Safe bound on distinct escrowed tokens.
     *
     *      **This is the bound that replaces v2's 24-token cap, and it is per Safe, not global.**
     *      Listing is unbounded and any listed collateral token can be locked; this bounds only how
     *      many DIFFERENT tokens one Safe has locked at the same time. It exists because a
     *      liquidation must price every one of them in a single transaction to prove the position
     *      is underwater (a subset can only prove it healthy). Unbounded, a Safe could escrow enough
     *      distinct tokens, dust is enough, that its own liquidation no longer fits a transaction,
     *      which is bad debt by construction.
     *
     *      A call prices each token once however many times it walks the set (`PriceMemo`), so for
     *      N escrowed tokens the price reads are:
     *        - `liquidate`: N + 1 (the repay token);
     *        - `spendCredit` / `adjustBookedSpend` / `bookForcedSpend`: up to N + 8 lock candidates;
     *        - `repayFromCollateral`, a matured withdrawal, any health-stamp refresh: N.
     *
     *      Sized against Osaka's 2^24 (16.78M) per-transaction gas cap, not Base's 40M block limit.
     *      A successful read measured 29k-99k gas on Base (v2 `getPriceUsd`, 2026-12-01). At
     *      N = 32, even 150k per read is about 6M of reads for the worst credit spend (31 escrowed
     *      plus 8 candidates) and 5M for a liquidation: about twice the headroom needed, the margin
     *      the unmemoized walk had at 16. `UncappedTokensV3` holds both under 2^23 with every read
     *      burning 150k. This assumes a listed collateral token's feed stays under roughly 250k gas
     *      per successful read (still under the cap, without the margin); a token whose feed costs
     *      more must not be listed as collateral. A read that hits the provider's 600k gas cap fails
     *      and values nothing, so a misbehaving feed costs a decline, not a stuck walk. Going higher
     *      takes an upgrade, so the margin is re-measured whenever it moves.
     */
    uint8 internal constant MAX_ESCROWED_TOKENS_CEILING = 32;

    /// @dev `maxEscrowedTokens` at initialization: the ceiling, so no Safe meets a lower bound
    ///      than the gas budget requires. The setter can still lower it if a feed gets expensive.
    uint8 internal constant DEFAULT_MAX_ESCROWED_TOKENS = 32;

    /// @dev keccak256(abi.encode(uint256(keccak256("solid.storage.CashModule")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant CASH_STORAGE_LOCATION = 0xf40b9115684e2ad504ba2bf79b529c00b6f360191c2d4b5beeb4fa7c75911000;

    /**
     * @dev What each half is, tied to the storage namespace it runs on. Version-free on purpose: a
     *      future core is still `CORE_ID` as long as it keeps this storage, which is exactly the
     *      condition under which upgrading to it is safe. See `cashHalfId`.
     */
    bytes32 internal constant CORE_ID = keccak256("solid.cash.core/erc7201:solid.storage.CashModule");
    bytes32 internal constant SETTERS_ID = keccak256("solid.cash.setters/erc7201:solid.storage.CashModule");
    bytes32 internal constant ACCOUNTS_ID = keccak256("solid.cash.accounts/erc7201:solid.storage.CashModule");

    // ========================================= IMMUTABLES =========================================

    /// @notice The only address `spend` and the repay paths can ever send value to.
    address public immutable settlementTreasury;

    /// @notice `SolidCashModule` v1, or zero where none exists (Base). Must not be enabled beside v3.
    address public immutable v1Module;

    /**
     * @notice The core this one replaces (`SolidCashModuleV2`), or zero for none.
     * @dev v2 runs beside v3 for everyone who has not moved, and a Safe that moved stays registered
     *      there, so v3 reads it wherever the two could otherwise disagree:
     *        - a Safe with it enabled makes v3 inert, as v2 treats v1;
     *        - `registerSafe` refuses while the Safe owes, is held or has a withdrawal armed on it,
     *          and carries mode, caps and spent-this-window over, so moving is neither a reset nor
     *          a fresh window;
     *        - its global pause and its per-Safe hold bind v3 too (`_requireNotPaused`), so the
     *          incident and hold tooling that targets v2 cannot be stepped around by switching core;
     *        - a card operation it already booked cannot be booked again here (`_requireFreshTxId`);
     *        - a repayment here cannot land inside one of its guarded calls, where it would count
     *          the payment as its own (`_requirePredecessorIdle`).
     *      All one-way: v2 is sealed and cannot read v3.
     */
    address public immutable predecessor;

    /**
     * @dev This contract's own address. `address(this) == _self` means the code is executing as
     *      itself rather than under `delegatecall`, which none of the halves ever should.
     */
    address internal immutable _self;

    // ========================================= ERRORS =========================================

    error InvalidInput();
    error Unauthorized();
    error NotDelegated();
    error PriceOutOfBand();
    error Paused();
    error SafeIsPaused();
    error TokenIsPaused();
    error AlreadyRegistered();
    error NotRegistered();
    error ModuleNotEnabled();
    error LegacyModuleStillEnabled();
    error TreasuryCannotRegister();
    error OnlyRegisteredSafe();
    error WrongMode();
    error TransactionAlreadyBooked();
    error TransactionNotBooked();
    error ReversalAlreadyConsumed();
    error ReversalExceedsBooked();
    error AmountZero();
    error ExceedsPerTxLimit();
    error ExceedsOrgDailyCeiling();
    error ExceedsOrgMonthlyCeiling();
    error ExceedsAvailableLimit();
    error ExceedsSafeDebtCap();
    error ExceedsGlobalDebtCap();
    error ExceedsBorrowingPower();
    error SafeExecutionFailed();
    error SettlementShortfall();
    error CollateralShortfall();
    error ArrayLengthMismatch();
    error TooManyTokens();
    error DuplicateToken();
    error TokenNotSpendable();
    error TokenNotCollateral();
    error TokenNotTender();
    error TokenAlreadyAllowed();
    error TokenNotAllowed();
    error TokenStillEscrowed();
    error PriceUnusable();
    error TokenDecimalsMismatch();
    error NoDebt();
    error HasDebt();
    error HealthWorsened();
    error NotLiquidatable();
    error LiquidationGraceNotElapsed();
    error PositionNotFullyPriced();
    error NoPendingWithdrawal();
    error WithdrawalNotReady();
    error WithdrawalPending();
    error NoPendingConfig();
    error ConfigNotReady();
    error InvalidRiskParams();
    error ExceedsForcedSpendCap();
    error LiquidationsArePaused();
    error PredecessorHasDebt();
    error PredecessorSafePaused();
    error PredecessorWithdrawalPending();
    error PredecessorBusy();
    error ImplementationMismatch();

    // ========================================= EVENTS =========================================
    // Identical signatures to v2 wherever the meaning is unchanged, so indexers and the backend's
    // event decoding carry over without a mapping table.

    event SafeRegistered(address indexed safe, uint256 dailyLimitUsd, uint256 monthlyLimitUsd, int256 timezoneOffset);
    event SafeDeregistered(address indexed safe);
    event ModeSet(address indexed safe, Mode from, Mode to, uint64 effectiveAt);

    event Spend(address indexed safe, bytes32 indexed txId, uint256 totalAmountUsd);
    event SpendToken(
        address indexed safe,
        bytes32 indexed txId,
        address indexed token,
        uint256 amountUsd,
        uint256 tokenAmount,
        uint256 priceUsd
    );
    event CreditSpend(address indexed safe, bytes32 indexed txId, uint256 amountUsd, uint256 interestIndexAt);
    event CollateralLocked(address indexed safe, address indexed token, uint256 tokenAmount, uint256 valueUsd);
    event ForcedSpendBooked(address indexed safe, bytes32 indexed txId, uint256 amountUsd, bool isCredit);
    event BookedSpendAdjusted(address indexed safe, bytes32 indexed txId, uint256 fromUsd, uint256 toUsd);
    event SpendReversed(address indexed safe, bytes32 indexed txId, bytes32 indexed reversalId, uint256 amountUsd);

    event Repaid(address indexed safe, address indexed token, uint256 tokenAmount, uint256 amountUsd, address payer);
    event RepaidFromCollateral(address indexed safe, address indexed token, uint256 tokenAmount, uint256 amountUsd);
    event CollateralRepayFeeCharged(address indexed safe, address indexed token, uint256 feeTokenAmount);
    event CollateralWithdrawRequested(address indexed safe, address indexed token, uint256 amount, uint64 readyAt);
    event CollateralWithdrawCancelled(address indexed safe);
    event CollateralWithdrawn(address indexed safe, address indexed token, uint256 amount);

    event HealthStampSet(address indexed safe, uint64 unhealthySince);
    event Liquidated(
        address indexed safe,
        address indexed liquidator,
        address indexed collateralToken,
        uint256 repaidUsd,
        uint256 collateralSeized
    );
    event BadDebtWrittenOff(address indexed safe, uint256 amountUsd);

    event InterestAccrued(uint256 indexed newIndex, uint64 at);
    event BorrowApySet(uint64 previous, uint64 current);
    event SpendingLimitDecreased(address indexed safe, uint256 dailyLimitUsd, uint256 monthlyLimitUsd);
    event SpendingLimitIncreaseRequested(
        address indexed safe, uint256 dailyLimitUsd, uint256 monthlyLimitUsd, uint64 activationTime
    );
    event SpendingLimitIncreaseCancelled(address indexed safe);

    event PausedSet(bool isPaused);
    event SafePausedSet(address indexed safe, bool isPaused);
    event TokenPausedSet(address indexed token, bool isPaused);
    event RepayTenderSet(address indexed token, bool allowed);
    event CollateralRepayFeeSet(address indexed token, uint16 feeBps);
    event PriceProviderSet(address indexed priceProvider);
    event ParamsSet(Params params);
    event TokenAllowed(address indexed token, TokenConfig config);
    event TokenConfigScheduled(address indexed token, TokenConfig config, uint64 activationTime);
    event TokenConfigApplied(address indexed token, TokenConfig config);
    event TokenConfigCancelled(address indexed token);
    event TokenDisallowed(address indexed token);
    event UnaccountedRescued(address indexed token, uint256 amount);
    event LiquidationsPausedSet(bool isPaused);
    event ParamChangeDelayReductionRequested(uint64 newDelay, uint64 activationTime);
    event ParamChangeDelayReductionCancelled();
    event ParamChangeDelaySet(uint64 paramChangeDelay);
    event LimitsWaiveRequested(uint64 activationTime);
    event LimitsRestored();
    event SafeLimitsWaiveRequested(address indexed safe, uint64 activationTime);
    event SafeLimitsRestored(address indexed safe);

    // ---- v3 ----

    /// @dev solmate `Auth`'s two events, same signatures, so ownership history reads the same.
    event OwnershipTransferred(address indexed user, address indexed newOwner);
    event AuthorityUpdated(address indexed user, Authority indexed newAuthority);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);

    event MaxEscrowedTokensSet(uint8 maxEscrowedTokens);
    event TermsAccepted(address indexed account, bytes32 indexed termsHash);

    /**
     * @notice A Safe registered with state carried over from `predecessor`.
     * @param mode The effective mode it arrived in
     * @param incomingModeStartTime An armed, not yet matured, switch it carried over; 0 for none
     * @param limitInherited Whether its caps and spent-this-window came from the predecessor
     */
    event SafeMigrated(
        address indexed safe, address indexed from, Mode mode, uint64 incomingModeStartTime, bool limitInherited
    );

    // ========================================= CONSTRUCTOR =========================================

    /**
     * @param _settlementTreasury Immutable, and the only possible destination of user value
     * @param _v1Module `SolidCashModule` v1, or zero where none was deployed
     * @param _predecessor The `SolidCashModuleV2` core this replaces, or zero
     * @custom:oz-upgrades-unsafe-allow constructor
     */
    constructor(address _settlementTreasury, address _v1Module, address _predecessor) {
        if (_settlementTreasury == address(0)) revert InvalidInput();
        settlementTreasury = _settlementTreasury;
        v1Module = _v1Module;
        predecessor = _predecessor;
        _self = address(this);

        // No implementation may ever be initialised: an implementation with an owner is one a
        // stranger could configure and then point a Safe at.
        _disableInitializers();
    }

    // ========================================= STORAGE =========================================

    function _s() internal pure returns (CashStorage storage s) {
        assembly ("memory-safe") {
            s.slot := CASH_STORAGE_LOCATION
        }
    }

    // ========================================= ACCESS CONTROL =========================================

    /**
     * @dev solmate `Auth` semantics, over namespaced storage: a selector is callable by the owner,
     *      or by whoever the external authority says may call it.
     */
    function _isAuthorized(address user, bytes4 functionSig) internal view returns (bool) {
        CashStorage storage s = _s();
        Authority auth = s.authority;
        return (address(auth) != address(0) && auth.canCall(user, address(this), functionSig)) || user == s.owner;
    }

    /// @dev Same revert data as solmate's `requiresAuth`, so callers decoding it see no difference.
    modifier requiresAuth() {
        _requireAuth();
        _;
    }

    function _requireAuth() internal view {
        require(_isAuthorized(msg.sender, msg.sig), "UNAUTHORIZED");
    }

    /// @dev Restricted to the owner directly, bypassing the authority: for the selectors that must
    ///      never be grantable to a role however the authority is configured.
    function _requireOwner() internal view {
        if (msg.sender != _s().owner) revert Unauthorized();
    }

    /// @dev Code in the setters and accounts halves runs only under `delegatecall`.
    modifier onlyDelegated() {
        _requireDelegated();
        _;
    }

    /// @dev One internal call per use rather than an inlined check, for EIP-170.
    function _requireDelegated() internal view {
        if (address(this) == _self) revert NotDelegated();
    }

    // ========================================= IDENTITY =========================================

    /**
     * @notice Which half of the cash core this contract is, and which storage it runs on.
     * @dev Pure, so it answers on an implementation directly. Every half has it, so through the
     *      proxy it is always the core's answer. Overlaps between the halves, like the immutables'
     *      getters, are deliberate: the core answers first.
     */
    function cashHalfId() external pure returns (bytes32) {
        return _halfId();
    }

    function _halfId() internal pure virtual returns (bytes32);

    /**
     * @dev For a half's constructor: refuses a next hop that is not the expected half, or that was
     *      built for a different deployment. Without the identity check, the accounts half (or a
     *      second core) passed as the setters would answer the immutables identically.
     */
    function _requireNextHalf(address next, bytes32 expectedId) internal view {
        if (next.code.length == 0) revert InvalidInput();
        SolidCashStorageV3 other = SolidCashStorageV3(next);
        if (other.cashHalfId() != expectedId) revert ImplementationMismatch();
        if (
            other.settlementTreasury() != settlementTreasury || other.v1Module() != v1Module
                || other.predecessor() != predecessor
        ) revert ImplementationMismatch();
    }

    /**
     * @dev Forwards the current call to `target` by `delegatecall`, returning or reverting with its
     *      exact data. The halves' fallbacks are built on this.
     *
     *      Not `memory-safe`: it copies calldata and return data from offset 0, over the scratch
     *      space and the free-memory pointer. That is fine only because the block always ends the
     *      call (`return` or `revert`), exactly as in OpenZeppelin's `Proxy`.
     */
    function _forward(address target) internal {
        assembly {
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    // ========================================= SHARED ACCRUAL =========================================

    /// @dev The interest index as of now, without writing it.
    function _currentIndex() internal view returns (uint256) {
        CashStorage storage s = _s();
        uint256 idx = s.interestIndex;
        uint64 last = s.lastAccrualTimestamp;
        if (block.timestamp <= last || s.borrowApyPerSecond == 0 || s.totalNormalizedDebt == 0) return idx;
        return idx + idx.mulDiv(uint256(s.borrowApyPerSecond) * (block.timestamp - last), WAD, Math.Rounding.Floor);
    }

    /**
     * @dev Advances the interest index to now. Skipped while no debt exists, so an idle book does
     *      not inflate the index for nothing; the timestamp still advances, so nothing is lost.
     */
    function _accrue() internal {
        CashStorage storage s = _s();
        uint64 last = s.lastAccrualTimestamp;
        if (block.timestamp == last) return;

        uint256 idx = s.interestIndex;
        uint64 apy = s.borrowApyPerSecond;
        if (apy != 0 && s.totalNormalizedDebt != 0) {
            uint256 grown = idx + idx.mulDiv(uint256(apy) * (block.timestamp - last), WAD, Math.Rounding.Floor);
            s.interestIndex = grown;
            emit InterestAccrued(grown, uint64(block.timestamp));
        }
        s.lastAccrualTimestamp = uint64(block.timestamp);
    }

    /// @dev Total outstanding debt across every Safe, in 6-decimal USD. Rounds UP.
    function _totalDebtUsd() internal view returns (uint256) {
        return _s().totalNormalizedDebt.mulDiv(_currentIndex(), WAD, Math.Rounding.Ceil);
    }

    // ========================================= INTERNAL: BOOKKEEPING =========================================

    /**
     * @dev The pause gates on their own. `bookForcedSpend` honours them without the rest of
     *      `_requireSpendable`: a mandatory spend must be recordable for a Safe that revoked the
     *      module, but never once the guardian has pulled the switch.
     *
     *      **v2's switches bind here too.** A Safe that moved stays registered on v2, and ops'
     *      incident and hold tooling targets v2, so a global pause or a per-Safe hold pulled there
     *      must stop this core as well; otherwise switching the enabled module would step around
     *      it. One-way by necessity (v2 cannot read v3): a switch pulled HERE binds v3 only, and
     *      the lens never routes a v3 Safe to v2. Token pauses and the liquidation pause stay per
     *      core: they are market-risk switches on each core's own book.
     */
    function _requireNotPaused(address safe) internal view {
        CashStorage storage s = _s();
        if (s.isPaused) revert Paused();
        if (s.safePaused[safe]) revert SafeIsPaused();
        if (predecessor != address(0)) {
            ISolidCashModuleV2Predecessor p = ISolidCashModuleV2Predecessor(predecessor);
            if (p.isPaused()) revert Paused();
            if (p.safePaused(safe)) revert SafeIsPaused();
        }
    }

    /**
     * @dev Replay protection for a new booking, across both cores. A retried card operation that
     *      lands on the other core after a move would otherwise be charged twice: once per core.
     *      Never waivable, and keyed on `exists`, a bit no amount can reach. One-way, as above.
     */
    function _requireFreshTxId(address safe, bytes32 txId) internal view {
        if (_s().booked[safe][txId].exists) revert TransactionAlreadyBooked();
        if (predecessor != address(0)) {
            (,,,,, bool exists) = ISolidCashModuleV2Predecessor(predecessor).booked(safe, txId);
            if (exists) revert TransactionAlreadyBooked();
        }
    }

    /// @dev The gate set shared by both spend paths, in a fixed order the dry-runs mirror.
    function _requireSpendable(address safe) internal view returns (SafeConfig storage $) {
        _requireNotPaused(safe);

        $ = _s().safeConfig[safe];
        if (!$.registered) revert NotRegistered();

        // Re-checked on every debit: revoking the module is the user's instant consent withdrawal.
        if (!ISafe(safe).isModuleEnabled(address(this))) revert ModuleNotEnabled();
        _requireNoLegacy(safe);
    }

    /**
     * @dev Fails closed toward the core that still works. A Safe with v1 or v2 enabled beside v3 is
     *      operated by that module; v3 goes inert rather than running a second, independent cap set
     *      next to it, and the state self-heals the moment the legacy module is disabled again.
     */
    function _requireNoLegacy(address safe) internal view {
        if (v1Module != address(0) && ISafe(safe).isModuleEnabled(v1Module)) revert LegacyModuleStillEnabled();
        if (predecessor != address(0) && ISafe(safe).isModuleEnabled(predecessor)) {
            revert LegacyModuleStillEnabled();
        }
    }

    /**
     * @dev Whether `safe`'s POLICY limits are waived: the per-transaction cap, the rolling windows
     *      and the per-Safe debt cap. Never the collateral requirement, never `maxGlobalDebtUsd`.
     */
    function _limitsWaived(address safe) internal view returns (bool) {
        CashStorage storage s = _s();
        uint64 org = s.limitsWaiveAt;
        if (org != 0 && block.timestamp >= org) return true;
        uint64 own = s.safeLimitsWaiveAt[safe];
        return own != 0 && block.timestamp >= own;
    }

    /// @dev Consumes `txId`, charges the shared rolling limit, and enforces the per-transaction cap.
    function _bookOperation(address safe, bytes32 txId, uint256 totalUsd, bool isCredit) internal {
        CashStorage storage s = _s();
        _requireFreshTxId(safe, txId);
        uint72 amount = _toU72(totalUsd);
        s.booked[safe][txId] = BookedSpend(amount, amount, 0, isCredit, false, true);

        if (_limitsWaived(safe)) {
            // Still accumulated, so restoring limits does not hand out a fresh window.
            s.safeLimit[safe].recordSpend(totalUsd);
            return;
        }

        if (totalUsd > s.params.maxPerTxUsd) revert ExceedsPerTxLimit();
        if (totalUsd > _maxCanSpendUsd(safe)) revert ExceedsAvailableLimit();
        s.safeLimit[safe].spend(totalUsd);
    }

    /**
     * @dev Refuses to run inside one of the predecessor's own guarded calls.
     *
     *      v2 is sealed, and it proves a Safe paid by watching the shared treasury's balance across
     *      that Safe's `execTransactionFromModule`. A repayment made HERE from inside that call
     *      pays the same treasury, so v2 would count it as its own Safe's payment while this core
     *      credits it against a debt of its own: one payment, credited twice. v2 cannot be taught
     *      the difference, so this core declines to pay the treasury while v2 is mid-call.
     *
     *      v2 has no getter for its reentrancy guard, so the guard is asked directly. This calls
     *      v2's `processCollateralWithdrawal` for THIS contract, which never arms a withdrawal
     *      there. Idle, v2 lets the call in and reverts `NoPendingWithdrawal`; mid-call, its guard
     *      reverts first with its own error. Anything but the idle answer is refused, so the check
     *      fails closed, and since the call always reverts inside v2 it changes nothing there.
     *
     *      Read against the live Base core (`0x47A5…AD98`) on 2026-12-02: idle answers
     *      `0x9121b84f`. The core's constructor asks the same question, so a predecessor that does
     *      not give that answer cannot be deployed against: every repayment would revert on it. A
     *      nested call has no legitimate use: a real Safe's module execution runs the one token
     *      call it was handed and nothing else.
     *
     *      **This covers the predecessor only.** Any other contract that settles to the same
     *      treasury and trusts its balance the way v2 does is exposed to a repayment made here in
     *      the same way. On Base that is the retired Sep 22 core (`0xD512…E822`), paused and with
     *      no debt on 2026-12-02; it must stay that way, or v3 must settle to an address of its own.
     */
    function _requirePredecessorIdle() internal {
        _requireIdle(predecessor);
    }

    /// @dev `_requirePredecessorIdle` for a given address: a constructor cannot read `predecessor`.
    function _requireIdle(address core) internal {
        if (core == address(0)) return;
        (bool ok, bytes memory ret) = core.call(
            abi.encodeWithSelector(ISolidCashModuleV2Predecessor.processCollateralWithdrawal.selector, address(this))
        );
        if (ok || ret.length != 4 || bytes4(ret) != NoPendingWithdrawal.selector) revert PredecessorBusy();
    }

    function _requireDebtCaps(SafeConfig storage $, address safe) internal view {
        CashStorage storage s = _s();
        if (!_limitsWaived(safe) && _debtOf($) > s.params.maxDebtPerSafeUsd) revert ExceedsSafeDebtCap();
        // Never waivable: Solid's float solvency, not one user's allowance.
        if (_totalDebtUsd() > s.params.maxGlobalDebtUsd) revert ExceedsGlobalDebtCap();
    }

    /// @dev Debt in USD from a storage pointer. Rounds UP.
    function _debtOf(SafeConfig storage $) internal view returns (uint256) {
        return $.normalizedDebt.mulDiv(_currentIndex(), WAD, Math.Rounding.Ceil);
    }

    /// @dev Adds debt, normalising UP so the recorded obligation is never understated.
    function _addDebt(SafeConfig storage $, uint256 amountUsd) internal {
        CashStorage storage s = _s();
        uint256 norm = amountUsd.mulDiv(WAD, s.interestIndex, Math.Rounding.Ceil);
        if (norm == 0) revert AmountZero();
        $.normalizedDebt += norm;
        s.totalNormalizedDebt += norm;
    }

    /**
     * @dev Reduces debt, normalising DOWN so a payer is never over-credited. A payment covering the
     *      whole (ceil-rounded) debt zeroes the position outright, so no dust survives "repay all".
     *
     *      **The forced figure follows the debt down.** `forcedDebtUsd` is part of the debt, so it
     *      is capped at what is still owed and is zero once nothing is. In v2 only a reversal moved
     *      it, so a Safe that repaid a forced spend in full kept the figure for good, and with it
     *      a full grace period before every later liquidation (`_requireLiquidatable` never takes
     *      the deep-crash shortcut while it is non-zero).
     *
     *      **Every credit counts against ordinary debt first**, a refund of a forced booking
     *      included, so the figure only falls once the debt itself is smaller than it. A refund is
     *      deliberately not subtracted from the figure by booking. The figure is one number for the
     *      whole Safe, not a per-booking ledger: once a repayment has capped it, a later refund of a
     *      forced booking that was already paid would take the protection of a DIFFERENT, still
     *      outstanding forced booking with it, opening the deep-crash shortcut against that one.
     *      Keeping it at most the debt can overstate it after such a refund, which only ever means a
     *      full grace period: the side that protects the user.
     */
    function _reduceDebt(SafeConfig storage $, uint256 amountUsd) internal {
        CashStorage storage s = _s();
        uint256 norm = $.normalizedDebt;
        if (norm == 0) return;

        uint256 idx = s.interestIndex;
        if (amountUsd >= norm.mulDiv(idx, WAD, Math.Rounding.Ceil)) {
            $.normalizedDebt = 0;
            s.totalNormalizedDebt -= norm;
            $.forcedDebtUsd = 0;
            return;
        }

        uint256 reduction = amountUsd.mulDiv(WAD, idx, Math.Rounding.Floor);
        if (reduction > norm) reduction = norm;
        norm -= reduction;
        $.normalizedDebt = norm;
        s.totalNormalizedDebt -= reduction;

        uint256 owed = norm.mulDiv(idx, WAD, Math.Rounding.Ceil);
        if ($.forcedDebtUsd > owed) $.forcedDebtUsd = owed;
    }

    /**
     * @dev Keeps the liquidation grace stamp self-maintaining on every path that moves health.
     *      CLEARED unconditionally once health reads at or above 1. SET only when the position is
     *      short however its unpriceable tokens are valued: fully priced, or still short with each
     *      of them counted at its ceiling (`_capacityAtCeiling`). A dead feed reads as health 0, and
     *      that alone must not start the clock of a position the dead token could be carrying.
     */
    function _refreshHealthStamp(address safe, SafeConfig storage $, PriceMemo memory m) internal {
        (uint256 hf, bool fullyPriced) = _healthFactor(safe, $, m);
        uint64 stamp = $.unhealthySince;

        if (hf >= WAD) {
            if (stamp != 0) {
                $.unhealthySince = 0;
                emit HealthStampSet(safe, 0);
            }
        } else if (stamp == 0 && (fullyPriced || _capacityAtCeiling(safe, m) < _debtOf($))) {
            $.unhealthySince = uint64(block.timestamp);
            emit HealthStampSet(safe, uint64(block.timestamp));
        }
    }

    // ========================================= INTERNAL: COLLATERAL =========================================

    /**
     * @dev Locks only the collateral the position is short of. `requireFull` aborts on a shortfall
     *      (`spendCredit`, `adjustBookedSpend`); the tolerant form keeps whatever it could lock
     *      (`bookForcedSpend`, where the liability is already real).
     */
    function _lockForShortfall(
        address safe,
        SafeConfig storage $,
        address[] calldata preference,
        bool requireFull,
        PriceMemo memory m
    ) internal {
        uint256 debt = _debtOf($);
        (uint256 power,,) = _positionValue(safe, m);
        if (power >= debt) return;

        uint256 needed = debt - power;

        for (uint256 i = 0; i < preference.length && needed != 0; ++i) {
            uint256 gained = _lockOne(safe, preference[i], needed, requireFull, m);
            needed = needed > gained ? needed - gained : 0;
        }

        if (requireFull && needed != 0) revert CollateralShortfall();
    }

    /**
     * @dev Locks at most enough of one token to produce `needed` USD of borrowing power, sized at the
     *      buffered LTV and credited at the real one, and reports the power actually gained.
     *
     *      **A token not already escrowed is skipped once the Safe holds `maxEscrowedTokens`
     *      distinct escrows.** That bound, not a list cap, is what keeps every position walk
     *      bounded, so it is enforced at the only place a Safe's escrow set can grow. A token the
     *      Safe already escrows is never skipped for it, and skipping rather than reverting means
     *      the lock just moves on to the next preferred token.
     */
    function _lockOne(address safe, address token, uint256 needed, bool strict, PriceMemo memory m)
        internal
        returns (uint256 gainedPower)
    {
        CashStorage storage s = _s();
        TokenConfig storage cfg = s.tokenConfig[token];
        if (!cfg.collateral || s.tokenPaused[token] || cfg.ltv == 0) return 0;
        if (s.collateralOf[safe][token] == 0 && s.escrowedTokens[safe].length() >= s.maxEscrowedTokens) return 0;

        uint256 price;
        {
            // Strict, never capped: an understated price would lock MORE than the shortfall needs.
            (uint256 p, bool usable, bool inBand) = _memoPrice(m, token, cfg);
            if (!usable || !inBand) return 0;
            price = p;
        }

        uint256 unit = 10 ** cfg.tokenDecimals;
        uint256 amount;
        {
            uint256 ltvEff = uint256(cfg.ltv).mulDiv(s.params.targetLtvBps, MAX_BPS, Math.Rounding.Floor);
            if (ltvEff == 0) return 0;
            // Both round up, so the lock is never short.
            uint256 valueNeeded = needed.mulDiv(WAD, ltvEff, Math.Rounding.Ceil);
            amount = valueNeeded.mulDiv(unit, price, Math.Rounding.Ceil);
        }
        {
            uint256 loose = IERC20(token).balanceOf(safe);
            if (amount > loose) amount = loose;
        }
        // Nothing is locked that would add no power: a dust balance would otherwise take one of the
        // Safe's escrow slots for nothing, and the next preferred token would then be skipped,
        // which the lens (quoting that token) cannot foresee.
        if (amount.mulDiv(price, unit, Math.Rounding.Floor).mulDiv(cfg.ltv, WAD, Math.Rounding.Floor) == 0) return 0;

        uint256 received = _pullCollateral(safe, token, amount, strict);
        if (received == 0) return 0;

        uint256 gainedUsd = received.mulDiv(price, unit, Math.Rounding.Floor);
        gainedPower = gainedUsd.mulDiv(cfg.ltv, WAD, Math.Rounding.Floor);

        emit CollateralLocked(safe, token, received, gainedUsd);
    }

    /**
     * @dev Moves collateral from the Safe into escrow and credits the MEASURED delta, clamped to the
     *      amount asked for, so neither a fee-on-transfer token nor an unrelated inbound transfer
     *      landing mid-call can be mis-attributed.
     */
    function _pullCollateral(address safe, address token, uint256 amount, bool strict)
        internal
        returns (uint256 received)
    {
        uint256 before = IERC20(token).balanceOf(address(this));
        bytes memory data = abi.encodeWithSelector(IERC20.transfer.selector, address(this), amount);

        if (strict) _execFromSafe(safe, token, data);
        else if (!_tryExecFromSafe(safe, token, data)) return 0;

        received = IERC20(token).balanceOf(address(this)) - before;
        if (received > amount) received = amount;
        if (received != 0) _creditCollateral(safe, token, received);
    }

    /**
     * @dev The only place `collateralOf` grows, and therefore the only place a Safe's escrow set
     *      can gain a member. Keeps `totalCollateral` and the set in lockstep by construction:
     *      a token is in `escrowedTokens[safe]` exactly when `collateralOf[safe][token] != 0`.
     */
    function _creditCollateral(address safe, address token, uint256 amount) internal {
        CashStorage storage s = _s();
        uint256 balance = s.collateralOf[safe][token];
        if (balance == 0) s.escrowedTokens[safe].add(token);
        s.collateralOf[safe][token] = balance + amount;
        s.totalCollateral[token] += amount;
    }

    /// @dev The only place `collateralOf` shrinks. Every caller clamps `amount` to the Safe's own
    ///      balance first; the checked subtraction is the backstop if one ever does not.
    function _debitCollateral(address safe, address token, uint256 amount) internal {
        CashStorage storage s = _s();
        uint256 balance = s.collateralOf[safe][token] - amount;
        s.collateralOf[safe][token] = balance;
        s.totalCollateral[token] -= amount;
        if (balance == 0) s.escrowedTokens[safe].remove(token);
    }

    /**
     * @dev Values a whole position under this module's own rules, walking ONLY the Safe's escrowed
     *      set. That walk is what v2 did over its whole allowlist, and is the reason the list no
     *      longer needs a cap: cost now scales with what one Safe holds, which `maxEscrowedTokens`
     *      bounds, however many tokens are listed.
     *
     *        - **power** is what we lend against: eligible, unpaused, priced collateral only.
     *        - **capacity** is what we could seize: every escrowed balance, regardless of the
     *          `collateral` and `paused` flags, which are decisions about FUTURE risk.
     *        - `fullyPriced` is false as soon as any held token cannot be priced in band. Liquidation
     *          then re-values those tokens at their ceilings before it decides (`_capacityAtCeiling`).
     */
    function _positionValue(address safe, PriceMemo memory m)
        internal
        view
        returns (uint256 powerUsd, uint256 capacityUsd, bool fullyPriced)
    {
        CashStorage storage s = _s();
        EnumerableSet.AddressSet storage held = s.escrowedTokens[safe];
        uint256 length = held.length();
        fullyPriced = true;

        for (uint256 i = 0; i < length; ++i) {
            address token = held.at(i);
            uint256 amount = s.collateralOf[safe][token];
            if (amount == 0) continue;

            TokenConfig storage cfg = s.tokenConfig[token];
            (uint256 price, bool usable, bool inBand) = _memoPrice(m, token, cfg);
            if (!usable) {
                fullyPriced = false;
                continue;
            }
            // A capped price understates the position: safe for lending, NOT for liquidation.
            if (!inBand) fullyPriced = false;

            uint256 valueUsd = amount.mulDiv(price, 10 ** cfg.tokenDecimals, Math.Rounding.Floor);
            capacityUsd += valueUsd.mulDiv(cfg.liquidationThreshold, WAD, Math.Rounding.Floor);
            if (cfg.collateral && !s.tokenPaused[token]) {
                powerUsd += valueUsd.mulDiv(cfg.ltv, WAD, Math.Rounding.Floor);
            }
        }
    }

    /**
     * @dev Liquidation capacity with every escrowed token that has no usable in-band price counted
     *      at its CEILING, the most this module values a unit of it at anywhere.
     *
     *      **Why it exists.** A position holding a token that cannot be priced in band is not
     *      liquidated, because the missing value might be what keeps it healthy. Left at that, the
     *      rule protects a position for holding ANY amount of such a token, and a borrower chooses
     *      what gets escrowed: a cent of a token whose feed is stale over a weekend, or that has
     *      drifted past its ceiling, would shield an underwater position of any size for as long
     *      as that lasts. With up to `maxEscrowedTokens` escrows to pick from, one of them usually
     *      qualifies. Counting those tokens at their ceilings keeps the protection exactly where it
     *      is meant: a holding large enough to matter still blocks, dust does not.
     *
     *      A capped price already IS the ceiling; an unusable one is replaced by it. Never below
     *      `_positionValue`'s capacity, since a ceiling is at least any in-band price, so a missing
     *      read (a starved `pokeHealth` included) can only make a position look healthier here.
     */
    function _capacityAtCeiling(address safe, PriceMemo memory m) internal view returns (uint256 capacityUsd) {
        EnumerableSet.AddressSet storage held = _s().escrowedTokens[safe];
        uint256 length = held.length();

        for (uint256 i = 0; i < length; ++i) {
            capacityUsd += _capacityOfAtCeiling(safe, held.at(i), m);
        }
    }

    /// @dev One token's share of `_capacityAtCeiling`. Its own function only for the stack limit.
    function _capacityOfAtCeiling(address safe, address token, PriceMemo memory m) private view returns (uint256) {
        CashStorage storage s = _s();
        TokenConfig storage cfg = s.tokenConfig[token];
        (uint256 price, bool usable,) = _memoPrice(m, token, cfg);
        if (!usable) price = SolidCashConfigLib.effectiveCeiling(cfg);

        uint256 valueUsd = s.collateralOf[safe][token].mulDiv(price, 10 ** cfg.tokenDecimals, Math.Rounding.Floor);
        return valueUsd.mulDiv(cfg.liquidationThreshold, WAD, Math.Rounding.Floor);
    }

    /// @dev WAD health factor, and whether every held token could be priced.
    function _healthFactor(address safe, SafeConfig storage $, PriceMemo memory m)
        internal
        view
        returns (uint256 hf, bool fullyPriced)
    {
        uint256 debt = _debtOf($);
        if (debt == 0) return (HF_INFINITE, true);

        uint256 capacity;
        (, capacity, fullyPriced) = _positionValue(safe, m);
        hf = capacity.mulDiv(WAD, debt, Math.Rounding.Floor);
    }

    // ========================================= INTERNAL: PRICING =========================================

    /**
     * @dev The module's own view of a price: capped at its (drifting) ceiling, rejected below its
     *      floor, rejected when stale by its own bound. Unchanged from v2: the provider is
     *      upgradeable, so this band is the layer that does not depend on it.
     */
    function _price(address token, TokenConfig storage cfg)
        internal
        view
        returns (uint256 price, bool usable, bool inBand)
    {
        if (cfg.tokenDecimals == 0) return (0, false, false);

        (uint256 raw, uint64 updatedAt, bool providerUsable) =
            SolidCashConfigLib.readProvider(address(_s().priceProvider), token);
        if (!providerUsable || raw == 0) return (0, false, false);
        if (raw < cfg.minPriceUsd) return (0, false, false);

        if (cfg.maxStalenessSeconds != 0) {
            uint256 age = block.timestamp > updatedAt ? block.timestamp - updatedAt : 0;
            if (age > cfg.maxStalenessSeconds) return (0, false, false);
        }

        uint256 ceiling = SolidCashConfigLib.effectiveCeiling(cfg);
        if (raw > ceiling) return (ceiling, true, false);
        return (raw, true, true);
    }

    /// @dev The VALUE-MOVING price: strictly inside the band, or it reverts. Never capped.
    function _settlementPrice(address token, TokenConfig storage cfg) internal view returns (uint256) {
        (uint256 price, bool usable, bool inBand) = _price(token, cfg);
        return _requireSettleable(price, usable, inBand);
    }

    /// @dev `_settlementPrice` for a call that also walks the position: the same read, memoized.
    function _settlementPrice(address token, TokenConfig storage cfg, PriceMemo memory m)
        internal
        view
        returns (uint256)
    {
        (uint256 price, bool usable, bool inBand) = _memoPrice(m, token, cfg);
        return _requireSettleable(price, usable, inBand);
    }

    function _requireSettleable(uint256 price, bool usable, bool inBand) private pure returns (uint256) {
        if (!usable) revert PriceUnusable();
        if (!inBand) revert PriceOutOfBand();
        return price;
    }

    // ========================================= INTERNAL: PRICE MEMO =========================================

    /// @dev One token's price exactly as `_price` answered it.
    struct PricedToken {
        address token;
        uint256 price;
        bool usable;
        bool inBand;
    }

    /**
     * @dev The prices one external call has read so far, so a token is priced ONCE per call
     *      however many times the call walks the position. A credit spend walks it three times
     *      (shortfall, borrowing-power bound, health stamp) and a liquidation twice; unmemoized,
     *      every walk paid every read again, and that multiple is what sized the escrow ceiling.
     *
     *      Reusing a price within one call changes no answer, because nothing between two walks
     *      can move it: the provider is only STATICCALLed, `block.timestamp` (which the staleness
     *      check and the drifting ceiling read) is fixed for the transaction, token configs change
     *      only through the timelocked setters, and the only calls out in between are listed
     *      tokens' transfers and the Safe's own module execution. A token whose price such a call
     *      COULD move (a donation-priced ERC-4626, say) must never be listed, memo or not.
     *
     *      Memory only and built per external call, so it can never carry a price into another
     *      transaction. Only the price is memoized: amounts, flags and pauses are read fresh by
     *      every walk. Full (it should never be: sized for the Safe's set plus every other token one
     *      call can price), it stops memoizing and reads fresh. It never reverts.
     */
    struct PriceMemo {
        PricedToken[] entries;
        uint256 length;
    }

    /// @dev A memo for one call on `safe`: room for its escrowed set plus the other tokens one call
    ///      can price (`MAX_TOKENS` lock candidates, or a liquidation's repay token).
    function _newMemo(address safe) internal view returns (PriceMemo memory m) {
        m.entries = new PricedToken[](_s().escrowedTokens[safe].length() + MAX_TOKENS + 1);
    }

    /// @dev `_price`, read at most once per token per memo.
    function _memoPrice(PriceMemo memory m, address token, TokenConfig storage cfg)
        internal
        view
        returns (uint256 price, bool usable, bool inBand)
    {
        uint256 n = m.length;
        for (uint256 i = 0; i < n; ++i) {
            PricedToken memory hit = m.entries[i];
            if (hit.token == token) return (hit.price, hit.usable, hit.inBand);
        }

        (price, usable, inBand) = _price(token, cfg);

        if (n < m.entries.length) {
            PricedToken memory slot = m.entries[n];
            slot.token = token;
            slot.price = price;
            slot.usable = usable;
            slot.inBand = inBand;
            m.length = n + 1;
        }
    }

    // ========================================= INTERNAL: MISC =========================================

    function _currentMode(SafeConfig storage $) internal view returns (Mode) {
        if ($.incomingModeStartTime != 0 && block.timestamp >= $.incomingModeStartTime) return $.incomingMode;
        return $.mode;
    }

    /// @dev `Smart` permits both funding paths; each exclusive mode only its own.
    function _requirePath(SafeConfig storage $, Mode path) internal view {
        Mode m = _currentMode($);
        if (m != path && m != Mode.Smart) revert WrongMode();
    }

    /// @dev Headroom under the Safe's own windows, clamped by the live org ceilings.
    function _maxCanSpendUsd(address safe) internal view returns (uint256) {
        CashStorage storage s = _s();
        return SpendingLimitLibV2.maxCanSpendClamped(
            s.safeLimit[safe], s.params.maxDailyLimitUsd, s.params.maxMonthlyLimitUsd
        );
    }

    /**
     * @dev Moves `amount` of `token` from the Safe to the settlement treasury as a transfer THIS
     *      contract executes: the Safe is asked for an allowance of exactly `amount`, and the
     *      module pulls it.
     *
     *      **Why not ask the Safe to transfer and watch the treasury's balance, as v2 does.** That
     *      proves the treasury was paid during the call, not that the Safe paid it. A Safe is
     *      whatever code its owners point it at, so it can report success for a transfer it never
     *      made while something else moves the same token into the treasury: the other core
     *      taking a repayment, a liquidator returning its float. The treasury is one address shared
     *      by all of them, and none of them runs under this core's reentrancy guard. Nothing is
     *      inferred here: either this contract's own `transferFrom` moved the Safe's tokens, or
     *      the call reverts.
     *
     *      The pull consumes the allowance in full, so none is left standing, and the token's
     *      `Transfer` still reads Safe -> treasury, which is what the indexers key on.
     *
     *      The treasury's balance is still read, across the pull alone, where no code of the
     *      Safe's runs: there it is a NECESSARY condition (a token that kept a fee would leave the
     *      treasury short) and never the proof. A token that refuses `approve` over a non-zero
     *      allowance cannot be collected from a Safe that left one standing, until it clears it.
     */
    function _collectFromSafe(address safe, address token, uint256 amount) internal {
        _execFromSafe(safe, token, abi.encodeWithSelector(IERC20.approve.selector, address(this), amount));
        // A Safe that reports success without granting anything is refused by name.
        if (IERC20(token).allowance(safe, address(this)) < amount) revert SettlementShortfall();

        uint256 before = IERC20(token).balanceOf(settlementTreasury);
        IERC20(token).safeTransferFrom(safe, settlementTreasury, amount);
        if (IERC20(token).balanceOf(settlementTreasury) - before < amount) revert SettlementShortfall();
    }

    /// @dev Executes one call from the Safe and requires it to have reported success.
    function _execFromSafe(address safe, address to, bytes memory data) internal {
        bool ok = ISafe(safe).execTransactionFromModule(to, 0, data, ISafe.Operation.Call);
        if (!ok) revert SafeExecutionFailed();
    }

    /**
     * @dev `_execFromSafe` that reports failure instead of reverting, for the best-effort lock. The
     *      return word is compared raw, so a non-conforming Safe cannot turn it into a revert, and
     *      only that one word is ever copied (into scratch space), so a Safe answering with
     *      megabytes cannot make this contract pay to read them.
     *
     *      A Safe can still burn the gas it is forwarded. `bookForcedSpend` with an empty
     *      preference makes no call into the Safe at all, which is the caller's way to record a
     *      forced spend against one that does.
     */
    function _tryExecFromSafe(address safe, address to, bytes memory data) internal returns (bool) {
        bytes memory payload = abi.encodeWithSelector(
            ISafe.execTransactionFromModule.selector, to, uint256(0), data, ISafe.Operation.Call
        );

        bool ok;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            mstore(0x00, 0)
            ok := call(gas(), safe, 0, add(payload, 0x20), mload(payload), 0x00, 0x20)
            size := returndatasize()
            word := mload(0x00)
        }
        return ok && size == 32 && word == 1;
    }

    function _requireSafeOrCreditSpender(address safe) internal view {
        if (msg.sender == safe) return;
        if (!_isAuthorized(msg.sender, msg.sig)) revert Unauthorized();
    }

    /// @dev Rejects duplicate tokens, which the per-token balance-delta checks would double-count.
    function _requireNoDuplicates(address[] calldata tokens) internal pure {
        uint256 length = tokens.length;
        for (uint256 i = 0; i < length; ++i) {
            for (uint256 j = i + 1; j < length; ++j) {
                if (tokens[i] == tokens[j]) revert DuplicateToken();
            }
        }
    }

    function _toU72(uint256 value) internal pure returns (uint72) {
        if (value > type(uint72).max) revert InvalidInput();
        return uint72(value);
    }

    modifier onlyRegisteredSafe() {
        if (!_s().safeConfig[msg.sender].registered) revert OnlyRegisteredSafe();
        _;
    }
}
