// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.21;

import {SolidCashStorageV3} from "src/spend-module/v3/SolidCashStorageV3.sol";
import {Mode, TokenConfig} from "src/spend-module/v2/SolidCashTypes.sol";
import {ISolidPriceProviderV2} from "src/spend-module/v2/interfaces/ISolidPriceProviderV2.sol";

import {MockToken} from "../mocks/MockToken.sol";
import {V3Fixture} from "./V3Fixture.sol";

/**
 * @notice The point of v3: no cap on how many tokens can be listed, while every position walk stays
 *         bounded by what ONE Safe holds.
 *
 * @dev What must hold:
 *        - listing is unbounded, and a listed-but-unheld token costs a position walk nothing;
 *        - a Safe's escrowed set is exactly the tokens it has a non-zero escrow in;
 *        - `maxEscrowedTokens` bounds that set: a NEW token is skipped at the bound (never an
 *          existing one), so liquidation gas stays bounded however many tokens exist;
 *        - a call prices each token once, however many times it walks the set, and at the
 *          ceiling the worst credit spend and a liquidation fit half the per-transaction gas cap
 *          even when every read is expensive;
 *        - deregistration, bad-debt write-off and delisting key off the set, not a list walk.
 */
contract UncappedTokensV3Test is V3Fixture {
    /// @dev What the ceiling is sized to: half of Osaka's 2^24 per-transaction gas cap.
    uint256 internal constant HALF_TX_GAS_CAP = 1 << 23;

    /// @dev Every read of the stand-in feed burns this, cold or warm: the pessimistic cost the
    ///      ceiling is sized for (Base measured 29k-99k per successful read).
    uint256 internal constant EXPENSIVE_READ = 150_000;

    // ========================================= LISTING =========================================

    function test_allowToken_hasNoCap() external {
        _listMany(100);
        assertEq(module.allowedTokensLength(), 102, "list length");
        assertEq(module.allowedTokens().length, 102, "full read");
    }

    function test_allowedTokensPage_boundsAndOverflow() external {
        _listMany(10);
        assertEq(module.allowedTokensPage(0, 5).length, 5, "first page");
        assertEq(module.allowedTokensPage(10, 5).length, 2, "last page");
        assertEq(module.allowedTokensPage(12, 5).length, 0, "past the end");
        assertEq(module.allowedTokensPage(1, type(uint256).max).length, 11, "huge limit must not overflow");
    }

    /// @dev The whole reason for the cap is gone: a walk costs what the Safe holds, not what is listed.
    function test_positionWalk_doesNotGrowWithTheList() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(soUSD)));

        module.positionValue(address(safe)); // warm every slot the walk touches
        uint256 g = gasleft();
        module.positionValue(address(safe));
        uint256 withTwo = g - gasleft();

        _listMany(100);

        g = gasleft();
        module.positionValue(address(safe));
        uint256 withHundredTwo = g - gasleft();

        assertLe(withHundredTwo, withTwo + 1_000, "position walk grew with the token list");
    }

    // ========================================= ESCROWED SET =========================================

    function test_escrowedSet_followsBalances() external {
        assertEq(module.escrowedTokensOf(address(safe)).length, 0, "fresh Safe holds no escrow");

        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(soUSD)));

        address[] memory held = module.escrowedTokensOf(address(safe));
        assertEq(held.length, 1, "lock did not enter the set");
        assertEq(held[0], address(soUSD), "wrong token in the set");

        _repayAll();
        vm.prank(address(safe));
        module.withdrawCollateral(address(soUSD), type(uint256).max);

        assertEq(module.collateralOf(address(safe), address(soUSD)), 0, "escrow left behind");
        assertEq(module.escrowedTokensOf(address(safe)).length, 0, "emptied token stayed in the set");
    }

    function test_partialWithdrawal_keepsTheEntry() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(soUSD)));
        _repayAll();

        vm.prank(address(safe));
        module.withdrawCollateral(address(soUSD), 1e6);

        assertEq(module.escrowedTokensOf(address(safe)).length, 1, "a non-zero escrow left the set");
    }

    // ========================================= PER-SAFE BOUND =========================================

    function test_newTokenSkippedAtTheBound_existingOneNot() external {
        MockToken x = _listCollateral("X");
        x.mint(address(safe), 100_000e6);

        vm.prank(owner);
        module.setMaxEscrowedTokens(1);

        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t1"), 1_000e6, _pref(address(soUSD)));

        // An already-escrowed token keeps locking at the bound.
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t2"), 1_000e6, _pref(address(soUSD)));

        // With soUSD's loose balance gone, the only way to lock more is a NEW token: skipped.
        soUSD.burn(address(safe), soUSD.balanceOf(address(safe)));
        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.CollateralShortfall.selector);
        module.spendCredit(address(safe), bytes32("t3"), 1_000e6, _pair(address(soUSD), address(x)));

        vm.prank(owner);
        module.setMaxEscrowedTokens(2);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t3"), 1_000e6, _pair(address(soUSD), address(x)));
        assertEq(module.escrowedTokensOf(address(safe)).length, 2, "raised bound not applied");
    }

    /// @dev A forced spend is best-effort: at the bound it books the debt and locks what it can.
    function test_forcedSpend_atTheBound_stillBooks() external {
        MockToken x = _listCollateral("X");
        x.mint(address(safe), 100_000e6);
        vm.prank(owner);
        module.setMaxEscrowedTokens(1);

        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t1"), 1_000e6, _pref(address(soUSD)));
        soUSD.burn(address(safe), soUSD.balanceOf(address(safe)));

        vm.prank(creditSpender);
        module.bookForcedSpend(address(safe), bytes32("forced"), 1_000e6, _pair(address(soUSD), address(x)));

        assertEq(module.debtUsd(address(safe)), 2_000e6, "forced spend not booked");
        assertEq(module.collateralOf(address(safe), address(x)), 0, "a new token entered past the bound");
    }

    function test_lowerBound_neverDropsExistingEscrow() external {
        MockToken x = _listCollateral("X");
        x.mint(address(safe), 100_000e6);

        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t1"), 1_000e6, _pref(address(soUSD)));
        soUSD.burn(address(safe), soUSD.balanceOf(address(safe)));
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t2"), 1_000e6, _pair(address(soUSD), address(x)));
        assertEq(module.escrowedTokensOf(address(safe)).length, 2, "precondition: two escrows");

        vm.prank(owner);
        module.setMaxEscrowedTokens(1);

        assertEq(module.escrowedTokensOf(address(safe)).length, 2, "lowering the bound dropped an escrow");
        (uint256 power,,) = module.positionValue(address(safe));
        assertGe(power, module.debtUsd(address(safe)), "position no longer valued in full");
    }

    /// @dev The ceiling is 32: a credit spend's N + 8 reads (one per token, memoized) fit half of
    ///      Osaka's 2^24 gas cap at 150k a read. See the gas tests below.
    function test_setMaxEscrowedTokens_bounds() external {
        vm.startPrank(owner);
        vm.expectRevert(SolidCashStorageV3.InvalidInput.selector);
        module.setMaxEscrowedTokens(0);
        vm.expectRevert(SolidCashStorageV3.InvalidInput.selector);
        module.setMaxEscrowedTokens(33);
        module.setMaxEscrowedTokens(4);
        assertEq(module.maxEscrowedTokens(), 4, "a lower bound not accepted");
        module.setMaxEscrowedTokens(32);
        vm.stopPrank();
        assertEq(module.maxEscrowedTokens(), 32, "ceiling not accepted");

        vm.prank(outsider);
        vm.expectRevert("UNAUTHORIZED");
        module.setMaxEscrowedTokens(4);
    }

    /// @dev No Safe meets a lower bound than the gas budget needs: a fresh core starts at the ceiling.
    function test_defaultBound_isTheCeiling() external view {
        assertEq(module.maxEscrowedTokens(), 32, "a fresh core does not allow the full ceiling");
    }

    // ========================================= ONE READ PER TOKEN PER CALL =========================================

    /// @dev A credit spend walks the position three times and locks from the same token. Unmemoized
    ///      that was four reads of soUSD's price; it must be one.
    function test_creditSpend_pricesEachTokenOnce() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t1"), 1_000e6, _pref(address(soUSD)));

        vm.expectCall(address(provider), _priceCall(address(soUSD)), 1);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t2"), 1_000e6, _pref(address(soUSD)));
    }

    /// @dev Eligibility, sizing and the health stamp all price the seized token: one read, plus one
    ///      for the repay token.
    function test_liquidation_pricesEachTokenOnce() external {
        MockToken x = _listVolatile("X");
        x.mint(address(safe), 1_000e6);
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t1"), 400e6, _pref(address(x)));

        // Halved, health is about 0.63: under the grace floor, so liquidatable once stamped.
        provider.setPrice(address(x), 0.5e6);
        module.pokeHealth(address(safe));

        vm.expectCall(address(provider), _priceCall(address(x)), 1);
        vm.expectCall(address(provider), _priceCall(address(soUSD)), 1);
        vm.prank(liquidationOperator);
        liquidator.liquidate(address(safe), address(soUSD), 50e6, address(x));
    }

    /// @dev Repaying from collateral values the position before and after, and sizes against the
    ///      same token: one read.
    function test_repayFromCollateral_pricesEachTokenOnce() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("t1"), 1_000e6, _pref(address(soUSD)));

        vm.expectCall(address(provider), _priceCall(address(soUSD)), 1);
        vm.prank(address(safe));
        module.repayFromCollateral(address(safe), address(soUSD), 500e6);
    }

    // ========================================= THE CEILING'S GAS BUDGET =========================================

    /**
     * @dev The most a credit spend can price: 31 escrowed tokens, then eight candidates of which the
     *      first seven are new and empty (priced, nothing to lock) and the eighth takes the last
     *      slot. 39 reads; unmemoized it was 31 + 8 + 32 + 32 = 103, which would not fit. Storage is
     *      warm in a test, and cold slots would add about 0.5M, which is what the other half is for.
     */
    function test_worstCreditSpend_atTheCeiling_fitsHalfTheTxGasCap() external {
        _setMode(Mode.Credit);
        MockToken[] memory t = _listVolatileMany(40);
        for (uint256 i = 0; i < 31; ++i) {
            t[i].mint(address(safe), 100e6);
        }
        t[38].mint(address(safe), 100e6);
        t[39].mint(address(safe), 100e6);
        _escrowEach(t, 0, 31);
        assertEq(module.escrowedTokensOf(address(safe)).length, 31, "setup: 31 escrowed");

        _useExpensiveFeeds(t, 1e6);

        address[] memory pref = new address[](8);
        for (uint256 i = 0; i < 8; ++i) {
            pref[i] = address(t[31 + i]);
        }

        uint256 g = gasleft();
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("worst"), 40e6, pref);
        uint256 used = g - gasleft();

        emit log_named_uint("worst credit spend at the ceiling, gas", used);
        assertLt(used, HALF_TX_GAS_CAP, "a credit spend at the ceiling exceeds half the per-tx gas cap");
        assertEq(module.escrowedTokensOf(address(safe)).length, 32, "the last slot was not taken");

        // The bound holds at the ceiling: a 33rd token is skipped, so a spend that needs it falls short.
        vm.prank(creditSpender);
        vm.expectRevert(SolidCashStorageV3.CollateralShortfall.selector);
        module.spendCredit(address(safe), bytes32("33rd"), 40e6, _pref(address(t[39])));
    }

    /// @dev A liquidation at the ceiling: 32 escrowed tokens plus the repay token, 33 reads.
    function test_liquidation_atTheCeiling_fitsHalfTheTxGasCap() external {
        _setMode(Mode.Credit);
        MockToken[] memory t = _listVolatileMany(32);
        for (uint256 i = 0; i < 32; ++i) {
            t[i].mint(address(safe), 100e6);
        }
        _escrowEach(t, 0, 32);
        assertEq(module.escrowedTokensOf(address(safe)).length, 32, "setup: 32 escrowed");

        // Every price halved: health about 0.6, under the grace floor, so liquidatable once stamped.
        for (uint256 i = 0; i < 32; ++i) {
            provider.setPrice(address(t[i]), 0.5e6);
        }
        module.pokeHealth(address(safe));
        _useExpensiveFeeds(t, 0.5e6);

        uint256 g = gasleft();
        vm.prank(liquidationOperator);
        liquidator.liquidate(address(safe), address(soUSD), 20e6, address(t[0]));
        uint256 used = g - gasleft();

        emit log_named_uint("liquidation at the ceiling, gas", used);
        assertLt(used, HALF_TX_GAS_CAP, "a liquidation at the ceiling exceeds half the per-tx gas cap");
        assertLt(module.collateralOf(address(safe), address(t[0])), 100e6, "nothing was seized");
    }

    // ========================================= SET-KEYED CHECKS =========================================

    function test_deregister_refusedWhileEscrowed() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(soUSD)));
        _repayAll();

        vm.prank(address(safe));
        vm.expectRevert(SolidCashStorageV3.TokenStillEscrowed.selector);
        module.deregisterSafe();

        vm.prank(address(safe));
        module.withdrawCollateral(address(soUSD), type(uint256).max);
        vm.prank(address(safe));
        module.deregisterSafe();
        assertFalse(module.isRegistered(address(safe)), "deregistration did not apply");
    }

    function test_writeOff_refusedWhileEscrowed() external {
        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(soUSD)));

        vm.prank(owner);
        vm.expectRevert(SolidCashStorageV3.TokenStillEscrowed.selector);
        module.writeOffBadDebt(address(safe));
    }

    function test_disallowToken_blockedWhileEscrowed_thenCleanRelist() external {
        MockToken x = _listCollateral("X");
        x.mint(address(safe), 100_000e6);
        soUSD.burn(address(safe), soUSD.balanceOf(address(safe)));

        _setMode(Mode.Credit);
        vm.prank(creditSpender);
        module.spendCredit(address(safe), bytes32("tx"), 1_000e6, _pref(address(x)));

        vm.prank(owner);
        vm.expectRevert(SolidCashStorageV3.TokenStillEscrowed.selector);
        module.disallowToken(address(x));

        _repayWith(address(x));
        vm.prank(address(safe));
        module.withdrawCollateral(address(x), type(uint256).max);

        vm.prank(owner);
        module.disallowToken(address(x));
        assertEq(module.allowedTokensLength(), 2, "delisted token still enumerated");
        assertEq(module.getTokenConfig(address(x)).tokenDecimals, 0, "config survived delisting");

        vm.prank(owner);
        module.allowToken(address(x), _collateralConfig());
        assertEq(module.allowedTokensLength(), 3, "re-listing failed");
        assertFalse(module.tokenPaused(address(x)), "stale pause survived re-listing");
    }

    // ========================================= HELPERS =========================================

    function _listMany(uint256 n) internal {
        for (uint256 i = 0; i < n; ++i) {
            _listCollateral(string(abi.encodePacked("T", vm.toString(i))));
        }
    }

    function _listCollateral(string memory symbol) internal returns (MockToken t) {
        t = new MockToken(symbol, symbol, 6);
        provider.setPrice(address(t), 1e6);
        vm.prank(owner);
        module.allowToken(address(t), _collateralConfig());
    }

    /// @dev The Safe repays its whole debt out of its own loose soUSD (tender).
    function _repayAll() internal {
        vm.prank(address(safe));
        module.repayFromSafe(address(safe), address(soUSD), type(uint128).max);
    }

    /// @dev Repays the whole debt out of `token`'s escrow (the user's deleverage button).
    function _repayWith(address token) internal {
        vm.prank(address(safe));
        module.repayFromCollateral(address(safe), token, type(uint256).max);
    }

    function _pair(address a, address b) internal pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = a;
        list[1] = b;
    }

    /// @dev A token that can lose half its price and still be priced: 0.5 LTV, 0.6 threshold, $0.01 floor.
    function _volatileConfig() internal pure returns (TokenConfig memory cfg) {
        cfg = _collateralConfig();
        cfg.ltv = 0.5e18;
        cfg.liquidationThreshold = 0.6e18;
        cfg.minPriceUsd = 0.01e6;
        cfg.maxPriceUsd = 100e6;
    }

    function _listVolatile(string memory symbol) internal returns (MockToken t) {
        t = new MockToken(symbol, symbol, 6);
        provider.setPrice(address(t), 1e6);
        vm.prank(owner);
        module.allowToken(address(t), _volatileConfig());
    }

    function _listVolatileMany(uint256 n) internal returns (MockToken[] memory t) {
        t = new MockToken[](n);
        for (uint256 i = 0; i < n; ++i) {
            t[i] = _listVolatile(string(abi.encodePacked("V", vm.toString(i))));
        }
    }

    /**
     * @dev Locks each of `t[from, from + count)` into escrow, at most eight per credit spend. Each
     *      token holds $100 at $1 and 0.5 LTV, so $50 of power: a spend of `(n - 1) * $50 + $10`
     *      locks the first n - 1 in full and the last in part, and every one enters the set.
     */
    function _escrowEach(MockToken[] memory t, uint256 from, uint256 count) internal {
        uint256 end = from + count;
        for (uint256 i = from; i < end; i += 8) {
            uint256 n = end - i < 8 ? end - i : 8;
            address[] memory pref = new address[](n);
            for (uint256 j = 0; j < n; ++j) {
                pref[j] = address(t[i + j]);
            }
            vm.prank(creditSpender);
            module.spendCredit(address(safe), keccak256(abi.encode("escrow", i)), (n - 1) * 50e6 + 10e6, pref);
        }
    }

    /// @dev Points the core at a feed whose every read burns `EXPENSIVE_READ`, at `price` for every
    ///      token in `t` and $1 for the fixture's two stables.
    function _useExpensiveFeeds(MockToken[] memory t, uint256 price) internal {
        GasBurningPriceProvider burner = new GasBurningPriceProvider(EXPENSIVE_READ);
        for (uint256 i = 0; i < t.length; ++i) {
            burner.setPrice(address(t[i]), price);
        }
        burner.setPrice(address(soUSD), 1e6);
        burner.setPrice(address(usdt), 1e6);
        vm.prank(owner);
        module.setPriceProvider(address(burner));
    }

    /// @dev Exactly the call `SolidCashConfigLib.readProvider` makes.
    function _priceCall(address token) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ISolidPriceProviderV2.priceUsdDetailed.selector, token);
    }
}

/**
 * @notice A feed that costs `burnGas` on every read, cold or warm, so the ceiling's gas budget is
 *         measured against an expensive feed rather than assumed.
 */
contract GasBurningPriceProvider {
    uint256 public immutable burnGas;
    mapping(address => uint256) public priceOf;

    constructor(uint256 burnGas_) {
        burnGas = burnGas_;
    }

    function setPrice(address token, uint256 priceUsd6) external {
        priceOf[token] = priceUsd6;
    }

    function priceUsdDetailed(address token) external view returns (uint256, bool, uint64) {
        uint256 start = gasleft();
        while (start - gasleft() < burnGas) {}
        uint256 price = priceOf[token];
        return (price, price != 0, uint64(block.timestamp));
    }
}
