# A live trial of how the indexer follows the mempool and the chain of a
# node: two regtest nodes of its own, of Bitcoin Core or of Bitcoin Cash
# Node, the indexer on the first, and each change of the mempool and of
# the chain in turn. After each step it waits until the indexer agrees
# with the node: the same best block, the same unconfirmed transactions
# with the same seconds, the same unspent outputs of the trial's
# addresses, and a mempool that /health says is synced. It writes how
# long each step took.
#
#   python3 -I bench/check/mempool_trial.py WORK --indexer BIN
#       [--net btcreg|bchreg] [--bitcoind DIR] [--ports FIRST]
#       [--quick | --expired] [--gap]
#
# WORK is a new folder for everything that the run makes: the two nodes
# (a, which the indexer follows, and b, which makes blocks and
# transactions that a never saw), the index, the log of the indexer
# (indexer.err) and results.jsonl, one line for each step. BIN is the
# program of the indexer. bitcoind comes from DIR, or from the PATH: that
# of Bitcoin Core for btcreg, the default, and that of Bitcoin Cash Node
# for bchreg. The servers listen on 127.0.0.1 only: node a on the ports
# FIRST (RPC) and FIRST + 1 (peers), node b on FIRST + 2 and FIRST + 3,
# the notifications of node a on FIRST + 4, and the indexer on FIRST + 5.
# FIRST is 39301 by default.
#
# The steps of both programs: a start on a mempool of 30 transactions; a
# transaction that comes; a block that confirms the mempool; a
# transaction and its child that a rival replaces (Bitcoin Core) or that
# a block of the rival removes (both); a reorganisation that returns a
# transaction to the mempool; a block invalidated and reconsidered; a
# restart of the node. On bchreg, unless --quick: a block of 600
# transactions that node a never saw; transactions evicted from a full
# mempool; transactions that expire; twice, messages lost while the
# indexer is stopped (about 110,000 of them, with /health sampled every
# 20 ms after it goes on: it should stay synced); then the expiry of the
# node's release. --expired runs the steps of both programs and the
# expiry; --gap adds the lost messages to them.
#
# The trial gives the indexer no memory limit of its own: run it inside
# one, such as systemd-run --user --scope -p MemoryMax=8G -p
# MemorySwapMax=0. Every node and the indexer are stopped at the end, also
# on an error.
import base64, decimal, http.client, json, os, pathlib, re, shutil, signal, subprocess, sys, time

args = sys.argv[1:]
if not args or args[0].startswith("-"):
    sys.exit("usage: mempool_trial.py WORK --indexer BIN [--net btcreg|bchreg] [--bitcoind DIR] [--ports FIRST] "
             "[--quick | --expired] [--gap]")
WORK = pathlib.Path(os.path.abspath(args[0]))


def option(name, default=None):
    return args[args.index(name) + 1] if name in args else default


INDEXER = option("--indexer") or sys.exit("give --indexer BIN")
NET = option("--net", "btcreg")
if NET not in ("btcreg", "bchreg"):
    sys.exit("--net must be btcreg or bchreg")
CORE = NET == "btcreg"
BITCOIND = os.path.join(option("--bitcoind"), "bitcoind") if option("--bitcoind") else shutil.which("bitcoind")
if not BITCOIND:
    sys.exit("no bitcoind on the PATH: give --bitcoind DIR")
FIRST = int(option("--ports", "39301"))
A_RPC, A_P2P, B_RPC, B_P2P, ZMQ, INDEX = (FIRST + n for n in range(6))
EXPIRED, GAP = "--expired" in args, "--gap" in args
if EXPIRED and CORE:
    sys.exit("--expired needs --net bchreg: Bitcoin Core has no date of expiry")
QUICK = "--quick" in args or CORE or EXPIRED
D = decimal.Decimal


class RpcError(Exception):
    pass


# The nodes started, to stop at the end
NODES = []


def rpc_taken(folder):
    """Whether a node could not listen for its RPC on 127.0.0.1: another
    socket of the machine has the port, such as a client's, as the ports of
    the trial are among those that the system gives clients."""
    log = folder / "regtest" / "debug.log"
    return log.exists() and re.search(r"Binding RPC on address 127\.0\.0\.1 port \d+ failed", log.read_text()) is not None


