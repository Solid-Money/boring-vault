// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {SpendingLimit} from "src/spend-module/libraries/SpendingLimitLib.sol";
import {
    Mode, Params, PendingTokenConfig, PendingWithdrawal, TokenConfig
} from "src/spend-module/v2/SolidCashTypes.sol";

import {V3Fixture} from "./V3Fixture.sol";

/**
 * @notice Pins the ERC-7201 layout of `CashStorage`: the namespace slot, the offset of every field,
 *         and the packing of every field INSIDE the structs it stores.
 *
 * @dev **Why this exists.** v3 is an upgradeable proxy that custodies user collateral, and its whole
 *      state is one struct at one slot. A future implementation that reorders, removes, inserts or
 *      retypes a field would silently reinterpret live positions. solc's storage-layout output does
 *      not cover a namespaced struct reached through assembly, and the layout also depends on structs
 *      shared with v1/v2 (`SolidCashTypes.sol`, `SpendingLimitLib.sol`) that this module does not own.
 *
 *      **How.** Each test writes a DISTINCT sentinel into the raw slot (and bit range) where a field
 *      must live, then reads it back through that field's real getter. Values are chosen so that any
 *      two fields swapped, or any field shifted, reads back wrong: no two sentinels are equal, and
 *      paired booleans are set opposite. A reordering in a shared struct fails here too.
 *
 *      **When it fails after a change, the change is wrong**, not this test. New fields go at the end
 *      of `CashStorage` (after `params`; `Params` itself never grows); add a pin for them here.
 */
