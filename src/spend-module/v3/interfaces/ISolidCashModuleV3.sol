// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Authority} from "@solmate/auth/Auth.sol";

import {SpendingLimit} from "../../libraries/SpendingLimitLib.sol";
import {ISolidPriceProviderV2} from "../../v2/interfaces/ISolidPriceProviderV2.sol";
import {
    Mode,
    Params,
    PendingTokenConfig,
    PendingWithdrawal,
    TokenConfig
} from "../../v2/SolidCashTypes.sol";

/**
 * @notice The complete external surface of a `SolidCashModuleV3` proxy: the core's functions plus
 *         everything its fallback chain reaches in the setters and accounts halves.
 * @dev Generated from the three halves' compiled ABIs, so the proxy can be addressed as one contract
 *      by tests, scripts and the backend. Every v2 function keeps its v2 signature; the removed ones
 *      are v2's seal hatch (`setSettersImpl`, `sealSetters`, `settersImpl`, `settersSealed`) and its
 *      constant getters. Events and errors are declared on `SolidCashStorageV3`.
 */
interface ISolidCashModuleV3 {
    // ---- SolidCashModuleV3 ----
    function UPGRADE_INTERFACE_VERSION() external view returns (string memory);
    function adjustBookedSpend(address safe, bytes32 txId, uint256 newAmountUsd, address[] calldata collateralPreference) external;
    function bookForcedSpend(address safe, bytes32 txId, uint256 amountUsd, address[] calldata collateralPreference) external;
    /// @dev Every half has it; through the proxy it is the core's answer.
    function cashHalfId() external pure returns (bytes32);
    function liquidate(address safe, address repayToken, uint256 repayAmountUsd, address collateralToken) external;
    function pokeHealth(address safe) external;
    function predecessor() external view returns (address);
    function processCollateralWithdrawal(address safe) external;
    function proxiableUUID() external view returns (bytes32);
    function reverseSpend(address safe, bytes32 txId, bytes32 reversalId, uint256 amountUsd) external;
    function setters() external view returns (address);
    function settlementTreasury() external view returns (address);
    function spend(address safe, bytes32 txId, address[] calldata tokens, uint256[] calldata amountsUsd) external returns (uint256[] memory tokenAmounts);
    function spendCredit(address safe, bytes32 txId, uint256 amountUsd, address[] calldata collateralPreference) external;
    function upgradeToAndCall(address newImplementation, bytes calldata data) external payable;
    function v1Module() external view returns (address);
    function withdrawCollateral(address token, uint256 amount) external;

    // ---- SolidCashModuleV3Setters ----
    function acceptOwnership() external;
    function accounts() external view returns (address);
    function allowToken(address token, TokenConfig calldata config) external;
    function cancelParamChangeDelayReduction() external;
    function cancelTokenConfig(address token) external;
    function commitParamChangeDelayReduction() external;
    function commitTokenConfig(address token) external;
    function disallowToken(address token) external;
    function initialize(address owner_, address authority_, address priceProvider_) external;
    function pause() external;
    function repay(address safe, address token, uint256 amount) external;
    function repayFromCollateral(address safe, address token, uint256 amountUsd) external;
    function repayFromSafe(address safe, address token, uint256 amount) external;
    function requestParamChangeDelayReduction(uint64 newDelay) external;
    function requestWaiveLimits() external;
    function requestWaiveSafeLimits(address safe) external;
    function rescueUnaccounted(address token) external;
    function restoreLimits() external;
    function restoreSafeLimits(address safe) external;
    function setAuthority(Authority newAuthority) external;
    function setBorrowApyPerSecond(uint64 apyPerSecond) external;
    function setCollateralRepayFee(address token, uint16 feeBps) external;
    function setLiquidationsPaused(bool paused) external;
    function setMaxEscrowedTokens(uint8 maxEscrowedTokens_) external;
    function setParams(Params calldata p) external;
    function setPriceProvider(address _priceProvider) external;
    function setRepayTender(address token, bool allowed) external;
    function setSafePaused(address safe, bool paused) external;
    function setTokenPaused(address token, bool paused) external;
    function transferOwnership(address newOwner) external;
    function unpause() external;
    function updateToken(address token, TokenConfig calldata config) external;
    function writeOffBadDebt(address safe) external;

