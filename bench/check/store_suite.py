# The whole benchmark of servers of hw's routes against each other, such
# as haskoin-indexer against haskoin-store, in one setting of cores and
# memory: every route one request at a time, each kind of request under
# load, the open loop, light requests beside heavy pages, the overload, a
# soak, the floor of the load client, then the report of tables and
# charts. It runs the tools beside it, in order, and resumes where it
# stopped.
#
#   python3 -I bench/check/store_suite.py OUT --label LABEL
#       --server NAME URL PID [--server NAME URL PID...]
#       --rpc URL [--cookie FILE] [--inputs-from NAME]
#       [--address ADDRESS...] [--source ADDRESS] [--cold DIR...]
#       [--client-cpus CPUS] [--max-other CORES] [--max-load LOAD]
#       [--restart NAME COMMAND...] [--tool BIN]
#       [--steps STEP,...] [--from STEP] [--quick] [--dry-run]
#
# Why this script: each tool measures one thing, and the method that
# makes their numbers comparable (the order of the steps, the counts of
# clients and the lengths of the runs, the rates taken from each server's
# capacity, what to do when a server dies) was in shell scripts of one
# machine. This script holds that method, the one of the benchmark of
# 2026-12-06, and nothing of a machine: it measures the servers that it
# is given, takes their cores from their processes, and skips with a
# reason each step that the machine cannot run.
#
# What must run before it:
#
# - a Bitcoin Core node, not pruned; --rpc is its RPC,
#   http://[USER:PASSWORD@]HOST:PORT, and --cookie its cookie file when
#   the URL has no user;
# - each server, at the node's height, in a cgroup of its own (the
#   measures of a server are those of every process of its cgroup: a
#   container counts with its database), on cores of its own and under a
#   memory limit without swap, the same for all in a setting. For example:
#
#     systemd-run --user --scope -p MemoryMax=8G -p MemorySwapMax=0 \
#         taskset -c 0-3 haskoin-indexer --net btctest4 --node DIR \
#         --dir INDEX --port 3001 --cores 4 +RTS -N4 -RTS > LOG 2>&1 &
#     taskset -c 0-3 podman run -d --name store --memory 8g \
#         --memory-swap 8g ... haskoin-store ... +RTS -N4
#
#   (taskset goes around podman: rootless podman may have no cpuset
#   controller, and the container inherits the cores.) PID is that of one
#   process of the server: $! after the first, podman inspect -f
#   '{{.State.Pid}}' store after the second;
# - Python 3, curl, taskset, and a C compiler (cc) or a load client
#   already built from store_load.c (--tool).
#
# Each --server is a name, its URL and the pid of one of its processes,
# in the order of the runs: at each point of a series, the servers in
# turn A B C, then back C B A. The first is the reference of the timing,
# whose times the others are compared with. --inputs-from names the
# server whose answers give the inputs of the requests (the first by
# default). --address names the busy addresses of the heavy pages (by
# default the busiest seen in some blocks). --label names the setting,
# such as small: a second setting (8 cores, say) is a second call with
# the servers started again and another label, into the same OUT; it
# asks the same requests and the same inputs of the timing, and the
# report holds both.
#
# The suite checks that no two servers share a cgroup, nor a server the
# suite; it gives the load client the cores that no server has
# (--client-cpus to choose them), and runs on those cores itself. During
# its steps it writes the context switches of each server's threads each
# second (logs/ctx-LABEL-TIME.csv), which the report gives per request.
#
# The steps, in their order; --steps STEP,... runs some of them, --from
# STEP starts at one:
#
# - tool: the load client, built from store_load.c into OUT/bin, unless
#   --tool gives one; pools: the requests of each workload, made once for
#   OUT from the node and a server (store_load.py pools, OUT/pools);
# - timing: every route one request at a time, warm (store_timing.py),
#   with the processor time of a request; timing-gzip and timing-zstd: the
#   same with gzip, then zstd, asked from --source, an address of another
#   interface of this machine (the indexer compresses nothing for a client
#   on its own loopback);
#   timing-cold: a few questions after the pages of every file under the
#   --cold folders (the index, the node's blocks, haskoin-store's
#   database) are dropped from the memory of the system;
# - sync, then health, blocks, tx1, tx100, raw100, bal1, bal100, addrtx,
#   unspent100, blocktxs: the closed loop of each workload, 1 to 128
#   clients: the most answers a second that a server gives, and its
#   latency as the clients grow;
# - heavytxs, heavyunspent: pages of 200,000 items, 1 to 16 clients: the
#   time and the memory of the largest answers;
# - gzip and zstd: the sync again, with gzip, then zstd, asked from
#   --source;
# - open: the sync at fixed rates, 25, 50, 75 and 90 % of each server's
#   capacity and 110 % of the largest: the latency of a load that a
#   server can carry, counted from the time each request was due;
# - mixed: light requests (balances and transactions) at 20 % of the
#   smallest capacity on bal1, beside 0, 2 and 8 clients that ask pages
#   of 200,000 transactions: whether heavy pages starve light requests;
# - overload: the sync with 256 and 512 clients; overload-heavytxs and
#   overload-heavyunspent: pages with 16 and 64 clients, each followed by
#   after-heavytxs or after-heavyunspent, one client of balances: what a
#   server does with more than it can serve, and how it answers after;
# - soak: the sync at 70 % of each server's capacity for 5 minutes: its
#   memory and its latency over time;
# - floor: the load client against its own trivial server on the
#   servers' cores, the servers idle: the most answers a second that the
#   client drives, and the latency that it and the machine add at the
#   rates of the open loop, which the measures of a server must stay
#   above;
# - report: the tables and charts of everything in OUT (load_report.py,
#   into OUT/report).
#
# The capacity of a server on a workload is that of the report: the most
# answers of status 200 a second at a point of its closed loop where it
# refused under 1 % of the requests (haskoin-store answers 429 past its
# limit of long requests), the median of the runs of that point. The
# steps open, mixed and soak take the capacities on sync and bal1 from
# the runs so far, and are skipped with the reason while they are
# missing.
#
# A server that a step kills, such as by its memory limit under the
# overload: the suite keeps what it can still read of it (the memory of
# its cgroup in its last second, the lines of the journal about a kill)
# in logs/gone-NAME-TIME.txt. With --restart NAME COMMAND, it then runs
# COMMAND, a shell command that starts the server again (in its cgroup,
# under its limit, its own output sent to a file) and prints the pid of
# one of its processes on its last line; the command runs on the cores
# that the server had. The suite waits until the server answers at the
# node's height, and goes on. Without --restart, it stops, and says how to
# go on.
#
# Resuming: each measuring step that ends is written in steps.tsv with
# its label; a later call with the same label skips it, so that the same
# command, called again after a stop, goes on where it stopped. A step
# that was cut short runs again whole. A step named by --steps, or at or
# after --from, runs even when done. tool and pools run when their result
# is missing, and report always.
#
# The waits for a quiet machine are those of the tools: before a series,
# store_load.py waits until everything but the servers keeps fewer than
# --max-other cores busy (0.3 by default) and no build of another project
# runs (accepted from a --max-other of 1); before a case, store_timing.py
# waits until the load average is under --max-load (6 by default). Each
# wait says what it waits for. On a machine that other work keeps busy, a
# high --max-other and --max-load let a trial run.
#
# --dry-run prints what the suite finds and every command of each step,
# with the capacities so far, and runs nothing. --quick runs the same
# steps short, with few points and one run a point, in OUT/quick, to try
# a setup before the long run: about 15 minutes with two servers on
# testnet4, whose numbers are not for a report (runs this short give no
# context switches). The full run took about 4 hours with three servers on
# testnet4 (2026-12-06).
#
# Files of OUT: bin/ and pools/, then in OUT, or OUT/quick: timing/
# (LABEL-warm, LABEL-gzip, LABEL-zstd and LABEL-cold, of store_timing.py),
# runs/ (of store_load.py: every run, told apart by its label: LABEL,
# "LABEL gzip", "LABEL zstd", "LABEL overload", "LABEL after overload",
# "LABEL soak"), floor/LABEL,
# report/, logs/ (LABEL.log, the output of every step; the context
# switches; the evidence of each death and the output of each restart),
# settings.json (the text of each setting for the charts) and steps.tsv.
# Each tool's head says how to read its files; the report's tables are
# the place to start.
import argparse, dataclasses, glob, json, os, re, shlex, shutil, signal, socket, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
# The tools beside this script are imported for their functions: python3
# -I leaves this folder out of the path, and the imports must leave no
# cache in it
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
import load_report, store_load  # noqa: E402

