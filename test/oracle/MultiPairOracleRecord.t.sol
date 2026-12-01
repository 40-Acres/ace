// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {stdError} from "forge-std/StdError.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {WarpClock} from "../utils/WarpClock.sol";
import {AceFixtures} from "../utils/AceFixtures.sol";
import {MultiPairOracleRecord} from "../../src/oracle/MultiPairOracleRecord.sol";
import {OracleRecord} from "../../src/oracle/OracleRecord.sol";
import {MockAggregatorV3} from "../mocks/MockAggregatorV3.sol";
import {MockShortReturnFeed} from "../mocks/MockShortReturnFeed.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockSequencerFeed} from "../mocks/MockSequencerFeed.sol";

/// @title MultiPairOracleRecordTest
/// @notice The multi-pair ORACLE record in units: add-only registration, per-pair reads and the wrong-pair revert; it carries no sequencer gate.
/// @dev Three pairs with three decimal gaps (+12, +2, -12), each on its own feed, scale and staleness.
/// @dev The differential row holds every read to `OracleRecord`'s on the same feed and pair, so the frame cannot drift from it.
contract MultiPairOracleRecordTest is WarpClock {
    MultiPairOracleRecord internal record; // the default subject
    MockERC20 internal usdc; // 6 decimals
    MockERC20 internal weth; // 18 decimals
    MockERC20 internal cbbtc; // 8 decimals
    MockERC20 internal dai; // 18 decimals, the quote of the negative-gap pair
    MockAggregatorV3 internal ethUsd; // 8-dec
    MockAggregatorV3 internal btcUsd; // 8-dec
    MockAggregatorV3 internal usdcDai; // 18-dec
    address internal stranger = address(0x5157);

    uint256 internal constant ETH_STALENESS = 1 hours;
    uint256 internal constant BTC_STALENESS = 25 hours;
    uint256 internal constant USDC_STALENESS = 2 hours;
    int256 internal constant ETH = 2000e8;
    int256 internal constant BTC = 60_000e8;
    int256 internal constant USDC_IN_DAI = 1e18;

    function setUp() public {
        _warpTo(365 days); // clear of genesis, so staleness arithmetic sits on both sides of every bound
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        cbbtc = new MockERC20("Coinbase BTC", "cbBTC", 8);
        dai = new MockERC20("Dai", "DAI", 18);
        ethUsd = new MockAggregatorV3(8);
        btcUsd = new MockAggregatorV3(8);
        usdcDai = new MockAggregatorV3(18);
        ethUsd.push(ETH);
        btcUsd.push(BTC);
        usdcDai.push(USDC_IN_DAI);
        record = new MultiPairOracleRecord(address(this));
    }

    function _registerAll(MultiPairOracleRecord r) internal {
        r.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
        r.registerPair(address(usdc), address(cbbtc), address(btcUsd), BTC_STALENESS);
        r.registerPair(address(dai), address(usdc), address(usdcDai), USDC_STALENESS);
    }

    /// @dev A human price, stated independently of the record through the test tree's one frame law.
    function _px(uint256 humanWad, MockERC20 q, MockERC20 c) internal view returns (uint256) {
        return AceFixtures.px(humanWad, address(q), address(c));
    }

    /// @dev Every read on the pair is closed: no price, no twin, no above.
    function _assertDark(MultiPairOracleRecord r, MockERC20 q, MockERC20 c, string memory why) internal view {
        assertEq(r.minPrice(address(q), address(c)), 0, string.concat(why, ": minPrice"));
        assertEq(r.lastObserved(address(q), address(c)), 0, string.concat(why, ": lastObserved"));
        assertFalse(r.persistedBelowDistress(address(q), address(c), type(uint256).max), string.concat(why, ": distress twin"));
        assertFalse(r.persistedBelowSettle(address(q), address(c), type(uint256).max), string.concat(why, ": settle twin"));
        assertFalse(r.persistedAbove(address(q), address(c), 0), string.concat(why, ": above"));
    }

    /// @dev Every read on the pair is live at exactly `p`, with the strict edges on both sides.
    function _assertLiveAt(MultiPairOracleRecord r, MockERC20 q, MockERC20 c, uint256 p, string memory why) internal view {
        assertGt(p, 0, string.concat(why, ": PREMISE a nonzero price"));
        assertEq(r.minPrice(address(q), address(c)), p, string.concat(why, ": minPrice"));
        assertEq(r.lastObserved(address(q), address(c)), p, string.concat(why, ": lastObserved"));
        assertFalse(r.persistedBelowDistress(address(q), address(c), p), string.concat(why, ": p == x is not below"));
        assertTrue(r.persistedBelowDistress(address(q), address(c), p + 1), string.concat(why, ": distress twin below p + 1"));
        assertFalse(r.persistedBelowSettle(address(q), address(c), p), string.concat(why, ": settle twin strict"));
        assertTrue(r.persistedBelowSettle(address(q), address(c), p + 1), string.concat(why, ": settle twin below p + 1"));
        assertFalse(r.persistedAbove(address(q), address(c), p), string.concat(why, ": p == x is not above"));
        assertTrue(r.persistedAbove(address(q), address(c), p - 1), string.concat(why, ": above p - 1"));
    }

    // ============ registration ============

    function test_Register_StoresTheWiringAndEmits() public {
        uint256 num = (uint256(1) << 96) * 1e6; // the hub's frame times USDC's atoms per whole token
        uint256 den = 1e8 * 1e18; // the feed's scale times WETH's atoms per whole token
        vm.expectEmit(true, true, true, true, address(record));
        emit MultiPairOracleRecord.PairRegistered(address(usdc), address(weth), address(ethUsd), ETH_STALENESS, num, den);
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);

        MultiPairOracleRecord.Pair memory s = record.pairOf(address(usdc), address(weth));
        assertEq(address(s.feed), address(ethUsd), "the feed");
        assertEq(s.maxStaleness, ETH_STALENESS, "the staleness");
        assertEq(s.priceNum, num, "the numerator");
        assertEq(s.priceDen, den, "the denominator");
        assertTrue(record.supportsPair(address(usdc), address(weth)), "the pair is served");
        assertFalse(record.supportsPair(address(weth), address(usdc)), "its inverse is not");
        assertEq(address(record.pairOf(address(weth), address(usdc)).feed), address(0), "an unregistered pair reads empty");
    }

    /// @notice The owner is the address the constructor NAMES, never the deployer: a factory or CREATE2 deploy cannot keep the key.
    function test_Ctor_TheNamedOwnerOwnsIt_NotTheDeployer() public {
        assertEq(record.owner(), address(this), "the named owner");
        vm.prank(stranger); // the deployer, standing in for a factory
        MultiPairOracleRecord r = new MultiPairOracleRecord(address(this));
        assertEq(r.owner(), address(this), "the named owner holds the key, not the deployer");
        r.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        r.registerPair(address(usdc), address(cbbtc), address(btcUsd), BTC_STALENESS);
    }

    /// @notice A zero owner is refused at deploy, by OZ's own rail: a record nobody could ever register on.
    function testRevert_Ctor_RefusesAZeroOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new MultiPairOracleRecord(address(0));
    }

    function testRevert_Register_OnlyTheOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
        assertFalse(record.supportsPair(address(usdc), address(weth)), "nothing was registered");
    }

    /// @notice ADD-ONLY: a registered pair cannot be re-pointed, not even to the feed it already has.
    function testRevert_Register_ARegisteredPairNeverChanges() public {
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
        MultiPairOracleRecord.Pair memory before = record.pairOf(address(usdc), address(weth));
        MockAggregatorV3 other = new MockAggregatorV3(18);
        other.push(1e18);

        vm.expectRevert(MultiPairOracleRecord.PairExists.selector);
        record.registerPair(address(usdc), address(weth), address(other), ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.PairExists.selector);
        record.registerPair(address(usdc), address(weth), address(ethUsd), BTC_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.PairExists.selector);
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);

        assertEq(abi.encode(record.pairOf(address(usdc), address(weth))), abi.encode(before), "the wiring is untouched");
    }

    /// @notice No two registered pairs are each other's inverse: whichever order lands first refuses the other.
    function testRevert_Register_TheInverseIsRefused_EitherOrder() public {
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.InversePairExists.selector);
        record.registerPair(address(weth), address(usdc), address(ethUsd), ETH_STALENESS);
        assertFalse(record.supportsPair(address(weth), address(usdc)), "the inverse stays unserved");

        MultiPairOracleRecord r = new MultiPairOracleRecord(address(this));
        r.registerPair(address(weth), address(usdc), address(ethUsd), ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.InversePairExists.selector);
        r.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
        assertFalse(r.supportsPair(address(usdc), address(weth)), "and the other way round");
    }

    function testRevert_Register_Rails() public {
        address q = address(usdc);
        address c = address(weth);
        address f = address(ethUsd);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(q, c, address(0), ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(address(0), c, f, ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(q, address(0), f, ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(q, q, f, ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(q, c, f, 0);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(q, c, f, uint256(type(uint96).max) + 1);
        assertFalse(record.supportsPair(q, c), "no refused registration left a pair behind");

        record.registerPair(q, c, f, type(uint96).max); // the widest staleness the slot holds is admitted
        assertEq(record.pairOf(q, c).maxStaleness, type(uint96).max, "stored whole");
    }

    /// @notice A token over 18 decimals is refused on either side, the bound genesis applies; 18 itself is admitted on both.
    function testRevert_Register_RefusesATokenOverEighteenDecimals() public {
        MockERC20 wide = new MockERC20("Wide", "W19", 19);
        MockERC20 edge = new MockERC20("Edge", "E18", 18);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(address(wide), address(weth), address(ethUsd), ETH_STALENESS);
        vm.expectRevert(MultiPairOracleRecord.BadParams.selector);
        record.registerPair(address(usdc), address(wide), address(ethUsd), ETH_STALENESS);
        assertFalse(record.supportsPair(address(wide), address(weth)), "no 19-decimal quote registered");
        assertFalse(record.supportsPair(address(usdc), address(wide)), "no 19-decimal collateral registered");

        record.registerPair(address(edge), address(weth), address(ethUsd), ETH_STALENESS);
        record.registerPair(address(usdc), address(edge), address(ethUsd), ETH_STALENESS);
        assertTrue(record.supportsPair(address(edge), address(weth)), "an 18-decimal quote registers");
        assertTrue(record.supportsPair(address(usdc), address(edge)), "an 18-decimal collateral registers");
    }

    /// @notice The feed's decimals take no bound: a wide feed never prices high, and one too wide to scale refuses the registration.
    /// @dev 59 decimals beside an 18-decimal collateral is the widest denominator that fits; 60 overflows it.
    function test_Register_AWideFeedNeverPricesHighAndAnUnscalableOneIsRefused() public {
        MockAggregatorV3 f59 = new MockAggregatorV3(59);
        f59.push(int256(2000 * 10 ** 59));
        record.registerPair(address(usdc), address(weth), address(f59), ETH_STALENESS);
        assertEq(record.minPrice(address(usdc), address(weth)), 0, "2000e59 is too wide for the numerator: closed, never high");
        MockAggregatorV3 f60 = new MockAggregatorV3(60);
        vm.expectRevert(stdError.arithmeticError); // 10^60 x 10^18 overflows the denominator: a panic, before anything is stored
        record.registerPair(address(usdc), address(dai), address(f60), ETH_STALENESS);
        assertFalse(record.supportsPair(address(usdc), address(dai)), "nothing registered");
        MockERC20 zeroDec = new MockERC20("Zero", "Z0", 0);
        record.registerPair(address(usdc), address(zeroDec), address(f60), ETH_STALENESS); // 10^60 x 10^0 fits: no feed bound refuses it
        assertTrue(record.supportsPair(address(usdc), address(zeroDec)), "a 60-decimal feed registers where its scale fits");
    }

    /// @notice The scale is INTERVIEWED: a feed or a token that cannot answer `decimals()` registers nothing.
    /// @dev A contract with no `decimals()` reverts with NO data; a codeless address reverts too, its payload set by the codegen lane.
    function testRevert_Register_ANonAnsweringDecimalsRegistersNothing() public {
        address noCode = address(0xDEAD);
        address noDecimals = address(new MockSequencerFeed()); // code, but no `decimals()`
        vm.expectRevert(); // the codeless payload differs between the IR and legacy lanes, so only the revert is pinned
        record.registerPair(address(usdc), address(weth), noCode, ETH_STALENESS);
        vm.expectRevert(bytes(""));
        record.registerPair(address(usdc), address(weth), noDecimals, ETH_STALENESS);
        vm.expectRevert(bytes(""));
        record.registerPair(noDecimals, address(weth), address(ethUsd), ETH_STALENESS);
        vm.expectRevert(bytes(""));
        record.registerPair(address(usdc), noDecimals, address(ethUsd), ETH_STALENESS);
        assertFalse(record.supportsPair(address(usdc), address(weth)), "nothing registered");
    }

    /// @notice Renouncing freezes the pair set; the pairs already registered keep reading.
    function test_Renounce_FreezesThePairSet() public {
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
        record.renounceOwnership();
        assertEq(record.owner(), address(0), "no owner");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        record.registerPair(address(usdc), address(cbbtc), address(btcUsd), BTC_STALENESS);
        assertFalse(record.supportsPair(address(usdc), address(cbbtc)), "the set is frozen");
        _assertLiveAt(record, usdc, weth, _px(2000e18, usdc, weth), "the registered pair");
    }

    /// @notice A renounce with a transfer pending still freezes: the pending owner can no longer accept the key.
    function test_Renounce_WithATransferPending_StillFreezes() public {
        record.transferOwnership(stranger);
        record.renounceOwnership();
        assertEq(record.pendingOwner(), address(0), "the pending transfer is cleared");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        record.acceptOwnership();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS);
    }

    /// @notice The key moves in two steps: the old owner keeps it until the new one accepts.
    function test_TwoStepTransfer_TheKeyMovesOnAccept() public {
        record.transferOwnership(stranger);
        record.registerPair(address(usdc), address(weth), address(ethUsd), ETH_STALENESS); // still ours until accepted
        vm.prank(stranger);
        record.acceptOwnership();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        record.registerPair(address(usdc), address(cbbtc), address(btcUsd), BTC_STALENESS);
        vm.prank(stranger);
        record.registerPair(address(usdc), address(cbbtc), address(btcUsd), BTC_STALENESS);
        assertTrue(record.supportsPair(address(usdc), address(cbbtc)), "the new owner registers");
    }

    // ============ the reads, per pair ============

    /// @notice Three pairs on one record, three decimal gaps, each priced in the hub's frame off its own feed.
    function test_Reads_EachPairInItsOwnFrame() public {
        _registerAll(record);
        _assertLiveAt(record, usdc, weth, _px(2000e18, usdc, weth), "USDC/WETH, gap +12");
        _assertLiveAt(record, usdc, cbbtc, _px(60_000e18, usdc, cbbtc), "USDC/cbBTC, gap +2");
        _assertLiveAt(record, dai, usdc, _px(1e18, dai, usdc), "DAI/USDC, gap -12, an 18-dec feed");
    }

    /// @notice A pair's feed moves only that pair.
    function test_Reads_AFeedMovesOnlyItsOwnPair() public {
        _registerAll(record);
        uint256 b = record.minPrice(address(usdc), address(cbbtc));
        uint256 c = record.minPrice(address(dai), address(usdc));
        ethUsd.push(ETH / 2);
        _assertLiveAt(record, usdc, weth, _px(1000e18, usdc, weth), "the moved pair");
        assertEq(record.minPrice(address(usdc), address(cbbtc)), b, "cbBTC unmoved");
        assertEq(record.minPrice(address(dai), address(usdc)), c, "USDC unmoved");
    }

    /// @notice Each pair keeps its own staleness bound: at one hour the ETH pair still reads, a second past it does not.
    function test_Reads_StalenessIsPerPair() public {
        _registerAll(record);
        _warpBy(ETH_STALENESS);
        _assertLiveAt(record, usdc, weth, _px(2000e18, usdc, weth), "ETH at exactly its bound");
        _warpBy(1);
        _assertDark(record, usdc, weth, "ETH a second past its bound");
        _assertLiveAt(record, usdc, cbbtc, _px(60_000e18, usdc, cbbtc), "cbBTC on its 25h bound");
        _assertLiveAt(record, dai, usdc, _px(1e18, dai, usdc), "USDC on its 2h bound");
        _warpBy(USDC_STALENESS - ETH_STALENESS);
        _assertDark(record, dai, usdc, "USDC a second past its bound");
        _assertLiveAt(record, usdc, cbbtc, _px(60_000e18, usdc, cbbtc), "cbBTC still");
    }

    /// @notice A sick pair answers closed and leaves every other pair exact.
    function test_Reads_ASickPairLeavesTheOthersExact() public {
        _registerAll(record);
        uint256 pb = _px(60_000e18, usdc, cbbtc);
        uint256 pc = _px(1e18, dai, usdc);

        ethUsd.setReverting(true);
        _assertDark(record, usdc, weth, "a reverting feed");
        _assertLiveAt(record, usdc, cbbtc, pb, "cbBTC beside a reverting feed");
        _assertLiveAt(record, dai, usdc, pc, "USDC beside a reverting feed");
        ethUsd.setReverting(false);

        ethUsd.push(0);
        _assertDark(record, usdc, weth, "a zero answer");
        ethUsd.push(-1);
        _assertDark(record, usdc, weth, "a negative answer");
        ethUsd.setRound(10, ETH, _now(), 9);
        _assertDark(record, usdc, weth, "an incomplete round");
        ethUsd.setRound(11, ETH, _now() + 1, 11);
        _assertDark(record, usdc, weth, "a round stamped ahead of the chain");
        ethUsd.setRound(12, ETH, type(uint256).max, 12);
        _assertDark(record, usdc, weth, "a stamp at the word's ceiling");
        _assertLiveAt(record, usdc, cbbtc, pb, "cbBTC through all of it");
        _assertLiveAt(record, dai, usdc, pc, "USDC through all of it");

        ethUsd.setRound(13, ETH, _now(), 13);
        _assertLiveAt(record, usdc, weth, _px(2000e18, usdc, weth), "a fit round reads again");
    }

    /// @notice The absurd-answer guard is per pair, on the pair's own numerator: the edge prices, one past it is closed.
    function test_Reads_AbsurdAnswerClosedOnlyPastThePairsEdge() public {
        _registerAll(record);
        int256 edge = int256(type(uint256).max / record.pairOf(address(usdc), address(weth)).priceNum);
        ethUsd.push(edge);
        assertGt(record.lastObserved(address(usdc), address(weth)), 0, "the largest framable answer prices");
        ethUsd.push(edge + 1);
        _assertDark(record, usdc, weth, "one past it");
        _assertLiveAt(record, usdc, cbbtc, _px(60_000e18, usdc, cbbtc), "the other pair is untouched");
    }

    /// @notice A fit answer too small to survive the frame is NO price: zero, and never below anything.
    function test_Reads_AnAnswerFramingToZeroIsNoPriceNotBelow() public {
        MockERC20 q = new MockERC20("Q0", "Q0", 0);
        MockAggregatorV3 f = new MockAggregatorV3(24);
        f.push(1); // 1e-24 whole quote per whole WETH, framed at 2^96 / 1e42
        record.registerPair(address(q), address(weth), address(f), 1 hours);
        assertEq(record.minPrice(address(q), address(weth)), 0, "the frame floors it to zero");
        assertEq(record.lastObserved(address(q), address(weth)), 0, "lastObserved with it");
        assertFalse(record.persistedBelowDistress(address(q), address(weth), 1), "zero is no price, never below one");
        assertFalse(record.persistedBelowSettle(address(q), address(weth), type(uint256).max), "nor below anything");
        assertFalse(record.persistedAbove(address(q), address(weth), 0), "nor above zero");
    }

    /// @notice A return too short to decode reverts the pair's read, as it does on OracleRecord.
    function testRevert_Reads_AShortReturnRevertsThePairsRead() public {
        _registerAll(record);
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        record.registerPair(address(usdc), address(other), address(new MockShortReturnFeed()), ETH_STALENESS);
        assertTrue(record.supportsPair(address(usdc), address(other)), "PREMISE: the short feed answered decimals and registered");
        vm.expectRevert();
        record.lastObserved(address(usdc), address(other));
        vm.expectRevert();
        record.minPrice(address(usdc), address(other));
        _assertLiveAt(record, usdc, weth, _px(2000e18, usdc, weth), "a sibling pair still reads");
    }

    // ============ the wrong pair ============

    /// @notice An unregistered pair REVERTS on every read; only `supportsPair` answers it, false.
    function testRevert_WrongPair_EveryReadRevertsNotZero() public {
        _registerAll(record);
        _assertWrongPair(address(weth), address(usdc), "the inverse of a registered pair");
        _assertWrongPair(address(usdc), address(dai), "an unregistered pair of registered tokens");
        _assertWrongPair(address(0), address(weth), "a zero quote");
        _assertWrongPair(address(usdc), address(0), "a zero collateral");
    }

    function _assertWrongPair(address q, address c, string memory why) internal {
        assertFalse(record.supportsPair(q, c), why);
        vm.expectRevert(MultiPairOracleRecord.WrongPair.selector);
        record.minPrice(q, c);
        vm.expectRevert(MultiPairOracleRecord.WrongPair.selector);
        record.lastObserved(q, c);
        vm.expectRevert(MultiPairOracleRecord.WrongPair.selector);
        record.persistedBelowDistress(q, c, 0);
        vm.expectRevert(MultiPairOracleRecord.WrongPair.selector);
        record.persistedBelowSettle(q, c, 0);
        vm.expectRevert(MultiPairOracleRecord.WrongPair.selector);
        record.persistedAbove(q, c, 0);
    }

    /// @notice No `UNIT_SCALE()`: the frame is the hub's constant 2^96, so one would add nothing; no `DEPTH_WINDOW()`: this class holds no window.
    /// @notice No `SEQUENCER_FEED()` and no `GRACE()`: the record carries no sequencer gate on any chain.
    function test_Surface_NoUnitScaleNoDepthWindowNoGate() public view {
        (bool okScale,) = address(record).staticcall(abi.encodeWithSignature("UNIT_SCALE()"));
        assertFalse(okScale, "no UNIT_SCALE(): genesis reads its absence as no claim");
        (bool okDepth,) = address(record).staticcall(abi.encodeWithSignature("DEPTH_WINDOW()"));
        assertFalse(okDepth, "no DEPTH_WINDOW()");
        (bool okSeq,) = address(record).staticcall(abi.encodeWithSignature("SEQUENCER_FEED()"));
        assertFalse(okSeq, "no SEQUENCER_FEED(): the record carries no sequencer gate");
        (bool okGrace,) = address(record).staticcall(abi.encodeWithSignature("GRACE()"));
        assertFalse(okGrace, "no GRACE()");
    }

    // ============ the differential: one pair here is OracleRecord there ============

    /// @notice On the same feed and pair, every read equals OracleRecord's: the frame, the edges, staleness and, for quotes over 8 decimals, the absurd guard.
    /// @dev Answers stop at 1e40, under a narrower quote's edge; `test_Reads_AbsurdAnswerClosedOnlyPastThePairsEdge` pins USDC's.
    function testFuzz_Differential_EveryReadEqualsOracleRecord(uint8 qd, uint8 cd, uint8 fd, uint256 raw, uint256 age, uint256 x) public {
        qd = uint8(bound(qd, 0, 18));
        cd = uint8(bound(cd, 0, 18));
        fd = uint8(bound(fd, 0, 24));
        age = bound(age, 0, 2 hours);
        int256 answer = int256(bound(raw, 0, 1e40)) - 1; // both sides of zero; the absurd edge only for a quote over 8 decimals

        MockERC20 q = new MockERC20("Q", "Q", qd);
        MockERC20 c = new MockERC20("C", "C", cd);
        MockAggregatorV3 f = new MockAggregatorV3(fd);
        f.setRound(1, answer, _now() - age, 1);
        OracleRecord single = new OracleRecord(address(f), address(q), address(c), 1 hours);
        record.registerPair(address(q), address(c), address(f), 1 hours);

        (address qa, address ca) = (address(q), address(c));
        uint256 p = single.lastObserved(qa, ca);
        x = bound(x, p == 0 ? 0 : p - 1, p == type(uint256).max ? p : p + 1); // the strict edges are where a drift would show
        assertEq(record.minPrice(qa, ca), single.minPrice(qa, ca), "minPrice");
        assertEq(record.lastObserved(qa, ca), p, "lastObserved");
        assertEq(record.persistedBelowDistress(qa, ca, x), single.persistedBelowDistress(qa, ca, x), "distress twin");
        assertEq(record.persistedBelowSettle(qa, ca, x), single.persistedBelowSettle(qa, ca, x), "settle twin");
        assertEq(record.persistedAbove(qa, ca, x), single.persistedAbove(qa, ca, x), "above");
    }

    /// @notice The frame restated from the decimals, off the 8-dec happy case: 0, 18 and 20-dec feeds land where the formula says.
    function test_Frame_IsTheQuoteOverFeedTimesCollateral() public {
        uint8[3] memory decs = [uint8(0), 18, 20];
        for (uint256 i; i < decs.length; i++) {
            MockERC20 c = new MockERC20("C", "C", 18);
            MockAggregatorV3 f = new MockAggregatorV3(decs[i]);
            f.push(int256(3 * 10 ** decs[i]) + 7); // three whole units and a sub-unit tail
            record.registerPair(address(usdc), address(c), address(f), 1 hours);
            uint256 want = FullMath.mulDiv(3 * 10 ** decs[i] + 7, (uint256(1) << 96) * 1e6, 10 ** decs[i] * 1e18);
            assertEq(record.minPrice(address(usdc), address(c)), want, "floor(answer x 2^96 x 10^qd / (10^fd x 10^cd))");
        }
    }
}
