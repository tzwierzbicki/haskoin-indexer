# Measures of how the indexer follows a large mempool, on two regtest
# nodes of its own, of Bitcoin Cash Node or of Bitcoin Core:
#
# 1. the cost of a whole list of the mempool: the time and the bytes of
#    getrawmempool for each size of mempool, and the processor time of the
#    indexer over idle minutes (on Bitcoin Cash, it compares its mempool
#    with the node's every 30 s), to compare with that of an empty mempool;
# 2. the whole read of the mempool at a start, for each size;
# 3. for sizes of 10,000 and more, a block that arrives: (a) one of the
#    transactions of the mempool, (b) one of as many transactions that
#    the indexer never saw, made by the second node. How long the indexer
#    took to have it as its best block, and its processor time over the
#    next 35 s, in which a comparison runs on Bitcoin Cash.
#
#   python3 -I bench/check/mempool_measure.py WORK --indexer BIN
#       [--net bchreg|btcreg] [--bitcoind DIR] [--ports FIRST]
#       [--cpus LIST] [--sizes N,N,...]
#
# WORK is a new folder for everything that the run makes: the nodes m
# (which the indexer follows) and o, an index and a log for each start of
# the indexer, and results.jsonl, one line for each measure. BIN is the
# program of the indexer: time only a release build. bitcoind comes from
# DIR, or from the PATH: that of Bitcoin Cash Node for bchreg, the
# default, and that of Bitcoin Core for btcreg. The sizes are 1,000,
# 10,000 and 100,000 by default. The servers listen on 127.0.0.1 only:
# node m on the ports FIRST (RPC) and FIRST + 1 (peers), node o on FIRST +
# 2 and FIRST + 3, the notifications of node m on FIRST + 4, and the
# indexer on FIRST + 5. FIRST is 39311 by default. With --cpus, the
# indexer runs on those cores only (taskset -c LIST), as the nodes do not.
#
# A block of Bitcoin Core holds at most 4,000,000 units of weight: about
# 5,000 of the transactions of the run, so on btcreg the block of the
# mempool takes only part of it.
#
# The run gives the indexer no memory limit of its own: run it inside one,
# such as systemd-run --user --scope -p MemoryMax=8G -p MemorySwapMax=0,
# and alone on the machine. Every node and indexer are stopped at the end,
# also on an error.
import base64, decimal, http.client, json, os, pathlib, re, shutil, signal, subprocess, sys, time

args = sys.argv[1:]
if not args or args[0].startswith("-"):
    sys.exit("usage: mempool_measure.py WORK --indexer BIN [--net bchreg|btcreg] [--bitcoind DIR] [--ports FIRST] "
             "[--cpus LIST] [--sizes N,N,...]")
WORK = pathlib.Path(os.path.abspath(args[0]))


def option(name, default=None):
    return args[args.index(name) + 1] if name in args else default


INDEXER = option("--indexer") or sys.exit("give --indexer BIN")
NET = option("--net", "bchreg")
if NET not in ("btcreg", "bchreg"):
    sys.exit("--net must be btcreg or bchreg")
CORE = NET == "btcreg"
BITCOIND = os.path.join(option("--bitcoind"), "bitcoind") if option("--bitcoind") else shutil.which("bitcoind")
if not BITCOIND:
    sys.exit("no bitcoind on the PATH: give --bitcoind DIR")
FIRST = int(option("--ports", "39311"))
M_RPC, M_P2P, O_RPC, O_P2P, ZMQ, INDEX = (FIRST + n for n in range(6))
CPUS = option("--cpus")
SIZES = [int(s) for s in option("--sizes", "1000,10000,100000").split(",")]
D = decimal.Decimal
IDLE = 300  # seconds of idle for each measure: 10 comparisons
TICKS = os.sysconf("SC_CLK_TCK")
RESULTS = WORK / "results.jsonl"


class RpcError(Exception):
    pass


# The nodes and the indexers started, to stop at the end
STARTED = []