# ---------------------------------------------------------------- the method

# The workloads of store_load.py pools, in the order of the steps
LIGHT = ["health", "blocks", "tx1", "tx100", "raw100", "bal1", "bal100", "addrtx", "unspent100", "blocktxs"]
HEAVY = ["heavytxs", "heavyunspent"]
# The codings asked of the servers from --source, as hw asks gzip
CODINGS = ["gzip", "zstd"]


@dataclasses.dataclass(frozen=True)
class Method:
    """The series of each step, as options of store_load.py run (without
    --repeat, a server runs twice at each point, A B C C B A, and a third
    time when the two differ by more than 15 %), and of the other tools."""
    sync: list
    light: list
    heavy: list
    open: list
    open_shares: tuple
    mixed: list
    mixed_heavy: str
    overload: list
    heavy_overload: list
    after: list
    soak: list
    floor_clients: tuple
    floor_closed: list
    floor_open: list
    timing: list


# The method of the benchmark of 2026-12-06, whose report says why each
# number
FULL = Method(
    sync=["--clients", "1,2,4,8,16,32,64,128", "--warmup", "3", "--duration", "15"],
    light=["--clients", "1,2,4,8,16,32,64,128", "--warmup", "2", "--duration", "10"],
    # past 16 clients, pages of 200,000 items take GiBs at once
    heavy=["--clients", "1,2,4,8,16", "--warmup", "3", "--duration", "15", "--timeout", "120"],
    # once a point; 256 connections leave no request of these rates
    # waiting for one
    open=["--connections", "256", "--warmup", "3", "--duration", "30", "--repeat", "1"],
    open_shares=(0.25, 0.5, 0.75, 0.9),
    mixed=["--connections", "64", "--warmup", "3", "--duration", "15", "--timeout", "120"],
    mixed_heavy="0,2,8",
    overload=["--clients", "256,512", "--warmup", "3", "--duration", "15"],
    # a kill is a result here, and the machine is not quiet after one
    # (the kernel frees GiBs, a server starts again): no wait for it
    heavy_overload=["--clients", "16,64", "--warmup", "0", "--duration", "30", "--timeout", "300", "--repeat", "1", "--max-other", "100"],
    after=["--clients", "1", "--warmup", "1", "--duration", "5", "--repeat", "1", "--max-other", "100"],
    soak=["--connections", "256", "--warmup", "3", "--duration", "300", "--repeat", "1"],
    floor_clients=(1, 16, 128),
    floor_closed=["--warmup", "2", "--duration", "10"],
    floor_open=["--warmup", "2", "--duration", "15"],
    timing=[])

# The same steps, short and with few points, to try a setup
QUICK = Method(
    sync=["--clients", "1,8", "--warmup", "1", "--duration", "2", "--repeat", "1"],
    light=["--clients", "1,8", "--warmup", "1", "--duration", "2", "--repeat", "1"],
    heavy=["--clients", "1,2", "--warmup", "1", "--duration", "3", "--timeout", "60", "--repeat", "1"],
    open=["--connections", "256", "--warmup", "1", "--duration", "3", "--repeat", "1"],
    open_shares=(0.5,),
    mixed=["--connections", "64", "--warmup", "1", "--duration", "3", "--timeout", "60", "--repeat", "1"],
    mixed_heavy="0,2",
    overload=["--clients", "256", "--warmup", "1", "--duration", "3", "--repeat", "1"],
    heavy_overload=["--clients", "16", "--warmup", "0", "--duration", "5", "--timeout", "60", "--repeat", "1", "--max-other", "100"],
    after=["--clients", "1", "--warmup", "1", "--duration", "2", "--repeat", "1", "--max-other", "100"],
    soak=["--connections", "256", "--warmup", "1", "--duration", "10", "--repeat", "1"],
    floor_clients=(1, 16),
    floor_closed=["--warmup", "1", "--duration", "2"],
    floor_open=["--warmup", "1", "--duration", "2"],
    timing=["--repeat", "2"])

