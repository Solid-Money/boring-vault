// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Script} from "forge-std/Script.sol";

interface ISafeOwners {
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
}

/// @dev What every cash core and liquidator answers.
interface ICashCoreAuth {
    function owner() external view returns (address);
    function authority() external view returns (address);
    function settlementTreasury() external view returns (address);
}

interface ILiquidatorView {
    function module() external view returns (address);
    function settlementTreasury() external view returns (address);
    function owner() external view returns (address);
    function authority() external view returns (address);
}

/**
 * @title LiquidationPhase0Config
 * @notice The live cash cores, their governance, and the checks both phase 0 scripts share.
 *
 * @dev Phase 0 of the liquidation service (solid-backend #2507): one liquidator per core whose
 *      immutable `settlementTreasury` is that chain's Liquidation Safe, a 2-of-3 Safe that holds
 *      the repay float and receives everything seized. The cores' own settlement treasury, the EOA
 *      0x6c40, is immutable in each core and keeps receiving the repayment leg.
 *
 *      Every address below was read from the chain on Dec 21 2026, and the scripts re-read it:
 *        Fuse v2  core 0xa98f, owner + authority owner: Safe 0xBA30 (3 of n), authority 0x058C
 *        Base v2  core 0x47A5, owner + authority owner: Safe 0x5Eb1 (3 of n), authority 0x306D
 *        Base v3  core 0x29F2, owner + authority owner: 48h timelock 0x5798, authority 0x38e3;
 *                 the timelock's proposer and executor is the same Safe 0x5Eb1
 */
abstract contract LiquidationPhase0Config is Script {
    uint256 internal constant FUSE_CHAIN_ID = 122;
    uint256 internal constant BASE_CHAIN_ID = 8453;

    address internal constant FUSE_V2_CORE = 0xa98f2D4b79A465B265F68F745f5048BC369DA999;
    address internal constant FUSE_V2_AUTHORITY = 0x058CA721e21492ad72979f9Fb52410f6DA588800;
    address internal constant FUSE_OWNER_SAFE = 0xBA308f2919aa20fbD58fc7406451077fe32F1F29;

    address internal constant BASE_V2_CORE = 0x47A5e832E1178726dd13AdD762774A704878AD98;
    address internal constant BASE_V2_AUTHORITY = 0x306D7a1c938A6fe5464b02982357d745E5464aa2;
    address internal constant BASE_OWNER_SAFE = 0x5Eb1864D49ba5CeACc79CA861C20FcB922b5Eff3;

    address internal constant BASE_V3_CORE = 0x29F22817537f45244fB78ac48aC50d20E21C2Df6;
    address internal constant BASE_V3_AUTHORITY = 0x38e358f09480C5c946f736219AD5e5CD9cc28C74;
    address internal constant BASE_V3_OWNER_TIMELOCK = 0x57980e69DF51f6e8f98374A0Cd4f037a122C179D;

    /// @dev The cores' settlement treasury, an EOA: a Liquidation Safe must not be it.
    address internal constant CORE_TREASURY = 0x6c404c244e1aD2E1CE525492EbBd4a9C12E458aa;

    /// @dev The role numbers both deploy scripts use, on every one of these authorities.
    uint8 internal constant LIQUIDATOR_ROLE = 4;
    uint8 internal constant LIQUIDATION_OPERATOR_ROLE = 5;

    /// @dev `liquidate(address,address,uint256,address)`: the same signature on cores and liquidators.
    bytes4 internal constant LIQUIDATE = 0x3de2f6b2;
    /// @dev `sweep(address)`: open to anyone on v2, role-gated on v3.
    bytes4 internal constant SWEEP = 0x01681a62;

    struct Core {
        string key;
        /// @dev Its key in LiquidationPhase0.json, e.g. LiquidatorFuseV2.
        string jsonKey;
        bool v3;
        address core;
        address authority;
        /// @dev Who signs role changes: the owner Safe, or the v3 timelock.
        address governor;
    }

    function _cores() internal view returns (Core[] memory cores) {
        if (block.chainid == FUSE_CHAIN_ID) {
            cores = new Core[](1);
            cores[0] = Core("fuse-v2", "LiquidatorFuseV2", false, FUSE_V2_CORE, FUSE_V2_AUTHORITY, FUSE_OWNER_SAFE);
        } else if (block.chainid == BASE_CHAIN_ID) {
            cores = new Core[](2);
            cores[0] = Core("base-v2", "LiquidatorBaseV2", false, BASE_V2_CORE, BASE_V2_AUTHORITY, BASE_OWNER_SAFE);
            cores[1] =
                Core("base-v3", "LiquidatorBaseV3", true, BASE_V3_CORE, BASE_V3_AUTHORITY, BASE_V3_OWNER_TIMELOCK);
        } else {
            revert("Fuse (122) or Base (8453) only");
        }
        for (uint256 i = 0; i < cores.length; ++i) {
            ICashCoreAuth c = ICashCoreAuth(cores[i].core);
            require(c.owner() == cores[i].governor, string.concat(cores[i].key, ": core owner moved"));
            require(c.authority() == cores[i].authority, string.concat(cores[i].key, ": core authority moved"));
            require(
                ICashCoreAuth(cores[i].authority).owner() == cores[i].governor,
                string.concat(cores[i].key, ": authority owner moved")
            );
            require(c.settlementTreasury() == CORE_TREASURY, string.concat(cores[i].key, ": core treasury moved"));
        }
    }

    function _chainName() internal view returns (string memory) {
        return block.chainid == FUSE_CHAIN_ID ? "Fuse" : "Base";
    }

    /// @dev Where the deploy script records the liquidators and the roles script reads them.
    function _addressesFile() internal view returns (string memory) {
        return string.concat("deployments/addresses/", _chainName(), "/LiquidationPhase0.json");
    }

    /**
     * @dev A Liquidation Safe is a deployed Safe with at least two signatures required, at least
     *      three owners, and none of the keys or Safes that already govern the cores.
     */
    function _checkLiquidationSafe(address safe, address deployer) internal view {
        require(safe.code.length != 0, "LIQUIDATION_SAFE has no code: deploy the Safe first");
        ISafeOwners s = ISafeOwners(safe);
        uint256 threshold = s.getThreshold();
        address[] memory owners = s.getOwners();
        require(threshold >= 2, "LIQUIDATION_SAFE: threshold below 2");
        require(owners.length >= 3, "LIQUIDATION_SAFE: fewer than 3 owners");
        require(
            safe != CORE_TREASURY && safe != FUSE_OWNER_SAFE && safe != BASE_OWNER_SAFE
                && safe != BASE_V3_OWNER_TIMELOCK,
            "LIQUIDATION_SAFE is an existing treasury or governance address"
        );
        for (uint256 i = 0; i < owners.length; ++i) {
            require(owners[i] != deployer, "the deployer must not own the Liquidation Safe");
            require(owners[i] != CORE_TREASURY, "the treasury EOA must not own the Liquidation Safe");
        }
    }
}
