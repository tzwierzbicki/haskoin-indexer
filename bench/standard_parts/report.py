# The report of a benchmark: the scores of a build against another, and the
# tests that moved. Everything here is a function of the results alone.
import math, statistics

import design

# The measures of a test, in the order of the report: the title of its
# table, the limit of a change, and the smallest value that says something
MEASURES = {
    "cpu": ("Processor time", design.TEST_LIMIT, 0),
    "allocated": ("Bytes allocated for each request", design.WORK_LIMIT, 0),
    # Under one read in two requests, the reads are those of the runtime
    "reads": ("Read calls for each request", design.WORK_LIMIT, 0.5),
    "drive": ("KiB read from the drive for each request", design.WORK_LIMIT, 1),
    "live": ("Live data", design.WORK_LIMIT, 0),
    "peak": ("Largest resident memory", design.MEMORY_LIMIT, 0),
    "written": ("Written to the drive", design.WRITTEN_LIMIT, 0),
    "size": ("Size of the index", design.WORK_LIMIT, 0)}
LISTS = ["speed", *MEASURES]


def percent(share, digits=1):
    return f"{100 * share:+.{digits}f} %".replace("-0.0 %", "+0.0 %")


def geometric_mean(values):
    return math.exp(statistics.fmean(map(math.log, values)))


def with_fastest(run):
    """The tests of a run, and after each route whose median swings, one more
    test: the fastest answer of each of its series."""
    tests = {}
    for name, test in run["tests"].items():
        tests[name] = test
        if name in design.FASTEST:
            series = [raw["tool"]["latency ms"]["min"] for raw in run["raw"] if raw["test"] == name]
            tests[f"{name}, fastest answer"] = {"area": test["area"], "group": test["group"], "unit": test["unit"], "scored": True, "speed": series}
    return tests


def merged(runs):
    """The tests of several runs of one build as those of one run, with the
    repeats of all."""
    tests = {}
    for run in runs:
        for name, test in with_fastest(run).items():
            into = tests.setdefault(name, {**test, **{m: [] for m in LISTS if m in test}})
            for measure in LISTS:
                if measure in test:
                    into.setdefault(measure, []).extend(test[measure])
    return tests


def ratio(old, new, measure):
    """The middle value of a measure of the new build over the one of the
    old build, or None. A speed is a rate, whatever its unit: above 1, the
    new build is faster. Of the others, less is better."""
    if not old.get(measure) or not new.get(measure):
        return None
    a, b = statistics.median(old[measure]), statistics.median(new[measure])
    if a <= 0 or b <= 0:
        return None
    return a / b if measure == "speed" and old["unit"] != "/s" else b / a


def in_scores(name, test, measure):
    """Whether a measure of a test counts in the scores: not when it, or the
    speed of the test, is noisy enough to have a limit of its own."""
    return test["scored"] and not {(name, "speed"), (name, measure)} & design.OWN_LIMITS.keys()


def scores(old, new, measure):
    """The score of each area for a measure, and of all: the geometric mean
    of the ratios of the tests of each group, then of the groups, then of the
    areas, so that each area counts the same. An area that only --area gives
    has no part in the score of all, which is None without another one."""
    areas = {}
    for name, test in old.items():
        change = ratio(test, new.get(name, {}), measure) if in_scores(name, test, measure) else None
        if change:
            areas.setdefault(test["area"], {}).setdefault(test["group"], []).append(change)
    found = {area: geometric_mean([geometric_mean(group) for group in areas[area].values()]) for area in design.AREAS + design.APART if area in areas}
    whole = [score for area, score in found.items() if area in design.AREAS]
    return found, geometric_mean(whole) if whole else None


def apart(old, new):
    """Whether the repeats of two builds do not overlap."""
    return max(old) < min(new) or max(new) < min(old)


