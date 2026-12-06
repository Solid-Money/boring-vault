// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {VmSafe} from "forge-std/Vm.sol";

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {DeploySpendModuleV3Base} from "./DeploySpendModuleV3Base.s.sol";

/**
 * @title RehearseSpendModuleV3Base
 * @notice A full dry run of `DeploySpendModuleV3Base` on a Base fork, before the real timelocks
 *         exist: throwaway 48h and 8h timelocks are created locally (self-administered, no council:
 *         the deploy only checks their delays and that the guardian cannot cancel), stand-in keys
 *         fill any role the caller did not set, and the real deploy script then runs and checks
 *         itself. Simulation only: it refuses to broadcast.
 *
 *        forge script script/spend-module/v3/base/RehearseSpendModuleV3Base.s.sol \
 *          --rpc-url base --sender <deployer> --slow --skip-simulation -vvv
 *
 *      Any real value set in the environment (keys, PREDECESSOR, V3_MAX_GLOBAL_DEBT_USD) is used
 *      as is; the timelocks are always the throwaway ones.
 */
contract RehearseSpendModuleV3Base is DeploySpendModuleV3Base {
    function run() public override {
        require(!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast), "rehearsal only: never broadcast");

        vm.setEnv("OWNER_TIMELOCK", vm.toString(address(_timelock(48 hours, _standIn("upgradeSafe")))));
        vm.setEnv("PARAMS_TIMELOCK", vm.toString(address(_timelock(8 hours, _standIn("paramsSafe")))));
        _default("GUARDIAN", _standIn("guardian"));
        _default("SPENDER", _standIn("spender"));
        _default("CREDIT_SPENDER", _standIn("creditSpender"));
        _default("LIQUIDATION_OPERATOR", _standIn("liquidationOperator"));
        _default("PREDECESSOR", BASE_V2_CORE);
        if (vm.envOr("V3_MAX_GLOBAL_DEBT_USD", uint256(0)) == 0) {
            vm.setEnv("V3_MAX_GLOBAL_DEBT_USD", "100000000000"); // $100k, a placeholder share
        }

        super.run();
    }

    function _timelock(uint256 delay, address safe) private returns (TimelockController) {
        address[] memory members = new address[](1);
        members[0] = safe;
        return new TimelockController(delay, members, members, address(0));
    }

    function _default(string memory name, address value) private {
        if (vm.envOr(name, address(0)) == address(0)) vm.setEnv(name, vm.toString(value));
    }

    function _standIn(string memory name) private pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked("rehearsal.", name)))));
    }
}
