# The load that haskoin-store and the indexer each take: the requests of
# each workload, made once from the node and the indexer, then series of
# runs of the load tool (store_load.c, beside this script) against each
# server in turn, with the measures of each server around each run.
#
#   python3 -I bench/check/store_load.py pools DIR --rpc URL [--cookie FILE]
#       --indexer URL [--address ADDRESS...] [--depth N] [--seed N]
#   python3 -I bench/check/store_load.py run OUT --tool BIN --pools DIR
#       --workload NAME --server NAME URL PID [--server NAME URL PID...]
#       (--clients N,... | --rates R,... | --mixed WORKLOAD RATE N,...)
#       [--duration S] [--warmup S] [--repeat N] [--connections N]
#       [--timeout S] [--gzip] [--source ADDRESS] [--client-cpus CPUS]
#       [--server-cpus CPUS] [--max-other CORES] [--label TEXT] [--samples]
#   python3 -I bench/check/store_load.py quiet [--max-other CORES]
#
# Why this script: store_timing.py times one request at a time; this one
# loads a server with many clients at once (closed loop) or at a fixed
# rate (open loop), through store_load.c, which says why it exists. Both
# servers must follow the same node.
#
# "pools" writes DIR/NAME.tsv, the requests of each workload in the format
# of store_load.c, and DIR/inputs.json, what was picked. The inputs come
# from the node's RPC (--rpc, with --cookie when it has no user) and from
# the indexer's answers, from the blocks --depth (100) or more below the
# best block, drawn with --seed (1). --address names the busy addresses of
# the heavy pages. The workloads:
#
# - sync: the full sync of 250 wallets, as hw asks it (see sync_requests):
#   each wallet has 40 used addresses of 1 to 100 transactions, and 40
#   that were never used;
# - health, blocks (the best block and 10 random heights, without and with
#   the ids of the transactions: four classes), tx1 and tx100 (full
#   transactions by 1 and by 100), raw100, bal1 and bal100 (balances of 1
#   and of 100 used addresses), addrtx (the transactions of an address of
#   1 to 1,000, all of them, as hw asks), unspent100 (of 100 used
#   addresses, all of them), blocktxs (the transactions of the 1,000
#   blocks with the most), heavytxs and heavyunspent (pages of 200,000
#   items of the busy addresses, from 100 heights each), light (balances
#   and transactions by 1: the light part of --mixed).
#
# --gzip and --source go to the tool (see its head): the indexer compresses
# no answer for a client on the loopback, so a measure of its gzip needs
# --source, an address of another interface of this machine.
#
# "run" asks a workload of each --server (a name, its URL, and the pid of
# one of its processes: the measures take every process of its cgroup, so
# a container counts with its Valkey). For each point, a number of
# clients (closed loop) or a rate (open loop, on --connections, 256 by
# default), each server is loaded in turn, in the order of the --server
# options, then back: A B then B A with two servers, A B C then C B A
# with three (--repeat 2). When the two runs of a server at a point differ
# by more than 15 % in requests per second, it runs a third time. With
# --mixed WORKLOAD RATE N,..., the light WORKLOAD is asked at RATE (open
# loop) while N clients ask the heavy --workload without pause (closed
# loop), for each N.
#
# Before the series: no build of another project may run (ghc, stack,
# cabal, haskell-dev), and everything but the servers must keep fewer
# than --max-other cores busy (0.3) over 5 seconds; before each run, no
# such build. Each message of a wait says what it waits for. A
# --max-other of 1 core or more accepts the builds too: on a machine that
# other work keeps busy, a high --max-other starts at once, for a trial of
# a setup whose numbers are not for a report. Each server then answers
# every request of the workload once (the tool with --once, stopped if
# the server dies, since it would retry the connection forever), which
# warms all alike and gives the size of each of its answers, so that the runs
# count the answers whose size changed; without --gzip, the requests
# whose sizes differ between the servers are counted as well. Around each
# run: the processor time of the server's cgroup (the time of a request
# is that of a second over the answers of a second, since the time of
# the cgroup covers the warm-up too), its memory each second (the
# resident memory of its processes, and that of its cgroup, files read
# included), the best block of each server (a run during which one moved
# is run once more), the load, the temperatures of the processor and the
# drives, the throttling of the processor, the processor time of
# everything else on the machine (a run during which it took more than
# half a core, or more than a larger --max-other, or during which a
# watched build started, is run once more), and the survival of the
# server (a death or a kill by its memory limit ends its part of the
# series).
#
# "quiet" waits as a series does before it starts, with every process of
# the machine counted, then prints the time, the load and the sensors:
# the gate of another script's series.
#
# Files of OUT: runs.csv, one line per run; classes.csv, one line per
# class of requests per run; series.log; raw/ID.json (the tool's output
# and the measures), raw/ID-seconds.csv, raw/ID-histogram.csv,
# raw/ID-memory.csv (each second), raw/ID-samples.csv (with --samples);
# files/, the requests with their sizes.
import base64, csv, http.client, json, os, random, re, subprocess, sys, threading, time, urllib.parse

ARGS = sys.argv[1:]


def option(name, default=None):
    return ARGS[ARGS.index(name) + 1] if name in ARGS else default


