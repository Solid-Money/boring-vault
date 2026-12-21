// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {BaseDecoderAndSanitizer} from "src/base/DecodersAndSanitizers/BaseDecoderAndSanitizer.sol";

/**
 * @notice soFUSE: moves FUSE between the Fuse and Base vaults over Fuse's own LayerZero v1 token
 *         bridge (github.com/fuseio/bridge-v2-contracts), the bridge that mints FUSE on Base.
 *
 *  - Fuse: OriginalTokenBridge 0x6911…5651 locks WFUSE and has Base (v1 chain 184) as its only
 *    remote. `bridge(token, amountLD, to, callParams, adapterParams)`.
 *  - Base: WrappedTokenBridge 0x6041…F522 burns Base FUSE and releases WFUSE on Fuse (v1 chain
 *    138). `bridge(localToken, remoteChainId, amount, to, unwrapWeth, callParams, adapterParams)`.
 *
 * Both are payable: the LayerZero fee is the call's value, in native FUSE on Fuse and ETH on Base.
 * The leaves pin the token, the recipient (the other chain's vault), the refund address and the ZRO
 * payment address, and on Base the remote chain and whether WFUSE is unwrapped on arrival.
 * adapterParams only sets the destination gas, so it is left free.
 *
 * Inherits BaseDecoderAndSanitizer for the approve and claimFees leaves.
 */
contract SolidSoFuseDecoderAndSanitizer is BaseDecoderAndSanitizer {
    /// @dev LzLib.CallParams in bridge-v2-contracts.
    struct CallParams {
        address payable refundAddress;
        address zroPaymentAddress;
    }

    /// @notice OriginalTokenBridge.bridge on Fuse.
    function bridge(
        address token,
        uint256, /*amountLD*/
        address to,
        CallParams calldata callParams,
        bytes calldata /*adapterParams*/
    ) external pure returns (bytes memory addressesFound) {
        addressesFound = abi.encodePacked(token, to, callParams.refundAddress, callParams.zroPaymentAddress);
    }

    /// @notice WrappedTokenBridge.bridge on Base (and the other remote chains).
    function bridge(
        address localToken,
        uint16 remoteChainId,
        uint256, /*amount*/
        address to,
        bool unwrapWeth,
        CallParams calldata callParams,
        bytes calldata /*adapterParams*/
    ) external pure returns (bytes memory addressesFound) {
        addressesFound = abi.encodePacked(
            localToken,
            address(uint160(remoteChainId)),
            to,
            address(uint160(unwrapWeth ? 1 : 0)),
            callParams.refundAddress,
            callParams.zroPaymentAddress
        );
    }
}
