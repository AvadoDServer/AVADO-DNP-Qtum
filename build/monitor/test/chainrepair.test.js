const test = require("node:test");
const assert = require("node:assert");
const { MAINNET_FORKS, findWrongBlock, forksFor } = require("../chainrepair");

const NOW = 1797697668; // 19 December 2026
const DAY = 24 * 60 * 60;
const CANCUN = MAINNET_FORKS[0];
const PECTRA = MAINNET_FORKS[1];
const OLD_CHAIN = "5aeee3f73df92815758ddd038173a0fce9921b084499d2b74db8ee7481567609"; // a customer's block 4,590,000
const OTHER = "ab".repeat(32);

const node = ({ chain = "main", blocks, time, hashes = {} }) => {
    const calls = [];
    const rpc = async (method, params) => {
        calls.push(method);
        if (method === "getblockchaininfo") return { chain, blocks, headers: blocks, time };
        if (method === "getblockhash") {
            assert.ok(params[0] <= blocks, "asked for a block the node does not have");
            return hashes[params[0]];
        }
        throw new Error(`unexpected call ${method}`);
    };
    return { rpc, calls };
};

test("a node left on the chain from before the hard fork of February 2025", async () => {
    const { rpc } = node({ blocks: 4616157, time: NOW - 400 * DAY, hashes: { 4590000: OLD_CHAIN } });
    assert.deepStrictEqual(await findWrongBlock(rpc, "", NOW), { height: 4590000, hash: OLD_CHAIN, date: "2025-02-15", tip: 4616157 });
});

test("a node that only missed the hard fork of January 2026", async () => {
    const { rpc } = node({ blocks: 5700000, time: NOW - 200 * DAY, hashes: { 4590000: CANCUN.hash, 5483000: OTHER } });
    assert.deepStrictEqual(await findWrongBlock(rpc, "", NOW), { height: 5483000, hash: OTHER, date: "2026-01-12", tip: 5700000 });
});

test("a node on the real chain, also one that was off for a month", async () => {
    const hashes = { 4590000: CANCUN.hash, 5483000: PECTRA.hash };
    assert.strictEqual(await findWrongBlock(node({ blocks: 6405759, time: NOW - 40, hashes }).rpc, "", NOW), null);
    assert.strictEqual(await findWrongBlock(node({ blocks: 6300000, time: NOW - 30 * DAY, hashes }).rpc, "", NOW), null);
});

test("a first sync: before the hard fork, and between the two", async () => {
    assert.strictEqual(await findWrongBlock(node({ blocks: 4589999, time: NOW - 600 * DAY }).rpc, "", NOW), null);
    assert.strictEqual(await findWrongBlock(node({ blocks: 5000000, time: NOW - 500 * DAY, hashes: { 4590000: CANCUN.hash } }).rpc, "", NOW), null);
});

test("a node with a recent last block is never touched, whatever its blocks are", async () => {
    const n = node({ blocks: 6405759, time: NOW - 60, hashes: { 4590000: OTHER, 5483000: OTHER } });
    assert.strictEqual(await findWrongBlock(n.rpc, "", NOW), null);
    assert.deepStrictEqual(n.calls, ["getblockchaininfo"]);
});

test("testnet is left alone; the test table counts on regtest only", async () => {
    assert.strictEqual(await findWrongBlock(node({ chain: "test", blocks: 6000000, time: 0 }).rpc, `5:${OTHER}`, NOW), null);
    assert.strictEqual(forksFor("main", `5:${OTHER}`), MAINNET_FORKS);
    assert.deepStrictEqual(forksFor("regtest", `5:${OTHER}`), [{ height: 5, hash: OTHER, date: null }]);
});

test("no answer from the node is an error, not a repair", async () => {
    await assert.rejects(findWrongBlock(async () => { throw new Error("-28 Loading"); }, "", NOW), /Loading/);
    const odd = node({ blocks: 4616157, time: NOW - 400 * DAY, hashes: {} });
    await assert.rejects(findWrongBlock(odd.rpc, "", NOW), /unexpected block hash/);
});

test("only an answer of a running Qtum counts as a failed repair", () => {
    const { qtumRefused } = require("../chainrepair");
    const error = (message, code) => Object.assign(new Error(message), { code });
    assert.strictEqual(qtumRefused(error("Block not found", -5)), true);
    assert.strictEqual(qtumRefused(error("HTTP 500 Work queue depth exceeded", 500)), true);
    // Qtum stops or starts: the box restarts, or it crashed in the middle
    assert.strictEqual(qtumRefused(error("HTTP 503 <HTML><HEAD>", 503)), false);
    assert.strictEqual(qtumRefused(error("Loading block index…", -28)), false);
    assert.strictEqual(qtumRefused(error("connect ECONNREFUSED 127.0.0.1:3889", "ECONNREFUSED")), false);
    assert.strictEqual(qtumRefused(new Error("RPC invalidateblock: the connection was lost")), false);
});
