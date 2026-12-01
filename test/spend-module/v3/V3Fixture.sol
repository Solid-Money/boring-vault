// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {Test} from "@forge-std/Test.sol";

import {Authority} from "@solmate/auth/Auth.sol";
import {RolesAuthority} from "@solmate/auth/authorities/RolesAuthority.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {SolidCashModuleV3} from "src/spend-module/v3/SolidCashModuleV3.sol";
import {SolidCashModuleV3Setters} from "src/spend-module/v3/SolidCashModuleV3Setters.sol";
import {SolidCashModuleV3Accounts} from "src/spend-module/v3/SolidCashModuleV3Accounts.sol";
import {ISolidCashModuleV3} from "src/spend-module/v3/interfaces/ISolidCashModuleV3.sol";
import {SolidLiquidatorV3} from "src/spend-module/v3/SolidLiquidatorV3.sol";
import {Mode, Params, TokenConfig} from "src/spend-module/v2/SolidCashTypes.sol";

import {MockSafe} from "../mocks/MockSafe.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {MockPriceProviderV2} from "../v2/mocks/MockPriceProviderV2.sol";

/**
 * @notice Shared deployment for the v3 suites: one `ERC1967Proxy` in front of the three halves,
 *         initialised in the proxy's constructor, with the real role table.
 *
 * @dev Mirrors `V2Fixture` name for name, so the v2 security suites run against v3 with their
 *      assertions unchanged: `module` is the proxy addressed through `ISolidCashModuleV3`, which
 *      reaches all three halves. The roles are granted on a fresh solmate `RolesAuthority`, the same
 *      contract the Base deployment uses, against the PROXY address.
 *
 *      `liquidationOperator` is its own key and holds no spender role, because the two-key split is
 *      the property several suites assert.
 */
