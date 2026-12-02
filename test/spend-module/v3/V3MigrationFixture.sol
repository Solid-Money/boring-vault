// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {SolidCashModuleV2} from "src/spend-module/v2/SolidCashModuleV2.sol";
import {SolidCashModuleV2Setters} from "src/spend-module/v2/SolidCashModuleV2Setters.sol";
import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {SolidCashModuleV3} from "src/spend-module/v3/SolidCashModuleV3.sol";
import {SolidCashModuleV3Setters} from "src/spend-module/v3/SolidCashModuleV3Setters.sol";
import {SolidCashModuleV3Accounts} from "src/spend-module/v3/SolidCashModuleV3Accounts.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {SpendingLimit} from "src/spend-module/libraries/SpendingLimitLib.sol";
import {Mode, Params} from "src/spend-module/v2/SolidCashTypes.sol";

import {MockSafe} from "../mocks/MockSafe.sol";
import {V3Fixture} from "./V3Fixture.sol";

/**
 * @notice `V3Fixture` with a REAL `SolidCashModuleV2` as v3's predecessor, configured like the live
 *         Base core, and `mover`: a cardholder registered on v2, the shape every move starts from.
 */
abstract contract V3MigrationFixture is V3Fixture {
    SolidCashModuleV2 internal v2;
    MockSafe internal mover;

    bytes32 internal constant TERMS = keccak256("solid-stocks-terms-2026-11-30");

    function _predecessor() internal override returns (address) {
        SolidCashModuleV2Setters v2Setters = new SolidCashModuleV2Setters(owner, address(authority), treasury, v1Module);
        v2 = new SolidCashModuleV2(owner, address(authority), treasury, v1Module, address(provider));

        vm.startPrank(owner);
        v2.setSettersImpl(address(v2Setters));
        SolidCashModuleV2Setters(address(v2)).setParams(_params());
        SolidCashModuleV2Setters(address(v2)).allowToken(address(soUSD), _sousdConfig());
        SolidCashModuleV2Setters(address(v2)).allowToken(address(usdt), _usdtConfig());
        SolidCashModuleV2Setters(address(v2)).setRepayTender(address(soUSD), true);
        authority.setRoleCapability(SPENDER_ROLE, address(v2), SolidCashModuleV2.spend.selector, true);
        authority.setRoleCapability(CREDIT_SPENDER_ROLE, address(v2), SolidCashModuleV2.spendCredit.selector, true);
        authority.setRoleCapability(GUARDIAN_ROLE, address(v2), SolidCashModuleV2Setters.setSafePaused.selector, true);
        vm.stopPrank();

        return address(v2);
    }

    function setUp() public virtual override {
        super.setUp();

        // A cardholder on v2, the shape the Stocks move starts from.
        mover = new MockSafe();
        mover.enableModule(address(v2));
        soUSD.mint(address(mover), 100_000e6);
        usdt.mint(address(mover), 100_000e6);

        vm.prank(address(mover));
        v2.registerSafe(10_000e6, 100_000e6, 3600);
    }

    /// @dev The app's move batch, minus the escrow withdrawals (none of these tests leave v2 escrow).
    function _move(MockSafe s) internal {
        s.disableModule(address(v2));
        s.enableModule(address(module));
        vm.prank(address(s));
        module.registerSafe(0, 0, 0);
    }

    function _v2SetMode(Mode mode) internal {
        vm.prank(address(mover));
        v2.setMode(mode);
    }

    function _one(address token) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = token;
    }

    function _oneAmount(uint256 amount) internal pure returns (uint256[] memory list) {
        list = new uint256[](1);
        list[0] = amount;
    }
}