def limit_of(name, test, measure, limit):
    """The limit of a change of one test: its own one, the one of the routes,
    or the one of the measure."""
    routes = test["group"] == "routes" and measure in ("speed", "cpu")
    return design.OWN_LIMITS.get((name, measure), design.ROUTE_LIMIT if routes else limit)


def has_moved(name, old, new, measure, limit):
    """Whether a measure of one test changed by more than its limit, up or
    down alike, and the repeats of the two builds do not overlap."""
    change = ratio(old, new, measure)
    return bool(change) and abs(math.log(change)) > math.log(1 + limit_of(name, old, measure, limit)) and apart(old[measure], new[measure])


def moved(old, new, measure, limit, least=0):
    """The tests whose measure has moved: (name, old value, new value,
    change), the largest change first."""
    found = []
    for name, test in old.items():
        if has_moved(name, test, new.get(name, {}), measure, limit):
            change = ratio(test, new[name], measure)
            values = statistics.median(test[measure]), statistics.median(new[name][measure])
            if max(values) >= least:
                found.append((name, *values, change - 1))
    return sorted(found, key=lambda row: -abs(math.log(1 + row[3])))


# ---------------------------------------------------------------- the trust


def yardstick_change(old, new):
    """How much faster the pinned program ran the second time, for each of
    its things and for all together."""
    changes = {name: (new[name]["value"] / old[name]["value"]) ** (1 if old[name]["unit"] == "/s" else -1) for name in old if name in new}
    return changes, geometric_mean(changes.values()) if changes else 1


def yardstick_notes(yardstick):
    """Why the machine of a run is not the one of the kept figure: sentences,
    none when it is."""
    notes = []
    kept, start, end = (yardstick.get(k) for k in ("kept", "start", "end"))
    for old, new, when in [(kept, start, "at the start of the run than when its figure was kept"), (kept, end, "at the end of the run than when its figure was kept"),
                           (start, end, "at the end of the run than at its start")]:
        if old and new:
            changes, all_ = yardstick_change(old, new)
            if abs(all_ - 1) > design.YARDSTICK_LIMIT:
                most = max(changes, key=lambda name: abs(math.log(changes[name])))
                notes.append(f"The machine changed: the pinned program was {abs(100 * (all_ - 1)):.1f} % {'faster' if all_ > 1 else 'slower'} {when} (most: {most}, {percent(changes[most] - 1)}).")
    return notes


def trust_notes(label, run):
    """What makes the figures of one run less sure."""
    notes = [f"{note} The comparison is not reliable." for note in yardstick_notes(run["yardstick"])]
    if run["noise"]:
        notes.append("The run started on a machine that was not quiet: " + "; ".join(run["noise"]) + ".")
    # The loads alone, which last 4 s: over the fraction of a second of a
    # route, a few ticks of the system look like a busy core
    disturbed = sorted({raw["test"] for raw in run["raw"] if raw.get("other cores", 0) > design.OTHER_CORES and raw["tool"].get("client wall s", 0) >= 1})
    if disturbed:
        notes.append(f"Other programs kept more than {design.OTHER_CORES} cores busy during {len(disturbed)} tests: {', '.join(disturbed[:5])}.")
    bad = {raw["test"]: raw["bad"] for raw in run["raw"] if raw.get("bad")}
    if bad:
        notes.append(f"{sum(bad.values())} answers were wrong or missing under load, in: {', '.join(list(bad)[:5])}.")
    changed = sorted({name for raw in run["raw"] for name in raw.get("changed", ())})
    if changed:
        notes.append(f"Two syncs of this one build gave another index: {', '.join(changed)}.")
    return [f"{label}: {note}" for note in notes]


def answer_changes(old, new):
    """The pools whose answers differ: (pool, count, all, the first)."""
    found = []
    for pool in old:
        if pool in new:
            pairs = list(zip(old[pool], new[pool]))
            differ = [i for i, (a, b) in enumerate(pairs) if a[1:] != b[1:]]
            if differ:
                found.append((pool, len(differ), len(pairs), pairs[differ[0]]))
    return found