# The open loop: one rate past the largest capacity, where each server
# takes more than it serves
OPEN_PAST = 1.1
# The light requests beside heavy pages: a share of the smallest capacity
# on bal1, a rate that every server serves alone
LIGHT_SHARE = 0.2
# The soak: a share of each server's own capacity on the sync, a load
# that it carries, held long
SOAK_SHARE = 0.7
# The floor: one rate past the servers' capacities, where the client
# itself shows; the size of each answer of the trivial server, sent in
# chunks; the client's threads (the tool's default)
FLOOR_PAST = 20000
FLOOR_SIZE = 4000
CLIENT_THREADS = 8
# The seconds that a server may take to reach the node's height, at the
# start or after a restart
AT_HEIGHT = 1800

# The steps, in their order; those that measure nothing run whenever
# their result is missing (tool, pools) or always (report)
STEPS = (["tool", "pools", "timing"] + [f"timing-{c}" for c in CODINGS] + ["timing-cold", "sync"] + LIGHT + HEAVY
         + CODINGS + ["open", "mixed", "overload"] + [f"{kind}-{w}" for w in HEAVY for kind in ("overload", "after")]
         + ["soak", "floor", "report"])
PREPARING = {"tool", "pools", "report"}


class Stop(Exception):
    """Ends the suite with a message that says why, and how to go on."""


@dataclasses.dataclass
class Server:
    name: str
    url: str
    pid: int


@dataclasses.dataclass
class Command:
    argv: list
    stdout: str = None        # a file for its output; else the log
    background: bool = False  # runs beside the next commands of its step, stopped at the step's end
    port: int = None          # a background command is ready when this port takes connections


@dataclasses.dataclass
class Step:
    name: str
    commands: list = dataclasses.field(default_factory=list)
    skip: str = ""            # why the step cannot run now
    files: dict = dataclasses.field(default_factory=dict)  # written before its commands


@dataclasses.dataclass
class Facts:
    """What the plan takes from the machine and from the results so far,
    read by read_facts, so that the plan itself reads nothing."""
    servers: list
    processes: dict      # the pids of each server's cgroup, by its name
    server_cpus: list    # the cores of the servers, together
    client_cpus: list
    tool: str
    tool_ready: str      # why the tool needs no build, or ""
    pools_ready: bool
    capacities: dict     # {workload: {server: answers a second}}, of this label
    timing_inputs: str   # the inputs of the timing of an earlier setting, or None
    source_problem: str  # why --source cannot serve, or ""
    cold_problem: str    # why --cold cannot drop the pages, or ""
    settings: dict       # {label: {"text": ..., "limit MiB": ...}}
    ctx_log: str
    floor_port: int


# ---------------------------------------------------------------- the plan


def cpu_text(cores):
    """A list of cores as taskset takes it: [0, 1, 2, 3, 8] gives 0-3,8."""
    runs, start = [], None
    for i, core in enumerate(cores):
        if start is None:
            start = core
        if i + 1 == len(cores) or cores[i + 1] != core + 1:
            runs.append(f"{start}-{core}" if core > start else str(start))
            start = None
    return ",".join(runs)


def open_rates(method, capacities):
    """The rates of the open loop: the shares of each capacity, and one past
    the largest; at least 1 a second, each once."""
    caps = list(capacities.values())
    return sorted({max(1, round(c * share)) for c in caps for share in method.open_shares} | {max(1, round(OPEN_PAST * max(caps)))})


def missing_capacity(config, facts, workload):
    """Why the capacities on a workload are not there for every server, or
    ""."""
    found = facts.capacities.get(workload, {})
    lacking = [s.name for s in facts.servers if s.name not in found]
    return (f"no capacity of {', '.join(lacking)} on {workload} with the label {config.label!r} yet: "
            f"the step {workload} gives it, at a point where the server refused under 1 % of the requests") if lacking else ""


