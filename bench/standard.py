# The standard benchmark: one build of the indexer measured in about 10
# minutes, the same way each time, to say whether it is faster or slower
# than another one.
#
#   python3 -I bench/standard.py build COMMIT [--name NAME] [--area AREA]
#   python3 -I bench/standard.py run BUILD [--area AREA] [--against RUN]
#   python3 -I bench/standard.py compare OLD NEW
#   python3 -I bench/standard.py versus OLD NEW [--area AREA]
#   python3 -I bench/standard.py list
#   python3 -I bench/standard.py prepare BUILD --pools FOLDER --inputs FILE
#       [--mainnet BLOCKS] [--testnet4 BLOCKS] [--build-cores CPUS]
#       [--server-cores CPUS] [--client-cores CPUS] [--source ADDRESS] [--again]
#   python3 -I bench/standard.py prepare-wallet [--source FOLDER] [--again]
#
#   for all: [--data FOLDER] [--results FOLDER]; for run, versus and
#   prepare: [--anyway]; for run, versus and prepare-wallet: [--bitcoind PATH]
#
# "build" exports a commit of this repository (or the working tree as it is,
# for `.`), adds the program bench/ServeIndex.hs when the commit lacks it,
# compiles a release with stack, and keeps the programs. A commit whose
# library has another interface takes its files from overlays/COMMIT/ of the
# data folder. With --area wallet, it compiles the indexer alone, which is all
# that this area runs, and needs no such file.
#
# "run" measures a build, writes a folder of results with a report, and
# compares it with the newest run of another build, or with --against. An
# AREA (build, small, lists, huge, compression, cold, follower) runs that part
# alone, in 1 to 4 minutes. "compare" makes the report of two stored runs: a
# run is named by its folder, or by its build for the newest one. "versus"
# measures two builds in the order OLD NEW NEW OLD, so that a slow drift of
# the machine weighs on both: for a close call.
#
# The area wallet is the first sync of wallet mode. Only --area gives it: it is
# no part of a whole run nor of the score of all. It needs a bitcoind (the one
# of the PATH, or --bitcoind) and, once, "prepare-wallet", which copies the
# blocks and the chain state of a stopped node of testnet4 (14 GB) into the
# data folder. The benchmark starts that bitcoind on the copy with no network
# at all, so its chain never changes, and stops it.
#
# "prepare" is asked once: it freezes, in the data folder, all that must
# never change from one run to the next: the pools of requests that
# store_load.py made, the routes from the inputs of store_timing.py, the
# cores, the load tool, and a build that stays pinned. That one is the
# yardstick: it is measured on a few things at the start and at the end of
# each run, and when its figures move, the machine changed, not the indexer.
#
# No other node may run, and nothing else that works: a run refuses a machine that
# is not quiet, unless --anyway. bench/standard_parts/design.py holds what is
# measured, and the limits of the report.
#
# The files of the node are only read. A run writes in /dev/shm and in the
# data folder, and removes it at its end, after a stop too.
import argparse, glob, hashlib, json, os, shutil, statistics, subprocess, sys, time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "standard_parts"))
sys.dont_write_bytecode = True
import builds, design, machine, parts, report, wallet  # noqa: E402
from parts import say  # noqa: E402
from store_load import read_requests, write_requests  # noqa: E402

HOME = os.path.expanduser("~")
CHECK = os.path.join(builds.REPOSITORY, "bench", "check")


def load_json(path):
    with open(path) as file:
        return json.load(file)


def save_json(path, value):
    with open(path, "w") as out:
        json.dump(value, out, indent=1)


# ---------------------------------------------------------------- one run


