// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {RolesAuthority} from "@solmate/auth/authorities/RolesAuthority.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

import {SolidCashModuleV3} from "src/spend-module/v3/SolidCashModuleV3.sol";
import {SolidCashModuleV3Setters} from "src/spend-module/v3/SolidCashModuleV3Setters.sol";
import {SolidCashModuleV3Accounts} from "src/spend-module/v3/SolidCashModuleV3Accounts.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {SolidSpendLensV3} from "src/spend-module/v3/SolidSpendLensV3.sol";
import {SolidRoleRevoker} from "src/spend-module/v3/SolidRoleRevoker.sol";
import {SolidLiquidatorV3} from "src/spend-module/v3/SolidLiquidatorV3.sol";
import {Params, TokenConfig} from "src/spend-module/v2/SolidCashTypes.sol";

/// @dev The live v2 core's configuration reads the v3 scripts copy and compare against.
interface ISolidCashModuleV2Config {
    function getParams() external view returns (Params memory);
    function allowedTokens() external view returns (address[] memory);
    function getTokenConfig(address token) external view returns (TokenConfig memory);
    function repayTender(address token) external view returns (bool);
    function tokenPaused(address token) external view returns (bool);
    function collateralRepayFeeBps(address token) external view returns (uint16);
    function borrowApyPerSecond() external view returns (uint64);
    function liquidationsPaused() external view returns (bool);
    function settlementTreasury() external view returns (address);
    function priceProvider() external view returns (address);
}

/// @dev The retired Sep 22 Base core's two reads that decide whether it can still watch the treasury.
interface IRetiredCashCore {
    function settlementTreasury() external view returns (address);
    function isPaused() external view returns (bool);
    function totalDebtUsd() external view returns (uint256);
}

/**
 * @title SpendModuleV3Base
 * @notice What the Base v3 deployment must be, written once: the production pins, the role table,
 *         and the checks. `DeploySpendModuleV3Base` runs the checks on its own simulation before
 *         anything is broadcast; `VerifySpendModuleV3Base` runs the SAME checks against the chain
 *         after the broadcast, which is the only proof that what landed is what was simulated.
 */
