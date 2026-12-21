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
 *
 * V2 also sanitizes `adapterParams`. V1 left it free, but LayerZero v1 adapter params version 2
 * carries an airdrop (`nativeForDst` to `addressOnDst` on the destination chain) that the vault
 * pays for in `msg.value`, so a strategist key could pay any address out of the vault, about 0.05
 * ETH a call on Fuse -> Base. V2 accepts only:
 *  - empty adapter params (the bridge's defaults, no airdrop), or
 *  - version 1, `abi.encodePacked(uint16(1), uint256(gas))`, with gas at most MAX_DST_GAS, so the
 *    fee cannot be inflated without bound either.
 * Anything else reverts.
 *
 * Inherits BaseDecoderAndSanitizer for the approve and claimFees leaves.
 */
contract SolidSoFuseDecoderAndSanitizerV2 is BaseDecoderAndSanitizer {
    error SolidSoFuseDecoderAndSanitizer__AdapterParamsNotAllowed();
    error SolidSoFuseDecoderAndSanitizer__DstGasTooHigh(uint256 gas);

    /// @notice Highest destination gas a bridge may ask for: 4x the bridges' 250k minimum.
    uint256 public constant MAX_DST_GAS = 1_000_000;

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
        bytes calldata adapterParams
    ) external pure returns (bytes memory addressesFound) {
        _checkAdapterParams(adapterParams);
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
        bytes calldata adapterParams
    ) external pure returns (bytes memory addressesFound) {
        _checkAdapterParams(adapterParams);
        addressesFound = abi.encodePacked(
            localToken,
            address(uint160(remoteChainId)),
            to,
            address(uint160(unwrapWeth ? 1 : 0)),
            callParams.refundAddress,
            callParams.zroPaymentAddress
        );
    }

    /// @dev Empty, or version 1 (2-byte version + 32-byte gas) with gas <= MAX_DST_GAS.
    function _checkAdapterParams(bytes calldata adapterParams) internal pure {
        if (adapterParams.length == 0) return;
        if (adapterParams.length != 34 || uint16(bytes2(adapterParams[0:2])) != 1) {
            revert SolidSoFuseDecoderAndSanitizer__AdapterParamsNotAllowed();
        }
        uint256 gas = uint256(bytes32(adapterParams[2:34]));
        if (gas > MAX_DST_GAS) revert SolidSoFuseDecoderAndSanitizer__DstGasTooHigh(gas);
    }
}