def plan(config, facts):
    """Every step of the suite, with its commands or why it is skipped,
    from the options and the facts. Pure: the same inputs give the same
    plan, which --dry-run prints and the run follows."""
    m = QUICK if config.quick else FULL
    label, base, shared = config.label, config.base, config.out
    name = load_report.file_name(label)
    client = ["taskset", "-c", cpu_text(facts.client_cpus)]
    python = lambda script: client + [sys.executable, "-I", os.path.join(HERE, script)]
    cookie = ["--cookie", config.cookie] if config.cookie else []
    addresses = ["--address"] + config.address if config.address else []
    pools = os.path.join(shared, "pools")
    runs = os.path.join(base, "runs")
    every = [a for s in facts.servers for a in ("--server", s.name, s.url, str(s.pid))]
    max_other = ["--max-other", config.max_other] if config.max_other else []

    def series(step, series_label, workload, options, servers=every):
        # a series' own --max-other wins: store_load.py takes the first
        quiet = [] if "--max-other" in options else max_other
        return Step(step, [Command(python("store_load.py") + ["run", runs, "--tool", facts.tool, "--pools", pools] + servers
                                   + ["--client-cpus", cpu_text(facts.client_cpus), "--server-cpus", cpu_text(facts.server_cpus),
                                      "--label", series_label, "--workload", workload] + options + quiet)])

    def timing(kind, extra, inputs):
        folder = os.path.join(base, "timing", f"{name}-{kind}")
        named = [a for s in facts.servers for a in ("--server", s.name, s.url)]
        pids = ["--pid"] + [f"{s.name}={','.join(map(str, facts.processes[s.name]))}" for s in facts.servers]
        given = ["--inputs", inputs] if inputs else addresses
        max_load = ["--max-load", config.max_load] if config.max_load else []
        return Step(f"timing-{kind}" if kind != "warm" else "timing",
                    [Command(python("store_timing.py") + [folder] + named + ["--inputs-from", config.inputs_from, "--rpc", config.rpc]
                             + cookie + given + extra + pids + ["--label", f"{label}, {kind}"] + max_load + m.timing)])

    def skipped(step, reason):
        return Step(step, skip=reason)

    steps = []
    built = os.path.join(shared, "bin", "store_load")
    steps.append(skipped("tool", facts.tool_ready) if facts.tool_ready else
                 Step("tool", [Command(["cc", "-std=c11", "-O2", "-Wall", "-Wextra", "-pthread", "-o", built,
                                        os.path.join(HERE, "store_load.c"), "-lm"])]))
    inputs_url = next(s.url for s in facts.servers if s.name == config.inputs_from)
    steps.append(skipped("pools", f"the requests of {pools} are made already; remove the folder for new ones") if facts.pools_ready else
                 Step("pools", [Command(python("store_load.py") + ["pools", pools, "--rpc", config.rpc] + cookie
                                        + ["--indexer", inputs_url] + addresses)]))
    # every setting asks the inputs of the first setting's timing
    warm_inputs = os.path.join(base, "timing", f"{name}-warm", "inputs.json")
    steps.append(timing("warm", [], facts.timing_inputs))
    coded = lambda coding: ["--encoding", coding, "--source", config.source]
    steps += [skipped(f"timing-{c}", facts.source_problem) if facts.source_problem else
              timing(c, coded(c), facts.timing_inputs or warm_inputs) for c in CODINGS]
    steps.append(skipped("timing-cold", facts.cold_problem) if facts.cold_problem else
                 timing("cold", ["--cold"] + config.cold, facts.timing_inputs or warm_inputs))
    steps.append(series("sync", label, "sync", m.sync))
    steps += [series(w, label, w, m.light) for w in LIGHT]
    steps += [series(w, label, w, m.heavy) for w in HEAVY]
    steps += [skipped(c, facts.source_problem) if facts.source_problem else
              series(c, f"{label} {c}", "sync", m.sync + coded(c)) for c in CODINGS]
    sync_problem = missing_capacity(config, facts, "sync")
    rates = open_rates(m, facts.capacities["sync"]) if not sync_problem else []
    steps.append(skipped("open", sync_problem) if sync_problem else
                 series("open", label, "sync", ["--rates", ",".join(map(str, rates))] + m.open))
    light_problem = missing_capacity(config, facts, "bal1")
    light_rate = max(1, round(LIGHT_SHARE * min(facts.capacities["bal1"].values()))) if not light_problem else 0
    steps.append(skipped("mixed", light_problem) if light_problem else
                 series("mixed", label, "heavytxs", ["--mixed", "light", str(light_rate), m.mixed_heavy] + m.mixed))
    steps.append(series("overload", f"{label} overload", "sync", m.overload))
    for w in HEAVY:
        steps.append(series(f"overload-{w}", f"{label} overload", w, m.heavy_overload))
        steps.append(series(f"after-{w}", f"{label} after overload", "bal1", m.after))
    if sync_problem:
        steps.append(skipped("soak", sync_problem))
    else:
        # one server at a time, each at its own rate
        soaks = [series("soak", f"{label} soak", "sync", ["--rates", str(max(1, round(SOAK_SHARE * facts.capacities["sync"][s.name])))] + m.soak,
                        ["--server", s.name, s.url, str(s.pid)]) for s in facts.servers]
        steps.append(Step("soak", [c for step in soaks for c in step.commands]))
    steps.append(floor_step(m, config, facts, client, python, rates))
    steps.append(report_step(config, facts, python))
    return steps


def floor_step(m, config, facts, client, python, rates):
    """The load client against its own trivial server, on the servers'
    cores: closed loops, then open loops at the rates of the open loop and
    one past them."""
    folder = os.path.join(config.base, "floor", load_report.file_name(config.label))
    requests, url = os.path.join(folder, "requests.tsv"), f"http://127.0.0.1:{facts.floor_port}"
    run = lambda options, out: Command(client + [facts.tool, "run", url, requests] + options, stdout=os.path.join(folder, out))
    serve = Command(["taskset", "-c", cpu_text(facts.server_cpus), facts.tool, "serve", str(facts.floor_port),
                     "--threads", str(len(facts.server_cpus)), "--size", str(FLOOR_SIZE), "--chunked"], background=True, port=facts.floor_port)
    quiet = Command(python("store_load.py") + ["quiet"] + (["--max-other", config.max_other] if config.max_other else []))
    # past the open loop's rates, even those of servers faster than the
    # reference's
    past = max(FLOOR_PAST, 2 * max(rates, default=0))
    return Step("floor", [quiet, serve]
                + [run(["--connections", str(c), "--threads", str(CLIENT_THREADS)] + m.floor_closed, f"closed-{c}.json") for c in m.floor_clients]
                + [run(["--connections", "256", "--threads", str(CLIENT_THREADS), "--rate", str(r)] + m.floor_open, f"open-{r}.json")
                   for r in rates + [past]],
                files={requests: f"x\tGET\t/x\t{FLOOR_SIZE}\t-\n"})


def report_step(config, facts, python):
    """The report of every setting of OUT (or OUT/quick): the folders of
    each are named whether or not they exist yet; the report leaves out
    those that do not."""
    base, labels = config.base, list(facts.settings)
    names = [load_report.file_name(label) for label in labels]
    settings = [f"{label}={value['text']}" for label, value in facts.settings.items()]
    settings += [f"{label} {c}={value['text']}, {c} asked" for c in CODINGS for label, value in facts.settings.items()]
    limits = [f"{label}={value['limit MiB']}" for label, value in facts.settings.items() if value.get("limit MiB")]
    logs = sorted(set(glob.glob(os.path.join(base, "logs", "ctx-*.csv"))) | {facts.ctx_log})
    return Step("report", [Command(python("load_report.py") + [os.path.join(base, "report"), "--runs", os.path.join(base, "runs"),
                                                               "--setting"] + settings + (["--limit"] + limits if limits else [])
                                   + ["--timing"] + [f"{n}-{kind}={os.path.join(base, 'timing', f'{n}-{kind}')}" for n in names for kind in ["warm"] + CODINGS + ["cold"]]
                                   + ["--soak"] + [f"{label} soak" for label in labels] + ["--ctx"] + logs
                                   + ["--floor"] + [os.path.join(base, "floor", n) for n in names])])


