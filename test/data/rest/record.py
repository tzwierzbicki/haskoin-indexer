#!/usr/bin/env python3
"""Records what the REST interface of a regtest node says of a fixture's chain.

The node is started on a copy of the block files of a fixture
(`../regtest` or `../bch-regtest`), with `-reindex` and `-rest=1`, so that
it serves the same chain as the node that wrote the files. The script checks
that it does: for each block of `chain.json`, `/rest/blockhashbyheight` gives
its hash and `/rest/block` gives the bytes of the fixture's files. It then
records `/rest/spenttxouts` of each block, and of each stale block that the
fixture's node connected: the node is made to connect those by
`invalidateblock` of the main chain at their height, then `reconsiderblock`.

Back on the main chain, it records a few other answers, as `samples`: the
chain info, `/rest/getutxos` of three outpoints (an output that the chain
never spends, one that it spends, and one of a transaction that does not
exist), and the status and the words of the node for what it does not have.

The output is a JSON object: the node's version; `chain`, the hex of the
spent outputs of each block of `chain.json`, in its order; `stale`, the
hash and the hex of the spent outputs of each connected stale block, in the
order of `stale.json`; and `samples`. See README.md here.

    python3 -B test/data/rest/record.py --program core --bitcoind bitcoind \
        --fixture test/data/regtest --out test/data/rest/core-spent.json
"""

import argparse
import base64
import http.client
import json
import pathlib
import shutil
import socket
import subprocess
import tempfile
import time

# What a node of each program needs, besides the options of every node:
# the fixture of Bitcoin Core was written with -fastprune, and the one of
# Bitcoin Cash Node with the rules of before CashTokens below height 115.
PROGRAM_OPTIONS = {
    "core": ["-fastprune", "-fixedseeds=0", "-disablewallet"],
    "bchn": ["-upgrade9activationheight=115", "-expire=0", "-disablewallet"],
}


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class Node:
    """A regtest node with no peer, started with -reindex on a copy of files."""

    def __init__(self, bitcoind, datadir, port, options):
        self.datadir, self.port = datadir, port
        command = [bitcoind, "-regtest", f"-datadir={datadir}", f"-rpcport={port}"]
        command += ["-listen=0", "-connect=0", "-dnsseed=0", "-server=1", "-printtoconsole=0"]
        command += ["-rest=1", "-reindex", *options]
        self.process = subprocess.Popen(command, stdout=subprocess.DEVNULL)

    def call(self, method, *params):
        cookie = (self.datadir / "regtest" / ".cookie").read_bytes()
        headers = {"Authorization": "Basic " + base64.b64encode(cookie).decode()}
        body = json.dumps({"jsonrpc": "1.0", "id": 0, "method": method, "params": params})
        status, text = self.request("POST", "/", body, headers)
        reply = json.loads(text)
        if reply["error"] is not None:
            raise RuntimeError(f"{method}: {reply['error']}")
        return reply["result"]

    def rest(self, path):
        """The status and the bytes of a GET of the REST interface."""
        return self.request("GET", path)

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=120)
        try:
            connection.request(method, path, body, headers or {})
            response = connection.getresponse()
            return response.status, response.read()
        finally:
            connection.close()

    def wait_for_height(self, height):
        deadline = time.monotonic() + 120
        while True:
            if self.process.poll() is not None:
                raise RuntimeError(f"the node stopped: see {self.datadir}/regtest/debug.log")
            try:
                if self.call("getblockcount") == height:
                    return
            except (OSError, RuntimeError, ValueError):
                pass
            if time.monotonic() > deadline:
                raise RuntimeError(f"the node did not reach height {height}")
            time.sleep(0.2)

    def stop(self):
        if self.process.poll() is None:
            try:
                self.call("stop")
                self.process.wait(timeout=120)
            except (OSError, RuntimeError, subprocess.TimeoutExpired):
                self.process.kill()
                self.process.wait()


def fixture_blocks(fixture):
    """The bytes of each block of the fixture's files, unmasked, by hash."""
    files = json.loads((fixture / "files.json").read_text())
    key = bytes.fromhex(files["xor_key"]) if files.get("xor_key") else bytes(8)
    blocks = {}
    for number, block_file in enumerate(files["block_files"]):
        raw = (fixture / "blocks" / block_file["file"]).read_bytes()
        data = bytes(byte ^ key[i % 8] for i, byte in enumerate(raw))
        for place in block_file["blocks"]:
            blocks[place["hash"]] = data[place["offset"] : place["offset"] + place["size"]]
    return blocks


def spent_of(node, block_hash):
    status, body = node.rest(f"/rest/spenttxouts/{block_hash}.bin")
    if status != 200:
        raise RuntimeError(f"/rest/spenttxouts of {block_hash}: {status} {body[:100]!r}")
    return body.hex()