abstract contract SpendModuleV3Base is Script {
    uint8 internal constant SPENDER_ROLE = 1;
    uint8 internal constant CREDIT_SPENDER_ROLE = 2;
    uint8 internal constant GUARDIAN_ROLE = 3;
    uint8 internal constant LIQUIDATOR_ROLE = 4;
    uint8 internal constant LIQUIDATION_OPERATOR_ROLE = 5;
    /// @dev The 8h timelock's role. The deployer holds it only while configuring, then gives it up.
    uint8 internal constant PARAMS_ROLE = 6;

    uint256 internal constant BASE_CHAIN_ID = 8453;

    /**
     * @dev Production pins. The treasury becomes an IMMUTABLE of every half, and the predecessor is
     *      what v3 reads for legacy detection, holds, replay and migration, so neither may come from
     *      a mistyped environment variable: until Dec 7 2026, `deployments/addresses/Base/SpendModuleV2.json`
     *      recorded the dead Sep 22 core (`0xD512…E822`; it is kept in `SpendModuleV2.pre-2026-10-09.json`).
     *      Values read live 2026-11-30 / 2026-12-01; the core is prod helm's `CASH_BASE_MODULE_ADDRESS`.
     */
    address internal constant BASE_V2_CORE = 0x47A5e832E1178726dd13AdD762774A704878AD98;
    address internal constant BASE_TREASURY = 0x6c404c244e1aD2E1CE525492EbBd4a9C12E458aa;
    address internal constant BASE_PRICE_PROVIDER = 0x57b99807DFF5894be367889B98D82017DA9a441a;

    /**
     * @dev The retired Sep 22 Base core (`deployments/addresses/Base/SpendModuleV2.pre-2026-10-09.json`). It settles to
     *      the same treasury and trusts that treasury's balance as proof of payment, as v2 does, but
     *      v3's cross-core guard only asks `predecessor` whether it is mid-call. It stays harmless
     *      only while it is paused (no `spend`) and owes nothing (its `repayFromSafe` stops at
     *      `NoDebt` before the Safe runs). See `_requireRetiredCoreInert`.
     */
    address internal constant BASE_RETIRED_V2_CORE = 0xD512ae589339cB3Ae1a02058305797664555E822;

    uint256 internal constant OWNER_DELAY = 48 hours;
    uint256 internal constant PARAMS_DELAY = 8 hours;
    uint8 internal constant EXPECTED_MAX_ESCROWED_TOKENS = 32;

    // ========================================= STOCKS =========================================

    /// @dev Stock tokens, their vault shares and the Coinbase feeds alike.
    uint8 internal constant STOCK_DECIMALS = 8;

    /**
     * @dev One stock: its Solid vault share and the stock token itself (a node-implemented B20, code
     *      `0xef`, like cbZEC). v3 lists BOTH, each spendable and collateral, in the deploy run itself,
     *      while the deployer still holds the configuration role, so no 8h timelock wait. Addresses
     *      from `deployments/addresses/Base/so<SYMBOL>.json` (soANT: PR #34), every one re-read on
     *      chain on 2026-12-07: share symbol and 8 decimals, accountant base = stock, stock symbol and
     *      8 decimals, and each stock's Coinbase feed live.
     */
    struct StockListing {
        string symbol; // soAAPL
        address share;
        string stockSymbol; // AAPLc
        address stock;
    }

    function _stocks() internal pure returns (StockListing[] memory s) {
        s = new StockListing[](9);
        s[0] = StockListing("soAAPL", 0xBfe0BF0097D9AB28928ecaCdA3e33366B36517cd, "AAPLc", 0xb200000000000000000000C2e324d24d7eEcd1fb);
        s[1] = StockListing("soNVDA", 0x801FBB9b163271893a62dFB8568b94f4A067B9Cb, "NVDAc", 0xb20000000000000000000078ee7ce2fE4908108C);
        s[2] = StockListing("soAMZN", 0xb18892DA9964D0AcB29BCfEFd4E79A63c71Ace3D, "AMZNc", 0xb200000000000000000000d9192b6B456483C2E8);
        s[3] = StockListing("soMSFT", 0xf8aA640c64F9920A6609C680551670239233ba19, "MSFTc", 0xB200000000000000000000Ab99cFa739E253872B);
        s[4] = StockListing("soMETA", 0x79df65b0Db55F044C1AA6d223E9759EF87830e1F, "METAc", 0xb2000000000000000000008bC8786B856E61707C);
        s[5] = StockListing("soTSLA", 0xA684417Baad4ba0EFE9657081F972f278e8fefB5, "TSLAc", 0xb2000000000000000000001e800a7f5189430cD0);
        s[6] = StockListing("soGOOGL", 0x0311d575c843A64c8114a665e75BB9b6b830c1b4, "GOOGLc", 0xb2000000000000000000002D0BA3164cc74f58B7);
        s[7] = StockListing("soSPCX", 0x48B6ce342AA649f0fA5C15ee21b01B0dAd114d59, "SPCXc", 0xb2000000000000000000007b9fcbd005511aCBd5);
        s[8] = StockListing("soANT", 0xD1DA346d1037B64BF05345A17bFb60C2E8e04F8d, "ANTc", 0xb20000000000000000000016e38FD364d271Ba28);
    }

    /**
     * @dev The Nov 4 2026 stock risk tier (AAVE/SOL/cbZEC's), for the shares and the stock tokens
     *      alike: spendable and collateral, LTV 50%, threshold 60%, bonus 7.5%, haircut 5%, module
     *      band $2-$20k, 7-day staleness (the provider's 4-day feed bound is the one that binds the
     *      stock price), no drifting ceiling. Not tender, no repay fee, not paused: the defaults.
     */
    function _stockConfig() internal pure returns (TokenConfig memory) {
        return TokenConfig({
            spendable: true,
            collateral: true,
            tokenDecimals: STOCK_DECIMALS,
            haircutBps: 500,
            liquidationBonusBps: 750,
            ltv: 0.5e18,
            liquidationThreshold: 0.6e18,
            maxStalenessSeconds: 7 days,
            minPriceUsd: 2e6,
            maxPriceUsd: 20_000e6,
            ceilingGrowthPerSec: 0,
            ceilingAnchor: 0
        });
    }

    /// @dev Every stock listing as a flat list: shares and stock tokens.
    function _stockTokens() internal pure returns (address[] memory list) {
        StockListing[] memory s = _stocks();
        list = new address[](s.length * 2);
        for (uint256 i = 0; i < s.length; ++i) {
            list[2 * i] = s[i].share;
            list[2 * i + 1] = s[i].stock;
        }
    }

    struct Deployment {
        address deployer;
        address ownerTimelock;
        address paramsTimelock;
        address guardian;
        address spender;
        address creditSpender;
        address liquidationOperator;
        address treasury;
        address priceProvider;
        address v1Module;
        uint256 v3MaxGlobalDebtUsd;
        bool qa;
        ISolidCashModuleV2Config v2;
        RolesAuthority authority;
        SolidRoleRevoker revoker;
        SolidCashModuleV3Accounts accounts;
        SolidCashModuleV3Setters setters;
        SolidCashModuleV3 coreImpl;
        ISolidCashModuleV3 module;
        SolidLiquidatorV3 liquidator;
        SolidSpendLensV3 lens;
    }

    Deployment internal d;

    // ========================================= ROLE TABLE =========================================

    /**
     * @dev The 8h tier: configuration that does not change code, ownership or who holds a role.
     *      `setPriceProvider` is deliberately NOT here: the provider decides what every escrow is
     *      worth, so replacing it waits the full 48h with the code changes (owner only).
     */
    function _paramsSelectors() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](18);
        s[0] = ISolidCashModuleV3.setParams.selector;
        s[1] = ISolidCashModuleV3.setBorrowApyPerSecond.selector;
        s[2] = ISolidCashModuleV3.setMaxEscrowedTokens.selector;
        s[3] = ISolidCashModuleV3.allowToken.selector;
        s[4] = ISolidCashModuleV3.updateToken.selector;
        s[5] = ISolidCashModuleV3.cancelTokenConfig.selector;
        s[6] = ISolidCashModuleV3.disallowToken.selector;
        s[7] = ISolidCashModuleV3.setRepayTender.selector;
        s[8] = ISolidCashModuleV3.setCollateralRepayFee.selector;
        s[9] = ISolidCashModuleV3.requestParamChangeDelayReduction.selector;
        s[10] = ISolidCashModuleV3.cancelParamChangeDelayReduction.selector;
        s[11] = ISolidCashModuleV3.rescueUnaccounted.selector;
        s[12] = ISolidCashModuleV3.requestWaiveLimits.selector;
        s[13] = ISolidCashModuleV3.restoreLimits.selector;
        s[14] = ISolidCashModuleV3.requestWaiveSafeLimits.selector;
        s[15] = ISolidCashModuleV3.restoreSafeLimits.selector;
        s[16] = ISolidCashModuleV3.writeOffBadDebt.selector;
        s[17] = ISolidCashModuleV3.setTokenPaused.selector;
    }

    /// @dev The guardian's instant switches. Revoking a key is the other one (`SolidRoleRevoker`).
    function _guardianSelectors() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](5);
        s[0] = ISolidCashModuleV3.pause.selector;
        s[1] = ISolidCashModuleV3.unpause.selector;
        s[2] = ISolidCashModuleV3.setSafePaused.selector;
        s[3] = ISolidCashModuleV3.setTokenPaused.selector;
        s[4] = ISolidCashModuleV3.setLiquidationsPaused.selector;
    }

    // ========================================= PINS AND TIMELOCKS =========================================

    /// @dev Production: the predecessor, and the treasury and provider it hands v3, are the pinned ones.
    ///      QA: the operator states them independently and they must match.
    function _requirePins() internal view {
        if (d.qa) {
            require(d.treasury == vm.envAddress("EXPECTED_TREASURY"), "v2's treasury is not EXPECTED_TREASURY");
            require(
                d.priceProvider == vm.envAddress("EXPECTED_PRICE_PROVIDER"),
                "v2's provider is not EXPECTED_PRICE_PROVIDER"
            );
            console.log("\n!!! QA_DEPLOYMENT: production pins NOT enforced !!!");
            return;
        }
        require(address(d.v2) == BASE_V2_CORE, "PREDECESSOR is not the live Base v2 core");
        require(d.treasury == BASE_TREASURY, "v2's treasury is not the pinned Base treasury");
        require(d.priceProvider == BASE_PRICE_PROVIDER, "v2's provider is not the pinned Base provider");
    }

    /**
     * @dev The owner and params addresses must really be timelocks with at least their tier's delay.
     *      A Safe passed by mistake has code too, and would silently make every upgrade instant. The
     *      guardian must not be a canceller: a canceller can veto every timelocked fix, so a guardian
     *      that could also cancel could pause the module and block its own removal indefinitely.
     */
    function _requireTimelocks() internal view {
        TimelockController owner_ = TimelockController(payable(d.ownerTimelock));
        TimelockController params_ = TimelockController(payable(d.paramsTimelock));
        require(_minDelay(owner_) >= OWNER_DELAY, "OWNER_TIMELOCK delay is below 48h");
        require(_minDelay(params_) >= PARAMS_DELAY, "PARAMS_TIMELOCK delay is below 8h");

        bytes32 canceller = owner_.CANCELLER_ROLE();
        require(
            !owner_.hasRole(canceller, d.guardian) && !params_.hasRole(canceller, d.guardian),
            "GUARDIAN must not be a timelock canceller"
        );
        bytes32 proposer = owner_.PROPOSER_ROLE();
        require(
            !owner_.hasRole(proposer, d.deployer) && !params_.hasRole(proposer, d.deployer), "the deployer can propose"
        );
    }

    function _minDelay(TimelockController t) private view returns (uint256 delay) {
        try t.getMinDelay() returns (uint256 x) {
            delay = x;
        } catch {
            revert("a timelock address is not a TimelockController");
        }
    }

    // ========================================= VERIFY =========================================

    /**
     * @dev Everything the deployment must be. `askOnChain` answers a price that forge cannot compute
     *      locally (see `_explainUnusablePrice`): v2 during the deploy's simulation, the live v3 core
     *      when verifying after the broadcast.
     *
     *      Run the post-broadcast verification right after deploying: later, v2's token list and
     *      parameters may legitimately move on without v3, and the parity checks would then fail.
     */
    function _verify(address askOnChain) internal {
        ISolidCashModuleV3 m = d.module;
        RolesAuthority a = d.authority;

        // ---- ownership: nothing sits with an EOA ----
        require(m.owner() == d.ownerTimelock, "core owner is not the 48h timelock");
        require(m.pendingOwner() == address(0), "a pending owner is set");
        require(address(m.authority()) == address(a), "core authority mismatch");
        require(a.owner() == d.ownerTimelock, "authority owner is not the 48h timelock");
        require(address(a.authority()) == address(d.revoker), "the revoker is not the authority's authority");
        require(address(d.revoker.rolesAuthority()) == address(a), "revoker points at another authority");
        require(d.revoker.guardian() == d.guardian, "revoker answers to someone other than GUARDIAN");
        _requireTimelocks();

        // ---- the deployer holds nothing ----
        require(a.getUserRoles(d.deployer) == bytes32(0), "the deployer holds a role");
        require(!m.isAuthorized(d.deployer, ISolidCashModuleV3.setParams.selector), "the deployer can configure");
        require(!m.isAuthorized(d.deployer, ISolidCashModuleV3.spend.selector), "the deployer can spend");

        // ---- every key can do its job and nothing else ----
        bytes4[] memory params = _paramsSelectors();
        for (uint256 i = 0; i < params.length; ++i) {
            require(m.isAuthorized(d.paramsTimelock, params[i]), "the params timelock is missing a selector");
        }
        require(
            !m.isAuthorized(d.paramsTimelock, ISolidCashModuleV3.setPriceProvider.selector),
            "the provider can be replaced on the 8h tier"
        );
        bytes4[] memory guardian = _guardianSelectors();
        for (uint256 i = 0; i < guardian.length; ++i) {
            require(m.isAuthorized(d.guardian, guardian[i]), "the guardian is missing a switch");
        }
        require(m.isAuthorized(d.spender, ISolidCashModuleV3.spend.selector), "the spender cannot spend");
        require(
            m.isAuthorized(d.creditSpender, ISolidCashModuleV3.spendCredit.selector), "the credit spender cannot spend"
        );
        address[4] memory keys = [d.spender, d.creditSpender, d.liquidationOperator, d.guardian];
        for (uint256 i = 0; i < keys.length; ++i) {
            // The backend never acts on a user's assets, never liquidates directly, never configures.
            require(!m.isAuthorized(keys[i], ISolidCashModuleV3.repayFromSafe.selector), "a key can repay for users");
            require(
                !m.isAuthorized(keys[i], ISolidCashModuleV3.repayFromCollateral.selector), "a key can deleverage users"
            );
            require(!m.isAuthorized(keys[i], ISolidCashModuleV3.liquidate.selector), "a key liquidates directly");
            require(!m.isAuthorized(keys[i], ISolidCashModuleV3.setParams.selector), "a key can configure");
        }
        require(m.isAuthorized(address(d.liquidator), ISolidCashModuleV3.liquidate.selector), "liquidator not granted");
        require(d.liquidator.module() == address(m), "liquidator serves another core");
        require(d.liquidator.settlementTreasury() == d.treasury, "liquidator pays another treasury");
        require(
            a.doesUserHaveRole(d.liquidationOperator, LIQUIDATION_OPERATOR_ROLE), "the operator cannot run liquidations"
        );
        // The float is the operator's and the owner's to move, and nobody else's: an open sweep lets
        // anyone stop liquidations, and pays the treasury at a moment of their choosing.
        address lq = address(d.liquidator);
        require(address(d.liquidator.authority()) == address(a), "the liquidator answers to another authority");
        require(d.liquidator.owner() == d.ownerTimelock, "the liquidator's owner is not the 48h timelock");
        require(a.canCall(d.liquidationOperator, lq, SolidLiquidatorV3.sweep.selector), "the operator cannot sweep");
        require(!a.isCapabilityPublic(lq, SolidLiquidatorV3.sweep.selector), "the liquidator's sweep is public");
        require(!a.isCapabilityPublic(lq, SolidLiquidatorV3.liquidate.selector), "liquidate is public");
        address[3] memory noFloat = [d.spender, d.creditSpender, d.guardian];
        for (uint256 i = 0; i < noFloat.length; ++i) {
            require(!a.canCall(noFloat[i], lq, SolidLiquidatorV3.sweep.selector), "a key can move the float");
        }

        // ---- immutables and code ----
        require(m.settlementTreasury() == d.treasury, "treasury mismatch");
        require(m.predecessor() == address(d.v2), "predecessor mismatch");
        require(m.v1Module() == d.v1Module, "v1 module mismatch");
        require(address(m.priceProvider()) == d.priceProvider, "provider mismatch");
        require(
            address(uint160(uint256(vm.load(address(m), ERC1967Utils.IMPLEMENTATION_SLOT)))) == address(d.coreImpl),
            "proxy implementation mismatch"
        );
        require(d.coreImpl.setters() == address(d.setters), "core points at other setters");
        require(d.setters.accounts() == address(d.accounts), "setters point at other accounts");
        require(m.cashHalfId() == d.coreImpl.cashHalfId(), "the proxy is not running the core");
        require(address(d.lens.v3()) == address(m) && address(d.lens.v2()) == address(d.v2), "lens wiring");
        _requirePredecessorAnswersIdle();
        _requireRetiredCoreInert();

        // ---- configuration: v2's, except v3's own share of the global debt cap ----
        Params memory mine = m.getParams();
        Params memory theirs = d.v2.getParams();
        require(mine.maxGlobalDebtUsd == d.v3MaxGlobalDebtUsd, "v3 global debt cap is not V3_MAX_GLOBAL_DEBT_USD");
        theirs.maxGlobalDebtUsd = d.v3MaxGlobalDebtUsd;
        require(keccak256(abi.encode(mine)) == keccak256(abi.encode(theirs)), "params differ from v2");
        require(m.borrowApyPerSecond() == d.v2.borrowApyPerSecond(), "rate differs from v2");
        require(m.maxEscrowedTokens() == EXPECTED_MAX_ESCROWED_TOKENS, "escrow bound is not the default");

        address[] memory tokens = d.v2.allowedTokens();
        require(
            m.allowedTokensLength() == tokens.length + _stockTokens().length,
            "token count is not v2's tokens plus the stock listings"
        );
        for (uint256 i = 0; i < tokens.length; ++i) {
            address t = tokens[i];
            require(
                keccak256(abi.encode(m.getTokenConfig(t))) == keccak256(abi.encode(d.v2.getTokenConfig(t))),
                "token config differs from v2"
            );
            require(m.repayTender(t) == d.v2.repayTender(t), "tender differs from v2");
            require(
                m.collateralRepayFeeBps(t) == _copyableRepayFee(d.v2.collateralRepayFeeBps(t), d.v2.getTokenConfig(t).liquidationBonusBps),
                "repay fee differs from v2"
            );
            require(m.tokenPaused(t) == d.v2.tokenPaused(t), "token pause differs from v2");
            (, bool usable,) = m.getPriceUsd(t);
            if (!usable) _explainUnusablePrice(askOnChain, t);
        }

        _verifyStocks(askOnChain);

        console.log("\n[verify] ownership, roles, wiring, v2 parity and stock listings: OK");
        if (d.v2.liquidationsPaused()) console.log("  NOTE: v2 has liquidations paused; v3 does not");
    }

    /**
     * @dev v3's repay paths ask v2 whether it is mid-call (`_requirePredecessorIdle`) and fail closed
     *      on any answer but the idle one. So the predecessor must give exactly that answer here, at
     *      top level, or every repayment on v3 would revert: v2's `processCollateralWithdrawal` for
     *      the v3 core, which has no withdrawal armed there, reverting `NoPendingWithdrawal`.
     */
    function _requirePredecessorAnswersIdle() internal {
        (bool ok, bytes memory ret) =
            address(d.v2).call(abi.encodeWithSignature("processCollateralWithdrawal(address)", address(d.module)));
        require(
            !ok && ret.length == 4 && bytes4(ret) == bytes4(keccak256("NoPendingWithdrawal()")),
            "the predecessor does not answer the idle probe: every v3 repayment would revert"
        );
    }

    /**
     * @dev The decision of Dec 7 2026 keeps v3 on the shared treasury, protected by the cross-core
     *      guard. The guard covers `predecessor` only, so every other core that settles to this
     *      treasury must be unable to take a payment: the retired Base core must be paused and owe
     *      nothing. Production only; skipped if that core no longer settles here.
     */
    function _requireRetiredCoreInert() internal view {
        if (d.qa) return;
        IRetiredCashCore retired = IRetiredCashCore(BASE_RETIRED_V2_CORE);
        if (retired.settlementTreasury() != d.treasury) return;
        require(retired.isPaused(), "the retired Base core 0xD512 is unpaused: v3's shared treasury is exposed");
        require(retired.totalDebtUsd() == 0, "the retired Base core 0xD512 carries debt: v3's shared treasury is exposed");
    }

    /// @dev Each stock share and stock token: listed with exactly the Nov 4 config, nothing else set.
    function _verifyStocks(address askOnChain) internal {
        ISolidCashModuleV3 m = d.module;
        bytes32 expected = keccak256(abi.encode(_stockConfig()));
        address[] memory list = _stockTokens();
        uint256 unpriced;
        for (uint256 i = 0; i < list.length; ++i) {
            address t = list[i];
            require(keccak256(abi.encode(m.getTokenConfig(t))) == expected, "stock listing differs from the Nov 4 config");
            require(!m.repayTender(t), "a stock listing is repay tender");
            require(m.collateralRepayFeeBps(t) == 0, "a stock listing has a repay fee");
            require(!m.tokenPaused(t), "a stock listing is paused");
            (, bool usable,) = m.getPriceUsd(t);
            if (!usable) {
                bytes memory answer = _ethCall(askOnChain, abi.encodeWithSignature("getPriceUsd(address)", t));
                (, bool onChain,) = abi.decode(answer, (uint256, bool, bool));
                if (!onChain) ++unpriced;
            }
        }
        console.log("  stock listings:", list.length);
        if (unpriced != 0) {
            console.log("  NOTE: stock listings with no usable price yet:", unpriced);
            console.log("        expected until the owner Safe signs the stock feeds batch (AddStockFeedsBase)");
        }
    }

    /**
     * @dev The repay fee v3 can hold for a token whose v2 fee is `fee` and whose bonus is `bonus`.
     *      v3's `setCollateralRepayFee` requires `fee < bonus`, but a v2 token can sit at `fee >= bonus`
     *      (the bonus can be lowered after the fee is set; v2 then charges the bonus). Copying that
     *      as is would revert mid-deploy, before the role handover. The copy is the largest fee v3
     *      accepts, one basis point below the bonus, or zero when the bonus is zero: never more than
     *      what v2 charges. Every live Base v2 fee was 0 on Dec 7 2026, so this is a guard, not a change.
     */
    function _copyableRepayFee(uint16 fee, uint16 bonus) internal pure returns (uint16) {
        if (fee < bonus) return fee;
        return bonus == 0 ? 0 : bonus - 1;
    }

    // ========================================= CHAIN READS =========================================

    /**
     * @dev A price can read as unusable in forge only because forge cannot run the token's feed (feeds
     *      built for opcodes newer than this project's London target; cbZEC itself is node-native).
     *      `askOnChain` shares the provider and, as verified, every token config, so its answer on
     *      chain is v3's. A token with no usable price on chain either is a real problem, flagged.
     */
    function _explainUnusablePrice(address askOnChain, address token) internal {
        bytes memory answer = _ethCall(askOnChain, abi.encodeWithSignature("getPriceUsd(address)", token));
        (uint256 price, bool usable,) = abi.decode(answer, (uint256, bool, bool));
        if (usable) console.log("  priced on chain (forge cannot run its feed):", token, price);
        else console.log("  WARNING: no usable price on chain for", token);
    }

    /// @dev Reads `to` at the node's latest block, outside forge's EVM.
    function _ethCall(address to, bytes memory data) internal returns (bytes memory) {
        return vm.rpc(
            "eth_call", string.concat('[{"to":"', vm.toString(to), '","data":"', vm.toString(data), '"},"latest"]')
        );
    }
}
