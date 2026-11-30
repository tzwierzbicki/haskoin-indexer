# The comparison of the routes of the indexer with those of a real
# haskoin-store, on a regtest chain made for it: the same request to both
# servers, and the same status, type and bytes from both.
#
#   python3 -I bench/check/store_compare.py WORK --indexer BIN
#       [--bitcoind DIR] [--image IMAGE] [--ports FIRST] [--reuse] [--keep]
#
# WORK is a new folder for everything that the run makes: the node, the
# database of haskoin-store, the index, the logs and differences.txt.
# BIN is the program of the indexer. bitcoind and bitcoin-cli come from
# DIR, or from the PATH. haskoin-store
# and Valkey come from the image IMAGE (default
# localhost/hw-regtest-services, the image of the regtest of
# haskoin-wallet), which podman runs on the network of the machine.
#
# The run:
#
# 1. starts a regtest node of its own in WORK/node, on the ports FIRST
#    (RPC) and FIRST + 1 (peers), FIRST is 39201 by default, and Valkey
#    on FIRST + 2 and haskoin-store on FIRST + 3, a peer of the node;
# 2. makes a chain with every case that a wallet meets (`make_chain`).
#    After its first 123 blocks, it starts the indexer on FIRST + 4,
#    which builds its index of blocks 0 to 23 and keeps the 100 others
#    in its tip layer, then follows the node's files as the chain grows:
#    its tip layer passes 244 blocks, and the indexer folds 144 of them
#    into its files during the run. The reorganisation at the end of the
#    chain is one that both servers see;
# 3. waits until both servers have the best block of the node, and
#    checks in the log of the indexer that it folded;
# 4. asks both servers the same requests (`requests`), counts each
#    difference whose cause architecture.md lists (`known`), and writes
#    each other one to WORK/differences.txt, by kind;
# 5. stops all it started, also on an error, unless --keep.
#
# With --reuse, a WORK that a run with --keep left is used again: the
# chain is not made again, and the servers that still run are asked.
#
# Every server listens on 127.0.0.1 only.
import base64, http.client, json, os, random, shutil, subprocess, sys, time, urllib.parse
from collections import Counter, defaultdict

args = sys.argv[1:]
if not args or args[0].startswith("-"):
    sys.exit(__doc__ or "usage: store_compare.py WORK --indexer BIN [...]")
WORK = os.path.abspath(args[0])


def option(name, default=None):
    return args[args.index(name) + 1] if name in args else default


INDEXER = option("--indexer")
BITCOIN = option("--bitcoind")
IMAGE = option("--image", "localhost/hw-regtest-services")
FIRST = int(option("--ports", "39201"))
RPC, P2P, VALKEY, STORE, INDEX = FIRST, FIRST + 1, FIRST + 2, FIRST + 3, FIRST + 4
REUSE, KEEP = "--reuse" in args, "--keep" in args
if not INDEXER:
    sys.exit("give --indexer BIN")
NODE = f"{WORK}/node"
CONTAINERS = [f"compare-valkey-{FIRST}", f"compare-store-{FIRST}"]
started = []


def tool(name):
    return os.path.join(BITCOIN, name) if BITCOIN else shutil.which(name) or sys.exit(f"no {name} on the PATH")


# ---------------------------------------------------------------- the node


def rpc(method, *params, wallet=None, named=None):
    cookie = open(f"{NODE}/regtest/.cookie").read().strip()
    connection = http.client.HTTPConnection("127.0.0.1", RPC, timeout=600)
    body = json.dumps({"jsonrpc": "2.0", "id": 0, "method": method, "params": named if named is not None else list(params)})
    headers = {"Authorization": "Basic " + base64.b64encode(cookie.encode()).decode(), "Content-Type": "application/json"}
    connection.request("POST", f"/wallet/{wallet}" if wallet else "/", body, headers)
    answer = json.loads(connection.getresponse().read())
    connection.close()
    if answer.get("error"):
        raise RuntimeError(f"{method}: {answer['error']}")
    return answer["result"]


