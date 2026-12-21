// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import "forge-std/Script.sol";
import {RolesAuthority, Authority} from "@solmate/auth/authorities/RolesAuthority.sol";
import {FuseRolesAuthority} from "src/fuse/FuseRolesAuthority.sol";
import {BoringVault} from "src/base/BoringVault.sol";
import {AccountantWithRateProviders} from "src/base/Roles/AccountantWithRateProviders.sol";
import {LayerZeroTeller} from "src/base/Roles/CrossChain/Bridges/LayerZero/LayerZeroTeller.sol";
import {ManagerWithMerkleVerification} from "src/base/Roles/ManagerWithMerkleVerification.sol";
import {BoringOnChainQueueWithTracking} from "src/base/Roles/BoringQueue/BoringOnChainQueueWithTracking.sol";
import {BoringSolver} from "src/base/Roles/BoringQueue/BoringSolver.sol";
import {SoFuseBaseConfig, ILayerZeroEndpointConfig} from "./SoFuseBaseConfig.sol";

/**
 * Deploys and configures the soFUSE stack on Base, owned by the deployer until HandoverSoFuseBase
 * hands it to the Base Safe.
 *
 *   1. RolesAuthority, BoringVault, Accountant (base asset Base FUSE), LayerZeroTeller, Manager,
 *      BoringOnChainQueueWithTracking and BoringSolver, each on the authority
 *   2. Roles as on the Fuse soFUSE authority (manager, teller mint/burn, strategist, rate updater)
 *      plus the queue and solver roles of the other Base queues, with soUSD's Base solver Safe
 *      0xE339 as the solver Safe; teller.bridge, queue request and cancel-by-id are public
 *   3. Teller as the vault's transfer hook; Base FUSE as the queue's withdraw asset
 *   4. Teller pathway to the Fuse soFUSE teller, with explicit DVN/executor config
 *
 * Deposits stay OFF: the Base Safe batch turns them on (Base FUSE asset data and a public deposit)
 * once the backend updates the Base accountant's rate, together with the Base manage root.
 *
 * The accountant starts at the Fuse soFUSE rate, passed in as SOFUSE_START_RATE because a Base
 * broadcast cannot read Fuse. sofuse-base.sh reads it right before the run.
 *
 *   SOFUSE_START_RATE=<rate> forge script script/soFUSE/base/DeploySoFuseBase.s.sol \
 *     --rpc-url base --private-key $PRIVATE_KEY --broadcast --slow
 */
