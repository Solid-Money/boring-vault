// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {SpendingLimit} from "../../libraries/SpendingLimitLib.sol";
import {Mode, PendingWithdrawal} from "../../v2/SolidCashTypes.sol";

/**
 * @notice The slice of `SolidCashModuleV2` that `SolidCashModuleV3` reads: to carry a migrating
 *         Safe's state over at registration, and to honour v2's pauses and bookings afterwards.
 * @dev Every selector here was probed against the live Base core (`0x47A5e832…AD98`) and returns
 *      exactly these shapes; `applicableSpendingLimit` and `getPendingWithdrawal` reach v2's setters
 *      half through its fallback. `isPaused` and `booked` are public state getters on the core
 *      (`booked`'s sixth word is `exists`). v2 is sealed, so this interface cannot drift.
 */
interface ISolidCashModuleV2Predecessor {
    function isRegistered(address safe) external view returns (bool);
    function getMode(address safe) external view returns (Mode);
    function getIncomingMode(address safe) external view returns (Mode);
    function incomingModeStartTime(address safe) external view returns (uint64);
    function debtUsd(address safe) external view returns (uint256);
    function isPaused() external view returns (bool);
    function safePaused(address safe) external view returns (bool);
    function booked(address safe, bytes32 txId)
        external
        view
        returns (uint72 originalUsd, uint72 bookedUsd, uint72 reversedUsd, bool isCredit, bool isForced, bool exists);
    function getPendingWithdrawal(address safe) external view returns (PendingWithdrawal memory);
    function applicableSpendingLimit(address safe) external view returns (SpendingLimit memory);

    /**
     * @dev Never called to withdraw anything: v3 calls it for ITSELF, which has no withdrawal armed
     *      on v2, to learn whether v2's reentrancy guard is held (`_requirePredecessorIdle`). The
     *      guard runs before anything else in it, so the revert names the state: `NoPendingWithdrawal`
     *      (`0x9121b84f`) when v2 is idle, `ReentrancyGuardReentrantCall` when it is mid-call.
     */
    function processCollateralWithdrawal(address safe) external;
}