def start_node():
    os.makedirs(NODE, exist_ok=True)
    command = [tool("bitcoind"), "-regtest", f"-datadir={NODE}", f"-rpcport={RPC}", f"-port={P2P}", "-bind=127.0.0.1",
               "-rpcbind=127.0.0.1", "-rpcallowip=127.0.0.1", "-listenonion=0", "-dnsseed=0", "-fixedseeds=0", "-connect=0",
               "-whitelist=download,noban,mempool,relay@127.0.0.1", "-txindex=1", "-fallbackfee=0.0002", "-server=1", "-daemon=0",
               "-printtoconsole=0", "-maxtxfee=10"]
    started.append(("node", subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=open(f"{WORK}/node.err", "w"))))
    for _ in range(300):
        try:
            return rpc("getblockcount")
        except Exception:
            time.sleep(0.1)
    sys.exit("the node did not start")


class Chain:
    """Makes blocks one at a time, each 10 minutes after the last: the node's
    clock is set, so that the times of the blocks are far apart and the
    search of a block by its time has blocks to choose from."""

    def __init__(self, blocks):
        self.time = int(time.time()) - 600 * (blocks + 20)
        self.mined = 0
        # before the wallets, which skip the blocks older than themselves
        rpc("setmocktime", self.time)

    def mine(self, count=1, address=None, descriptor=None, back=0):
        hashes = []
        for _ in range(count):
            self.time += 600
            rpc("setmocktime", self.time - back)
            if descriptor:
                hashes += rpc("generatetodescriptor", 1, descriptor)
            else:
                hashes += rpc("generatetoaddress", 1, address or self.miner)
        self.mined += count
        return hashes


def coins(satoshis):
    """An amount for the RPC of the node, which takes 8 decimals at most."""
    return f"{satoshis / 1e8:.8f}"


def descriptor(text):
    return text + "#" + rpc("getdescriptorinfo", text)["checksum"]


def make_chain():
    """A chain with every case of the routes: addresses of each type, paid
    and spent; coinbases to an address, to a public key, to a bare multisig
    and to OP_RETURN alone; a transaction of 300 outputs and one of 300
    inputs; an address of more than 1,000 transactions; a spend in the
    block of its output; OP_RETURN in a transaction; multisig addresses;
    times that go back; and a reorganisation that replaces a transaction."""
    chain = Chain(420)
    rpc("createwallet", "miner")
    rpc("createwallet", "users")
    types = ["legacy", "p2sh-segwit", "bech32", "bech32m"]
    chain.miner = rpc("getnewaddress", "", "bech32", wallet="miner")
    coinbase_to = [rpc("getnewaddress", "", t, wallet="miner") for t in types]
    for i in range(120):
        chain.mine(1, coinbase_to[i % 4])
    keys = [rpc("getaddressinfo", rpc("getnewaddress", "", "legacy", wallet="miner"), wallet="miner")["pubkey"] for _ in range(3)]
    chain.mine(1, descriptor=descriptor(f"pk({keys[0]})"))
    chain.mine(1, descriptor=descriptor(f"multi(1,{keys[1]},{keys[2]})"))
    chain.mine(1, descriptor=descriptor("raw(6a0568656c6c6f)"))
    # The indexer settles blocks 0 to 23, and follows from there: blocks
    # 121 to 123 reach its files at its fold
    start_indexer()
    chain.mine(100)
    # Addresses of each type, paid in several blocks
    users = [rpc("getnewaddress", "", t, wallet="users") for t in types for _ in range(25)]
    for round in range(4):
        rpc("sendmany", "", {a: coins((round + 1) * 10**8 + i * 10**5) for i, a in enumerate(users[round::4])}, wallet="miner")
        chain.mine(1)
    # Multisig addresses: P2SH, P2SH-P2WSH and P2WSH
    for kind in ["legacy", "p2sh-segwit", "bech32"]:
        multisig = rpc("createmultisig", 2, keys, kind)["address"]
        rpc("sendtoaddress", multisig, coins(5 * 10**7), wallet="miner")
    # Spends between the users, of several inputs each
    for i in range(40):
        rpc("sendtoaddress", users[(7 * i) % len(users)], coins(15 * 10**7 + i * 10**6), wallet="users")
        if i % 10 == 9:
            chain.mine(1)
    # A transaction of 300 outputs, and the other outputs of an address in
    # it, which then has outputs 1 and 256 of one transaction
    many = [rpc("getnewaddress", "", types[i % 4], wallet="users") for i in range(300)]
    rpc("sendmany", "", {a: coins(10**6) for a in many}, wallet="miner")
    chain.mine(1)
    # An address with a long history: 1,100 payments, 25 to a block
    busy = rpc("getnewaddress", "", "legacy", wallet="users")
    for i in range(1100):
        rpc("sendtoaddress", busy, coins(10**5 + i), wallet="miner")
        if i % 25 == 24:
            chain.mine(1)
    chain.mine(1)
    # Spends of the busy address, and a transaction of 300 inputs
    for i in range(30):
        rpc("sendtoaddress", users[i], coins(10**6), wallet="users")
    chain.mine(1)
    spendable = rpc("listunspent", 1, 9999999, [busy], wallet="users")[:300]
    rpc("sendall", wallet="users", named={"recipients": [users[0]], "options": {"inputs": [{"txid": c["txid"], "vout": c["vout"]} for c in spendable]}})
    chain.mine(1)
    # A spend in the block of its output, and OP_RETURN in a transaction
    first = rpc("sendtoaddress", users[5], coins(2 * 10**8), wallet="users")
    vout = next(o["n"] for o in rpc("getrawtransaction", first, True)["vout"] if o["scriptPubKey"].get("address") == users[5])
    raw = rpc("createrawtransaction", [{"txid": first, "vout": vout}], [{users[6]: coins(2 * 10**8 - 10**4)}], wallet="users")
    rpc("sendrawtransaction", rpc("signrawtransactionwithwallet", raw, wallet="users")["hex"])
    raw = rpc("createrawtransaction", [], [{"data": "6f6e65"}, {users[7]: coins(25 * 10**6)}], wallet="users")
    funded = rpc("fundrawtransaction", raw, wallet="users")["hex"]
    rpc("sendrawtransaction", rpc("signrawtransactionwithwallet", funded, wallet="users")["hex"])
    chain.mine(1)
    # Times that go back: a block before the one before it
    chain.mine(3, back=1700)
    # A reorganisation that replaces a transaction: haskoin-store saw the
    # stale block, and the transaction that it held is deleted
    replaced = rpc("sendtoaddress", users[9], coins(3 * 10**7), wallet="users")
    stale = chain.mine(1)[0]
    wait_for_best(STORE, stale)
    wait_for_best(INDEX, stale)
    rpc("invalidateblock", stale)
    rpc("bumpfee", replaced, wallet="users")
    chain.mine(3)
    print(f"chain: {rpc('getblockcount') + 1} blocks; stale block {stale}; replaced transaction {replaced}", flush=True)