def values(name):
    """The values of an option that takes several, up to the next option."""
    found = []
    for i, arg in enumerate(ARGS):
        if arg == name:
            for value in ARGS[i + 1:]:
                if value.startswith("--"):
                    break
                found.append(value)
    return found


def fetch(url, target):
    """The status and body of one GET."""
    split = urllib.parse.urlsplit(url)
    connection = http.client.HTTPConnection(split.hostname, split.port, timeout=600)
    connection.request("GET", target)
    response = connection.getresponse()
    body = response.read()
    connection.close()
    return response.status, body


def fetch_json(url, target):
    status, body = fetch(url, target)
    if status != 200:
        raise RuntimeError(f"{url}{target[:200]}: status {status}: {body[:300]!r}")
    return json.loads(body)


def write_requests(path, lines):
    """Writes requests in the format of store_load.c: (class, method,
    target, expected size, type, body)."""
    with open(path, "w") as out:
        for line in lines:
            out.write("\t".join(str(field) for field in line) + "\n")


def read_requests(path):
    return [line.rstrip("\n").split("\t") for line in open(path) if line.strip() and not line.startswith("#")]


# ---------------------------------------------------------------- the pools


class Node:
    """The JSON-RPC of the node."""

    def __init__(self, url, cookie):
        self.split = urllib.parse.urlsplit(url)
        if self.split.username:
            self.credentials = f"{urllib.parse.unquote(self.split.username)}:{urllib.parse.unquote(self.split.password or '')}"
        else:
            self.credentials = open(cookie or sys.exit("give --cookie FILE, or a user in --rpc")).read().strip()

    def batch(self, calls):
        connection = http.client.HTTPConnection(self.split.hostname, self.split.port, timeout=600)
        body = json.dumps([{"jsonrpc": "2.0", "id": i, "method": m, "params": p} for i, (m, p) in enumerate(calls)])
        connection.request("POST", "/", body, {"Authorization": "Basic " + base64.b64encode(self.credentials.encode()).decode(),
                                               "Content-Type": "application/json"})
        answers = sorted(json.loads(connection.getresponse().read()), key=lambda a: a["id"])
        connection.close()
        for answer in answers:
            if answer.get("error"):
                raise RuntimeError(f"{calls[answer['id']][0]}: {answer['error']}")
        return [a["result"] for a in answers]

    def each(self, method, params, size=500):
        return [r for i in range(0, len(params), size) for r in self.batch([(method, p) for p in params[i:i + size]])]


BECH32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"


def bech32_address(prefix, program):
    """The Bech32 address of a witness program of version 0 (BIP 173), as
    store_timing.py makes the addresses that were never used."""
    def polymod(values):
        check = 1
        for value in values:
            top = check >> 25
            check = (check & 0x1ffffff) << 5 ^ value
            for i, g in enumerate([0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]):
                check ^= g if (top >> i) & 1 else 0
        return check
    bits = "".join(f"{byte:08b}" for byte in program)
    data = [0] + [int(bits[i:i + 5].ljust(5, "0"), 2) for i in range(0, len(bits), 5)]
    expanded = [ord(c) >> 5 for c in prefix] + [0] + [ord(c) & 31 for c in prefix]
    check = polymod(expanded + data + [0] * 6) ^ 1
    return prefix + "1" + "".join(BECH32[d] for d in data + [(check >> 5 * (5 - i)) & 31 for i in range(6)])


def balances(indexer, addresses):
    found = []
    for i in range(0, len(addresses), 100):
        found += fetch_json(indexer, "/address/balances?addresses=" + ",".join(addresses[i:i + 100]))
    return found


def get(cls, target):
    return (cls, "GET", target, -1, "-", "")


def sync_requests(indexer, used, unused, settled):
    """The requests of the full sync of one wallet, in the order that hw
    asks them (Haskoin.Wallet.Sync.sync of haskoin-wallet), with the
    answers that the indexer gives now. The wallet has one account: 20 used
    addresses then 20 unused on each of its two chains (receiving, change),
    with a gap of 20, the default. Each list goes 100 items to a request,
    as hw's requestBatch."""
    chains = [(used[:20], unused[:20]), (used[20:], unused[20:])]
    every = used + unused
    out = [get("health", "/health"), get("best", "/block/best?notx=true"),
           get("heights", f"/block/heights?heights={settled}&notx=true")]
    # the scan of each chain (usedChainAddresses): the gap from the start,
    # where it finds 20 used, then the gap after them, where it finds none
    for chain_used, chain_unused in chains:
        out += [get("balances", "/address/balances?addresses=" + ",".join(chain_used)),
                get("balances", "/address/balances?addresses=" + ",".join(chain_unused))]
    out += [get("balances", "/address/balances?addresses=" + ",".join(every[i:i + 100])) for i in range(0, len(every), 100)]
    # the transactions of each used address (listTxs): all, by its count
    txids = []
    for b in balances(indexer, used):
        out.append(get("address transactions", f"/address/{b['address']}/transactions?limit={b['txs']}"))
        txids += [ref["txid"] for ref in fetch_json(indexer, f"/address/{b['address']}/transactions?limit={b['txs']}")]
    txids = list(dict.fromkeys(txids))
    out += [get("transactions", "/transactions?txids=" + ",".join(txids[i:i + 100])) for i in range(0, len(txids), 100)]
    # the coins (syncCoins), then the raw transactions that hold them
    parents = []
    for i in range(0, len(every), 100):
        target = "/address/unspent?addresses=" + ",".join(every[i:i + 100]) + "&limit=0"
        out.append(get("unspent", target))
        parents += [u["txid"] for u in fetch_json(indexer, target)]
    parents = list(dict.fromkeys(parents))
    out += [get("raw transactions", "/transactions/raw?txids=" + ",".join(parents[i:i + 100])) for i in range(0, len(parents), 100)]
    return out


