// AceVault's RECOVERIES MODE: a door vault whose door pays a seized pot's recovery to the shares that bore its loss, as of
// the collect's block. The vault's half is two things. The door's collect opens a tracker batch at this block for each pot
// it hands over, so entry shuts for the rest of the block while exits stay open; and the guardian's dead-pot exemption is
// refused, so a hub pot shuts entry until the door collects it. The four rules:
//   - `aRecoveriesCollectOpensTheBlocksBatch`: a door collect that hands over a nonzero pot leaves the batch open at its block;
//   - `noEntryAfterARecoveriesCollectInItsBlock`: after one, over nonzero tracked shares, `deposit` and `mint` revert in its block;
//   - `aRecoveriesCollectMovesNoCash`: the collect moves none of the asset and grants no allowance over the vault's;
//   - `theExemptionRefusesInRecoveriesMode`: `exemptDeadPots` reverts for every caller.
// Each has a witness: a collect hands over a pot, entry lands again in a later block, an entry moves the asset in this
// scene, and the same vault with the word clear takes its guardian's exemption. The door's pocket, which pays the batch, is
// not in this scene; its Foundry invariants carry it.
//
// THE SCENE, VaultKeys': the MUNGED vault (scripts/certora-munge-vault.sh), DummyERC20 as its asset, and the three linked
// libraries; the hub, the title, the terms and the door NONDET. Each conf PINS the copy to the one forwarded verb its rules
// call: `VaultRecoveries.conf` to `collectForfeited`, `VaultRecoveriesExempt.conf` to `exemptDeadPots`. `deposit` and `mint`
// are not forwarded, so the pinned copy runs them whole. Every rule reads only the vault's storage and the asset's, so an
// arbitrary hub or product answer only adds paths.
//
// THE HUB'S FOUR WRITING CALLS ON A COLLECT ARE NONDET BY NAME: `forceClose`, `finalize`, `redeemInKind` and the sweep's
// `collect`. Unnamed, the prover AUTO-summarizes them, and a non-view AUTO summary havocs every contract but the vault, the
// asset's balances among them, which the cash rule reads. Named, each lands with an arbitrary answer and writes nothing. So
// the cash rule is a fact of the vault's own code; a real hub's `collect` pays owed cash IN, and that is the hub specs'.
// The calls' failure branches go with the havoc: a summarized call lands. On a collect those branches move no asset and write
// no tracker word: a skipped loan end continues as a landed one, an empty pot hands over zero as an answer of zero does, and
// every other failure reverts the collect.
//
// WHAT THIS SPEC ASSUMES, each a fact of every deploy that the prover cannot see, as the constructor is not run:
//   - VaultKeys' `scene`: the suffix matches the named immutables, the constructor's rails, a real clock, a product that is
//     neither the vault nor the asset, and a real sender;
//   - RECOVERIES MODE AS THE CONSTRUCTOR LEAVES IT (`recoveries`): the word nonzero, the tracker on, not in kind, and a door.
//     The constructor writes the word only for the recoveries bit, refuses that bit with no door, and refuses a door in kind;
//   - A REAL CHAIN UNDER THE TRACKER (`realChain`), for the rules that read its block: a block number in (0, 2^48), as the
//     tracker stamps blocks in a uint48, and a stored `foldBlock` no later than this block, as the tracker writes it only as
//     the block that writes it, or zero.
// Math.mulDiv IS NONDET, as VaultKeys has it: no rule here reads a quotient, so an arbitrary answer only adds paths.
// Loops unroll twice, so a collect's batch holds at most two ids, which each rule states.

using DummyERC20 as token;

methods {
    function Math.mulDiv(uint256 x, uint256 y, uint256 d) internal returns (uint256) => NONDET;
    function Math.mulDiv(uint256 x, uint256 y, uint256 d, Math.Rounding r) internal returns (uint256) => NONDET;

    function tailMatches() external returns (bool) envfree;
    function recoveriesWord() external returns (uint256) envfree;
    function tracked() external returns (bool) envfree;
    function fold() external returns (uint64, uint64) envfree;
    function trackedSupplyOf() external returns (uint256) envfree;
    function GUARDIAN() external returns (address) envfree;
    function TERMS() external returns (address) envfree;
    function DOOR() external returns (address) envfree;
    function IN_KIND() external returns (bool) envfree;
    function PERF_FEE_BPS() external returns (uint16) envfree;
    function VEST_WINDOW() external returns (uint64) envfree;
    function CAP_TIMELOCK() external returns (uint64) envfree;
    function MIN_TENOR() external returns (uint64) envfree;
    function MAX_TENOR() external returns (uint64) envfree;
    function token.balanceOf(address) external returns (uint256) envfree;
    function token.allowance(address, address) external returns (uint256) envfree;

    // the hub's writing calls on a collect, named so the prover does not AUTO-havoc the asset under them; see the header
    function _.forceClose(uint256) external => NONDET;
    function _.finalize(uint256) external => NONDET;
    function _.redeemInKind(uint256, address) external => NONDET;
    function _.collect(address, address) external => NONDET;

    unresolved external in _._ => DISPATCH [
        token.balanceOf(address),
        token.transfer(address,uint256),
        token.transferFrom(address,address,uint256),
        token.approve(address,uint256)
    ] default NONDET;
}