def chosen(config):
    """The steps to run, in their order, and those that the user named,
    which run even when done."""
    order = STEPS[STEPS.index(config.from_step):] if config.from_step else STEPS
    if config.steps:
        order = [s for s in order if s in config.steps]
    return order, set(order) if config.from_step or config.steps else set()


# ---------------------------------------------------------------- the machine


def alive(pid):
    """Whether a process lives: a zombie, dead but not yet reaped, does not."""
    try:
        return open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


def cgroup_file(pid, name):
    try:
        return open(os.path.join(store_load.cgroup_of(pid), name)).read().strip()
    except (OSError, RuntimeError):
        return ""


def allowed_cores(pid):
    for line in open(f"/proc/{pid}/status"):
        if line.startswith("Cpus_allowed_list:"):
            return store_load.cpu_list(line.split(":", 1)[1].strip())
    return []


def node_rpc(config, method, *params):
    try:
        return store_load.Node(config.rpc, config.cookie).batch([(method, list(params))])[0]
    except (OSError, ValueError, RuntimeError) as error:
        raise Stop(f"the node's RPC {config.rpc} does not answer {method}: {error}")


def height(server):
    try:
        return store_load.fetch_json(server.url, "/block/best?notx=true")["height"]
    except Exception:
        return None


def check_servers(servers):
    """Stops when a server is not running, or when two servers, or a server
    and the suite, share a cgroup: the measures of one would count the
    others' processes."""
    for s in servers:
        if not alive(s.pid):
            raise Stop(f"the pid {s.pid} of {s.name} runs no process: start the server, then give the pid of one of its processes")
    try:
        groups = {s.name: store_load.cgroup_of(s.pid) for s in servers}
        own = store_load.cgroup_of(os.getpid())
    except RuntimeError:
        raise Stop("this machine has no unified cgroup hierarchy (cgroup v2), on which the measures of store_load.py stand")
    for s in servers:
        others = [o for o, g in groups.items() if g == groups[s.name] and o != s.name] + (["the suite itself"] if groups[s.name] == own else [])
        if others:
            raise Stop(f"{s.name} shares its cgroup {groups[s.name]} with {', '.join(others)}: start each server in a cgroup of "
                       "its own, such as with systemd-run --user --scope or in a container (see the head of the script)")


def memory_text(pid):
    """The memory limit of a server's cgroup, as the charts give it, and in
    MiB (None without a limit)."""
    limit = cgroup_file(pid, "memory.max")
    if not limit.isdigit():
        return "no memory limit", None
    return f"{int(limit) / 2**30:g} GiB", int(limit) // 2**20


def setting(config, servers, cores):
    """The text of the setting for the charts (the node's chain, and the
    cores and memory of each server), and the memory limit of its servers
    when they share one."""
    chain = node_rpc(config, "getblockchaininfo")["chain"]
    memory = {s.name: memory_text(s.pid) for s in servers}
    each = {s.name: f"{len(cores[s.name])} cores and {memory[s.name][0]}" for s in servers}
    limits = {limit for _, limit in memory.values()}
    if len(set(each.values())) == 1:
        text = f"{chain}, {next(iter(each.values()))} each"
    else:
        text = f"{chain}, " + ", ".join(f"{name} on {what}" for name, what in each.items())
    return {"text": text, "limit MiB": limits.pop() if len(limits) == 1 else None}


def client_cores(config, server_cpus):
    """The cores of the load client: those of --client-cpus, or else those
    of the suite that no server has; all of the suite's when the servers
    have them all. Says when the client takes from the servers."""
    given = store_load.cpu_list(config.client_cpus) if config.client_cpus else None
    mine = sorted(os.sched_getaffinity(0))
    cores = given or [c for c in mine if c not in server_cpus] or mine
    if set(cores) & set(server_cpus):
        say(f"the load client's cores {cpu_text(cores)} overlap the servers' {cpu_text(server_cpus)}: "
            "it takes from the servers, and their numbers are lower")
    return cores


def read_machine(config, servers):
    """What the plan needs from the machine that does not change during a
    call: the cores, the address of compression, the folders of the cold timing,
    the setting. Says what it finds, and what does not look right."""
    cores = {s.name: allowed_cores(s.pid) for s in servers}
    server_cpus = sorted({c for cs in cores.values() for c in cs})
    client_cpus = client_cores(config, server_cpus)
    for s in servers:
        swap = cgroup_file(s.pid, "memory.swap.max")
        if swap not in ("", "0"):
            say(f"{s.name} may swap (memory.swap.max of its cgroup: {swap}): its memory limit then holds less")
        say(f"{s.name}: pid {s.pid}, cores {cpu_text(cores[s.name])}, {memory_text(s.pid)[0]}, {s.url}")
    say(f"the load client on cores {cpu_text(client_cpus)}")
    return {"server_cpus": server_cpus, "client_cpus": client_cpus, "source_problem": source_problem(config.source),
            "cold_problem": cold_problem(config.cold), "setting": setting(config, servers, cores), "cores": cores}


def source_problem(source):
    """Why compression cannot be measured from the address of --source, or
    ""."""
    if not source:
        return "no --source: compression is measured from another address of this machine, which the indexer takes for another machine"
    if source.startswith("127."):
        return f"--source {source} is on the loopback, for which the indexer compresses nothing"
    try:
        with socket.socket() as probe:
            probe.bind((source, 0))
    except OSError as error:
        return f"--source {source} is no address of this machine ({error.strerror})"
    return ""


def cold_problem(folders):
    """Why the pages of the files of --cold cannot be dropped, or "":
    posix_fadvise needs to open each file, and a file left in the caches
    would make the cold timing warm without a word."""
    if not folders:
        return "no --cold: give the folders of the servers' files (the indexes, the node's blocks, haskoin-store's database)"
    for folder in folders:
        if not os.path.isdir(folder):
            return f"--cold {folder} is not a folder"
        for root, _, names in os.walk(folder):
            closed = [n for n in names if not os.access(os.path.join(root, n), os.R_OK)]
            if closed:
                return f"{len(closed)} files of {root}, such as {closed[0]}, cannot be read, so their pages cannot be dropped"
    return ""


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def read_settings(config, current):
    """The settings of OUT so far, with the current one."""
    path = os.path.join(config.base, "settings.json")
    found = json.load(open(path)) if os.path.exists(path) else {}
    return found | {config.label: current}


