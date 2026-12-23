# The time of each route of the indexer against the same route of a real
# haskoin-store, or of any servers of hw's routes against each other: the
# same requests to each server, one at a time, with the median and the
# 95th percentile of each server, the size and the status of the answers,
# and whether all gave the same bytes.
#
#   python3 -I bench/check/store_timing.py OUT --server NAME URL
#       [--server NAME URL...] --rpc URL [--cookie FILE] [--inputs FILE]
#       [--inputs-from NAME] [--address ADDRESS...] [--repeat N]
#       [--clients N] [--publish WALLET] [--pid NAME=PID[,PID...]...]
#       [--max-load LOAD] [--only WORD...] [--label TEXT]
#       [--encoding gzip|zstd] [--gzip] [--source ADDRESS] [--cold DIR...]
#       [--depth N] [--list]
#
# OUT is a folder for the results. Each --server names a server and its
# URL, such as --server store http://127.0.0.1:3000; all follow the same
# node. The first is the reference: the time of each other server is
# given as a ratio to its time, and its bytes are compared with the
# reference's. --store URL and --indexer URL are short forms of --server
# store URL and --server indexer URL, which then come first, in that
# order (the form of the first comparisons). The files name each server
# by its name. The inputs are asked of the server of --inputs-from: by
# default the one of --indexer, or else the first. --rpc is the RPC of
# the node, http://[USER:PASSWORD@]HOST:PORT; without a user, --cookie
# names its cookie file.
#
# Why this script: the trial store-compare (bench/trials) checks that both
# servers give the same bytes; this one measures how long each takes, on a
# chain with real data or on the chain of store-compare --keep. bench/http_load.py times the
# indexer alone, on the questions of a wallet.
#
# The inputs come from the node, and the balances of the server of
# --inputs-from, unless --inputs gives the file inputs.json of an earlier
# run, to ask the same again (in another setting of cores, say). The
# blocks and transactions are taken from the blocks N or more below the
# best block (--depth, 100 by default: those that the indexer holds in
# its files; 0 for the chain of store-compare, whose deeper blocks are
# empty):
#
# - blocks: the newest with the coinbase alone, the one with the most
#   transactions, and one in between, whose count of transactions is the
#   nearest to the square root of the most;
# - transactions: 100 at random among all, and the one with the most
#   inputs and outputs among those of 100 random blocks;
# - addresses: those of the outputs of these 100 blocks, which the
#   server of --inputs-from gives 1,000 transactions or fewer: one with
#   the fewest (1 on a real chain), the one nearest to 1,000, and 100 at
#   random; 100 more that were never used, made at random for the
#   network (Bech32 on Bitcoin, CashAddr on Bitcoin Cash:
#   addresses.never_used); and the busy addresses of --address, or else
#   the one with the most transactions among those of the blocks.
#
# Each case is a route and an input, such as the transactions of the
# block with the most. For each case, the script waits until all the
# servers have the same best block, and until the load average of the
# machine is below --max-load (6 by default: another program runs), and
# says each minute what it waits for (15 minutes at most), then asks
# each server the request 3 times, and keeps the first answer of
# each to compare their bytes. It then times the request N times on each
# server (--repeat, 40 by default; 20 for an answer over 1 MB, 10 over
# 10 MB), in two series on each server, the servers in turn and then
# back: A B B A with two servers, A B C C B A with three. A is the first
# server in the first case, the next server in the next case, and so on in
# turn. Each series is one curl on one connection, whose first request is
# not counted, so that no counted request opens a connection; a time is
# the one that curl gives for a request, from its start to the end of the
# answer, without the start of curl. The best blocks of the servers are
# recorded before and after the series; a case during which they moved
# is asked again, twice at most.
#
# With --cold DIR..., the run times instead a few questions with nothing
# in the caches: before each request, the pages of every file under each
# DIR (the files of both servers: the index, the node's blocks folder,
# the database of haskoin-store) are dropped from the memory of the
# system (posix_fadvise, which changes no file; a file written in the last
# 5 minutes is left alone), and each request asks an input that no
# earlier request asked, so that no cache of a server holds it either:
# 20 transactions, 10 blocks with about as many transactions as the one
# in between, the newest 100 transactions of 20 addresses, and the
# balances and unspent outputs of 10 lists of 100 addresses, each on a
# new connection, servers in turn and back (A B, B A). Valkey keeps its
# data in memory whatever is dropped: it holds the mempool and the tip.
#
# With --clients N, the questions of a wallet's sync (balances, unspent
# outputs and lists of transactions of 100 addresses, and 100
# transactions) are then asked by N clients at once, as curl --parallel
# does, of each server in turn and back. With --publish WALLET, a new
# transaction of the node's wallet WALLET, signed by it, is published at
# each request of the case "POST /transactions, a new transaction": for a
# regtest node, whose wallet has coins. Each transaction spends a
# confirmed coin of 0.001 or more, 3 + 2 × (N/2 + 1) for each server in a
# case (90 for two servers and the default N), which the script checks
# before the first case. --pid names the processes of a server, whose
# resident memory is recorded at the start and at the end, such as
# --pid indexer=1234 store=5678,9012 (haskoin-store and its Valkey); the
# processor time that the processes of a server spend in its timed
# series is then given per request: it says how much work a request is,
# which the time of one request at a time hides when a server answers it
# on several cores.
# --only keeps the cases whose route or input holds one of the words.
# --label names the setting in the files.
#
# With --list, the script times nothing: it writes the cases, without the
# one that publishes, as OUT/requests.tsv, the requests in the format of
# store_load.c with the route and the input as their class. With --inputs,
# it then asks nothing of the node. The standard benchmark
# (bench/standard.py) takes its routes from there.
#
# Files of OUT: inputs.json; samples.csv, one line per timed request;
# summary.csv, one line per case; differences.txt, the cases whose bytes
# differ, with the first difference; concurrent.csv; memory.csv. A rerun
# in the same OUT appends to the CSV files.
#
# The requests do not ask for compression, unless --encoding CODING: then
# each says Accept-Encoding: CODING, gzip (as http-client does by default,
# and so hw) or zstd; --gzip is --encoding gzip. haskoin-store then
# compresses its answers of JSON of 860 bytes or more; the indexer, with
# the same middleware, does so for a client of another machine only.
# --source ADDRESS sends the requests from that address of this
# machine (curl --interface), so that a server on 127.0.0.1 sees a client
# of another machine. A time is that of the bytes sent, without the
# client's decompression.
import base64, bisect, csv, http.client, itertools, json, math, os, random, statistics, subprocess, sys, tempfile, time, urllib.parse

