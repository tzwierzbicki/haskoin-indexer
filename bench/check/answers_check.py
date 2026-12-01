# A check of the answers of the indexer, which shares no code with the
# indexer. It reads the node's block files and parses the blocks
# itself. The index gives only where a block is: the file number, the
# offset and the size at bytes 80, 84 and 88 of its record of 180 bytes in
# INDEX/blocks.dat. Every fact is taken from the bytes of the block, which
# are checked against the hash of the header, the link to the parent and
# the merkle root.
#
#   python3 -I bench/check/answers_check.py ANSWERS BLOCKS INDEX [--network NAME] HEIGHT...
#
# ANSWERS is the binary of the benchmark `answers`, whose modes show-* print
# the answers as the JSON of haskoin-store. The node is one of mainnet, or
# of the network that --network names, such as btctest4. For each height:
# the block and every transaction of it against its bytes, 15 random inputs
# against the bytes of the output that they spend, and 15 random spenders
# against the bytes of the spender. Then 25 addresses paid in these blocks
# with 20 transactions at most, 15 of them with unspent outputs: their
# balance, history and unspent outputs against their transactions. Then the
# two coinbases of mainnet with a repeated id, and raw transactions.
import hashlib, json, random, struct, subprocess, sys

BENCH, BLOCKS, INDEX = sys.argv[1:4]
REST = sys.argv[4:]
NETWORK = "btc"
if REST[:1] == ["--network"]:
    NETWORK, REST = REST[1], REST[2:]
HEIGHTS = [int(h) for h in REST]
KEY = open(f"{BLOCKS}/xor.dat", "rb").read()
failures = []
counts = {}


def note(what, n=1):
    counts[what] = counts.get(what, 0) + n


def fail(message):
    failures.append(message)
    print("FAIL", message, flush=True)


def dsha(b):
    return hashlib.sha256(hashlib.sha256(b).digest()).digest()


def hexid(b):
    return b[::-1].hex()


def read_block(height):
    with open(f"{INDEX}/blocks.dat", "rb") as f:
        f.seek(180 * height)
        record = f.read(180)
    number, offset, size = struct.unpack_from("<III", record, 80)
    with open(f"{BLOCKS}/blk{number:05d}.dat", "rb") as f:
        f.seek(offset)
        masked = f.read(size)
    return bytes(b ^ KEY[(offset + i) % len(KEY)] for i, b in enumerate(masked)) if any(KEY) else masked


def varint(b, at):
    n = b[at]
    if n < 0xFD:
        return n, at + 1
    width = {0xFD: 2, 0xFE: 4, 0xFF: 8}[n]
    return int.from_bytes(b[at + 1 : at + 1 + width], "little"), at + 1 + width


def parse_tx(b, at):
    start = at
    version = struct.unpack_from("<I", b, at)[0]
    at += 4
    segwit = b[at] == 0 and b[at + 1] == 1
    if segwit:
        at += 2
    after_marker = at
    n, at = varint(b, at)
    inputs = []
    for _ in range(n):
        prev = b[at : at + 32]
        index = struct.unpack_from("<I", b, at + 32)[0]
        at += 36
        length, at = varint(b, at)
        script = b[at : at + length]
        at += length
        sequence = struct.unpack_from("<I", b, at)[0]
        at += 4
        inputs.append({"txid": hexid(prev), "output": index, "sigscript": script.hex(), "sequence": sequence, "witness": []})
    n, at = varint(b, at)
    outputs = []
    for _ in range(n):
        value = struct.unpack_from("<Q", b, at)[0]
        at += 8
        length, at = varint(b, at)
        outputs.append({"value": value, "pkscript": b[at : at + length].hex()})
        at += length
    witness_start = at
    if segwit:
        for i in range(len(inputs)):
            items, at = varint(b, at)
            for _ in range(items):
                length, at = varint(b, at)
                inputs[i]["witness"].append(b[at : at + length].hex())
                at += length
    locktime = struct.unpack_from("<I", b, at)[0]
    at += 4
    raw = b[start:at]
    stripped = b[start : start + 4] + b[after_marker:witness_start] + b[at - 4 : at] if segwit else raw
    return {
        "txid": hexid(dsha(stripped)),
        "version": version,
        "locktime": locktime,
        "inputs": inputs,
        "outputs": outputs,
        "size": len(raw),
        "weight": 3 * len(stripped) + len(raw),
        "raw": raw,
    }, at