# ---------------------------------------------------------------- the text


def number(value, measure, unit=""):
    if measure in ("live", "peak", "written", "size"):
        return f"{value / 2**20:,.4g} MiB"
    if measure == "cpu":
        return f"{value:.1f} s" if unit == "s" else f"{value:.3g} ms" if value < 100 else f"{value:.0f} ms"
    text = f"{value:,.0f}" if abs(value) >= 1000 else f"{value:.4g}"
    return f"{text} {unit}".strip() if measure == "speed" else text


def table(header, rows, left=1):
    """A table of Markdown that is aligned for the terminal too."""
    rows = [list(map(str, row)) for row in rows]
    widths = [max(len(row[i]) for row in [header, *rows]) for i in range(len(header))]
    line = lambda row: "| " + " | ".join(cell.ljust(w) if i < left else cell.rjust(w) for i, (cell, w) in enumerate(zip(row, widths))) + " |"
    rule = "|" + "|".join("-" * (w + 2) if i < left else "-" * (w + 1) + ":" for i, w in enumerate(widths)) + "|"
    return "\n".join([line(header), rule, *map(line, rows)])


def word(change, limit, better, worse):
    """The verdict on a change that is above 0 for `better`."""
    return "same" if abs(change) <= limit else better if change > 0 else worse


def score_rows(old, new):
    speeds, speed = scores(old, new, "speed")
    costs, cost = scores(old, new, "cpu")
    rows = []
    lines = [(area, speeds[area], costs.get(area), area_limit(area)) for area in speeds]
    if speed is None:
        # Areas that have no part in ALL: the first one is the headline
        _, speed, cost, least = lines[0]
    else:
        least = all_limit(speeds)
        lines.append(("ALL", speed, cost, least))
    for name, s, c, limit in lines:
        rows.append([name, percent(s - 1), word(s - 1, limit, "FASTER", "SLOWER"), *([percent(c - 1), word(1 - c, limit, "LESS", "MORE")] if c else ["", ""])])
    return rows, speed, cost, least


def area_limit(area):
    return design.APART_LIMIT if area in design.APART else design.SCORE_LIMIT


def all_limit(areas):
    """The limit of the score of all: the mean of all the areas moves less
    than an area, but not that of an area measured alone."""
    return design.ALL_LIMIT if set(design.AREAS) <= set(areas) else design.SCORE_LIMIT


def figures(tests, others=None):
    """Every figure of the areas that have no part in ALL, as rows: they are
    few, and the lists of the changes past a limit would hide most of them.
    With the tests of another build, its figures come beside, and the change."""
    rows = []
    for name, test in tests.items():
        for measure in LISTS if test["area"] in design.APART else ():
            title = MEASURES[measure][0] if measure in MEASURES else "Time"
            value = lambda t: number(statistics.median(t[measure]), measure, t["unit"])
            if test.get(measure) and others is None:
                rows.append([name, title, value(test)])
            elif test.get(measure) and others.get(name, {}).get(measure):
                change = ratio(test, others[name], measure)
                rows.append([name, title, value(test), value(others[name]), percent((1 / change if measure == "speed" else change) - 1) if change else ""])
    return rows


def headline(new_name, old_name, speed, cost, limit):
    say = lambda change, better, worse: ("no change past the limit" if abs(change) <= limit else f"{abs(100 * change):.1f} % {better if change > 0 else worse}")
    text = f"{new_name} against {old_name}. Speed: {say(speed - 1, 'faster', 'slower')} ({percent(speed - 1)})."
    return text + (f" Processor time: {say(1 - cost, 'less', 'more')} ({percent(cost - 1)})." if cost else "")