# addresses.py, beside this script: python3 -I leaves this folder out of
# the path, and the import must leave no cache in it
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True
import addresses  # noqa: E402

args = sys.argv[1:]
if not args or args[0].startswith("-"):
    sys.exit("usage: store_timing.py OUT --server NAME URL... --rpc URL [...]: see the head of the script")
OUT = os.path.abspath(args[0])


def option(name, default=None):
    return args[args.index(name) + 1] if name in args else default


def values(name):
    """The values of an option that takes several, up to the next option;
    the option may also come several times."""
    found = []
    for i, arg in enumerate(args):
        if arg == name:
            found += itertools.takewhile(lambda value: not value.startswith("--"), args[i + 1:])
    return found


# The URL of each server by its name, in their order: those of --store
# and --indexer, then those of --server
SERVERS = {name: option("--" + name).rstrip("/") for name in ("store", "indexer") if option("--" + name)}
for i, arg in enumerate(args):
    if arg == "--server":
        name, url = (args[i + 1:i + 3] + [None, None])[:2]
        if not url or url.startswith("--") or name in SERVERS:
            sys.exit(f"--server takes a new name and a URL: {args[i + 1:i + 3]}")
        SERVERS[name] = url.rstrip("/")
if not SERVERS:
    sys.exit("give --server NAME URL")
# The reference, and the servers that it is compared with
REFERENCE, *OTHERS = SERVERS
# The server whose answers give the inputs
INPUTS_FROM = option("--inputs-from", "indexer" if option("--indexer") else REFERENCE)
INPUTS = SERVERS.get(INPUTS_FROM) or sys.exit(f"--inputs-from {INPUTS_FROM}: no --server has that name")
RPC = urllib.parse.urlsplit(option("--rpc") or sys.exit("give --rpc URL"))
COOKIE = option("--cookie")
REPEAT = int(option("--repeat", "40"))
CLIENTS = int(option("--clients", "0"))
WALLET = option("--publish")
MAX_LOAD = float(option("--max-load", "6"))
ONLY = values("--only")
LABEL = option("--label", "")
# The processes of each server, by its name
PIDS = {name: pids.split(",") for name, pids in (v.split("=", 1) for v in values("--pid"))}
for name in PIDS:
    if name not in SERVERS:
        sys.exit(f"--pid {name}=...: no server has that name; give all the processes of a server together, such as --pid store=5678,9012")
ENCODING = option("--encoding") or ("gzip" if "--gzip" in args else None)
if ENCODING not in (None, "gzip", "zstd"):
    sys.exit(f"--encoding takes gzip or zstd, not {ENCODING}")
SOURCE = option("--source")
COLD = values("--cold")
DEPTH = int(option("--depth", "100"))
WARM = 3
SCRATCH = tempfile.mkdtemp(prefix="store-timing-")

# ---------------------------------------------------------------- the node


def rpc(method, *params, wallet=None):
    return rpc_batch([(method, list(params))], wallet)[0]


