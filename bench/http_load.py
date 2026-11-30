# The cost of the answers of the indexer through HTTP: the questions of
# the benchmark `answers` (bench/Answers.hs), asked of a running indexer
# with curl, so that the time of HTTP and JSON can be set beside the time
# of the library.
#
#   python3 -I bench/http_load.py URL WALLET [--cold BLOCKS INDEX] [--pid PID] [ADDRESS...]
#
# URL is the indexer, such as http://127.0.0.1:39301. WALLET is the list
# of the addresses of a wallet that `answers BLOCKS INDEX show-wallet
# 5000 500 SEED` prints, so that the wallet is the one of `answers ...
# wallet 5000 500 SEED`. Each ADDRESS is a busy address, whose largest
# pages are asked. With --cold, the pages of the files of the index and
# of the node that the system holds in memory are dropped before each
# measure (posix_fadvise, which changes no file; BLOCKS is the folder of
# the node's block files). With --pid, the largest
# resident memory of the server is given at the end.
#
# One curl asks the requests of a measure: one after the other on one
# connection, or at once on as many connections, as the benchmark asks
# them. The time of a measure is the one that curl gives for each
# request, from its start to the end of its answer: their sum, or the
# longest of those at once. "a path that does not exist" is the time of
# one request that the server answers with 404 at once.
import json, os, random, shutil, subprocess, sys, tempfile, time

args = sys.argv[1:]
if len(args) < 2:
    sys.exit("usage: http_load.py URL WALLET [--cold BLOCKS INDEX] [--pid PID] [ADDRESS...]")
URL, WALLET = args[0].rstrip("/"), args[1]
rest = args[2:]
COLD = None
PID = None
if "--cold" in rest:
    i = rest.index("--cold")
    COLD = rest[i + 1:i + 3]
    del rest[i:i + 3]
if "--pid" in rest:
    i = rest.index("--pid")
    PID = rest[i + 1]
    del rest[i:i + 2]
BUSY = rest
SCRATCH = tempfile.mkdtemp(prefix="http-load-")


def drop_pages():
    """Drops the pages of every file of the index and of the node's blocks
    folder from the memory of the system, as the benchmark does. A file
    that changed in the last 5 minutes is left alone: the node may be
    writing it, and a drop would start the writing of its pages."""
    recent = time.time() - 300
    for folder in COLD or []:
        for name in os.listdir(folder):
            path = os.path.join(folder, name)
            if os.path.isfile(path) and os.path.getmtime(path) < recent:
                fd = os.open(path, os.O_RDONLY)
                try:
                    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
                finally:
                    os.close(fd)


def curl(targets, at_once=1):
    """The seconds that the requests took, as curl times each of them from
    its start to the end of its answer: the sum of them one after the
    other, or the longest of those asked at once. The start of curl
    itself is left out. Then the bodies of the answers."""
    config = os.path.join(SCRATCH, "urls")
    with open(config, "w") as out:
        for i, target in enumerate(targets):
            out.write(f'url = "{URL}{target}"\noutput = "{SCRATCH}/{i}"\n')
    command = ["curl", "-s", "-S", "--write-out", "%{time_total}\\n", "--config", config]
    if at_once > 1:
        command += ["--parallel", "--parallel-immediate", "--parallel-max", str(at_once)]
    times = [float(t) for t in subprocess.run(command, check=True, capture_output=True, text=True).stdout.split()]
    os.remove(config)
    bodies = []
    for i in range(len(targets)):
        with open(f"{SCRATCH}/{i}", "rb") as f:
            bodies.append(f.read())
        os.remove(f"{SCRATCH}/{i}")
    return (max(times) if at_once > 1 else sum(times)), bodies


def measured(name, targets, at_once=1):
    """Runs a measure in a cold or a warm cache, and prints its line."""
    if COLD:
        drop_pages()
    load = os.getloadavg()[0]
    seconds, bodies = curl(targets, at_once)
    size = sum(len(b) for b in bodies)
    for body in bodies:
        if not body.startswith((b"[", b"{")) or body.startswith(b'{"error"'):
            sys.exit(f"{name}: not an answer: {body[:200]!r}")
    print(f"{name}: {seconds * 1000:.1f} ms, {len(targets)} requests, {size:,} bytes (load {load:.2f})", flush=True)
    return [json.loads(b) for b in bodies]


