# The parts of a run: each measures one thing on one build, and adds what
# it saw to the results. No judgement here: report.py makes it.
import csv, glob, hashlib, json, os, random, re, socket, statistics, subprocess, sys, threading, time, urllib.request

import design, machine
from store_load import read_requests, write_requests


def say(text):
    print(f"{time.strftime('%H:%M:%S')}  {text}", flush=True)


class Results:
    """The tests of a run. A test has an area, a group in it (the score of an
    area is the mean of its groups, so that a workload weighs the same
    whatever its number of tests), and a list of values for each measure,
    one a repeat. `speed` is in `unit`: a time, where less is better, or
    requests a second, where more is."""

    def __init__(self):
        self.tests, self.raw, self.answers, self.index, self.node = {}, [], {}, None, None

    def add(self, name, area, group, unit, scored=True, **measures):
        test = self.tests.setdefault(name, {"area": area, "group": group, "unit": unit, "scored": scored and (name, "speed") not in design.OWN_LIMITS})
        for measure, value in measures.items():
            if value is not None:
                test.setdefault(measure, []).append(value)


def block_files(folder, numbers=None):
    """The block and undo files of a node, all or those of some numbers."""
    files = sorted(glob.glob(os.path.join(folder, "blk*.dat")) + glob.glob(os.path.join(folder, "rev*.dat")))
    return [f for f in files if numbers is None or numbers[0] <= int(re.search(r"(\d+)\.dat$", f).group(1)) <= numbers[1]]


def facts_of(text):
    """The lines `name: number` that a benchmark in Haskell prints."""
    return {name: float(value) for name, value in re.findall(r"^(.*?): (-?[\d.]+)$", text, re.M)}


# ---------------------------------------------------------------- the first build

# The steps of the build, by their number, in the order that they run: the
# line of the time of each. The map has no number, and comes first.
STEPS = {"map": "map: seconds", "2": "time: seconds", "3": "spenders: seconds", "5": "txids: seconds", "4": "addresses: seconds"}
STEP_NAMES = {"map": "map", "2": "scan", "3": "spenders", "5": "txids", "4": "addresses"}


def first_build(programs, blocks, folder, cores, options, unsettled):
    """One first build: its seconds, its processor seconds, both for each
    step, and its peak memory."""
    marks = [("map", 0.0)]

    def on_line(line, pid):
        step = re.match(r"step (\d+) started", line)
        if step:
            marks.append((step.group(1), machine.cpu_of(pid) or marks[-1][1]))

    count = len(machine.cpu_list(cores))
    command = machine.scope("40G") + ["taskset", "-c", cores, os.path.join(programs, "first-build"), blocks, os.path.join(folder, "index"), "--build", os.path.join(folder, "build"),
                                      "--unsettled", str(unsettled), "--memory", design.BUILD_MEMORY, *options, "+RTS", f"-N{count}", "-RTS"]
    text, wall, cpu = machine.run_timed(command, on_line)
    facts = facts_of(text)
    ends = [at for _, at in marks[1:]] + [cpu]
    steps = {STEP_NAMES[step]: {"seconds": facts[STEPS[step]], "cpu": end - at} for (step, at), end in zip(marks, ends) if step in STEPS}
    return {"seconds": facts["build: seconds"], "wall": wall, "cpu": cpu, "steps": steps, "peak": max(v for k, v in facts.items() if "peak resident bytes" in k)}


def add_build(results, name, group, done):
    results.add(name, design.BUILD, group, "s", speed=done["seconds"], cpu=done["cpu"], peak=done["peak"])
    for step, cost in done["steps"].items():
        results.add(f"{name}: {step}", design.BUILD, group, "s", scored=False, speed=cost["seconds"], cpu=cost["cpu"])
    results.raw.append({"test": name, **done})


def digest_of(folder):
    """The size and the digest of each file of an index."""
    found = {}
    for name in sorted(os.listdir(folder)):
        path = os.path.join(folder, name)
        if os.path.isfile(path) and name != "lock":
            with open(path, "rb") as file:
                found[name] = [os.path.getsize(path), hashlib.file_digest(file, "blake2b").hexdigest()[:32]]
    return found