class Bench:
    """What every part of a run needs: the frozen things of the data folder,
    a folder in memory, and one on the drive."""

    def __init__(self, data, memory, drive):
        self.data, self.memory, self.drive = data, memory, drive
        self.settings = load_json(os.path.join(data, "settings.json"))
        self.mainnet, self.testnet4 = self.settings["mainnet"], self.settings["testnet4"]
        self.cores = self.settings["cores"]
        self.pools = os.path.join(data, "pools")
        self.pinned = os.path.join(data, "reference", "bin")
        self.wallet_node = os.path.join(data, "wallet-node")
        self.source = self.settings["source"] or machine.outer_address()
        self.client = parts.Client(os.path.join(data, "store_load"), self.cores["client"], self.source, memory.folder("client"))

    def in_memory(self, blocks, numbers=None):
        """A folder of blocks with its files, or those of some numbers, in
        memory, and links to the others. The first build and the scan read
        whole files past the page cache: from the drive, whose speed moved
        by 8 % from one scan to the next, were they not in memory."""
        folder = self.memory.folder("blocks")
        chosen = parts.block_files(blocks, numbers)
        for path in set(parts.block_files(blocks)) - set(chosen):
            os.symlink(path, os.path.join(folder, os.path.basename(path)))
        machine.warm(chosen)
        machine.copy_all(chosen + glob.glob(os.path.join(blocks, "xor.dat")), folder)
        return folder

    def build_testnet4(self, programs, blocks, unsettled=design.UNSETTLED):
        """A first build of testnet4 in memory: its cost, and its index."""
        folder = self.memory.folder("build")
        done = parts.first_build(programs, blocks, folder, self.cores["build"], ["--network", "btctest4", "--best", design.TESTNET4_BEST], unsettled)
        return done, os.path.join(folder, "index")

    def server(self, programs, index):
        """The server of an index, copied to the drive: the reads that try
        the page cache first, as the indexer makes them, do not work on files
        of /dev/shm, where each costs a second call. The index and the
        node's files stay in the page cache."""
        folder = os.path.join(self.drive.folder("served"), "index")
        shutil.copytree(index, folder)
        os.sync()
        machine.warm(parts.block_files(self.testnet4))
        return machine.Server(os.path.join(programs, "serve-index"), self.testnet4, folder, design.TESTNET4_BEST, self.cores["server"], design.SERVER_MEMORY,
                              os.path.join(self.memory.path, "server.log"))


def yardstick(bench, areas):
    """The pinned program on a few short things, those that the areas need:
    the middle value of each, with its unit."""
    seen = parts.Results()
    blocks = bench.in_memory(bench.testnet4)
    for _ in range(2):
        done, index = bench.build_testnet4(bench.pinned, blocks)
        seen.add("first build of testnet4", design.BUILD, "", "s", speed=done["seconds"])
    if set(areas) - {design.BUILD, design.FOLLOWER, design.WALLET}:
        with bench.server(bench.pinned, index) as server:
            for _ in range(2):
                for workload, clients in [("tx1", 4), ("sync", 64)]:
                    parts.load(seen, bench.client, server, os.path.join(bench.pools, workload + ".tsv"), f"{workload}, {clients} clients", design.LISTS, workload, clients)
    bench.memory.folder("blocks")
    return {name: {"value": statistics.median(t["speed"]), "unit": t["unit"]} for name, t in seen.tests.items()}


def first_builds(bench, programs, results):
    """The area of the first build."""
    # The first run only brings the headers of the blocks, which the map
    # reads, in the page cache. The files themselves are read past it, from
    # the drive: 21 GB and what the build writes are more than /dev/shm holds
    for number in range(1 + design.BUILD_REPEATS):
        done = parts.first_build(programs, bench.mainnet, bench.memory.folder("build"), bench.cores["build"], ["--network", "btc", "--best", design.MAINNET_BEST], 0)
        if number:
            parts.add_build(results, "mainnet to block 300,000", "mainnet", done)
    bench.memory.folder("build")
    blocks = bench.in_memory(bench.mainnet, design.SCAN_FILES)
    for _ in range(design.BUILD_REPEATS):
        done = parts.scan(programs, blocks, bench.cores["build"], design.SCAN_FILES)
        results.add("scan of recent blocks of mainnet", design.BUILD, "scan", "s", speed=done["seconds"], cpu=done["cpu"], peak=done["peak"])


def node_cores(cores):
    """The cores of the node of wallet mode, none of them the indexer's: the
    fast ones left, so that the node is not what a sync waits for."""
    return machine.cores_text(set(machine.cpu_list(cores["build"])) - set(machine.cpu_list(cores["server"]))) or cores["client"]