def read_capacities(config):
    """The capacity of each server on each workload, for the label, from
    the runs so far: those of the report (load_report.py)."""
    runs = os.path.join(config.base, "runs")
    if not os.path.exists(os.path.join(runs, "runs.csv")):
        return {}
    found = {}
    for row in load_report.capacities(load_report.summary(load_report.read_runs([runs])), config.label):
        found.setdefault(row["workload"], {})[row["server"]] = row["most requests/s"]
    return found


def read_facts(config, servers, machine, ctx_log, floor_port):
    tool = config.tool or os.path.join(config.out, "bin", "store_load")
    source = os.path.join(HERE, "store_load.c")
    tool_ready = ("given by --tool" if config.tool else
                  "built already from store_load.c" if os.path.exists(tool) and os.path.getmtime(tool) >= os.path.getmtime(source) else "")
    name = load_report.file_name(config.label)
    earlier = sorted(p for p in glob.glob(os.path.join(config.base, "timing", "*-warm", "inputs.json"))
                     if os.path.basename(os.path.dirname(p)) != f"{name}-warm")
    processes = {s.name: [int(p) for p in cgroup_file(s.pid, "cgroup.procs").split()] or [s.pid] for s in servers}
    return Facts(servers=servers, processes=processes, server_cpus=machine["server_cpus"], client_cpus=machine["client_cpus"],
                 tool=tool, tool_ready=tool_ready, pools_ready=os.path.exists(os.path.join(config.out, "pools", "inputs.json")),
                 capacities=read_capacities(config), timing_inputs=earlier[0] if earlier else None,
                 source_problem=machine["source_problem"], cold_problem=machine["cold_problem"],
                 settings=read_settings(config, machine["setting"]), ctx_log=ctx_log, floor_port=floor_port)


# ---------------------------------------------------------------- the run


LOG = None


def say(text):
    """A line of the suite, with the time, on the screen and in the log."""
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {text}"
    print(line, flush=True)
    if LOG:
        LOG.write(line + "\n")
        LOG.flush()


class Watch(threading.Thread):
    """Each second, the context switches of each server's threads, written
    to a log for the report: the sum over every thread ever seen of every
    process of its cgroup, voluntary and involuntary (a thread that ends
    keeps its last count), and the threads seen. It keeps the memory of
    each server's cgroup in its last second too: the evidence of a kill."""

    def __init__(self, servers, path):
        super().__init__(daemon=True)
        self.servers, self.path, self.stop = servers, path, threading.Event()
        self.seen = {s.name: {} for s in servers}
        self.memory = {}

    def sample(self, server):
        counts, group = self.seen[server.name], store_load.cgroup_of(server.pid)
        for pid in open(os.path.join(group, "cgroup.procs")).read().split():
            try:
                tasks = os.listdir(f"/proc/{pid}/task")
            except OSError:
                continue
            for task in tasks:
                try:
                    fields = dict(line.split(":", 1) for line in open(f"/proc/{pid}/task/{task}/status") if ":" in line)
                    counts[(pid, task)] = (int(fields["voluntary_ctxt_switches"]), int(fields["nonvoluntary_ctxt_switches"]))
                except (OSError, KeyError, ValueError):
                    pass
        self.memory[server.name] = (time.strftime("%H:%M:%S"), {name: cgroup_file(server.pid, name).replace("\n", ", ")
                                                                 for name in ("memory.current", "memory.peak", "memory.max", "memory.events")})
        return sum(v for v, _ in counts.values()), sum(i for _, i in counts.values()), len(counts)

    def run(self):
        with open(self.path, "a") as out:
            if out.tell() == 0:
                out.write("time," + ",".join(f"{s.name} voluntary,{s.name} involuntary,{s.name} threads seen" for s in self.servers) + "\n")
            while not self.stop.is_set():
                row = [time.strftime("%Y-%m-%d %H:%M:%S")]
                for server in self.servers:
                    try:
                        row += [str(v) for v in self.sample(server)]
                    except (OSError, RuntimeError):
                        row += ["", "", ""]
                out.write(",".join(row) + "\n")
                out.flush()
                self.stop.wait(1)


def journal(since="-15min"):
    """The lines of the user's journal and of the kernel's about a kill, as
    far as this user may read them."""
    if not shutil.which("journalctl"):
        return ["no journalctl on this machine"]
    lines = []
    for scope in (["--user"], ["-k"]):
        done = subprocess.run(["journalctl", *scope, "--since", since, "--no-pager", "-q"], capture_output=True, text=True)
        # whole words: "bloomfilter" holds "oom"
        found = [line for line in done.stdout.splitlines() if re.search(r"\boom|out of memory|\bkill", line, re.I)]
        lines += [f"journalctl {' '.join(scope)}: " + (f"{len(found)} lines about a kill" if found else
                                                        f"nothing about a kill{': ' + done.stderr.strip() if done.returncode else ''}")] + found
    return lines


def keep_evidence(server, watch, logs):
    """Writes what can still be read of a server that is gone; gives the
    line to say."""
    path = os.path.join(logs, f"gone-{server.name}-{time.strftime('%Y%m%d-%H%M%S')}.txt")
    when, memory = watch.memory.get(server.name, (None, {}))
    events = dict(e.split() for e in memory.get("memory.events", "").split(", ") if " " in e)
    lines = [f"{server.name} ({server.url}, pid {server.pid}) is gone at {time.strftime('%Y-%m-%d %H:%M:%S')}"]
    lines += [f"its cgroup at {when}, its last second seen:"] + [f"  {k}: {v}" for k, v in memory.items()] if when else ["its cgroup was never read"]
    with open(path, "w") as out:
        out.write("\n".join(lines + journal()) + "\n")
    current, limit = memory.get("memory.current", ""), memory.get("memory.max", "")
    held = f"{int(current) // 2**20:,} MiB of {int(limit) // 2**20:,}" if current.isdigit() and limit.isdigit() else "an unknown memory"
    return f"{server.name} is gone: its cgroup held {held} at {when}, oom_kill {events.get('oom_kill', '?')}; evidence in {path}"