def rpc_batch(calls, wallet=None):
    """The results of calls of the node's RPC, in one request."""
    if RPC.username:
        credentials = f"{urllib.parse.unquote(RPC.username)}:{urllib.parse.unquote(RPC.password or '')}"
    else:
        credentials = open(COOKIE or sys.exit("give --cookie FILE, or a user in --rpc")).read().strip()
    connection = http.client.HTTPConnection(RPC.hostname, RPC.port, timeout=600)
    body = json.dumps([{"jsonrpc": "2.0", "id": i, "method": m, "params": p} for i, (m, p) in enumerate(calls)])
    connection.request("POST", f"/wallet/{wallet}" if wallet else "/", body,
                       {"Authorization": "Basic " + base64.b64encode(credentials.encode()).decode(), "Content-Type": "application/json"})
    answers = sorted(json.loads(connection.getresponse().read()), key=lambda a: a["id"])
    connection.close()
    for answer in answers:
        if answer.get("error"):
            raise RuntimeError(f"{calls[answer['id']][0]}: {answer['error']}")
    return [a["result"] for a in answers]


def in_batches(method, params, size=500):
    return [r for i in range(0, len(params), size) for r in rpc_batch([(method, p) for p in params[i:i + size]])]


# ---------------------------------------------------------------- the inputs

def balances(names):
    found = []
    for i in range(0, len(names), 100):
        status, body = fetch(INPUTS, "/address/balances?addresses=" + ",".join(names[i:i + 100]))
        found += json.loads(body) if status == 200 else []
    return found


def choose_inputs():
    """The inputs of the cases, from the node and the indexer's balances:
    see the head of the script."""
    rng = random.Random(1)
    settled = rpc("getblockcount") - DEPTH
    hashes = in_batches("getblockhash", [[h] for h in range(settled + 1)])
    counts = [header["nTx"] for header in in_batches("getblockheader", [[h] for h in hashes])]
    most = max(counts)
    few = max(h for h in range(settled + 1) if counts[h] == 1)
    many = counts.index(most)
    middle = min((h for h in range(settled + 1) if counts[h] > 1), key=lambda h: (abs(math.log(counts[h]) - math.log(most) / 2), -h))
    # 100 transactions at random among all: a number of a transaction, then
    # its block and its place there
    ends = list(itertools.accumulate(counts))
    picks = sorted(rng.randrange(ends[-1]) for _ in range(120))
    places = [(bisect.bisect_right(ends, n), n) for n in picks]
    blocks = {h: b for h, b in zip(sorted({h for h, _ in places}), in_batches("getblock", [[hashes[h], 1] for h in sorted({h for h, _ in places})], 20))}
    txids = [blocks[h]["tx"][n - (ends[h - 1] if h else 0)] for h, n in places]
    rng.shuffle(txids)
    # The addresses and the largest transaction of 100 random blocks
    busy_blocks = [h for h in range(settled + 1) if counts[h] > 1]
    sampled = rng.sample(busy_blocks, min(100, len(busy_blocks)))
    seen, largest = {}, (0, None)
    for block in in_batches("getblock", [[hashes[h], 2] for h in sampled], 5):
        for tx in block["tx"]:
            largest = max(largest, (len(tx["vin"]) + len(tx["vout"]), tx["txid"]))
            for output in tx["vout"]:
                for address in addresses.of_script(output["scriptPubKey"]):
                    seen[address] = seen.get(address, 0) + 1
    known = balances(sorted(seen))
    typical = sorted((b for b in known if 1 <= b["txs"] <= 1000), key=lambda b: b["address"])
    chosen = [b["address"] for b in rng.sample(typical, min(len(typical), 2120))]
    near = sorted((h for h in range(settled + 1) if counts[h] > 1 and h != middle),
                  key=lambda h: (abs(math.log(counts[h]) - math.log(counts[middle])), -h))[:10]
    # 1 transaction on a real chain; more on a small chain of regtest
    single = min(typical, key=lambda b: (b["txs"], b["address"]))["address"]
    medium = min(typical, key=lambda b: (abs(math.log(b["txs"]) - math.log(1000)), b["address"]))["address"]
    busy = values("--address") or [max(known, key=lambda b: b["txs"])["address"]]
    unused = [addresses.never_used(seen, rng) for _ in range(100)]
    return {"settled": settled, "few": [few, hashes[few], counts[few]], "middle": [middle, hashes[middle], counts[middle]],
            "many": [many, hashes[many], most], "heights": rng.sample(range(settled + 1), 100), "txids": txids[:100],
            "large tx": [largest[1], largest[0]], "single": single, "medium": medium,
            "typical": chosen[:100], "unused": unused, "busy": busy,
            "cold": {"txids": txids[100:], "blocks": [[h, hashes[h], counts[h]] for h in near], "addresses": chosen[100:120],
                     "lists": [chosen[i:i + 100] for i in range(120, len(chosen) - 99, 100)]},
            "balances": {b["address"]: b for b in balances([single, medium] + busy)}}


# ---------------------------------------------------------------- the cases