def compared(old_name, old_runs, new_name, new_runs, answers=(), notes=()):
    """The report of a build, the new one, against another, the old one."""
    old, new = merged(old_runs), merged(new_runs)
    rows, speed, cost, least_change = score_rows(old, new)
    parts = [f"# {new_name} against {old_name}", headline(new_name, old_name, speed, cost, least_change)]
    cautions = list(notes) + [n for name, runs in ((old_name, old_runs), (new_name, new_runs)) for run in runs for n in trust_notes(name, run)]
    if cautions:
        parts.append("**Read this first**\n\n" + "\n".join(f"- {note}" for note in cautions))
    parts.append("## Scores\n\nSpeed: above 0 is better. Processor time: below 0 is better.\n\n" + table(["Area", "Speed", "", "Processor time", ""], rows))
    every = figures(old, new)
    if every:
        parts.append("## Every figure of the first sync\n\n" + table(["Test", "", old_name, new_name, "Change"], every, left=2))
    faster = moved(old, new, "speed", design.TEST_LIMIT)
    parts.append(f"## Single tests whose speed moved\n\n" + (table(
        ["Test", old_name, new_name, "Speed", ""], [[name, number(a, "speed", old[name]["unit"]), number(b, "speed", old[name]["unit"]), percent(c), "FASTER" if c > 0 else "SLOWER"]
                                                     for name, a, b, c in faster]) if faster else "None."))
    for measure, (title, limit, least) in MEASURES.items():
        changes = moved(old, new, measure, limit, least)
        if changes:
            parts.append(f"## {title}: the changes\n\n" + table(
                ["Test", old_name, new_name, "Change", ""], [[name, number(a, measure, old[name]["unit"]), number(b, measure, old[name]["unit"]), percent(c), "LESS" if c < 0 else "MORE"]
                                                              for name, a, b, c in changes]))
    parts.append("## Answers\n\n" + ("\n".join(answers) or "The two builds gave the same answers."))
    present = {test["area"] for test in old.values()}
    apart_lines = [f"- The score of the {area} within {100 * design.APART_LIMIT:.0f} % says nothing. It has no part in ALL." for area in design.APART if area in present]
    parts.append("## How to read this\n\n" + "\n".join(apart_lines + ([] if present <= set(design.APART) else [
        f"- A score is the geometric mean of the changes of its tests. Each area counts the same in ALL. The score of an area within {100 * design.SCORE_LIMIT:.0f} % says nothing, nor does that of ALL within {100 * least_change:.0f} %.",
        f"- A single test is listed when it moved by more than {100 * design.TEST_LIMIT:.0f} % (a route asked one request at a time, {100 * design.ROUTE_LIMIT:.0f} %; a noisy test, a limit of its own), and when the repeats of the two builds do not overlap.",
        "- The bytes allocated, the read calls and what the drive gives do not depend on the state of the machine: a change of them is real."])))
    return "\n\n".join(parts) + "\n"


def summary(name, run):
    """The report of one run alone: the middle value of each test."""
    every = figures(run["tests"])
    rows = [[test, t["area"], number(statistics.median(t["speed"]), "speed", t["unit"]), number(statistics.median(t["cpu"]), "cpu", t["unit"]) if t.get("cpu") else ""]
            for test, t in with_fastest(run).items() if t.get("speed")]
    notes = trust_notes(name, run)
    return "\n\n".join([f"# {name}", *(["**Read this first**\n\n" + "\n".join(f"- {n}" for n in notes)] if notes else []),
                        "A processor time in ms is the one of a request.\n\n" + table(["Test", "Area", "Speed", "Processor time"], rows, left=2),
                        *([table(["Test", "", "Value"], every, left=2)] if every else [])]) + "\n"


def spread(run):
    """How far apart the repeats of each test of a run are, the largest
    first: (test, the largest less the smallest over the middle one)."""
    found = [(name, (max(t["speed"]) - min(t["speed"])) / statistics.median(t["speed"])) for name, t in run["tests"].items() if len(t.get("speed", ())) > 1]
    return sorted(found, key=lambda row: -row[1])