# ---------------------------------------------------------------- the scan


def scan(programs, blocks, cores, files):
    """One scan with records of some block files: its seconds without the
    map, and the processor seconds of all."""
    text, _, cpu = machine.run_timed(machine.scope("40G") + [
        "taskset", "-c", cores, os.path.join(programs, "scan-chain"), blocks, "--records", "--files", "{}-{}".format(*files), "--memory", design.BUILD_MEMORY,
        "+RTS", f"-N{len(machine.cpu_list(cores))}", "-RTS"])
    facts = facts_of(text)
    return {"seconds": facts["time: seconds"], "map": facts["map: seconds"], "cpu": cpu, "peak": facts["memory: peak resident bytes of the scan"]}


# ---------------------------------------------------------------- the follower


def follow(programs, blocks, index, cores, hashes):
    """The follower of an index, given the hashes of the blocks above it: its
    start with the first of them, the others one by one, and the folds that
    fall due in some of these calls."""
    first, *others = hashes[design.FOLLOWER_START - 1:]
    text, _, cpu = machine.run_timed(machine.scope("40G") + [
        "taskset", "-c", cores, os.path.join(programs, "follow"), blocks, index, "--network", "btctest4", "--start", "--best", first,
        *(word for hash in others for word in ("--then", hash)), "--keep", str(design.FOLLOWER_START), "--fold", str(design.FOLLOWER_FOLD),
        "+RTS", f"-N{len(machine.cpu_list(cores))}", "-RTS"])
    calls = [(folds, float(seconds)) for folds, seconds in re.findall(r"^follow to .*: 0 blocks out, 1 in, folds at (\[.*\]): ([\d.]+) s$", text, re.M)]
    folds = [seconds for at, seconds in calls if at != "[]"]
    if len(calls) != len(others) or len(folds) != len(others) // design.FOLLOWER_FOLD:
        raise RuntimeError(f"the follower took {len(calls)} blocks of {len(others)}, with {len(folds)} folds:\n{text[-3000:]}")
    facts = facts_of(text)
    return {"start": facts["start of the follower (s)"], "blocks": sum(seconds for _, seconds in calls) - sum(folds), "folds": sum(folds), "cpu": cpu,
            "peak": facts["largest resident memory (bytes)"]}


def add_follow(results, done):
    # The processor time is that of all: it goes with the largest part
    for name, measure, cpu in [("start with 700 blocks", "start", None), ("300 new blocks", "blocks", done["cpu"]), ("3 folds", "folds", None)]:
        results.add(f"follower: {name}", design.FOLLOWER, name, "s", speed=done[measure], cpu=cpu, peak=done["peak"] if cpu else None)
    results.raw.append({"test": "follower", **done})


# ---------------------------------------------------------------- the requests


class Client:
    """The load tool (bench/check/store_load.c) against a server."""

    def __init__(self, tool, cores, source, folder):
        self.tool, self.cores, self.source, self.folder = tool, cores, source, folder

    def command(self, server, file, *extra, coding=None):
        coded = ["--encoding", coding, "--source", self.source] if coding else []
        return ["taskset", "-c", self.cores, self.tool, "run", server.url, file, *map(str, extra), *coded]

    def run(self, server, file, *extra, coding=None):
        text, _, _ = machine.run_timed(self.command(server, file, *extra, coding=coding))
        return json.loads(text)

    def once(self, server, file, *extra, coding=None):
        """Asks each request of a file once, and gives its account and the
        line of each: number, milliseconds, status, bytes, digest."""
        samples = os.path.join(self.folder, "samples.csv")
        summary = self.run(server, file, "--once", "--samples", samples, *extra, coding=coding)
        with open(samples) as lines:
            rows = [row for row in csv.DictReader(lines)]
        return summary, sorted((int(r["request"]), float(r["latency ms"]), int(r["status"]), int(r["bytes"]), r["digest"]) for r in rows)


def costs(before, after, requests):
    """What the server used for each request between two of its accounts."""
    spent = lambda name, start=None: (after[name] - before[start or name]) / max(1, requests)
    return {"cpu": 1000 * spent("cpu before", "cpu"), "allocated": spent("allocated bytes"), "reads": spent("reads"), "drive": spent("drive bytes") / 1024}