def rpc_taken(folder):
    """Whether a node could not listen for its RPC on 127.0.0.1: another
    socket of the machine has the port, such as a client's, as the ports of
    the run are among those that the system gives clients."""
    log = folder / "regtest" / "debug.log"
    return log.exists() and re.search(r"Binding RPC on address 127\.0\.0\.1 port \d+ failed", log.read_text()) is not None


class Node:
    def __init__(self, name, rpc, p2p, *options):
        self.name, self.dir, self.port = name, WORK / name, rpc
        self.dir.mkdir(parents=True)
        own = ["-fallbackfee=0.0002", "-fixedseeds=0"] if CORE else ["-expire=0", "-blockmaxsize=32000000"]
        command = [BITCOIND, "-regtest", f"-datadir={self.dir}", f"-rpcport={rpc}", f"-port={p2p}", "-rpcbind=127.0.0.1",
                   "-rpcallowip=127.0.0.1", "-listen=0", "-connect=0", "-dnsseed=0", "-printtoconsole=0",
                   "-maxmempool=3000", "-rpcthreads=8", "-rpcworkqueue=64", *own, *options]
        self.process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=open(self.dir / "stderr", "a"))
        STARTED.append(self)
        for _ in range(300):
            try:
                self("getblockcount")
                break
            except (OSError, RpcError, ValueError, http.client.HTTPException):
                if rpc_taken(self.dir):
                    raise RuntimeError(f"{name} did not start: its RPC port {rpc} is taken, give other ports with --ports")
                time.sleep(0.2)
        else:
            raise RuntimeError(f"{name} did not start")
        if CORE:
            self("createwallet", "w")

    def raw(self, body):
        cookie = (self.dir / "regtest" / ".cookie").read_bytes()
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=3600)
        start = time.perf_counter()
        c.request("POST", "/", body, {"Authorization": "Basic " + base64.b64encode(cookie).decode()})
        text = c.getresponse().read()
        return text, time.perf_counter() - start

    def __call__(self, method, *params):
        text, _ = self.raw(json.dumps({"jsonrpc": "1.0", "id": 0, "method": method, "params": list(params)}, default=str))
        a = json.loads(text, parse_float=D)
        if a.get("error"):
            raise RpcError(a["error"])
        return a["result"]

    def many(self, calls):
        body = json.dumps([{"jsonrpc": "1.0", "id": i, "method": m, "params": list(p)} for i, (m, p) in enumerate(calls)],
                          default=str)
        text, _ = self.raw(body)
        answers = sorted(json.loads(text, parse_float=D), key=lambda a: a["id"])
        errors = [a["error"] for a in answers if a.get("error")]
        if errors:
            raise RpcError(errors[:3])
        return [a["result"] for a in answers]

    def stop(self):
        if self.process.poll() is None:
            try:
                self("stop")
            except Exception:
                self.process.terminate()
            self.process.wait(300)


def give(source, target, block_hash):
    answer = target("submitblock", source("getblock", block_hash, 0))
    if answer not in (None, "inconclusive"):
        raise RuntimeError(f"submitblock: {answer}")


# ---------------------------------------------------------------- transactions

def var_int(n):
    return bytes([n]) if n < 0xfd else b"\xfd" + n.to_bytes(2, "little")


def raw_tx(inputs, outputs):
    """An unsigned transaction: inputs (txid, vout), outputs (sats, script)."""
    body = (2).to_bytes(4, "little") + var_int(len(inputs))
    for txid, vout in inputs:
        body += bytes.fromhex(txid)[::-1] + vout.to_bytes(4, "little") + b"\x00" + b"\xff\xff\xff\xff"
    body += var_int(len(outputs))
    for sats, script in outputs:
        body += sats.to_bytes(8, "little") + var_int(len(script)) + script
    return (body + b"\x00\x00\x00\x00").hex()


