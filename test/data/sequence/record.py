# Starts a regtest node with the sequence channel, records its messages, and
# makes each case of the mempool: add, mine, replace, conflict in a block,
# reorganisation. Prints the RPC answers needed beside the messages.
import base64, http.client, json, os, subprocess, sys, time

D = sys.argv[1]
RPC, P2P, ZMQ = 41001, 41002, 41003
os.makedirs(D, exist_ok=True)


def rpc(method, *params, wallet=None):
    cookie = open(f"{D}/regtest/.cookie").read().strip()
    c = http.client.HTTPConnection("127.0.0.1", RPC, timeout=60)
    body = json.dumps({"jsonrpc": "1.0", "id": 0, "method": method, "params": list(params)})
    h = {"Authorization": "Basic " + base64.b64encode(cookie.encode()).decode()}
    c.request("POST", f"/wallet/{wallet}" if wallet else "/", body, h)
    r = c.getresponse()
    a = json.loads(r.read())
    if a.get("error"):
        raise RuntimeError(f"{method}: {a['error']}")
    return a["result"]


node = subprocess.Popen(["bitcoind", "-regtest", f"-datadir={D}", f"-rpcport={RPC}", f"-port={P2P}", "-bind=127.0.0.1",
                         f"-zmqpubsequence=tcp://127.0.0.1:{ZMQ}", "-listenonion=0", "-dnsseed=0", "-fixedseeds=0",
                         "-connect=0", "-fallbackfee=0.0002", "-printtoconsole=0"], stdout=subprocess.DEVNULL)
for _ in range(100):
    try:
        rpc("getblockcount"); break
    except Exception:
        time.sleep(0.2)
rec = subprocess.Popen([sys.executable, "zmtp_record.py", "127.0.0.1", str(ZMQ), "sequence", f"{D}/messages.jsonl"])
time.sleep(1)
log = open(f"{D}/steps.jsonl", "w")


def step(name, **facts):
    log.write(json.dumps({"step": name, "time": time.time(), **facts}) + "\n"); log.flush()
    time.sleep(0.5)


try:
    rpc("createwallet", "w")
    a = rpc("getnewaddress", wallet="w")
    rpc("generatetoaddress", 101, a)
    step("mined 101")
    t1 = rpc("sendtoaddress", a, "1.0", wallet="w")
    step("sent t1", txid=t1, mempool=rpc("getrawmempool", False, True))
    c1 = rpc("sendtoaddress", a, "2.0", "", "", False, True, wallet="w")
    child = rpc("sendtoaddress", a, "1.5", wallet="w")
    step("sent c1 and child", c1=c1, child=child, mempool=rpc("getrawmempool", False, True), entry=rpc("getmempoolentry", c1))
    b = rpc("generatetoaddress", 1, a)
    step("mined block", block=b, mempool=rpc("getrawmempool", False, True))
    r1 = rpc("sendtoaddress", a, "3.0", wallet="w")
    step("sent r1", txid=r1)
    r2 = rpc("bumpfee", r1, wallet="w")["txid"]
    step("bumped r1", txid=r2, mempool=rpc("getrawmempool", False, True))
    # A conflict in a block: x in the mempool, y in a block spends the same coin
    u = [c for c in rpc("listunspent", 1, 9999, wallet="w") if c["amount"] > 10][0]
    out = rpc("getnewaddress", wallet="w")
    raw = rpc("createrawtransaction", [{"txid": u["txid"], "vout": u["vout"]}], [{out: f"{u['amount'] - 0.001:.8f}"}])
    x = rpc("sendrawtransaction", rpc("signrawtransactionwithwallet", raw, wallet="w")["hex"])
    xchild = rpc("sendtoaddress", out, "1.0", wallet="w")
    raw2 = rpc("createrawtransaction", [{"txid": u["txid"], "vout": u["vout"]}], [{out: f"{u['amount'] - 0.002:.8f}"}])
    y = rpc("signrawtransactionwithwallet", raw2, wallet="w")["hex"]
    step("sent x and its child", x=x, child=xchild, mempool=rpc("getrawmempool", False, True))
    blk = rpc("generateblock", a, [y])
    step("mined y in a block", block=blk, mempool=rpc("getrawmempool", False, True))
    # A reorganisation: a tx in a block that leaves the chain
    t3 = rpc("sendtoaddress", a, "4.0", wallet="w")
    b3 = rpc("generatetoaddress", 1, a)[0]
    step("mined t3", txid=t3, block=b3)
    rpc("invalidateblock", b3)
    step("invalidated", block=b3, mempool=rpc("getrawmempool", False, True), best=rpc("getbestblockhash"))
    rpc("setmocktime", int(time.time()) + 5)
    n1 = rpc("generatetoaddress", 1, rpc("getnewaddress", wallet="w"))[0]
    step("mined n1 at the height of b3", block=n1, mempool=rpc("getrawmempool", False, True))
    rpc("reconsiderblock", b3)
    step("reconsidered b3", best=rpc("getbestblockhash"), tips=rpc("getchaintips"))
    t4 = rpc("sendtoaddress", a, "0.5", wallet="w")
    step("sent t4", txid=t4)
    rpc("preciousblock", b3)
    step("precious b3", best=rpc("getbestblockhash"), mempool=rpc("getrawmempool", False, True))
finally:
    time.sleep(1)
    rec.terminate()
    rpc("stop")
    node.wait(60)
