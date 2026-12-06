# Starts two regtest nodes of Bitcoin Cash Node and records every ZeroMQ
# message of the first while the script makes each change of the mempool and
# of the chain that the indexer follows: add, confirm, a double spend refused,
# a block that conflicts with the mempool, a reorganisation, invalidateblock,
# expiry. The second node only makes the blocks that the first must receive
# from elsewhere. Writes the RPC answers of each step beside the messages.
#
#     python3 -B record.py BITCOIND SCRATCH
import base64, decimal, http.client, json, os, pathlib, socket, subprocess, sys, time

BITCOIND, D = sys.argv[1], pathlib.Path(sys.argv[2])
SUBSCRIBER = pathlib.Path(__file__).resolve().parent.parent / "sequence" / "zmtp_record.py"
TOPICS = ["hashblock", "hashtx", "rawblock", "rawtx", "hashds", "rawds"]
CALLS = []  # (node, method, time of the answer) of each call since the last step


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class RpcError(Exception):
    pass


class Node:
    def __init__(self, name, *options):
        self.name, self.dir, self.port = name, D / name, free_port()
        self.dir.mkdir(parents=True)
        command = [BITCOIND, "-regtest", f"-datadir={self.dir}", f"-rpcport={self.port}", "-listen=0", "-connect=0",
                   "-dnsseed=0", "-expire=0", "-printtoconsole=0", *options]
        self.process = subprocess.Popen(command, stdout=subprocess.DEVNULL)
        for _ in range(300):
            try:
                self("getblockcount")
                return
            except (OSError, RpcError):
                time.sleep(0.2)
        raise RuntimeError(f"{name} did not start")

    def raw(self, body):
        cookie = (self.dir / "regtest" / ".cookie").read_bytes()
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=60)
        c.request("POST", "/", json.dumps(body, default=str), {"Authorization": "Basic " + base64.b64encode(cookie).decode()})
        return json.loads(c.getresponse().read(), parse_float=decimal.Decimal)

    def __call__(self, method, *params):
        a = self.raw({"jsonrpc": "1.0", "id": 0, "method": method, "params": list(params)})
        CALLS.append((self.name, method, time.time()))
        if a.get("error"):
            raise RpcError(a["error"])
        return a["result"]

    def error_of(self, method, *params):
        """The error of a call that must fail."""
        try:
            self(method, *params)
        except RpcError as e:
            return e.args[0]
        raise RuntimeError(f"{method} did not fail")

    def stop(self):
        if self.process.poll() is None:
            self("stop")
            self.process.wait(60)


def give(source, target, block_hash):
    """Give `target` a block of `source`, as a peer would."""
    answer = target("submitblock", source("getblock", block_hash, 0))
    if answer not in (None, "inconclusive"):  # inconclusive: stored, not connected
        raise RuntimeError(f"submitblock: {answer}")


def views(node, *txids):
    """What the node says of its mempool."""
    seen = {"getrawmempool": node("getrawmempool"), "getrawmempool true": node("getrawmempool", True),
            "getmempoolinfo": node("getmempoolinfo")}
    for txid in txids:
        try:
            seen[f"getmempoolentry {txid}"] = node("getmempoolentry", txid)
        except RpcError as e:
            seen[f"getmempoolentry {txid}"] = {"error": e.args[0]}
    return seen