def heavy_starts(indexer, address, kind, settled, rng, count=100):
    """Heights from which a page of 200,000 items of a busy address is
    full: at or above the oldest item of its newest page, so that fewer
    than 200,000 items lie above it, and at least as many below when the
    address has 400,000 or more."""
    target = f"/address/{address}/transactions?limit=0" if kind == "txs" else f"/address/unspent?addresses={address}&limit=0"
    page = fetch_json(indexer, target)
    oldest = min(item["block"]["height"] for item in page if "height" in item["block"])
    return sorted(rng.sample(range(oldest, settled + 1), min(count, settled + 1 - oldest)))


def make_pools(folder):
    indexer = (option("--indexer") or sys.exit("give --indexer URL")).rstrip("/")
    node = Node(option("--rpc") or sys.exit("give --rpc URL"), option("--cookie"))
    rng = random.Random(int(option("--seed", "1")))
    depth = int(option("--depth", "100"))
    os.makedirs(folder, exist_ok=True)
    say = lambda text: print(f"{time.strftime('%H:%M:%S')} {text}", flush=True)
    settled = node.batch([("getblockcount", [])])[0] - depth
    hashes = node.each("getblockhash", [[h] for h in range(settled + 1)])
    counts = [header["nTx"] for header in node.each("getblockheader", [[h] for h in hashes])]
    say(f"settled height {settled}, {sum(counts):,} transactions")
    # transactions: 50 at random from each of 400 blocks drawn by their count
    weighted = rng.choices(range(settled + 1), weights=counts, k=400)
    txids = []
    for block in node.each("getblock", [[hashes[h], 1] for h in sorted(set(weighted))], 10):
        txids += rng.sample(block["tx"], min(50, len(block["tx"])))
    txids = list(dict.fromkeys(txids))
    rng.shuffle(txids)
    say(f"{len(txids):,} transactions")
    # used addresses: those paid in random blocks with transactions, with
    # their counts from the indexer, until there are enough
    with_txs = [h for h in range(settled + 1) if counts[h] > 1]
    seen = set()
    for block in node.each("getblock", [[hashes[h], 2] for h in rng.sample(with_txs, min(800, len(with_txs)))], 5):
        seen |= {o["scriptPubKey"]["address"] for tx in block["tx"] for o in tx["vout"] if "address" in o["scriptPubKey"]}
    known = balances(indexer, sorted(seen))
    typical = [b for b in known if 1 <= b["txs"] <= 1000]
    small = [b["address"] for b in typical if b["txs"] <= 100]
    typical = [b["address"] for b in typical]
    rng.shuffle(typical)
    rng.shuffle(small)
    say(f"{len(seen):,} addresses paid, {len(typical):,} of 1 to 1,000 transactions, {len(small):,} of 1 to 100")
    prefix = next(a.split("1")[0] for a in seen if a.lower().startswith(("bc1", "tb1", "bcrt1")))
    busy = values("--address") or [max(known, key=lambda b: b["txs"])["address"]]
    heights = [str(h) for h in range(settled + 1)]
    pick = lambda items, n: ",".join(rng.sample(items, n))
    pools = {
        "health": [get("health", "/health")],
        "blocks": [get("best, notx", "/block/best?notx=true")] * 500 + [get("best, with the ids", "/block/best")] * 500
        + [get("10 heights, notx", "/block/heights?notx=true&heights=" + pick(heights, 10)) for _ in range(500)]
        + [get("10 heights, with the ids", "/block/heights?heights=" + pick(heights, 10)) for _ in range(500)],
        "tx1": [get("1 transaction", f"/transactions?txids={t}") for t in txids[:5000]],
        "tx100": [get("100 transactions", "/transactions?txids=" + pick(txids, 100)) for _ in range(1000)],
        "raw100": [get("100 raw transactions", "/transactions/raw?txids=" + pick(txids, 100)) for _ in range(1000)],
        "bal1": [get("1 balance", f"/address/balances?addresses={a}") for a in typical[:5000]],
        "bal100": [get("100 balances", "/address/balances?addresses=" + pick(typical, 100)) for _ in range(1000)],
        "unspent100": [get("unspent of 100", "/address/unspent?limit=0&addresses=" + pick(typical, 100)) for _ in range(1000)],
        "blocktxs": [get("block transactions", f"/transactions/block/{hashes[h]}")
                     for h in sorted(range(settled + 1), key=lambda h: -counts[h])[:1000]],
        "light": [get("balance", f"/address/balances?addresses={a}") for a in typical[5000:7500]]
        + [get("transaction", f"/transactions?txids={t}") for t in txids[5000:7500]],
    }
    pools["addrtx"] = [get("address transactions", f"/address/{b['address']}/transactions?limit={b['txs']}")
                       for b in balances(indexer, typical[:5000])]
    pools["heavytxs"] = [get("200,000 transactions", f"/address/{a}/transactions?limit=0&height={h}")
                         for a in busy for h in heavy_starts(indexer, a, "txs", settled, rng)]
    pools["heavyunspent"] = [get("200,000 unspent", f"/address/unspent?addresses={a}&limit=0&height={h}")
                             for a in busy for h in heavy_starts(indexer, a, "unspent", settled, rng)]
    say("the route classes made; now the wallets")
    sync = []
    for w in range(250):
        used = small[40 * w:40 * w + 40]
        if len(used) < 40:
            break
        sync += sync_requests(indexer, used, [bech32_address(prefix, rng.randbytes(20)) for _ in range(40)], settled)
    pools["sync"] = sync
    for name, lines in pools.items():
        write_requests(os.path.join(folder, name + ".tsv"), lines)
        say(f"{name}: {len(lines):,} requests, {len(set(l[2] for l in lines)):,} different")
    mix = {}
    for line in sync:
        mix[line[0]] = mix.get(line[0], 0) + 1
    json.dump({"settled": settled, "busy": busy, "transactions": len(txids), "typical addresses": len(typical),
               "wallets": mix.get("health", 0), "sync mix": mix},
              open(os.path.join(folder, "inputs.json"), "w"), indent=1)
    say(f"sync mix: {mix}")