def cases(inputs):
    """Every case: (route, input, method, target, form body, raw body)."""
    out = []

    def add(route, what, target, form=None, raw=None):
        out.append((route, what, "GET" if form is None and raw is None else "POST", target, form, raw))

    def count(address):
        b = inputs["balances"][address]
        return f"{b['txs']:,} transactions, {b['utxo']:,} unspent"

    few, middle, many = inputs["few"], inputs["middle"], inputs["many"]
    heights = [str(h) for h in inputs["heights"]]
    txids, typical, unused = inputs["txids"], inputs["typical"], inputs["unused"]
    add("GET /nowhere", "a path that no route has: 404", "/nowhere")
    add("GET /health", "", "/health")
    for notx, what in [("?notx=true", "notx"), ("", "with the ids")]:
        add("GET /block/best", what, "/block/best" + notx)
        add("GET /block/latest", what, "/block/latest" + notx)
    for n in [1, 10, 100]:
        add("GET /block/heights", f"{n} random heights, notx", "/block/heights?notx=true&heights=" + ",".join(heights[:n]))
    for n in [1, 10, 100]:
        add("GET /block/heights", f"{n} random heights, with the ids", "/block/heights?heights=" + ",".join(heights[:n]))
    add("GET /block/heights", f"block {many[0]} of {many[2]:,} transactions, with the ids", f"/block/heights?heights={many[0]}")
    add("POST /block/heights", "100 random heights, notx, form", "/block/heights", "notx=true&heights=" + ",".join(heights))
    add("POST /block/heights", "10 random heights, with the ids, form", "/block/heights", "heights=" + ",".join(heights[:10]))
    for name, (height, hash, n) in [("few", few), ("middle", middle), ("many", many)]:
        add("GET /transactions/block/HASH", f"block {height}: {n:,} transactions", f"/transactions/block/{hash}")
    for n in [1, 10, 100]:
        add("GET /transactions", f"{n} random", "/transactions?txids=" + ",".join(txids[:n]))
        add("GET /transactions/raw", f"{n} random", "/transactions/raw?txids=" + ",".join(txids[:n]))
    large, size = inputs["large tx"]
    add("GET /transactions", f"one of {size:,} inputs and outputs", f"/transactions?txids={large}")
    add("GET /transactions/raw", f"one of {size:,} inputs and outputs", f"/transactions/raw?txids={large}")
    add("POST /transactions/raw", "100 random, form", "/transactions/raw", "txids=" + ",".join(txids))
    for n in [1, 10, 100]:
        add("GET /address/balances", f"{n} used", "/address/balances?addresses=" + ",".join(typical[:n]))
    add("GET /address/balances", "100 never used", "/address/balances?addresses=" + ",".join(unused))
    add("POST /address/balances", "100 used, form", "/address/balances", "addresses=" + ",".join(typical))
    add("GET /address/ADDRESS/transactions", f"{count(inputs['single'])}", f"/address/{inputs['single']}/transactions")
    add("GET /address/ADDRESS/transactions", f"{count(inputs['medium'])}: newest 100", f"/address/{inputs['medium']}/transactions")
    add("GET /address/ADDRESS/transactions", f"{count(inputs['medium'])}: limit=0", f"/address/{inputs['medium']}/transactions?limit=0")
    for n in [1, 10, 100]:
        add("GET /address/unspent", f"{n} used, limit=0", "/address/unspent?limit=0&addresses=" + ",".join(typical[:n]))
    add("GET /address/unspent", "100 never used, limit=0", "/address/unspent?limit=0&addresses=" + ",".join(unused))
    add("GET /address/unspent", f"{count(inputs['medium'])}: limit=0", f"/address/unspent?limit=0&addresses={inputs['medium']}")
    add("POST /address/unspent", "100 used, limit=0, form", "/address/unspent", "limit=0&addresses=" + ",".join(typical))
    for address in inputs["busy"]:
        what = f"{address[:12]}… ({count(address)})"
        add("GET /address/ADDRESS/transactions", f"{what}: newest 100", f"/address/{address}/transactions")
        add("GET /address/ADDRESS/transactions", f"{what}: 100 after 50,000", f"/address/{address}/transactions?limit=100&offset=50000")
        add("GET /address/ADDRESS/transactions", f"{what}: 100 from height {inputs['settled'] // 2}",
            f"/address/{address}/transactions?limit=100&height={inputs['settled'] // 2}")
        add("GET /address/ADDRESS/transactions", f"{what}: limit=0, 200,000", f"/address/{address}/transactions?limit=0")
        # the other two forms of a start: a transaction id, and a time
        back = json.loads(fetch(INPUTS, f"/address/{address}/transactions?limit=1&offset=50000")[1])
        if back:
            add("GET /address/ADDRESS/transactions", f"{what}: 100 from the transaction 50,000 back",
                f"/address/{address}/transactions?limit=100&height={back[0]['txid']}")
        middle_time = json.loads(fetch(INPUTS, f"/block/heights?notx=true&heights={inputs['settled'] // 2}")[1])[0]["time"]
        add("GET /address/ADDRESS/transactions", f"{what}: 100 from the time of block {inputs['settled'] // 2}",
            f"/address/{address}/transactions?limit=100&height={middle_time}")
        add("GET /address/unspent", f"{what}: newest 100", f"/address/unspent?addresses={address}")
        add("GET /address/unspent", f"{what}: 100 from height {inputs['settled'] // 2}",
            f"/address/unspent?addresses={address}&limit=100&height={inputs['settled'] // 2}")
        add("GET /address/unspent", f"{what}: 100 after 50,000", f"/address/unspent?addresses={address}&limit=100&offset=50000")
        add("GET /address/unspent", f"{what}: limit=0, 200,000", f"/address/unspent?addresses={address}&limit=0")
    in_block = json.loads(fetch(INPUTS, f"/transactions/raw?txids={txids[0]}")[1])[0]
    add("POST /transactions", "a transaction that a block holds", "/transactions", raw=in_block)
    if WALLET:
        add("POST /transactions", NEW, "/transactions", raw="")
    return [c for c in out if not ONLY or any(word in c[0] + " " + c[1] for word in ONLY)]