def wallet_syncs(bench, programs, results, bitcoind):
    """The area of wallet mode: whole first syncs, each behind a node that has
    just started, with the files of the node in the page cache. They do not
    stay there: 14 GB of them slow the first build of the next run."""
    copy, chain = load_json(os.path.join(bench.wallet_node, "copy.json")), os.path.join(bench.wallet_node, wallet.CHAIN)
    for _ in range(design.WALLET_REPEATS):
        machine.warm(wallet.files_under(chain))
        with wallet.Node(bitcoind, bench.wallet_node, node_cores(bench.cores), os.path.join(bench.memory.path, "node.log")) as node:
            wallet.refuse_other_chain(node.facts, copy)
            done, answers, index = wallet.first_sync(os.path.join(programs, "haskoin-indexer"), node, bench.drive.folder("wallet"), bench.cores["server"], bench.cores["client"])
        parts.add_wallet(results, done, node.facts, answers, wallet.contents(index))
    bench.drive.folder("wallet")
    machine.drop(wallet.files_under(chain))


def measure(bench, programs, areas, bitcoind=None):
    """All the tests of the areas on the programs of a build."""
    results, spent = parts.Results(), {}

    def part(name, action, *arguments):
        say(name)
        began = time.monotonic()
        done = action(*arguments)
        spent[name] = round(time.monotonic() - began, 1)
        return done

    if areas == [design.WALLET]:
        part("first sync of wallet mode", wallet_syncs, bench, programs, results, bitcoind)
        return results, spent
    if design.BUILD in areas:
        part("first build of mainnet, and scan", first_builds, bench, programs, results)

    def testnet4():
        blocks = bench.in_memory(bench.testnet4)
        for _ in range(design.BUILD_REPEATS if design.BUILD in areas else 1):
            done, index = bench.build_testnet4(programs, blocks)
            if design.BUILD in areas:
                parts.add_build(results, "testnet4", "testnet4", done)
        kept = bench.memory.folder("index")
        shutil.copytree(index, kept, dirs_exist_ok=True)
        results.index = parts.digest_of(kept)
        if design.FOLLOWER in areas:
            _, index = bench.build_testnet4(programs, blocks, design.FOLLOWER_UNSETTLED)
            for _ in range(design.FOLLOWER_REPEATS):
                copy = bench.memory.folder("followed")
                shutil.copytree(index, copy, dirs_exist_ok=True)
                parts.add_follow(results, parts.follow(programs, blocks, copy, bench.cores["build"], bench.settings["hashes"]))
            bench.memory.folder("followed")
        bench.memory.folder("build")
        bench.memory.folder("blocks")
        return kept

    index = part("first build of testnet4" + (", and follower" if design.FOLLOWER in areas else ""), testnet4)
    if set(areas) - {design.BUILD, design.FOLLOWER}:
        requests(bench, programs, areas, results, index, part)
    return results, spent


def requests(bench, programs, areas, results, index, part):
    """The areas of the requests, on one server."""
    workloads = [w for w, (area, _) in design.LOADS.items() if area in areas]
    codings = design.CODINGS if design.COMPRESSION in areas and bench.source else ()
    routes = [case for case in load_json(os.path.join(bench.data, "routes.json")) if case["area"] in areas]
    beside = design.SMALL in areas
    folder = bench.memory.folder("requests")
    if design.COMPRESSION in areas and not bench.source:
        say("no address but the loopback: the indexer compresses nothing for it, so this area is left out")

    def ask_routes(server):
        for _ in range(design.ROUTE_ROUNDS):
            for case in routes:
                parts.route(results, bench.client, server, case, folder)

    def loads(server):
        for workload in workloads:
            area, clients = design.LOADS[workload]
            for count in clients:
                parts.load(results, bench.client, server, files[workload, None], f"{workload}, {parts.clients_word(count)}", area, workload, count)
        for coding in codings:
            for count in design.CODING_CLIENTS:
                parts.load(results, bench.client, server, files["sync", coding], f"sync with {coding}, {count} clients", design.COMPRESSION, coding, count, coding)
        if beside:
            parts.mixed(results, bench.client, server, files["light", None], files["heavytxs", None])

    def cold_rounds(server, cold):
        with machine.on_cores(bench.cores["client"]):
            for _ in range(design.COLD_ROUNDS):
                parts.drive_alone(results, server)
                for workload in cold:
                    parts.cold(results, bench.client, server, bench.pools, workload, folder)

    with part("start of the server", bench.server, programs, index) as server:
        cold = list(design.COLD_LOADS) if design.COLD in areas else []
        asked = list(dict.fromkeys(workloads + (["light", "heavytxs"] if beside else []) + cold))
        files = part("every request once", parts.answer_pools, results, bench.client, server, bench.pools, asked, folder, codings)
        for number in range(1, design.PASSES + 1) if set(areas) != {design.COLD} else ():
            part(f"routes, {number} of {design.PASSES}", ask_routes, server)
            part(f"loads, {number} of {design.PASSES}", loads, server)
        # The last part: it takes the files that the others read out of memory
        if cold:
            part("requests on cold files", cold_rounds, server, cold)
    parts.add_memory(results)


