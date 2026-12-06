# A trial of haskoin-wallet (hw) against the indexer, then against
# haskoin-store, on the regtest node of a run of store_compare.py: what a
# user of hw sees when the indexer answers in the place of haskoin-store.
#
#   python3 -I bench/check/hw_trial.py WORK --hw BIN [--chain btc|bch]
#       [--ports FIRST] [--image IMAGE]
#
# WORK is the folder of a run of store_compare.py with --keep, whose node,
# haskoin-store and indexer still run, on the ports FIRST (the node's RPC),
# FIRST + 3 (haskoin-store) and FIRST + 4 (the indexer); FIRST is 39201 by
# default, as there. --chain is the chain of that run. BIN is the program
# hw, which runs in the image IMAGE (localhost/hw-regtest-services by
# default) with a folder of WORK as its home: hw keeps everything in ~/.hw
# and has no option for another folder.
#
# The trial makes a throwaway wallet of hw, which the indexer alone serves,
# and checks each step in hw's own answers (--json):
#
# 1. hw syncs, then receives a payment: unconfirmed, then confirmed;
# 2. hw sends a payment, which it publishes through the indexer: the node
#    has it, and hw sees its change, unconfirmed then confirmed;
# 3. a reorganisation takes that block out of the chain: hw sees its
#    payment unconfirmed again, then confirmed in the block that replaces
#    it;
# 4. on Bitcoin Cash, an output with tokens pays the wallet: hw must see
#    that it holds tokens, from the byte 0xef that starts its pkscript in
#    the indexer's answer, lock it, refuse to spend it, and leave it out
#    of a payment of all the coins;
# 5. the same wallet in a second home, synced against haskoin-store: the
#    same balance, transactions and coins as the first.
#
# The node pays the wallet and mines from a wallet of its own,
# hw-trial-funds, with generatetoaddress, and keeps the payment of step 3
# out of its blocks with prioritisetransaction: Bitcoin Cash Node has no
# generateblock. After the trial, the node is ahead of the miner of a run
# of Bitcoin Cash: the run can no longer be used with --reuse.
#
# The mnemonic stays in the memory of the script: hw gets it on its
# standard input, and the sheets that hw writes of it are deleted at
# once. Every text of hw that the script prints has its words taken out.
import base64, decimal, http.client, json, math, os, re, shutil, subprocess, sys, time

args = sys.argv[1:]
if not args or args[0].startswith("-"):
    sys.exit("usage: hw_trial.py WORK --hw BIN [--chain btc|bch] [--ports FIRST] [--image IMAGE]")
WORK = os.path.abspath(args[0])


def option(name, default=None):
    return args[args.index(name) + 1] if name in args else default


HW = os.path.abspath(option("--hw") or sys.exit("give --hw BIN"))
CHAIN = option("--chain", "btc")
IMAGE = option("--image", "localhost/hw-regtest-services")
FIRST = int(option("--ports", "39201"))
RPC, STORE, INDEX = FIRST, FIRST + 3, FIRST + 4
CASH = CHAIN == "bch"
NET = "bchreg" if CASH else "btcreg"
FUNDS = "hw-trial-funds"
secret = []  # the words of the mnemonic, kept out of everything printed
checked = []  # the steps that passed


def rpc(method, *params, wallet=None):
    cookie = open(f"{WORK}/node/regtest/.cookie").read().strip()
    connection = http.client.HTTPConnection("127.0.0.1", RPC, timeout=600)
    body = json.dumps({"jsonrpc": "1.0", "id": 0, "method": method, "params": list(params)}, default=str)
    headers = {"Authorization": "Basic " + base64.b64encode(cookie.encode()).decode()}
    connection.request("POST", f"/wallet/{wallet}" if wallet else "/", body, headers)
    answer = json.loads(connection.getresponse().read(), parse_float=decimal.Decimal)
    if answer.get("error"):
        raise RuntimeError(f"{method}: {answer['error']}")
    return answer["result"]


def served(port, target):
    """The JSON answer of a server, or None."""
    try:
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
        connection.request("GET", target)
        response = connection.getresponse()
        return json.loads(response.read()) if response.status == 200 else None
    except OSError:
        return None


def hidden(text):
    """A text of hw without the words of the mnemonic."""
    for word in secret:
        text = re.sub(rf"\b{word}\b", "*", text)
    return text