def add_memory(results):
    """The memory of the server over all the requests, as one test: the live
    data after a collection, and the largest resident memory."""
    accounts = [raw["after"] for raw in results.raw if "after" in raw]
    results.add(design.SERVER, "", "", "", scored=False, live=max(a["live bytes"] for a in accounts), peak=max(a["peak bytes"] for a in accounts))


def measured(server, action):
    """The result of an action, and what the server used for it. The
    processor time that neither the server nor the tool took is that of the
    other programs of the machine: when they take too much, the action runs
    once more."""
    for _ in range(2):
        server.forget_peak()
        before, busy, began = server.used(), machine.busy_ticks(), time.monotonic()
        done = action()
        after = server.used()
        seconds = time.monotonic() - began
        tools = sum(part["client cpu s"] for part in (done if isinstance(done, list) else [done]))
        others = ((machine.busy_ticks() - busy) / machine.TICKS - (after["cpu"] - before["cpu"]) - tools) / seconds
        if others <= design.OTHER_CORES:
            break
    return done, before, after, round(others, 2)


def bad_answers(done):
    """The answers of a load that are wrong: no 200, another size, no answer."""
    return sum(n for status, n in done["statuses"].items() if status != "200") + done["mismatches"] + done["timeouts"] + done["errors"] + done["dropped"]


def answer_pools(results, client, server, pools, workloads, folder, codings=()):
    """Asks each request of the pools once: it warms the server, and gives
    the size and the digest of every answer, for the record, and the files of
    the requests with these sizes, for the loads to check. A file by
    workload, and by workload and coding."""
    files = {}
    for workload, coding in [(w, None) for w in workloads] + [("sync", c) for c in codings]:
        lines = read_requests(os.path.join(pools, workload + ".tsv"))
        unique = list(dict.fromkeys(map(tuple, lines)))
        asked = os.path.join(folder, "asked.tsv")
        write_requests(asked, unique)
        _, rows = client.once(server, asked, "--connections", 4, "--threads", 4, coding=coding)
        name = f"{workload}-{coding}" if coding else workload
        results.answers[name] = [(status, size, digest) for _, _, status, size, digest in rows]
        sizes = {line: size for line, (_, _, _, size, _) in zip(unique, rows)}
        files[workload, coding] = os.path.join(folder, name + ".tsv")
        write_requests(files[workload, coding], [line[:3] + [sizes[tuple(line)]] + line[4:] for line in lines])
    return files


def clients_word(count):
    return f"{count} client{'s' if count > 1 else ''}"


def load(results, client, server, file, name, area, group, clients, coding=None):
    """One load: the requests a second, and what each cost the server. The
    speed is the clients over the mean time of a request, which counts no
    part of a request, as the count of the answers of 3 s does for pages of
    150 ms."""
    done, before, after, others = measured(server, lambda: client.run(
        server, file, "--connections", clients, "--warmup", design.WARMUP, "--duration", design.DURATION, coding=coding))
    results.add(name, area, group, "/s", speed=1000 * clients / done["latency ms"]["mean"], **costs(before, after, done["in all"]))
    results.raw.append({"test": name, "tool": done, "before": before, "after": after, "other cores": others, "bad": bad_answers(done)})


def mixed(results, client, server, light, heavy):
    """Light requests at a fixed rate beside clients that ask huge pages
    without a pause: the time of a light request says what the pages take
    from it. Its cost is not known apart."""
    span = ["--warmup", design.WARMUP, "--duration", design.DURATION]

    def both():
        found = {}
        threads = [threading.Thread(target=lambda n=n, a=a: found.update({n: client.run(server, *a)})) for n, a in [
            ("heavy", [heavy, "--connections", design.MIXED_CLIENTS, *span]), ("light", [light, "--rate", design.MIXED_RATE, "--connections", 64, *span])]]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        if len(found) < 2:
            raise RuntimeError("a load beside the other one failed")
        return [found["light"], found["heavy"]]

    (quick, slow), before, after, others = measured(server, both)
    name = f"light requests beside {design.MIXED_CLIENTS} clients of heavytxs"
    results.add(name, design.SMALL, "light beside heavy", "ms", speed=quick["latency ms"]["mean"])
    results.raw.append({"test": name, "tool": quick, "beside": slow, "before": before, "after": after, "other cores": others, "bad": bad_answers(quick) + bad_answers(slow)})