# ---------------------------------------------------------------- haskoin-store


def podman(*command, **options):
    return subprocess.run(["podman", *command], check=True, capture_output=True, text=True, **options).stdout


def start_store():
    os.makedirs(f"{WORK}/store", exist_ok=True)
    os.makedirs(f"{WORK}/valkey", exist_ok=True)
    for name in CONTAINERS:
        subprocess.run(["podman", "rm", "-f", name], capture_output=True)
    podman("run", "-d", "--rm", "--name", CONTAINERS[0], "--network=host", "-v", f"{WORK}/valkey:/data:Z", "--entrypoint", "valkey-server",
           IMAGE, "--bind", "127.0.0.1", "--port", str(VALKEY), "--save", "", "--appendonly", "no", "--dir", "/data")
    podman("run", "-d", "--rm", "--name", CONTAINERS[1], "--network=host", "-v", f"{WORK}/store:/data:Z", "--entrypoint", "haskoin-store",
           IMAGE, "--net", "btcreg", "--dir", "/data", "--host", "127.0.0.1", "--port", str(STORE), "--peer", f"127.0.0.1:{P2P}",
           "--peer-permission", "noban", "--peer-permission", "mempool", "--peer-permission", "relay",
           "--redis-url", f"redis://127.0.0.1:{VALKEY}", "--block-timeout", "3153600000", "--tx-timeout", "3153600000",
           "+RTS", "-N2", "-A8m", "-RTS")
    started.append(("store", None))


def best_hash(port):
    try:
        status, _, body = ask(port, "GET", "/block/best?notx=true")
        return json.loads(body)["hash"] if status == 200 else None
    except Exception:
        return None


def wait_for_best(port, block):
    """Waits until the server on a port has a block as its best block: the
    indexer looks at the node's files every 5 seconds."""
    for _ in range(1200):
        if best_hash(port) == block:
            return
        time.sleep(0.25)
    sys.exit(f"the server on port {port} did not reach block {block}")