contract StorageLayoutV3Test is V3Fixture {
    bytes32 internal constant BASE = 0xf40b9115684e2ad504ba2bf79b529c00b6f360191c2d4b5beeb4fa7c75911000;

    // Field offsets from BASE, in declaration order.
    uint256 internal constant OWNER = 0;
    uint256 internal constant PENDING_OWNER = 1;
    uint256 internal constant AUTHORITY = 2;
    uint256 internal constant PRICE_PROVIDER = 3;
    uint256 internal constant ALLOWED_TOKENS = 4; // EnumerableSet: _values (4), _positions (5)
    uint256 internal constant TOKEN_CONFIG = 6;
    uint256 internal constant PENDING_TOKEN_CONFIG = 7;
    uint256 internal constant TOKEN_PAUSED = 8;
    uint256 internal constant REPAY_TENDER = 9;
    uint256 internal constant COLLATERAL_REPAY_FEE = 10;
    uint256 internal constant TOTAL_COLLATERAL = 11;
    uint256 internal constant SAFE_CONFIG = 12;
    uint256 internal constant SAFE_LIMIT = 13;
    uint256 internal constant COLLATERAL_OF = 14;
    uint256 internal constant ESCROWED_TOKENS = 15;
    uint256 internal constant BOOKED = 16;
    uint256 internal constant REVERSAL_CONSUMED = 17;
    uint256 internal constant PENDING_WITHDRAWAL = 18;
    uint256 internal constant SAFE_PAUSED = 19;
    uint256 internal constant SAFE_LIMITS_WAIVE_AT = 20;
    uint256 internal constant ACCEPTED_TERMS = 21;
    uint256 internal constant INTEREST_INDEX = 22;
    uint256 internal constant TOTAL_NORMALIZED_DEBT = 23;
    uint256 internal constant ACCRUAL_PACK = 24; // lastAccrual | borrowApy | pendingDelay | delayReadyAt
    uint256 internal constant FLAGS_PACK = 25; // limitsWaiveAt | maxEscrowedTokens | isPaused | liquidationsPaused
    uint256 internal constant PARAMS = 26; // 26..37

    /// @dev Fresh mapping keys, so no sentinel collides with fixture state.
    address internal constant KEY = address(0xA11CE);
    address internal constant KEY2 = address(0xB0B);
    bytes32 internal constant ID = bytes32("sentinel");

    function test_namespaceSlot_isTheErc7201Derivation() external pure {
        bytes32 derived =
            keccak256(abi.encode(uint256(keccak256("solid.storage.CashModule")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(derived, BASE, "namespace slot changed");
    }

    // ========================================= ACCESS CONTROL, PRICING =========================================

    function test_accessControlAndPricingSlots() external {
        _store(OWNER, uint160(address(0x1001)));
        _store(PENDING_OWNER, uint160(address(0x1002)));
        _store(AUTHORITY, uint160(address(0x1003)));
        _store(PRICE_PROVIDER, uint160(address(0x1004)));

        assertEq(module.owner(), address(0x1001), "owner");
        assertEq(module.pendingOwner(), address(0x1002), "pendingOwner");
        assertEq(address(module.authority()), address(0x1003), "authority");
        assertEq(address(module.priceProvider()), address(0x1004), "priceProvider");
    }

    // ========================================= TOKENS =========================================

    function test_allowedTokensSlots() external {
        // `_values`: length at the field's slot, elements from its hash. `_positions`: index + 1.
        bytes32 values = keccak256(abi.encode(uint256(BASE) + ALLOWED_TOKENS));
        assertEq(_word(ALLOWED_TOKENS), 2, "fixture length");
        assertEq(_addrAt(values), address(soUSD), "values[0]");
        assertEq(_addrAt(bytes32(uint256(values) + 1)), address(usdt), "values[1]");
        assertEq(uint256(_load(_mapSlot(address(usdt), ALLOWED_TOKENS + 1))), 2, "positions[usdt]");

        // Append KEY by hand; the getters must see it.
        _store(ALLOWED_TOKENS, 3);
        vm.store(address(module), bytes32(uint256(values) + 2), bytes32(uint256(uint160(KEY))));
        vm.store(address(module), _mapSlot(KEY, ALLOWED_TOKENS + 1), bytes32(uint256(3)));
        assertEq(module.allowedTokensLength(), 3, "length getter");
        assertEq(module.allowedTokens()[2], KEY, "element getter");
    }

    function test_tokenConfigSlots() external {
        bytes32 slot = _mapSlot(KEY, TOKEN_CONFIG);
        _storeTokenConfig(slot);
        _assertTokenConfig(module.getTokenConfig(KEY), "tokenConfig");
    }

    function test_pendingTokenConfigSlots() external {
        // `activationTime` alone in the first slot; the nested `TokenConfig` starts a fresh one.
        bytes32 slot = _mapSlot(KEY, PENDING_TOKEN_CONFIG);
        vm.store(address(module), slot, bytes32(uint256(0x0abcdef012345678)));
        _storeTokenConfig(bytes32(uint256(slot) + 1));

        PendingTokenConfig memory p = module.getPendingTokenConfig(KEY);
        assertEq(p.activationTime, 0x0abcdef012345678, "pendingTokenConfig.activationTime");
        _assertTokenConfig(p.cfg, "pendingTokenConfig.cfg");
    }

    function test_perTokenFlagSlots() external {
        vm.store(address(module), _mapSlot(KEY, TOKEN_PAUSED), bytes32(uint256(1)));
        vm.store(address(module), _mapSlot(KEY2, REPAY_TENDER), bytes32(uint256(1)));
        vm.store(address(module), _mapSlot(KEY, COLLATERAL_REPAY_FEE), bytes32(uint256(0x1234)));
        vm.store(address(module), _mapSlot(KEY, TOTAL_COLLATERAL), bytes32(uint256(0xC011A7E2A1)));

        // Opposite keys for the two flags, so a swap of the two mappings reads back wrong.
        assertTrue(module.tokenPaused(KEY), "tokenPaused");
        assertFalse(module.tokenPaused(KEY2), "tokenPaused (other key)");
        assertTrue(module.repayTender(KEY2), "repayTender");
        assertFalse(module.repayTender(KEY), "repayTender (other key)");
        assertEq(module.collateralRepayFeeBps(KEY), 0x1234, "collateralRepayFeeBps");
        assertEq(module.totalCollateral(KEY), 0xC011A7E2A1, "totalCollateral");
    }

    // ========================================= PER SAFE =========================================

    function test_safeConfigSlots() external {
        // registered | mode | incomingMode | incomingModeStartTime | unhealthySince ; normalizedDebt ; forcedDebtUsd
        uint64 start = uint64(block.timestamp + 7 days); // in the future, so `getMode` reports `mode`
        uint64 unhealthy = 0x0000000055555555;
        uint256 w0 = 1 | (uint256(uint8(Mode.Credit)) << 8) | (uint256(uint8(Mode.Smart)) << 16)
            | (uint256(start) << 24) | (uint256(unhealthy) << 88);
        bytes32 slot = _mapSlot(KEY, SAFE_CONFIG);
        vm.store(address(module), slot, bytes32(w0));
        vm.store(address(module), bytes32(uint256(slot) + 1), bytes32(uint256(777_000_001)));
        vm.store(address(module), bytes32(uint256(slot) + 2), bytes32(uint256(888_000_002)));

        assertTrue(module.isRegistered(KEY), "safeConfig.registered");
        assertEq(uint8(module.getMode(KEY)), uint8(Mode.Credit), "safeConfig.mode");
        assertEq(uint8(module.getIncomingMode(KEY)), uint8(Mode.Smart), "safeConfig.incomingMode");
        assertEq(module.incomingModeStartTime(KEY), start, "safeConfig.incomingModeStartTime");
        assertEq(module.unhealthySince(KEY), unhealthy, "safeConfig.unhealthySince");
        // The fixture's index is WAD and the rate zero, so debt reads the normalised amount as is.
        assertEq(module.debtUsd(KEY), 777_000_001, "safeConfig.normalizedDebt");
        assertEq(module.forcedDebtUsd(KEY), 888_000_002, "safeConfig.forcedDebtUsd");
    }

    function test_safeLimitSlots() external {
        bytes32 slot = _mapSlot(KEY, SAFE_LIMIT);
        // Six uint256s, then the four packed uint64 timestamps, then the int256 timezone.
        for (uint256 i = 0; i < 6; ++i) {
            vm.store(address(module), bytes32(uint256(slot) + i), bytes32(uint256(101e6 + i)));
        }
        // All in the future: nothing rolls a window over or applies a pending raise on read.
        uint256 t = block.timestamp;
        uint256 packed = (t + 1000) | ((t + 2000) << 64) | ((t + 3000) << 128) | ((t + 4000) << 192);
        vm.store(address(module), bytes32(uint256(slot) + 6), bytes32(packed));
        vm.store(address(module), bytes32(uint256(slot) + 7), bytes32(uint256(int256(-3600))));

        SpendingLimit memory l = module.applicableSpendingLimit(KEY);
        assertEq(l.dailyLimit, 101e6, "dailyLimit");
        assertEq(l.monthlyLimit, 101e6 + 1, "monthlyLimit");
        assertEq(l.spentToday, 101e6 + 2, "spentToday");
        assertEq(l.spentThisMonth, 101e6 + 3, "spentThisMonth");
        assertEq(l.pendingDailyLimit, 101e6 + 4, "pendingDailyLimit");
        assertEq(l.pendingMonthlyLimit, 101e6 + 5, "pendingMonthlyLimit");
        assertEq(l.dailyRenewalTimestamp, t + 1000, "dailyRenewalTimestamp");
        assertEq(l.monthlyRenewalTimestamp, t + 2000, "monthlyRenewalTimestamp");
        assertEq(l.dailyLimitActivationTime, t + 3000, "dailyLimitActivationTime");
        assertEq(l.monthlyLimitActivationTime, t + 4000, "monthlyLimitActivationTime");
        assertEq(l.timezoneOffset, -3600, "timezoneOffset");
    }

    function test_escrowSlots() external {
        // collateralOf[KEY][KEY2]
        vm.store(address(module), _map2Slot(KEY, KEY2, COLLATERAL_OF), bytes32(uint256(0xE5C2043)));
        assertEq(module.collateralOf(KEY, KEY2), 0xE5C2043, "collateralOf");
        assertEq(module.collateralOf(KEY2, KEY), 0, "collateralOf keys swapped");

        // escrowedTokens[KEY] = {KEY2}: `_values` under the Safe's slot, `_positions` one after.
        bytes32 set = _mapSlot(KEY, ESCROWED_TOKENS);
        vm.store(address(module), set, bytes32(uint256(1)));
        vm.store(address(module), keccak256(abi.encode(set)), bytes32(uint256(uint160(KEY2))));
        vm.store(address(module), keccak256(abi.encode(KEY2, uint256(set) + 1)), bytes32(uint256(1)));
        address[] memory held = module.escrowedTokensOf(KEY);
        assertEq(held.length, 1, "escrowedTokens length");
        assertEq(held[0], KEY2, "escrowedTokens element");
    }

    function test_bookSlots() external {
        // Two records with opposite flag patterns, so a swap of any two of the three flags reads wrong.
        bytes32 a = keccak256(abi.encode(ID, _mapSlot(KEY, BOOKED)));
        bytes32 b = keccak256(abi.encode(ID, _mapSlot(KEY2, BOOKED)));
        vm.store(address(module), a, bytes32(_bookedWord(0x0101, 0x0202, 0x0303, true, false, true)));
        vm.store(address(module), b, bytes32(_bookedWord(0x0404, 0x0505, 0x0606, false, true, true)));

        (uint72 o, uint72 bk, uint72 r, bool credit, bool forced, bool exists) = module.booked(KEY, ID);
        assertEq(o, 0x0101, "booked.originalUsd");
        assertEq(bk, 0x0202, "booked.bookedUsd");
        assertEq(r, 0x0303, "booked.reversedUsd");
        assertTrue(credit && !forced && exists, "booked flags (a)");
        (,,, credit, forced, exists) = module.booked(KEY2, ID);
        assertTrue(!credit && forced && exists, "booked flags (b)");

        vm.store(address(module), keccak256(abi.encode(ID, _mapSlot(KEY, REVERSAL_CONSUMED))), bytes32(uint256(1)));
        assertTrue(module.reversalConsumed(KEY, ID), "reversalConsumed");
        assertFalse(module.reversalConsumed(KEY2, ID), "reversalConsumed (other key)");
    }

    function test_pendingWithdrawalAndPerSafeFlagSlots() external {
        // token | readyAt ; amount
        bytes32 slot = _mapSlot(KEY, PENDING_WITHDRAWAL);
        vm.store(address(module), slot, bytes32(uint256(uint160(KEY2)) | (uint256(0x0000000012345678) << 160)));
        vm.store(address(module), bytes32(uint256(slot) + 1), bytes32(uint256(0xA0A0A0)));
        PendingWithdrawal memory w = module.getPendingWithdrawal(KEY);
        assertEq(w.token, KEY2, "pendingWithdrawal.token");
        assertEq(w.readyAt, 0x12345678, "pendingWithdrawal.readyAt");
        assertEq(w.amount, 0xA0A0A0, "pendingWithdrawal.amount");

        vm.store(address(module), _mapSlot(KEY, SAFE_PAUSED), bytes32(uint256(1)));
        vm.store(address(module), _mapSlot(KEY2, SAFE_LIMITS_WAIVE_AT), bytes32(uint256(0x0BADC0DE)));
        vm.store(address(module), _mapSlot(KEY, ACCEPTED_TERMS), keccak256("terms"));
        assertTrue(module.safePaused(KEY), "safePaused");
        assertFalse(module.safePaused(KEY2), "safePaused (other key)");
        assertEq(module.safeLimitsWaiveAt(KEY2), 0x0BADC0DE, "safeLimitsWaiveAt");
        assertEq(module.safeLimitsWaiveAt(KEY), 0, "safeLimitsWaiveAt (other key)");
        assertEq(module.acceptedTerms(KEY), keccak256("terms"), "acceptedTerms");
    }

    // ========================================= INTEREST, FLAGS =========================================

    function test_interestSlots() external {
        _store(INTEREST_INDEX, 1.234e18);
        _store(TOTAL_NORMALIZED_DEBT, 0x70D0);
        assertEq(module.interestIndex(), 1.234e18, "interestIndex");
        assertEq(module.totalNormalizedDebt(), 0x70D0, "totalNormalizedDebt");

        // lastAccrualTimestamp | borrowApyPerSecond | pendingParamChangeDelay | paramChangeDelayReadyAt
        _store(ACCRUAL_PACK, uint256(0x11) | (uint256(0x22) << 64) | (uint256(0x33) << 128) | (uint256(0x44) << 192));
        assertEq(module.lastAccrualTimestamp(), 0x11, "lastAccrualTimestamp");
        assertEq(module.borrowApyPerSecond(), 0x22, "borrowApyPerSecond");
        assertEq(module.pendingParamChangeDelay(), 0x33, "pendingParamChangeDelay");
        assertEq(module.paramChangeDelayReadyAt(), 0x44, "paramChangeDelayReadyAt");
    }

    function test_flagSlots() external {
        // limitsWaiveAt | maxEscrowedTokens | isPaused | liquidationsPaused
        assertEq((_word(FLAGS_PACK) >> 64) & 0xff, 32, "fixture maxEscrowedTokens");

        _store(FLAGS_PACK, uint256(0x0F0F) | (uint256(13) << 64) | (uint256(1) << 72));
        assertEq(module.limitsWaiveAt(), 0x0F0F, "limitsWaiveAt");
        assertEq(module.maxEscrowedTokens(), 13, "maxEscrowedTokens");
        assertTrue(module.isPaused(), "isPaused");
        assertFalse(module.liquidationsPaused(), "liquidationsPaused");

        _store(FLAGS_PACK, uint256(1) << 80);
        assertFalse(module.isPaused(), "isPaused (swapped)");
        assertTrue(module.liquidationsPaused(), "liquidationsPaused (swapped)");
    }

    function test_paramsSlots() external {
        for (uint256 i = 0; i < 10; ++i) {
            _store(PARAMS + i, 1_001e6 + i);
        }
        // targetLtvBps | closeFactorBps | maxAdjustmentBps | modeDelay | limitRaiseDelay | collateralWithdrawDelay
        _store(
            PARAMS + 10,
            uint256(0x0A01) | (uint256(0x0A02) << 16) | (uint256(0x0A03) << 32) | (uint256(0x0A04) << 48)
                | (uint256(0x0A05) << 112) | (uint256(0x0A06) << 176)
        );
        // liquidationGracePeriod | graceFloorHf | paramChangeDelay | limitWaiveDelay
        _store(
            PARAMS + 11, uint256(0x0B01) | (uint256(0x0B02) << 64) | (uint256(0x0B03) << 128) | (uint256(0x0B04) << 192)
        );

        Params memory p = module.getParams();
        assertEq(p.maxPerTxUsd, 1_001e6, "maxPerTxUsd");
        assertEq(p.maxDailyLimitUsd, 1_001e6 + 1, "maxDailyLimitUsd");
        assertEq(p.maxMonthlyLimitUsd, 1_001e6 + 2, "maxMonthlyLimitUsd");
        assertEq(p.defaultDailyLimitUsd, 1_001e6 + 3, "defaultDailyLimitUsd");
        assertEq(p.defaultMonthlyLimitUsd, 1_001e6 + 4, "defaultMonthlyLimitUsd");
        assertEq(p.maxDebtPerSafeUsd, 1_001e6 + 5, "maxDebtPerSafeUsd");
        assertEq(p.maxGlobalDebtUsd, 1_001e6 + 6, "maxGlobalDebtUsd");
        assertEq(p.maxForcedSpendUsd, 1_001e6 + 7, "maxForcedSpendUsd");
        assertEq(p.dustFloorUsd, 1_001e6 + 8, "dustFloorUsd");
        assertEq(p.minPositionUsd, 1_001e6 + 9, "minPositionUsd");
        assertEq(p.targetLtvBps, 0x0A01, "targetLtvBps");
        assertEq(p.closeFactorBps, 0x0A02, "closeFactorBps");
        assertEq(p.maxAdjustmentBps, 0x0A03, "maxAdjustmentBps");
        assertEq(p.modeDelay, 0x0A04, "modeDelay");
        assertEq(p.limitRaiseDelay, 0x0A05, "limitRaiseDelay");
        assertEq(p.collateralWithdrawDelay, 0x0A06, "collateralWithdrawDelay");
        assertEq(p.liquidationGracePeriod, 0x0B01, "liquidationGracePeriod");
        assertEq(p.graceFloorHf, 0x0B02, "graceFloorHf");
        assertEq(p.paramChangeDelay, 0x0B03, "paramChangeDelay");
        assertEq(p.limitWaiveDelay, 0x0B04, "limitWaiveDelay");
    }

    // ========================================= HELPERS =========================================

    /// @dev Sentinels for every `TokenConfig` field; `collateral` false so it cannot pass as `spendable`.
    function _storeTokenConfig(bytes32 slot) internal {
        // spendable | collateral | tokenDecimals | haircutBps | liquidationBonusBps | ltv | liquidationThreshold | maxStalenessSeconds
        uint256 w0 = 1 | (uint256(0) << 8) | (uint256(7) << 16) | (uint256(0x1111) << 24) | (uint256(0x2222) << 40)
            | (uint256(0x3333) << 56) | (uint256(0x4444) << 120) | (uint256(0x5555) << 184);
        // minPriceUsd | maxPriceUsd | ceilingGrowthPerSec | ceilingAnchor
        uint256 w1 = uint256(0x6666) | (uint256(0x7777) << 64) | (uint256(0x8888) << 128) | (uint256(0x9999) << 192);
        vm.store(address(module), slot, bytes32(w0));
        vm.store(address(module), bytes32(uint256(slot) + 1), bytes32(w1));
    }

    function _assertTokenConfig(TokenConfig memory c, string memory label) internal {
        assertTrue(c.spendable, string.concat(label, ".spendable"));
        assertFalse(c.collateral, string.concat(label, ".collateral"));
        assertEq(c.tokenDecimals, 7, string.concat(label, ".tokenDecimals"));
        assertEq(c.haircutBps, 0x1111, string.concat(label, ".haircutBps"));
        assertEq(c.liquidationBonusBps, 0x2222, string.concat(label, ".liquidationBonusBps"));
        assertEq(c.ltv, 0x3333, string.concat(label, ".ltv"));
        assertEq(c.liquidationThreshold, 0x4444, string.concat(label, ".liquidationThreshold"));
        assertEq(c.maxStalenessSeconds, 0x5555, string.concat(label, ".maxStalenessSeconds"));
        assertEq(c.minPriceUsd, 0x6666, string.concat(label, ".minPriceUsd"));
        assertEq(c.maxPriceUsd, 0x7777, string.concat(label, ".maxPriceUsd"));
        assertEq(c.ceilingGrowthPerSec, 0x8888, string.concat(label, ".ceilingGrowthPerSec"));
        assertEq(c.ceilingAnchor, 0x9999, string.concat(label, ".ceilingAnchor"));
    }

    function _bookedWord(uint72 o, uint72 b, uint72 r, bool credit, bool forced, bool exists)
        internal
        pure
        returns (uint256)
    {
        return uint256(o) | (uint256(b) << 72) | (uint256(r) << 144) | (_bit(credit) << 216) | (_bit(forced) << 224)
            | (_bit(exists) << 232);
    }

    function _bit(bool v) internal pure returns (uint256) {
        return v ? 1 : 0;
    }

    function _store(uint256 offset, uint256 value) internal {
        vm.store(address(module), bytes32(uint256(BASE) + offset), bytes32(value));
    }

    function _word(uint256 offset) internal view returns (uint256) {
        return uint256(_load(bytes32(uint256(BASE) + offset)));
    }

    function _load(bytes32 slot) internal view returns (bytes32) {
        return vm.load(address(module), slot);
    }

    function _addrAt(bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(_load(slot))));
    }

    function _mapSlot(address key, uint256 offset) internal pure returns (bytes32) {
        return keccak256(abi.encode(key, uint256(BASE) + offset));
    }

    function _map2Slot(address key1, address key2, uint256 offset) internal pure returns (bytes32) {
        return keccak256(abi.encode(key2, _mapSlot(key1, offset)));
    }
}