# ---------------------------------------------------------------- the measures


def cgroup_of(pid):
    for line in open(f"/proc/{pid}/cgroup"):
        if line.startswith("0::"):
            return "/sys/fs/cgroup" + line[3:].strip()
    raise RuntimeError(f"no cgroup for pid {pid}")


class Server:
    def __init__(self, name, url, pid):
        self.name, self.url, self.pid = name, url.rstrip("/"), int(pid)
        self.cgroup = cgroup_of(self.pid)

    def alive(self):
        try:
            os.kill(self.pid, 0)
            return os.path.exists(self.cgroup)
        except OSError:
            return False

    def read(self, name):
        try:
            return open(os.path.join(self.cgroup, name)).read()
        except OSError:
            return ""

    def cpu(self, part="usage"):
        """The processor seconds of every process of the cgroup so far: all
        of them, or those of the user or the system part."""
        stat = dict(line.split() for line in self.read("cpu.stat").splitlines())
        return int(stat.get(part + "_usec", 0)) / 1e6

    def oom_kills(self):
        events = dict(line.split() for line in self.read("memory.events").splitlines())
        return int(events.get("oom_kill", 0))

    def memory(self):
        """MiB: the resident memory of its processes (and their largest so
        far), and the memory of its cgroup, files read included."""
        rss = hwm = 0
        for pid in self.read("cgroup.procs").split():
            try:
                for line in open(f"/proc/{pid}/status"):
                    if line.startswith("VmRSS:"):
                        rss += int(line.split()[1])
                    elif line.startswith("VmHWM:"):
                        hwm += int(line.split()[1])
            except OSError:
                pass
        current = self.read("memory.current").strip()
        return rss // 1024, hwm // 1024, int(current) // 2**20 if current else None

    def tip(self):
        try:
            best = fetch_json(self.url, "/block/best?notx=true")
            return best["height"], best["hash"]
        except Exception as error:
            return None, str(error)[:100]


def read_sensors():
    """The temperatures (°C) of the processor package and of the drives, the
    throttle counts of the processor, the busy ticks of all processors,
    and the pages that the machine swapped in and out and the time that
    its tasks stalled for memory, so far."""
    found = {}
    for zone in os.listdir("/sys/class/thermal"):
        try:
            if open(f"/sys/class/thermal/{zone}/type").read().strip() == "x86_pkg_temp":
                found["cpu °C"] = int(open(f"/sys/class/thermal/{zone}/temp").read()) / 1000
        except OSError:
            pass
    drives = []
    for mon in sorted(os.listdir("/sys/class/hwmon")):
        try:
            if open(f"/sys/class/hwmon/{mon}/name").read().strip() == "nvme":
                drives.append(int(open(f"/sys/class/hwmon/{mon}/temp1_input").read()) / 1000)
        except OSError:
            pass
    found["drives °C"] = "/".join(f"{t:.0f}" for t in drives)
    throttled = 0
    for cpu in os.listdir("/sys/devices/system/cpu"):
        try:
            throttled += int(open(f"/sys/devices/system/cpu/{cpu}/thermal_throttle/core_throttle_count").read())
        except OSError:
            pass
    found["throttle"] = throttled
    try:
        found["package throttle"] = int(open("/sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_count").read())
    except OSError:
        found["package throttle"] = 0
    found["busy ticks"] = busy_ticks()
    # A server has no swap, but the machine's other programs do: their
    # swapping takes the drive and the memory bus from a run
    vmstat = dict(line.split() for line in open("/proc/vmstat"))
    found["swap in pages"], found["swap out pages"] = int(vmstat["pswpin"]), int(vmstat["pswpout"])
    try:
        found["memory stall ms"] = int(open("/proc/pressure/memory").readline().split("total=")[1]) // 1000
    except (OSError, IndexError):
        found["memory stall ms"] = 0
    return found