def fail(step, text):
    sys.exit(f"failed: {step}: {hidden(str(text))}")


def expect(step, seen, wanted):
    """A check of a step: what hw shows against what it should show."""
    if seen != wanted:
        fail(step, f"hw shows {seen}, and should show {wanted}")
    checked.append(step)
    print(f"ok: {step}", flush=True)


# ---------------------------------------------------------------- hw


class Wallet:
    """A home of hw in WORK, whose settings name one server."""

    def __init__(self, name, port):
        self.name, self.home = name, f"{WORK}/{name}"
        if os.path.exists(self.home):
            shutil.rmtree(self.home)
        os.makedirs(f"{self.home}/.hw")
        with open(f"{self.home}/.hw/config.toml", "w") as config:
            config.write(f'version = 1\nhost-{NET} = "http://127.0.0.1:{port}/"\ndefault-network = "{NET}"\n'
                         f'shown-networks = ["{NET}"]\ndefault-type = "bip44"\njournal = false\n')

    def run(self, *command, stdin=""):
        """The exit status, the output and the messages of a command of hw."""
        done = subprocess.run(["podman", "run", "--rm", "-i", "--network=host", "--entrypoint", "/usr/local/bin/hw",
                               "-v", f"{HW}:/usr/local/bin/hw:ro", "-v", f"{self.home}:/root", IMAGE, *command],
                              input=stdin, capture_output=True, text=True)
        return done.returncode, done.stdout, done.stderr

    def json(self, *command, stdin=""):
        """The answer of a command of hw in JSON, or the end of the trial."""
        status, out, err = self.run("--json", *command, stdin=stdin)
        if status != 0:
            fail(f"hw {command[0]} in {self.name}", out + err)
        return json.loads(out)

    def signed(self, *command):
        """A command of hw that signs, given the mnemonic and no passphrase."""
        return self.json(*command, stdin=" ".join(secret) + "\n\n")

    def new(self):
        """A new mnemonic and its wallet, with no passphrase."""
        status, out, err = self.run("newportfolio", "--one-line", stdin="\n\n")
        shutil.rmtree(f"{self.home}/.hw/mnemonic-sheets", ignore_errors=True)
        words = next((line.split() for line in out.splitlines()
                      if len(line.split()) == 12 and all(w.isalpha() and w.islower() for w in line.split())), None)
        if status != 0 or words is None:
            fail("hw newportfolio", "no mnemonic")
        secret.extend(words)

    def existing(self):
        """The wallet of the mnemonic of the trial, which hw asks twice."""
        words = " ".join(secret) + "\n"
        status, out, err = self.run("newportfolio", "--existing", stdin=words + words + "\n\n")
        shutil.rmtree(f"{self.home}/.hw/mnemonic-sheets", ignore_errors=True)
        if status != 0:
            fail(f"hw newportfolio --existing in {self.name}", out + err)

    def sync(self):
        """The result of a sync: the balance, the best height, the values
        of the new coins with tokens."""
        [result] = self.json("sync")["syncres"]
        return result

    def balance(self):
        """Confirmed, unconfirmed and spendable satoshis, and coins."""
        b = self.sync()["balance"]
        return {"confirmed": b["confirmed"], "unconfirmed": b["unconfirmed"], "spendable": b["spendable"], "coins": b["coins"]}

    def receive(self):
        return self.json("receive")["address"]["address"]

    def coins(self):
        [group] = self.json("coins", "--verbose")["groups"]
        return group["coins"]

    def txs(self):
        [group] = self.json("txs", "--verbose")["groups"]
        return group["txs"]

    def tx(self, txid):
        """A transaction of the wallet, after a sync."""
        self.sync()
        return next((tx for tx in self.txs() if tx["txid"] == txid), None)


def height_of(tx):
    """The height of the block of a transaction of hw, or "mempool"."""
    return tx["block"].get("height", "mempool")


# ---------------------------------------------------------------- the node