def wait_at_height(config, servers):
    """Waits until each server answers at the node's height, AT_HEIGHT
    seconds at most, and says each minute what it waits for."""
    start = time.time()
    for attempt in range(AT_HEIGHT // 5 + 1):
        tip = node_rpc(config, "getblockcount")
        heights = {s.name: height(s) for s in servers}
        behind = ", ".join(f"{name} at {h}" if h is not None else f"{name} not answering" for name, h in heights.items() if h != tip)
        if not behind:
            return
        if attempt % 12 == 0:
            say(f"waiting for the node's height {tip}: {behind}")
        time.sleep(5)
    raise Stop(f"after {round(time.time() - start) // 60} minutes, not at the node's height {tip}: {behind}")


def restart(config, server, cores, logs):
    """Starts a server again with its --restart command, on the cores that
    it had, and waits until it answers at the node's height."""
    stamp = time.strftime("%Y%m%d-%H%M%S")
    out, err = (os.path.join(logs, f"restart-{server.name}-{stamp}.{kind}") for kind in ("out", "err"))
    say(f"starting {server.name} again: {config.restart[server.name]}")
    with open(out, "w") as stdout, open(err, "w") as stderr:
        # the shell's own exit is waited for, not the end of its output,
        # which a server started in the background may hold open; the
        # server has a session of its own, which a stop of the suite (a
        # Ctrl-C in its terminal) leaves alone
        try:
            done = subprocess.run(["taskset", "-c", cpu_text(cores), "sh", "-c", config.restart[server.name]],
                                  stdout=stdout, stderr=stderr, timeout=600, start_new_session=True)
        except subprocess.TimeoutExpired:
            raise Stop(f"the --restart command of {server.name} did not end in 10 minutes: a server that it starts must run "
                       f"in the background (its output: {out}, {err})")
    lines = [line.strip() for line in open(out) if line.strip()]
    if done.returncode or not lines or not lines[-1].isdigit() or not alive(int(lines[-1])):
        raise Stop(f"the --restart command of {server.name} exited with {done.returncode} and gave no live pid on its last line "
                   f"(its output: {out}, {err})")
    server.pid = int(lines[-1])
    if allowed_cores(server.pid) != cores:
        say(f"{server.name} now runs on cores {cpu_text(allowed_cores(server.pid))}, not {cpu_text(cores)} as before")
    wait_at_height(config, [server])
    say(f"{server.name} again, pid {server.pid}, at the node's height")


def resume_hint(config, server, step):
    """The command that goes on after the stop of a server."""
    argv = list(sys.argv)
    for i, arg in enumerate(argv[:-3]):
        if arg == "--server" and argv[i + 1] == server.name:
            argv[i + 3] = "PID"
    return (f"start {server.name} again at the node's height, then run the same command with its new PID: steps done are skipped, "
            f"and {step} runs again:\n  {shlex.join([sys.executable, '-I'] + argv)}")


def revive(config, servers, machine, watch, logs, step):
    """Keeps the evidence of each server that is gone, and starts it again
    or stops the suite; gives whether one was gone."""
    gone = [s for s in servers if not alive(s.pid)]
    for server in gone:
        say(keep_evidence(server, watch, logs))
        if server.name not in config.restart:
            raise Stop(f"{server.name} is gone, and no --restart {server.name} COMMAND starts it again: " + resume_hint(config, server, step))
        restart(config, server, machine["cores"][server.name], logs)
    if gone:
        check_servers(servers)
    return bool(gone)


def stop_group(process):
    """Stops a command and every process that it started, such as the load
    client under store_load.py, if it still runs."""
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        process.wait()


def execute(command):
    """Runs a command to its end, its output in the log (or in its file);
    gives its exit code. The command runs in a session of its own, which
    a stop of the suite ends whole."""
    say("$ " + shlex.join(command.argv) + (f" > {command.stdout}" if command.stdout else ""))
    with open(command.stdout or os.devnull, "w") as out:
        process = subprocess.Popen(command.argv, stdout=out if command.stdout else subprocess.PIPE,
                                   stderr=LOG if command.stdout else subprocess.STDOUT, text=True, start_new_session=True)
        try:
            for line in process.stdout or []:
                print(line, end="", flush=True)
                LOG.write(line)
            LOG.flush()
            return process.wait()
        finally:
            stop_group(process)


def start_background(command):
    """Starts a command beside the next ones, and waits until its port
    takes connections."""
    say("$ " + shlex.join(command.argv) + " &")
    process = subprocess.Popen(command.argv, stdout=LOG, stderr=LOG, start_new_session=True)
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", command.port), timeout=1).close()
            return process
        except OSError:
            time.sleep(0.1)
    process.kill()
    raise Stop(f"{shlex.join(command.argv)} took no connection on port {command.port} in 10 seconds")


def step_named(config, facts, name):
    return next(step for step in plan(config, facts) if step.name == name)


def run_step(config, servers, machine, watch, facts_of, name):
    """Runs the commands of a step, one by one. After each, a server that
    is gone is started again (revive), and the step goes on with its
    commands planned again with the new pid."""
    logs, started = os.path.join(config.base, "logs"), []
    step = step_named(config, facts_of(), name)
    for path, text in step.files.items():
        os.makedirs(os.path.dirname(path), exist_ok=True)
        open(path, "w").write(text)
    for command in step.commands:
        if command.stdout:
            os.makedirs(os.path.dirname(command.stdout), exist_ok=True)
    try:
        for index in range(len(step.commands)):
            command = step.commands[index]
            if command.background:
                started.append(start_background(command))
                continue
            code = execute(command)
            gone = revive(config, servers, machine, watch, logs, name)
            if code and not gone:
                raise Stop(f"the step {name} failed: {shlex.join(command.argv)} exited with {code}; its output is in {LOG.name}. "
                           f"Run the same command again to go on from {name}")
            if code:
                say(f"the command exited with {code} after the death of a server, which ends its part; the step goes on")
            if gone:
                step = step_named(config, facts_of(), name)
    finally:
        for process in started:
            stop_group(process)


def read_done(config):
    """The measuring steps done for the label, with the time each ended."""
    path = os.path.join(config.base, "steps.tsv")
    rows = [line.rstrip("\n").split("\t") for line in open(path)] if os.path.exists(path) else []
    return {step: when for label, step, when in rows if label == config.label}


def show(steps, done, named):
    """The plan, as --dry-run prints it."""
    for step in steps:
        status = ("skipped: " + step.skip if step.skip else
                  f"done at {done[step.name]}: skipped" if step.name in done and step.name not in named else "")
        print(f"== {step.name}" + (f": {status}" if status else ""))
        if not status:
            for path in step.files:
                print(f"   writes {path}")
            for c in step.commands:
                print("   " + shlex.join(c.argv) + (f" > {c.stdout}" if c.stdout else "") + (" &" if c.background else ""))


def interrupt(signum, frame):
    raise KeyboardInterrupt


def run(config):
    global LOG
    servers = [Server(name, url.rstrip("/"), int(pid)) for name, url, pid in config.server]
    check_servers(servers)
    if not config.dry_run:
        os.makedirs(os.path.join(config.base, "logs"), exist_ok=True)
        LOG = open(os.path.join(config.base, "logs", f"{load_report.file_name(config.label)}.log"), "a")
        say(f"store_suite {shlex.join(sys.argv[1:])}")
    machine = read_machine(config, servers)
    ctx_log = os.path.join(config.base, "logs", f"ctx-{load_report.file_name(config.label)}-{time.strftime('%Y%m%d-%H%M%S')}.csv")
    port = free_port()
    facts_of = lambda: read_facts(config, servers, machine, ctx_log, port)
    order, named = chosen(config)
    done = read_done(config)
    if config.dry_run:
        facts = facts_of()
        print(f"capacities of {config.label!r} so far: " + json.dumps(facts.capacities))
        show([s for s in plan(config, facts) if s.name in order], done, named)
        return
    os.sched_setaffinity(0, machine["client_cpus"])
    os.makedirs(os.path.join(config.out, "bin"), exist_ok=True)
    # a SIGTERM stops the suite as a Ctrl-C does: the command that runs
    # is stopped with it
    signal.signal(signal.SIGTERM, interrupt)
    json.dump(read_settings(config, machine["setting"]), open(os.path.join(config.base, "settings.json"), "w"), indent=1)
    watch = Watch(servers, ctx_log)
    watch.start()
    try:
        wait_at_height(config, servers)
        for name in order:
            step = step_named(config, facts_of(), name)
            if name not in PREPARING and name in done and name not in named:
                say(f"== {name}: done at {done[name]}, skipped (--from {name} runs it again)")
            elif step.skip:
                say(f"== {name}: skipped: {step.skip}")
            else:
                say(f"== {name}")
                run_step(config, servers, machine, watch, facts_of, name)
                if name not in PREPARING:
                    with open(os.path.join(config.base, "steps.tsv"), "a") as out:
                        out.write(f"{config.label}\t{name}\t{time.strftime('%Y-%m-%d %H:%M:%S')}\n")
        say("the suite is done" + (": " + os.path.join(config.base, "report") if "report" in order else ""))
    except KeyboardInterrupt:
        raise Stop("interrupted: run the same command again to go on; the steps done are skipped")
    finally:
        watch.stop.set()
        watch.join()


def parse(argv):
    parser = argparse.ArgumentParser(prog="store_suite.py", description="The whole benchmark of hw's servers: see the head of the script.")
    parser.add_argument("out", help="the folder of the results")
    parser.add_argument("--label", required=True, help="the name of the setting, such as small")
    parser.add_argument("--server", nargs=3, action="append", required=True, metavar=("NAME", "URL", "PID"))
    parser.add_argument("--rpc", required=True, help="the node's RPC, http://[USER:PASSWORD@]HOST:PORT")
    parser.add_argument("--cookie", help="the node's cookie file, when --rpc has no user")
    parser.add_argument("--inputs-from", help="the server whose answers give the inputs (the first by default)")
    parser.add_argument("--address", nargs="+", default=[], help="the busy addresses of the heavy pages")
    parser.add_argument("--source", help="an address of another interface of this machine, to ask for gzip and zstd from")
    parser.add_argument("--cold", nargs="+", default=[], help="the folders whose pages the cold timing drops")
    parser.add_argument("--client-cpus", help="the cores of the load client (those of no server by default)")
    parser.add_argument("--max-other", help="the cores that other programs may keep busy before a series (0.3)")
    parser.add_argument("--max-load", help="the load average under which the timing asks (6)")
    parser.add_argument("--restart", nargs=2, action="append", default=[], metavar=("NAME", "COMMAND"))
    parser.add_argument("--tool", help="the load client, built from store_load.c (built into OUT/bin by default)")
    parser.add_argument("--steps", type=lambda text: text.split(","), help="the steps to run, such as sync,open")
    parser.add_argument("--from", dest="from_step", help="the first step to run")
    parser.add_argument("--quick", action="store_true", help="the same steps, short, in OUT/quick")
    parser.add_argument("--dry-run", action="store_true", help="print the plan and run nothing")
    config = parser.parse_args(argv)
    names = [name for name, _, _ in config.server]
    for name, url, pid in config.server:
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", name) or names.count(name) > 1:
            parser.error(f"--server {name}: each server needs a name of its own, of letters, digits, '.', '_' or '-'")
        if not re.fullmatch(r"http://[^/]+:\d+/?", url) or not pid.isdigit():
            parser.error(f"--server {name} {url} {pid}: give a URL http://HOST:PORT and a pid")
    config.inputs_from = config.inputs_from or names[0]
    config.restart = dict(config.restart)
    for name in [config.inputs_from] + list(config.restart):
        if name not in names:
            parser.error(f"{name}: no --server has that name")
    for step in (config.steps or []) + ([config.from_step] if config.from_step else []):
        if step not in STEPS:
            parser.error(f"no step {step}: the steps are {', '.join(STEPS)}")
    config.out = os.path.abspath(config.out)
    config.base = os.path.join(config.out, "quick") if config.quick else config.out
    config.tool = os.path.abspath(config.tool) if config.tool else None
    return config


if __name__ == "__main__":
    try:
        run(parse(sys.argv[1:]))
    except Stop as stop:
        say(f"stopped: {stop}")
        sys.exit(1)