# ---------------------------------------------------------------- the results


def frozen_digest(data):
    """What tells one set of frozen things from another."""
    digest = hashlib.blake2b(digest_size=8)
    for path in sorted(glob.glob(os.path.join(data, "pools", "*.tsv"))) + [os.path.join(data, name) for name in ("settings.json", "routes.json", "store_load")]:
        with open(path, "rb") as file:
            digest.update(file.read())
    return digest.hexdigest()


def store(options, name, build, areas, results, spent, measures, noise):
    """Writes the folder of a run, and gives its record."""
    words = [] if areas == design.AREAS else [w for w, a in design.AREA_WORDS.items() if a in areas]
    # A versus stores 4 runs at once: each takes a second of its own
    while glob.glob(os.path.join(options.results, time.strftime("%Y%m%d-%H%M%S-*"))):
        time.sleep(0.1)
    folder = os.path.join(options.results, "-".join([time.strftime("%Y%m%d-%H%M%S"), name, *words]))
    os.makedirs(folder)
    run = {"standard": design.STANDARD, "frozen": frozen_digest(options.data), "name": os.path.basename(folder), "build": build, "areas": areas,
           "ended": time.strftime("%Y-%m-%d %H:%M:%S"), "machine": machine.facts(), "noise": noise, "yardstick": measures, "seconds": spent,
           "index": results.index, "node": results.node, "tests": results.tests, "raw": results.raw}
    save_json(os.path.join(folder, "run.json"), run)
    save_json(os.path.join(folder, "answers.json"), {pool: list(answers.items()) if isinstance(answers, dict) else answers for pool, answers in results.answers.items()})
    return run


def stored_runs(options):
    """The folders of the runs, the newest first."""
    return sorted((os.path.dirname(p) for p in glob.glob(os.path.join(options.results, "*", "run.json"))), reverse=True)


def find_run(options, word, areas=design.AREAS):
    """A stored run, from its folder or from its build: the newest one of the
    build that measured the areas, a whole run if none is given, or else its
    newest one."""
    for folder in (word, os.path.join(options.results, word)):
        if os.path.exists(os.path.join(folder, "run.json")):
            return load_json(os.path.join(folder, "run.json"))
    found = [load_json(os.path.join(f, "run.json")) for f in stored_runs(options)]
    found = [r for r in found if r["build"]["name"] == word] or [r for r in found if r["build"]["name"].startswith(word)]
    if not found:
        sys.exit(f"no run is named {word}, and no build with a run: standard.py list shows them")
    return next((r for r in found if set(areas) <= set(r["areas"])), found[0])


def same_tests_or_exit(old_areas, new_areas):
    if not set(old_areas) & set(new_areas):
        sys.exit(f"nothing to compare: one run measured {', '.join(old_areas)}, and the other {', '.join(new_areas)}")


def answers_of(options, run):
    path = os.path.join(options.results, run["name"], "answers.json")
    return load_json(path) if os.path.exists(path) else {}


def answer_lines(options, old, new):
    """The sentences about the answers and the files that differ between two
    runs, with the first request of each pool."""
    lines, wallet_mode = [], old["areas"] == new["areas"] == [design.WALLET]
    for pool, count, total, (first, now) in report.answer_changes(numbered(answers_of(options, old)), numbered(answers_of(options, new))):
        what = first[0]
        if isinstance(what, int):
            path = os.path.join(options.data, "pools", pool.partition("-")[0] + ".tsv")
            what = " ".join(list(dict.fromkeys(map(tuple, read_requests(path))))[what][1:3])[:140] if os.path.exists(path) else f"number {what}"
        lines.append(f"- {pool}: {count:,} of {total:,} answers differ. The first: {what}: {first[1:]}, now {now[1:]}")
    if wallet_mode and not lines:
        lines.append("- The two builds gave the same answers.")
    if old["index"] and new["index"] and old["index"] != new["index"]:
        differ = [name for name in sorted({*old["index"], *new["index"]}) if old["index"].get(name) != new["index"].get(name)]
        lines.append(f"- The files of the index of testnet4 differ: {', '.join(differ)}")
    elif wallet_mode:
        lines.append("- The two builds made the same index.")
    return lines