def route(results, client, server, case, folder):
    """The time of one route, one request at a time: the median, which the
    few requests that meet a collection do not move."""
    file, kept = os.path.join(folder, "route.tsv"), []
    write_requests(file, [case["request"]] * case["times"])

    def ask():
        summary, rows = client.once(server, file, "--connections", 1)
        kept[:] = rows
        return summary

    done, before, after, others = measured(server, ask)
    answers = {(status, size, digest) for _, _, status, size, digest in kept}
    results.answers.setdefault("routes", {})[case["name"]] = sorted(answers)
    results.add(case["name"], case["area"], "routes", "ms", speed=statistics.median(ms for _, ms, *_ in kept), **costs(before, after, done["in all"]))
    results.raw.append({"test": case["name"], "tool": {"latency ms": done["latency ms"]}, "before": before, "after": after, "other cores": others, "bad": len(answers) - 1})


# ---------------------------------------------------------------- the cold files


class Connection:
    """A client that asks one request at a time, between two of which this
    script drops the files: the load tool cannot."""

    def __init__(self, server):
        self.socket = socket.create_connection(("127.0.0.1", server.port))
        self.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    def ask(self, method, target):
        """The seconds until the whole answer is there, its status and its size."""
        request, began = f"{method} {target} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode(), time.perf_counter()
        self.socket.sendall(request)
        got = [self.socket.recv(1 << 20)]
        while b"\r\n\r\n" not in got[0]:
            got[0] += self.socket.recv(1 << 20)
        head, _, got[0] = got[0].partition(b"\r\n\r\n")
        length = re.search(rb"(?i)content-length: (\d+)", head)
        count = len(got[0])
        while count < int(length[1]) if length else not b"".join(got[-2:]).endswith(b"0\r\n\r\n"):
            got.append(self.socket.recv(1 << 20))
            count += len(got[-1])
        seconds = time.perf_counter() - began
        body = b"".join(got)
        return seconds, int(head.split()[1]), len(body if length else unchunked(body))


def unchunked(body):
    """The text of an answer that came in chunks."""
    text, at = [], 0
    while True:
        end = body.index(b"\r\n", at)
        size = int(body[at:end], 16)
        if not size:
            return b"".join(text)
        text.append(body[end + 2:end + 2 + size])
        at = end + 4 + size