def merkle(ids):
    level = [bytes.fromhex(i)[::-1] for i in ids]
    while len(level) > 1:
        if len(level) % 2:
            level.append(level[-1])
        level = [dsha(level[i] + level[i + 1]) for i in range(0, len(level), 2)]
    return hexid(level[0])


blocks_cache = {}


def block(height):
    if height not in blocks_cache:
        b = read_block(height)
        header = b[:80]
        n, at = varint(b, 80)
        txs = []
        for _ in range(n):
            tx, at = parse_tx(b, at)
            txs.append(tx)
        if at != len(b):
            fail(f"block {height}: {len(b) - at} bytes after the last transaction")
        version, prev, root, time, bits, nonce = struct.unpack("<I32s32sIII", header)
        parsed = {
            "hash": hexid(dsha(header)),
            "previous": hexid(prev),
            "merkle": hexid(root),
            "time": time,
            "version": version,
            "bits": bits,
            "nonce": nonce,
            "size": len(b),
            "txs": txs,
            "byid": {tx["txid"]: (i, tx) for i, tx in enumerate(txs)},
        }
        if merkle([tx["txid"] for tx in txs]) != parsed["merkle"]:
            fail(f"block {height}: the merkle root of its transactions is not the one of its header")
        if len(blocks_cache) > 200:
            blocks_cache.clear()
        blocks_cache[height] = parsed
    return blocks_cache[height]


def bench(*args):
    out = subprocess.run([BENCH, BLOCKS, INDEX, "--network", NETWORK, *args], capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line.startswith("{") or line.startswith("-- ")]


def sections(lines):
    """The JSON lines of each section, by the line that starts it."""
    parts, name = {}, "head"
    for line in lines:
        if line.startswith("-- "):
            name = line[3:]
            parts.setdefault(name, [])
        else:
            parts.setdefault(name, []).append(json.loads(line))
    return parts


def check_tx(answer, height, where):
    """A transaction of the answers against the bytes of its block."""
    position = answer["block"]["position"]
    if answer["block"]["height"] != height:
        fail(f"{where}: at height {answer['block']['height']}, not {height}")
        return
    raw = block(height)["txs"][position]
    if raw["txid"] != answer["txid"]:
        fail(f"{where}: transaction {position} of block {height} is {raw['txid']}, not {answer['txid']}")
        return
    for field in ["version", "locktime", "size", "weight"]:
        if raw[field] != answer[field]:
            fail(f"{where}: {field} {answer[field]}, the bytes say {raw[field]}")
    if answer["time"] != block(height)["time"] or answer["deleted"] or answer["rbf"]:
        fail(f"{where}: time, deleted or rbf")
    if len(raw["inputs"]) != len(answer["inputs"]) or len(raw["outputs"]) != len(answer["outputs"]):
        fail(f"{where}: counts of inputs or outputs")
        return
    for i, (r, a) in enumerate(zip(raw["inputs"], answer["inputs"])):
        if (r["txid"], r["output"], r["sigscript"], r["sequence"], r["witness"]) != (a["txid"], a["output"], a["sigscript"], a["sequence"], a["witness"]):
            fail(f"{where}: input {i}")
        if a["coinbase"] != (position == 0):
            fail(f"{where}: input {i} coinbase flag")
    for i, (r, a) in enumerate(zip(raw["outputs"], answer["outputs"])):
        if (r["value"], r["pkscript"]) != (a["value"], a["pkscript"]):
            fail(f"{where}: output {i}")
        if a["spent"] != (a["spender"] is not None):
            fail(f"{where}: output {i} spent flag")
    if position > 0:
        fee = sum(a["value"] for a in answer["inputs"]) - sum(o["value"] for o in answer["outputs"])
        if fee != answer["fee"]:
            fail(f"{where}: fee {answer['fee']}, inputs less outputs {fee}")
    elif answer["fee"] != 0:
        fail(f"{where}: a coinbase with a fee")
    note("transactions checked against their bytes")