def numbered(answers):
    """The answers of each pool with what tells each: the number of its
    request, or the name of its route."""
    return {pool: [(row[0], *row[1:]) if pool == "routes" else (i, *row) for i, row in enumerate(rows)] for pool, rows in answers.items()}


def comparison(options, old_runs, new_runs):
    """The report of the runs of two builds."""
    old, new = old_runs[0], new_runs[0]
    same_tests_or_exit(old["areas"], new["areas"])
    notes = []
    if {r["standard"] for r in old_runs + new_runs} != {design.STANDARD} or old["frozen"] != new["frozen"]:
        notes.append("The two runs did not measure the same things: the standard, or a frozen thing of the data folder, changed between them. Run the older build again.")
    if old.get("node") != new.get("node"):
        notes.append(f"The two runs did not use the same node, or its version changed: {old.get('node')}, now {new.get('node')}.")
    if old["areas"] != new["areas"]:
        notes.append("The two runs did not measure the same areas: only the common tests are compared.")
    label = lambda run, other: run["build"]["name"] if run["build"]["name"] != other["build"]["name"] else run["name"]
    return report.compared(label(old, new), old_runs, label(new, old), new_runs, answer_lines(options, old, new), notes)


def keep_report(options, folder, text):
    path = os.path.join(options.results, folder, "report.md")
    with open(path, "a") as out:
        out.write(text + "\n")
    print("\n" + text + f"\nThe report is in {path}")


# ---------------------------------------------------------------- the commands


def quiet_or_exit(options):
    # Before the check, which wants room in memory
    machine.remove_left(machine.SHM)
    noise = machine.noise(design.OTHER_CORES)
    if noise and not options.anyway:
        sys.exit("The machine is not ready for a measure:\n" + "\n".join(f"- {why}" for why in noise) + "\n--anyway measures all the same, and the report says so.")
    return noise


def with_bench(options, action):
    """Runs an action with the folders of a run, which go away at the end
    with the programs that still run."""
    if not os.path.exists(os.path.join(options.data, "settings.json")):
        sys.exit(f"{options.data} is not prepared: see standard.py prepare, at the head of the script")
    machine.stop_on_signals()
    with machine.Scratch() as memory, machine.Scratch(os.path.join(options.data, "work")) as drive:
        try:
            return action(Bench(options.data, memory, drive))
        finally:
            machine.stop_all()


def areas_of(options):
    return [design.AREA_WORDS[options.area]] if options.area else design.AREAS


def measured_runs(options, names):
    """Measures builds in turn, with the yardstick before the first and after
    the last, and stores a run for each."""
    found, areas = [builds.find(options.data, name) for name in names], areas_of(options)
    for folder, facts in found:
        missing = [p for p in builds.programs_of(areas) if not os.path.exists(os.path.join(folder, "bin", p))]
        if missing:
            sys.exit(f"the build {facts['name']} lacks {', '.join(missing)}: it was made for one area only")
    if design.WALLET in areas:
        wallet_node_or_exit(options)
    noise = quiet_or_exit(options)

    def all_of(bench):
        measures = {"kept": load_json(os.path.join(options.data, "reference", "yardstick.json"))}
        say("the yardstick, before")
        began = time.monotonic()
        measures["start"] = yardstick(bench, areas)
        yard = round(time.monotonic() - began, 1)
        done = []
        for folder, facts in found:
            say(f"build {facts['name']}")
            done.append((facts, *measure(bench, os.path.join(folder, "bin"), areas, options.bitcoind)))
        say("the yardstick, after")
        measures["end"] = yardstick(bench, areas)
        return [store(options, facts["name"], facts, areas, results, {"yardstick, each time": yard, **spent}, measures, noise) for facts, results, spent in done]

    return with_bench(options, all_of)


def command_build(options):
    print(f"made the build {builds.make(options.data, options.revision, options.name, machine.scope('40G'), builds.programs_of(areas_of(options)))}")


