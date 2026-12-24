# The part of the first sync of wallet mode: a frozen copy of the files of a
# node of testnet4, the node that serves it with no network, and a sync of
# the indexer behind that node.
import base64, fcntl, hashlib, json, os, re, shutil, struct, subprocess, time, urllib.error, urllib.request

import design, machine

# What a node needs to answer: never its wallets, peers or mempool
COPIED = ["blocks", "chainstate", "indexes"]
CHAIN = "testnet4"

# The settings of the node. No network at all, so that its chain never
# changes. Its best block gets old, and a node whose best block is older than
# maxtipage says that it still downloads the chain: the indexer would wait.
SETTINGS = """\
testnet4=1
server=1
rest=1
disablewallet=1
persistmempool=0
printtoconsole=0
maxtipage=1000000000
networkactive=0
listen=0
listenonion=0
i2pacceptincoming=0
natpmp=0
discover=0
dnsseed=0
fixedseeds=0
dns=0
[testnet4]
connect=0
rpcport={rpc}
zmqpubsequence=tcp://127.0.0.1:{zmq}
"""


# ---------------------------------------------------------------- the copy


def in_use(folder):
    """Whether a node uses a data folder: asks who holds its lock, and takes
    and writes nothing."""
    try:
        with open(os.path.join(folder, ".lock"), "rb") as file:
            asked = struct.pack("hhqqi4x", fcntl.F_RDLCK, os.SEEK_SET, 0, 0, 0)
            return struct.unpack("hhqqi4x", fcntl.fcntl(file, fcntl.F_GETLK, asked))[0] != fcntl.F_UNLCK
    except FileNotFoundError:
        return False


def files_under(folder):
    return [os.path.join(top, name) for top, _, names in os.walk(folder) for name in names]


def copy_node(source, folder):
    """Copies the chain of a stopped node. A copy that was cut short has
    another name, and starts again."""
    refuse_in_use(source)
    folders = [os.path.join(source, name) for name in COPIED if os.path.isdir(os.path.join(source, name))]
    if len(folders) < 2:
        raise SystemExit(f"{source} is not the {CHAIN} folder of a node: it lacks {COPIED[0]} or {COPIED[1]}")
    os.makedirs(folder, exist_ok=True)
    size, free = sum(os.path.getsize(f) for part in folders for f in files_under(part)), shutil.disk_usage(folder).free
    if free < 1.5 * size:
        raise SystemExit(f"the copy takes {size / 1e9:.0f} GB, and {folder} has {free / 1e9:.0f} GB free")
    new, kept = os.path.join(folder, CHAIN + ".new"), os.path.join(folder, CHAIN)
    shutil.rmtree(new, ignore_errors=True)
    os.makedirs(new, mode=0o700)
    subprocess.run(["cp", "-a", "-t", new, *folders], check=True)
    # A node that started meanwhile changed its files under the copy
    refuse_in_use(source)
    shutil.rmtree(kept, ignore_errors=True)
    os.rename(new, kept)


def refuse_in_use(folder):
    if in_use(folder):
        raise SystemExit(f"a node uses {folder}: stop it first, as its files change while it runs")


# ---------------------------------------------------------------- the node


class Node:
    """The node of the copy, started for one sync, so that each sync meets it
    in the same state. The end of the block stops it, and waits until it has
    written its files."""

    def __init__(self, program, folder, cores, log):
        self.folder, self.port, self.log = folder, machine.free_port(), log
        with open(os.path.join(folder, "bitcoin.conf"), "w") as out:
            out.write(SETTINGS.format(rpc=self.port, zmq=machine.free_port()))
        with open(log, "w") as out:
            self.process = machine.start(machine.scope(design.WALLET_MEMORY) + ["taskset", "-c", cores, program, f"-datadir={folder}"],
                                         patience=design.NODE_STOP, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
        self.pid = self.process.pid

    def __enter__(self):
        try:
            self.facts = self.when_ready()
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *_):
        machine.stop(self.process)

    def ask(self, method):
        """An answer of the RPC, or None while the node starts."""
        cookie = machine.read(os.path.join(self.folder, CHAIN, ".cookie"))
        if not cookie:
            return None
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}", json.dumps({"method": method}).encode(),
                                         {"Authorization": "Basic " + base64.b64encode(cookie.encode()).decode()})
        try:
            with urllib.request.urlopen(request, timeout=30) as answer:
                return json.load(answer)["result"]
        except OSError:
            # Not listening yet, still loading (an error 500), or the cookie of
            # a node that was killed
            return None

    def when_ready(self):
        """The chain and the version of the node, once it answers."""
        end = time.monotonic() + design.NODE_START
        while not (chain := self.ask("getblockchaininfo")):
            if self.process.poll() is not None or time.monotonic() > end:
                raise RuntimeError(f"the node of {self.folder} does not answer:\n{tail(self.log)}\n{tail(os.path.join(self.folder, CHAIN, 'debug.log'))}")
            time.sleep(0.1)
        if chain["chain"] != CHAIN or chain["pruned"] or chain["initialblockdownload"]:
            raise RuntimeError(f"the node of {self.folder} is on {chain['chain']}, pruned: {chain['pruned']}, downloads: {chain['initialblockdownload']}")
        return {"height": chain["blocks"], "hash": chain["bestblockhash"], "version": self.ask("getnetworkinfo")["subversion"]}