def chunks(items, size):
    return [items[i:i + size] for i in range(0, len(items), size)]


def main():
    print(f"a path that does not exist: {curl(['/nowhere'])[0] * 1000:.2f} ms", flush=True)
    wallet = [line.split() for line in open(WALLET) if line.strip()]
    addresses = [w[0] for w in wallet]
    paid = [w[0] for w in wallet if w[1:] == ["paid"]]
    print(f"wallet: {len(addresses)} addresses, {len(paid)} of them paid", flush=True)
    # The questions of a sync, as `answers ... wallet` asks them
    measured("balances, by 100 addresses", ["/address/balances?addresses=" + ",".join(c) for c in chunks(addresses, 100)])
    lists = measured("newest 100 transactions of each paid address, 100 addresses at once", [f"/address/{a}/transactions?limit=100" for a in paid], 100)
    refs = [r for found in lists for r in found]
    txids = list(dict.fromkeys(r["txid"] for r in refs))[:1000]
    print(f"transactions listed: {len(refs)}, of which {len(txids)} asked whole", flush=True)
    measured("those transactions whole, by 100", ["/transactions?txids=" + ",".join(c) for c in chunks(txids, 100)])
    unspent = measured("unspent outputs, by 100 addresses", ["/address/unspent?limit=0&addresses=" + ",".join(c) for c in chunks(addresses, 100)])
    print(f"unspent outputs: {sum(len(u) for u in unspent)}", flush=True)
    # The questions of blocks and transactions, as `answers ... questions`
    best = measured("best block", ["/block/best?notx=true"])[0]
    top = best["height"]
    measured("100 latest blocks", ["/block/latest?notx=true"])
    heights = random.Random(1).sample(range(top + 1), 100)
    measured("100 blocks at random heights", ["/block/heights?notx=true&heights=" + ",".join(map(str, heights))])
    latest = measured("6 latest blocks with their ids", ["/block/heights?heights=" + ",".join(str(h) for h in range(top - 5, top + 1))])[0]
    for block in latest:
        measured(f"transactions of block {block['height']}, {len(block['tx'])} transactions", [f"/transactions/block/{block['hash']}"])
    some = [tx for block in measured("100 blocks at random heights with their ids", ["/block/heights?heights=" + ",".join(map(str, heights))])[0] for tx in block["tx"]]
    picked = random.Random(2).sample(some, 100)
    measured("100 raw transactions at once", ["/transactions/raw?txids=" + ",".join(picked)])
    measured("100 full transactions at once", ["/transactions?txids=" + ",".join(picked)])
    measured("one raw transaction, 100 times one after the other", [f"/transactions/raw?txids={t}" for t in picked])
    measured("one full transaction, 100 times one after the other", [f"/transactions?txids={t}" for t in picked])
    # The largest pages of busy addresses, as `answers ... address`
    for address in BUSY:
        balance = measured(f"{address}: balance", [f"/address/balances?addresses={address}"])[0][0]
        print(f"{address}: {balance['txs']:,} transactions, {balance['utxo']:,} unspent outputs", flush=True)
        measured(f"{address}: newest 100 transactions", [f"/address/{address}/transactions?limit=100"])
        measured(f"{address}: 100 transactions after 50,000", [f"/address/{address}/transactions?limit=100&offset=50000"])
        measured(f"{address}: newest 100 unspent outputs", [f"/address/unspent?addresses={address}&limit=100"])
        measured(f"{address}: newest 10,000 unspent outputs", [f"/address/unspent?addresses={address}&limit=10000"])
        measured(f"{address}: newest 200,000 transactions", [f"/address/{address}/transactions?limit=0"])
        measured(f"{address}: newest 200,000 unspent outputs", [f"/address/unspent?addresses={address}&limit=0"])
    if PID:
        for line in open(f"/proc/{PID}/status"):
            if line.startswith(("VmHWM", "VmRSS")):
                print("server", line.strip(), flush=True)


try:
    main()
finally:
    shutil.rmtree(SCRATCH)