def command_run(options):
    against = find_run(options, options.against, areas_of(options)) if options.against else None
    if against:
        same_tests_or_exit(against["areas"], areas_of(options))
    run, = measured_runs(options, [options.build])
    text = report.summary(run["name"], run)
    with open(os.path.join(options.results, run["name"], "report.md"), "w") as out:
        out.write(text)
    if not against:
        # The newest run of another build that measured the same areas
        earlier = (load_json(os.path.join(f, "run.json")) for f in stored_runs(options))
        against = next((r for r in earlier if r["build"]["name"] != run["build"]["name"] and set(run["areas"]) <= set(r["areas"])), None)
    if against:
        keep_report(options, run["name"], comparison(options, [against], [run]))
    else:
        print("\n" + text)
    print("Seconds of each part: " + ", ".join(f"{name}: {seconds}" for name, seconds in run["seconds"].items()))


def command_compare(options):
    old, new = find_run(options, options.old), find_run(options, options.new)
    folder = f"{new['name']}-against-{old['name']}"
    os.makedirs(os.path.join(options.results, folder), exist_ok=True)
    open(os.path.join(options.results, folder, "report.md"), "w").close()
    keep_report(options, folder, comparison(options, [old], [new]))


def command_versus(options):
    first, second, third, last = measured_runs(options, [options.old, options.new, options.new, options.old])
    folder = f"{second['name']}-versus-{first['build']['name']}"
    os.makedirs(os.path.join(options.results, folder))
    keep_report(options, folder, comparison(options, [first, last], [second, third]))


def command_list(options):
    print("Builds, in " + os.path.join(options.data, "builds"))
    for path in sorted(glob.glob(os.path.join(options.data, "builds", "*", "BUILD.json"))):
        facts = load_json(path)
        print(f"  {facts['name']}  made {facts['made']}  {facts['subject'][:70]}")
    print("Runs, in " + options.results)
    for folder in reversed(stored_runs(options)):
        run = load_json(os.path.join(folder, "run.json"))
        print(f"  {run['name']}  {'all' if run['areas'] == design.AREAS else ', '.join(run['areas'])}")


def command_prepare(options):
    settings = os.path.join(options.data, "settings.json")
    if os.path.exists(settings) and not options.again:
        sys.exit(f"{options.data} is prepared already. With --again, the frozen things are made anew, and no earlier run can be compared with a later one.")
    folder, facts = builds.find(options.data, options.build)
    quiet_or_exit(options)
    chosen = machine.choose_cores()
    cores = {part: getattr(options, f"{part}_cores") or chosen[part] for part in ("build", "server", "client")}
    pools = os.path.join(options.data, "pools")
    if os.path.realpath(options.pools) != os.path.realpath(pools):
        shutil.rmtree(pools, ignore_errors=True)
        shutil.copytree(options.pools, pools)
    subprocess.run(["cc", "-O2", "-Wall", "-Wextra", "-pthread", "-o", os.path.join(options.data, "store_load"), os.path.join(CHECK, "store_load.c"), "-lm"], check=True)
    reference = os.path.join(options.data, "reference")
    shutil.rmtree(reference, ignore_errors=True)
    shutil.copytree(folder, reference)
    save_json(settings, {"mainnet": options.mainnet, "testnet4": options.testnet4, "cores": cores, "source": options.source, "hashes": []})

    def freeze(bench):
        say("the routes, and the blocks of the follower")
        _, index = bench.build_testnet4(bench.pinned, bench.in_memory(bench.testnet4))
        with bench.server(bench.pinned, index) as server:
            save_json(settings, {**bench.settings, "hashes": parts.hashes_above(server, design.TESTNET4_HEIGHT, design.FOLLOWER_UNSETTLED)})
            save_json(os.path.join(options.data, "routes.json"), parts.freeze_routes(bench.client, server, os.path.join(CHECK, "store_timing.py"), options.inputs, bench.memory.folder("routes")))
        say("the yardstick, 3 times")
        rounds = [yardstick(bench, design.AREAS) for _ in range(3)]
        save_json(os.path.join(reference, "yardstick.json"), {name: {"value": statistics.median(r[name]["value"] for r in rounds), "unit": rounds[0][name]["unit"], "rounds": [r[name]["value"] for r in rounds]}
                                                             for name in rounds[0]})

    with_bench(options, freeze)
    print(f"{options.data} is prepared. Cores: {cores}. The yardstick is the build {facts['name']}: {load_json(os.path.join(reference, 'yardstick.json'))}")


