// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import "forge-std/Script.sol";
import {LayerZeroTeller} from "src/base/Roles/CrossChain/Bridges/LayerZero/LayerZeroTeller.sol";
import {SoFuseBaseConfig, ILayerZeroEndpointConfig} from "./SoFuseBaseConfig.sol";

interface Auth {
    function owner() external view returns (address);
    function transferOwnership(address newOwner) external;
}

/**
 * Hands the Base soFUSE contracts to the Base Safe: the teller's LayerZero delegate first (a delegate
 * can change DVNs and so forge share mints), then ownership of all seven contracts. Run it once
 * `sofuse-base.sh check` passes. After it, the deployer has no access on Base.
 *
 *   forge script script/soFUSE/base/HandoverSoFuseBase.s.sol --rpc-url base --private-key $PRIVATE_KEY --broadcast --slow
 */
contract HandoverSoFuseBase is Script, SoFuseBaseConfig {
    function run() external {
        require(block.chainid == BASE_CHAIN_ID, "Run on Base");
        string memory json = vm.readFile(vm.envOr("SOFUSE_RECORD", RECORD));
        address[7] memory owned = [
            vm.parseJsonAddress(json, ".RolesAuthority"),
            vm.parseJsonAddress(json, ".BoringVault"),
            vm.parseJsonAddress(json, ".Accountant"),
            vm.parseJsonAddress(json, ".LayerZeroTeller"),
            vm.parseJsonAddress(json, ".Manager"),
            vm.parseJsonAddress(json, ".BoringQueue"),
            vm.parseJsonAddress(json, ".BoringSolver")
        ];
        address teller = owned[3];
        ILayerZeroEndpointConfig endpoint = ILayerZeroEndpointConfig(LZ_ENDPOINT);

        vm.startBroadcast();
        require(msg.sender == DEPLOYER, "Broadcast from the soFUSE deployer 0x3B69");
        if (endpoint.delegates(teller) != BASE_SAFE) LayerZeroTeller(payable(teller)).setDelegate(BASE_SAFE);
        for (uint256 i; i < owned.length; i++) {
            if (Auth(owned[i]).owner() == DEPLOYER) Auth(owned[i]).transferOwnership(BASE_SAFE);
        }
        vm.stopBroadcast();

        require(endpoint.delegates(teller) == BASE_SAFE, "Delegate not handed over");
        for (uint256 i; i < owned.length; i++) {
            require(Auth(owned[i]).owner() == BASE_SAFE, "Ownership not handed over");
        }
        console.log("Base soFUSE: delegate and ownership now with the Base Safe", BASE_SAFE);
    }
}