contract DeploySoFuseBase is Script, SoFuseBaseConfig {
    struct Deployed {
        RolesAuthority authority;
        BoringVault vault;
        AccountantWithRateProviders accountant;
        LayerZeroTeller teller;
        ManagerWithMerkleVerification manager;
        BoringOnChainQueueWithTracking queue;
        BoringSolver solver;
    }

    function run() external {
        require(block.chainid == BASE_CHAIN_ID, "Run on Base");
        // A dry run writes to a scratch record (SOFUSE_RECORD) so it never blocks the real run.
        string memory record = vm.envOr("SOFUSE_RECORD", RECORD);
        require(!vm.exists(record), string.concat(record, " exists: soFUSE is already deployed there"));

        uint256 startRate = vm.envUint("SOFUSE_START_RATE");
        // soFUSE started at 1e18 and only grows; 1.10861e18 on 2026-12-15.
        require(startRate >= 1.1e18 && startRate < 1.3e18, "SOFUSE_START_RATE out of range");

        vm.startBroadcast();
        require(msg.sender == DEPLOYER, "Broadcast from the soFUSE deployer 0x3B69");

        Deployed memory d = _deploy(startRate);
        _roles(d);

        // 3. Transfer hook (share lock and deny lists), as on Fuse; the queue's withdraw asset
        d.vault.setBeforeTransferHook(address(d.teller));
        d.queue.updateWithdrawAsset(
            BASE_FUSE, SECONDS_TO_MATURITY, MINIMUM_SECONDS_TO_DEADLINE, MIN_DISCOUNT, MAX_DISCOUNT, MINIMUM_SHARES
        );

        // 4. Pathway. Config first, so no message ever runs on LayerZeroDefaults (a dead DVN).
        ILayerZeroEndpointConfig endpoint = ILayerZeroEndpointConfig(LZ_ENDPOINT);
        _requireLibraries(endpoint, address(d.teller));
        SetConfigParam[] memory send = new SetConfigParam[](2);
        send[0] = _uln(FUSE_EID, CONF_BASE_TO_FUSE, BASE_DVN_LZ_LABS, BASE_DVN_NETHERMIND);
        send[1] = _executor(FUSE_EID, BASE_EXECUTOR);
        endpoint.setConfig(address(d.teller), BASE_SEND_LIB, send);

        SetConfigParam[] memory receive_ = new SetConfigParam[](1);
        receive_[0] = _uln(FUSE_EID, CONF_FUSE_TO_BASE, BASE_DVN_LZ_LABS, BASE_DVN_NETHERMIND);
        endpoint.setConfig(address(d.teller), BASE_RECEIVE_LIB, receive_);

        d.teller.addChain(FUSE_EID, true, true, FUSE_TELLER, MESSAGE_GAS_LIMIT);

        vm.stopBroadcast();

        _record(record, startRate, d);
    }

    /// @dev setConfig accepts any registered library, so config written to a library the teller does
    ///      not use would silently leave the pathway on LayerZero's defaults.
    function _requireLibraries(ILayerZeroEndpointConfig endpoint, address teller) internal view {
        require(endpoint.getSendLibrary(teller, FUSE_EID) == BASE_SEND_LIB, "Unexpected Base send library");
        (address receiveLib,) = endpoint.getReceiveLibrary(teller, FUSE_EID);
        require(receiveLib == BASE_RECEIVE_LIB, "Unexpected Base receive library");
    }

    function _deploy(uint256 startRate) internal returns (Deployed memory d) {
        d.authority = new FuseRolesAuthority(DEPLOYER, Authority(address(0)));
        d.vault = new BoringVault(DEPLOYER, NAME, SYMBOL, DECIMALS);
        d.accountant = new AccountantWithRateProviders(
            DEPLOYER,
            address(d.vault),
            PAYOUT,
            uint96(startRate),
            BASE_FUSE,
            RATE_CHANGE_UPPER,
            RATE_CHANGE_LOWER,
            MIN_UPDATE_DELAY,
            PLATFORM_FEE,
            PERFORMANCE_FEE
        );
        // The deployer is the LayerZero delegate until the handoff, so it can set the pathway config.
        d.teller = new LayerZeroTeller(
            DEPLOYER, address(d.vault), address(d.accountant), BASE_WETH, LZ_ENDPOINT, DEPLOYER, address(0)
        );
        d.manager = new ManagerWithMerkleVerification(DEPLOYER, address(d.vault), BASE_BALANCER_VAULT);
        d.queue = new BoringOnChainQueueWithTracking(
            DEPLOYER, address(d.authority), payable(address(d.vault)), address(d.accountant), TRACK_WITHDRAWS_ON_CHAIN
        );
        d.solver = new BoringSolver(DEPLOYER, address(d.authority), address(d.queue), EXCESS_TO_SOLVER_NON_SELF_SOLVE);

        d.vault.setAuthority(d.authority);
        d.accountant.setAuthority(d.authority);
        d.teller.setAuthority(d.authority);
        d.manager.setAuthority(d.authority);
    }

    function _roles(Deployed memory d) internal {
        RolesAuthority a = d.authority;
        address queue = address(d.queue);
        address solver = address(d.solver);
        address teller = address(d.teller);

        // Vault, accountant and manager, as on the Fuse soFUSE authority
        a.setRoleCapability(MANAGER_ROLE, address(d.vault), VAULT_MANAGE, true);
        a.setRoleCapability(MINTER_ROLE, address(d.vault), VAULT_ENTER, true);
        a.setRoleCapability(BURNER_ROLE, address(d.vault), VAULT_EXIT, true);
        a.setRoleCapability(UPDATE_EXCHANGE_RATE_ROLE, address(d.accountant), ACCOUNTANT_UPDATE_RATE, true);
        a.setRoleCapability(STRATEGIST_ROLE, address(d.manager), MANAGER_MANAGE_MERKLE, true);

        a.setUserRole(address(d.manager), MANAGER_ROLE, true);
        a.setUserRole(teller, MINTER_ROLE, true);
        a.setUserRole(teller, BURNER_ROLE, true);
        // Backend EOAs, as on Fuse: an accepted risk, see SoFuseBaseConfig.
        a.setUserRole(STRATEGIST, STRATEGIST_ROLE, true);
        a.setUserRole(RATE_UPDATER, UPDATE_EXCHANGE_RATE_ROLE, true);

        // Queue and solver, as on the other Base queues (soETH, soBTC)
        a.setRoleCapability(SOLVER_ROLE, queue, QUEUE_SOLVE, true);
        a.setRoleCapability(BULK_WITHDRAW_ROLE, teller, TELLER_BULK_WITHDRAW, true);
        a.setRoleCapability(CAN_SOLVE_ROLE, solver, SOLVER_REDEEM_SOLVE, true);
        a.setRoleCapability(ONLY_QUEUE_ROLE, solver, SOLVER_BORING_SOLVE, true);
        a.setRoleCapability(SOLVER_ORIGIN_ROLE, queue, QUEUE_CANCEL_USER_WITHDRAWS, true);

        a.setUserRole(solver, SOLVER_ROLE, true);
        a.setUserRole(solver, BULK_WITHDRAW_ROLE, true);
        a.setUserRole(queue, ONLY_QUEUE_ROLE, true);
        a.setUserRole(BASE_SOLVER_SAFE, CAN_SOLVE_ROLE, true);
        a.setUserRole(BASE_SOLVER_SAFE, SOLVER_ORIGIN_ROLE, true);

        // Public: share bridging, and withdraw requests and their cancellation by the requester
        a.setPublicCapability(teller, TELLER_BRIDGE, true);
        a.setPublicCapability(queue, QUEUE_REQUEST, true);
        a.setPublicCapability(queue, QUEUE_CANCEL_BY_ID, true);
    }

    function _record(string memory record, uint256 startRate, Deployed memory d) internal {
        string memory json = "soFUSE";
        vm.serializeUint(json, "chainId", BASE_CHAIN_ID);
        vm.serializeUint(json, "startingExchangeRate", startRate);
        vm.serializeAddress(json, "asset", BASE_FUSE);
        vm.serializeAddress(json, "RolesAuthority", address(d.authority));
        vm.serializeAddress(json, "BoringVault", address(d.vault));
        vm.serializeAddress(json, "Accountant", address(d.accountant));
        vm.serializeAddress(json, "LayerZeroTeller", address(d.teller));
        vm.serializeAddress(json, "Manager", address(d.manager));
        vm.serializeAddress(json, "BoringQueue", address(d.queue));
        vm.serializeAddress(json, "BoringSolver", address(d.solver));
        string memory out = vm.serializeAddress(json, "SolverSafe", BASE_SOLVER_SAFE);
        vm.writeJson(out, record);

        console.log("RolesAuthority ", address(d.authority));
        console.log("BoringVault    ", address(d.vault));
        console.log("Accountant     ", address(d.accountant));
        console.log("LayerZeroTeller", address(d.teller));
        console.log("Manager        ", address(d.manager));
        console.log("BoringQueue    ", address(d.queue));
        console.log("BoringSolver   ", address(d.solver));
    }
}
