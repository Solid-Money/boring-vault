// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {console} from "forge-std/console.sol";
import {RolesAuthority} from "@solmate/auth/authorities/RolesAuthority.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {SolidLiquidator} from "src/spend-module/v2/SolidLiquidator.sol";

import {ILiquidatorView, LiquidationPhase0Config} from "./LiquidationPhase0Config.sol";

/**
 * @title LiquidationPhase0Roles
 * @notice Phase 0, step 2: builds the owner-Safe batches that wire the new liquidators in.
 *
 * @dev Nothing here is broadcast. The script reads the liquidators the deploy script recorded,
 *      simulates every batch on a fork exactly as the signers will run it, checks the end state the
 *      liquidation service's readiness check looks for, and writes Safe Transaction Builder files:
 *
 *        LIQUIDATION_SAFE=0x… forge script script/spend-module/liquidation/LiquidationPhase0Roles.s.sol --rpc-url fuse
 *        LIQUIDATION_SAFE=0x… forge script script/spend-module/liquidation/LiquidationPhase0Roles.s.sol --rpc-url base
 *
 *      Per core, on the core's own authority:
 *        setUserRole(liquidator, LIQUIDATOR_ROLE 4)                        the core accepts it
 *        setRoleCapability(OPERATOR 5, liquidator, liquidate)               the operator may drive it
 *        setRoleCapability(OPERATOR 5, liquidator, sweep)          v3 only, sweep is gated there
 *        setUserRole(Liquidation Safe, OPERATOR 5)                          the Safe is the operator
 *      Role 4's capability on the core's `liquidate` already exists (granted at deployment).
 *
 *      Files:
 *        fuse-cash-liquidation-phase0-roles.json           Fuse owner Safe 0xBA30: effective at once
 *        base-cash-liquidation-phase0-roles.json           Base owner Safe 0x5Eb1: v2 grants (at once)
 *                                                           + v3 grants scheduled on the 48h timelock
 *        base-cash-v3-liquidation-phase0-roles-execute.json 0x5Eb1 again, 48h later: executes them
 *
 *      Deliberately not here: revoking role 5 from the hot EOAs (0x3B69 on both v2 cores, 0xA270 on
 *      v3) and role 4 from the old liquidators. Do that once a first liquidation has gone through
 *      the Safe.
 */