// The vault as every deploy leaves it, VaultKeys' scene; see the header.
function scene(env e) {
    require tailMatches();
    require PERF_FEE_BPS() <= 5000;
    require VEST_WINDOW() >= 3600 && VEST_WINDOW() <= 604800;
    require CAP_TIMELOCK() >= 86400 && CAP_TIMELOCK() <= 1209600;
    require MIN_TENOR() >= 60 && MIN_TENOR() <= MAX_TENOR() && MAX_TENOR() <= 31536000;
    require e.block.timestamp > 0 && e.block.timestamp < 2^63;
    require TERMS() != currentContract && TERMS() != token;
    require DOOR() != currentContract && DOOR() != token;
    require e.msg.sender != 0;
}

// Recoveries mode as its constructor leaves it: the word set, the tracker on, not in kind, and a door.
function recoveries(env e) {
    scene(e);
    require recoveriesWord() != 0 && tracked() && !IN_KIND() && DOOR() != 0;
}

// A real chain under the tracker: a block that fits its uint48 stamps, and no open batch stamped after it.
function realChain(env e) {
    require e.block.number > 0 && e.block.number < 2^48;
    uint64 n;
    uint64 b;
    n, b = fold();
    require to_mathint(b) <= to_mathint(e.block.number);
}

// ---- the collect opens the block's batch ----

// A recoveries collect that hands over a nonzero pot leaves the tracker's batch open at its own block.
rule aRecoveriesCollectOpensTheBlocksBatch(env e, uint256[] ids) {
    recoveries(e);
    realChain(e);
    require e.msg.sender == DOOR() && ids.length <= 2;

    uint256[] out = collectForfeited(e, ids);

    uint64 n1;
    uint64 b1;
    n1, b1 = fold();
    bool handed = (out.length > 0 && out[0] != 0) || (out.length > 1 && out[1] != 0);
    assert handed => to_mathint(b1) == to_mathint(e.block.number), "a recoveries collect handed over a pot and left no batch open at its block";
}

// witness: a recoveries collect does hand over a nonzero pot, so the rule above is not passing on collects that hand none
rule aRecoveriesCollectCanHandOverAPot(env e, uint256[] ids) {
    recoveries(e);
    realChain(e);
    require e.msg.sender == DOOR() && ids.length <= 2;

    uint256[] out = collectForfeited(e, ids);

    satisfy (out.length > 0 && out[0] != 0) || (out.length > 1 && out[1] != 0);
}

// ---- entry shuts for the rest of that block ----

// After a recoveries collect that hands over a pot, with tracked shares standing, no entry lands in the rest of its block.
rule noEntryAfterARecoveriesCollectInItsBlock(env e, env e2, uint256[] ids, uint256 amount, address receiver, bool byShares) {
    recoveries(e);
    realChain(e);
    require e.msg.sender == DOOR() && ids.length <= 2;
    require e2.block.number == e.block.number && e2.block.timestamp == e.block.timestamp;

    uint256[] out = collectForfeited(e, ids);
    require (out.length > 0 && out[0] != 0) || (out.length > 1 && out[1] != 0);
    require trackedSupplyOf() != 0;

    if (byShares) {
        mint@withrevert(e2, amount, receiver);
    } else {
        deposit@withrevert(e2, amount, receiver);
    }

    assert lastReverted, "an entry landed in the block of a recoveries collect";
}

// witness: after such a collect a deposit lands in a later block, so the refusal above is the block's, not a vault shut for good
rule entryReopensAfterTheCollectsBlock(env e, env e2, uint256[] ids, uint256 assets, address receiver) {
    recoveries(e);
    realChain(e);
    require e.msg.sender == DOOR() && ids.length <= 2;
    require e2.block.number > e.block.number && e2.block.timestamp >= e.block.timestamp && e2.block.timestamp < 2^63;

    uint256[] out = collectForfeited(e, ids);
    require (out.length > 0 && out[0] != 0) || (out.length > 1 && out[1] != 0);
    require trackedSupplyOf() != 0;

    deposit@withrevert(e2, assets, receiver);

    satisfy !lastReverted;
}

// ---- the collect moves no cash ----

// A recoveries collect moves none of the asset: no holder's balance of it moves, and the vault grants no allowance over its own.
rule aRecoveriesCollectMovesNoCash(env e, uint256[] ids, address a) {
    recoveries(e);
    require e.msg.sender == DOOR() && ids.length <= 2;
    uint256 bal0 = token.balanceOf(a);
    uint256 allow0 = token.allowance(currentContract, a);

    collectForfeited(e, ids);

    assert token.balanceOf(a) == bal0, "a recoveries collect moved the asset";
    assert token.allowance(currentContract, a) == allow0, "a recoveries collect granted an allowance over the vault's asset";
}

// witness: an entry does move the asset in this scene, so the rule above is not passing on an asset no call reaches
rule anEntryMovesTheAsset(env e, uint256 assets, address receiver) {
    recoveries(e);
    uint256 bal0 = token.balanceOf(currentContract);

    deposit(e, assets, receiver);

    satisfy token.balanceOf(currentContract) != bal0;
}

// ---- the exemption is refused ----

// A recoveries vault refuses the dead-pot exemption to every caller, its guardian included.
rule theExemptionRefusesInRecoveriesMode(env e, uint256 expectedSettled) {
    recoveries(e);

    exemptDeadPots@withrevert(e, expectedSettled);

    assert lastReverted, "a recoveries vault took a dead-pot exemption";
}

// witness: a plain door vault, the word clear, takes its guardian's exemption, so the refusal above is the word's
rule theGuardianExemptsOutsideRecoveries(env e, uint256 expectedSettled) {
    scene(e);
    require recoveriesWord() == 0 && !tracked() && !IN_KIND() && DOOR() != 0;
    require e.msg.sender == GUARDIAN() && GUARDIAN() != 0;

    exemptDeadPots@withrevert(e, expectedSettled);

    satisfy !lastReverted;
}
