# What the benchmark asks of the machine: the cores, the quiet, the page
# cache, a folder in memory, and programs that end with the benchmark.
import concurrent.futures, contextlib, json, os, re, select, shutil, signal, socket, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "check"))
from store_load import busy_ticks, cpu_list, other_builds, read_sensors  # noqa: E402, F401

SHM = "/dev/shm"
FOLDER = "haskoin-standard-"
# In GB. In memory at once: the files of testnet4 (13) with a build of it,
# or what the build of mainnet writes (about 12). The page cache holds the
# files of testnet4 as well, which the server reads.
SHM_NEEDED, MEMORY_NEEDED = 20, 36
TICKS = os.sysconf("SC_CLK_TCK")


def read(path, default=None):
    try:
        with open(path) as file:
            return file.read().strip()
    except OSError:
        return default


# ---------------------------------------------------------------- the cores


def cores_text(cores):
    return ",".join(map(str, sorted(cores)))


def one_a_core(cpus):
    """The processors without the second thread of a core."""
    first = lambda cpu: cpu_list(read(f"/sys/devices/system/cpu/cpu{cpu}/topology/thread_siblings_list", str(cpu)))[0]
    return [cpu for cpu in cpus if first(cpu) == cpu or first(cpu) not in cpus]


def choose_cores():
    """The cores of each part, from those of the machine: the fast ones, 8
    for the builds and 4 for the server, and all the others for the client."""
    allowed = sorted(os.sched_getaffinity(0))
    fast = [c for c in cpu_list(read("/sys/devices/cpu_core/cpus", "") or cores_text(allowed)) if c in allowed]
    fast = one_a_core(fast)
    server = fast[:4]
    shared = {s for c in server for s in cpu_list(read(f"/sys/devices/system/cpu/cpu{c}/topology/thread_siblings_list", str(c)))}
    others = [c for c in allowed if c not in shared]
    # The slow cores of a mixed machine, when there are enough of them
    slow = [c for c in others if c not in fast]
    return {"build": cores_text(fast[:8]), "server": cores_text(server), "client": cores_text(slow if len(slow) >= 8 else others or allowed)}


@contextlib.contextmanager
def on_cores(cores):
    """Keeps this script itself on some cores, for a while."""
    before = os.sched_getaffinity(0)
    os.sched_setaffinity(0, cpu_list(cores))
    try:
        yield
    finally:
        os.sched_setaffinity(0, before)


def outer_address():
    """An address of this machine that is not the loopback, or None."""
    done = subprocess.run(["ip", "-4", "-o", "addr", "show", "scope", "global", "up"], capture_output=True, text=True) if shutil.which("ip") else None
    found = re.search(r"inet (\S+)/", done.stdout) if done else None
    return found and found.group(1)


def facts():
    """What the machine is, for the record of a run."""
    model = re.search(r"model name\s*: (.*)", read("/proc/cpuinfo", ""))
    return {"processor": model and model.group(1), "processors": os.cpu_count(), "kernel": os.uname().release,
            "governor": read("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"), "preference": read("/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference"),
            "power": [read(f"/sys/class/power_supply/{p}/online") for p in (os.listdir("/sys/class/power_supply") if os.path.isdir("/sys/class/power_supply") else [])
                      if read(f"/sys/class/power_supply/{p}/type") == "Mains"],
            "sensors": read_sensors()}


# ---------------------------------------------------------------- the quiet


def running(name):
    return [pid for pid in os.listdir("/proc") if pid.isdigit() and read(f"/proc/{pid}/comm") == name]