def check_prevs(answers, sample, where):
    """The outputs that inputs spend, against the bytes of the transaction
    that made each one, which the answers place."""
    inputs = [(a, i) for a in answers if a["block"]["position"] > 0 for i in a["inputs"]]
    random.shuffle(inputs)
    inputs = inputs[:sample]
    if not inputs:
        return
    prevs = {}
    for start in range(0, len(inputs), 200):
        ids = sorted({i["txid"] for _, i in inputs[start : start + 200]})
        for t in sections(bench("show-txs", *ids)).get("head", []):
            prevs[t["txid"]] = t
    for a, i in inputs:
        prev = prevs.get(i["txid"])
        if prev is None:
            fail(f"{where}: no answer for the transaction {i['txid']} that {a['txid']} spends")
            continue
        found = block(prev["block"]["height"])["byid"].get(i["txid"])
        if found is None:
            fail(f"{where}: {i['txid']} is not in block {prev['block']['height']}")
            continue
        made = found[1]["outputs"][i["output"]]
        if (made["value"], made["pkscript"]) != (i["value"], i["pkscript"]):
            fail(f"{where}: input of {a['txid']} spends {i['txid']}:{i['output']} with another amount or script")
        spender = prev["outputs"][i["output"]]["spender"]
        if spender is None or spender["txid"] != a["txid"]:
            fail(f"{where}: {i['txid']}:{i['output']} does not name {a['txid']} as its spender")
        note("inputs checked against the bytes of the output they spend")


def check_spenders(answers, spenders, sample, where):
    """Each spender that the answers name, against the bytes of its block."""
    byid = {s["txid"]: s for s in spenders + answers}
    named = [(a, n, o["spender"]) for a in answers for n, o in enumerate(a["outputs"]) if o["spender"]]
    random.shuffle(named)
    for a, n, s in named[:sample]:
        spender = byid.get(s["txid"])
        if spender is None:
            fail(f"{where}: no answer for the spender {s['txid']}")
            continue
        found = block(spender["block"]["height"])["byid"].get(s["txid"])
        if found is None:
            fail(f"{where}: spender {s['txid']} is not in block {spender['block']['height']}")
            continue
        spending = found[1]["inputs"][s["input"]]
        if (spending["txid"], spending["output"]) != (a["txid"], n):
            fail(f"{where}: input {s['input']} of {s['txid']} does not spend {a['txid']}:{n}")
        if spender["block"]["height"] < a["block"]["height"]:
            fail(f"{where}: a spender before the output it spends")
        note("spenders checked against their bytes")