def wait_until_served(txid=None, state=None, ports=(INDEX, STORE)):
    """Waits until each server has the node's best block, and a transaction
    in the state asked: "mempool", or the height of its block; and has its
    mempool, which hw asks in /health before a sync. haskoin-store reads
    the mempool of its node again when the chain moves by more than two
    blocks at once, and waits 20 seconds for its peers to send it."""
    for port in ports:
        for _ in range(900):
            best = rpc("getbestblockhash")
            block = served(port, "/block/best?notx=true")
            loading = (served(port, "/health") or {}).get("mempool", {}).get("sync") == "syncing"
            if block and block["hash"] == best and not loading:
                found = served(port, f"/transactions?txids={txid}") if txid else None
                if txid is None or found and (state is None or found[0]["block"].get("height", "mempool") == state):
                    break
            time.sleep(0.2)
        else:
            fail("wait", f"the server on port {port} does not have the node's best block" + (f", nor {txid} at {state}" if txid else ""))


def mine(count=1):
    hashes = rpc("generatetoaddress", count, rpc("getnewaddress", wallet=FUNDS))
    wait_until_served()
    return hashes


def fee_rate():
    """The satoshis a byte that hw pays: one above the least of the node."""
    least = rpc("getmempoolinfo")["mempoolminfee"]  # in coins a kB
    return str(math.ceil(least * 10**8 / 1000) + 1)


def funds():
    """The node's wallet of the trial, with mature coins."""
    if FUNDS not in rpc("listwallets"):
        try:
            rpc("loadwallet", FUNDS)
        except RuntimeError:
            rpc("createwallet", FUNDS)
    mine(101)


def pay(address, coins):
    txid = rpc("sendtoaddress", address, coins, wallet=FUNDS)
    wait_until_served(txid, "mempool")
    return txid


def pay_tokens(address):
    """A new category of 1,000 fungible tokens on an output of 10,000
    satoshis to the address."""
    coin = next(c for c in rpc("listunspent", 100, wallet=FUNDS) if c["vout"] == 0)
    change = rpc("getrawchangeaddress", wallet=FUNDS)
    outputs = [{address: {"amount": "0.0001", "tokenData": {"category": coin["txid"], "amount": "1000"}}},
               {change: str(coin["amount"] - decimal.Decimal("0.00011"))}]
    raw = rpc("createrawtransaction", [{"txid": coin["txid"], "vout": 0}], outputs)
    txid = rpc("sendrawtransaction", rpc("signrawtransactionwithwallet", raw, wallet=FUNDS)["hex"])
    wait_until_served(txid, "mempool")
    return txid


# ---------------------------------------------------------------- the steps


def receive(index):
    """1. A payment of 1.5 coins, unconfirmed then confirmed."""
    expect("a new wallet syncs with nothing", index.balance(), {"confirmed": 0, "unconfirmed": 0, "spendable": 0, "coins": 0})
    paid = pay(index.receive(), "1.5")
    expect("a payment is unconfirmed", index.balance(), {"confirmed": 0, "unconfirmed": 150_000_000, "spendable": 0, "coins": 1})
    mine()
    expect("the payment is confirmed", index.balance(), {"confirmed": 150_000_000, "unconfirmed": 0, "spendable": 150_000_000, "coins": 1})
    return paid


def send(index, rate):
    """2. A payment of 0.4 coins to the node, published by the indexer."""
    answer = index.signed("send", f"{rpc('getnewaddress', wallet=FUNDS)}:0.4", "--fee-rate", rate, "--yes")
    sent, fee = answer["tx"]["txid"], answer["tx"]["fee"]
    [change] = answer["tx"]["myoutputs"].values()
    expect("the node has the payment that hw sent through the indexer", sent in rpc("getrawmempool"), True)
    wait_until_served(sent, "mempool")
    left = 150_000_000 - 40_000_000 - fee  # 1.5 coins, less 0.4 and the fee
    expect("the change is what is left", change["value"], left)
    expect("the change is unconfirmed", index.balance(), {"confirmed": 0, "unconfirmed": left, "spendable": left, "coins": 1})
    [block] = mine()
    height = rpc("getblockheader", block)["height"]
    expect("the change is confirmed", index.balance(), {"confirmed": left, "unconfirmed": 0, "spendable": left, "coins": 1})
    expect("the payment is in its block", height_of(index.tx(sent)), height)
    return sent, block, height, left