def busy_ticks():
    """The ticks that all processors spent busy so far."""
    # user nice system idle iowait irq softirq steal: guest time is in user
    fields = [int(v) for v in open("/proc/stat").readline().split()[1:9]]
    return sum(fields) - fields[3] - fields[4]


def frequencies(cpus):
    """The mean frequency (MHz) of the given processors now. An idle core
    reports a low frequency, and counts too: with fewer busy threads than
    cores the mean reads low, and says nothing of the busy cores."""
    mhz = []
    for cpu in cpus:
        try:
            mhz.append(int(open(f"/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_cur_freq").read()) / 1000)
        except OSError:
            pass
    return sum(mhz) / len(mhz) if mhz else None


def cpu_list(text):
    out = []
    for part in text.split(","):
        low, _, high = part.partition("-")
        out += range(int(low), int(high or low) + 1)
    return out


def other_builds():
    """The builds or tests of other projects that run: their commands."""
    found = []
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            comm = open(f"/proc/{pid}/comm").read().strip()
            argv = open(f"/proc/{pid}/cmdline").read().split("\0")
        except OSError:
            continue
        # haskell-dev is a script: its name is the program or the first
        # argument of its interpreter, never a word inside a shell command
        if comm in ("ghc", "stack", "cabal") or comm.startswith("ghc-") or any(os.path.basename(a) == "haskell-dev" for a in argv[:2]):
            found.append(f"{pid} {' '.join(argv)[:120]}")
    return found


class Sampler(threading.Thread):
    """The memory of each server, and the frequency of the servers' cores,
    each second."""

    def __init__(self, servers, cpus):
        super().__init__(daemon=True)
        self.servers, self.cpus, self.rows, self.stop = servers, cpus, [], threading.Event()

    def run(self):
        start = time.time()
        while not self.stop.is_set():
            mhz = frequencies(self.cpus)
            for s in self.servers:
                rss, hwm, cgroup = s.memory()
                self.rows.append({"second": round(time.time() - start, 2), "server": s.name, "rss MiB": rss, "hwm MiB": hwm,
                                  "cgroup MiB": cgroup, "server cores MHz": round(mhz) if mhz else ""})
            self.stop.wait(1)


# ---------------------------------------------------------------- the runs


def log(text):
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {text}"
    print(line, flush=True)
    if OUT:
        with open(os.path.join(OUT, "series.log"), "a") as out:
            out.write(line + "\n")


OUT = None


# The cores that other programs may take during a run before it is run
# again: the desktop of the machine of the measures took 0.0 to 0.3
DISTURBED = 0.5
# The cores that other programs may keep busy before a series (--max-other)
MAX_OTHER = 0.3
# A build of another project keeps a core or more busy: a --max-other of
# this or more accepts builds, so that a busy machine can run a trial
BUILD_CORES = 1


def other_cores(servers, seconds=5):
    """The cores that everything but the servers keeps busy over some
    seconds: the busy time of all processors, less that of the servers'
    cgroups."""
    ticks = os.sysconf("SC_CLK_TCK")
    busy, used = busy_ticks(), [s.cpu() for s in servers]
    time.sleep(seconds)
    return ((busy_ticks() - busy) / ticks - sum(s.cpu() - u for s, u in zip(servers, used))) / seconds


def watched_builds():
    """The builds of other projects that spoil a measure: none when
    --max-other accepts them."""
    return other_builds() if MAX_OTHER < BUILD_CORES else []


def wait_quiet(servers, cores=True):
    """Waits until no build of another project runs (watched_builds) and,
    with cores, until everything but the servers keeps fewer than
    --max-other cores busy; gives the seconds waited. Unlike the load
    average, which takes minutes to forget the servers' own runs, this
    measure is free at once."""
    start = time.time()
    while True:
        builds = watched_builds()
        other = other_cores(servers) if cores and not builds else None
        if not builds and (other is None or other < MAX_OTHER):
            return round(time.time() - start)
        if time.time() - start > 1800:
            log(f"still not quiet after 30 minutes (other cores {other}, builds {builds}): going on, flagged")
            return -round(time.time() - start)
        log("waiting for a quiet machine: " + (f"builds of other projects run: {builds}; a --max-other of {BUILD_CORES} or more accepts them"
                                               if builds else f"the other programs keep {other:.2f} cores busy, over --max-other {MAX_OTHER:g}"))
        time.sleep(10)


def append_csv(name, rows):
    if not rows:
        return
    path = os.path.join(OUT, name)
    new = not os.path.exists(path)
    fields = list(rows[0])
    if not new:
        with open(path) as old:
            fields = next(csv.reader(old))
    with open(path, "a", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=fields, extrasaction="ignore")
        if new:
            writer.writeheader()
        writer.writerows(rows)


def tool(url, requests, extra, raw_id, taskset):
    """Runs the load tool; gives its JSON output."""
    command = ["taskset", "-c", taskset, TOOL, "run", url, requests] + extra
    command += ["--seconds", os.path.join(OUT, "raw", raw_id + "-seconds.csv"), "--histogram", os.path.join(OUT, "raw", raw_id + "-histogram.csv")]
    if "--samples" in ARGS:
        command += ["--samples", os.path.join(OUT, "raw", raw_id + "-samples.csv")]
    done = subprocess.run(command, capture_output=True, text=True)
    if done.returncode:
        raise RuntimeError(f"store_load failed: {done.stderr.strip()}")
    return json.loads(done.stdout)


