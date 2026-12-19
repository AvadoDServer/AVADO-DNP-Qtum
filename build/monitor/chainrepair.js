// Is the node on the real Qtum chain?
//
// Qtum changes its rules at fixed block heights (hard forks). A node that is
// not updated in time keeps following the old rules, on a chain nobody else
// uses. Updating it later does not bring it back: the node already has those
// blocks, and it refuses the real chain because it splits off too far back.
// It then stays on its last block for ever ("Synchronizing blockheaders" over
// and over in the log).
//
// Two AVADO releases came out after such a hard fork:
//   0.0.11 (Qtum v24.1) was on the old chain from 15 February 2025 until the
//          update of 14 November 2025, always ending at block 4,616,157;
//   0.0.12 (Qtum v27.1) did not know the hard fork of 12 January 2026.
//
// The way back: forget the wrong chain from its first block on (Qtum's
// `invalidateblock`, undone by `reconsiderblock`). The wallet's keys are not
// part of the chain and are not touched.
//
// Node 12 syntax only (that is what the package runs).

// The first block of each hard fork on the real chain (Qtum's chainparams.cpp:
// nCancunHeight, nPectraHeight). ADD A LINE when a new Qtum release brings a
// new hard fork, once that block exists.
const MAINNET_FORKS = [
    { height: 4590000, hash: "400355ed4e305ace8e17504f231ae4d227e74d5f29508b8ffeb6516dabdd16cc", date: "2025-02-15" },
    { height: 5483000, hash: "24befd7c5d62969cea72e5a6f8d7dbc4e9afd89cb8aa70a04ce3154f99cb2be2", date: "2026-01-12" },
];

// A node on the real chain has a recent last block (one every 32 s). Only a
// node whose last block is older than this is looked at, so a mistake in the
// table above can never touch a node that works.
const STUCK_SECONDS = 24 * 60 * 60;

// "height:hash,height:hash" (regtest only, for test/chain-repair-e2e.sh)
const parseForks = (text) => String(text || "").split(",").map((s) => s.trim()).filter(Boolean).map((s) => {
    const parts = s.split(":");
    return { height: parseInt(parts[0], 10), hash: parts[1], date: null };
});

const forksFor = (chain, testForks) => {
    if (chain === "main") return MAINNET_FORKS;
    if (chain === "regtest") return parseForks(testForks);
    return [];
};

// The first block of the wrong chain the node is on, or null when there is
// nothing to repair: the node is on the real chain, has not got as far as the
// hard fork yet, or has a recent last block.
const findWrongBlock = async (rpc, testForks, nowSeconds) => {
    const info = await rpc("getblockchaininfo", [], { timeout: 15000 });
    const forks = forksFor(info.chain, testForks);
    if (!(typeof info.time === "number" && nowSeconds - info.time > STUCK_SECONDS)) return null;
    for (const fork of forks) {
        if (info.blocks < fork.height) return null;
        const hash = await rpc("getblockhash", [fork.height], { timeout: 15000 });
        if (!/^[0-9a-f]{64}$/.test(hash)) throw new Error(`unexpected block hash at ${fork.height}`);
        if (hash !== fork.hash) return { height: fork.height, hash, date: fork.date, tip: info.blocks };
    }
    return null;
};

// Did a running Qtum say no? Not when it is stopping (503), starting (-28) or
// not there: the box restarts or Qtum crashed, and the repair just goes on.
const qtumRefused = (err) => typeof err.code === "number" && err.code !== 503 && err.code !== -28;

module.exports = { MAINNET_FORKS, STUCK_SECONDS, parseForks, forksFor, findWrongBlock, qtumRefused };
