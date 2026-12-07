// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {console} from "forge-std/console.sol";
import {Script} from "forge-std/Script.sol";
import {ERC20} from "@solmate/tokens/ERC20.sol";

import {PriceFeedConfigV2, PriceFeedKindV2} from "src/spend-module/v2/interfaces/ISolidPriceProviderV2.sol";
import {ChainlinkQuoteAdapter} from "src/spend-module/v2/adapters/ChainlinkQuoteAdapter.sol";
import {SolidPriceProviderV2} from "src/spend-module/v2/SolidPriceProviderV2.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";

interface IChainlinkFeed {
    function description() external view returns (string memory);
    function decimals() external view returns (uint8);
}

interface IStockAccountant {
    function vault() external view returns (address);
    function base() external view returns (address);
}

/**
 * @title AddStockFeedsBase
 * @notice Builds the owner-Safe batch that gives the shared Base price provider a price for the nine
 *         stock tokens and their vault shares, so the 18 stock listings the v3 deploy made become
 *         usable. Feeds only: it lists nothing on any core, and never touches v2's allowlist.
 *
 * @dev Nothing here is broadcast. It simulates the batch on a Base fork as the owner Safe, verifies
 *      the end state, and writes a Safe Transaction Builder file for its signers:
 *
 *        forge script script/spend-module/v3/base/AddStockFeedsBase.s.sol --tc AddStockFeedsBase \
 *          --rpc-url base
 *
 *      Set `V3_MODULE` (the v3 proxy) to also check that v3 prices every listing after the batch.
 *      Sign it right after the v3 deploy; until then the stock listings are simply unusable.
 *
 *      Per stock, three calls, in this order because each needs the previous (the Nov 4 2026 batch,
 *      `AddBaseStockVaults`, minus its v2 `allowToken`):
 *        1. `adapter.setQuote`        the stock token on its Coinbase feed, 4-day bound;
 *        2. `provider.setTokenConfig` the stock token, `EXTERNAL_ADAPTER`;
 *        3. `provider.setTokenConfig` the share, `VEDA_ACCOUNTANT`: accountant rate x stock price,
 *                                     7-day bound.
 *
 *      Bands as Nov 4: provider $5-$10k inside the module's $2-$20k. The 4-day feed bound keeps
 *      stocks usable over weekends at the last close (decided Nov 4 2026).
 *
 *      **The stock tokens are not EVM bytecode** (code `0xef`), so forge cannot run them. Their
 *      `decimals` and `symbol` are mocked with what the live node returns (8, AAPLc...); a Safe UI
 *      simulator may fail on calls 2 and 3 of each stock though the chain does not.
 */