def some_of(results, pools, workload, count):
    """So many requests of a pool, evenly spread, and the answer that each had
    when its files were in memory: status, size, digest."""
    unique = list(dict.fromkeys(map(tuple, read_requests(os.path.join(pools, workload + ".tsv")))))
    return list(zip(unique, results.answers[workload]))[::max(1, len(unique) // count)][:count]


def cold(results, client, server, pools, workload, folder):
    """One round of a workload with its files out of memory: one request at a
    time, then many clients. The processor time of other programs is not
    looked at: here it is that of the drive, which the system may encrypt."""
    alone, together = design.COLD_LOADS[workload]

    def add(clients, asked, speed, before, after, bad, tool):
        name = f"{workload}, cold, {clients_word(clients)}"
        results.add(name, design.COLD, workload, "/s", speed=speed, **costs(before, after, asked))
        results.raw.append({"test": name, "tool": tool, "before": before, "after": after, "bad": bad})

    asked, connection, seconds, bad = some_of(results, pools, workload, alone), Connection(server), [], 0
    before = server.used()
    for line, (status, size, _) in asked:
        server.drop_files()
        took, *answer = connection.ask(line[1], line[2])
        seconds.append(took)
        bad += answer != [status, size]
    connection.socket.close()
    add(1, len(asked), len(asked) / sum(seconds), before, server.used(), bad, {"latency ms": {"mean": 1000 * statistics.fmean(seconds)}})
    if together:
        asked, file = some_of(results, pools, workload, together), os.path.join(folder, "cold.tsv")
        write_requests(file, [line for line, _ in asked])
        for clients in design.COLD_CLIENTS:
            before = server.used()
            server.drop_files()
            done, rows = client.once(server, file, "--connections", clients)
            wrong = sum(tuple(row[2:]) != tuple(answer) for row, (_, answer) in zip(rows, asked)) + len(asked) - len(rows)
            add(clients, len(asked), done["requests per second"], before, server.used(), wrong, done)


def drive_alone(results, server):
    """The time of a read of the largest file of the index, one after another
    at random places."""
    path = max(glob.glob(os.path.join(server.folders[1], "*")), key=os.path.getsize)
    places, file = random.Random(1), os.open(path, os.O_RDONLY)
    offsets = [4096 * places.randrange(os.path.getsize(path) // 4096) for _ in range(design.DRIVE_READS)]
    server.drop_files()
    # No page beside those asked
    os.posix_fadvise(file, 0, 0, os.POSIX_FADV_RANDOM)
    began = time.perf_counter()
    for offset in offsets:
        os.pread(file, 4096, offset)
    results.add(design.DRIVE, design.COLD, "drive", "ms", scored=False, speed=1000 * (time.perf_counter() - began) / len(offsets))
    os.close(file)


# ---------------------------------------------------------------- the first sync of wallet mode


def add_wallet(results, done, node, answers, index):
    """One first sync. The processor time of the node is shown, and has no
    part in the score: a build changes what it asks of the node, not the node."""
    results.add(design.SYNC, design.WALLET, "sync", "s", speed=done["seconds"], cpu=done["cpu"], peak=done["peak"], written=done["written"], size=done["size"])
    results.add(design.SYNC_NODE, design.WALLET, "", "s", scored=False, cpu=done["node cpu"])
    results.answers["routes"] = {question: [(status, len(body), hashlib.blake2b(body, digest_size=16).hexdigest())] for question, (status, body) in answers.items()}
    first = results.index = results.index or index
    changed = [name for name in sorted({*first, *index}) if first.get(name) != index.get(name)]
    results.raw.append({"test": design.SYNC, **done, "changed": changed})
    results.node = node


# ---------------------------------------------------------------- the frozen things


def get_json(server, target):
    with urllib.request.urlopen(server.url + target) as answer:
        return json.load(answer)


def hashes_above(server, best, count):
    """The hashes of the last blocks up to the best one, the lowest first."""
    heights = range(best - count + 1, best + 1)
    found = {}
    for start in range(0, count, 100):
        for block in get_json(server, "/block/heights?notx=true&heights=" + ",".join(map(str, heights[start:start + 100]))):
            found[block["height"]] = block["hash"]
    return [found[height] for height in heights]


def freeze_routes(client, server, script, inputs, folder):
    """The cases of store_timing.py as requests, each with its area, by the
    size of its answer, and with how many times a pass asks it, by its time."""
    subprocess.run([sys.executable, "-I", script, folder, "--server", "indexer", server.url, "--rpc", "http://127.0.0.1:1", "--inputs", inputs, "--list"],
                   check=True, stdout=subprocess.DEVNULL)
    lines = read_requests(os.path.join(folder, "requests.tsv"))
    file = os.path.join(folder, "asked.tsv")
    write_requests(file, [["route", *line[1:]] for line in lines for _ in range(5)])
    _, rows = client.once(server, file, "--connections", 1)
    cases = []
    for i, line in enumerate(lines):
        asked = rows[5 * i:5 * i + 5]
        size, seconds = asked[0][3], statistics.median(ms for _, ms, *_ in asked) / 1000
        times = min(max(round(design.ROUTE_SECONDS / seconds), design.ROUTE_TIMES[0]), design.ROUTE_TIMES[1])
        area = design.SMALL if size < design.SMALL_BYTES else design.LISTS if size < design.LIST_BYTES else design.HUGE
        cases.append({"name": line[0].replace(" | ", ": "), "area": area, "times": times, "bytes": size, "request": ["route", *line[1:]]})
    return cases
