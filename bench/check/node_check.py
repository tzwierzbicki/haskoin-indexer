# A check of the answers of a running indexer against the RPC of its node,
# which shares no code with the indexer. answers_check.py checks the
# answers of the settled files against the bytes of the blocks; this check
# asks the program itself, through its routes, so it covers the blocks of
# the tip layer and the mempool joined into the answers too.
#
#   python3 -I bench/check/node_check.py URL [--chain NAME] HEIGHT...
#
# URL is the address of the indexer, such as http://127.0.0.1:3000, and
# NAME the chain of the node for bitcoin-cli (-chain=NAME): main, the
# default, testnet4 or regtest. bitcoin-cli finds the RPC and its cookie
# by itself.
#
# For each height: the block (/block/heights) against getblock, and each
# of its transactions (/transactions/block/HASH) against getblock HASH 3,
# which gives the amount and script of each output spent from the node's
# undo data. Then 40 addresses that these blocks pay: their unspent
# outputs (/address/unspent) and their confirmed balance
# (/address/balances) against scantxoutset at the node's best block. The
# set of the node does not see the mempool: an output that the mempool
# spends is in that set, but neither in the answer nor in the confirmed
# balance, which haskoin-store lowers by what the mempool spends; an
# output that the mempool pays is in neither, as unconfirmed.
#
# Exits with 1 when a check fails.
import json, random, subprocess, sys, urllib.request

URL = sys.argv[1]
REST = sys.argv[2:]
CHAIN = "main"
if REST[:1] == ["--chain"]:
    CHAIN, REST = REST[1], REST[2:]
HEIGHTS = [int(h) for h in REST]
failures = []
counts = {}


def note(what, n=1):
    counts[what] = counts.get(what, 0) + n


def fail(message):
    failures.append(message)
    print("FAIL", message, flush=True)


def node(*args):
    out = subprocess.run(["bitcoin-cli", f"-chain={CHAIN}", *args], capture_output=True, text=True, check=True).stdout
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        return out.strip()


def ask(path):
    with urllib.request.urlopen(URL + path, timeout=120) as r:
        return json.loads(r.read())


def sats(btc):
    return round(btc * 100_000_000)


def check_block(height, paid):
    """A block and its transactions against getblock 3; adds the addresses
    that the block pays to paid."""
    h = node("getblockhash", str(height))
    full = node("getblock", h, "3")
    ours = ask(f"/block/heights?heights={height}&notx=true")[0]
    theirs = {"hash": full["hash"], "previous": full.get("previousblockhash", "0" * 64), "merkle": full["merkleroot"], "time": full["time"],
              "nonce": full["nonce"], "size": full["size"], "weight": full["weight"], "bits": int(full["bits"], 16), "tx": [full["tx"][0]["txid"]]}
    for field, value in theirs.items():
        if ours.get(field) != value:
            fail(f"block {height}: {field} {ours.get(field)}, the node {value}")
    txs = ask(f"/transactions/block/{h}")
    if [t["txid"] for t in txs] != [t["txid"] for t in full["tx"]]:
        fail(f"block {height}: the transactions are not those of the node")
        return
    for position, (a, n) in enumerate(zip(txs, full["tx"])):
        where = f"block {height} tx {n['txid']}"
        if (a["size"], a["weight"], a["version"], a["locktime"]) != (n["size"], n["weight"], n["version"], n["locktime"]):
            fail(f"{where}: size, weight, version or locktime")
        if a["block"] != {"height": height, "position": position}:
            fail(f"{where}: block {a['block']}")
        if len(a["inputs"]) != len(n["vin"]) or len(a["outputs"]) != len(n["vout"]):
            fail(f"{where}: counts of inputs or outputs")
            continue
        if position > 0 and a["fee"] != sats(n["fee"]):
            fail(f"{where}: fee {a['fee']}, the node {n['fee']}")
        for i, (ai, ni) in enumerate(zip(a["inputs"], n["vin"])):
            if "coinbase" in ni:
                continue
            prev = ni["prevout"]["scriptPubKey"]
            if (ai["txid"], ai["output"], ai["value"], ai["pkscript"], ai.get("address")) != (ni["txid"], ni["vout"], sats(ni["prevout"]["value"]), prev["hex"], prev.get("address")):
                fail(f"{where}: input {i}")
            note("inputs against the undo data of the node")
        for i, (ao, no) in enumerate(zip(a["outputs"], n["vout"])):
            if (ao["value"], ao["pkscript"], ao.get("address")) != (sats(no["value"]), no["scriptPubKey"]["hex"], no["scriptPubKey"].get("address")):
                fail(f"{where}: output {i}")
            if ao.get("address"):
                paid.add(ao["address"])
        note("transactions against getblock 3")
    note("blocks against getblock")
    print(f"block {height}: {len(txs)} transactions", flush=True)


def check_addresses(names):
    """The unspent outputs and confirmed balances of addresses against the
    set of unspent outputs of the node."""
    scan = node("scantxoutset", "start", json.dumps([f"addr({a})" for a in names]))
    if node("getblockcount") != scan["height"]:
        print("The node's best block changed during the scan: the addresses are not checked.")
        return
    # The node names an output by a descriptor of its own, such as
    # rawtr(KEY): its script says which address it pays
    address_of = {node("validateaddress", a)["scriptPubKey"]: a for a in names}
    held = {}
    for u in scan["unspents"]:
        held.setdefault(address_of[u["scriptPubKey"]], set()).add((u["txid"], u["vout"], sats(u["amount"])))
    balances = {b["address"]: b for b in ask("/address/balances?addresses=" + ",".join(names))}
    for name in names:
        theirs = held.get(name, set())
        ours = {(u["txid"], u["index"], u["value"]) for u in ask(f"/address/unspent?addresses={name}&limit=0") if "height" in u["block"]}
        spent_in_mempool = {o for o in theirs - ours if node("gettxout", o[0], str(o[1]), "true") == ""}
        if ours != theirs - spent_in_mempool:
            fail(f"{name}: confirmed unspent outputs {sorted(ours)}, the node {sorted(theirs)}")
        confirmed = sum(v for _, _, v in theirs - spent_in_mempool)
        if balances[name]["confirmed"] != confirmed:
            fail(f"{name}: confirmed balance {balances[name]['confirmed']}, the node {confirmed}")
        note("addresses against scantxoutset")
    print(f"addresses at the node's block {scan['height']}")


paid = set()
for height in HEIGHTS:
    check_block(height, paid)
random.seed(11)
if paid:
    check_addresses(random.sample(sorted(paid), min(40, len(paid))))
print(json.dumps(counts, indent=1))
print(f"{len(failures)} failures")
sys.exit(1 if failures else 0)