contract AddStockFeedsBase is Script {
    uint256 internal constant BASE_CHAIN_ID = 8453;

    address internal constant OWNER_SAFE = 0x5Eb1864D49ba5CeACc79CA861C20FcB922b5Eff3;
    address internal constant PROVIDER = 0x57b99807DFF5894be367889B98D82017DA9a441a;
    address internal constant ADAPTER = 0xA324a57970c661271c02405F3d08B66DC9cc5d06;

    string internal constant OUT = "deployments/safe-batches/base-cash-v3-stock-feeds.json";

    uint64 internal constant FEED_STALENESS = 4 days;
    uint64 internal constant ACCOUNTANT_STALENESS = 7 days;
    uint8 internal constant DECIMALS = 8;
    uint96 internal constant PROVIDER_MIN = 5e6;
    uint96 internal constant PROVIDER_MAX = 10_000e6;

    struct Stock {
        string symbol; // soAAPL
        address share;
        address accountant;
        string stockSymbol; // AAPLc
        address stock;
        address feed;
        string feedDescription;
    }

    struct Call {
        address to;
        bytes data;
    }

    Call[] internal calls;

    function run() external {
        require(block.chainid == BASE_CHAIN_ID, "Base (8453) only");
        require(
            SolidPriceProviderV2(PROVIDER).hasRole(keccak256("PRICE_ADMIN_ROLE"), OWNER_SAFE),
            "the owner Safe is not the provider's price admin"
        );
        require(ChainlinkQuoteAdapter(ADAPTER).owner() == OWNER_SAFE, "the owner Safe does not own the adapter");

        Stock[] memory stocks = _stocks();
        for (uint256 i = 0; i < stocks.length; ++i) {
            // Values read from the live node; forge cannot execute these tokens.
            vm.mockCall(stocks[i].stock, abi.encodeWithSignature("decimals()"), abi.encode(DECIMALS));
            vm.mockCall(stocks[i].stock, abi.encodeWithSignature("symbol()"), abi.encode(stocks[i].stockSymbol));
            _checkInputs(stocks[i]);
            _queue(stocks[i]);
        }

        _simulate();
        _verify(stocks);
        _write();
    }

    // ========================================= STOCKS =========================================

    /// @dev Share, accountant, stock and feed per stock; `_checkInputs` re-reads every pairing.
    function _stocks() internal pure returns (Stock[] memory s) {
        s = new Stock[](9);
        s[0] = Stock("soAAPL", 0xBfe0BF0097D9AB28928ecaCdA3e33366B36517cd, 0x4680628a36De316773e3DeaA8CdF44561F60F8DF, "AAPLc", 0xb200000000000000000000C2e324d24d7eEcd1fb, 0x787f13dEa48Db0897CbCDD985de77809D837F988, "Coinbase AAPL");
        s[1] = Stock("soNVDA", 0x801FBB9b163271893a62dFB8568b94f4A067B9Cb, 0xef6131Cf3E4092ADffD932E5992BA373B8f8875B, "NVDAc", 0xb20000000000000000000078ee7ce2fE4908108C, 0x04689a41629776563E6822F76f2e57D148d28513, "Coinbase NVDA");
        s[2] = Stock("soAMZN", 0xb18892DA9964D0AcB29BCfEFd4E79A63c71Ace3D, 0x04C576fd32d4E5733Ac922c53221b4E8AA60AB87, "AMZNc", 0xb200000000000000000000d9192b6B456483C2E8, 0x06A8E4b3aBB3B7543d8396FB2B763d22820cB295, "Coinbase AMZN");
        s[3] = Stock("soMSFT", 0xf8aA640c64F9920A6609C680551670239233ba19, 0xD8833EeBCCfe9b01f442c5244b8F20C69296D4Dd, "MSFTc", 0xB200000000000000000000Ab99cFa739E253872B, 0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c, "Coinbase MSFT");
        s[4] = Stock("soMETA", 0x79df65b0Db55F044C1AA6d223E9759EF87830e1F, 0x3768165FCe98d5cc03dd46a636eF4b986a15E762, "METAc", 0xb2000000000000000000008bC8786B856E61707C, 0x6526aE6797A76123638b863AeE4dD27Ba4E4b27D, "Coinbase META");
        s[5] = Stock("soTSLA", 0xA684417Baad4ba0EFE9657081F972f278e8fefB5, 0xD2Ad55c55489f55dd68dd2bFC6cA721BBFab6AC8, "TSLAc", 0xb2000000000000000000001e800a7f5189430cD0, 0xFaf869185383a24F8cb00e27BdA6b63B9905DCb4, "Coinbase TSLA");
        s[6] = Stock("soGOOGL", 0x0311d575c843A64c8114a665e75BB9b6b830c1b4, 0x6E01c2560109DaA65106D3Dc27886a71Da94379b, "GOOGLc", 0xb2000000000000000000002D0BA3164cc74f58B7, 0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2, "Coinbase GOOGL");
        s[7] = Stock("soSPCX", 0x48B6ce342AA649f0fA5C15ee21b01B0dAd114d59, 0x23d5907A726DB400b4CC654aF3ee91Ecbd885663, "SPCXc", 0xb2000000000000000000007b9fcbd005511aCBd5, 0x6A634B235903C4ad6376892180d6fF8612e3Fa68, "Coinbase SPCX");
        // soANT: PR #34; its feed reads "Coinbase ANT / USD", a different format from the other eight.
        s[8] = Stock("soANT", 0xD1DA346d1037B64BF05345A17bFb60C2E8e04F8d, 0x1E1073f1eB0248FB676875aC202715999630bDf1, "ANTc", 0xb20000000000000000000016e38FD364d271Ba28, 0xeEDc7412E991a3F2BD693eb2aC7fB0F27d4660dA, "Coinbase ANT / USD");
    }

    // ========================================= BUILD =========================================

    function _queue(Stock memory v) private {
        calls.push(
            Call(
                ADAPTER,
                abi.encodeCall(ChainlinkQuoteAdapter.setQuote, (v.stock, v.feed, FEED_STALENESS, address(0), 0))
            )
        );

        PriceFeedConfigV2 memory stockFeed = PriceFeedConfigV2({
            kind: PriceFeedKindV2.EXTERNAL_ADAPTER,
            tokenDecimals: DECIMALS,
            baseDecimals: 0,
            maxStaleness: FEED_STALENESS,
            source: ADAPTER,
            baseAsset: address(0),
            pegPriceUsd: 0,
            minPriceUsd: PROVIDER_MIN,
            maxPriceUsd: PROVIDER_MAX,
            pairIndex: 0
        });
        calls.push(Call(PROVIDER, abi.encodeCall(SolidPriceProviderV2.setTokenConfig, (v.stock, stockFeed))));

        PriceFeedConfigV2 memory shareFeed = PriceFeedConfigV2({
            kind: PriceFeedKindV2.VEDA_ACCOUNTANT,
            tokenDecimals: DECIMALS,
            baseDecimals: DECIMALS,
            maxStaleness: ACCOUNTANT_STALENESS,
            source: v.accountant,
            baseAsset: v.stock,
            pegPriceUsd: 0,
            minPriceUsd: PROVIDER_MIN,
            maxPriceUsd: PROVIDER_MAX,
            pairIndex: 0
        });
        calls.push(Call(PROVIDER, abi.encodeCall(SolidPriceProviderV2.setTokenConfig, (v.share, shareFeed))));
    }

    // ========================================= CHECKS =========================================

    /// @dev Every hardcoded address is re-read from the chain, so a typo fails here, not at signing.
    function _checkInputs(Stock memory v) private view {
        require(v.share.code.length > 0, string.concat(v.symbol, ": share has no code"));
        require(
            keccak256(bytes(ERC20(v.share).symbol())) == keccak256(bytes(v.symbol)), string.concat(v.symbol, ": symbol")
        );
        require(ERC20(v.share).decimals() == DECIMALS, string.concat(v.symbol, ": decimals"));
        require(IStockAccountant(v.accountant).vault() == v.share, string.concat(v.symbol, ": accountant vault"));
        require(IStockAccountant(v.accountant).base() == v.stock, string.concat(v.symbol, ": accountant base"));
        require(
            keccak256(bytes(IChainlinkFeed(v.feed).description())) == keccak256(bytes(v.feedDescription)),
            string.concat(v.symbol, ": feed description")
        );
        require(IChainlinkFeed(v.feed).decimals() == DECIMALS, string.concat(v.symbol, ": feed decimals"));
    }

    function _simulate() private {
        console.log("\n=== simulating %s calls as the owner Safe ===", calls.length);
        vm.startPrank(OWNER_SAFE);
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

    /// @dev The provider must price every stock and share; with `V3_MODULE` set, so must v3.
    function _verify(Stock[] memory stocks) private view {
        console.log("\n=== end state ===");
        address v3 = vm.envOr("V3_MODULE", address(0));
        for (uint256 i = 0; i < stocks.length; ++i) {
            Stock memory v = stocks[i];
            (uint256 stockPrice, bool stockUsable) = SolidPriceProviderV2(PROVIDER).priceUsd(v.stock);
            require(stockUsable, string.concat(v.stockSymbol, ": provider cannot price it"));
            (uint256 sharePrice, bool shareUsable) = SolidPriceProviderV2(PROVIDER).priceUsd(v.share);
            require(shareUsable, string.concat(v.symbol, ": provider cannot price it"));

            if (v3 != address(0)) {
                (, bool u1, bool b1) = ISolidCashModuleV3(v3).getPriceUsd(v.stock);
                (, bool u2, bool b2) = ISolidCashModuleV3(v3).getPriceUsd(v.share);
                require(u1 && b1, string.concat(v.stockSymbol, ": v3 cannot price it in band"));
                require(u2 && b2, string.concat(v.symbol, ": v3 cannot price it in band"));
            }

            console.log(
                string.concat("  ", v.symbol, " $", _usd(sharePrice), "  ", v.stockSymbol, " $", _usd(stockPrice))
            );
        }
        if (v3 == address(0)) console.log("  (set V3_MODULE after the deploy to check v3 prices them too)");
    }

    function _usd(uint256 micro) private pure returns (string memory) {
        uint256 cents = (micro % 1e6) / 1e4;
        return string.concat(vm.toString(micro / 1e6), ".", cents < 10 ? "0" : "", vm.toString(cents));
    }

    // ========================================= OUTPUT =========================================

    function _write() private {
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
            '{\n  "version": "1.0",\n  "chainId": "8453",\n  "createdAt": ',
            vm.toString(block.timestamp * 1000),
            ',\n  "meta": {\n    "name": "Base cash v3: stock and stock-share price feeds",\n    "description": ',
            '"Feeds only, for the 18 stock listings on the v3 core. Per stock (AAPL, NVDA, AMZN, MSFT, META, TSLA, GOOGL, SPCX, ANT), 3 calls: setQuote(stock, Coinbase feed, 4d) + setTokenConfig(stock, EXTERNAL_ADAPTER) + setTokenConfig(share, VEDA_ACCOUNTANT, 7d). Lists nothing on any core. The stock tokens are node-implemented B20s (code 0xef): a simulator may fail on calls 2-3 of each stock though the chain does not.",\n    "txBuilderVersion": "1.16.5",\n    "createdFromSafeAddress": "',
            vm.toString(OWNER_SAFE),
            '"\n  },\n  "transactions": [',
            txs,
            "\n  ]\n}\n"
        );

        vm.writeFile(OUT, json);
        console.log("\nwrote %s (%s transactions)", OUT, calls.length);
    }
}