def cold_cases(inputs):
    """The cases of --cold: (route, input, targets), a new input for each
    request. The balances and the unspent outputs ask other lists, as a
    list's record would be in the caches after the first."""
    cold = inputs["cold"]
    counts = sorted(n for _, _, n in cold["blocks"])
    sizes = f"{counts[0]:,}" if counts[0] == counts[-1] else f"{counts[0]:,} to {counts[-1]:,}"
    out = [("GET /transactions", "1 random, cold", [f"/transactions?txids={t}" for t in cold["txids"]]),
           ("GET /transactions/block/HASH", f"a block of {sizes} transactions, cold",
            [f"/transactions/block/{hash}" for _, hash, _ in cold["blocks"]]),
           ("GET /address/ADDRESS/transactions", "1 to 1,000 transactions: newest 100, cold", [f"/address/{a}/transactions" for a in cold["addresses"]]),
           ("GET /address/balances", "100 used, cold", ["/address/balances?addresses=" + ",".join(a) for a in cold["lists"][0::2]]),
           ("GET /address/unspent", "100 used, limit=0, cold", ["/address/unspent?limit=0&addresses=" + ",".join(a) for a in cold["lists"][1::2]])]
    return [c for c in out if not ONLY or any(word in c[0] + " " + c[1] for word in ONLY)]


# ---------------------------------------------------------------- the requests


def fetch(server, target, method="GET", body=None, headers=None):
    """The status and body of one request, for the inputs and the tips."""
    split = urllib.parse.urlsplit(server)
    connection = http.client.HTTPConnection(split.hostname, split.port, timeout=600)
    connection.request(method, target, body, headers or {})
    response = connection.getresponse()
    data = response.read()
    connection.close()
    return response.status, data


def tips():
    """The best block of each server, as (height, hash), by its name."""
    found = {}
    for name, url in SERVERS.items():
        try:
            status, body = fetch(url, "/block/best?notx=true")
            best = json.loads(body)
            found[name] = (best["height"], best["hash"])
        except Exception as error:
            found[name] = (None, str(error))
    return found


def agree(tips):
    """Whether all the servers have the same best block."""
    return len(set(tips.values())) == 1


def in_turn(number):
    """The names of the servers in the order of a case: the first is the
    server of the case's number, so that each server comes first in turn."""
    names = list(SERVERS)
    return names[number % len(names):] + names[:number % len(names)]


def curl(server, requests, keep=None, parallel=0):
    """Asks the requests of a series with one curl, on one connection (or on
    `parallel` connections at once), and gives (status, bytes, seconds) of
    each, in the order they end, with their URL when `parallel`. Each
    request is (method, target, form body, raw body); `keep` names a file
    for the first answer."""
    config = os.path.join(SCRATCH, "config")
    with open(config, "w") as out:
        out.write("globoff\n")
        if SOURCE:
            out.write(f'interface = "{SOURCE}"\n')
        if parallel:
            out.write(f"parallel\nparallel-immediate\nparallel-max = {parallel}\n")
        for i, (method, target, form, raw) in enumerate(requests):
            if i and not parallel:
                out.write("next\n")
            out.write(f'url = "{server}{target}"\n')
            out.write(f'output = "{keep if keep and i == 0 else os.devnull}"\n')
            out.write('write-out = "%{http_code} %{size_download} %{time_total} %{url_effective}\\n"\n')
            if ENCODING:
                out.write(f'header = "Accept-Encoding: {ENCODING}"\n')
            for body, kind in [(form, "application/x-www-form-urlencoded"), (raw, "text/plain")]:
                if body is not None:
                    path = os.path.join(SCRATCH, f"body{i}")
                    open(path, "w").write(body)
                    out.write(f'data-binary = "@{path}"\nheader = "Content-Type: {kind}"\n')
    lines = subprocess.run(["curl", "-s", "-S", "--config", config], check=True, capture_output=True, text=True).stdout.split("\n")
    found = [(int(s), int(b), float(t), url) for s, b, t, url in (line.split(" ", 3) for line in lines if line)]
    return found if parallel else [r[:3] for r in found]