# An output that the chain never spends, of each fixture: of tx 1 of block
# 126, pay to public key hash, for Bitcoin Core; of tx 1 of block 111, a
# token on a key hash, for Bitcoin Cash Node (the READMEs of the fixtures)
UNSPENT = {"core": (126, 1, 286), "bchn": (111, 1, 2)}
# The id of a transaction that does not exist
NO_TX = "00" * 31 + "01"


def samples(node, program, chain, stale):
    """The answers of the node besides the blocks and their spent outputs."""
    height, position, index = UNSPENT[program]
    unspent = [chain[height]["transactions"][position]["txid"], index]
    if node.call("gettxout", *unspent) is None:
        raise RuntimeError(f"output {unspent} is spent")
    # The output of the coinbase of block 1, which block 121 spends
    spent = [chain[1]["transactions"][0]["txid"], 0]
    outpoints = [unspent, spent, [NO_TX, 0]]
    path = "/rest/getutxos/" + "/".join(f"{txid}-{n}" for txid, n in outpoints) + ".bin"
    status, unspent_answer = node.rest(path)
    if status != 200:
        raise RuntimeError(f"{path}: {status} {unspent_answer[:100]!r}")
    never = next(block for block in stale if not block["connected"])
    asked = {
        "height above the chain": f"/rest/blockhashbyheight/{len(chain)}.bin",
        "unknown block": f"/rest/block/{NO_TX}.bin",
        "spent outputs of a block never connected": f"/rest/spenttxouts/{never['hash']}.bin",
        "header of a block out of the chain": f"/rest/headers/1/{never['hash']}.bin",
        "transaction of the chain": f"/rest/tx/{spent[0]}.bin",
    }
    words = {}
    for case, case_path in asked.items():
        status, body = node.rest(case_path)
        words[case] = {"path": case_path, "status": status, "body": body.decode("utf-8", "replace")}
    status, body = node.rest("/rest/chaininfo.json")
    return {
        "chaininfo": json.loads(body),
        "getutxos": {"outpoints": outpoints, "answer": unspent_answer.hex()},
        "words": words,
    }


def record(bitcoind, program, fixture, workdir, port):
    chain = json.loads((fixture / "chain.json").read_text())
    stale = json.loads((fixture / "stale.json").read_text())
    blocks = fixture_blocks(fixture)
    datadir = workdir / "node"
    shutil.copytree(fixture / "blocks", datadir / "regtest" / "blocks")
    node = Node(bitcoind, datadir, port, PROGRAM_OPTIONS[program])
    try:
        node.wait_for_height(chain[-1]["height"])
        version = node.call("getnetworkinfo")["subversion"]
        recorded, stale_recorded = [], []
        for block in chain:
            status, body = node.rest(f"/rest/blockhashbyheight/{block['height']}.hex")
            if status != 200 or body.decode().strip() != block["hash"]:
                raise RuntimeError(f"height {block['height']}: the node serves {body[:80]!r}")
            status, body = node.rest(f"/rest/block/{block['hash']}.bin")
            if status != 200 or body != blocks[block["hash"]]:
                raise RuntimeError(f"height {block['height']}: the block is not the fixture's")
            recorded.append(spent_of(node, block["hash"]))
        # Each stale block that the fixture's node connected: connected here
        # too, by making the block of the main chain at its height invalid
        for block in stale:
            if not block["connected"]:
                continue
            main = chain[block["height"]]["hash"]
            node.call("invalidateblock", main)
            if node.call("getblockhash", block["height"]) != block["hash"]:
                raise RuntimeError(f"stale block {block['hash']} was not connected")
            stale_recorded.append({"hash": block["hash"], "spent": spent_of(node, block["hash"])})
            node.call("reconsiderblock", main)
            node.wait_for_height(chain[-1]["height"])
        if node.call("getbestblockhash") != chain[-1]["hash"]:
            raise RuntimeError("the node did not come back to the main chain")
        return {"node": version, "chain": recorded, "stale": stale_recorded, "samples": samples(node, program, chain, stale)}
    finally:
        node.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--program", choices=sorted(PROGRAM_OPTIONS), required=True)
    parser.add_argument("--bitcoind", required=True, help="the bitcoind of that program")
    parser.add_argument("--fixture", type=pathlib.Path, required=True, help="the folder of a fixture")
    parser.add_argument("--out", type=pathlib.Path, required=True, help="the JSON file to write")
    parser.add_argument("--port", type=int, default=None, help="the RPC port of the node (default: a free one)")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="haskoin-indexer-rest-") as workdir:
        result = record(args.bitcoind, args.program, args.fixture, pathlib.Path(workdir), args.port or free_port())
    args.out.write_text(json.dumps(result, indent=0) + "\n")
    print(f"{result['node']}: {len(result['chain'])} + {len(result['stale'])} stale blocks recorded in {args.out}")


if __name__ == "__main__":
    main()