# ---------------------------------------------------------------- the indexer


def start_indexer():
    """Starts the indexer, which builds its index on its first start, and
    waits until it serves."""
    log = open(f"{WORK}/indexer.out", "a")
    indexer = subprocess.Popen([INDEXER, "--net", "btcreg", "--node", NODE, "--dir", f"{WORK}/index", "--port", str(INDEX)],
                               stdout=log, stderr=open(f"{WORK}/indexer.err", "a"))
    started.append(("indexer", indexer))
    open(f"{WORK}/indexer.pid", "w").write(str(indexer.pid))
    for _ in range(600):
        if best_hash(INDEX):
            return
        time.sleep(0.1)
    sys.exit("the indexer did not start")


def folds():
    """The lines of the log of the indexer that say what it followed."""
    with open(f"{WORK}/indexer.err") as log:
        return [line.rstrip("\n") for line in log if "settled" in line or "left the chain" in line]


# ---------------------------------------------------------------- the requests

connections = {}


def ask(port, method, target, body=None, headers=None):
    """Status, type and body of a request, on one connection to each server."""
    for attempt in range(2):
        connection = connections.get(port) or http.client.HTTPConnection("127.0.0.1", port, timeout=300)
        connections[port] = connection
        try:
            connection.request(method, target, body, headers or {})
            response = connection.getresponse()
            data = response.read()
            return response.status, response.getheader("Content-Type"), data
        except (http.client.HTTPException, ConnectionError):
            connection.close()
            connections.pop(port, None)
            if attempt:
                raise


def chain_facts():
    """The blocks, the transactions and the addresses of the main chain, and
    the facts of the stale block, as the node gives them."""
    top = rpc("getblockcount")
    blocks = [rpc("getblock", rpc("getblockhash", h), 2) for h in range(top + 1)]
    addresses = defaultdict(list)
    for block in blocks:
        for tx in block["tx"]:
            for output in tx["vout"]:
                if "address" in output["scriptPubKey"]:
                    addresses[output["scriptPubKey"]["address"]].append(tx["txid"])
    tips = [t for t in rpc("getchaintips") if t["status"] != "active"]
    stale = [rpc("getblock", t["hash"], 2) for t in tips]
    return blocks, dict(addresses), stale