def refuse_other_chain(facts, copy):
    """Another chain is another measure: the copy was changed, or a node with
    a network ran on it."""
    if (facts["height"], facts["hash"]) != (copy["height"], copy["hash"]):
        raise SystemExit(f"the node of the copy is at block {facts['height']}, {facts['hash']}, and the copy was made at block {copy['height']}, {copy['hash']}: make it anew with prepare-wallet --again")


def tail(path):
    return (machine.read(path) or "")[-2000:]


# ---------------------------------------------------------------- the sync


def ask(port, target):
    """The status and the body of an answer of the indexer, or None while it
    does not listen."""
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}{target}", timeout=30) as answer:
            return answer.status, answer.read()
    except urllib.error.HTTPError as refused:
        return refused.code, refused.read()
    except OSError:
        return None


def ended(port):
    """Whether the first sync has ended: until then the indexer refuses every
    question about an address. Not /health: that of the builds from before
    c89d6c1 (2026-12-12) fails for a node with no peer, as this one is."""
    answer = ask(port, design.WALLET_QUESTIONS[0])
    return answer is not None and answer[0] == 200


def first_sync(program, node, folder, cores, client_cores):
    """One first sync in an empty folder: its costs up to its end, the answers
    of the indexer then, and the folder of its index once it has stopped."""
    accounts, index, log = (os.path.join(folder, name) for name in ("accounts.txt", "index", "program.log"))
    port = machine.free_port()
    # The indexer refuses accounts that another user can read
    with open(os.open(accounts, os.O_WRONLY | os.O_CREAT, 0o600), "w") as out:
        out.write("\n".join(design.WALLET_ACCOUNTS) + "\n")
    command = machine.scope(design.WALLET_MEMORY) + [
        "taskset", "-c", cores, program, "--net", "btctest4", "--node", node.folder, "--node-rpc", f"http://127.0.0.1:{node.port}", "--dir", index, "--port", str(port),
        "--cores", str(len(machine.cpu_list(cores))), "--block-timeout", "1000000000", "--wallet", "--descriptors", accounts, "--yes"]
    node_cpu, began = machine.cpu_of(node.pid), time.monotonic()
    with open(log, "w") as out:
        process = machine.start(command, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
    try:
        with machine.on_cores(client_cores):
            while not ended(port):
                if process.poll() is not None or time.monotonic() - began > design.WALLET_LIMIT:
                    raise RuntimeError(f"the first sync did not end:\n{tail(log)}")
                time.sleep(design.WALLET_POLL)
        done = {"seconds": time.monotonic() - began, "cpu": machine.cpu_of(process.pid), "node cpu": machine.cpu_of(node.pid) - node_cpu, **machine.peak_and_written(process.pid)}
        answers = {question: ask(port, question) for question in design.WALLET_QUESTIONS}
    finally:
        machine.stop(process)
    if process.returncode:
        raise RuntimeError(f"the indexer ended with {process.returncode} after its first sync:\n{tail(log)}")
    return {**done, "size": sum(os.path.getsize(f) for f in files_under(index))}, answers, index


# ---------------------------------------------------------------- the index


# The files whose name holds the number of the commit, or of the step, that
# wrote them
NUMBERED = re.compile(r"(txids|spenders|addresses|journal|seen-\d+)-(\d+)(\.dat)?")


def contents(index):
    """The size and the digest of each file of an index, by names that do not
    depend on the moment. A merge of the seen set runs beside the folds, and
    its file gets another number when it is planned one fold later: numbered
    files are named by their kind and their order. Two files differ by nature
    and are left out: `index-id`, 16 random bytes, and `manifest`, which gives
    these numbers and else only the sizes and the checksums of the others."""
    found, seen = {}, {}
    order = lambda path: (os.path.dirname(path), [int(part) if part.isdigit() else part for part in re.split(r"(\d+)", os.path.basename(path))])
    for path in sorted(files_under(index), key=order):
        name = os.path.basename(path)
        if name in ("index-id", "manifest"):
            continue
        numbered = NUMBERED.fullmatch(name)
        if numbered:
            kind = numbered[1]
            seen[kind] = seen.get(kind, 0) + 1
            name = f"{kind} ({seen[kind]})"
        with open(path, "rb") as file:
            found[name] = [os.path.getsize(path), hashlib.file_digest(file, "blake2b").hexdigest()[:32]]
    return found