abstract contract V3Fixture is Test {
    uint8 internal constant SPENDER_ROLE = 1;
    uint8 internal constant CREDIT_SPENDER_ROLE = 2;
    uint8 internal constant GUARDIAN_ROLE = 3;
    uint8 internal constant LIQUIDATOR_ROLE = 4;
    uint8 internal constant LIQUIDATION_OPERATOR_ROLE = 5;

    uint256 internal constant WAD = 1e18;

    address internal owner = makeAddr("owner");
    address internal spender = makeAddr("spender");
    address internal creditSpender = makeAddr("creditSpender");
    address internal guardian = makeAddr("guardian");
    address internal liquidationOperator = makeAddr("liquidationOperator");
    address internal outsider = makeAddr("outsider");
    address internal treasury = makeAddr("treasury");
    address internal v1Module = makeAddr("v1Module");

    RolesAuthority internal authority;
    MockPriceProviderV2 internal provider;
    ISolidCashModuleV3 internal module;
    SolidCashModuleV3 internal coreImpl;
    SolidCashModuleV3Setters internal settersImpl;
    SolidCashModuleV3Accounts internal accountsImpl;
    SolidLiquidatorV3 internal liquidator;
    MockSafe internal safe;
    MockToken internal soUSD;
    MockToken internal usdt;

    uint64 internal constant GRACE = 1 days;
    uint256 internal constant MAX_PER_TX = 25_000e6;
    uint256 internal constant DAILY = 25_000e6;
    uint256 internal constant MONTHLY = 250_000e6;
    uint256 internal constant MAX_FORCED = 25_000e6;

    function setUp() public virtual {
        vm.warp(1_750_000_000);

        soUSD = new MockToken("Solid USD", "soUSD", 6);
        usdt = new MockToken("Tether", "USDT", 6);

        provider = new MockPriceProviderV2();
        provider.setPrice(address(soUSD), 1e6);
        provider.setPrice(address(usdt), 1e6);

        authority = new RolesAuthority(owner, Authority(address(0)));

        module = ISolidCashModuleV3(address(_deployCore(_predecessor())));
        liquidator = new SolidLiquidatorV3(owner, address(authority), address(module), treasury);

        vm.startPrank(owner);
        _grantRoles();
        module.setParams(_params());
        module.allowToken(address(soUSD), _sousdConfig());
        module.allowToken(address(usdt), _usdtConfig());
        // Launch tender: soUSD only, so USDT is the negative case throughout.
        module.setRepayTender(address(soUSD), true);
        vm.stopPrank();

        safe = new MockSafe();
        safe.enableModule(address(module));
        soUSD.mint(address(safe), 100_000e6);
        usdt.mint(address(safe), 100_000e6);

        vm.prank(address(safe));
        module.registerSafe(0, 0, 0);

        // The float the liquidator repays out of. Treasury money; `sweep` returns it.
        soUSD.mint(address(liquidator), 1_000_000e6);
    }

    /// @dev The v2 core a suite migrates from, or zero. Zero by default: most suites are about v3 alone.
    function _predecessor() internal virtual returns (address) {
        return address(0);
    }

    /// @dev Builds the three halves bottom-up and a proxy initialised in its own constructor.
    function _deployCore(address predecessor) internal returns (ERC1967Proxy proxy) {
        accountsImpl = new SolidCashModuleV3Accounts(treasury, v1Module, predecessor);
        settersImpl = new SolidCashModuleV3Setters(address(accountsImpl), treasury, v1Module, predecessor);
        coreImpl = new SolidCashModuleV3(address(settersImpl), treasury, v1Module, predecessor);
        proxy = new ERC1967Proxy(
            address(coreImpl),
            abi.encodeCall(SolidCashModuleV3Setters.initialize, (owner, address(authority), address(provider)))
        );
    }

    function _grantRoles() internal {
        address core = address(module);

        authority.setRoleCapability(SPENDER_ROLE, core, ISolidCashModuleV3.spend.selector, true);

        authority.setRoleCapability(CREDIT_SPENDER_ROLE, core, ISolidCashModuleV3.spendCredit.selector, true);
        authority.setRoleCapability(CREDIT_SPENDER_ROLE, core, ISolidCashModuleV3.bookForcedSpend.selector, true);
        authority.setRoleCapability(CREDIT_SPENDER_ROLE, core, ISolidCashModuleV3.adjustBookedSpend.selector, true);
        authority.setRoleCapability(CREDIT_SPENDER_ROLE, core, ISolidCashModuleV3.reverseSpend.selector, true);

        authority.setRoleCapability(GUARDIAN_ROLE, core, ISolidCashModuleV3.pause.selector, true);
        authority.setRoleCapability(GUARDIAN_ROLE, core, ISolidCashModuleV3.setTokenPaused.selector, true);
        authority.setRoleCapability(GUARDIAN_ROLE, core, ISolidCashModuleV3.setLiquidationsPaused.selector, true);

        // The role goes to the CONTRACT. An EOA here would reopen the extraction the split closes.
        authority.setRoleCapability(LIQUIDATOR_ROLE, core, ISolidCashModuleV3.liquidate.selector, true);
        authority.setUserRole(address(liquidator), LIQUIDATOR_ROLE, true);

        authority.setRoleCapability(
            LIQUIDATION_OPERATOR_ROLE, address(liquidator), SolidLiquidatorV3.liquidate.selector, true
        );
        // Returning the float is the operator's call too: `sweep` is no longer open to anyone.
        authority.setRoleCapability(
            LIQUIDATION_OPERATOR_ROLE, address(liquidator), SolidLiquidatorV3.sweep.selector, true
        );
        authority.setUserRole(liquidationOperator, LIQUIDATION_OPERATOR_ROLE, true);

        authority.setUserRole(spender, SPENDER_ROLE, true);
        authority.setUserRole(creditSpender, CREDIT_SPENDER_ROLE, true);
        authority.setUserRole(guardian, GUARDIAN_ROLE, true);
    }

    /// @dev Kept for parity with `V2Fixture`: a raw call to the proxy, bubbling the revert data.
    function _callSetters(bytes memory data) internal {
        (bool ok, bytes memory ret) = address(module).call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function _params() internal pure virtual returns (Params memory) {
        return Params({
            maxPerTxUsd: MAX_PER_TX,
            maxDailyLimitUsd: DAILY,
            maxMonthlyLimitUsd: MONTHLY,
            defaultDailyLimitUsd: DAILY,
            defaultMonthlyLimitUsd: MONTHLY,
            maxDebtPerSafeUsd: 25_000e6,
            maxGlobalDebtUsd: 250_000e6,
            maxForcedSpendUsd: MAX_FORCED,
            dustFloorUsd: 0,
            minPositionUsd: 25e6,
            targetLtvBps: 9_500,
            closeFactorBps: 5_000,
            maxAdjustmentBps: 2_500,
            modeDelay: 0,
            limitRaiseDelay: 0,
            collateralWithdrawDelay: 5 minutes,
            liquidationGracePeriod: GRACE,
            graceFloorHf: 0.95e18,
            paramChangeDelay: GRACE,
            limitWaiveDelay: 1 hours
        });
    }

    function _sousdConfig() internal pure returns (TokenConfig memory) {
        return TokenConfig({
            spendable: true,
            collateral: true,
            tokenDecimals: 6,
            haircutBps: 0,
            liquidationBonusBps: 500,
            ltv: 0.90e18,
            liquidationThreshold: 0.95e18,
            maxStalenessSeconds: 7 days,
            minPriceUsd: 0.95e6,
            maxPriceUsd: 3e6,
            ceilingGrowthPerSec: 0,
            ceilingAnchor: 0
        });
    }

    /// @dev Spendable, never collateral, never tender. The launch shape for a third-party stable.
    function _usdtConfig() internal pure returns (TokenConfig memory) {
        return TokenConfig({
            spendable: true,
            collateral: false,
            tokenDecimals: 6,
            haircutBps: 0,
            liquidationBonusBps: 0,
            ltv: 0,
            liquidationThreshold: 0,
            maxStalenessSeconds: 1 days,
            minPriceUsd: 0.98e6,
            maxPriceUsd: 1.02e6,
            ceilingGrowthPerSec: 0,
            ceilingAnchor: 0
        });
    }

    /// @dev A collateral token on soUSD's risk tier, for suites that need many.
    function _collateralConfig() internal pure returns (TokenConfig memory cfg) {
        cfg = _sousdConfig();
    }

    function _pref(address token) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = token;
    }

    function _setMode(Mode mode) internal {
        vm.prank(address(safe));
        module.setMode(mode);
    }
}