    // ---- SolidCashModuleV3Accounts ----
    function acceptTerms(bytes32 termsHash) external;
    function acceptedTerms(address account) external view returns (bytes32);
    function allowedTokens() external view returns (address[] memory);
    function allowedTokensLength() external view returns (uint256);
    function allowedTokensPage(uint256 offset, uint256 limit) external view returns (address[] memory page);
    function applicableSpendingLimit(address safe) external view returns (SpendingLimit memory);
    function authority() external view returns (Authority);
    function booked(address safe, bytes32 txId) external view returns (uint72 originalUsd, uint72 bookedUsd, uint72 reversedUsd, bool isCredit, bool isForced, bool exists);
    function borrowApyPerSecond() external view returns (uint64);
    function cancelCollateralWithdrawal() external;
    function cancelPendingSpendingLimitIncrease() external;
    function collateralOf(address safe, address token) external view returns (uint256);
    function collateralRepayFeeBps(address token) external view returns (uint16);
    function currentIndex() external view returns (uint256);
    function debtUsd(address safe) external view returns (uint256);
    function decreaseSpendingLimit(uint256 dailyLimitUsd, uint256 monthlyLimitUsd) external;
    function deregisterSafe() external;
    function effectiveTargetLtv(address token) external view returns (uint256);
    function escrowedTokensOf(address safe) external view returns (address[] memory);
    function forcedDebtUsd(address safe) external view returns (uint256);
    function getIncomingMode(address safe) external view returns (Mode);
    function getMode(address safe) external view returns (Mode);
    function getParams() external view returns (Params memory);
    function getPendingTokenConfig(address token) external view returns (PendingTokenConfig memory);
    function getPendingWithdrawal(address safe) external view returns (PendingWithdrawal memory);
    function getPriceUsd(address token) external view returns (uint256 price, bool usable, bool inBand);
    function getTokenConfig(address token) external view returns (TokenConfig memory);
    function healthFactor(address safe) external view returns (uint256);
    function incomingModeStartTime(address safe) external view returns (uint64);
    function interestIndex() external view returns (uint256);
    function isAuthorized(address user, bytes4 functionSig) external view returns (bool);
    function isLegacyEnabledOn(address safe) external view returns (bool);
    function isModuleEnabledOn(address safe) external view returns (bool);
    function isPaused() external view returns (bool);
    function isRegistered(address safe) external view returns (bool);
    function lastAccrualTimestamp() external view returns (uint64);
    function limitsWaiveAt() external view returns (uint64);
    function limitsWaived(address safe) external view returns (bool);
    function liquidationsPaused() external view returns (bool);
    function maxCanSpendUsd(address safe) external view returns (uint256);
    function maxEscrowedTokens() external view returns (uint8);
    function owner() external view returns (address);
    function paramChangeDelayReadyAt() external view returns (uint64);
    function pendingOwner() external view returns (address);
    function pendingParamChangeDelay() external view returns (uint64);
    function positionValue(address safe) external view returns (uint256 powerUsd, uint256 capacityUsd, bool fullyPriced);
    function priceProvider() external view returns (ISolidPriceProviderV2);
    function registerSafe(uint256 dailyLimitUsd, uint256 monthlyLimitUsd, int256 timezoneOffset) external;
    function repayTender(address token) external view returns (bool);
    function requestCollateralWithdrawal(address token, uint256 amount) external;
    function requestSpendingLimitIncrease(uint256 dailyLimitUsd, uint256 monthlyLimitUsd) external;
    function reversalConsumed(address safe, bytes32 reversalId) external view returns (bool);
    function safeLimitsWaiveAt(address safe) external view returns (uint64);
    function safePaused(address safe) external view returns (bool);
    function setMode(Mode mode) external;
    function tokenPaused(address token) external view returns (bool);
    function totalCollateral(address token) external view returns (uint256);
    function totalDebtUsd() external view returns (uint256);
    function totalNormalizedDebt() external view returns (uint256);
    function unhealthySince(address safe) external view returns (uint64);
}