def requests(blocks, addresses, stale):
    """Every request of the comparison, as (kind, method, target, body, headers)."""
    top = len(blocks) - 1
    txids = [tx["txid"] for block in blocks for tx in block["tx"]]
    hashes = [block["hash"] for block in blocks]
    names = sorted(addresses)
    unpaid = rpc("getnewaddress", "", "bech32", wallet="users")
    unknown = "ab" * 32
    mainnet = "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2"
    form = {"Content-Type": "application/x-www-form-urlencoded"}
    out = []

    def get(kind, target):
        out.append((kind, "GET", target, None, None))

    # Blocks
    for notx in ["", "?notx=true", "?notx=false", "?notx=yes", "?notx=", "?notx=TRUE", "?foo=1", "?notx=true&notx=false", "?notx"]:
        get("best", "/block/best" + notx)
        get("latest", "/block/latest" + notx)
    for i in range(0, top + 1, 25):
        heights = ",".join(str(h) for h in range(i, min(i + 25, top + 1)))
        get("heights", f"/block/heights?heights={heights}&notx=true")
        get("heights", f"/block/heights?heights={heights}")
    for query in ["", "?heights=", "?heights=a", "?heights=1,,2", "?heights=-1", "?heights=1%2C2", f"?heights=3,1,3,{top + 5}",
                  "?heights=4294967296", "?heights=0&notx=yes", "?heights=1&foo=2", "?heights=+1", "?heights=01", "?heights=1&heights=2"]:
        get("heights errors", "/block/heights" + query)
    for h in hashes:
        get("block transactions", f"/transactions/block/{h}")
    for target in [f"/transactions/block/{unknown}", "/transactions/block/zz", "/transactions/block/", f"/transactions/block/{hashes[1]}?notx=true",
                   f"/transactions/block/{hashes[1].upper()}"] + [f"/transactions/block/{b['hash']}" for b in stale]:
        get("block transactions errors", target)
    # Transactions
    for i in range(0, len(txids), 100):
        batch = ",".join(txids[i:i + 100])
        get("transactions", f"/transactions?txids={batch}")
        get("raw transactions", f"/transactions/raw?txids={batch}")
    staleTxs = [tx["txid"] for block in stale for tx in block["tx"]]
    for query in ["", "?txids=", "?txids=zz", f"?txids={unknown}", f"?txids={txids[5]},{txids[5]},{unknown},{txids[3]}",
                  f"?txids={txids[5]}&limit=1", f"?txids={txids[5].upper()}"] + [f"?txids={t}" for t in staleTxs]:
        get("transactions errors", "/transactions" + query)
        get("raw transactions errors", "/transactions/raw" + query)
    # Balances
    for i in range(0, len(names), 100):
        get("balances", "/address/balances?addresses=" + ",".join(names[i:i + 100]))
    for query in ["", "?addresses=", "?addresses=zz", f"?addresses={mainnet}", f"?addresses={names[0]},{names[0]},{unpaid}",
                  f"?addresses={names[0]}&limit=1", f"?addresses={names[0].upper()}"]:
        get("balances errors", "/address/balances" + query)
    # Lists of each address, with a few limits
    for name in names:
        for query in ["", "?limit=0", "?limit=1&offset=1", "?limit=3&offset=2"]:
            get("address transactions", f"/address/{name}/transactions{query}")
            get("unspent", f"/address/unspent?addresses={name}{'&' + query[1:] if query else ''}")
    for i in range(0, len(names), 50):
        get("unspent of several", "/address/unspent?limit=0&addresses=" + ",".join(names[i:i + 50]))
        get("unspent of several", "/address/unspent?limit=7&offset=3&addresses=" + ",".join(reversed(names[i:i + 50])))
    # The grid of limits, offsets and starts, on the busiest addresses
    busiest = sorted(names, key=lambda a: -len(addresses[a]))[:4] + random.Random(7).sample(names, 4)
    times = [blocks[h]["time"] for h in [0, 1, top // 2, top - 2, top]]
    starts = [None, "0", "1", str(top // 2), str(top), str(top + 5), "1230768000", "1230768001", "99999999999"] \
             + [str(t) for t in times] + [str(t + 1) for t in times] + [str(t - 1) for t in times] \
             + [hashes[top // 2], unknown] + ([b["hash"] for b in stale]) + staleTxs
    for name in busiest:
        own = addresses[name]
        cases = starts + [own[0], own[len(own) // 2], own[-1], txids[len(txids) // 3]]
        for limit in [None, "0", "1", "2", "50", "101", "1000", "4294967296", "200001"]:
            for offset in [None, "0", "1", "7", "100", "999", "50000", "50001", "4294967296"]:
                for start in cases:
                    params = [f"{k}={v}" for k, v in [("limit", limit), ("offset", offset), ("height", start)] if v is not None]
                    query = "&".join(params)
                    get("address transactions grid", f"/address/{name}/transactions" + ("?" + query if query else ""))
                    get("unspent grid", f"/address/unspent?addresses={name}" + ("&" + query if query else ""))
    for query in ["?limit=-1", "?limit=abc", "?offset=-1", "?offset=x", "?height=abc", "?height=-5", "?limit=", "?offset=", "?height=",
                  "?limit=1&foo=1", "?limit=1.5", "?height=" + unknown[:63]]:
        get("list errors", f"/address/{names[0]}/transactions{query}")
        get("list errors", f"/address/unspent?addresses={names[0]}&{query[1:]}")
    for target in ["/address/zz/transactions", f"/address/{mainnet}/transactions", f"/address/{unpaid}/transactions",
                   f"/address/{names[0]},{names[1]}/transactions", "/address/unspent", f"/address/unspent?addresses={unpaid}",
                   "/nowhere", "/", "/block", "/block/best/", "//block//best", "/address/balances/"]:
        get("other", target)
    # The same under POST, with a form, and under HEAD and other methods
    for target, body in [("/address/balances", "addresses=" + ",".join(names[:30])), ("/block/heights", "heights=1,2,3&notx=true"),
                         ("/transactions/raw", "txids=" + ",".join(txids[:20])), ("/address/unspent", f"addresses={names[0]}&limit=2"),
                         ("/address/balances", f"addresses={names[0]}%2C{names[1]}"), ("/address/balances?addresses=" + names[2], f"addresses={names[0]}")]:
        out.append(("forms", "POST", target, body, form))
        out.append(("forms", "POST", target, body, {"Content-Type": "application/x-www-form-urlencoded; charset=utf-8"}))
    out.append(("forms", "POST", "/transactions", "txids=" + txids[0], form))
    out.append(("forms", "POST", "/block/best", "", form))
    for target in ["/block/best", "/address/balances?addresses=" + names[0], "/nowhere"]:
        out.append(("methods", "HEAD", target, None, None))
        out.append(("methods", "PUT", target, None, None))
    # A transaction to publish: one in a block, and bodies that are not one
    in_block = rpc("getrawtransaction", txids[-1])
    for body in [in_block, in_block + "\n", " ".join(in_block[i:i + 64] for i in range(0, len(in_block), 64)), in_block + "00", "zz", "", in_block[:-2]]:
        out.append(("publish", "POST", "/transactions", body, {"Content-Type": "text/plain"}))
    out.append(("publish", "POST", "/transactions?foo=1", in_block, {"Content-Type": "text/plain"}))
    return out


def known(method, target, stale, store):
    """The cause of a difference that architecture.md lists (decision 4),
    or None for a new one."""
    params = urllib.parse.parse_qsl(urllib.parse.urlsplit(target).query)
    if any(name in ("offset", "heights") and value.isdecimal() and int(value) >= 2 ** 32 for name, value in params):
        return "a number of 2^32 or more, which haskoin-store cuts to 32 bits"
    if any(b["hash"] in target for b in stale) or b'"mainchain":false' in store[2]:
        return "a block of another branch, which the indexer does not know"
    if method == "GET" and target == "/":
        return "the page of the reference of haskoin-store, which the indexer does not serve"
    return None


def compare(asked, stale):
    differences = defaultdict(list)
    counts = Counter()
    causes = Counter()
    for kind, method, target, body, headers in asked:
        counts[kind] += 1
        store = ask(STORE, method, target, body and body.encode(), headers)
        index = ask(INDEX, method, target, body and body.encode(), headers)
        if store != index:
            cause = known(method, target, stale, store)
            causes[cause or "new"] += 1
            if cause is None:
                differences[kind].append((method, target, body, store, index))
    with open(f"{WORK}/differences.txt", "w") as out:
        for kind, found in differences.items():
            out.write(f"## {kind}: {len(found)} of {counts[kind]}\n\n")
            for method, target, body, store, index in found:
                out.write(f"{method} {target}" + (f"\n  body: {body[:200]}" if body else "") + "\n")
                out.write(f"  haskoin-store: {store[0]} {store[1]} {store[2][:600]!r}\n")
                out.write(f"  indexer:       {index[0]} {index[1]} {index[2][:600]!r}\n\n")
    print(f"{sum(counts.values())} requests, {sum(causes.values())} differences, {causes['new']} of them new", flush=True)
    for kind in counts:
        print(f"  {kind}: {counts[kind]} requests, {len(differences.get(kind, []))} new differences", flush=True)
    for cause, count in causes.items():
        if cause != "new":
            print(f"  known: {count} differences from {cause}", flush=True)


def stop():
    for name, process in reversed(started):
        if name == "store":
            for container in CONTAINERS:
                subprocess.run(["podman", "stop", "-t", "10", container], capture_output=True)
        elif name == "node":
            try:
                rpc("stop")
            except Exception:
                process.terminate()
            process.wait(60)
        else:
            process.terminate()
            process.wait(30)


def main():
    fresh = not (REUSE and os.path.exists(f"{NODE}/regtest"))
    if fresh and os.path.exists(WORK) and os.listdir(WORK):
        sys.exit(f"{WORK} is not empty: give a new folder, or --reuse")
    os.makedirs(WORK, exist_ok=True)
    try:
        try:
            rpc("getblockcount")
        except Exception:
            start_node()
        if not best_hash(STORE):
            start_store()
        if fresh:
            make_chain()
        if not best_hash(INDEX):
            start_indexer()
        best = rpc("getbestblockhash")
        wait_for_best(STORE, best)
        wait_for_best(INDEX, best)
        for line in folds():
            print(f"indexer: {line}", flush=True)
        if not any("settled" in line for line in folds()):
            sys.exit("the indexer did not fold: the comparison would ask its tip layer only")
        blocks, addresses, stale = chain_facts()
        compare(requests(blocks, addresses, stale), stale)
    finally:
        if not KEEP:
            stop()


main()
