# A trial of haskoin-wallet (hw) against the indexer, then against
# haskoin-store, on the regtest node of a run of store_compare.py: what a
# user of hw sees when the indexer answers in the place of haskoin-store.
#
#   python3 -I bench/check/hw_trial.py WORK --hw BIN [--chain btc|bch]
#       [--ports FIRST] [--image IMAGE] [--wallet-mode INDEXER [--pruned]]
#       [--names PREFIX]
#
# WORK is the folder of a run of store_compare.py with --keep, whose node,
# haskoin-store and indexer still run, on the ports FIRST (the node's RPC),
# FIRST + 3 (haskoin-store) and FIRST + 4 (the indexer); FIRST is 39201 by
# default, as there. --chain is the chain of that run. BIN is the program
# hw, which runs in the image IMAGE (localhost/hw-regtest-services by
# default) with a folder of WORK as its home: hw keeps everything in ~/.hw
# and has no option for another folder. Each command of hw runs in a
# container of its own, named PREFIX-FIRST-N for its count N, with the
# prefix hw-trial by default.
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
# With --wallet-mode, INDEXER is the program haskoin-indexer, and wallet
# mode serves hw in the place of the whole index. hw writes its accounts
# with exportwallet, and the trial starts INDEXER with --wallet on them,
# with --node on the trial's node, which store_compare.py starts with its
# REST interface, on the port FIRST + 7 and the folder WORK/wallet-index.
# The trial then also:
#
# - stops wallet mode by SIGTERM while a payment to the wallet is in the
#   mempool, mines its block, and starts wallet mode again: hw sees the
#   payment confirmed;
# - on Bitcoin, pays the wallet with a transaction that the node then
#   replaces with a higher fee (Bitcoin Cash has no replacement): hw sees
#   the second and not the first;
# - asks wallet mode and the whole index the balances, the transactions
#   and the coins of every address that hw gave out, and the wallet's
#   transactions: the same JSON from both;
# - starts wallet mode again with --new-sync, which reads the
#   whole chain again in its folder: hw shows the same balance,
#   transactions and coins after it as before, and wallet mode gives the
#   answers of the whole index again;
# - adds a second portfolio of the wallet, which a block paid that wallet
#   mode folds before it follows the portfolio: wallet mode says in its
#   question that it refuses the addresses of that block; hw syncs the
#   first portfolio, says that the network of the second is not synced,
#   and syncs a home of the first alone as before. After a new first
#   sync, hw sees the payment, and wallet mode gives the answers of the
#   whole index again.
#
# With --pruned, on Bitcoin only, the trial starts a second node of
# Bitcoin Core in WORK/pruned, with -prune=1 and -fastprune, which takes
# the blocks and the transactions of the first through its network, on
# the ports FIRST + 8 (RPC) and FIRST + 9 (ZeroMQ); wallet mode follows
# that node and prunes it. The bitcoind of the PATH runs it.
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
import base64, decimal, http.client, json, math, os, re, shutil, signal, subprocess, sys, time

args = sys.argv[1:]
if not args or args[0].startswith("-"):
    sys.exit("usage: hw_trial.py WORK --hw BIN [--chain btc|bch] [--ports FIRST] [--image IMAGE] [--wallet-mode INDEXER [--pruned]]")
WORK = os.path.abspath(args[0])


def option(name, default=None):
    return args[args.index(name) + 1] if name in args else default


HW = os.path.abspath(option("--hw") or sys.exit("give --hw BIN"))
CHAIN = option("--chain", "btc")
IMAGE = option("--image", "localhost/hw-regtest-services")
FIRST = int(option("--ports", "39201"))
NAMES = option("--names", "hw-trial")
RPC, P2P, STORE, INDEX = FIRST, FIRST + 1, FIRST + 3, FIRST + 4
WALLET, PRUNED_RPC, PRUNED_ZMQ = FIRST + 7, FIRST + 8, FIRST + 9
CASH = CHAIN == "bch"
INDEXER = option("--wallet-mode") and os.path.abspath(option("--wallet-mode"))
PRUNED = "--pruned" in args
if PRUNED and (CASH or not INDEXER):
    sys.exit("--pruned is for wallet mode on Bitcoin: give --wallet-mode INDEXER, and no --chain bch")