def noise(limit, seconds=3):
    """Why the machine is not quiet: a list of sentences, empty when it is."""
    why = [f"a bitcoind runs (process {pid})" for pid in running("bitcoind")] + [f"a build runs: {b}" for b in other_builds()]
    before = busy_ticks()
    time.sleep(seconds)
    busy = (busy_ticks() - before) / TICKS / seconds
    if busy > limit:
        why.append(f"other programs keep {busy:.1f} cores busy (the limit is {limit})")
    free = shutil.disk_usage(SHM).free / 1e9
    if free < SHM_NEEDED:
        why.append(f"{SHM} has {free:.0f} GB free, and the benchmark needs {SHM_NEEDED}")
    available = int(re.search(r"MemAvailable:\s*(\d+)", read("/proc/meminfo")).group(1)) * 1024 / 1e9
    if available < MEMORY_NEEDED:
        why.append(f"the machine has {available:.0f} GB of memory available, and the benchmark needs {MEMORY_NEEDED}")
    return why


# ---------------------------------------------------------------- the memory


def alive(pid):
    return os.path.exists(f"/proc/{pid}")


def remove_left(parent):
    """Removes the folders that a killed benchmark left under a parent. Their
    names hold its process."""
    for name in os.listdir(parent):
        left = re.fullmatch(re.escape(FOLDER) + r"(\d+)-.*", name)
        if left and not alive(left.group(1)):
            shutil.rmtree(os.path.join(parent, name), ignore_errors=True)


class Scratch:
    """A folder under a parent, in memory or on the drive, that is removed at
    the end."""

    def __init__(self, parent=SHM):
        self.parent = parent

    def __enter__(self):
        os.makedirs(self.parent, exist_ok=True)
        remove_left(self.parent)
        self.path = tempfile.mkdtemp(prefix=f"{FOLDER}{os.getpid()}-", dir=self.parent)
        return self

    def __exit__(self, *_):
        shutil.rmtree(self.path, ignore_errors=True)

    def folder(self, name):
        """An empty folder of this name."""
        path = os.path.join(self.path, name)
        shutil.rmtree(path, ignore_errors=True)
        os.makedirs(path)
        return path


def copy_all(files, folder):
    """Copies files into a folder, 8 at once."""
    if files:
        subprocess.run(["xargs", "-0", "-P", "8", "-n", "4", "cp", "-t", folder], input="\0".join(files).encode(), check=True)


def warm(files):
    """Reads files whole, 8 at once, so that they are in the page cache."""
    def read_whole(path):
        buffer = bytearray(1 << 20)
        with open(path, "rb", buffering=0) as file:
            while file.readinto(buffer):
                pass
    with concurrent.futures.ThreadPoolExecutor(8) as threads:
        list(threads.map(read_whole, files))


def drop(files):
    """Takes files out of the page cache."""
    # Only what is on the drive already can be dropped
    os.sync()
    for path in files:
        with open(path, "rb") as file:
            os.posix_fadvise(file.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)


# ---------------------------------------------------------------- the programs


def scope(memory):
    """The command that bounds the memory of a program, without swap, where
    systemd is."""
    return ["systemd-run", "--user", "--scope", "-q", "-p", f"MemoryMax={memory}", "-p", "MemorySwapMax=0"] if shutil.which("systemd-run") else []


CHILDREN = []


def start(command, patience=10, **options):
    """Starts a program that `stop_all` ends, and kills only after so many
    seconds. systemd-run and taskset become the program that they start, so
    the process is the program itself."""
    process = subprocess.Popen(command, **options)
    process.patience = patience
    CHILDREN.append(process)
    return process


def wait_or_kill(process):
    try:
        process.wait(process.patience)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def stop(process):
    """Asks one program to end, and waits for its end."""
    if process.poll() is None:
        process.terminate()
    wait_or_kill(process)
    CHILDREN.remove(process)


def stop_all():
    # A copy: a thread that waits for a program takes it off the list
    children = list(CHILDREN)
    for process in children:
        if process.poll() is None:
            process.terminate()
    for process in children:
        wait_or_kill(process)
    CHILDREN.clear()


def stop_on_signals():
    """Makes the signals that stop a program run the ends of its blocks."""
    def stop(number, _):
        raise SystemExit(f"stopped by {signal.Signals(number).name}")
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, stop)


def cpu_of(pid):
    """The processor seconds of a process so far, by the ticks of the system."""
    fields = read(f"/proc/{pid}/stat", "").rpartition(")")[2].split()
    return (int(fields[11]) + int(fields[12])) / TICKS if fields else None