def first_pass(server, command):
    """Runs the tool's pass of --once against a server; gives its JSON
    output, or None when the server is gone. The pass asks each request
    until it is answered, and has no end time: against a dead server, it
    would try to connect forever, so the server is watched each second."""
    if not server.alive():
        return None
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    while True:
        try:
            out, err = process.communicate(timeout=1)
            break
        except subprocess.TimeoutExpired:
            if not server.alive():
                process.kill()
                process.communicate()
                return None
    if process.returncode:
        raise RuntimeError(f"store_load --once failed: {err.strip()}")
    return json.loads(out)


def expected_sizes(workload, servers):
    """The file of the requests of a workload for each server, with the
    size of each of its answers, which each server gives once, so that
    every server has seen every request before the runs. Without --gzip,
    the requests whose sizes differ between the servers are counted: all
    should give the same bytes. /health and the best block change with
    each block: they are not checked. A server that is gone gets no file."""
    lines = read_requests(os.path.join(POOLS, workload + ".tsv"))
    unique = list(dict.fromkeys(tuple(line) for line in lines))
    once = os.path.join(OUT, "files", f"{workload}-once.tsv")
    write_requests(once, unique)
    files, all_sizes = {}, {}
    for server in servers:
        samples = os.path.join(OUT, "files", f"{workload}-{server.name}-once.csv")
        extra = ["--once", "--connections", "4", "--threads", "4", "--timeout", str(TIMEOUT), "--samples", samples] + client_options()
        command = ["taskset", "-c", CLIENT_CPUS, TOOL, "run", server.url, once] + extra
        summary = first_pass(server, command)
        if summary is None:
            log(f"{server.name} is gone before its runs of {workload}: its part of the series ends")
            continue
        sizes = {}
        for row in csv.DictReader(open(samples)):
            if row["outcome"] == "answered" and row["status"] == "200":
                sizes[int(row["request"])] = int(row["bytes"])
        bad = summary["answered"] - summary["statuses"].get("200", 0) + summary["errors"] + summary["timeouts"]
        log(f"sizes of {workload} from {server.name}: {len(unique)} requests, {bad} not answered with 200")
        by_request = all_sizes[server.name] = {u: sizes.get(i, -1) for i, u in enumerate(unique)}
        changing = lambda target: target.startswith("/health") or target.startswith("/block/best")
        files[server.name] = os.path.join(OUT, "files", f"{workload}-{server.name}{'-gzip' if GZIP else ''}.tsv")
        write_requests(files[server.name], [line[:3] + [-1 if changing(line[2]) else by_request[tuple(line)]] + line[4:] for line in lines])
    if not GZIP and len(all_sizes) > 1:
        differ = [u[2] for u in unique if len({sizes[u] for sizes in all_sizes.values()}) > 1 and not changing(u[2])]
        log(f"sizes of {workload}: {len(differ)} requests of other sizes on the servers" + (f", such as {differ[0][:150]}" if differ else ""))
    return files


def client_options():
    """The options of the tool that say how the client asks: --gzip and
    --source."""
    source = option("--source")
    return (["--gzip"] if GZIP else []) + (["--source", source] if source else [])