# The servers that the trial waits for: those that run
servers = [INDEX, STORE]
NET = "bchreg" if CASH else "btcreg"
FUNDS = "hw-trial-funds"
secret = []  # the words of the mnemonic, kept out of everything printed
runs = []  # one item for each command of hw, which names its container
checked = []  # the steps that passed


def rpc(method, *params, wallet=None, node=(RPC, "node")):
    """A call of the RPC of the trial's node, or of another node of WORK:
    its port and its folder."""
    port, folder = node
    cookie = open(f"{WORK}/{folder}/regtest/.cookie").read().strip()
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=600)
    body = json.dumps({"jsonrpc": "1.0", "id": 0, "method": method, "params": list(params)}, default=str)
    headers = {"Authorization": "Basic " + base64.b64encode(cookie.encode()).decode()}
    connection.request("POST", f"/wallet/{wallet}" if wallet else "/", body, headers)
    answer = json.loads(connection.getresponse().read(), parse_float=decimal.Decimal)
    if answer.get("error"):
        raise RuntimeError(f"{method}: {answer['error']}")
    return answer["result"]


def asked(port, target):
    """The status and the bytes of the answer of a server, or None."""
    try:
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
        connection.request("GET", target)
        response = connection.getresponse()
        return response.status, response.read()
    except OSError:
        return None