class Node:
    def __init__(self, name, rpc, p2p, *options):
        self.name, self.dir, self.port, self.p2p = name, WORK / name, rpc, p2p
        self.dir.mkdir(parents=True)
        self.options = list(options)
        NODES.append(self)
        self.start()

    def start(self, *extra):
        command = [BITCOIND, "-regtest", f"-datadir={self.dir}", f"-rpcport={self.port}", f"-port={self.p2p}",
                   "-rpcbind=127.0.0.1", "-rpcallowip=127.0.0.1", "-listen=0", "-connect=0",
                   "-dnsseed=0", "-printtoconsole=0", *self.options, *extra]
        command += ["-fallbackfee=0.0002", "-fixedseeds=0"] if CORE else []
        self.process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=open(self.dir / "stderr", "a"))
        (self.dir / "pid").write_text(str(self.process.pid))
        for _ in range(300):
            try:
                self("getblockcount")
                return
            except (OSError, RpcError, KeyError, ValueError, http.client.HTTPException):
                if rpc_taken(self.dir):
                    break
                time.sleep(0.2)
        raise RuntimeError(f"{self.name} did not start" + (f": its RPC port {self.port} is taken, give other ports with --ports"
                                                           if rpc_taken(self.dir) else ""))

    def raw(self, body):
        cookie = (self.dir / "regtest" / ".cookie").read_bytes()
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=300)
        c.request("POST", "/", json.dumps(body, default=str), {"Authorization": "Basic " + base64.b64encode(cookie).decode()})
        return json.loads(c.getresponse().read(), parse_float=D)

    def __call__(self, method, *params):
        a = self.raw({"jsonrpc": "1.0", "id": 0, "method": method, "params": list(params)})
        if a.get("error"):
            raise RpcError(a["error"])
        return a["result"]

    def many(self, calls):
        answers = self.raw([{"jsonrpc": "1.0", "id": i, "method": m, "params": list(p)} for i, (m, p) in enumerate(calls)])
        return [a.get("result") for a in sorted(answers, key=lambda a: a["id"])]

    def error_of(self, method, *params):
        try:
            self(method, *params)
        except RpcError as e:
            return e.args[0]
        raise RuntimeError(f"{method} did not fail")

    def stop(self):
        if self.process.poll() is None:
            try:
                self("stop")
            except Exception:
                self.process.terminate()
            self.process.wait(120)


def give(source, target, block_hash):
    answer = target("submitblock", source("getblock", block_hash, 0))
    if answer not in (None, "inconclusive", "duplicate"):
        raise RuntimeError(f"submitblock: {answer}")


def catch_up(source, target):
    """Gives `target` the blocks of `source`'s chain that it lacks."""
    for h in range(1, source("getblockcount") + 1):
        block_hash = source("getblockhash", h)
        if target("getblockcount") < h or target("getblockhash", h) != block_hash:
            give(source, target, block_hash)


# ---------------------------------------------------------------- the views

def sats(amount):
    return int(D(str(amount)) * 100000000)


def node_view(node, addrs):
    """The best block, the mempool with its seconds, and the unspent
    outputs of the addresses, read again until two reads agree."""
    last = None
    for _ in range(20):
        best = node("getbestblockhash")
        pool = sorted(node("getrawmempool"))
        entries = node.many([("getmempoolentry", [t]) for t in pool]) if pool else []
        times = {t: e["time"] for t, e in zip(pool, entries) if e}
        raws = node.many([("getrawtransaction", [t, 1]) for t in pool]) if pool else []
        scan = node("scantxoutset", "start", [f"addr({a})" for a in addrs])
        unspent = {(u["txid"], u["vout"], sats(u["amount"])) for u in scan["unspents"]}
        spent = set()
        for tx in raws:
            if not tx:
                continue
            for i in tx["vin"]:
                spent.add((i["txid"], i["vout"]))
            for o in tx["vout"]:
                key = o["scriptPubKey"]
                named = key.get("addresses") or ([key["address"]] if "address" in key else [])
                if set(named) & set(addrs):
                    unspent.add((tx["txid"], o["n"], sats(o["value"])))
        unspent = {u for u in unspent if (u[0], u[1]) not in spent}
        view = (best, times, unspent)
        if view == last and node("getbestblockhash") == best:
            return view
        last = view
    return last


def get(target):
    c = http.client.HTTPConnection("127.0.0.1", INDEX, timeout=60)
    c.request("GET", target)
    r = c.getresponse()
    return r.status, r.read()


def indexer_view(addrs):
    status, body = get("/block/best?notx=true")
    if status != 200:
        return None
    best = json.loads(body)["hash"]
    times = {}
    for a in addrs:
        status, body = get(f"/address/{a}/transactions?limit=10000")
        if status != 200:
            return None
        for ref in json.loads(body):
            if "mempool" in ref["block"]:
                times[ref["txid"]] = ref["block"]["mempool"]
    status, body = get("/address/unspent?addresses=" + ",".join(addrs) + "&limit=10000")
    if status != 200:
        return None
    unspent = {(u["txid"], u["index"], u["value"]) for u in json.loads(body)}
    return best, times, unspent