def measure_run(server, servers, files, point, repetition, extra, workload, mixed=None):
    """One run of the tool against one server, with the measures around it."""
    raw_id = re.sub(r"[^A-Za-z0-9.-]+", "_", f"{LABEL}-{workload}-{server.name}-{point}-{repetition}-{time.strftime('%H%M%S')}")
    waited = wait_quiet(servers, cores=False)
    tips = {s.name: s.tip() for s in servers}
    before = read_sensors()
    load = os.getloadavg()[0]
    cpu, system, ooms = server.cpu(), server.cpu("system"), server.oom_kills()
    memory_start = server.memory()
    sampler = Sampler([server], SERVER_CPUS)
    started = time.strftime("%Y-%m-%d %H:%M:%S")
    clock = time.time()
    sampler.start()
    heavy = None
    try:
        if mixed:
            light_workload, rate, heavy_clients = mixed
            # the heavy clients run beside the light rate, in a thread of
            # their own; their result lands in the list
            heavy_results, heavy_thread = [], None
            if heavy_clients:
                heavy_args = ["--connections", str(heavy_clients), "--duration", str(DURATION), "--warmup", str(WARMUP), "--timeout", str(TIMEOUT)]
                heavy_thread = threading.Thread(target=lambda: heavy_results.append(tool(server.url, files[server.name], heavy_args, raw_id + "-heavy", CLIENT_CPUS)))
                heavy_thread.start()
            result = tool(server.url, LIGHT_FILES[server.name], extra, raw_id, CLIENT_CPUS)
            if heavy_thread:
                heavy_thread.join()
                heavy = heavy_results[0] if heavy_results else None
        else:
            result = tool(server.url, files[server.name], extra, raw_id, CLIENT_CPUS)
    finally:
        sampler.stop.set()
        sampler.join()
    wall = time.time() - clock
    after = read_sensors()
    alive = server.alive()
    # The cgroup of a server that died went with it: its processor time
    # and that of the other programs are unknown
    used = server.cpu() - cpu if alive else None
    used_system = server.cpu("system") - system if alive else None
    tips_after = {s.name: s.tip() for s in servers}
    memory_end = server.memory() if alive else (None, None, None)
    rows = sampler.rows
    ticks = os.sysconf("SC_CLK_TCK")
    client_cpu = result["client cpu s"] + (heavy["client cpu s"] if heavy else 0)
    # The busy time of the machine less that of the server and the client:
    # the three come from different counters, read at slightly different
    # times, so a quiet machine reads a little below 0 (to -0.23 cores in
    # the runs of 2026-12-04)
    other = (after["busy ticks"] - before["busy ticks"]) / ticks - used - client_cpu if alive else None
    latency = result["latency ms"]
    answered = result["answered"] + (heavy["answered"] if heavy else 0)
    row = {"label": LABEL, "workload": workload, "server": server.name, "mode": result["mode"] if not mixed else "mixed",
           "clients": result["connections"] if result["mode"] == "closed" else "", "rate": result["rate"] or "",
           "heavy clients": mixed[2] if mixed else "", "repetition": repetition, "started": started, "load before": round(load, 2),
           "load after": round(os.getloadavg()[0], 2), "requests/s": result["requests per second"],
           "MB/s": round(result["bytes per second"] / 1e6, 3), "answered": result["answered"], "statuses": json.dumps(result["statuses"]),
           "mismatches": result["mismatches"], "timeouts": result["timeouts"], "errors": result["errors"], "dropped": result["dropped"],
           "queued": result["queued"], "connect errors": result["connect errors"]}
    for key in ["min", "mean", "p50", "p90", "p95", "p99", "p99.9", "max"]:
        row[f"{key} ms"] = latency.get(key, "")
    # The processor time of the server covers the whole run, warm-up
    # included, and the answers only the measured window: a request costs
    # the processor time of a second divided by the answers of a second.
    row |= {"server cpu s": round(used, 3) if alive else "", "server system share": round(used_system / used, 3) if used else "",
            "server cpu ms/request": round(1000 * (used / wall) / (answered / DURATION), 4) if alive and answered else "",
            "server cores busy": round(used / wall, 2) if alive else "", "rss start MiB": memory_start[0], "rss max MiB": max((r["rss MiB"] for r in rows), default=""),
            "rss end MiB": memory_end[0], "hwm end MiB": memory_end[1], "cgroup max MiB": max((r["cgroup MiB"] or 0 for r in rows), default=""),
            "server cores MHz": round(sum(r["server cores MHz"] or 0 for r in rows) / len(rows)) if rows else "",
            "client cpu s": round(client_cpu, 3), "client busiest thread share": round(result["busiest thread cpu s"] / result["client wall s"], 3),
            "other cpu cores": round(other / wall, 3) if alive else "", "cpu °C before": before.get("cpu °C"), "cpu °C after": after.get("cpu °C"),
            "drives °C after": after["drives °C"], "throttle events": after["throttle"] - before["throttle"],
            "package throttle events": after["package throttle"] - before["package throttle"],
            "swap in pages": after["swap in pages"] - before["swap in pages"],
            "swap out pages": after["swap out pages"] - before["swap out pages"],
            "memory stall ms": after["memory stall ms"] - before["memory stall ms"],
            "tips before": json.dumps(tips), "tips after": json.dumps(tips_after), "tip moved": tips != tips_after,
            # another program took cores during the run, or a build started
            "disturbed": alive and (other / wall > max(DISTURBED, MAX_OTHER) or bool(watched_builds())),
            "waited s": waited, "alive": alive, "oom kills": server.oom_kills() - ooms if alive else "", "id": raw_id}
    if heavy:
        row |= {"heavy requests/s": heavy["requests per second"], "heavy p50 ms": heavy["latency ms"].get("p50", ""),
                "heavy p99 ms": heavy["latency ms"].get("p99", ""), "heavy errors": heavy["errors"] + heavy["timeouts"]}
    json.dump({"row": row, "tool": result, "heavy": heavy}, open(os.path.join(OUT, "raw", raw_id + ".json"), "w"), indent=1)
    with open(os.path.join(OUT, "raw", raw_id + "-memory.csv"), "w", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=["second", "server", "rss MiB", "hwm MiB", "cgroup MiB", "server cores MHz"])
        writer.writeheader()
        writer.writerows(rows)
    append_csv("runs.csv", [row])
    append_csv("classes.csv", [{"id": raw_id, "label": LABEL, "workload": workload, "server": server.name, "clients": row["clients"],
                                "rate": row["rate"], "heavy clients": row["heavy clients"], "repetition": repetition, "class": name,
                                "requests/s": c["requests per second"], "answered": c["answered"], "mismatches": c["mismatches"],
                                "errors": c["errors"] + c["timeouts"], **{f"{k} ms": c["latency ms"].get(k, "") for k in ["p50", "p90", "p99", "max"]}}
                               for name, c in result["classes"].items()])
    log(f"{server.name} {workload} {point} #{repetition}: {row['requests/s']:.1f}/s, p50 {row['p50 ms']} p99 {row['p99 ms']} ms, "
        f"cpu {row['server cpu ms/request']} ms/request, rss max {row['rss max MiB']} MiB, mismatches {row['mismatches']}, "
        f"errors {row['errors']}+{row['timeouts']}+{row['dropped']}, load {row['load before']}, other {row['other cpu cores']} cores"
        + (f", heavy {row['heavy requests/s']}/s" if heavy else "") + (", TIP MOVED" if row["tip moved"] else "")
        + (f", SWAP {row['swap in pages']} in {row['swap out pages']} out" if row["swap in pages"] or row["swap out pages"] else "")
        + ("" if alive else ", SERVER GONE") + (f", OOM KILL" if alive and row["oom kills"] else ""))
    return row