def reorganise(index, sent, block, height, left):
    """3. Two blocks without the payment replace the one that held it."""
    rpc("invalidateblock", block)
    rpc("prioritisetransaction", sent, 0, -10**8)  # out of the next blocks
    mine(2)
    expect("the node has the payment back in its mempool", sent in rpc("getrawmempool"), True)
    wait_until_served(sent, "mempool")
    expect("after the reorganisation, the payment is unconfirmed", height_of(index.tx(sent)), "mempool")
    expect("after the reorganisation, the change is unconfirmed", index.balance(),
           {"confirmed": 0, "unconfirmed": left, "spendable": left, "coins": 1})
    rpc("prioritisetransaction", sent, 0, 10**8)
    mine()
    wait_until_served(sent, height + 2)
    expect("the payment is in the block that replaces its first", height_of(index.tx(sent)), height + 2)
    expect("the change is confirmed again", index.balance(), {"confirmed": left, "unconfirmed": 0, "spendable": left, "coins": 1})


def tokens(index, rate, left):
    """4. An output with tokens: hw sees it, locks it, and spends it never."""
    address = index.receive()
    paid = pay_tokens(address)
    mine()
    [unspent] = served(INDEX, f"/address/unspent?addresses={address}")
    expect("the indexer gives the pkscript of the output with its prefix of tokens", unspent["pkscript"][:2], "ef")
    expect("hw counts the coin with tokens as new, at its 10,000 satoshis", index.sync()["tokencoins"], [10_000])
    coin = next(c for c in index.coins() if c["outpoint"]["txid"] == paid)
    expect("hw locks the coin with tokens", (coin["spendable"], coin["lock"] is not None or coin["lockedby"] is not None), (False, True))
    # 10,000 satoshis more, which hw cannot spend
    expect("the balance counts the coin with tokens, which is not spendable", index.balance(),
           {"confirmed": left + 10_000, "unconfirmed": 0, "spendable": left, "coins": 2})
    status, out, err = index.run("--json", "send", f"{rpc('getnewaddress', wallet=FUNDS)}:0.00005", "--coin", f"{paid}:0",
                                 "--fee-rate", rate, "--yes", stdin=" ".join(secret) + "\n\n")
    expect("hw refuses to spend the coin with tokens", status != 0, True)
    print(f"   hw says: {hidden(json.loads(out)['error'] if out.startswith('{') else err.strip())}")
    answer = index.signed("sendall", rpc("getnewaddress", wallet=FUNDS), "--fee-rate", rate, "--yes")
    spent = [(o["txid"], o["index"]) for entry in answer["tx"]["myinputs"].values() for o in entry["outpoints"]]
    expect("a payment of all the coins spends the one plain coin, and leaves the coin with tokens out",
           (len(spent), (paid, 0) in spent), (1, False))
    mine()
    expect("the node still has the coin with tokens", rpc("gettxout", paid, 0) is not None, True)
    expect("hw is left with the coin with tokens", [(c["outpoint"]["txid"], c["outpoint"]["index"]) for c in index.coins()], [(paid, 0)])


# What hw keeps of its own, which a second home has not: its pending
# transaction, the times it made them, its labels
LOCAL = {"pending", "created", "label", "txlabel", "addresslabel"}


def plain(value):
    if isinstance(value, dict):
        return {k: plain(v) for k, v in value.items() if k not in LOCAL}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def differences(a, b, path="$"):
    if isinstance(a, dict) and isinstance(b, dict):
        return [d for k in sorted(set(a) | set(b)) for d in differences(a.get(k), b.get(k), f"{path}.{k}")]
    if isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        return [d for i, (x, y) in enumerate(zip(a, b)) for d in differences(x, y, f"{path}[{i}]")]
    return [] if a == b else [f"{path}: {json.dumps(a)[:160]} against {json.dumps(b)[:160]}"]


def against_store(index):
    """5. The same wallet, synced against haskoin-store."""
    wait_until_served()
    store = Wallet("hw-store", STORE)
    store.existing()
    for name, of in [("balance", Wallet.balance), ("transactions", Wallet.txs), ("coins", Wallet.coins)]:
        found = differences(plain(of(index)), plain(of(store)))
        for line in found[:20]:
            print(f"   {name}, the indexer against haskoin-store: {line}")
        expect(f"hw sees the same {name} through haskoin-store", len(found), 0)


def main():
    rate = fee_rate()
    index = Wallet("hw-index", INDEX)
    index.new()
    funds()
    receive(index)
    sent, block, height, left = send(index, rate)
    reorganise(index, sent, block, height, left)
    if CASH:
        tokens(index, rate, left)
    against_store(index)
    print(f"hw trial on {NET}: {len(checked)} checks passed", flush=True)


if __name__ == "__main__":
    main()
