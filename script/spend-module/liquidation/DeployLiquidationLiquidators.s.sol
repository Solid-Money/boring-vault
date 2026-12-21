// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {VmSafe} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";

import {SolidLiquidator} from "src/spend-module/v2/SolidLiquidator.sol";
import {SolidLiquidatorV3} from "src/spend-module/v3/SolidLiquidatorV3.sol";

import {ILiquidatorView, LiquidationPhase0Config} from "./LiquidationPhase0Config.sol";

/**
 * @title DeployLiquidationLiquidators
 * @notice Phase 0, step 1: deploys one liquidator per cash core on this chain, each paying
 *         everything it seizes (and any float it is left holding) to the Liquidation Safe.
 *
 * @dev The contracts are the deployed ones, unchanged. Only the `settlementTreasury` argument
 *      differs from the originals: the Liquidation Safe, not the cores' treasury EOA. Their NatSpec
 *      says it "must equal the module's own settlementTreasury"; the constructor does not enforce
 *      that. The service needs it to differ: the repayment leg still goes to the core's treasury
 *      (immutable in the core), and only the seized collateral comes to the Safe.
 *
 *      Owner and authority are the core's own, read from the chain: the owner Safe on v2, the 48h
 *      timelock on v3. Nothing can liquidate through a new liquidator until the role batch
 *      (`LiquidationPhase0Roles`) is signed, so deploying is safe to do ahead.
 *
 *        LIQUIDATION_SAFE=0x… forge script script/spend-module/liquidation/DeployLiquidationLiquidators.s.sol \
 *          --rpc-url fuse --broadcast --account <keystore> --slow -vvv
 *        LIQUIDATION_SAFE=0x… forge script … --rpc-url base --broadcast --account <keystore> --slow -vvv
 *
 *      Drop `--broadcast` for a dry run first. Fuse deploys one liquidator, Base two (v2 and v3).
 *      Writes deployments/addresses/<Fuse|Base>/LiquidationPhase0.json, which the role script reads.
 *
 *      **The deployer 0x3B69 also relays prod solver transactions.** If you deploy from it, pause
 *      the solver first, and never `--resume` after a nonce race. Any funded EOA can deploy: it
 *      gets no role and owns nothing afterwards.
 */
contract DeployLiquidationLiquidators is LiquidationPhase0Config {
    function run() external {
        address safe = vm.envAddress("LIQUIDATION_SAFE");
        Core[] memory cores = _cores();

        vm.startBroadcast();
        (,, address deployer) = vm.readCallers();
        _checkLiquidationSafe(safe, deployer);

        console.log("Chain:            %s", _chainName());
        console.log("Deployer:         %s", deployer);
        console.log("Liquidation Safe: %s", safe);

        address[] memory liquidators = new address[](cores.length);
        for (uint256 i = 0; i < cores.length; ++i) {
            Core memory c = cores[i];
            liquidators[i] = c.v3
                ? address(new SolidLiquidatorV3(c.governor, c.authority, c.core, safe))
                : address(new SolidLiquidator(c.governor, c.authority, c.core, safe));
        }
        vm.stopBroadcast();

        string memory key = "liquidationPhase0";
        vm.serializeAddress(key, "LiquidationSafe", safe);
        string memory json;
        for (uint256 i = 0; i < cores.length; ++i) {
            Core memory c = cores[i];
            ILiquidatorView l = ILiquidatorView(liquidators[i]);
            require(l.module() == c.core, "liquidator: module");
            require(l.settlementTreasury() == safe, "liquidator: treasury");
            require(l.owner() == c.governor, "liquidator: owner");
            require(l.authority() == c.authority, "liquidator: authority");
            console.log("  %s liquidator: %s", c.key, liquidators[i]);
            json = vm.serializeAddress(key, c.jsonKey, liquidators[i]);
        }
        // Only a real deployment is recorded: a dry run must not leave an address that has no code.
        if (_broadcasting()) {
            vm.writeJson(json, _addressesFile());
            console.log("\nwrote %s", _addressesFile());
        } else {
            console.log("\ndry run: nothing written. Add --broadcast to deploy.");
        }
    }

    function _broadcasting() private view returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume);
    }
}