def wait_until_ready():
    """Waits until all the servers have the same best block, and the load
    of the machine is below --max-load, 15 minutes at most, and says each
    minute what it waits for; gives the tips and the load."""
    for attempt in range(180):
        now, load = tips(), os.getloadavg()[0]
        if agree(now) and load < MAX_LOAD:
            return now, load
        if attempt % 12 == 0:
            print("  waiting: " + (f"the servers are at other best blocks: {now}" if not agree(now) else
                                   f"the load average {load:.2f} is over --max-load {MAX_LOAD:g}, which a larger --max-load lifts"), flush=True)
        time.sleep(5)
    print("  still not ready after 15 minutes: going on", flush=True)
    return tips(), os.getloadavg()[0]


def percentile(times, p):
    ordered = sorted(times)
    return ordered[max(0, math.ceil(p / 100 * len(ordered)) - 1)]


def first_difference(a, b):
    i = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
    return i, a[max(0, i - 80):i + 160], b[max(0, i - 80):i + 160]


def run_case(number, case, publishing=None):
    """Times one case on every server: see the head of the script."""
    route, what, method, target, form, raw = case
    request = lambda new=None: (method, target, form, new or raw)
    order = in_turn(number)
    for attempt in range(3):
        before, _ = wait_until_ready()
        kept, warm = {}, {}
        for name in order:
            path = os.path.join(SCRATCH, name)
            raws = publishing(WARM) if publishing else [None] * WARM
            warm[name] = curl(SERVERS[name], [request(r) for r in raws], keep=path)
            kept[name] = open(path, "rb").read()
        size = max(len(body) for body in kept.values())
        count = REPEAT if size <= 10**6 else min(REPEAT, 20) if size <= 10**7 else min(REPEAT, 10)
        timed, spent = {name: [] for name in SERVERS}, {name: 0.0 for name in SERVERS}
        # the servers in turn, then back: the first series of each server
        # is its series 1, the other its series 2
        for place, name in enumerate(order + order[::-1]):
            load = os.getloadavg()[0]
            raws = publishing(count // 2 + 1) if publishing else [None] * (count // 2 + 1)
            used = processor_seconds(name)
            # the first request of a series opens the connection: not counted
            timed[name] += [(1 if place < len(order) else 2, load) + r for r in curl(SERVERS[name], [request(r) for r in raws])[1:]]
            spent[name] += processor_seconds(name) - used
        after = tips()
        if after == before and agree(after):
            break
        print(f"  the best blocks moved during the case, asked again: {before} -> {after}", flush=True)
    # each series asked one request more, which opened its connection
    return kept, warm, timed, before, after, {server: spent[server] / (len(timed[server]) + 2) for server in timed}


def drop_pages():
    """Drops the pages of the files under the folders of --cold from the
    memory of the system, but those of a file written in the last 5
    minutes: a server may be writing it, and a drop would start the
    writing of its pages."""
    recent = time.time() - 300
    for folder in COLD:
        for root, _, names in os.walk(folder):
            for name in names:
                path = os.path.join(root, name)
                try:
                    if os.path.getmtime(path) < recent:
                        fd = os.open(path, os.O_RDONLY)
                        try:
                            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
                        finally:
                            os.close(fd)
                except OSError:
                    pass


def run_cold(number, targets):
    """Times a case of --cold: each target once on each server, after a
    drop of the pages, on a new connection, the servers in turn for one
    target and back for the next (A B B A with two servers)."""
    order = in_turn(number)
    before, _ = wait_until_ready()
    kept, timed = {}, {name: [] for name in SERVERS}
    for i, target in enumerate(targets):
        for name in order if i % 2 == 0 else order[::-1]:
            load = os.getloadavg()[0]
            drop_pages()
            path = os.path.join(SCRATCH, name)
            timed[name] += [(i + 1, load) + r for r in curl(SERVERS[name], [("GET", target, None, None)], keep=path if i == 0 else None)]
            if i == 0:
                kept[name] = open(path, "rb").read()
    return kept, {name: [] for name in SERVERS}, timed, before, tips(), None


def processor_seconds(server):
    """The processor time of the processes of a server (--pid), by its
    name, so far: the user and system time of /proc/PID/stat."""
    ticks = os.sysconf("SC_CLK_TCK")
    pids = PIDS.get(server, [])
    return sum(sum(int(field) for field in open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[11:13]) for pid in pids) / ticks


def summarise(number, case, kept, warm, timed, before, after, cpu):
    route, what = case[0], case[1]
    row = {"label": LABEL, "case": number, "route": route, "input": what}
    for name in SERVERS:
        times = [t for *_, t in timed[name]]
        statuses = sorted({s for _, _, s, _, _ in timed[name]} | {s for s, _, _ in warm[name]})
        row |= {f"{name} median ms": round(statistics.median(times) * 1000, 3), f"{name} p95 ms": round(percentile(times, 95) * 1000, 3),
                f"{name} bytes": len(kept[name]), f"{name} status": "/".join(map(str, statuses)), f"{name} n": len(times),
                f"{name} cpu ms/request": round(cpu[name] * 1000, 3) if cpu and name in PIDS else ""}
    # the time of the reference over that of each other server
    for name in OTHERS:
        row[f"ratio {REFERENCE}/{name}"] = round(row[f"{REFERENCE} median ms"] / row[f"{name} median ms"], 2) if row[f"{name} median ms"] else ""
    # new transactions have new ids, and compression changes the bytes
    row["same bytes"] = len(set(kept.values())) == 1 if what != NEW and not ENCODING else ""
    row["tip before"] = " ".join(str(before[name][0]) for name in SERVERS)
    row["tip after"] = " ".join(str(after[name][0]) for name in SERVERS)
    row["same tip"] = before == after and agree(after)
    return row


def append_csv(name, rows):
    if not rows:
        return
    path = os.path.join(OUT, name)
    new = not os.path.exists(path)
    with open(path, "a", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=list(rows[0]))
        if new:
            writer.writeheader()
        writer.writerows(rows)


def memory(moment):
    rows = []
    for name, pid in ((name, pid) for name, pids in PIDS.items() for pid in pids):
        fields = {}
        for line in open(f"/proc/{pid}/status"):
            key, _, value = line.partition(":")
            if key in ("VmRSS", "VmHWM"):
                fields[key] = int(value.split()[0]) // 1024
        rows.append({"label": LABEL, "moment": moment, "process": name, "pid": pid, "rss MiB": fields.get("VmRSS"), "hwm MiB": fields.get("VmHWM")})
        print(f"memory {moment}: {name} {fields.get('VmRSS')} MiB resident, {fields.get('VmHWM')} MiB at most", flush=True)
    append_csv("memory.csv", rows)


# ---------------------------------------------------------------- publishing


def spendable_coins(count):
    """At least count confirmed coins of the wallet WALLET that no earlier
    transaction of the run spent, or the end of the run."""
    coins = [c for c in rpc_wallet("listunspent", 1) if c["spendable"] and c["amount"] >= 0.001 and (c["txid"], c["vout"]) not in USED]
    if len(coins) < count:
        sys.exit(f"the wallet {WALLET} has {len(coins)} coins left, and {count} are needed")
    return coins


def new_transactions(count):
    """Transactions of the node's wallet WALLET, each spending a coin of its
    own to an address of its own, signed and not sent."""
    out = []
    for coin in spendable_coins(count)[:count]:
        USED.add((coin["txid"], coin["vout"]))
        address = rpc_wallet("getnewaddress")
        raw = rpc("createrawtransaction", [{"txid": coin["txid"], "vout": coin["vout"]}], [{address: f"{coin['amount'] - 0.0001:.8f}"}])
        out.append(rpc_wallet("signrawtransactionwithwallet", raw)["hex"])
    return out


USED = set()
# The input of the case that publishes a new transaction at each request
NEW = "a new transaction"


def rpc_wallet(method, *params):
    return rpc_batch([(method, list(params))], WALLET)[0]


# ---------------------------------------------------------------- at once


def concurrent(inputs):
    """The questions of a wallet's sync, asked by CLIENTS clients at once of
    each server in turn and back, A B B A: of a wallet of 50 used and 50 unused
    addresses, the balances and the unspent outputs, and 100 transactions,
    each 10 times; the newest 100 transactions of 20 used addresses, each
    5 times; all of it CLIENTS times. A line for each kind of request, and
    one for all of them, with the requests a second of the whole."""
    typical, unused, txids = inputs["typical"], inputs["unused"], inputs["txids"]
    wallet = typical[:50] + unused[:50]
    kinds = {"balances": ["/address/balances?addresses=" + ",".join(wallet)] * 10,
             "unspent outputs": ["/address/unspent?limit=0&addresses=" + ",".join(wallet)] * 10,
             "transactions": ["/transactions?txids=" + ",".join(txids)] * 10,
             "newest 100 transactions of an address": [f"/address/{a}/transactions?limit=100" for a in typical[:20]] * 5}
    kind_of = {target: kind for kind, targets in kinds.items() for target in targets}
    requests = [("GET", target, None, None) for _ in range(CLIENTS) for targets in kinds.values() for target in targets]
    random.Random(2).shuffle(requests)
    rows = []
    for url in SERVERS.values():
        curl(url, requests[:100], parallel=CLIENTS)
    for half, name in enumerate(list(SERVERS) + list(SERVERS)[::-1]):
        _, load = wait_until_ready()
        used = processor_seconds(name) if PIDS else 0
        start = time.perf_counter()
        results = curl(SERVERS[name], requests, parallel=CLIENTS)
        wall = time.perf_counter() - start
        cpu = (processor_seconds(name) - used) / len(results) if PIDS else None
        by_kind = {"all": results} | {kind: [r for r in results if kind_of[r[3][len(SERVERS[name]):]] == kind] for kind in kinds}
        for kind, found in by_kind.items():
            times = [t for _, _, t, _ in found]
            rows.append({"label": LABEL, "server": name, "series": half + 1, "clients": CLIENTS, "kind": kind, "requests": len(found),
                         "statuses": "/".join(map(str, sorted({s for s, _, _, _ in found}))), "median ms": round(statistics.median(times) * 1000, 2),
                         "p95 ms": round(percentile(times, 95) * 1000, 2), "wall s": round(wall, 3),
                         "requests/s": round(len(results) / wall, 1) if kind == "all" else "",
                         "cpu ms/request": round(cpu * 1000, 3) if kind == "all" and cpu is not None else "", "load": round(load, 2)})
            print(f"  at once, {name}, {kind}: {rows[-1]['requests']} requests, median {rows[-1]['median ms']} ms, "
                  f"p95 {rows[-1]['p95 ms']} ms" + (f", {rows[-1]['requests/s']} a second, cpu {rows[-1]['cpu ms/request']} ms a request" if kind == "all" else ""), flush=True)
    append_csv("concurrent.csv", rows)


# ---------------------------------------------------------------- the run


def report(number, case, result, differences):
    """Writes the lines of a case to the files of OUT, and prints its line."""
    kept, warm, timed, before, after, cpu = result
    row = summarise(number, case, kept, warm, timed, before, after, cpu)
    append_csv("summary.csv", [row])
    append_csv("samples.csv", [{"label": LABEL, "case": number, "route": case[0], "input": case[1], "server": name,
                                "series": half, "load": round(load, 2), "status": status, "bytes": size, "ms": round(seconds * 1000, 3)}
                               for name in SERVERS for half, load, status, size, seconds in timed[name]])
    each = lambda key: " / ".join(f"{row[name + ' ' + key]:,}" if key == "bytes" else str(row[name + " " + key]) for name in SERVERS)
    times = " / ".join(f"{row[name + ' median ms']} ({row[name + ' p95 ms']})" for name in SERVERS)
    ratios = " ".join(f"x{row[f'ratio {REFERENCE}/{name}']}" for name in OTHERS)
    print(f"{case[0]} | {case[1]} | {' / '.join(SERVERS)}: {times} ms | {ratios} | {each('bytes')} B | {each('status')} | "
          f"same bytes {row['same bytes']} | tip {row['tip after']} | cpu {each('cpu ms/request')} ms", flush=True)
    if row["same bytes"] is False:
        # each server whose bytes differ from those of the reference
        for name in OTHERS:
            if kept[name] != kept[REFERENCE]:
                offset, reference, other = first_difference(kept[REFERENCE], kept[name])
                differences.write(f"## {LABEL} {case[0]} | {case[1]}\n{case[2]} {case[3][:300]}\n"
                                  f"  {REFERENCE} {row[f'{REFERENCE} status']} {len(kept[REFERENCE]):,} B, {name} {row[f'{name} status']} {len(kept[name]):,} B, "
                                  f"first difference at byte {offset:,}\n  {REFERENCE}: {reference!r}\n  {name}: {other!r}\n\n")


def main():
    os.makedirs(OUT, exist_ok=True)
    given = option("--inputs")
    inputs = json.load(open(given)) if given else choose_inputs()
    json.dump(inputs, open(os.path.join(OUT, "inputs.json"), "w"), indent=1)
    print(f"inputs: settled {inputs['settled']}, blocks {inputs['few'][0]}, {inputs['middle'][0]}, {inputs['many'][0]}, busy {inputs['busy']}", flush=True)
    if "--list" in args:
        with open(os.path.join(OUT, "requests.tsv"), "w") as out:
            for route, what, method, target, form, raw in cases(inputs):
                kind, body = ("form", form) if form is not None else ("text", raw) if raw is not None else ("-", "")
                out.write("\t".join([f"{route} | {what}" if what else route, method, target, "-1", kind, body]) + "\n")
        return
    memory("start")
    with open(os.path.join(OUT, "differences.txt"), "a") as differences:
        if COLD:
            for number, (route, what, targets) in enumerate(cold_cases(inputs)):
                report(number, (route, what, "GET", targets[0], None, None), run_cold(number, targets), differences)
        else:
            todo = cases(inputs)
            if any(case[1] == NEW for case in todo):
                # the coins of the case that publishes: 3 warm requests and 2
                # series of N/2 + 1 for each server (more if the tips move)
                spendable_coins(len(SERVERS) * (WARM + 2 * (REPEAT // 2 + 1)))
            for number, case in enumerate(todo):
                report(number, case, run_case(number, case, new_transactions if case[1] == NEW else None), differences)
    if CLIENTS and not COLD:
        concurrent(inputs)
    memory("end")


try:
    main()
finally:
    subprocess.run(["rm", "-rf", SCRATCH])