class Wallet:
    """Coins of one key of a node's wallet, spent by transactions that the
    script makes and the node signs, 1,000 by request. The key pays to a
    public key hash on both programs, so that the transactions have the
    same size."""

    def __init__(self, node):
        self.node = node
        self.address = node("getnewaddress", "", "legacy") if CORE else node("getnewaddress")
        self.script = bytes.fromhex(node("getaddressinfo", self.address)["scriptPubKey"])
        # Bitcoin Core's wallets give no private key: it signs with the wallet
        self.key = None if CORE else node("dumpprivkey", self.address)

    def sign(self, tx):
        return ("signrawtransactionwithwallet", [tx]) if CORE else ("signrawtransactionwithkey", [tx, [self.key]])

    def send(self, txs):
        """Signs and sends transactions in requests of 1,000; gives their ids."""
        ids = []
        for i in range(0, len(txs), 1000):
            signed = self.node.many([self.sign(tx) for tx in txs[i:i + 1000]])
            ids += self.node.many([("sendrawtransaction", [s["hex"]]) for s in signed])
        return ids

    def fan(self, coins, width):
        """Spends coins (txid, vout, sats) into transactions of `width`
        outputs each, and gives the outputs (unconfirmed)."""
        txs, made = [], []
        for txid, vout, sats in coins:
            each = (sats - 200000) // width
            txs.append(raw_tx([(txid, vout)], [(each, self.script)] * width))
            made.append(each)
        ids = self.send(txs)
        return [(t, n, each) for t, each in zip(ids, made) for n in range(width)]

    def singles(self, outputs):
        """One transaction for each output, which pays it back less 1,000."""
        return self.send([raw_tx([(t, n)], [(sats - 1000, self.script)]) for t, n, sats in outputs])


def coinbases(node, wallet, count, other):
    """Mines `count` blocks to the wallet's key, then 100 to another address,
    and gives the coinbase outputs."""
    hashes = node("generatetoaddress", count, wallet.address)
    node("generatetoaddress", 100, other)
    coins = []
    for h in hashes:
        cb = node("getblock", h, 2)["tx"][0]
        coins.append((cb["txid"], 0, int(D(str(cb["vout"][0]["value"])) * 100000000)))
    return coins


# ---------------------------------------------------------------- the indexer

class Indexer:
    def __init__(self, node, name):
        self.err = WORK / f"{name}.err"
        command = ([] if not CPUS else ["taskset", "-c", CPUS]) + [
            INDEXER, "--net", NET, "--node", str(node.dir), "--dir", str(WORK / f"{name}-index"), "--port", str(INDEX),
            "--node-rpc", f"http://127.0.0.1:{node.port}", "--block-timeout", "3153600000", "--tx-timeout", "3153600000"]
        self.started = time.time()
        self.process = subprocess.Popen(command, stdout=open(WORK / f"{name}.out", "a"), stderr=open(self.err, "a"))
        STARTED.append(self)

    def cpu(self):
        """Seconds of processor time of the indexer so far."""
        fields = pathlib.Path(f"/proc/{self.process.pid}/stat").read_text().rsplit(")", 1)[1].split()
        return (int(fields[11]) + int(fields[12])) / TICKS

    def log(self):
        return self.err.read_text().splitlines() if self.err.exists() else []

    def wait_line(self, words, limit=3600):
        while time.time() - self.started < limit:
            for line in self.log():
                if words in line:
                    return line
            time.sleep(0.05)
        raise RuntimeError(f"no line with {words!r}")

    def best(self):
        try:
            c = http.client.HTTPConnection("127.0.0.1", INDEX, timeout=60)
            c.request("GET", "/block/best?notx=true")
            return json.loads(c.getresponse().read())["hash"]
        except Exception:
            return None

    def stop(self):
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGINT)
            try:
                self.process.wait(120)
            except subprocess.TimeoutExpired:
                self.process.kill()


def write(**facts):
    facts["at"] = time.strftime("%Y-%m-%d %H:%M:%S")
    facts["load"] = os.getloadavg()
    with open(RESULTS, "a") as f:
        f.write(json.dumps(facts, default=str) + "\n")
    print(json.dumps(facts, default=str), flush=True)