def served(port, target):
    """The JSON answer of a server, or None."""
    answer = asked(port, target)
    return json.loads(answer[1]) if answer and answer[0] == 200 else None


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
        self.name, self.home, self.port = name, f"{WORK}/{name}", port
        if os.path.exists(self.home):
            shutil.rmtree(self.home)
        os.makedirs(f"{self.home}/.hw")
        with open(f"{self.home}/.hw/config.toml", "w") as config:
            config.write(f'version = 1\nhost-{NET} = "http://127.0.0.1:{port}/"\ndefault-network = "{NET}"\n'
                         f'shown-networks = ["{NET}"]\ndefault-type = "bip44"\njournal = false\n')

    def run(self, *command, stdin=""):
        """The exit status, the output and the messages of a command of hw."""
        runs.append(None)
        done = subprocess.run(["podman", "run", "--rm", "-i", "--name", f"{NAMES}-{FIRST}-{len(runs)}", "--network=host", "--entrypoint", "/usr/local/bin/hw",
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


def wait_until_served(txid=None, state=None, ports=None):
    """Waits until each server has the node's best block, and a transaction
    in the state asked: "mempool", or the height of its block; and has its
    mempool, which hw asks in /health before a sync. haskoin-store reads
    the mempool of its node again when the chain moves by more than two
    blocks at once, and waits 20 seconds for its peers to send it. Wallet
    mode, just started, may have the node's best block before it has read
    the node's mempool, which hw refuses: its mempool is not yet synced.
    Until its first sync, or a new one, has ended, it refuses every
    question about transactions, and says so: a moment after /health
    is well, at the end of a sync."""
    for port in ports or list(servers):
        for _ in range(900):
            best = rpc("getbestblockhash")
            block = served(port, "/block/best?notx=true")
            sync = (served(port, "/health") or {}).get("mempool", {}).get("sync")
            loading = sync == "syncing" or (port == WALLET and (sync != "synced" or syncing(port)))
            if block and block["hash"] == best and not loading:
                found = served(port, f"/transactions?txids={txid}") if txid else None
                if txid is None or found and (state is None or found[0]["block"].get("height", "mempool") == state):
                    break
            time.sleep(0.2)
        else:
            fail("wait", f"the server on port {port} does not have the node's best block" + (f", nor {txid} at {state}" if txid else ""))


def syncing(port):
    """Whether wallet mode refuses questions for a sync that has not
    ended: asked for an id that no chain holds, it says so."""
    answer = asked(port, "/transactions?txids=" + "00" * 32)
    return answer is not None and b"first sync" in answer[1]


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


def receive(index, server=None):
    """1. A payment of 1.5 coins, unconfirmed then confirmed."""
    expect("a new wallet syncs with nothing", index.balance(), {"confirmed": 0, "unconfirmed": 0, "spendable": 0, "coins": 0})
    paid = pay(index.receive(), "1.5")
    expect("a payment is unconfirmed", index.balance(), {"confirmed": 0, "unconfirmed": 150_000_000, "spendable": 0, "coins": 1})
    if server:
        # its block comes while wallet mode is stopped
        server.stop()
        mine()
        server.start()
    else:
        mine()
    expect("the payment is confirmed", index.balance(), {"confirmed": 150_000_000, "unconfirmed": 0, "spendable": 150_000_000, "coins": 1})
    return paid


def send(index, rate):
    """2. A payment of 0.4 coins to the node, published by the indexer."""
    answer = index.signed("send", f"{rpc('getnewaddress', wallet=FUNDS)}:0.4", "--fee-rate", rate, "--yes")
    sent, fee = answer["tx"]["txid"], answer["tx"]["fee"]
    [change] = answer["tx"]["myoutputs"].values()
    expect("the node has the payment that hw sent through the indexer", reached(sent), True)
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
    [unspent] = served(index.port, f"/address/unspent?addresses={address}")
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


def replace(index, left):
    """A payment of 0.3 coins that the node replaces with a higher fee."""
    first = rpc("sendtoaddress", index.receive(), "0.3", "", "", False, True, wallet=FUNDS)
    wait_until_served(first, "mempool")
    second = rpc("bumpfee", first, wallet=FUNDS)["txid"]
    wait_until_served(second, "mempool")
    index.sync()
    ids = [tx["txid"] for tx in index.txs()]
    expect("after a replacement, hw has the second payment and not the first", (second in ids, first in ids), (True, False))
    # 30,000,000 satoshis unconfirmed beside the change
    expect("after a replacement, the payment counts once", index.balance(),
           {"confirmed": left, "unconfirmed": 30_000_000, "spendable": left, "coins": 2})
    mine()
    expect("the replacement is confirmed", index.balance(),
           {"confirmed": left + 30_000_000, "unconfirmed": 0, "spendable": left + 30_000_000, "coins": 2})


def addresses(index):
    """The receiving and the change addresses that hw gave out, from the
    groups of its answer, one for each portfolio and network."""
    return sorted(a["address"] for change in ([], ["--change"])
                  for group in index.json("addresses", *change)["groups"] for a in group["addresses"])


def against_whole(index):
    """The answers of wallet mode against those of the whole index."""
    wait_until_served()
    listed = addresses(index)
    given = ",".join(listed)
    txids = ",".join(sorted(tx["txid"] for group in index.json("txs", "--verbose")["groups"] for tx in group["txs"]))
    # The transactions of an address are a route of one address
    for name, target in [("balances", f"/address/balances?addresses={given}"),
                         *[(f"transactions of {a}", f"/address/{a}/transactions") for a in listed],
                         ("coins", f"/address/unspent?addresses={given}"),
                         ("wallet transactions", f"/transactions?txids={txids}")]:
        wallet, whole = asked(WALLET, target), asked(INDEX, target)
        if wallet != whole:
            print(f"   {name}: wallet mode {wallet and wallet[1][:300]!r} against the whole index {whole and whole[1][:300]!r}")
        expect(f"wallet mode gives the {name} of the whole index", wallet == whole and wallet[0], 200)


def new_sync(index, server):
    """A new first sync: wallet mode reads the whole chain again,
    and hw sees the wallet that it saw before."""
    before = [plain(of(index)) for of in (Wallet.balance, Wallet.txs, Wallet.coins)]
    server.stop()
    server.start(["--new-sync", "--yes"])
    ended = False
    for _ in range(300):
        with open(f"{WORK}/wallet-index.err") as log:
            ended = "The new first sync has read the node's whole chain" in log.read()
        if ended:
            break
        time.sleep(0.2)
    expect("a new first sync ends at the node's best block", ended, True)
    for name, of, seen in zip(["balance", "transactions", "coins"], [Wallet.balance, Wallet.txs, Wallet.coins], before):
        found = differences(plain(of(index)), seen)
        for line in found[:20]:
            print(f"   {name}, after the new first sync against before: {line}")
        expect(f"hw sees the same {name} after a new first sync", len(found), 0)
    against_whole(index)


def add_account(index, server):
    """A second portfolio of the wallet, which a block paid before wallet
    mode follows it, added at a later start."""
    first = index.balance()
    index.existing()
    # A new portfolio of hw does not become the active one: receive
    # gives an address of the active portfolio
    index.json("switch", "1")
    print(f"   portfolios: {hidden(json.dumps(index.json('portfolios')))[:600]}")
    paid = pay(index.receive(), "0.7")
    mine()
    # A fold takes the oldest 144 blocks of the tip layer once it holds
    # 244: after 250 more, the block of the payment is folded
    mine(250)
    server.stop()
    server.export(index)
    with open(f"{WORK}/wallet-index.err") as log:
        before = len(log.read())
    server.start(["--descriptors", server.accounts, "--yes"])
    with open(f"{WORK}/wallet-index.err") as log:
        lines = log.read()[before:].splitlines()
    print("   " + "\n   ".join(line for line in lines if "account" in line or line.startswith("  ")))
    expect("wallet mode adds the portfolio, and says that it refuses the addresses that a block it read paid",
           any("the index read blocks that paid this account before it followed it" in line for line in lines), True)
    status, out, err = index.run("sync")  # hw's words
    print(f"   hw sync of both portfolios: status {status}\n{hidden(out + err).strip()[:3000]}")
    status, out, err = index.run("--json", "sync")
    answer = json.loads(out) if out.lstrip().startswith("{") else {}
    expect("hw syncs the first portfolio, and says that the network of the second is not synced, with the refusal",
           (status, [r["portfolio"] for r in answer.get("syncres", [])], ["is refused" in n["error"] for n in answer.get("notsynced", [])]),
           (1, [0], [True]))
    alone = Wallet("hw-first", WALLET)
    alone.existing()
    status, out, err = alone.run("sync")
    print(f"   hw sync of the first portfolio alone: status {status}\n{hidden(out + err).strip()[:3000]}")
    expect("hw syncs a home of the first portfolio alone, as before", {k: v for k, v in alone.balance().items() if k != "spendable"}, {k: v for k, v in first.items() if k != "spendable"})
    server.stop()
    server.start(["--new-sync", "--yes"])
    ended = False
    for _ in range(300):
        with open(f"{WORK}/wallet-index.err") as log:
            ended = log.read()[before:].count("The new first sync has read the node's whole chain") > 0
        if ended:
            break
        time.sleep(0.2)
    expect("a new first sync ends at the node's best block", ended, True)
    status, out, err = index.run("--json", "sync")
    print(f"   hw sync of both portfolios after it: status {status}\n{hidden(out + err).strip()[:3000]}")
    results = json.loads(out)["syncres"] if status == 0 else []
    expect("hw syncs both portfolios after it, and sees the payment to the second", (len(results), 70_000_000 in [r["balance"]["confirmed"] for r in results]), (2, True))
    listed = [tx["txid"] for group in index.json("txs", "--verbose")["groups"] for tx in group["txs"]]
    expect("hw lists the payment to the second portfolio", paid in listed, True)
    against_whole(index)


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


def reached(txid):
    """Whether the trial's node has a transaction in its mempool, which
    may come from the pruned node through the network."""
    for _ in range(300):
        if txid in rpc("getrawmempool"):
            return True
        time.sleep(0.2)
    return False


# ---------------------------------------------------------------- wallet mode


class PrunedNode:
    """A node of Bitcoin Core in WORK/pruned, with -prune=1, which takes
    its blocks and transactions from the trial's node. -fastprune gives
    small files, which a regtest chain fills; -maxtipage keeps the node
    out of its first download, where it would ask for no transaction,
    since the trial's blocks have old times."""

    def __init__(self):
        self.folder = f"{WORK}/pruned"
        shutil.rmtree(self.folder, ignore_errors=True)
        os.makedirs(self.folder)
        with open(f"{self.folder}/bitcoin.conf", "w") as conf:
            conf.write("[regtest]\nfastprune=1\n")
        self.log = open(f"{WORK}/pruned.out", "w")
        self.process = subprocess.Popen(
            [shutil.which("bitcoind"), "-regtest", f"-datadir={self.folder}", "-prune=1", "-rest=1", "-server=1",
             "-rpcbind=127.0.0.1", "-rpcallowip=127.0.0.1", f"-rpcport={PRUNED_RPC}", "-listen=0", f"-connect=127.0.0.1:{P2P}",
             "-dnsseed=0", "-fixedseeds=0", "-maxtipage=2000000000", f"-zmqpubsequence=tcp://127.0.0.1:{PRUNED_ZMQ}",
             "-printtoconsole=0", "-daemon=0"],
            stdin=subprocess.DEVNULL, stdout=self.log, stderr=self.log)
        for _ in range(600):
            try:
                if rpc("getbestblockhash", node=self.node()) == rpc("getbestblockhash"):
                    return
            except (OSError, RuntimeError, ValueError):
                pass
            time.sleep(0.2)
        fail("the pruned node", "it does not have the best block of the trial's node")

    def node(self):
        return PRUNED_RPC, "pruned"

    def stop(self):
        try:
            rpc("stop", node=self.node())
        except (OSError, RuntimeError, ValueError):
            self.process.terminate()
        self.process.wait(120)


class WalletMode:
    """The program in wallet mode, on the accounts that hw exported, and
    on the trial's node or the pruned node."""

    def __init__(self, index, pruned):
        self.folder, self.pruned = f"{WORK}/wallet-index", pruned
        shutil.rmtree(self.folder, ignore_errors=True)
        self.export(index)
        self.process = None
        self.start(["--wallet", "--descriptors", self.accounts, "--yes"])

    def export(self, index):
        """The accounts of the wallet of hw, which hw writes."""
        if os.path.exists(f"{index.home}/export.jsonl"):
            os.remove(f"{index.home}/export.jsonl")
        index.run("exportwallet", "/root/export.jsonl")
        self.accounts = f"{index.home}/export.jsonl"

    def start(self, first=()):
        port, folder = self.pruned.node() if self.pruned else (RPC, "node")
        out, err = open(f"{WORK}/wallet-index.out", "a"), open(f"{WORK}/wallet-index.err", "a")
        self.process = subprocess.Popen(
            [INDEXER, "--net", NET, "--node", f"{WORK}/{folder}", "--node-rpc", f"http://127.0.0.1:{port}",
             "--dir", self.folder, "--port", str(WALLET), *first],
            stdin=subprocess.DEVNULL, stdout=out, stderr=err)
        servers.insert(0, WALLET)
        wait_until_served()

    def stop(self):
        servers.remove(WALLET)
        self.process.send_signal(signal.SIGTERM)
        expect("wallet mode stops with the code 0 on SIGTERM", self.process.wait(120), 0)
        self.process = None

    def kill(self):
        """The end of a trial that failed."""
        if self.process:
            self.process.send_signal(signal.SIGTERM)
            self.process.wait(120)


def main():
    rate = fee_rate()
    index = Wallet("hw-index", WALLET if INDEXER else INDEX)
    index.new()
    funds()
    pruned = PrunedNode() if PRUNED else None
    server = None
    try:
        server = WalletMode(index, pruned) if INDEXER else None
        receive(index, server)
        sent, block, height, left = send(index, rate)
        reorganise(index, sent, block, height, left)
        if CASH:
            tokens(index, rate, left)
        if INDEXER and not CASH:
            replace(index, left)
        against_store(index)
        if server:
            against_whole(index)
            new_sync(index, server)
            add_account(index, server)
            server.stop()
    finally:
        if server:
            server.kill()
        if pruned:
            pruned.stop()
    print(f"hw trial on {NET}{' in wallet mode' if INDEXER else ''}{' on a pruned node' if PRUNED else ''}: "
          f"{len(checked)} checks passed", flush=True)


if __name__ == "__main__":
    main()
