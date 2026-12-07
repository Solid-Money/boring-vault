// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {VmSafe} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";

import {Authority} from "@solmate/auth/Auth.sol";
import {RolesAuthority} from "@solmate/auth/authorities/RolesAuthority.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {SolidCashModuleV3} from "src/spend-module/v3/SolidCashModuleV3.sol";
import {SolidCashModuleV3Setters} from "src/spend-module/v3/SolidCashModuleV3Setters.sol";
import {SolidCashModuleV3Accounts} from "src/spend-module/v3/SolidCashModuleV3Accounts.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {SolidSpendLensV3} from "src/spend-module/v3/SolidSpendLensV3.sol";
import {SolidRoleRevoker} from "src/spend-module/v3/SolidRoleRevoker.sol";
import {SolidLiquidatorV3} from "src/spend-module/v3/SolidLiquidatorV3.sol";
import {Params, TokenConfig} from "src/spend-module/v2/SolidCashTypes.sol";

import {ISolidCashModuleV2Config, SpendModuleV3Base} from "./SpendModuleV3Base.sol";

/**
 * @title DeploySpendModuleV3Base
 * @notice Deploys the uncapped, upgradeable Base cash core (v3) beside the live v2 core, configured
 *         as a copy of v2's live configuration, with no key but the timelocks able to change anything
 *         afterwards, and a guardian that can cut any key instantly but grant none.
 *
 * @dev **What it deploys:** a fresh `RolesAuthority`, the three v3 halves and one `ERC1967Proxy`
 *      (initialised in its own constructor), a `SolidLiquidatorV3` for the proxy, a `SolidSpendLensV3`
 *      serving both cores, and a `SolidRoleRevoker` as the authority's own authority.
 *
 *      **Parity with v2 is read, not retyped.** Params, the borrow rate, every listed token's
 *      `TokenConfig`, tender flags, collateral repay fees and token pauses are read from the live v2
 *      core in the same run, written to v3, then read back and compared (`SpendModuleV3Base._verify`).
 *      One deliberate exception: **`maxGlobalDebtUsd` is v3's own share** (`V3_MAX_GLOBAL_DEBT_USD`).
 *      Each core caps only its own book and the treasury float backs both, so v2's cap must then be
 *      lowered by the same amount; the script prints that step. The nine stock vault shares and their
 *      stock tokens are listed in the same run on the Nov 4 stock tier (`SpendModuleV3Base._stocks`);
 *      their price feeds are a separate owner-Safe batch (`AddStockFeedsBase`).
 *
 *      **Ownership never sits with an EOA.** The core is initialised with `OWNER_TIMELOCK` (48h) as
 *      owner. The deployer configures through the 8h tier's own role (`PARAMS_ROLE`), held only for
 *      this run, then gives it up and hands the authority to the 48h timelock. The authority is the
 *      deployer's across many transactions, so an aborted run must be finished with `--resume`, never
 *      left: until the handover, the deployer can still grant roles.
 *
 *        forge script script/spend-module/v3/base/DeploySpendModuleV3Base.s.sol \
 *          --rpc-url base --slow --skip-simulation -vvv   # simulate first; add --broadcast to deploy
 *
 *      Then, right after the broadcast, `VerifySpendModuleV3Base` against the chain.
 *
 *      **Why `--skip-simulation`.** Two live Base tokens cannot run in forge's local EVM: cbZEC is
 *      node-native (its code is a one-byte `0xEF` marker the node executes itself), and SOL's proxy
 *      reads a beacon that needs opcodes newer than London, so forge gets an empty answer. The
 *      script answers their `decimals()` from the node instead (see `_replayUnrunnableDecimals`),
 *      but forge's second, cheatcode-free re-simulation would still fail on them. With
 *      `--skip-simulation`, each transaction's gas is estimated by the node right before it is sent.
 *      `--slow` is then required, so each estimate sees the previous transaction mined.
 *
 *      **Never pass `--evm-version`.** It recompiles everything: under solc 0.8.21 a `prague` target
 *      becomes Shanghai, and the deployed bytecode would differ from the London build the tests ran.
 *
 *      Env (all required unless marked):
 *        OWNER_TIMELOCK          48h TimelockController: core owner, authority owner, upgrades
 *        PARAMS_TIMELOCK         8h TimelockController: configuration selectors
 *        GUARDIAN                instant switches and key revocation; must not be a timelock canceller
 *        SPENDER, CREDIT_SPENDER, LIQUIDATION_OPERATOR   backend keys (operator must not be a spender)
 *        PREDECESSOR             the live v2 core; pinned to 0x47A5…AD98 unless QA_DEPLOYMENT
 *        V3_MAX_GLOBAL_DEBT_USD  v3's share of the float, 6-decimal USD, at most v2's current cap
 *        V1_MODULE               optional, default zero: no v1 on Base
 *        QA_DEPLOYMENT           optional; with it, EXPECTED_TREASURY and EXPECTED_PRICE_PROVIDER
 */