def run_series(folder):
    global OUT, TOOL, POOLS, LABEL, GZIP, DURATION, WARMUP, TIMEOUT, CLIENT_CPUS, SERVER_CPUS, LIGHT_FILES, MAX_OTHER
    OUT = os.path.abspath(folder)
    MAX_OTHER = float(option("--max-other", MAX_OTHER))
    os.makedirs(os.path.join(OUT, "raw"), exist_ok=True)
    os.makedirs(os.path.join(OUT, "files"), exist_ok=True)
    TOOL = os.path.abspath(option("--tool") or sys.exit("give --tool BIN"))
    POOLS = option("--pools") or sys.exit("give --pools DIR")
    workload = option("--workload") or sys.exit("give --workload NAME")
    LABEL = option("--label", "")
    GZIP = "--gzip" in ARGS
    DURATION, WARMUP = float(option("--duration", "10")), float(option("--warmup", "2"))
    TIMEOUT = float(option("--timeout", "60"))
    CLIENT_CPUS = option("--client-cpus", "0-%d" % (os.cpu_count() - 1))
    SERVER_CPUS = cpu_list(option("--server-cpus", "0"))
    repeat = int(option("--repeat", "2"))
    connections = option("--connections", "256")
    spec = [ARGS[i + 1:i + 4] for i, a in enumerate(ARGS) if a == "--server"]
    servers = [Server(*s) for s in spec] or sys.exit("give --server NAME URL PID")
    common = ["--duration", str(DURATION), "--warmup", str(WARMUP), "--timeout", str(TIMEOUT)] + client_options()
    if "--mixed" in ARGS:
        light, rate, counts = values("--mixed")
        points = [(f"{n} heavy", common + ["--rate", rate, "--connections", connections], (light, float(rate), int(n))) for n in counts.split(",")]
    elif "--rates" in ARGS:
        points = [(f"{r}/s", common + ["--rate", r, "--connections", connections], None) for r in option("--rates").split(",")]
    else:
        points = [(f"{n} clients", common + ["--connections", n], None) for n in option("--clients", "1").split(",")]
    waited = wait_quiet(servers)
    log(f"series {LABEL} {workload}: {[p[0] for p in points]}, servers {[s.name for s in servers]}, quiet after {waited} s, "
        f"load {os.getloadavg()[0]:.2f}, {read_sensors()}")
    files = expected_sizes(workload, servers)
    if "--mixed" in ARGS:
        LIGHT_FILES = expected_sizes(values("--mixed")[0], servers)
    gone = {s.name for s in servers if s.name not in files or ("--mixed" in ARGS and s.name not in LIGHT_FILES)}
    for point, extra, mixed in points:
        results = {s.name: [] for s in servers}
        for repetition in range(1, repeat + 1):
            for server in servers if repetition % 2 else servers[::-1]:
                if server.name in gone:
                    continue
                row = measure_run(server, servers, files, point, repetition, extra, workload, mixed)
                if (row["tip moved"] or row["disturbed"]) and row["alive"]:
                    log(("a block arrived" if row["tip moved"] else "another program took cores") + " during the run: run again")
                    row = measure_run(server, servers, files, point, f"{repetition}b", extra, workload, mixed)
                results[server.name].append(row)
                if not row["alive"]:
                    gone.add(server.name)
                    log(f"{server.name} is gone: its part of the series ends")
        for server in servers:
            rates = [r["requests/s"] for r in results[server.name]]
            if len(rates) >= 2 and server.name not in gone and min(rates) > 0 and max(rates) / min(rates) > 1.15:
                log(f"{server.name} {point}: the repetitions differ by more than 15 % ({rates}): a third run")
                measure_run(server, servers, files, point, repeat + 1, extra, workload, mixed)
    log(f"series {LABEL} {workload} done")


if __name__ == "__main__":
    if not ARGS or ARGS[0] not in ("pools", "run", "quiet") or (ARGS[0] != "quiet" and len(ARGS) < 2):
        sys.exit("usage: store_load.py pools DIR ... | run OUT ... | quiet: see the head of the script")
    if ARGS[0] == "quiet":
        MAX_OTHER = float(option("--max-other", MAX_OTHER))
        waited = wait_quiet([])
        log(f"quiet after {waited} s: load {os.getloadavg()}, {read_sensors()}")
    elif ARGS[0] == "pools":
        make_pools(ARGS[1])
    else:
        run_series(ARGS[1])