def health():
    """The sync of the mempool that /health says, and its text. The nodes of
    the trial have no peer, so /health fails for that alone: the sync is
    what says whether the indexer follows its node."""
    try:
        status, body = get("/health")
        answer = json.loads(body)
        return answer["mempool"]["sync"], answer["text"]
    except Exception as e:
        return None, str(e)


# ---------------------------------------------------------------- the trial

class Trial:
    def __init__(self):
        WORK.mkdir(parents=True)
        zmq = f"tcp://127.0.0.1:{ZMQ}"
        notify = [f"-zmqpubsequence={zmq}"] if CORE else [f"-zmqpubhashtx={zmq}", f"-zmqpubhashblock={zmq}"]
        own = [] if CORE else ["-expire=0", "-mempoolexpiry=1", "-mempoolexpirytaskperiod=0", "-maxmempool=1"]
        # The wallets spend confirmed coins only: each step says which
        # unconfirmed outputs it spends
        self.a = Node("a", A_RPC, A_P2P, *notify, *own, "-spendzeroconfchange=0")
        self.b = Node("b", B_RPC, B_P2P, *([] if CORE else ["-expire=0"]), "-spendzeroconfchange=0")
        if CORE:
            self.a("createwallet", "w")
            self.b("createwallet", "w")
        self.addr = self.a("getnewaddress")
        self.out = self.a("getnewaddress")
        self.baddr = self.b("getnewaddress")
        self.addrs = [self.addr, self.out]
        self.indexer = None
        self.kept = {}
        self.log_at = 0
        self.failed = False

    def mine(self, node, count, to=None):
        hashes = node("generatetoaddress", count, to or self.addr)
        other = self.b if node is self.a else self.a
        for h in hashes:
            give(node, other, h)
        return hashes

    def start_indexer(self):
        command = [INDEXER, "--net", NET, "--node", str(self.a.dir), "--dir", str(WORK / "index"), "--port", str(INDEX),
                   "--node-rpc", f"http://127.0.0.1:{self.a.port}", "--block-timeout", "3153600000",
                   "--tx-timeout", "3153600000"]
        self.indexer = subprocess.Popen(command, stdout=open(WORK / "indexer.out", "a"),
                                        stderr=open(WORK / "indexer.err", "a"))
        (WORK / "indexer.pid").write_text(str(self.indexer.pid))

    def log_lines(self):
        text = (WORK / "indexer.err").read_text()
        new = text[self.log_at:]
        self.log_at = len(text)
        return [line for line in new.splitlines() if line]

    def agree(self, name, limit=90, **facts):
        """Waits until the indexer agrees with the node and says that its
        mempool is synced, and writes how long it took."""
        start = time.time()
        seen = want = None
        while time.time() - start < limit:
            try:
                want = node_view(self.a, self.addrs)
            except RpcError as e:
                self.write(name, took=None, node_error=e.args[0], health=health(), **facts)
                return None
            try:
                seen = indexer_view(self.addrs)
            except Exception:
                seen = None
            status, _ = health()
            if self.same(seen, want) and status == "synced":
                took = time.time() - start
                kept = sum(1 for t in want[1] if seen[1][t] != want[1][t])
                self.write(name, took=round(took, 2), health=status, mempool=len(want[1]), kept_times=kept, **facts)
                return took
            time.sleep(0.25)
        diff = {}
        if seen and want:
            diff = {"best": (seen[0], want[0]) if seen[0] != want[0] else None,
                    "only indexer": sorted(set(seen[1]) - set(want[1]))[:5],
                    "only node": sorted(set(want[1]) - set(seen[1]))[:5],
                    "times differ": [t for t in set(seen[1]) & set(want[1]) if seen[1][t] != want[1][t]][:5],
                    "unspent only indexer": sorted(seen[2] - want[2])[:5],
                    "unspent only node": sorted(want[2] - seen[2])[:5]}
        self.write(name, took=None, health=health(), diff=diff, **facts)
        self.failed = True
        return None

    def same(self, seen, want):
        """Whether the indexer agrees with the node: the same best block,
        unspent outputs and unconfirmed transactions, each at the node's
        second, or at the second that the indexer had before the node
        started again (`self.kept`): the node may give a transaction a
        later second when it starts again, and the indexer keeps its own."""
        if seen is None or want is None or seen[0] != want[0] or seen[2] != want[2] or set(seen[1]) != set(want[1]):
            return False
        return all(seen[1][t] == want[1][t] or self.kept.get(t) == seen[1][t] for t in want[1])

    def keep_times(self):
        """What the indexer has before the node stops."""
        self.kept.update(indexer_view(self.addrs)[1])

    def write(self, name, **facts):
        line = {"step": name, "time": time.strftime("%H:%M:%S"), **facts, "log": self.log_lines()}
        with open(WORK / "results.jsonl", "a") as f:
            f.write(json.dumps(line, default=str) + "\n")
        print(json.dumps({k: v for k, v in line.items() if k != "log"}, default=str), flush=True)
        for entry in line["log"]:
            print("    " + entry, flush=True)

    def spend_coin(self, fee, to):
        """A raw transaction that spends a confirmed coin of A's wallet whole."""
        coin = [c for c in self.a("listunspent", 1) if c["amount"] > 1 and c.get("spendable", True)][0]
        tx = self.a("createrawtransaction", [{"txid": coin["txid"], "vout": coin["vout"]}], {to: str(coin["amount"] - fee)})
        return coin, self.a("signrawtransactionwithwallet", tx)["hex"]

    def run(self):
        a, b = self.a, self.b
        # B's own coins, for its block of transactions never seen
        self.mine(b, 20, self.baddr)
        self.mine(a, 400)
        for _ in range(30):
            a("sendtoaddress", self.addr, "0.5")
        self.start_indexer()
        self.agree("indexer started on a mempool of 30", limit=300)

        a("sendtoaddress", self.addr, "1.0")
        self.agree("a transaction entered")
        self.mine(a, 1)
        self.agree("a block confirmed the mempool")

        coin, x_raw = self.spend_coin(D("0.001"), self.out)
        x = a("sendrawtransaction", x_raw)
        child_raw = a("createrawtransaction", [{"txid": x, "vout": 0}], {self.addr: str(coin["amount"] - D("0.002"))})
        a("sendrawtransaction", a("signrawtransactionwithwallet", child_raw)["hex"])
        y_raw = a("signrawtransactionwithwallet", a("createrawtransaction", [{"txid": coin["txid"], "vout": coin["vout"]}],
                                                    {self.out: str(coin["amount"] - D("0.003"))}))["hex"]
        self.agree("x and its child entered")
        if CORE:
            # Bitcoin Core replaces by fee whatever the signal
            a("sendrawtransaction", y_raw)
            self.agree("y replaced x and its child")
        else:
            refused = a.error_of("sendrawtransaction", y_raw)
            self.agree("y refused", refused=refused["message"])
        b("sendrawtransaction", y_raw)
        [by] = b("generatetoaddress", 1, self.baddr)
        give(b, a, by)
        self.agree("a block of B with y: x and its child left with no message")

        a("sendtoaddress", self.addr, "0.5")
        a("generatetoaddress", 1, self.addr)
        self.agree("t3 confirmed in b3")
        n1, n2 = b("generatetoaddress", 2, self.baddr)
        give(b, a, n1)
        give(b, a, n2)
        self.agree("reorganisation: n1 and n2 of B replace b3, t3 back in the mempool")
        a("invalidateblock", n2)
        self.agree("n2 invalidated: b3 again")
        a("reconsiderblock", n2)
        self.agree("n2 reconsidered")
        [z] = a("generatetoaddress", 1, self.addr)
        self.agree("z mined")
        a("invalidateblock", z)
        self.agree("z invalidated: a block only left the chain, with no hashblock")
        a("reconsiderblock", z)
        self.agree("z reconsidered")

        if not QUICK:
            self.never_seen()
            self.eviction()
        if not QUICK or GAP:
            self.gap("first")
            self.gap("second")
        if not QUICK:
            self.expiry()
        self.restart()
        if not QUICK or EXPIRED:
            self.expired()

    def never_seen(self):
        a, b = self.a, self.b
        catch_up(a, b)
        # 600 confirmed coins of B's own, one for each transaction
        mine = b.many([("getnewaddress", []) for _ in range(600)])
        b("sendmany", "", {address: "0.02" for address in mine})
        [fan] = b("generatetoaddress", 1, self.baddr)
        give(b, a, fan)
        self.agree("B's block of its 600 coins")
        b_coins = len(b("listunspent", 1))
        for _ in range(600):
            b("sendtoaddress", self.addr, "0.01")
        [block] = b("generatetoaddress", 1, self.baddr)
        give(b, a, block)
        self.agree("a block of 600 transactions that A never saw", coins=b_coins,
                   txs=len(b("getblock", block)["tx"]), best=a("getbestblockhash") == block)

    def eviction(self):
        a = self.a
        a("settxfee", "0.00001")
        low = [a("sendtoaddress", self.addr, "0.1") for _ in range(5)]
        self.agree("5 transactions at 1 sat/B")
        a("settxfee", "0.0002")
        others = {a("getnewaddress"): "0.001" for _ in range(60)}
        sends = 0
        while any(t in set(a("getrawmempool")) for t in low) and sends < 280:
            a("sendmany", "", {self.out: "0.001", **others})
            sends += 1
        info = a("getmempoolinfo")
        evicted = [t for t in low if t not in set(a("getrawmempool"))]
        self.agree("the mempool full: transactions at 1 sat/B evicted, with no message", sends=sends,
                   evicted=len(evicted), size=info["size"], usage=info["usage"])

    def gap(self, which):
        """Messages lost while the indexer is stopped: a block of 250
        transactions leaves the chain and joins it again 150 times, each time
        with a hashtx for each of its transactions as it leaves, as they
        return to the mempool, and as it joins: about 110,000 messages, where
        the node keeps 1,000 and the buffers of the socket many more. (A
        block at the tip that leaves takes out of the mempool the wallet's
        transactions of that height, whose lock time is the height: the
        mempool alone is not announced again.) /health is sampled every 20
        ms for 3 s after the indexer goes on and a new transaction shows the
        loss: its mempool sync should stay synced."""
        a = self.a
        for _ in range(250):
            a("sendtoaddress", self.out, "0.001")
        [block] = a("generatetoaddress", 1, self.addr)
        self.agree(f"{which} gap: a block of 250 transactions", txs=len(a("getblock", block)["tx"]))
        os.kill(self.indexer.pid, signal.SIGSTOP)
        try:
            for _ in range(150):
                a("invalidateblock", block)
                a("reconsiderblock", block)
            # Time for the node to send what it may still queue after the
            # calls return, while the indexer is stopped
            time.sleep(5)
        finally:
            os.kill(self.indexer.pid, signal.SIGCONT)
        # A lost message shows at the next message of its topic
        a("sendtoaddress", self.out, "0.001")
        seen, start = {}, time.time()
        while time.time() - start < 3:
            status = health()[0]
            seen[status] = seen.get(status, 0) + 1
            time.sleep(0.02)
        self.agree(f"{which} gap: the indexer stopped while the block left and joined the chain 150 times",
                   health_samples=seen)

    def expiry(self):
        a = self.a
        a("generatetoaddress", 1, self.addr)
        t4 = a("sendtoaddress", self.addr, "0.25")
        self.agree("t4 entered, mempool confirmed")
        a("setmocktime", int(time.time()) + 2 * 3600)
        for _ in range(100):
            if t4 not in a("getrawmempool"):
                break
            time.sleep(0.2)
        self.agree("clock 2 hours ahead: t4 expired, with no message", left=len(a("getrawmempool")))

    def restart(self):
        self.keep_times()
        self.a.stop()
        time.sleep(3)
        self.write("node stopped", health=health())
        self.a.start()
        if CORE:
            self.a("loadwallet", "w")
        self.agree("node started again")
        self.a("sendtoaddress", self.addr, "0.3")
        self.agree("a transaction after the restart")

    def expired(self):
        a = self.a
        self.keep_times()
        a.stop()
        expires = int(time.time()) + 75
        a.start("-expire=1", f"-upgrade2027activationtime={expires}")
        a("sendtoaddress", self.addr, "0.2")
        self.agree("node started with an expiry in 75 s")
        while time.time() < expires + 2:
            time.sleep(0.5)
        start = time.time()
        while time.time() - start < 60 and health()[0] == "synced":
            time.sleep(0.25)
        status, warnings = health()
        answers = get(f"/address/{self.addr}/transactions?limit=5")[0]
        self.write("node expired", took=round(time.time() - start, 2), health=status, warnings=warnings,
                   answers=answers, refused=a.error_of("getblockcount")["code"])
        self.keep_times()
        a.stop()
        a.start(f"-upgrade2027activationtime={expires}")
        self.agree("node started again with -expire=0")

    def stop_indexer(self):
        if self.indexer and self.indexer.poll() is None:
            self.indexer.send_signal(signal.SIGINT)
            try:
                self.indexer.wait(60)
            except subprocess.TimeoutExpired:
                self.indexer.kill()


trial = None
try:
    trial = Trial()
    trial.run()
finally:
    if trial:
        trial.stop_indexer()
    for node in NODES:
        node.stop()
sys.exit(1 if trial.failed else 0)