contract LiquidationPhase0Roles is LiquidationPhase0Config {
    /// @dev Fixed, so the execute file matches the schedule file. Scheduling twice reverts.
    bytes32 internal constant SALT = keccak256("solid-cash-liquidation-phase0-roles-v1");

    struct Call {
        address to;
        bytes data;
    }

    Call[] internal batch;
    Call[] internal executeBatch;

    address internal safe;
    /// @dev Read before the simulation warps time past the v3 delay.
    uint256 internal createdAt;

    function run() external {
        safe = vm.envAddress("LIQUIDATION_SAFE");
        createdAt = block.timestamp;
        Core[] memory cores = _cores();
        _checkLiquidationSafe(safe, address(0));

        string memory recorded = vm.readFile(_addressesFile());
        require(
            vm.parseJsonAddress(recorded, ".LiquidationSafe") == safe,
            "LIQUIDATION_SAFE differs from the one the liquidators were deployed for"
        );

        for (uint256 i = 0; i < cores.length; ++i) {
            Core memory c = cores[i];
            address liquidator = vm.parseJsonAddress(recorded, string.concat(".", c.jsonKey));
            _checkLiquidator(c, liquidator);
            if (c.v3) {
                _scheduleV3(c, liquidator);
            } else {
                _grantNow(c, liquidator);
            }
        }

        _simulate(cores, recorded);

        if (block.chainid == FUSE_CHAIN_ID) {
            _write(
                "deployments/safe-batches/fuse-cash-liquidation-phase0-roles.json",
                "Fuse cash: liquidation phase 0 roles",
                "Cash v2 Fuse: the new liquidator gets role 4 on the core; role 5 may call its liquidate; the Liquidation Safe gets role 5.",
                FUSE_OWNER_SAFE,
                batch
            );
        } else {
            _write(
                "deployments/safe-batches/base-cash-liquidation-phase0-roles.json",
                "Base cash: liquidation phase 0 roles (v2 now, v3 scheduled)",
                "Cash v2 Base: new liquidator gets role 4, role 5 may call its liquidate, Liquidation Safe gets role 5. Cash v3: the same plus sweep, scheduled on the 48h timelock 0x5798; execute with base-cash-v3-liquidation-phase0-roles-execute.json once it is ready.",
                BASE_OWNER_SAFE,
                batch
            );
            _write(
                "deployments/safe-batches/base-cash-v3-liquidation-phase0-roles-execute.json",
                "Base cash v3: execute the liquidation phase 0 roles (48h after scheduling)",
                "Executes the batch base-cash-liquidation-phase0-roles.json scheduled on the 48h timelock 0x5798: role 4 for the v3 liquidator, role 5 for the Liquidation Safe on its liquidate and sweep.",
                BASE_OWNER_SAFE,
                executeBatch
            );
        }
    }

    function _checkLiquidator(Core memory c, address liquidator) private view {
        require(liquidator.code.length != 0, string.concat(c.key, ": liquidator has no code"));
        ILiquidatorView l = ILiquidatorView(liquidator);
        require(l.module() == c.core, string.concat(c.key, ": liquidator serves another core"));
        require(l.settlementTreasury() == safe, string.concat(c.key, ": liquidator pays somewhere else"));
        require(l.owner() == c.governor, string.concat(c.key, ": liquidator owner"));
        require(l.authority() == c.authority, string.concat(c.key, ": liquidator authority"));
    }

    function _roleCalls(Core memory c, address liquidator) private view returns (bytes[] memory payloads) {
        payloads = new bytes[](c.v3 ? 4 : 3);
        payloads[0] = abi.encodeCall(RolesAuthority.setUserRole, (liquidator, LIQUIDATOR_ROLE, true));
        payloads[1] =
            abi.encodeCall(RolesAuthority.setRoleCapability, (LIQUIDATION_OPERATOR_ROLE, liquidator, LIQUIDATE, true));
        if (c.v3) {
            payloads[2] =
                abi.encodeCall(RolesAuthority.setRoleCapability, (LIQUIDATION_OPERATOR_ROLE, liquidator, SWEEP, true));
        }
        payloads[payloads.length - 1] =
            abi.encodeCall(RolesAuthority.setUserRole, (safe, LIQUIDATION_OPERATOR_ROLE, true));
    }

    function _grantNow(Core memory c, address liquidator) private {
        bytes[] memory payloads = _roleCalls(c, liquidator);
        for (uint256 i = 0; i < payloads.length; ++i) {
            batch.push(Call(c.authority, payloads[i]));
        }
    }

    function _scheduleV3(Core memory c, address liquidator) private {
        TimelockController timelock = TimelockController(payable(c.governor));
        require(timelock.hasRole(timelock.PROPOSER_ROLE(), BASE_OWNER_SAFE), "0x5Eb1 is no longer the v3 proposer");
        require(timelock.hasRole(timelock.EXECUTOR_ROLE(), BASE_OWNER_SAFE), "0x5Eb1 is no longer the v3 executor");
        uint256 delay = timelock.getMinDelay();
        require(delay >= 48 hours, "v3 timelock delay below 48h");

        bytes[] memory payloads = _roleCalls(c, liquidator);
        address[] memory targets = new address[](payloads.length);
        uint256[] memory values = new uint256[](payloads.length);
        for (uint256 i = 0; i < payloads.length; ++i) {
            targets[i] = c.authority;
        }
        require(
            !timelock.isOperation(timelock.hashOperationBatch(targets, values, payloads, bytes32(0), SALT)),
            "these v3 grants are already scheduled"
        );
        batch.push(
            Call(
                address(timelock),
                abi.encodeCall(TimelockController.scheduleBatch, (targets, values, payloads, bytes32(0), SALT, delay))
            )
        );
        executeBatch.push(
            Call(
                address(timelock),
                abi.encodeCall(TimelockController.executeBatch, (targets, values, payloads, bytes32(0), SALT))
            )
        );
        console.log("v3: scheduled with a %s h delay", delay / 1 hours);
    }

    function _simulate(Core[] memory cores, string memory recorded) private {
        console.log("\n=== simulating as the owner Safe ===");
        address signer = block.chainid == FUSE_CHAIN_ID ? FUSE_OWNER_SAFE : BASE_OWNER_SAFE;
        _run(signer, batch);
        if (executeBatch.length != 0) {
            vm.warp(block.timestamp + TimelockController(payable(BASE_V3_OWNER_TIMELOCK)).getMinDelay());
            _run(signer, executeBatch);
        }

        console.log("\n=== end state: what the liquidation service's readiness check reads ===");
        for (uint256 i = 0; i < cores.length; ++i) {
            Core memory c = cores[i];
            address liquidator = vm.parseJsonAddress(recorded, string.concat(".", c.jsonKey));
            RolesAuthority a = RolesAuthority(c.authority);
            require(a.canCall(liquidator, c.core, LIQUIDATE), string.concat(c.key, ": core refuses the liquidator"));
            require(a.canCall(safe, liquidator, LIQUIDATE), string.concat(c.key, ": Safe cannot liquidate"));
            if (c.v3) require(a.canCall(safe, liquidator, SWEEP), string.concat(c.key, ": Safe cannot sweep"));

            // Through the liquidator itself: auth passes, then it stops on the empty float.
            vm.prank(safe);
            address repay = _repayToken();
            try SolidLiquidator(liquidator).liquidate(address(1), repay, 1, repay) {
                revert(string.concat(c.key, ": liquidate with no float did not revert"));
            } catch (bytes memory reason) {
                require(
                    bytes4(reason) == SolidLiquidator.InvalidInput.selector,
                    string.concat(c.key, ": the Safe's liquidate failed before the float check (auth?)")
                );
            }
            if (c.v3) {
                vm.prank(safe);
                SolidLiquidator(liquidator).sweep(repay);
            }
            console.log("  %s ready: liquidator %s", c.key, liquidator);
        }
    }

    /// @dev The service's repay token: USDC.e on Fuse, USDC on Base. The Safe holds no float yet.
    function _repayToken() private view returns (address) {
        return block.chainid == FUSE_CHAIN_ID
            ? 0xc6Bc407706B7140EE8Eef2f86F9504651b63e7f9
            : 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    }

    function _run(address signer, Call[] storage calls) private {
        vm.startPrank(signer);
        for (uint256 i = 0; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = calls[i].to.call(calls[i].data);
            if (!ok) {
                console.log("call %s reverted, target", i, calls[i].to);
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        vm.stopPrank();
    }

    function _write(
        string memory out,
        string memory name,
        string memory description,
        address from,
        Call[] storage calls
    ) private {
        string memory txs = "";
        for (uint256 i = 0; i < calls.length; ++i) {
            txs = string.concat(
                txs,
                i == 0 ? "" : ",",
                '\n    {"to": "',
                vm.toString(calls[i].to),
                '", "value": "0", "data": "',
                vm.toString(calls[i].data),
                '", "contractMethod": null, "contractInputsValues": null}'
            );
        }
        string memory json = string.concat(
            '{\n  "version": "1.0",\n  "chainId": "',
            vm.toString(block.chainid),
            '",\n  "createdAt": ',
            vm.toString(createdAt * 1000),
            ',\n  "meta": {\n    "name": "',
            name,
            '",\n    "description": "',
            description,
            " Liquidation Safe ",
            vm.toString(safe),
            '.",\n    "txBuilderVersion": "1.16.5",\n    "createdFromSafeAddress": "',
            vm.toString(from),
            '"\n  },\n  "transactions": [',
            txs,
            "\n  ]\n}\n"
        );
        vm.writeFile(out, json);
        console.log("wrote %s (%s transactions)", out, calls.length);
    }
}
