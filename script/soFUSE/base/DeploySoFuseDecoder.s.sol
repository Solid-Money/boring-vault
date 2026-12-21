// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import "forge-std/Script.sol";
import {SolidSoFuseDecoderAndSanitizerV2} from "src/base/DecodersAndSanitizers/Solid/SolidSoFuseDecoderAndSanitizerV2.sol";
import {SoFuseBaseConfig} from "./SoFuseBaseConfig.sol";

/**
 * Deploys SolidSoFuseDecoderAndSanitizerV2 (adapterParams sanitized; see SoFuseBaseConfig.DECODER_V1) through the CREATE2 factory with DECODER_SALT, on Fuse and on
 * Base. The address depends only on the salt and this build's bytecode (solc metadata covers every
 * imported source and the remappings), so predict it from the checkout that deploys, then put that
 * address into the backend before building the roots. Any account can send it.
 *
 *   PREDICT_ONLY=1 forge script script/soFUSE/base/DeploySoFuseDecoder.s.sol --rpc-url base
 *   forge script script/soFUSE/base/DeploySoFuseDecoder.s.sol --rpc-url fuse --private-key $PRIVATE_KEY --broadcast
 *   forge script script/soFUSE/base/DeploySoFuseDecoder.s.sol --rpc-url base --private-key $PRIVATE_KEY --broadcast
 */
contract DeploySoFuseDecoder is Script, SoFuseBaseConfig {
    function run() external {
        require(block.chainid == BASE_CHAIN_ID || block.chainid == FUSE_CHAIN_ID, "Run on Fuse or Base");
        bytes memory initCode = type(SolidSoFuseDecoderAndSanitizerV2).creationCode;
        address predicted = vm.computeCreate2Address(DECODER_SALT, keccak256(initCode), CREATE2_FACTORY);
        console.log("SolidSoFuseDecoderAndSanitizerV2", predicted);
        console.log("init code hash");
        console.logBytes32(keccak256(initCode));

        if (vm.envOr("PREDICT_ONLY", false)) return;
        if (predicted.code.length != 0) {
            console.log("already deployed on chain", block.chainid);
            return;
        }

        vm.startBroadcast();
        (bool ok,) = CREATE2_FACTORY.call(abi.encodePacked(DECODER_SALT, initCode));
        vm.stopBroadcast();
        require(ok && predicted.code.length != 0, "CREATE2 deploy failed");
        console.log("deployed on chain", block.chainid);
    }
}