def list_cost(node, rounds=4, calls=10):
    """Times of getrawmempool, in rounds, and its bytes."""
    body = json.dumps({"jsonrpc": "1.0", "id": 0, "method": "getrawmempool", "params": []})
    times = []
    for _ in range(rounds):
        part = []
        for _ in range(calls):
            text, took = node.raw(body)
            part.append(took)
        times.append(sorted(part)[calls // 2])
    return len(text), times


def idle_cpu(indexer, seconds):
    before = indexer.cpu()
    time.sleep(seconds)
    return indexer.cpu() - before


def follow_block(indexer, measure, size, make, node):
    """Makes a block arrive at the node (`make` gives its hash), and writes
    how long the indexer took to follow it, and its processor time over the
    next 35 s."""
    before = indexer.cpu()
    start = time.time()
    block = make()
    made = time.time() - start
    while indexer.best() != block:
        time.sleep(0.02)
    followed = time.time() - start
    time.sleep(35)
    write(measure=measure, size=size, node_seconds=round(made, 2), followed_seconds=round(followed, 2),
          cpu_over_35s=indexer.cpu() - before, node_mempool=len(node("getrawmempool")), lines=indexer.log()[-6:])
    return block


def main():
    WORK.mkdir(parents=True)
    zmq = f"tcp://127.0.0.1:{ZMQ}"
    notify = [f"-zmqpubsequence={zmq}"] if CORE else [f"-zmqpubhashtx={zmq}", f"-zmqpubhashblock={zmq}"]
    node = Node("m", M_RPC, M_P2P, *notify)
    other = Node("o", O_RPC, O_P2P)
    wallet = Wallet(node)
    far = node("getnewaddress")
    total = sum(SIZES)  # each size uses new coins, as a block takes the mempool
    coins = coinbases(node, wallet, (total // 2000) + 2, far)
    fans = wallet.fan(coins, 2000)
    node("generatetoaddress", 1, far)
    # The second node: the same chain, and coins of its own for the block
    # of transactions that the first never saw
    owallet = Wallet(other)
    for h in range(1, node("getblockcount") + 1):
        give(node, other, node("getblockhash", h))
    ofar = other("getnewaddress")
    ocoins = coinbases(other, owallet, (total // 2000) + 2, ofar)
    ofans = owallet.fan(ocoins, 2000)
    other("generatetoaddress", 1, ofar)
    for h in range(node("getblockcount") + 1, other("getblockcount") + 1):
        give(other, node, other("getblockhash", h))

    # The idle cost with an empty mempool
    empty = Indexer(node, "idle0")
    empty.wait_line("The indexer has the node's mempool")
    time.sleep(5)
    write(measure="idle cpu", size=0, seconds=IDLE, cpu=idle_cpu(empty, IDLE))
    empty.stop()

    done = odone = 0
    for size in SIZES:
        start = time.time()
        more = size - len(node("getrawmempool"))
        wallet.singles(fans[done:done + more])
        done += more
        write(measure="filled", size=len(node("getrawmempool")), seconds=round(time.time() - start, 1))
        length, times = list_cost(node)
        write(measure="getrawmempool", size=size, bytes=length, median_seconds_by_round=times)
        indexer = Indexer(node, f"idle{size}")
        line = indexer.wait_line("The indexer has the node's mempool")
        write(measure="start, whole read", size=size, seconds=round(time.time() - indexer.started, 2),
              cpu=indexer.cpu(), line=line)
        time.sleep(5)
        write(measure="idle cpu", size=size, seconds=IDLE, cpu=idle_cpu(indexer, IDLE), lines=indexer.log()[-3:])
        if size >= 10000:
            # (a) a block of the transactions of the mempool
            block = follow_block(indexer, "a block of the mempool", size,
                                 lambda: node("generatetoaddress", 1, far)[0], node)
            # (b) a block of transactions never seen, after block (a)
            start = time.time()
            owallet.singles(ofans[odone:odone + size])
            odone += size
            write(measure="second node filled", size=len(other("getrawmempool")), seconds=round(time.time() - start, 1))
            give(node, other, block)
            [oblock] = other("generatetoaddress", 1, ofar)
            follow_block(indexer, "a block never seen", size, lambda: give(other, node, oblock) or oblock, node)
        indexer.stop()


try:
    main()
finally:
    for started in reversed(STARTED):
        started.stop()