contract DeploySpendModuleV3Base is SpendModuleV3Base {
    /// @dev Tokens whose `decimals()` this run read from the node because forge could not run it.
    address[] internal replayed;

    function run() public virtual {
        require(block.chainid == BASE_CHAIN_ID, "Base (8453) only");
        _resolve();
        _replayUnrunnableDecimals(d.v2.allowedTokens());
        _replayUnrunnableDecimals(_stockTokens());

        vm.startBroadcast();
        _deployAuthority();
        _deployCore();
        _grantRoles();
        _copyConfigurationFromV2();
        _listStocks();
        _deployLiquidatorLensAndRevoker();
        _handOver();
        vm.stopBroadcast();

        _verify(address(d.v2));
        _record();
        _printOutstanding();
    }

    // ========================================= RESOLUTION =========================================

    function _resolve() internal {
        d.deployer = msg.sender;
        d.ownerTimelock = vm.envAddress("OWNER_TIMELOCK");
        d.paramsTimelock = vm.envAddress("PARAMS_TIMELOCK");
        d.guardian = vm.envAddress("GUARDIAN");
        d.spender = vm.envAddress("SPENDER");
        d.creditSpender = vm.envAddress("CREDIT_SPENDER");
        d.liquidationOperator = vm.envAddress("LIQUIDATION_OPERATOR");
        d.v2 = ISolidCashModuleV2Config(vm.envAddress("PREDECESSOR"));
        d.v3MaxGlobalDebtUsd = vm.envUint("V3_MAX_GLOBAL_DEBT_USD");
        d.v1Module = vm.envOr("V1_MODULE", address(0));
        d.qa = vm.envOr("QA_DEPLOYMENT", false);

        require(address(d.v2).code.length != 0, "PREDECESSOR has no code");
        // The treasury and provider are v2's own: one settlement destination, one price source.
        d.treasury = d.v2.settlementTreasury();
        d.priceProvider = d.v2.priceProvider();
        _requirePins();

        require(d.priceProvider.code.length != 0, "v2's price provider has no code");
        require(d.ownerTimelock != d.paramsTimelock, "the two timelocks must differ");
        _requireTimelocks();

        require(
            d.v3MaxGlobalDebtUsd != 0 && d.v3MaxGlobalDebtUsd <= d.v2.getParams().maxGlobalDebtUsd,
            "V3_MAX_GLOBAL_DEBT_USD must be non-zero and at most v2's current cap"
        );
        require(d.guardian != d.spender && d.guardian != d.creditSpender, "GUARDIAN must be its own key");
        require(
            d.liquidationOperator != d.spender && d.liquidationOperator != d.creditSpender,
            "LIQUIDATION_OPERATOR must not be a spender key - see bookForcedSpend"
        );
        address[6] memory others =
            [d.ownerTimelock, d.paramsTimelock, d.guardian, d.spender, d.creditSpender, d.liquidationOperator];
        for (uint256 i = 0; i < others.length; ++i) {
            require(others[i] != address(0), "a role holder is zero");
            require(others[i] != d.deployer, "the deployer must hold no lasting role");
        }
        require(d.treasury != d.deployer, "settlement treasury must not be the deployer");
        _requireStocksNotOnV2();

        console.log("\n=== SolidCashModuleV3 on Base ===");
        console.log("Deployer:            ", d.deployer);
        console.log("Owner (48h timelock):", d.ownerTimelock);
        console.log("Params (8h timelock):", d.paramsTimelock);
        console.log("Guardian:            ", d.guardian);
        console.log("Spender:             ", d.spender);
        console.log("Credit spender:      ", d.creditSpender);
        console.log("Liquidation operator:", d.liquidationOperator);
        console.log("Predecessor (v2):    ", address(d.v2));
        console.log("Treasury (from v2):  ", d.treasury, "<-- IMMUTABLE");
        console.log("Provider (from v2):  ", d.priceProvider);
        console.log("v3 global debt cap:  ", d.v3MaxGlobalDebtUsd, "(6-dec USD)");
    }

    /**
     * @dev v3's `allowToken` checks `decimals()` on chain against the config. Every listed token's
     *      answer is read from the node with `eth_call` and compared with what forge computes
     *      locally. Where they differ (a failed call, or an empty or different answer), the node's
     *      answer is replayed with `vm.mockCall`, so the simulation checks the real value instead of
     *      failing or skipping it. The mock lives only in this local run; broadcast transactions run
     *      against the real token on chain. A token forge runs correctly is never mocked.
     *
     *      Not a revert check alone: SOL's proxy swallows its beacon's failure under London and
     *      returns success with no data, which a `try ... returns (uint8)` cannot catch.
     */
    function _replayUnrunnableDecimals(address[] memory tokens) internal {
        bytes memory call = abi.encodeWithSelector(IERC20Metadata.decimals.selector);
        for (uint256 i = 0; i < tokens.length; ++i) {
            address token = tokens[i];
            bytes memory onChain = _ethCall(token, call);
            require(onChain.length == 32, "decimals() eth_call did not return one word");
            uint8 decimals = abi.decode(onChain, (uint8)); // reverts on a value that is not a uint8

            // Capped: a token forge cannot run halts, and a halt burns all the gas it was given,
            // which would starve the deployments that follow in this same script call.
            (bool ok, bytes memory local) = token.staticcall{gas: 100_000}(call);
            if (ok && keccak256(local) == keccak256(onChain)) continue;

            vm.mockCall(token, call, onChain);
            replayed.push(token);
            console.log("  decimals() answered by the node:", token, decimals);
        }
    }

    // ========================================= DEPLOY =========================================

    function _deployAuthority() internal {
        // Owned by the deployer only until `_handOver`, so the role table can be written here.
        d.authority = new RolesAuthority(d.deployer, Authority(address(0)));
        console.log("\n[1/6] RolesAuthority:", address(d.authority));
    }

    function _deployCore() internal {
        d.accounts = new SolidCashModuleV3Accounts(d.treasury, d.v1Module, address(d.v2));
        d.setters = new SolidCashModuleV3Setters(address(d.accounts), d.treasury, d.v1Module, address(d.v2));
        d.coreImpl = new SolidCashModuleV3(address(d.setters), d.treasury, d.v1Module, address(d.v2));

        // Initialised inside the proxy's constructor: there is no block in which anyone else could.
        // The owner is the 48h timelock from the first instant.
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(d.coreImpl),
            abi.encodeCall(
                SolidCashModuleV3Setters.initialize, (d.ownerTimelock, address(d.authority), d.priceProvider)
            )
        );
        d.module = ISolidCashModuleV3(address(proxy));

        console.log("\n[2/6] Core");
        console.log("  accounts impl:     ", address(d.accounts));
        console.log("  setters impl:      ", address(d.setters));
        console.log("  core impl:         ", address(d.coreImpl));
        console.log("  PROXY (module):    ", address(d.module));
    }

    /// @dev Every selector's holder, against the PROXY address. The table is the security model.
    function _grantRoles() internal {
        console.log("\n[3/6] Roles");
        address m = address(d.module);
        RolesAuthority a = d.authority;

        a.setRoleCapability(SPENDER_ROLE, m, ISolidCashModuleV3.spend.selector, true);

        a.setRoleCapability(CREDIT_SPENDER_ROLE, m, ISolidCashModuleV3.spendCredit.selector, true);
        a.setRoleCapability(CREDIT_SPENDER_ROLE, m, ISolidCashModuleV3.bookForcedSpend.selector, true);
        a.setRoleCapability(CREDIT_SPENDER_ROLE, m, ISolidCashModuleV3.adjustBookedSpend.selector, true);
        a.setRoleCapability(CREDIT_SPENDER_ROLE, m, ISolidCashModuleV3.reverseSpend.selector, true);
        // `repayFromSafe` / `repayFromCollateral` are deliberately NOT granted: the backend never
        // acts on a user's assets for them.

        bytes4[] memory guardian = _guardianSelectors();
        for (uint256 i = 0; i < guardian.length; ++i) {
            a.setRoleCapability(GUARDIAN_ROLE, m, guardian[i], true);
        }

        // The role goes to the CONTRACT, never an EOA: it forwards everything it seizes to the treasury.
        a.setRoleCapability(LIQUIDATOR_ROLE, m, ISolidCashModuleV3.liquidate.selector, true);

        bytes4[] memory params = _paramsSelectors();
        for (uint256 i = 0; i < params.length; ++i) {
            a.setRoleCapability(PARAMS_ROLE, m, params[i], true);
        }

        a.setUserRole(d.spender, SPENDER_ROLE, true);
        a.setUserRole(d.creditSpender, CREDIT_SPENDER_ROLE, true);
        a.setUserRole(d.guardian, GUARDIAN_ROLE, true);
        a.setUserRole(d.paramsTimelock, PARAMS_ROLE, true);
        // Temporary, to write v2's configuration. Removed in `_handOver`; no role of its own, so no
        // capability is left behind for a future holder to inherit.
        a.setUserRole(d.deployer, PARAMS_ROLE, true);
        console.log("  granted");
    }

    /**
     * @dev Copies v2's live configuration, token by token. Params first (they bound everything
     *      else), with v3's own global debt cap, then the rate, then each token's config, tender bit,
     *      repay fee and pause.
     */
    function _copyConfigurationFromV2() internal {
        console.log("\n[4/6] Configuration copied from v2");
        ISolidCashModuleV3 m = d.module;

        Params memory p = d.v2.getParams();
        p.maxGlobalDebtUsd = d.v3MaxGlobalDebtUsd;
        m.setParams(p);
        m.setBorrowApyPerSecond(d.v2.borrowApyPerSecond());

        address[] memory tokens = d.v2.allowedTokens();
        for (uint256 i = 0; i < tokens.length; ++i) {
            address token = tokens[i];
            TokenConfig memory cfg = d.v2.getTokenConfig(token);
            m.allowToken(token, cfg);
            if (d.v2.repayTender(token)) m.setRepayTender(token, true);
            uint16 v2Fee = d.v2.collateralRepayFeeBps(token);
            uint16 fee = _copyableRepayFee(v2Fee, cfg.liquidationBonusBps);
            if (fee != 0) m.setCollateralRepayFee(token, fee);
            if (fee != v2Fee) console.log("  repay fee lowered to sit below the bonus (v2, v3 bps):", v2Fee, fee);
            if (d.v2.tokenPaused(token)) m.setTokenPaused(token, true);
            console.log("  listed", token);
        }
        console.log("  tokens:", tokens.length);
    }

    /**
     * @dev Lists every stock share and stock token with the Nov 4 config, in the same run and under
     *      the same temporary configuration role as the v2 copy, so neither waits out the 8h tier.
     *      Listing needs no price. Each prices once the owner Safe signs the stock feeds batch, and
     *      until then the module refuses to spend or lock it: unpriced is unusable, never mispriced.
     */
    function _listStocks() internal {
        console.log("\n[4b/6] Stock shares and stock tokens");
        ISolidCashModuleV3 m = d.module;
        TokenConfig memory cfg = _stockConfig();
        StockListing[] memory s = _stocks();
        for (uint256 i = 0; i < s.length; ++i) {
            m.allowToken(s[i].share, cfg);
            m.allowToken(s[i].stock, cfg);
            console.log(string.concat("  listed ", s[i].symbol, " and ", s[i].stockSymbol));
        }
        console.log("  stock listings:", s.length * 2);
    }

    /// @dev A stock already on v2 would be copied with v2's config and then listed again: refuse.
    function _requireStocksNotOnV2() internal view {
        address[] memory onV2 = d.v2.allowedTokens();
        address[] memory stocks = _stockTokens();
        for (uint256 i = 0; i < stocks.length; ++i) {
            for (uint256 j = 0; j < onV2.length; ++j) {
                require(stocks[i] != onV2[j], "a stock listing is already on v2: never list stocks on v2");
            }
        }
    }

    function _deployLiquidatorLensAndRevoker() internal {
        d.liquidator = new SolidLiquidatorV3(d.ownerTimelock, address(d.authority), address(d.module), d.treasury);
        d.authority.setUserRole(address(d.liquidator), LIQUIDATOR_ROLE, true);
        d.authority.setRoleCapability(
            LIQUIDATION_OPERATOR_ROLE, address(d.liquidator), SolidLiquidatorV3.liquidate.selector, true
        );
        // Returning the float is the operator's call: v3's liquidator has no permissionless sweep.
        d.authority.setRoleCapability(
            LIQUIDATION_OPERATOR_ROLE, address(d.liquidator), SolidLiquidatorV3.sweep.selector, true
        );
        d.authority.setUserRole(d.liquidationOperator, LIQUIDATION_OPERATOR_ROLE, true);

        d.lens = new SolidSpendLensV3(address(d.v2), address(d.module));

        // The guardian's revoke-only fast path: the authority itself stays with the 48h timelock.
        d.revoker = new SolidRoleRevoker(d.authority, d.guardian);
        d.authority.setAuthority(d.revoker);

        console.log("\n[5/6] Liquidator, lens and revoker");
        console.log("  liquidator:        ", address(d.liquidator));
        console.log("  lens:              ", address(d.lens));
        console.log("  revoker:           ", address(d.revoker));
    }

    /// @dev The deployer's temporary role goes first, then the authority moves to the 48h timelock.
    function _handOver() internal {
        console.log("\n[6/6] Handover");
        d.authority.setUserRole(d.deployer, PARAMS_ROLE, false);
        d.authority.transferOwnership(d.ownerTimelock);
        console.log("  authority owner -> ", d.ownerTimelock);
    }

    // ========================================= RECORD =========================================

    function _record() internal {
        // A simulation's addresses are not deployed anywhere; only a broadcast is written down.
        if (!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            console.log("\n[record] skipped: simulation (no --broadcast)");
            return;
        }
        string memory path =
            d.qa ? "deployments/addresses/Base/SpendModuleV3.qa.json" : "deployments/addresses/Base/SpendModuleV3.json";
        string memory key = "v3";
        vm.serializeAddress(key, "RolesAuthority", address(d.authority));
        vm.serializeAddress(key, "SolidRoleRevoker", address(d.revoker));
        vm.serializeAddress(key, "SolidCashModuleV3Accounts", address(d.accounts));
        vm.serializeAddress(key, "SolidCashModuleV3Setters", address(d.setters));
        vm.serializeAddress(key, "SolidCashModuleV3Implementation", address(d.coreImpl));
        vm.serializeAddress(key, "SolidCashModuleV3", address(d.module));
        vm.serializeAddress(key, "SolidLiquidator", address(d.liquidator));
        vm.serializeAddress(key, "SolidSpendLensV3", address(d.lens));
        vm.serializeAddress(key, "OwnerTimelock", d.ownerTimelock);
        vm.serializeAddress(key, "ParamsTimelock", d.paramsTimelock);
        vm.serializeAddress(key, "Guardian", d.guardian);
        vm.serializeAddress(key, "Spender", d.spender);
        vm.serializeAddress(key, "CreditSpender", d.creditSpender);
        vm.serializeAddress(key, "LiquidationOperator", d.liquidationOperator);
        vm.serializeAddress(key, "Deployer", d.deployer);
        vm.serializeAddress(key, "Predecessor", address(d.v2));
        vm.serializeAddress(key, "V1Module", d.v1Module);
        vm.serializeUint(key, "V3MaxGlobalDebtUsd", d.v3MaxGlobalDebtUsd);
        vm.serializeBool(key, "QaDeployment", d.qa);
        string memory json = vm.serializeAddress(key, "SettlementTreasury", d.treasury);
        vm.writeJson(json, path);
        console.log("\n[record]", path);
    }

    function _printOutstanding() internal view {
        if (replayed.length != 0) {
            console.log("\nNOTE:", replayed.length, "token(s) had decimals() answered by the node (listed above).");
            console.log("  forge's re-simulation cannot run them: broadcast with --skip-simulation --slow.");
        }

        console.log("\n=== outstanding, in order ===");
        console.log("  1. VerifySpendModuleV3Base against the chain, right after the broadcast");
        console.log("  2. Lower v2's maxGlobalDebtUsd (owner Safe) so v2 + v3 stay within the float budget");
        console.log("     v3's share is", d.v3MaxGlobalDebtUsd, "(6-dec USD)");
        console.log("  3. Fund the SolidLiquidatorV3 float from the treasury (only its operator can sweep it)");
        console.log("     v2's SolidLiquidator has an OPEN sweep: keep no standing float in it");
        console.log("  4. Grant a STANDBY spender key (48h timelock), so a revoked key costs no outage");
        console.log("  5. Stock feeds: the owner Safe signs AddStockFeedsBase's batch (no timelock)");
        console.log("     until then the 18 stock listings have no price, so they cannot be spent or locked");
        console.log("  6. Backend: CASH_BASE_V3_* config; lens; pass tokens in lock order; COHORT_V3_INERT");
        console.log("  7. App: move batch registers on v3, THEN deregisters from v2 (after v2 escrow is withdrawn)");
        console.log("\n=== standing rule (shared treasury) ===");
        console.log("  The retired Base core 0xD512...E822 must stay paused with zero debt for as long as v3 uses");
        console.log("  this treasury: v3's cross-core guard covers the predecessor only. Alert on either changing.");
    }
}
