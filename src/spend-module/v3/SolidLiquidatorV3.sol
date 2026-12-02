// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Auth, Authority} from "@solmate/auth/Auth.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @dev The one function of the cash core this contract exists to reach.
interface ISolidCashLiquidation {
    function liquidate(address safe, address repayToken, uint256 repayAmountUsd, address collateralToken) external;
}

/**
 * @title SolidLiquidatorV3
 * @notice The only address permitted to liquidate positions on `SolidCashModuleV3`, and a contract
 *         that cannot keep what it seizes: everything it receives goes to the immutable settlement
 *         treasury in the same transaction.
 *
 * @dev v2's `SolidLiquidator` with one change: **`sweep` is no longer permissionless.** See that
 *      contract for why liquidation runs through a forwarding contract at all (`bookForcedSpend` can
 *      create debt with no collateral behind it, so a liquidation must never pay whoever triggered
 *      it).
 *
 *      **Why `sweep` is gated.** v2 left it open on the reasoning that its destination is fixed, so
 *      no call to it could help an attacker. Two things make that false:
 *
 *        - The float is what a liquidation repays with, and `liquidate` reverts without one. Anyone
 *          who could empty it could stop every liquidation for the price of a transaction, each
 *          time it was refilled, and a borrower whose position is about to be liquidated has
 *          every reason to.
 *        - A rise in the treasury's balance is what the sealed v2 core takes as proof that a Safe
 *          paid. Solid's own float arriving there at a moment someone else chooses is exactly the
 *          kind of inflow that proof cannot tell from a payment.
 *
 *      So moving the float is a decision, and it belongs to the operator that runs liquidations and
 *      to the owner. The destination is still immutable: neither can send a token anywhere else.
 */
contract SolidLiquidatorV3 is Auth, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice The cash core. Immutable, so the target is never a parameter.
    address public immutable module;

    /// @notice Where every token this contract touches ends up. The core's own settlement address.
    address public immutable settlementTreasury;

    error InvalidInput();

    event Liquidated(
        address indexed safe,
        address indexed collateralToken,
        address indexed repayToken,
        uint256 repayAmountUsd,
        uint256 seizedSweptToTreasury
    );
    event Swept(address indexed token, uint256 amount);

    /**
     * @param _owner The 48h timelock. Also the core's owner
     * @param _authority The core's `RolesAuthority`, granting the operator `liquidate` and `sweep`
     * @param _module The `SolidCashModuleV3` proxy
     * @param _settlementTreasury Must equal the core's own `settlementTreasury`
     */
    constructor(address _owner, address _authority, address _module, address _settlementTreasury)
        Auth(_owner, Authority(_authority))
    {
        if (_owner == address(0) || _module == address(0) || _settlementTreasury == address(0)) revert InvalidInput();

        module = _module;
        settlementTreasury = _settlementTreasury;
    }

    /**
     * @notice Liquidates one position and forwards everything seized to the treasury.
     * @dev Operator only, a key held by neither spender. Every eligibility rule lives in the core,
     *      so this contract can only act on a position the core already considers liquidatable.
     *
     *      The approval covers the balance held here and is reset to zero in the same call, so no
     *      standing allowance survives. When the collateral and the repay token are the same asset,
     *      sweeping the collateral returns the float too, which is the conservative direction.
     * @param safe The position to liquidate
     * @param repayToken Token to repay with. Must be listed and unpaused on the core, and held here
     * @param repayAmountUsd USD of debt to retire, clamped by the core's close factor
     * @param collateralToken Collateral to seize
     */
    function liquidate(address safe, address repayToken, uint256 repayAmountUsd, address collateralToken)
        external
        requiresAuth
        nonReentrant
    {
        uint256 float = IERC20(repayToken).balanceOf(address(this));
        if (float == 0) revert InvalidInput();

        IERC20(repayToken).forceApprove(module, float);
        ISolidCashLiquidation(module).liquidate(safe, repayToken, repayAmountUsd, collateralToken);
        IERC20(repayToken).forceApprove(module, 0);

        uint256 swept = _sweep(collateralToken);

        emit Liquidated(safe, collateralToken, repayToken, repayAmountUsd, swept);
    }

    /**
     * @notice Sends this contract's whole balance of `token` to the settlement treasury.
     * @dev Operator or owner only; see the contract header. How the float is returned and how a
     *      stray transfer is cleared.
     */
    function sweep(address token) external requiresAuth nonReentrant returns (uint256) {
        return _sweep(token);
    }

    function _sweep(address token) private returns (uint256 balance) {
        balance = IERC20(token).balanceOf(address(this));
        if (balance != 0) {
            IERC20(token).safeTransfer(settlementTreasury, balance);
            emit Swept(token, balance);
        }
    }
}
