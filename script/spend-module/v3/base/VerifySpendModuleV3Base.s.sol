// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {RolesAuthority} from "@solmate/auth/authorities/RolesAuthority.sol";

import {SolidCashModuleV3} from "src/spend-module/v3/SolidCashModuleV3.sol";
import {SolidCashModuleV3Setters} from "src/spend-module/v3/SolidCashModuleV3Setters.sol";
import {SolidCashModuleV3Accounts} from "src/spend-module/v3/SolidCashModuleV3Accounts.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {SolidSpendLensV3} from "src/spend-module/v3/SolidSpendLensV3.sol";
import {SolidRoleRevoker} from "src/spend-module/v3/SolidRoleRevoker.sol";
import {SolidLiquidatorV3} from "src/spend-module/v3/SolidLiquidatorV3.sol";

import {ISolidCashModuleV2Config, SpendModuleV3Base} from "./SpendModuleV3Base.sol";

/**
 * @title VerifySpendModuleV3Base
 * @notice Read-only: checks the LIVE Base v3 deployment against everything it must be, using the
 *         same checks the deploy script ran on its simulation. Run it right after the broadcast.
 *
 * @dev The deploy script's own check runs inside forge's simulation, so it proves what the script
 *      intended, not what landed. This reads the recorded addresses and asks the chain.
 *
 *        forge script script/spend-module/v3/base/VerifySpendModuleV3Base.s.sol --rpc-url base -vvv
 *
 *      Env: optional V3_DEPLOYMENT_JSON (default `deployments/addresses/Base/SpendModuleV3.json`).
 *      QA deployments are recorded with their flag and verified against their own stated values.
 */
contract VerifySpendModuleV3Base is SpendModuleV3Base {
    function run() external {
        require(block.chainid == BASE_CHAIN_ID, "Base (8453) only");
        string memory json =
            vm.readFile(vm.envOr("V3_DEPLOYMENT_JSON", string("deployments/addresses/Base/SpendModuleV3.json")));

        d.authority = RolesAuthority(vm.parseJsonAddress(json, ".RolesAuthority"));
        d.revoker = SolidRoleRevoker(vm.parseJsonAddress(json, ".SolidRoleRevoker"));
        d.accounts = SolidCashModuleV3Accounts(vm.parseJsonAddress(json, ".SolidCashModuleV3Accounts"));
        d.setters = SolidCashModuleV3Setters(vm.parseJsonAddress(json, ".SolidCashModuleV3Setters"));
        d.coreImpl = SolidCashModuleV3(vm.parseJsonAddress(json, ".SolidCashModuleV3Implementation"));
        d.module = ISolidCashModuleV3(vm.parseJsonAddress(json, ".SolidCashModuleV3"));
        d.liquidator = SolidLiquidatorV3(vm.parseJsonAddress(json, ".SolidLiquidator"));
        d.lens = SolidSpendLensV3(vm.parseJsonAddress(json, ".SolidSpendLensV3"));
        d.ownerTimelock = vm.parseJsonAddress(json, ".OwnerTimelock");
        d.paramsTimelock = vm.parseJsonAddress(json, ".ParamsTimelock");
        d.guardian = vm.parseJsonAddress(json, ".Guardian");
        d.spender = vm.parseJsonAddress(json, ".Spender");
        d.creditSpender = vm.parseJsonAddress(json, ".CreditSpender");
        d.liquidationOperator = vm.parseJsonAddress(json, ".LiquidationOperator");
        d.deployer = vm.parseJsonAddress(json, ".Deployer");
        d.v2 = ISolidCashModuleV2Config(vm.parseJsonAddress(json, ".Predecessor"));
        d.v1Module = vm.parseJsonAddress(json, ".V1Module");
        d.v3MaxGlobalDebtUsd = vm.parseJsonUint(json, ".V3MaxGlobalDebtUsd");
        d.qa = vm.parseJsonBool(json, ".QaDeployment");
        d.treasury = vm.parseJsonAddress(json, ".SettlementTreasury");
        d.priceProvider = d.v2.priceProvider();

        // The record itself is checked against the pins, so an edited file cannot vouch for itself.
        require(d.treasury == d.v2.settlementTreasury(), "recorded treasury is not v2's");
        _requirePins();

        // The live core answers on chain what forge cannot compute locally.
        _verify(address(d.module));
    }
}