def peak_and_written(pid):
    """The largest resident memory of a process, and the bytes that it wrote
    to the drive: those that it gave the system to write, less those that never
    got there, as it deleted their file first."""
    peak, io = read(f"/proc/{pid}/status"), read(f"/proc/{pid}/io")
    given, deleted = (int(re.search(rf"^{field}: (\d+)", io, re.M).group(1)) for field in ("write_bytes", "cancelled_write_bytes"))
    return {"peak": 1024 * int(re.search(r"VmHWM:\s*(\d+)", peak).group(1)), "written": given - deleted, "given to write": given}


def run_timed(command, on_line=None):
    """Runs a program to its end: its standard output, its wall time and its
    exact processor time. Each line of its standard error goes to on_line,
    as it comes, with the pid."""
    began = time.monotonic()
    with tempfile.TemporaryFile("w+") as out, tempfile.TemporaryFile("w+") as errors:
        process = start(command, stdout=out, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True)
        for line in process.stderr:
            errors.write(line)
            if on_line:
                on_line(line, process.pid)
        _, status, used = os.wait4(process.pid, 0)
        wall = time.monotonic() - began
        process.returncode = os.waitstatus_to_exitcode(status)
        CHILDREN.remove(process)
        out.seek(0)
        text = out.read()
        if process.returncode:
            errors.seek(0)
            raise RuntimeError(f"{' '.join(command)}: exit {process.returncode}\n{text[-1500:]}\n{errors.read()[-1500:]}")
    return text, wall, used.ru_utime + used.ru_stime


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Server:
    """An index served by the program serve-index of a build."""

    def __init__(self, program, blocks, index, best, cores, memory, log):
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.log = open(log, "a")
        began = time.monotonic()
        count = len(cpu_list(cores))
        self.process = start(scope(memory) + ["taskset", "-c", cores, program, blocks, index, "--network", "btctest4", "--best", best, "--port", str(self.port),
                                              "+RTS", f"-N{count}", "-RTS"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log, text=True, bufsize=1)
        self.pid = self.process.pid
        self.folders, self.files = (blocks, index), []
        self.serving = self.line(120)
        self.started = time.monotonic() - began

    def line(self, seconds):
        ready, _, _ = select.select([self.process.stdout], [], [], seconds)
        text = self.process.stdout.readline() if ready else ""
        if not text:
            raise RuntimeError(f"the server gave no line: see {self.log.name}")
        return json.loads(text)

    def used(self):
        """What the server used so far: its own account, the count of its
        reads and the bytes that the drive gave it, and its largest resident
        memory since `forget_peak`."""
        self.process.stdin.write("\n")
        found = self.line(60)
        found["reads"], found["drive bytes"] = (int(re.search(rf"{name}: (\d+)", read(f"/proc/{self.pid}/io")).group(1)) for name in ("syscr", r"\bread_bytes"))
        found["peak bytes"] = 1024 * int(re.search(r"VmHWM:\s*(\d+)", read(f"/proc/{self.pid}/status")).group(1))
        return found

    def drop_files(self):
        """Takes the files that the server reads out of the page cache."""
        if not self.files:
            # Only what is on the drive already can be dropped
            os.sync()
            self.files = [os.open(os.path.join(top, name), os.O_RDONLY) for folder in self.folders for top, _, names in os.walk(folder) for name in names]
        for file in self.files:
            os.posix_fadvise(file, 0, 0, os.POSIX_FADV_DONTNEED)

    def forget_peak(self):
        with open(f"/proc/{self.pid}/clear_refs", "w") as out:
            out.write("5")

    def __enter__(self):
        return self

    def __exit__(self, *_):
        """The end of its input ends the server."""
        try:
            self.process.stdin.close()
            self.process.wait(20)
        except (OSError, subprocess.TimeoutExpired):
            self.process.kill()
            self.process.wait()
        CHILDREN.remove(self.process)
        for file in self.files:
            os.close(file)
        self.process.stdout.close()
        self.log.close()