def check_block(height):
    parts = sections(bench("show-blocks", str(height)))
    data = parts["head"][0]
    answers = parts[f"block {height}"]
    raw = block(height)
    for field in ["hash", "previous", "merkle", "time", "version", "bits", "nonce", "size"]:
        if data[field] != raw[field]:
            fail(f"block {height}: {field} {data[field]}, the bytes say {raw[field]}")
    if height > 0 and block(height - 1)["hash"] != raw["previous"]:
        fail(f"block {height}: its parent is not the block at height {height - 1}")
    # The header and the count of transactions weigh 4 a byte
    weight = 4 * (raw["size"] - sum(len(t["raw"]) for t in raw["txs"])) + sum(t["weight"] for t in raw["txs"])
    if data.get("weight") != weight:
        fail(f"block {height}: weight {data.get('weight')}, the bytes say {weight}")
    if data["tx"] != [raw["txs"][0]["txid"]] or not data["mainchain"] or data["height"] != height:
        fail(f"block {height}: coinbase id, main chain or height")
    if data["outputs"] != sum(o["value"] for t in raw["txs"][1:] for o in t["outputs"]):
        fail(f"block {height}: outputs")
    if data["subsidy"] != (5000000000 >> (height // 210000) if height // 210000 < 64 else 0):
        fail(f"block {height}: subsidy")
    if data["fees"] != sum(a["fee"] for a in answers):
        fail(f"block {height}: fees {data['fees']}, the sum of the fees of its transactions {sum(a['fee'] for a in answers)}")
    if sum(o["value"] for o in raw["txs"][0]["outputs"]) > data["subsidy"] + data["fees"]:
        fail(f"block {height}: the coinbase claims more than the subsidy and the fees")
    if [a["txid"] for a in answers] != [t["txid"] for t in raw["txs"]]:
        fail(f"block {height}: the transactions of the answer are not those of the bytes")
    for a in answers:
        check_tx(a, height, f"block {height} tx {a['txid']}")
    check_prevs(answers, 15, f"block {height}")
    check_spenders(answers, parts.get("spenders", []), 15, f"block {height}")
    note("blocks checked")
    print(f"block {height}: {len(answers)} transactions", flush=True)
    return answers


def check_address(name):
    parts = sections(bench("show-address", name))
    balance = parts[f"address {name}"][0]
    refs, unspent, full = parts["txs"], parts["unspent"], parts["full"]
    for ref, tx in zip(refs, full):
        if ref["txid"] != tx["txid"] or ref["block"] != tx["block"]:
            fail(f"{name}: the history and the transactions differ")
    for tx in full:
        check_tx(tx, tx["block"]["height"], f"{name} tx {tx['txid']}")
    # The scripts of the address: those of the outputs that pay it
    scripts = {o["pkscript"] for t in full for o in t["outputs"] if o["address"] == name}
    paid = [(t, n, o) for t in full for n, o in enumerate(t["outputs"]) if o["pkscript"] in scripts]
    spent = [i for t in full for i in t["inputs"] if not i["coinbase"] and i["pkscript"] in scripts]
    # The amount of each input that spends from the address, from the
    # bytes of the output that it spends
    check_prevs([t for t in full if any(i in spent for i in t["inputs"])], 10**6, name)
    if any(not any(o["pkscript"] in scripts for o in t["outputs"]) and not any(i in spent for i in t["inputs"]) for t in full):
        fail(f"{name}: a transaction of its history neither pays it nor spends from it")
    received = sum(o["value"] for _, _, o in paid)
    confirmed = received - sum(i["value"] for i in spent)
    left = sorted((t["txid"], n, o["value"]) for t, n, o in paid if o["spender"] is None)
    given = sorted((u["txid"], u["index"], u["value"]) for u in unspent)
    expected = {"received": received, "confirmed": confirmed, "txs": len(full), "utxo": len(left), "unconfirmed": 0}
    if any(balance[k] != v for k, v in expected.items()):
        fail(f"{name}: balance {balance}, the transactions say {expected}")
    if given != left:
        fail(f"{name}: unspent outputs {given}, the transactions say {left}")
    order = [(u["block"]["height"], u["block"]["position"]) for u in unspent]
    if order != sorted(order, reverse=True):
        fail(f"{name}: unspent outputs not newest first")
    if [r["block"]["height"] for r in refs] != sorted((r["block"]["height"] for r in refs), reverse=True):
        fail(f"{name}: history not newest first")
    note("addresses checked")
    print(f"address {name}: {len(full)} transactions, {len(left)} unspent outputs", flush=True)


random.seed(5)
addresses = set()
for h in HEIGHTS:
    for a in check_block(h):
        if a["block"]["position"] > 0:
            addresses.update(o["address"] for o in a["outputs"][:1] if o["address"])

# Addresses of a few transactions with small histories: 15 with unspent
# outputs, and 10 others
holding, others = [], []
names = sorted(addresses)
for start in range(0, len(names), 500):
    if len(holding) >= 15 and len(others) >= 10:
        break
    for name, found in zip(names[start : start + 500], sections(bench("show-balance", *names[start : start + 500]))["head"]):
        if found["txs"] <= 20:
            (holding if found["utxo"] > 0 else others).append(name)
for name in holding[:15] + others[:10]:
    check_address(name)

# The two pairs of coinbases of mainnet with the same id: haskoin-store
# keeps the later
for txid, later in [] if NETWORK != "btc" else [("e3bf3d07d4b0375638d5f1db5255fe07ba2c4cb067cd81b84ee974b6585fb468", 91880), ("d5d27987d2a3dfc724e359870c6644b40e497bdc0589a033220fe15429d88599", 91842)]:
    got = sections(bench("show-txs", txid))["head"][0]["block"]["height"]
    if got != later:
        fail(f"{txid}: in block {got}, not in the later block {later}")
    note("repeated coinbase ids checked")

# Raw transactions: the bytes of the answer are those of the block
for h in HEIGHTS[:10]:
    txs = block(h)["txs"]
    sample = random.sample(txs, min(5, len(txs)))
    got = [line for line in subprocess.run([BENCH, BLOCKS, INDEX, "--network", NETWORK, "show-raw", *[t["txid"] for t in sample]], capture_output=True, text=True, check=True).stdout.splitlines() if all(c in "0123456789abcdef" for c in line) and line]
    if got != [t["raw"].hex() for t in sample]:
        fail(f"block {h}: raw transactions differ")
    note("raw transactions checked", len(sample))

print(json.dumps(counts, indent=1))
print(f"{len(failures)} failures")
