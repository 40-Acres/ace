// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Ace} from "../../../src/ace/hub/Ace.sol";
import {Loan, MarketParams} from "../../../src/ace/hub/Types.sol";
import {Extension} from "../../../src/interfaces/IRollPolicy.sol";
import {ReopenHeldOracleRecord} from "../../../src/oracle/ReopenHeldOracleRecord.sol";
import {AceVault} from "../../../src/vault/AceVault.sol";
import {CapListing, ProductConfig} from "../../../src/vault/libraries/AceVaultCaps.sol";
import {BorrowRequest, VaultConfig} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {BandedCuratorTerms} from "../../../src/vault/curated/BandedCuratorTerms.sol";
import {CuratorTermsConfig, Listing, Row} from "../../../src/vault/curated/CuratorTerms.sol";
import {StocksCuratorTerms} from "../../../src/vault/curated/StocksCuratorTerms.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";
import {MockAggregator} from "../../mocks/MockAggregator.sol";
import {MockSequencerFeed} from "../../mocks/MockSequencerFeed.sol";
import {AceFixtures} from "../../utils/AceFixtures.sol";
import {AceReader} from "../../utils/AceReader.sol";
import {BandedVaults} from "../../utils/BandedVaults.sol";
import {VaultSeed} from "../../utils/VaultSeed.sol";
import {WarpClock} from "../../utils/WarpClock.sol";