def wallet_node_or_exit(options):
    """Checks what a sync of wallet mode needs before the machine works."""
    if not os.path.exists(os.path.join(options.data, "wallet-node", "copy.json")):
        sys.exit(f"{options.data} has no copy of a node for wallet mode: see standard.py prepare-wallet, at the head of the script")
    if not options.bitcoind or not shutil.which(options.bitcoind):
        sys.exit("the first sync of wallet mode needs a bitcoind: give its path with --bitcoind")


def command_prepare_wallet(options):
    if not options.bitcoind or not shutil.which(options.bitcoind):
        sys.exit("no bitcoind to start on the copy: give its path with --bitcoind")

    def freeze(bench):
        folder = bench.wallet_node
        record = os.path.join(folder, "copy.json")
        if os.path.exists(record) and not options.again:
            sys.exit(f"{folder} holds the copy already. With --again it is made anew, and no earlier run of wallet mode can be compared with a later one.")
        # Without its record, a copy is not one that a run uses
        if os.path.exists(record):
            os.remove(record)
        say(f"copying {options.source}")
        wallet.copy_node(options.source, folder)
        with wallet.Node(options.bitcoind, folder, node_cores(bench.cores), os.path.join(bench.memory.path, "node.log")) as node:
            save_json(record, {"source": options.source, "made": time.strftime("%Y-%m-%d %H:%M:%S"), **node.facts})
        machine.drop(wallet.files_under(folder))
        print(f"{folder} is prepared: {node.facts}")

    with_bench(options, freeze)


def parse_arguments():
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--data", default=os.path.join(HOME, ".cache/haskoin-indexer-dev/standard"), help="the folder of the builds and of the frozen things")
    common.add_argument("--results", default=os.path.join(HOME, "src/audits/haskoin-indexer-benchmarks/standard"), help="the folder of the runs and the reports")
    measuring = argparse.ArgumentParser(add_help=False)
    measuring.add_argument("--anyway", action="store_true", help="measure on a machine that is not quiet")
    area = argparse.ArgumentParser(add_help=False)
    area.add_argument("--area", choices=design.AREA_WORDS, help="measure one area only")
    node = argparse.ArgumentParser(add_help=False)
    node.add_argument("--bitcoind", default=shutil.which("bitcoind"), help="for wallet mode: the program of the node, Bitcoin Core (default: the one of the PATH)")
    parser = argparse.ArgumentParser(description="The standard benchmark of haskoin-indexer: the head of this script says more.")
    commands = parser.add_subparsers(dest="command", required=True)

    def command(name, action, parents, *names):
        made = commands.add_parser(name, parents=[common, *parents])
        made.set_defaults(action=action)
        for argument in names:
            made.add_argument(argument)
        return made

    command("build", command_build, [area], "revision").add_argument("--name", help="the name of the build")
    command("run", command_run, [measuring, area, node], "build").add_argument("--against", help="the run, or the build, to compare with")
    command("compare", command_compare, [], "old", "new")
    command("versus", command_versus, [measuring, area, node], "old", "new")
    command("list", command_list, [])
    prepare = command("prepare", command_prepare, [measuring], "build")
    prepare.add_argument("--pools", required=True, help="the folder of the pools of store_load.py")
    prepare.add_argument("--inputs", required=True, help="the file inputs.json of store_timing.py")
    prepare.add_argument("--mainnet", default=os.path.join(HOME, ".bitcoin/blocks"), help="the blocks folder of a node of mainnet")
    prepare.add_argument("--testnet4", default=os.path.join(HOME, ".bitcoin/testnet4/blocks"), help="the blocks folder of a node of testnet4")
    for part in ("build", "server", "client"):
        prepare.add_argument(f"--{part}-cores", metavar="CPUS", help="such as 0-7")
    prepare.add_argument("--source", help="the address that the compressed requests come from, not the loopback")
    prepare.add_argument("--again", action="store_true", help="make the frozen things anew")
    copied = command("prepare-wallet", command_prepare_wallet, [node])
    copied.add_argument("--source", default=os.path.join(HOME, ".bitcoin/testnet4"), help="the testnet4 folder of a stopped node of Bitcoin Core")
    copied.add_argument("--again", action="store_true", help="make the copy anew")
    return parser.parse_args()


if __name__ == "__main__":
    chosen = parse_arguments()
    chosen.action(chosen)
