// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Ace} from "../../../src/ace/hub/Ace.sol";
import {Loan, MarketParams} from "../../../src/ace/hub/Types.sol";
import {Probe} from "../../../src/ace/hub/libraries/Probe.sol";
import {HUB_POLICY_GAS} from "../../../src/config/Defaults.sol";
import {IAggregatorV3} from "../../../src/interfaces/IAggregatorV3.sol";
import {IPersistenceRecord} from "../../../src/interfaces/IPersistenceRecord.sol";
import {Extension, IRollPolicy} from "../../../src/interfaces/IRollPolicy.sol";
import {ReopenHeldOracleRecord} from "../../../src/oracle/ReopenHeldOracleRecord.sol";
import {WeekendDarkOracleRecord} from "../../../src/oracle/WeekendDarkOracleRecord.sol";
import {AceVault} from "../../../src/vault/AceVault.sol";
import {CapListing, ProductConfig} from "../../../src/vault/libraries/AceVaultCaps.sol";
import {BorrowRequest, VaultConfig} from "../../../src/vault/libraries/AceVaultFlows.sol";
import {StocksCuratorTerms} from "../../../src/vault/curated/StocksCuratorTerms.sol";
import {CuratorTermsConfig, Listing, Row as TermsRow} from "../../../src/vault/curated/CuratorTerms.sol";
import {MockERC20} from "../../mocks/MockERC20.sol";
import {AceFixtures} from "../../utils/AceFixtures.sol";
import {AceReader} from "../../utils/AceReader.sol";
import {BandedVaults} from "../../utils/BandedVaults.sol";
import {VaultSeed} from "../../utils/VaultSeed.sol";
import {WarpClock} from "../../utils/WarpClock.sol";

/// @notice The hub's two capped asks exactly as the hub makes them, for a test to put a budget to.
contract CappedAsk {
    /// @notice The band-on price read: `Borrower.cappedPrice`'s probe, its code check warming the record first.
    function price(address record, bytes calldata data, uint256 cap) external view returns (bool answered, uint256 word) {
        return Probe.askWordCapped(record, data, cap);
    }

    /// @notice The roll-policy consent: `Borrower._askPolicy`'s probe, a yes only for the exact selector.
    function consent(address policy, bytes calldata data, uint256 cap) external view returns (bool) {
        return Probe.askBool(policy, data, cap, bytes32(IRollPolicy.admitsExtension.selector));
    }
}

/// @notice A Chainlink proxy's current aggregator.
interface IFeedProxy {
    function aggregator() external view returns (address);
}

/// @notice One stocks row's feed and its busiest real 30 minutes, as `scripts/feed-gaps.sh` measured them over eight weeks.
struct StockRow {
    string name;
    address feed;
    uint256 blockAt; // the first block at or after the window's last round
    uint256 end; // that round's stamp
    uint256 rounds; // rounds stamped in the window, the latest included
}

