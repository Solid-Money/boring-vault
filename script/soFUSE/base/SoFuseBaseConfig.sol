// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

/**
 * soFUSE on Base: addresses and parameters shared by the deploy, handover, decoder and check scripts.
 *
 * Base gets a full soFUSE stack: RolesAuthority, vault, accountant, LayerZero teller, manager, withdraw
 * queue and solver. It takes Base FUSE (Fuse's LayerZero v1 wrapped FUSE) and is peered with the live
 * Fuse soFUSE teller, so shares move Fuse <-> Base. FUSE itself moves between the two vaults over the
 * Fuse token bridge (OriginalTokenBridge on Fuse, WrappedTokenBridge on Base), driven by the strategist.
 *
 * Every value below was read from the live Fuse soFUSE contracts on 2026-12-15.
 */
abstract contract SoFuseBaseConfig {
    // ── Chains ──────────────────────────────────────────────────────────────
    uint256 internal constant BASE_CHAIN_ID = 8453;
    uint256 internal constant FUSE_CHAIN_ID = 122;
    uint32 internal constant BASE_EID = 30184;
    uint32 internal constant FUSE_EID = 30138;
    // LayerZero v2 endpoint, same address on Fuse and Base.
    address internal constant LZ_ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;

    // Owns everything on Base until HandoverSoFuseBase runs.
    address internal constant DEPLOYER = 0x3B694d634981Ace4B64a27c48bffe19f1447779B;

    // ── Base ────────────────────────────────────────────────────────────────
    // 3/4, owns soUSD, soEUR, soETH and soBTC on Base, and is their tellers' LayerZero delegate.
    address internal constant BASE_SAFE = 0x5Eb1864D49ba5CeACc79CA861C20FcB922b5Eff3;
    // Fuse Token on Base: minted and burnt by the WrappedTokenBridge, 18 decimals.
    address internal constant BASE_FUSE = 0x01facC69EC7360640AA5898E852326752801674A;
    // The teller's native wrapper. Native ETH is never enabled as a deposit asset.
    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_BALANCER_VAULT = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    // soUSD's Base solver Safe, reused for soFUSE by the user's decision of 2026-12-15.
    address internal constant BASE_SOLVER_SAFE = 0xE33934Cc9C0cdDBc54d0d4B77FEDC3167E800E06;
    address internal constant BASE_WRAPPED_TOKEN_BRIDGE = 0x6041d22c7458A974Cb6E752D75D03D74dcCFf522;

    // ── Fuse soFUSE (owner and authority owner: Fuse Safe 0xBA30, 3/4) ──────
    address internal constant FUSE_SAFE = 0xBA308f2919aa20fbD58fc7406451077fe32F1F29;
    // The Fuse teller's LayerZero delegate (3/5, also the Voltage pool owner). Only it can set the
    // Fuse side of the Base pathway, so that goes in its own batch.
    address internal constant FUSE_DELEGATE_SAFE = 0x03709784c96aeaAa9Dd38Df14A23e996681b2C66;
    address internal constant FUSE_AUTHORITY = 0xA00e9c5002D8904b36DE3a5Ca7f0555e9ACd24B6;
    address internal constant FUSE_VAULT = 0xb33c8F0b0816fd147FCF896C594a3ef408845e2C;
    address internal constant FUSE_TELLER = 0x4Aa13c96d45FDF14731acEF8F6a2DBf17D6BD53c;
    address internal constant FUSE_ACCOUNTANT = 0xb29B5F760d38587f7F4C896C458B9EEB5CAd9C0C;
    address internal constant FUSE_MANAGER = 0xde292D873bacb930c1C626E23D6A8f379f7eFDb4;
    address internal constant FUSE_WFUSE = 0x0BE9e53fd7EDaC9F859882AfdDa116645287C629;
    address internal constant FUSE_ORIGINAL_TOKEN_BRIDGE = 0x691118FBDa4B78747B4C1B883ae4396Dac885651;

    // ── Vault ───────────────────────────────────────────────────────────────
    string internal constant NAME = "Solid Fuse";
    string internal constant SYMBOL = "soFUSE";
    uint8 internal constant DECIMALS = 18;

    // ── Accountant: copied from the Fuse soFUSE accountant ──────────────────
    address internal constant PAYOUT = 0x845703b9ffAdfbEBaDc6a9E23E1DDe39Fdec6A6b; // EOA, same on Base
    uint16 internal constant RATE_CHANGE_UPPER = 10100;
    uint16 internal constant RATE_CHANGE_LOWER = 9900;
    uint24 internal constant MIN_UPDATE_DELAY = 1000;
    uint16 internal constant PLATFORM_FEE = 0;
    uint16 internal constant PERFORMANCE_FEE = 1000;

    // ── Actors: the same keys hold these roles on the Fuse soFUSE authority ─
    // Both are backend EOAs, granted as on Fuse soFUSE: an accepted risk, not an oversight. The
    // strategist can run only the calls in the manage root the Safe sets. The rate updater is held to
    // the accountant's band (an update outside 99-101% pauses the accountant) and its 1000 s delay,
    // but in-band updates compound, so a stolen key can still move the rate about 1% per 1000 s.
    address internal constant STRATEGIST = 0x6f3334EC6355eD6f70100Cd1Cd6736505cd0F9b5; // STRATEGIST (7)
    address internal constant RATE_UPDATER = 0xBE7cDa9d1F046e90A898d01F686f4176b0d8b33F; // UPDATE_EXCHANGE_RATE (11)

    // ── Roles and selectors ─────────────────────────────────────────────────
    uint8 internal constant MANAGER_ROLE = 1;
    uint8 internal constant MINTER_ROLE = 2;
    uint8 internal constant BURNER_ROLE = 3;
    uint8 internal constant STRATEGIST_ROLE = 7;
    uint8 internal constant UPDATE_EXCHANGE_RATE_ROLE = 11;
    uint8 internal constant SOLVER_ROLE = 12;
    uint8 internal constant CAN_SOLVE_ROLE = 31;
    uint8 internal constant ONLY_QUEUE_ROLE = 32;
    uint8 internal constant SOLVER_ORIGIN_ROLE = 33;
    uint8 internal constant BULK_WITHDRAW_ROLE = 36;

    bytes4 internal constant VAULT_MANAGE = 0xf6e715d0; // manage(address,bytes,uint256)
    bytes4 internal constant VAULT_ENTER = 0x39d6ba32; // enter(...)
    bytes4 internal constant VAULT_EXIT = 0x18457e61; // exit(...)
    bytes4 internal constant ACCOUNTANT_UPDATE_RATE = 0x3458113d; // updateExchangeRate(uint96)
    bytes4 internal constant MANAGER_MANAGE_MERKLE = 0x244b0f6a; // manageVaultWithMerkleVerification(...)
    bytes4 internal constant TELLER_BRIDGE = 0x05921740; // bridge(uint96,address,bytes,address,uint256)
    bytes4 internal constant TELLER_DEPOSIT = 0x0efe6a8b; // deposit(address,uint256,uint256)
    bytes4 internal constant TELLER_BULK_WITHDRAW = 0x3e64ce99; // bulkWithdraw(address,uint256,uint256,address)
    bytes4 internal constant QUEUE_SOLVE = 0x412638dc; // solveOnChainWithdraws(...)
    bytes4 internal constant QUEUE_CANCEL_USER_WITHDRAWS = 0x9fff7e2a; // cancelUserWithdraws(...)
    bytes4 internal constant QUEUE_REQUEST = 0x6bb3b476; // requestOnChainWithdraw(...)
    bytes4 internal constant QUEUE_CANCEL_BY_ID = 0x08bf866e; // cancelOnChainWithdrawUsingRequestId(bytes32)
    bytes4 internal constant SOLVER_REDEEM_SOLVE = 0x5ff8a71f; // boringRedeemSolve(...)
    bytes4 internal constant SOLVER_BORING_SOLVE = 0x67aa0416; // boringSolve(...), queue callback

    // ── Queue: copied from the Fuse soFUSE queue's WFUSE settings ───────────
    bool internal constant TRACK_WITHDRAWS_ON_CHAIN = true;
    bool internal constant EXCESS_TO_SOLVER_NON_SELF_SOLVE = true;
    uint24 internal constant SECONDS_TO_MATURITY = 1;
    uint24 internal constant MINIMUM_SECONDS_TO_DEADLINE = 200_000;
    uint16 internal constant MIN_DISCOUNT = 1;
    uint16 internal constant MAX_DISCOUNT = 100;
    uint96 internal constant MINIMUM_SHARES = 0;

    // ── Teller pathway ──────────────────────────────────────────────────────
    uint128 internal constant MESSAGE_GAS_LIMIT = 300_000;

    // ── LayerZero: as the live soETH and soUSD Fuse <-> Base pathways ───────
    uint64 internal constant CONF_FUSE_TO_BASE = 5;
    uint64 internal constant CONF_BASE_TO_FUSE = 10;
    uint32 internal constant MAX_MESSAGE_SIZE = 10_000;

    address internal constant BASE_SEND_LIB = 0xB5320B0B3a13cC860893E2Bd79FCd7e13484Dda2;
    address internal constant BASE_RECEIVE_LIB = 0xc70AB6f32772f59fBfc23889Caf4Ba3376C84bAf;
    address internal constant BASE_EXECUTOR = 0x2CCA08ae69E0C44b18a57Ab2A87644234dAebaE4;
    address internal constant BASE_DVN_LZ_LABS = 0x9e059a54699a285714207b43B055483E78FAac25;
    address internal constant BASE_DVN_NETHERMIND = 0xcd37CA043f8479064e10635020c65FfC005d36f6;

    address internal constant FUSE_SEND_LIB = 0x2762409Baa1804D94D8c0bCFF8400B78Bf915D5B;
    address internal constant FUSE_RECEIVE_LIB = 0xB12514e226E50844E4655696c92c0c36B8A53141;
    address internal constant FUSE_EXECUTOR = 0xc905E74BEb8229E258c3C6E5bC0D6Cc54C534688;
    address internal constant FUSE_DVN_A = 0x795F8325aF292Ff6E58249361d1954893BE15Aff;
    address internal constant FUSE_DVN_B = 0x809CDE2AfcF8627312E87a6a7bbFFaB3F8F347c7;

    // ── Decoder (CREATE2 through forge-std CREATE2_FACTORY 0x4e59…956C; same address on Fuse and Base for one build) ──
    // V1 (salt ".v1", 0xb616A95011A37871Fb17f7F887b6105212b02176 on Fuse and Base, deployed 2026-12-15)
    // left adapterParams free, which let a strategist key pay a LayerZero airdrop out of the vault. It
    // was never in a live root. V2 sanitizes adapterParams; every root uses V2.
    address internal constant DECODER_V1 = 0xb616A95011A37871Fb17f7F887b6105212b02176;
    bytes32 internal constant DECODER_SALT = keccak256("solid.soFUSE.SolidSoFuseDecoderAndSanitizer.v2");

    // Deployed addresses are recorded here by DeploySoFuseBase and read by the other scripts.
    string internal constant RECORD = "deployments/addresses/Base/soFUSE.json";

    uint32 internal constant EXECUTOR_CONFIG_TYPE = 1;
    uint32 internal constant ULN_CONFIG_TYPE = 2;

    struct SetConfigParam {
        uint32 eid;
        uint32 configType;
        bytes config;
    }

    struct UlnConfig {
        uint64 confirmations;
        uint8 requiredDVNCount;
        uint8 optionalDVNCount;
        uint8 optionalDVNThreshold;
        address[] requiredDVNs;
        address[] optionalDVNs;
    }

    struct ExecutorConfig {
        uint32 maxMessageSize;
        address executor;
    }

    function _uln(uint32 eid, uint64 confirmations, address dvnLow, address dvnHigh)
        internal
        pure
        returns (SetConfigParam memory)
    {
        require(uint160(dvnLow) < uint160(dvnHigh), "DVNs must be sorted ascending");
        address[] memory dvns = new address[](2);
        dvns[0] = dvnLow;
        dvns[1] = dvnHigh;
        return SetConfigParam(
            eid, ULN_CONFIG_TYPE, abi.encode(UlnConfig(confirmations, 2, 0, 0, dvns, new address[](0)))
        );
    }

    function _executor(uint32 eid, address executor) internal pure returns (SetConfigParam memory) {
        return SetConfigParam(eid, EXECUTOR_CONFIG_TYPE, abi.encode(ExecutorConfig(MAX_MESSAGE_SIZE, executor)));
    }

    /// @dev The Fuse teller's side of the Base pathway, as the delegate Safe will set it.
    function _fuseSendConfig() internal pure returns (SetConfigParam[] memory send) {
        send = new SetConfigParam[](2);
        send[0] = _uln(BASE_EID, CONF_FUSE_TO_BASE, FUSE_DVN_A, FUSE_DVN_B);
        send[1] = _executor(BASE_EID, FUSE_EXECUTOR);
    }

    function _fuseReceiveConfig() internal pure returns (SetConfigParam[] memory receive_) {
        receive_ = new SetConfigParam[](1);
        receive_[0] = _uln(BASE_EID, CONF_BASE_TO_FUSE, FUSE_DVN_A, FUSE_DVN_B);
    }
}

interface ILayerZeroEndpointConfig {
    function setConfig(address oapp, address lib, SoFuseBaseConfig.SetConfigParam[] calldata params) external;
    function getConfig(address oapp, address lib, uint32 eid, uint32 configType)
        external
        view
        returns (bytes memory);
    function delegates(address oapp) external view returns (address);
    function getSendLibrary(address sender, uint32 eid) external view returns (address);
    function getReceiveLibrary(address receiver, uint32 eid) external view returns (address, bool);
}
