# The builds that the benchmark compares: a commit exported into a folder of
# its own, compiled as a release, and only its programs kept.
import json, os, re, shutil, subprocess, sys, time

import design

REPOSITORY = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PROGRAMS = ["haskoin-indexer", "first-build", "scan-chain", "follow", "serve-index"]
# The program that a commit before the standard benchmark lacks
ADDED = "serve-index"
ADDED_FILE = "bench/ServeIndex.hs"
# The times of bench/Follow.hs, which such a commit prints to the
# millisecond: too coarse for a sum of 300 blocks of about that long
FINER = {
    'seconds "start of the follower (s)" . subtract began =<<': 'printf "start of the follower (s): %.4f\\n" . subtract began =<<',
    "folds at %s: %.3f s": "folds at %s: %.6f s"}


def programs_of(areas):
    """The programs that some areas run. That of wallet mode is the indexer
    alone, so a commit whose library the benchmark cannot be compiled with
    can still be measured there."""
    return PROGRAMS[:1] if areas == [design.WALLET] else PROGRAMS


def with_benchmark(old, new, name):
    """The text of an old package.yaml with the benchmark `name` of a new
    one, when it lacks it."""
    if re.search(rf"^  {name}:$", old, re.M):
        return old
    entry = re.search(rf"^  {name}:\n(?:(?:   .*)?\n)+", new, re.M).group()
    head, mark, rest = old.partition("\nbenchmarks:\n")
    if not mark:
        raise ValueError("the package.yaml has no benchmarks")
    return head + mark + entry + rest


def with_finer_times(text):
    """The text of an old bench/Follow.hs that prints its times with the
    digits of the current one."""
    for coarse, fine in FINER.items():
        text = text.replace(coarse, fine)
    if not all(fine in text for fine in FINER.values()):
        raise ValueError("bench/Follow.hs does not print the times that the benchmark reads")
    return text


def rewrite(path, change):
    """Changes the text of a file by a function."""
    with open(path) as file:
        text = file.read()
    with open(path, "w") as out:
        out.write(change(text))


def git(*arguments):
    return subprocess.run(["git", "-C", REPOSITORY, *arguments], check=True, capture_output=True, text=True).stdout


def overlay_of(data, commit):
    """The folder of the files adapted for a commit, if there is one."""
    folder = os.path.join(data, "overlays")
    for name in os.listdir(folder) if os.path.isdir(folder) else []:
        if len(name) >= 7 and commit.startswith(name):
            return os.path.join(folder, name)


def export(revision, commit, source):
    """The files of a commit, or of the working tree as it is for `.`, with
    its new files, and without what git ignores."""
    os.makedirs(source)
    if revision == ".":
        files = [f for f in git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0")
                 if f and os.path.lexists(os.path.join(REPOSITORY, f))]
        subprocess.run(["tar", "-C", source, "-xf", "-"], check=True, input=subprocess.run(
            ["tar", "-C", REPOSITORY, "--null", "-T", "-", "-cf", "-"], check=True, input="\0".join(files).encode(), capture_output=True).stdout)
    else:
        archive = subprocess.run(["git", "-C", REPOSITORY, "archive", commit], check=True, capture_output=True).stdout
        subprocess.run(["tar", "-C", source, "-xf", "-"], check=True, input=archive)


def add_benchmark(data, commit, source):
    """Adds what a commit lacks of the standard benchmark: the current file,
    or the one of its overlay. Gives the overlay."""
    if not os.path.exists(os.path.join(source, ADDED_FILE)):
        shutil.copy(os.path.join(REPOSITORY, ADDED_FILE), os.path.join(source, ADDED_FILE))
    with open(os.path.join(REPOSITORY, "package.yaml")) as file:
        new = file.read()
    rewrite(os.path.join(source, "package.yaml"), lambda old: with_benchmark(old, new, ADDED))
    rewrite(os.path.join(source, "bench", "Follow.hs"), with_finer_times)
    overlay = overlay_of(data, commit)
    if overlay:
        shutil.copytree(overlay, source, dirs_exist_ok=True)
    return overlay


def compile_release(source, log, scope, programs):
    """Compiles programs with stack, and gives the folder that holds them."""
    targets = [f"haskoin-indexer:{'exe' if name == PROGRAMS[0] else 'bench'}:{name}" for name in programs]
    with open(log, "w") as out:
        done = subprocess.run(scope + ["stack", "build", "--no-nix", "--no-run-benchmarks", *targets], cwd=source, stdout=out, stderr=out, stdin=subprocess.DEVNULL)
    if done.returncode:
        sys.exit(f"the build failed: see {log}\n" + "".join(open(log, errors="replace").readlines()[-30:]))
    dist = subprocess.run(["stack", "path", "--no-nix", "--dist-dir"], cwd=source, check=True, capture_output=True, text=True).stdout.strip()
    return os.path.join(source, dist, "build")


def make(data, revision, name, scope, wanted):
    """Makes the build of a revision, and gives its name."""
    commit = git("rev-parse", "--verify", "HEAD^{commit}" if revision == "." else revision + "^{commit}").strip()
    changed = revision == "." and bool(git("status", "--porcelain").strip())
    name = name or (f"tree-{commit[:7]}-{time.strftime('%Y%m%d-%H%M')}" if changed else commit[:7])
    folder = os.path.join(data, "builds", name)
    if os.path.exists(os.path.join(folder, "BUILD.json")):
        sys.exit(f"the build {name} is there already: {folder}. Remove the folder, or give another name with --name.")
    source, programs = os.path.join(folder, "src"), os.path.join(folder, "bin")
    for old in (source, programs):
        shutil.rmtree(old, ignore_errors=True)
    export(revision, commit, source)
    overlay = add_benchmark(data, commit, source) if ADDED in wanted else None
    print(f"compiling {name}: the log is {folder}/build.log", flush=True)
    start = time.time()
    built = compile_release(source, os.path.join(folder, "build.log"), scope, wanted)
    os.makedirs(programs)
    for program in wanted:
        shutil.copy2(os.path.join(built, program, program), programs)
    facts = {"name": name, "commit": commit, "subject": git("log", "-1", "--format=%s", commit).strip(), "tree as it was": changed,
             "overlay": overlay, "made": time.strftime("%Y-%m-%d %H:%M:%S"), "seconds": round(time.time() - start)}
    with open(os.path.join(folder, "BUILD.json"), "w") as out:
        json.dump(facts, out, indent=1)
    # The sources and what stack made of them take about 1 GB: only a build
    # that failed keeps them, to look at
    shutil.rmtree(source)
    return name


def find(data, name):
    """The folder and the facts of a build, from its name or the start of it."""
    folder = os.path.join(data, "builds")
    names = sorted(n for n in (os.listdir(folder) if os.path.isdir(folder) else []) if os.path.exists(os.path.join(folder, n, "BUILD.json")))
    found = [n for n in names if n == name] or [n for n in names if n.startswith(name)]
    if len(found) != 1:
        sys.exit(f"{'no build is' if not found else 'several builds are'} named {name}: there are {', '.join(names) or 'none'}. Make one with: standard.py build COMMIT")
    path = os.path.join(folder, found[0])
    return path, json.load(open(os.path.join(path, "BUILD.json")))