D.mkdir(parents=True)
zmq = f"tcp://127.0.0.1:{free_port()}"
a_node = b_node = recorder = None
try:
    # A is the node the indexer would follow. Every topic on one address.
    a_node = Node("a", *(f"-zmqpub{topic}={zmq}" for topic in TOPICS), "-mempoolexpiry=1", "-mempoolexpirytaskperiod=0")
    b_node = Node("b", "-disablewallet")
    log = open(D / "steps.jsonl", "w")

    def step(name, **facts):
        log.write(json.dumps({"step": name, "time": time.time(), **facts, "calls": CALLS}, default=str) + "\n")
        log.flush()
        CALLS.clear()
        time.sleep(0.5)

    a = a_node("getnewaddress")
    for h in a_node("generatetoaddress", 101, a):
        give(a_node, b_node, h)
    recorder = subprocess.Popen([sys.executable, "-B", str(SUBSCRIBER), "127.0.0.1", zmq.rsplit(":", 1)[1], "",
                                 str(D / "messages.jsonl")])
    time.sleep(1)
    step("mined 101 and subscribed", height=a_node("getblockcount"), notifications=a_node("getzmqnotifications"),
         version=a_node("getnetworkinfo")["subversion"], **views(a_node))

    t1 = a_node("sendtoaddress", a, "1.0")
    step("sent t1", txid=t1, **views(a_node, t1),
         getrawmempool_false_true=a_node.error_of("getrawmempool", False, True))
    c1 = a_node("sendtoaddress", a, "2.0")
    child = a_node("sendtoaddress", a, "1.5")
    step("sent c1 and child", c1=c1, child=child, **views(a_node, c1, child))

    [b1] = a_node("generatetoaddress", 1, a)
    give(a_node, b_node, b1)
    step("mined b1", block=b1, txids=a_node("getblock", b1)["tx"], **views(a_node))

    # A double spend: x enters the mempool, y spends the same coin and is refused.
    u = [c for c in a_node("listunspent", 1) if c["amount"] > 10][0]
    out = a_node("getnewaddress")

    def spend(amount, fee):
        tx = a_node("createrawtransaction", [{"txid": u["txid"], "vout": u["vout"]}], {out: str(amount - fee)})
        return a_node("signrawtransactionwithwallet", tx)["hex"]

    x = a_node("sendrawtransaction", spend(u["amount"], decimal.Decimal("0.001")))
    raw_child = a_node("createrawtransaction", [{"txid": x, "vout": 0}], {a: str(u["amount"] - decimal.Decimal("0.002"))})
    xchild = a_node("sendrawtransaction", a_node("signrawtransactionwithwallet", raw_child)["hex"])
    step("sent x and its child", x=x, child=xchild, **views(a_node, x, xchild))
    y = spend(u["amount"], decimal.Decimal("0.003"))
    step("refused y, which spends the coin of x", error=a_node.error_of("sendrawtransaction", y), **views(a_node, x))

    # B confirms y, and A receives that block: x and its child leave A's mempool.
    b_node("sendrawtransaction", y)
    [by] = b_node("generatetoaddress", 1, a)
    give(b_node, a_node, by)
    step("received a block with y", block=by, txids=b_node("getblock", by)["tx"], best=a_node("getbestblockhash"),
         **views(a_node, x, xchild))

    # A reorganisation: t3 is confirmed in b3, then B's longer branch replaces b3.
    t3 = a_node("sendtoaddress", a, "0.5")
    [b3] = a_node("generatetoaddress", 1, a)
    step("mined t3 in b3", txid=t3, block=b3, txids=a_node("getblock", b3)["tx"])
    n1, n2 = b_node("generatetoaddress", 2, a)
    give(b_node, a_node, n1)
    step("received n1, as much work as b3", block=n1, best=a_node("getbestblockhash"))
    give(b_node, a_node, n2)
    step("received n2: n1 and n2 replace b3", block=n2, best=a_node("getbestblockhash"),
         tips=a_node("getchaintips"), **views(a_node, t3))

    a_node("invalidateblock", n2)
    step("invalidated n2", best=a_node("getbestblockhash"), **views(a_node))
    a_node("reconsiderblock", n2)
    step("reconsidered n2", best=a_node("getbestblockhash"), **views(a_node))

    # Expiry: the clock of A moves 2 hours ahead; -mempoolexpiry=1 is one hour.
    t4 = a_node("sendtoaddress", a, "0.25")
    step("sent t4", txid=t4, **views(a_node, t3, t4))
    a_node("setmocktime", int(time.time()) + 2 * 3600)
    for _ in range(50):
        if not a_node("getrawmempool"):
            break
        time.sleep(0.2)
    step("clock 2 hours ahead: the mempool expired", **views(a_node, t3, t4))
finally:
    time.sleep(1)
    if recorder:
        recorder.terminate()
    for node in (a_node, b_node):
        if node:
            node.stop()