/// @title TenorSetRig
/// @notice A-5's rig: a stocks-shaped door vault on `StocksCuratorTerms`, its rail a minute to 28 days, and AERO's shape on plain banded terms beside it.
/// @notice Both price off one reopen-held record (S 25h, G 12h, no weekend window), so the band and the set are the terms' alone.
/// @dev The clock starts Thursday 29 Oct 2026; `_at` keeps the record lit wherever a test moves to.
abstract contract TenorSetRig is WarpClock {
    uint256 internal constant SAT = 1_795_824_000; // Sat 28 Nov 2026 00:00 UTC
    uint256 internal constant FRI_20 = SAT - 4 hours; // the expiry band opens
    uint256 internal constant MON_0130 = SAT + 49 hours + 30 minutes; // a weekend-dark record's window would close
    uint256 internal constant MON_02 = SAT + 50 hours; // the expiry band closes
    uint256 internal constant TUE_NOON = SAT - 3 days - 12 hours; // a lit weekday hour far from the band
    uint64 internal constant RAIL_MIN = 60;
    uint64 internal constant RAIL_MAX = 28 days;
    uint64 internal constant AERO_MIN = 7 days;
    uint64 internal constant AERO_MAX = 30 days;
    uint256 internal constant UNITS = 10e18;
    uint256 internal constant PRINCIPAL = 3000e6;
    int256 internal constant PX = 700e8;
    uint256 internal constant S = 25 hours;
    uint256 internal constant G = 12 hours;
    uint256 internal constant HOLD = 30 minutes;
    uint256 internal constant SEQ_GRACE = 3600;

    Ace internal ace;
    AceReader internal read;
    MockERC20 internal usdc;
    MockERC20 internal stock;
    MockAggregator internal feed;
    MockSequencerFeed internal seq;
    ReopenHeldOracleRecord internal rec;
    AceVault internal vault; // the stocks shape
    StocksCuratorTerms internal bt;
    AceVault internal aeroVault; // AERO's shape
    BandedCuratorTerms internal aeroTerms;
    IERC721 internal titles;

    address internal borrower = address(0xB0BA);
    address internal alice = address(0xA11CE);
    address internal stranger = address(0x5757);

    function setUp() public virtual {
        _warpTo(SAT - 30 days);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        stock = new MockERC20("Coinbase Stock", "STKc", 18);
        (ace,) = AceFixtures.newAceWithEscrow(AceFixtures.TREASURY);
        read = new AceReader(address(ace));
        titles = IERC721(ace.POSITION_TITLE());
        feed = new MockAggregator(8, PX);
        seq = new MockSequencerFeed();
        seq.setStatus(0, 1);
        rec = new ReopenHeldOracleRecord(address(feed), address(usdc), address(stock), S, address(seq), SEQ_GRACE, G);
        address t;
        (vault, t) = _deploy(true, RAIL_MIN, RAIL_MAX);
        bt = StocksCuratorTerms(t);
        (aeroVault, t) = _deploy(false, AERO_MIN, AERO_MAX);
        aeroTerms = BandedCuratorTerms(t);
        _fund();
        _at(TUE_NOON);
    }

    function _cfg() internal view returns (VaultConfig memory) {
        return VaultConfig({
            ace: address(ace), asset: address(usdc), curator: address(0x2506), guardian: address(0xB6BE), perfFeeBps: 1000, vestWindow: 7 days, seed: 1e6
        });
    }

    /// @dev A door vault on the stocks terms or plain banded ones, on the rail given, its row and total capped at 50,000 USDC, and 50,000 USDC in it.
    function _deploy(bool stocks, uint64 lo, uint64 hi) internal returns (AceVault v, address t) {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        Listing[] memory l = new Listing[](1);
        l[0] = Listing({collateral: address(stock), row: Row({record: address(rec), bufferBps: 4000, lenderAprBps: 1200, minTenor: lo, maxTenor: hi})});
        CuratorTermsConfig memory c = _termsConfig(predicted, lo, hi);
        t = stocks ? address(new StocksCuratorTerms(c, l, BandedVaults.ruled())) : address(new BandedCuratorTerms(c, l, BandedVaults.ruled()));
        VaultSeed.fund(_cfg(), predicted);
        ProductConfig memory pc = ProductConfig({terms: t, drainable: true, capTimelock: 1 days, minTenor: lo, maxTenor: hi});
        CapListing[] memory caps = new CapListing[](2);
        caps[0] = CapListing(address(stock), 50_000e6);
        caps[1] = CapListing(predicted, 50_000e6);
        v = new AceVault(_cfg(), pc, caps, "40A-TERM-STOCKS-USDC", "40A-TERM-STOCKS-USDC");
        require(address(v) == predicted, "rig: the vault landed off its predicted address");
        usdc.mint(alice, 50_000e6);
        vm.startPrank(alice);
        usdc.approve(address(v), 50_000e6);
        v.deposit(50_000e6, alice);
        vm.stopPrank();
    }

    /// @dev Stocks terms alone, for a vault at `forVault`, on a rail `lo` to `hi`, listing the stock on a row `rlo` to `rhi`, or nothing when `rlo` is zero.
    function _stocksTerms(address forVault, uint64 lo, uint64 hi, uint64 rlo, uint64 rhi) internal returns (StocksCuratorTerms) {
        Listing[] memory l = new Listing[](rlo == 0 ? 0 : 1);
        if (rlo != 0) l[0] = Listing({collateral: address(stock), row: _row(rlo, rhi)});
        return new StocksCuratorTerms(_termsConfig(forVault, lo, hi), l, BandedVaults.ruled());
    }

    /// @dev The rig's door-mode terms config for a vault at `forVault`, on a rail `lo` to `hi`.
    function _termsConfig(address forVault, uint64 lo, uint64 hi) internal view returns (CuratorTermsConfig memory) {
        return CuratorTermsConfig({
            vault: forVault,
            ace: address(ace),
            asset: address(usdc),
            settings: address(0),
            minPrincipal: 10e6,
            coverageWad: 1.25e18,
            timelock: 3 days,
            minTenor: lo,
            maxTenor: hi,
            door: true,
            inKind: false
        });
    }

    /// @dev The stock's row on the rig's record, its tenors `lo` to `hi`.
    function _row(uint64 lo, uint64 hi) internal view returns (Row memory) {
        return Row({record: address(rec), bufferBps: 4000, lenderAprBps: 1200, minTenor: lo, maxTenor: hi});
    }

    /// @dev The borrower's collateral, fee and repay cash, and its approvals to both vaults, the hub and the titles.
    function _fund() internal {
        usdc.mint(borrower, 1_000_000e6);
        stock.mint(borrower, 1000e18);
        vm.startPrank(borrower);
        usdc.approve(address(ace), type(uint256).max);
        stock.approve(address(vault), type(uint256).max);
        stock.approve(address(aeroVault), type(uint256).max);
        titles.setApprovalForAll(address(vault), true);
        titles.setApprovalForAll(address(aeroVault), true);
        vm.stopPrank();
    }

    /// @dev Move forward to `t` with the feed printing an hour before it, so the record is lit there; the clock never runs back.
    function _at(uint256 t) internal {
        if (_now() + 1 hours < t) _warpTo(t - 1 hours);
        feed.pushAnswer(PX);
        _warpTo(t);
    }

    function _request(uint64 tenor) internal view returns (BorrowRequest memory) {
        return BorrowRequest({collateral: address(stock), units: UNITS, principal: PRINCIPAL, tenor: tenor, minPayout: 0, minBufferWad: 0, deadline: 0});
    }

    function _borrow(AceVault v, uint64 tenor) internal returns (uint256 loanId) {
        vm.prank(borrower);
        loanId = v.borrow(_request(tenor), "", "");
    }

    /// @dev The extension a holder's extend would hand the vault, its new expiry set to `newExpiry`.
    function _ext(uint256 loanId, uint64 newExpiry) internal view returns (Extension memory e) {
        Loan memory l = read.loan(loanId);
        MarketParams memory mp = ace.idToMarketParams(l.market);
        (e.caller, e.loanId, e.borrower, e.units, e.debt, e.newDebt) = (borrower, loanId, l.borrower, l.collateralUnits, l.debt, l.debt);
        (e.expiry, e.newExpiry, e.src, e.dst) = (l.expiry, newExpiry, mp, mp);
    }

    /// @dev Band membership in day-and-hour words, by solady's `weekday` (1 Monday, 7 Sunday): Friday from 20:00, the weekend, Monday to 02:00.
    function _inBand(uint256 x) internal pure returns (bool) {
        uint256 d = ((x / 86400 + 3) % 7) + 1;
        uint256 s = x % 86400;
        return (d == 5 && s >= 20 hours) || d == 6 || d == 7 || (d == 1 && s < 2 hours);
    }

    /// @dev The set as ruled: a minute to under an hour, or exactly 7, 14, 21 or 28 days.
    function _inSet(uint256 t) internal pure returns (bool) {
        return (t >= 60 && t < 3600) || t == 7 days || t == 14 days || t == 21 days || t == 28 days;
    }
}