/// @title ReopenHeldRecordGasFork
/// @notice S-14: the reopen-held record's cold capped reads at each stocks row's busiest real window on Base, against the hub's budgets.
/// @notice A cold `minPrice` must fit half of `POLICY_GAS`, and `forceClose`'s capped read and the extension consent, read cold, the whole of it.
/// @dev No token is touched: the pair is two mocks over the real feed and uptime feed, so this runs on any Foundry.
/// @dev COLD IS COUNTED: the fully warm read, plus EIP-2929's surcharge for every distinct account and slot it touched, from a state-diff recording.
/// @dev The count is checked on each test's first row against a new fork at the same block, whose first read pays every access cold.
/// @dev Only the first: after one state-diff recording a later fork's first read comes back part warm, so only the count stays sound past it.
/// @dev `vm.cool` cannot stand in on a fork: measured, a read after it costs what the warm read does, to within 20 gas.
/// @dev Each row also logs the least budget each read answers under, found by bisection, which is the figure a `POLICY_GAS` ruling needs.
/// @dev Skipped cleanly with neither BASE_RPC_URL nor ALCHEMY_API_KEY.
contract ReopenHeldRecordGasForkTest is WarpClock {
    address internal constant SEQUENCER_FEED = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433; // Chainlink's L2 sequencer uptime feed on Base
    uint256 internal constant GRACE = 3600;
    uint256 internal constant STALENESS = 90_000; // every stock row's, A-3
    uint256 internal constant HOLD_GAP = 43_200; // every stock row's, A-4: the record's search band is [now - HOLD_GAP, now - HOLD]
    uint256 internal constant HOLD = 30 minutes;
    uint256 internal constant COLD_PRICE_GAS = 110_000; // the cold minPrice budget, half the hub's policy budget
    uint256 internal constant MAX_CAP = 500_000; // the hub's ceiling on POLICY_GAS
    uint256 internal constant STEP = 256; // the bisection's resolution, in gas
    uint256 internal constant COLD_ACCOUNT = 2500; // EIP-2929: a cold account access costs 2600, a warm one 100
    uint256 internal constant COLD_SLOT = 2000; // EIP-2929: a cold SLOAD costs 2100, a warm one 100
    uint256 internal constant Q96 = 1 << 96;
    bytes32 internal constant VAULT_ROOT = 0xb7a4de03362d20465bcc8b45bb9625cb4abe76f109b674085f908e1bc61c7000; // erc7201:ace.curatorvault
    uint256 internal constant PERF_FEE_SLOT = 12; // `VaultLayout.perfFeeBps`: the door ledger's word is full, so the fee takes a word of its own

    string internal url;
    bool internal live;
    uint256 internal forkBlock;
    MockERC20 internal usdc;
    MockERC20 internal stock;
    CappedAsk internal asker;

    function setUp() public {
        url = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(url).length == 0 && bytes(vm.envOr("ALCHEMY_API_KEY", string(""))).length != 0) url = vm.rpcUrl("base");
        live = bytes(url).length != 0;
    }

    /// @dev The seven rows, densest first, at their busiest window in the eight weeks to 2026-11-30.
    function _rows() internal pure returns (StockRow[7] memory r) {
        r[0] = StockRow("SNDK", 0x388b0dC46C0Fb05A74BeE0994fa5b02c6Fcca2eA, 61_267_885, 1_795_443_952, 31);
        r[1] = StockRow("NVDA", 0x04689a41629776563E6822F76f2e57D148d28513, 61_267_750, 1_795_443_925, 24);
        r[2] = StockRow("SPCX", 0x6A634B235903C4ad6376892180d6fF8612e3Fa68, 52_869_241, 1_792_527_829, 18);
        r[3] = StockRow("META", 0x6526aE6797A76123638b863AeE4dD27Ba4E4b27D, 53_112_270, 1_793_013_887, 15);
        r[4] = StockRow("MSFT", 0xeB10A6c9aa7E537aEd766C08c35Dae35B321b18c, 53_214_991, 1_793_219_329, 14);
        r[5] = StockRow("GOOGL", 0x5bF49E0ffA937CE2FfF033c739aD7C634c4D34F2, 53_215_030, 1_793_219_407, 12);
        r[6] = StockRow("AAPL", 0x787f13dEa48Db0897CbCDD985de77809D837F988, 53_435_054, 1_793_659_455, 11);
    }

    /* ============================== THE THREE BUDGETED READS ============================== */

    /// @notice Cold `minPrice` at each row's busiest window fits half the hub's policy budget.
    /// @dev Measured two ways that must agree: a new fork's first read, the record's own cold access added, and the warm read plus EIP-2929's cold surcharges.
    /// @dev The two densest rows also log the real feed's curve: the cold read as the window empties.
    function test_Fork_ReopenMinPriceCold_AtTheBusiestWindow_Under110k() public {
        if (!live) return vm.skip(true);
        StockRow[7] memory rows = _rows();
        string memory over;
        for (uint256 i; i < rows.length; ++i) {
            (uint256 used, ReopenHeldOracleRecord rec) = _minPriceRow(rows[i], i == 0);
            if (used > COLD_PRICE_GAS) over = string.concat(over, " ", rows[i].name, "=", vm.toString(used));
            if (i < 2) _curve(rows[i], rec);
        }
        assertEq(bytes(over).length, 0, string.concat("cold minPrice over 110k:", over));
    }

    /// @dev One row's cold `minPrice` by count; on the first row, checked against a new fork's first read.
    function _minPriceRow(StockRow memory row, bool check) internal returns (uint256 used, ReopenHeldOracleRecord rec) {
        rec = _forkAt(row);
        bytes memory q = abi.encodeCall(IPersistenceRecord.minPrice, (address(usdc), address(stock)));
        uint256 fresh;
        if (check) {
            (uint256 g, uint256 p) = _coldMinPrice(rec);
            assertGt(p, 0, string.concat(row.name, ": premise: the record prices at its busiest window"));
            fresh = g + COLD_ACCOUNT; // the record is kept across forks, which leaves it warm: its own cold access is added back
        }
        (uint256 warm, uint256 accts, uint256 slots) = _warmAndTouched(address(rec), q);
        used = warm + COLD_ACCOUNT * accts + COLD_SLOT * slots;
        if (check) assertApproxEqAbs(fresh, used, 1000, string.concat(row.name, ": the count disagrees with a new fork's first read"));
        _logProbes(row, address(rec), q);
        console2.log(
            string.concat(
                "ROW ",
                row.name,
                " rounds=",
                vm.toString(row.rounds),
                " coldMinPrice=",
                vm.toString(used),
                check ? string.concat(" newFork=", vm.toString(fresh)) : "",
                " warm=",
                vm.toString(warm),
                " accounts=",
                vm.toString(accts),
                " slots=",
                vm.toString(slots)
            )
        );
    }

    /// @notice `forceClose`'s take price, the capped read under `POLICY_GAS` with nothing warm but the record, answers at each busiest window.
    /// @dev Logs the least cold budget it answers under, and the warm one the crank's own read needs after its distress and band reads.
    function test_Fork_ReopenForceCloseTakePriceCold_AtTheBusiestWindow_UnderPolicyGas() public {
        if (!live) return vm.skip(true);
        StockRow[7] memory rows = _rows();
        string memory over;
        for (uint256 i; i < rows.length; ++i) {
            uint256 need = _cappedRow(rows[i], i == 0);
            if (need > HUB_POLICY_GAS) over = string.concat(over, " ", rows[i].name, "(needs ", vm.toString(need), ")");
        }
        assertEq(bytes(over).length, 0, string.concat("forceClose's cold capped read is dark under 220k:", over));
    }

    /// @dev One row's least cold budget for the capped read by count; on the first row, checked against bisection over new forks and the ask at 220k.
    function _cappedRow(StockRow memory row, bool check) internal returns (uint256 need) {
        ReopenHeldOracleRecord rec = _forkAt(row);
        bytes memory q = abi.encodeCall(IPersistenceRecord.minPrice, (address(usdc), address(stock)));
        uint256 fresh;
        bool at220;
        if (check) {
            _fresh();
            (bool answered, uint256 word) = asker.price(address(rec), q, HUB_POLICY_GAS);
            at220 = answered && word != 0;
            fresh = _leastPriceCap(address(rec), q, true);
        }
        (, uint256 accts, uint256 slots) = _warmAndTouched(address(rec), q);
        uint256 warm = _leastPriceCap(address(rec), q, false);
        need = warm + COLD_ACCOUNT * (accts - 1) + COLD_SLOT * slots; // the probe has warmed the record
        if (check) {
            assertApproxEqAbs(fresh, need, 2 * STEP + 1000, string.concat(row.name, ": the count disagrees with bisection over new forks"));
            assertEq(at220, need <= HUB_POLICY_GAS, string.concat(row.name, ": the count disagrees with the ask at 220k"));
        }
        console2.log(
            string.concat(
                "ROW ",
                row.name,
                " leastColdBudget=",
                vm.toString(need),
                check ? string.concat(" newForks=", vm.toString(fresh), " askAt220k=", at220 ? "prices" : "dark") : "",
                " leastWarmBudget=",
                vm.toString(warm)
            )
        );
    }

    /// @notice The vault's extension consent, every address it touches cold, fits the hub's policy budget at each busiest window.
    /// @dev Cold by count: the vault, its terms and the hub are deployed here, and a fork keeps them only as persistent accounts, which it leaves warm.
    /// @dev So the warm consent is measured, and EIP-2929's surcharge added for every account and slot it touched, the count the minPrice row checks.
    /// @dev Three shapes, judged on the dearest: the same expiry; a day longer, which reads the exit gate; and a day longer with an exit request standing.
    /// @dev Only the last prices the requests, and only it reads the stored performance fee; the row logs whether that slot was read.
    function test_Fork_ReopenExtensionConsentAllCold_AtTheBusiestWindow_UnderPolicyGas() public {
        if (!live) return vm.skip(true);
        StockRow[7] memory rows = _rows();
        string memory over;
        for (uint256 i; i < rows.length; ++i) {
            (uint256 used, uint256 need) = _consentRow(rows[i]);
            if (used > HUB_POLICY_GAS || need > HUB_POLICY_GAS) over = string.concat(over, " ", rows[i].name, "=", vm.toString(need));
        }
        assertEq(bytes(over).length, 0, string.concat("the cold extension consent overran 220k:", over));
    }

    /// @dev One row's consent in its three shapes; the dearest all-cold gas and least budget, the shape with a request standing.
    function _consentRow(StockRow memory row) internal returns (uint256 used, uint256 need) {
        ReopenHeldOracleRecord rec = _forkAt(row);
        AceVault vault = _vault(rec);
        Extension memory e = _extension(rec, vault);
        _consentShape(row.name, "sameExpiry", vault, e);
        e.expiry = e.newExpiry - 1 days; // a day longer, its new term still a week, so the stocks terms' set admits it
        _consentShape(row.name, "longer", vault, e);
        bytes32 feeSlot = bytes32(uint256(VAULT_ROOT) + PERF_FEE_SLOT);
        bytes memory q = abi.encodeCall(IRollPolicy.admitsExtension, (e, ""));
        bool before = _readsSlot(address(vault), q, address(vault), feeSlot);
        address lp = makeAddr("fork.lp");
        uint256 shares = vault.balanceOf(lp) / 100;
        vm.prank(lp);
        vault.requestExit(shares);
        (used, need) = _consentShape(row.name, "longerWithExits", vault, e);
        bool read = _readsSlot(address(vault), q, address(vault), feeSlot);
        console2.log(string.concat("ROW ", row.name, " reads the stored perf fee: longer ", before ? "yes" : "no", ", longerWithExits ", read ? "yes" : "no"));
    }

    /// @dev One consent shape by count: the all-cold gas, and the least budget the hub's ask consents under, the vault warmed by its probe.
    function _consentShape(string memory name, string memory shape, AceVault vault, Extension memory e) internal returns (uint256 used, uint256 need) {
        bytes memory q = abi.encodeCall(IRollPolicy.admitsExtension, (e, ""));
        assertEq(vault.admitsExtension(e, ""), IRollPolicy.admitsExtension.selector, string.concat(name, " ", shape, ": premise: the vault consents"));
        (uint256 warm, uint256 accts, uint256 slots) = _warmAndTouched(address(vault), q);
        uint256 surcharge = COLD_ACCOUNT * accts + COLD_SLOT * slots;
        used = warm + surcharge;
        need = _leastConsentCapWarm(address(vault), q) + surcharge - COLD_ACCOUNT;
        console2.log(
            string.concat(
                "ROW ",
                name,
                " ",
                shape,
                " consentAllCold=",
                vm.toString(used),
                " leastColdBudget=",
                vm.toString(need),
                " warm=",
                vm.toString(warm),
                " accounts=",
                vm.toString(accts),
                " slots=",
                vm.toString(slots)
            )
        );
    }

    /// @notice THE WORST CASE, beside the busiest windows: a reopen 31 minutes back with 31 prints since, the gallop overshooting the print into stale rounds.
    /// @dev Measured at SNDK's densest real window, the hold gap set so the round standing at the window's start is the only one in the band at or before it.
    /// @dev That is a reopen print's probe path there: 6 reads galloping past it, 4 bisecting back to it, the bisection at full depth for its bracket.
    function test_Fork_ReopenWorstCase_AReopenBisectedToFullDepth_AtTheDensestWindow() public {
        if (!live) return vm.skip(true);
        StockRow memory row = _rows()[0];
        _forkAt(row);
        ReopenHeldOracleRecord rec = _reopenAtTheStanding(row);
        bytes memory q = abi.encodeCall(IPersistenceRecord.minPrice, (address(usdc), address(stock)));
        uint256 probes = _probes(address(rec), q, row.feed);
        assertEq(probes, 10, "premise: the search reads 6 galloping and 4 bisecting");
        (uint256 warm, uint256 accts, uint256 slots) = _warmAndTouched(address(rec), q);
        uint256 minCold = warm + COLD_ACCOUNT * accts + COLD_SLOT * slots;
        uint256 capped = _leastPriceCap(address(rec), q, false) + COLD_ACCOUNT * (accts - 1) + COLD_SLOT * slots;
        uint256 consent = _worstConsent(rec);
        console2.log(
            string.concat(
                "WORST SNDK rounds=",
                vm.toString(row.rounds),
                " probes=",
                vm.toString(probes),
                " coldMinPrice=",
                vm.toString(minCold),
                " leastColdBudget=",
                vm.toString(capped),
                " consentLeastColdBudget=",
                vm.toString(consent)
            )
        );
        assertLe(capped, HUB_POLICY_GAS, "the worst case's capped read overran 220k");
        assertLe(consent, HUB_POLICY_GAS, "the worst case's consent overran 220k");
    }

    /// @notice THE PROBE CAP: a read whose search spends all 16 probes on SNDK's real feed, counted cold, against the hub's budgets.
    /// @dev No real window holds the 129 or more prints in 30 minutes that 16 probes need, so 255 rounds are written after the real latest one.
    /// @dev They go into the real aggregator's own storage with `vm.store`, never `vm.mockCall`, so every probe pays the real read path.
    /// @dev Half an hour past the real latest round R, R stands at the window's start and the hold gap puts it alone at the band's edge.
    /// @dev The gallop reads 9 rounds back to the one before R, and the bisection 7 more down to R: MAX_PROBES, the read still lit.
    function test_Fork_ReopenWorstCase_SixteenProbes_AtTheCap() public {
        if (!live) return vm.skip(true);
        StockRow memory row = _rows()[0];
        _forkAt(row);
        (uint80 pid, int256 answer,, uint256 t0,) = IAggregatorV3(row.feed).latestRoundData();
        (,,, uint256 tb,) = IAggregatorV3(row.feed).getRoundData(pid - 1);
        assertLt(tb, t0, "premise: the round before R is strictly older, so it sits outside the band");
        _warpTo(t0 + HOLD + 60);
        _appendRounds(row.feed, pid, answer, t0 + 61, 255);
        ReopenHeldOracleRecord rec = new WeekendDarkOracleRecord(row.feed, address(usdc), address(stock), STALENESS, SEQUENCER_FEED, GRACE, _now() - t0);
        bytes memory q = abi.encodeCall(IPersistenceRecord.minPrice, (address(usdc), address(stock)));
        assertGt(rec.minPrice(address(usdc), address(stock)), 0, "premise: the record prices at the cap");
        uint256 probes = _probes(address(rec), q, row.feed);
        assertEq(probes, rec.MAX_PROBES(), "premise: the search spends every probe");
        (uint256 warm, uint256 accts, uint256 slots) = _warmAndTouched(address(rec), q);
        uint256 minCold = warm + COLD_ACCOUNT * accts + COLD_SLOT * slots;
        uint256 capped = _leastPriceCap(address(rec), q, false) + COLD_ACCOUNT * (accts - 1) + COLD_SLOT * slots;
        uint256 consent = _worstConsent(rec);
        console2.log(
            string.concat(
                "CAP SNDK probes=",
                vm.toString(probes),
                " coldMinPrice=",
                vm.toString(minCold),
                " leastColdBudget=",
                vm.toString(capped),
                " consentLeastColdBudget=",
                vm.toString(consent),
                " accounts=",
                vm.toString(accts),
                " slots=",
                vm.toString(slots)
            )
        );
        assertLe(capped, HUB_POLICY_GAS, "the capped read at the probe cap overran 220k");
        assertLe(consent, HUB_POLICY_GAS, "the consent at the probe cap overran 220k");
    }

    /// @dev Write `n` rounds after the proxy's latest, `pid`, into its OCR2 aggregator: answer `a`, stamped 6 s apart from `t1`, the latest moved to the last.
    /// @dev The transmissions mapping and the latest-round field are found from what the proxy's own reads touch, and the packing checked against R first.
    function _appendRounds(address feed, uint80 pid, int256 a, uint256 t1, uint256 n) internal {
        address agg = IFeedProxy(feed).aggregator();
        (uint256 base, bytes32 hot, uint256 off) = _ocr2Layout(feed, agg, pid, a);
        for (uint256 k = 1; k <= n; ++k) {
            uint256 t = t1 + (k - 1) * 6;
            vm.store(agg, keccak256(abi.encode(uint256(uint32(pid)) + k, base)), bytes32((t << 224) | (t << 192) | uint256(uint192(int192(a)))));
        }
        uint256 h = uint256(vm.load(agg, hot));
        vm.store(agg, hot, bytes32((h & ~(uint256(type(uint32).max) << off)) | ((uint256(uint32(pid)) + n) << off)));
        (uint80 id,,, uint256 u,) = IAggregatorV3(feed).latestRoundData();
        assertEq(id, pid + uint80(n), "premise: the proxy reads the appended latest round");
        assertEq(u, t1 + (n - 1) * 6, "premise: the appended latest round's stamp");
    }

    /// @dev The aggregator's transmissions base slot and latest-round field, the packing checked against the latest round `pid`, answer `a`.
    function _ocr2Layout(address feed, address agg, uint80 pid, int256 a) internal returns (uint256 base, bytes32 hot, uint256 off) {
        bytes32 s0;
        (base, s0) = _transmissionSlot(feed, agg, pid, uint32(pid));
        uint256 w0 = uint256(vm.load(agg, s0));
        (,,, uint256 u0,) = IAggregatorV3(feed).getRoundData(pid);
        assertEq(uint32(w0 >> 224), u0, "premise: a transmission's top 32 bits are its on-chain stamp");
        assertEq(int256(int192(uint192(w0))), a, "premise: a transmission's low 192 bits are its answer");
        (hot, off) = _latestRoundField(feed, agg, s0, uint32(pid));
    }

    /// @dev The slot `getRoundData` reads for aggregator round `r`, and the transmissions mapping's base slot it hashes from.
    function _transmissionSlot(address feed, address agg, uint80 pid, uint32 r) internal returns (uint256 base, bytes32 slot) {
        vm.record();
        IAggregatorV3(feed).getRoundData(pid);
        (bytes32[] memory reads,) = vm.accesses(agg);
        vm.stopRecord();
        for (uint256 i; i < reads.length; ++i) {
            for (uint256 b; b < 64; ++b) {
                if (keccak256(abi.encode(uint256(r), b)) == reads[i]) return (b, reads[i]);
            }
        }
        revert("premise: no read of the aggregator is a transmissions mapping slot");
    }

    /// @dev The one slot and bit offset `latestRoundData` reads holding aggregator round `r0`, the transmission slot `s0` aside.
    function _latestRoundField(address feed, address agg, bytes32 s0, uint32 r0) internal returns (bytes32 slot, uint256 off) {
        vm.record();
        IAggregatorV3(feed).latestRoundData();
        (bytes32[] memory reads,) = vm.accesses(agg);
        vm.stopRecord();
        uint256 found;
        for (uint256 i; i < reads.length; ++i) {
            if (reads[i] == s0 || (found != 0 && reads[i] == slot)) continue;
            uint256 w = uint256(vm.load(agg, reads[i]));
            for (uint256 o; o <= 224; o += 8) {
                if (uint32(w >> o) != r0) continue;
                (slot, off) = (reads[i], o);
                ++found;
            }
        }
        assertEq(found, 1, "premise: exactly one field the latest read touches holds the latest round");
    }

    /// @dev A record over the row's feed whose hold gap makes the round standing at the window's start the only one in the band at or before it.
    function _reopenAtTheStanding(StockRow memory row) internal returns (ReopenHeldOracleRecord rec) {
        (uint80 id,,,,) = IAggregatorV3(row.feed).latestRoundData();
        (,,, uint256 ts,) = IAggregatorV3(row.feed).getRoundData(id - uint80(row.rounds));
        (,,, uint256 tb,) = IAggregatorV3(row.feed).getRoundData(id - uint80(row.rounds) - 1);
        assertLt(tb, ts, "premise: the round before the standing one is strictly older");
        assertLe(ts, _now() - HOLD, "premise: the standing round is at or before the window's start");
        rec = new WeekendDarkOracleRecord(row.feed, address(usdc), address(stock), STALENESS, SEQUENCER_FEED, GRACE, _now() - ts);
        vm.makePersistent(address(rec));
        assertGt(rec.minPrice(address(usdc), address(stock)), 0, "premise: the record prices");
    }

    /// @dev The consent's least cold budget in its dearest shape, on a vault over `rec`: a day longer, an exit request standing.
    function _worstConsent(ReopenHeldOracleRecord rec) internal returns (uint256 need) {
        AceVault vault = _vault(rec);
        Extension memory e = _extension(rec, vault);
        e.expiry = e.newExpiry - 1 days; // a day longer, its new term still a week, so the stocks terms' set admits it
        address lp = makeAddr("fork.lp");
        uint256 shares = vault.balanceOf(lp) / 100;
        vm.prank(lp);
        vault.requestExit(shares);
        (, need) = _consentShape("SNDK-worst", "longerWithExits", vault, e);
    }

    function _logProbes(StockRow memory row, address rec, bytes memory q) internal {
        console2.log(string.concat("ROW ", row.name, " probes=", vm.toString(_probes(rec, q, row.feed))));
    }

    /// @dev How many past rounds one call reads from `feed`, counted off a state-diff recording.
    function _probes(address target, bytes memory data, address feed) internal returns (uint256 n) {
        vm.startStateDiffRecording();
        (bool ok,) = target.staticcall(data);
        Vm.AccountAccess[] memory diff = vm.stopAndReturnStateDiff();
        assertTrue(ok, "premise: the call answered");
        for (uint256 i; i < diff.length; ++i) {
            if (diff[i].account != feed || diff[i].accessor != target || diff[i].data.length < 4) continue;
            if (bytes4(diff[i].data) == IAggregatorV3.getRoundData.selector) ++n;
        }
    }

    /// @dev Whether one call reads `slot` of `acct`.
    function _readsSlot(address target, bytes memory data, address acct, bytes32 slot) internal returns (bool) {
        vm.startStateDiffRecording();
        (bool ok,) = target.staticcall(data);
        Vm.AccountAccess[] memory diff = vm.stopAndReturnStateDiff();
        assertTrue(ok, "premise: the call answered");
        for (uint256 i; i < diff.length; ++i) {
            for (uint256 j; j < diff[i].storageAccesses.length; ++j) {
                if (diff[i].storageAccesses[j].account == acct && diff[i].storageAccesses[j].slot == slot) return true;
            }
        }
        return false;
    }

    /* ============================== THE RIG ============================== */

    /// @dev Fork at the row's busiest window, rolled on until its last round is on chain, and the record over its feed, kept across forks.
    function _forkAt(StockRow memory row) internal returns (ReopenHeldOracleRecord rec) {
        vm.createSelectFork(url, row.blockAt);
        for (uint256 i; i < 50 && _latestStamp(row.feed) < row.end; ++i) {
            vm.rollFork(block.number + 1);
        }
        forkBlock = block.number;
        _anchorClock();
        assertEq(_latestStamp(row.feed), row.end, string.concat(row.name, ": premise: the window's last round is on chain"));
        assertApproxEqAbs(_now(), row.end, 60, string.concat(row.name, ": premise: the fork sits at the window's end"));
        assertEq(_inWindow(row.feed), row.rounds, string.concat(row.name, ": premise: the window holds the measured rounds"));
        usdc = new MockERC20("USD Coin", "USDC", 6);
        stock = new MockERC20(row.name, row.name, 18);
        asker = new CappedAsk();
        WeekendDarkOracleRecord w = new WeekendDarkOracleRecord(row.feed, address(usdc), address(stock), STALENESS, SEQUENCER_FEED, GRACE, HOLD_GAP);
        assertGe((_now() + 5 days) % 7 days, w.WINDOW_LENGTH(), string.concat(row.name, ": premise: the busiest window is not a weekend's"));
        rec = w;
        vm.makePersistent(address(usdc), address(stock), address(asker));
        vm.makePersistent(address(rec));
    }

    /// @dev The same block, and the same clock, on a new fork: a new journal, so the next call pays every account and slot cold.
    function _fresh() internal {
        uint256 t = _now();
        vm.createSelectFork(url, forkBlock);
        _warpTo(t);
    }

    function _latestStamp(address feed) internal view returns (uint256 upd) {
        (,,, upd,) = IAggregatorV3(feed).latestRoundData();
    }

    /// @dev Rounds stamped in the last HOLD, the latest included: the ones a read walks, less the latest, plus the one standing at its start.
    function _inWindow(address feed) internal view returns (uint256 n) {
        (uint80 id,,, uint256 upd,) = IAggregatorV3(feed).latestRoundData();
        uint256 from = _now() - HOLD;
        while (upd > from) {
            ++n;
            --id;
            (,,, upd,) = IAggregatorV3(feed).getRoundData(id);
        }
    }

    /// @dev The gas of one fully warm call, and the distinct accounts and storage slots it touches, precompiles left out as always warm.
    function _warmAndTouched(address target, bytes memory data) internal returns (uint256 warm, uint256 accts, uint256 slots) {
        (bool ok,) = target.staticcall(data);
        assertTrue(ok, "premise: the priming call answered");
        vm.startStateDiffRecording();
        uint256 g = gasleft();
        (ok,) = target.staticcall(data);
        warm = g - gasleft();
        Vm.AccountAccess[] memory diff = vm.stopAndReturnStateDiff();
        assertTrue(ok, "premise: the warm call answered");
        address[] memory seen = new address[](diff.length);
        uint256 nSlots;
        for (uint256 i; i < diff.length; ++i) {
            nSlots += diff[i].storageAccesses.length;
        }
        bytes32[] memory keys = new bytes32[](nSlots);
        for (uint256 i; i < diff.length; ++i) {
            address a = diff[i].account;
            if (uint160(a) > 0xffff && !_has(seen, accts, a)) seen[accts++] = a;
            for (uint256 j; j < diff[i].storageAccesses.length; ++j) {
                bytes32 k = keccak256(abi.encode(diff[i].storageAccesses[j].account, diff[i].storageAccesses[j].slot));
                if (!_hasKey(keys, slots, k)) keys[slots++] = k;
            }
        }
    }

    function _has(address[] memory xs, uint256 n, address x) internal pure returns (bool) {
        for (uint256 i; i < n; ++i) {
            if (xs[i] == x) return true;
        }
        return false;
    }

    function _hasKey(bytes32[] memory xs, uint256 n, bytes32 x) internal pure returns (bool) {
        for (uint256 i; i < n; ++i) {
            if (xs[i] == x) return true;
        }
        return false;
    }

    /// @dev Cold `minPrice` as the AERO fork suite means it: every account it touches cold, the record included.
    function _coldMinPrice(ReopenHeldOracleRecord rec) internal returns (uint256 used, uint256 p) {
        _fresh();
        uint256 g = gasleft();
        p = rec.minPrice(address(usdc), address(stock));
        used = g - gasleft();
    }

    /// @dev The least budget, to STEP gas, under which the capped price read answers a price, cold or warm; MAX_CAP + 1 if none up to the ceiling does.
    function _leastPriceCap(address rec, bytes memory q, bool cold) internal returns (uint256) {
        (uint256 lo, uint256 hi) = (1, MAX_CAP + 1);
        if (!cold) asker.price(rec, q, MAX_CAP); // warm every account and slot the read touches
        while (hi - lo > STEP) {
            uint256 mid = (lo + hi) / 2;
            if (cold) _fresh();
            (bool a, uint256 w) = asker.price(rec, q, mid);
            if (a && w != 0) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    /// @dev The least budget, to STEP gas, under which the warm consent is a yes; MAX_CAP + 1 if none up to the ceiling is.
    function _leastConsentCapWarm(address vault, bytes memory q) internal returns (uint256) {
        (uint256 lo, uint256 hi) = (1, MAX_CAP + 1);
        asker.consent(vault, q, MAX_CAP); // warm every account and slot the ask touches
        while (hi - lo > STEP) {
            uint256 mid = (lo + hi) / 2;
            if (asker.consent(vault, q, mid)) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    /// @dev The real feed's curve, by count: the cold read and the least cold capped budget as the window empties, at six points across HOLD.
    function _curve(StockRow memory row, ReopenHeldOracleRecord rec) internal {
        bytes memory q = abi.encodeCall(IPersistenceRecord.minPrice, (address(usdc), address(stock)));
        uint256 t0 = _now();
        uint256[6] memory at = [uint256(0), 450, 900, 1350, 1750, HOLD + 60];
        for (uint256 i; i < at.length; ++i) {
            _warpTo(t0 + at[i]);
            assertGt(rec.minPrice(address(usdc), address(stock)), 0, "premise: the record prices along the curve");
            (uint256 warm, uint256 accts, uint256 slots) = _warmAndTouched(address(rec), q);
            uint256 used = warm + COLD_ACCOUNT * accts + COLD_SLOT * slots;
            uint256 need = _leastPriceCap(address(rec), q, false) + COLD_ACCOUNT * (accts - 1) + COLD_SLOT * slots;
            console2.log(
                string.concat(
                    "CURVE ",
                    row.name,
                    " rounds=",
                    vm.toString(_inWindow(row.feed)),
                    " coldMinPrice=",
                    vm.toString(used),
                    " leastColdBudget=",
                    vm.toString(need)
                )
            );
        }
        _warpTo(t0);
    }

    /// @dev A band-on door vault on the stocks terms over the record, on the stocks config's rail, a minute to 28 days, and an LP's cash in it.
    function _vault(ReopenHeldOracleRecord rec) internal returns (AceVault vault) {
        (Ace hub,) = AceFixtures.newAceWithEscrow(AceFixtures.TREASURY);
        VaultConfig memory cfg = VaultConfig({
            ace: address(hub), asset: address(usdc), curator: address(0x2506), guardian: address(0xB6BE), perfFeeBps: 1000, vestWindow: 7 days, seed: 1e6
        });
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        Listing[] memory l = new Listing[](1);
        l[0] = Listing({
            collateral: address(stock), row: TermsRow({record: address(rec), bufferBps: 4000, lenderAprBps: 1200, minTenor: 1 minutes, maxTenor: 28 days})
        });
        CuratorTermsConfig memory c = CuratorTermsConfig({
            vault: predicted,
            ace: address(hub),
            asset: address(usdc),
            settings: address(0),
            minPrincipal: 100e6,
            coverageWad: 1.25e18,
            timelock: 3 days,
            minTenor: 1 minutes,
            maxTenor: 28 days,
            door: true,
            inKind: false
        });
        StocksCuratorTerms bt = new StocksCuratorTerms(c, l, BandedVaults.ruled());
        VaultSeed.fund(cfg, predicted);
        ProductConfig memory pc = ProductConfig({terms: address(bt), drainable: true, capTimelock: 1 days, minTenor: 1 minutes, maxTenor: 28 days});
        CapListing[] memory caps = new CapListing[](2);
        caps[0] = CapListing(address(stock), 100_000e6);
        caps[1] = CapListing(predicted, 100_000e6);
        vault = new AceVault(cfg, pc, caps, "40A-TERM-STOCKS-USDC", "40A-TERM-STOCKS-USDC");
        require(address(vault) == predicted, "rig: the vault landed off its predicted address");
        address lp = makeAddr("fork.lp");
        usdc.mint(lp, 100_000e6);
        vm.startPrank(lp);
        usdc.approve(address(vault), 100_000e6);
        vault.deposit(100_000e6, lp);
        vm.stopPrank();
    }

    /// @dev One loan on 100 units at a third of the record, and the extension its holder's own `extend` would hand the vault.
    function _extension(ReopenHeldOracleRecord rec, AceVault vault) internal returns (Extension memory e) {
        address borrower = makeAddr("fork.borrower");
        e = _extOf(Ace(vault.ACE()), _borrow(rec, vault, borrower), borrower);
    }

    function _borrow(ReopenHeldOracleRecord rec, AceVault vault, address borrower) internal returns (uint256 loanId) {
        uint256 units = 100e18;
        uint256 principal = rec.minPrice(address(usdc), address(stock)) * units / Q96 / 3;
        stock.mint(borrower, units);
        vm.startPrank(borrower);
        stock.approve(address(vault), units);
        loanId = vault.borrow(
            BorrowRequest({collateral: address(stock), units: units, principal: principal, tenor: 0, minPayout: 0, minBufferWad: 0, deadline: 0}), "", ""
        );
        vm.stopPrank();
    }

    function _extOf(Ace hub, uint256 loanId, address borrower) internal returns (Extension memory e) {
        Loan memory ln = new AceReader(address(hub)).loan(loanId);
        MarketParams memory mp = hub.idToMarketParams(ln.market);
        (e.caller, e.loanId, e.borrower, e.units, e.debt, e.newDebt) = (borrower, loanId, ln.borrower, ln.collateralUnits, ln.debt, ln.debt);
        (e.expiry, e.newExpiry, e.src, e.dst) = (ln.expiry, uint64(_now()) + ln.tenor, mp, mp);
    }
}
