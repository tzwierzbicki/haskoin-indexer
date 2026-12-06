# The tables and the charts of a load benchmark against haskoin-store:
# every run and summary tables as CSV, and charts as SVG, from the
# results of store_load.py (runs.csv) and store_timing.py (summary.csv),
# for a report that is kept outside the repository. store_suite.py runs
# it as its last step.
#
#   python3 -I bench/check/load_report.py OUT --runs DIR...
#       [--setting LABEL=TEXT...] [--limit LABEL=MIB...]
#       [--timing LABEL=DIR...] [--soak LABEL...] [--ctx LOG...]
#       [--strace DIR] [--floor DIR...] [--servers NAME=TEXT...]
#
# OUT receives the CSV tables and the SVG charts. --runs names the folders
# of store_load.py run (their runs.csv are read together, told apart by
# their labels). A file or folder that an option names and that does not
# exist yet is left out, with a line that says so. --setting names the labels whose series are drawn, each
# with the text that the charts give for it, such as small="testnet4,
# 4 cores and 8 GiB each": for each, the answers a second and the latency
# of each workload against the clients, the processor time of a request,
# the capacities, the open loop, the light requests beside heavy pages,
# the memory under heavy pages and the context switches, when its runs
# hold them. By default, every label with closed-loop runs, with the
# label as its text. --limit gives the memory limit of the servers of a
# setting in MiB, drawn as a rule in its chart of the memory under heavy
# pages. --servers names the servers, in the order of the legends, each
# with the text of its legend, such as store=haskoin-store; by default
# the servers of the runs, by their names. The charts draw the first
# four, one for each colour of the palette: the tables hold all.
# --timing names the folders of store_timing.py, each with a label, such
# as small-warm=DIR: a table and a chart of each. --soak names the labels
# of the long runs at a fixed rate, whose memory and latency each second
# are drawn (the longest run of each server). --ctx names the logs of the
# context switches of the servers each second (CSV: time, then for each
# server NAME its "NAME voluntary" and "NAME involuntary" counts, as
# store_suite.py writes them), from which each run gets its switches per
# request. --strace names a folder of counts of strace -f -c of the
# indexer: NAME.txt and the tool's NAME.json for each workload, and
# baseline.txt for a start with no request. --floor names folders of
# results of store_load run against store_load serve (closed-N.json,
# open-RATE.json): the limits of the client itself, which a server must
# stay below for its measures to hold.
#
# Why this script: no plotting library is installed on the machines of
# the measures; the charts are plain SVG, which GitHub shows, with the
# colours of the light and the dark theme (prefers-color-scheme). Each
# server takes the slot of the palette of its place in --servers.
import csv, json, math, os, re, statistics, sys

ARGS = sys.argv[1:]


def values(name):
    found = []
    for i, arg in enumerate(ARGS):
        if arg == name:
            for value in ARGS[i + 1:]:
                if value.startswith("--"):
                    break
                found.append(value)
    return found


def pairs(name):
    """The NAME=VALUE values of an option, by their names, in their order."""
    return dict(value.split("=", 1) for value in values(name))


def present(path):
    """Whether a file or a folder that an option names exists: one that a
    step has not made yet is left out, with a line that says so."""
    if os.path.exists(path):
        return True
    print(f"no {path}: left out")
    return False


def file_name(label):
    """A label in the name of a file: "small gzip" gives small-gzip."""
    return re.sub(r"[^A-Za-z0-9.]+", "-", label).strip("-")


# ---------------------------------------------------------------- the charts

# Slots 1 to 4 of the reference palette of the dataviz method (blue,
# orange, aqua, yellow; validated for light and dark surfaces, the first
# three on every pair); text never wears a series colour.
STYLE = """<style>
text{font-family:system-ui,-apple-system,"Segoe UI",sans-serif}
.title{font-size:15px;font-weight:600;fill:#191919}
.sub,.axis,.label{font-size:12px;fill:#666666}
.axis{font-variant-numeric:tabular-nums}
.key{font-size:12px;fill:#191919}
.grid{stroke:#e7e7e7;stroke-width:1}
.base{stroke:#c2c2c2;stroke-width:1}
.link{stroke:#c2c2c2;stroke-width:1.5}
.s1{stroke:#257de0;fill:#257de0}
.s2{stroke:#f47230;fill:#f47230}
.s3{stroke:#00b894;fill:#00b894}
.s4{stroke:#f2a600;fill:#f2a600}
polyline.line,line.line{fill:none;stroke-width:2;stroke-linejoin:round;stroke-linecap:round}
.dot{stroke:#ffffff;stroke-width:2}
@media (prefers-color-scheme:dark){
.title,.key{fill:#efefef}.sub,.axis,.label{fill:#9c9c9c}
.grid{stroke:#303030}.base,.link{stroke:#474747}
.s1{stroke:#338ced;fill:#338ced}.s2{stroke:#e76624;fill:#e76624}
.s3{stroke:#00a888;fill:#00a888}.s4{stroke:#d28e05;fill:#d28e05}
.dot{stroke:#191919}}
</style>"""
# The text of each server in the legends, and the servers that the charts
# draw, in their order: main sets them
NAMES, SERVERS = {}, []
# The slots of the palette: the charts draw this many servers at most
SLOTS = 4


def slot(name):
    """The class of a server's colour: the slot of its place."""
    return f"s{SERVERS.index(name) + 1}"


def esc(text):
    return str(text).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def number(v):
    """An axis number: in full under 10,000, compact above."""
    if v >= 10000:
        return f"{v / 1000:g}K" if v < 1e6 else f"{v / 1e6:g}M"
    if v >= 1:
        return f"{v:,.0f}" if v == int(v) else f"{v:g}"
    return f"{v:g}"


class Scale:
    def __init__(self, low, high, start, end, log):
        self.low, self.high, self.start, self.end, self.log = low, high, start, end, log

    def __call__(self, v):
        if self.log:
            f = (math.log10(v) - math.log10(self.low)) / (math.log10(self.high) - math.log10(self.low))
        else:
            f = (v - self.low) / (self.high - self.low)
        return self.start + f * (self.end - self.start)


def log_ticks(low, high, base=10):
    """The ticks of a log axis: the powers of the base, with 2 and 5 between
    the powers of 10 when the range is short."""
    if base == 2:
        return [2 ** k for k in range(math.floor(math.log2(low)), math.ceil(math.log2(high)) + 1)]
    first, last = math.floor(math.log10(low)), math.ceil(math.log10(high))
    steps = [1, 2, 5] if last - first <= 3 else [1]
    return [m * 10 ** k for k in range(first, last + 1) for m in steps if low <= m * 10 ** k <= high]


def linear_ticks(high):
    step = 10 ** math.floor(math.log10(high / 4)) if high > 0 else 1
    for m in [1, 2, 2.5, 5, 10]:
        if high / (m * step) <= 6:
            step *= m
            break
    return [i * step for i in range(int(high / step) + 2) if i * step <= high * 1.0001 or i == 0], step


def svg(width, height, body, title, subtitle):
    head = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}" role="img" '
            f'aria-label="{esc(title)}">', STYLE, f'<text class="title" x="16" y="24">{esc(title)}</text>',
            f'<text class="sub" x="16" y="44">{esc(subtitle)}</text>']
    return "\n".join(head + body + ["</svg>"]) + "\n"


def legend(x, y, series):
    out = []
    for name in series:
        out += [f'<line class="{slot(name)} line" x1="{x}" y1="{y}" x2="{x + 18}" y2="{y}"/>',
                f'<circle class="{slot(name)} dot" cx="{x + 9}" cy="{y}" r="4"/>', f'<text class="key" x="{x + 24}" y="{y + 4}">{esc(NAMES[name])}</text>']
        x += 30 + 7.2 * len(NAMES[name])
    return out


def end_value(v):
    """A value at the end of a line, in plain digits: 2,765, 54.8, 0.52."""
    return f"{v:,.0f}" if v >= 100 else f"{v:.1f}" if v >= 10 else f"{v:.2g}"


def line_panels(path, title, subtitle, panels, x_label, y_label, x_log=2, y_log=False, width=760, panel_height=300, limit=None):
    """Small multiples of line charts with shared axes: panels is a list of
    (panel title, {server: [(x, y), ...]}). limit is (value, text): a
    horizontal rule, such as a memory limit."""
    xs = [x for _, data in panels for points in data.values() for x, _ in points]
    ys = [y for _, data in panels for points in data.values() for _, y in points if y is not None and y > 0] + ([limit[0]] if limit else [])
    if not xs or not ys:
        return
    n = len(panels)
    # titled panels leave room under the legend for their titles
    left, right, top = 64, 24, (108 if any(t for t, _ in panels) else 92)
    gap = 36
    pw = (width - left - right - gap * (n - 1)) / n
    if y_log:
        y_low, y_high = 10 ** math.floor(math.log10(min(ys))), 10 ** math.ceil(math.log10(max(ys)))
        y_ticks = log_ticks(y_low, y_high)
    else:
        y_ticks, step = linear_ticks(max(ys) * 1.08)
        y_low, y_high = 0, y_ticks[-1] if y_ticks[-1] >= max(ys) else y_ticks[-1] + step
        y_ticks = [t for t in y_ticks if t <= y_high]
    if x_log:
        x_low, x_high = min(xs), max(xs)
        if x_low == x_high:
            x_low, x_high = x_low / 2, x_high * 2
        x_ticks = log_ticks(x_low, x_high, x_log)
    else:
        x_ticks, step = linear_ticks(max(xs))
        x_low, x_high = 0, max(max(xs), x_ticks[-1])
    # the legend names only the servers that the chart draws
    body = legend(left, 68, [s for s in SERVERS if any(data.get(s) for _, data in panels)])
    for i, (panel_title, data) in enumerate(panels):
        x0 = left + i * (pw + gap)
        sx = Scale(x_low, x_high, x0 + 8, x0 + pw - 8, bool(x_log))
        sy = Scale(y_low, y_high, top + panel_height, top, y_log)
        if n > 1:
            body.append(f'<text class="label" x="{x0}" y="{top - 8}">{esc(panel_title)}</text>')
        for t in y_ticks:
            body.append(f'<line class="grid" x1="{x0}" x2="{x0 + pw}" y1="{sy(t):.1f}" y2="{sy(t):.1f}"/>')
            if i == 0:
                body.append(f'<text class="axis" x="{x0 - 6}" y="{sy(t) + 4:.1f}" text-anchor="end">{number(t)}</text>')
        body.append(f'<line class="base" x1="{x0}" x2="{x0 + pw}" y1="{top + panel_height}" y2="{top + panel_height}"/>')
        if limit:
            body += [f'<line class="base" x1="{x0}" x2="{x0 + pw}" y1="{sy(limit[0]):.1f}" y2="{sy(limit[0]):.1f}"/>',
                     f'<text class="label" x="{x0 + 4}" y="{sy(limit[0]) - 6:.1f}">{esc(limit[1])}</text>']
        for t in x_ticks:
            if x_low <= t <= x_high:
                body.append(f'<text class="axis" x="{sx(t):.1f}" y="{top + panel_height + 18}" text-anchor="middle">{number(t)}</text>')
        ends = []
        for name in SERVERS:
            points = [(x, y) for x, y in sorted(data.get(name, [])) if y is not None and y > 0]
            if not points:
                continue
            body.append(f'<polyline class="{slot(name)} line" points="' + " ".join(f"{sx(x):.1f},{sy(y):.1f}" for x, y in points) + '"/>')
            # a dot for each point of a short series; a series of every
            # second (the soak) is a line only
            body += [f'<circle class="{slot(name)} dot" cx="{sx(x):.1f}" cy="{sy(y):.1f}" r="4"><title>{esc(NAMES[name])}: {x:g}, {y:,.4g}</title></circle>'
                     for x, y in points] if len(points) <= 40 else []
            ends.append((sy(points[-1][1]), name, points[-1][1]))
        # the value at the end of each line, when the ends lie apart
        ends.sort()
        if all(b[0] - a[0] >= 16 for a, b in zip(ends, ends[1:])):
            for y, name, v in ends:
                body.append(f'<text class="label" x="{x0 + pw - 4}" y="{y - 8:.1f}" text-anchor="end">{end_value(v)}</text>')
    body.append(f'<text class="label" x="{left + (width - left - right) / 2}" y="{top + panel_height + 40}" text-anchor="middle">{esc(x_label)}</text>')
    body.append(f'<text class="label" transform="translate(16 {top + panel_height / 2}) rotate(-90)" text-anchor="middle">{esc(y_label)}</text>')
    write(path, svg(width, top + panel_height + 54, body, title, subtitle))


def dot_rows(path, title, subtitle, rows, x_label, width=860, label_width=430):
    """One row per item, a dot for each server on a log axis, joined by a
    thin line: rows is a list of (label, {server: value})."""
    vs = [v for _, data in rows for v in data.values() if v and v > 0]
    low, high = 10 ** math.floor(math.log10(min(vs))), 10 ** math.ceil(math.log10(max(vs)))
    top, row, right = 92, 20, 24
    sx = Scale(low, high, label_width + 8, width - right, True)
    bottom = top + row * len(rows)
    body = legend(16, 68, [s for s in SERVERS if any(data.get(s) for _, data in rows)])
    for t in log_ticks(low, high):
        body.append(f'<line class="grid" x1="{sx(t):.1f}" x2="{sx(t):.1f}" y1="{top - 6}" y2="{bottom}"/>')
        body.append(f'<text class="axis" x="{sx(t):.1f}" y="{bottom + 16}" text-anchor="middle">{number(t)}</text>')
    for i, (label, data) in enumerate(rows):
        y = top + row * i + row / 2
        body.append(f'<text class="label" x="{label_width}" y="{y + 4:.1f}" text-anchor="end">{esc(label)}</text>')
        present = [s for s in SERVERS if data.get(s)]
        if len(present) >= 2:
            low, high = min(data[s] for s in present), max(data[s] for s in present)
            body.append(f'<line class="link" x1="{sx(low):.1f}" x2="{sx(high):.1f}" y1="{y:.1f}" y2="{y:.1f}"/>')
        for s in present:
            body.append(f'<circle class="{slot(s)} dot" cx="{sx(data[s]):.1f}" cy="{y:.1f}" r="4.5"><title>{esc(NAMES[s])}: {data[s]:,.4g}</title></circle>')
    body.append(f'<text class="label" x="{(label_width + width) / 2}" y="{bottom + 36}" text-anchor="middle">{esc(x_label)}</text>')
    write(path, svg(width, bottom + 48, body, title, subtitle))


def write(path, text):
    with open(path, "w") as out:
        out.write(text)
    print(f"wrote {path}")


# ---------------------------------------------------------------- the tables


def read_runs(folders):
    """The runs of the folders of store_load.py run, with the measures that
    the report derives: the share of refused requests, the answers of
    status 200 a second, the processor time of a request."""
    rows = []
    for folder in folders:
        for r in csv.DictReader(open(os.path.join(folder, "runs.csv"))):
            # The columns of runs.csv are those of its first run; the raw
            # result of each run holds all of its measures
            raw = os.path.join(folder, "raw", r["id"] + ".json")
            rows.append(r | {k: str(v) for k, v in json.load(open(raw))["row"].items()} if os.path.exists(raw) else r)
    for r in rows:
        for key in list(r):
            try:
                r[key] = float(r[key])
            except (TypeError, ValueError):
                pass
        # The cgroup of a server that died during its run went with it:
        # its processor time, and that of the other programs, are unknown
        if r.get("alive") == "False":
            r |= {"server cores busy": "", "server cpu s": "", "server system share": "", "other cpu cores": ""}
        # haskoin-store answers 429 past its limit of long requests: only
        # the answers of status 200 count as served
        statuses = json.loads(r["statuses"])
        r["refused %"] = round(100 * (1 - statuses.get("200", 0) / r["answered"]), 2) if r["answered"] else 0.0
        r["ok requests/s"] = round(r["requests/s"] * (1 - r["refused %"] / 100), 2)
        # The processor time of a request: that of a second over the answers
        # of a second (the time of the server covers the warm-up as well)
        rate = r["requests/s"] + (r.get("heavy requests/s") if isinstance(r.get("heavy requests/s"), float) else 0)
        r["server cpu ms/request"] = round(1000 * r["server cores busy"] / rate, 4) if rate and r["server cores busy"] != "" else ""
    return rows


def write_csv(path, rows):
    """Rows of dicts as CSV: the columns of every row, in their order of
    first appearance (an open loop adds the column of its rate)."""
    if rows:
        with open(path, "w", newline="") as out:
            writer = csv.DictWriter(out, fieldnames=list(dict.fromkeys(k for row in rows for k in row)))
            writer.writeheader()
            writer.writerows(rows)
        print(f"wrote {path}")


def point_of(r):
    return r["clients"] if r["mode"] == "closed" else r["rate"] if r["mode"] == "open" else r["heavy clients"]


def summary(runs):
    """One line per label, workload, mode, point and server: the median of
    its runs (the repetitions), and their spread. The counts of problems
    (mismatches, errors, dropped requests, throttling) are the sums over
    the runs, so that one run's problem shows; the memory is the most of
    any run."""
    groups = {}
    for r in runs:
        spoiled = lambda run: run.get("tip moved") == "True" or run.get("disturbed") == "True"
        if spoiled(r) and any(o["id"] != r["id"] and o["workload"] == r["workload"] and o["server"] == r["server"]
                              and point_of(o) == point_of(r) and o["label"] == r["label"] and not spoiled(o) for o in runs):
            continue  # a run during which a block arrived or another program took cores, run again
        groups.setdefault((r["label"], r["workload"], r["mode"], point_of(r), r["server"]), []).append(r)
    out = []
    for (label, workload, mode, point, server), rs in sorted(groups.items(), key=lambda kv: (kv[0][0], kv[0][1], kv[0][2], kv[0][3], kv[0][4])):
        med = lambda key: round(statistics.median(r[key] for r in rs if isinstance(r.get(key), float)), 4) if any(isinstance(r.get(key), float) for r in rs) else ""
        rates = [r["requests/s"] for r in rs]
        out.append({"label": label, "workload": workload, "mode": mode, "clients" if mode == "closed" else "rate" if mode == "open" else "heavy clients": point,
                    "server": server, "runs": len(rs), "requests/s": med("requests/s"), "ok requests/s": med("ok requests/s"), "refused %": med("refused %"),
                    "spread %": round(100 * (max(rates) - min(rates)) / statistics.median(rates), 1) if statistics.median(rates) else "",
                    "MB/s": med("MB/s"), "p50 ms": med("p50 ms"), "p90 ms": med("p90 ms"), "p99 ms": med("p99 ms"), "p99.9 ms": med("p99.9 ms"),
                    "max ms": med("max ms"), "server cpu ms/request": med("server cpu ms/request"), "server cores busy": med("server cores busy"),
                    "server system share": med("server system share"),
                    "rss max MiB": max(r["rss max MiB"] for r in rs if isinstance(r["rss max MiB"], float)) if any(isinstance(r["rss max MiB"], float) for r in rs) else "",
                    "mismatches, all runs": sum(r["mismatches"] for r in rs),
                    "errors and time-outs, all runs": sum(r["errors"] + r["timeouts"] for r in rs), "dropped, all runs": sum(r["dropped"] for r in rs), "client busiest thread share": max(r["client busiest thread share"] for r in rs),
                    "other cpu cores": max((r["other cpu cores"] for r in rs if isinstance(r["other cpu cores"], float)), default=""), "load before": max(r["load before"] for r in rs),
                    "cpu °C after": max(r["cpu °C after"] for r in rs if isinstance(r["cpu °C after"], float)),
                    "throttle events, all runs": sum(r["throttle events"] for r in rs), "started": min(r["started"] for r in rs)})
        if mode == "mixed":
            out[-1] |= {"heavy requests/s": med("heavy requests/s") if "heavy requests/s" in rs[0] else ""}
    return out


def by(rows, **match):
    return [r for r in rows if all(r.get(k) == v for k, v in match.items())]


def series(rows, key, value, refused=False):
    """The points of each server, but those where it refused requests:
    their latencies and rates are those of the refusals. refused keeps
    them, for a measure that refusals do not bias, such as memory."""
    return {s: [(r[key], r[value]) for r in by(rows, server=s) if isinstance(r[value], float) and (refused or r["refused %"] < 1)] for s in SERVERS}


def timed_servers(rows):
    """The servers of the rows of a summary of store_timing.py, in their
    order."""
    return [key.removesuffix(" median ms") for key in (rows[0] if rows else {}) if key.endswith(" median ms")]


def timing_table(label, folder):
    """The cases of a folder of store_timing.py, with the columns of each
    server that it timed, and the ratios of its reference to the others."""
    rows = list(csv.DictReader(open(os.path.join(folder, "summary.csv"))))
    each = lambda r, key: {f"{s} {key}": r.get(f"{s} {key}", "") for s in timed_servers(rows)}
    return [{"setting": label, "route": r["route"], "input": r["input"]} | each(r, "median ms") | each(r, "p95 ms")
            | {k: v for k, v in r.items() if k.startswith("ratio ")}
            | each(r, "bytes") | {"same bytes": r["same bytes"]} | each(r, "cpu ms/request") for r in rows]


def case_label(row, busy):
    """The label of a case of store_timing.py, with the busy addresses
    named by their rank, the order of --address: "busiest", "second
    busiest", then "busy address 3" and on."""
    route, what = row["route"].split(" ", 1)[1], row["input"]
    if "…" in what and "): " in what:
        address, rest = what.split(" (", 1)[0], what.split("): ", 1)[1]
        if address not in busy:
            busy.append(address)
        rank = busy.index(address)
        name = ["busiest address", "second busiest address"][rank] if rank < 2 else f"busy address {rank + 1}"
        what = f"{name}, {rest}"
    return f"{route}: {what}"


def main():
    global NAMES, SERVERS
    out = ARGS[0] if ARGS and not ARGS[0].startswith("--") else sys.exit("usage: load_report.py OUT --runs DIR... [--timing LABEL=DIR...]")
    os.makedirs(out, exist_ok=True)
    folders = [folder for folder in values("--runs") if present(os.path.join(folder, "runs.csv"))]
    runs = read_runs(folders)
    timing = {label: timing_table(label, folder) for label, folder in pairs("--timing").items() if present(os.path.join(folder, "summary.csv"))}
    found = [r["server"] for r in runs] + [s for rows in timing.values() for s in timed_servers(rows)]
    NAMES = pairs("--servers") or {name: name for name in dict.fromkeys(found)}
    SERVERS = list(NAMES)[:SLOTS]
    if len(NAMES) > SLOTS:
        print(f"the charts draw {', '.join(SERVERS)}: one server for each colour of the palette; the tables hold all")
    for label, rows in timing.items():
        write_csv(os.path.join(out, f"one-at-a-time-{file_name(label)}.csv"), rows)
        busy = []
        dots = [(case_label(r, busy), {s: float(r[f"{s} median ms"]) for s in SERVERS if r.get(f"{s} median ms")})
                for r in rows if r["route"] != "POST /transactions" or "new" not in r["input"]]
        dot_rows(os.path.join(out, f"one-at-a-time-{file_name(label)}.svg"), "Every route, one request at a time",
                 f"Median time of a request: {label}", dots, "milliseconds (log scale)", width=980, label_width=550)
    if not runs:
        return
    # every run with all its measures, which the summary takes medians of
    write_csv(os.path.join(out, "runs.csv"), sorted(runs, key=lambda r: r["started"]))
    table = summary(runs)
    write_csv(os.path.join(out, "load-summary.csv"), table)
    settings = pairs("--setting") or {label: label for label in dict.fromkeys(r["label"] for r in table if r["mode"] == "closed")}
    limits = pairs("--limit")
    for label, text in settings.items():
        setting_charts(out, table, label, text, limits.get(label))
    # the sync in each setting, side by side
    sync = [(text, series(by(table, label=label, mode="closed", workload="sync"), "clients", "ok requests/s"))
            for label, text in settings.items() if by(table, label=label, mode="closed", workload="sync")]
    if len(sync) > 1:
        line_panels(os.path.join(out, "throughput-sync.svg"), "The sync of a wallet: answers a second against clients",
                    "Closed loop, the requests of 250 full syncs of hw, in each setting; median of the runs", sync,
                    "clients at once (log scale)", "answers a second")
    logs = [path for path in values("--ctx") if present(path)]
    if logs:
        found = switches(runs, logs)
        write_csv(os.path.join(out, "context-switches.csv"), found)
        for label, text in settings.items():
            # 8 clients: past the knee of the indexer, and below the
            # refusals of haskoin-store, whose 429 answers cost almost nothing
            at8 = [r for r in found if r["label"] == label and r["mode"] == "closed" and r["point"] == 8.0]
            rows = [(WORKLOAD_NAMES[w], {r["server"]: r["voluntary per request"] + r["involuntary per request"] for r in at8 if r["workload"] == w})
                    for w in WORKLOADS if any(r["workload"] == w for r in at8)]
            if rows:
                dot_rows(os.path.join(out, f"context-switches-{file_name(label)}.svg"), "Context switches of the server's threads, per request",
                         f"Closed loop, 8 clients, {text}", rows, "context switches a request (log scale)", width=760, label_width=210)
    if values("--strace"):
        write_csv(os.path.join(out, "system-calls.csv"), syscalls(values("--strace")[0]))
    floors = [folder for folder in values("--floor") if present(folder)]
    if floors:
        write_csv(os.path.join(out, "client-floor.csv"), floor(floors))
    for label in values("--soak"):
        soak(out, folders, label)


def setting_charts(out, table, label, text, limit):
    """The charts of one setting: those of its closed loops, its open loop,
    its mix and its capacities. limit is the memory limit of its servers
    in MiB, or None."""
    closed = by(table, label=label, mode="closed")
    for workload in sorted({r["workload"] for r in closed}):
        rows = by(closed, workload=workload)
        name = f"{file_name(label)}-{workload}"
        title = WORKLOAD_NAMES.get(workload, workload)
        title = title[0].upper() + title[1:]
        line_panels(os.path.join(out, f"throughput-{name}.svg"), f"{title}: answers a second against clients",
                    f"Closed loop, {text}; median of the runs", [("", series(rows, "clients", "ok requests/s"))],
                    "clients at once (log scale)", "answers a second")
        line_panels(os.path.join(out, f"latency-{name}.svg"), f"{title}: latency against clients",
                    f"Closed loop, {text}: median (left) and 99th percentile (right)",
                    [("median", series(rows, "clients", "p50 ms")), ("99th percentile", series(rows, "clients", "p99 ms"))],
                    "clients at once (log scale)", "milliseconds (log scale)", y_log=True)
    # processor time per request, by workload, at 8 clients
    eight = [r for r in closed if r["clients"] == 8.0]
    if eight:
        rows = [(WORKLOAD_NAMES[w], {s: by(eight, workload=w, server=s)[0]["server cpu ms/request"] for s in SERVERS if by(eight, workload=w, server=s)})
                for w in WORKLOADS if by(eight, workload=w)]
        dot_rows(os.path.join(out, f"cpu-per-request-{file_name(label)}.svg"), "Processor time of a request, by workload",
                 f"Processor time of every process of the server, divided by the requests; 8 clients, {text}", rows,
                 "milliseconds of processor time (log scale)", width=760, label_width=200)
    opened = by(table, label=label, mode="open", workload="sync")
    if opened:
        line_panels(os.path.join(out, f"open-loop-sync-{file_name(label)}.svg"), "The sync at a fixed rate: latency against the rate",
                    f"Open loop, {text}: median (left) and 99th percentile (right), from the time each request was due",
                    [("median", series(opened, "rate", "p50 ms")), ("99th percentile", series(opened, "rate", "p99 ms"))],
                    "requests a second asked", "milliseconds (log scale)", x_log=0, y_log=True)
    mixed = by(table, label=label, mode="mixed")
    if mixed:
        heavy = WORKLOAD_NAMES.get(mixed[0]["workload"], mixed[0]["workload"])
        line_panels(os.path.join(out, f"mixed-{file_name(label)}.svg"), "Light requests beside heavy pages",
                    f"Balances and transactions at a fixed rate, while N clients ask {heavy}, {text}: median (left) and 99th percentile (right)",
                    [("median", series(mixed, "heavy clients", "p50 ms")), ("99th percentile", series(mixed, "heavy clients", "p99 ms"))],
                    "clients that ask heavy pages", "milliseconds (log scale)", x_log=0, y_log=True)
    heavy = [r for r in closed if r["workload"] in ("heavytxs", "heavyunspent")]
    if heavy:
        panels = [(title, series(by(heavy, workload=w), "clients", "rss max MiB", refused=True)) for w, title in
                  [("heavytxs", "pages of 200,000 transactions"), ("heavyunspent", "pages of 200,000 unspent outputs")]]
        line_panels(os.path.join(out, f"memory-heavy-{file_name(label)}.svg"), "Memory under heavy pages",
                    f"Most resident memory of the server's processes during a run, {text}", panels, "clients at once (log scale)", "MiB",
                    limit=(float(limit), f"limit {float(limit) / 1024:g} GiB") if limit else None)
    found = capacities(table, label)
    if found:
        write_csv(os.path.join(out, f"capacity-{file_name(label)}.csv"), found)
        rows = [(WORKLOAD_NAMES[w], {r["server"]: r["most requests/s"] for r in found if r["workload"] == w})
                for w in WORKLOADS if any(r["workload"] == w for r in found)]
        dot_rows(os.path.join(out, f"capacity-{file_name(label)}.svg"), "The most answers a second, by workload",
                 f"Closed loop, {text}: the best point of the clients asked", rows, "answers a second (log scale)", width=760, label_width=210)


WORKLOADS = ["health", "blocks", "tx1", "tx100", "raw100", "bal1", "bal100", "addrtx", "unspent100", "blocktxs", "heavytxs", "heavyunspent", "sync"]
# What each workload asks, for the labels of the charts
WORKLOAD_NAMES = {"health": "/health", "blocks": "best block, 10 heights", "tx1": "1 full transaction", "tx100": "100 full transactions",
                  "raw100": "100 raw transactions", "bal1": "balances of 1 address", "bal100": "balances of 100 addresses",
                  "addrtx": "history of an address", "unspent100": "unspent of 100 addresses", "blocktxs": "transactions of a block",
                  "heavytxs": "200,000 transactions", "heavyunspent": "200,000 unspent outputs", "sync": "the sync of a wallet"}


def capacities(table, label):
    """The capacity of each server on each workload of a setting: the most
    answers a second of a closed-loop point where it refused under 1 % of
    the requests, with the measures of that point, and the answers a
    second at the most clients asked."""
    out = []
    for w in WORKLOADS:
        for s in dict.fromkeys(r["server"] for r in table):
            rows = by(table, label=label, mode="closed", workload=w, server=s)
            served = [r for r in rows if r["refused %"] < 1]
            if not served:
                continue
            best, last = max(served, key=lambda r: r["ok requests/s"]), max(rows, key=lambda r: r["clients"])
            out.append({"label": label, "workload": w, "server": s, "most requests/s": best["ok requests/s"], "at clients": best["clients"],
                        "server cpu ms/request": best["server cpu ms/request"], "server cores busy": best["server cores busy"],
                        "p50 ms": best["p50 ms"], "p99 ms": best["p99 ms"], "most clients": last["clients"],
                        "requests/s at most clients": last["ok requests/s"], "refused % at most clients": last["refused %"]})
    return out


def switches(runs, logs):
    """The context switches of a request, for each label, workload, point
    and server of the runs that a log of the context switches covers: the
    counts of the server's threads over the measured seconds of each of
    its runs (the median of the runs)."""
    import datetime as dt
    t = lambda text: dt.datetime.strptime(text, "%Y-%m-%d %H:%M:%S")
    log = [row for path in logs for row in csv.DictReader(open(path))]
    found = {}
    for r in runs:
        if not isinstance(r["server cores busy"], float) or r["server cores busy"] <= 0:
            continue
        start = t(r["started"])
        end = start + dt.timedelta(seconds=r["server cpu s"] / r["server cores busy"])
        inside = [row for row in log if start + dt.timedelta(seconds=3) <= t(row["time"]) <= end - dt.timedelta(seconds=1)
                  and row.get(f"{r['server']} voluntary")]
        if len(inside) < 3:
            continue
        a, b = inside[0], inside[-1]
        seconds = (t(b["time"]) - t(a["time"])).total_seconds()
        rate = r["requests/s"] + (r.get("heavy requests/s") if isinstance(r.get("heavy requests/s"), float) else 0)
        per = lambda kind: (int(b[f"{r['server']} {kind}"]) - int(a[f"{r['server']} {kind}"])) / seconds / rate
        found.setdefault((r["label"], r["workload"], r["mode"], point_of(r), r["server"]), []).append((per("voluntary"), per("involuntary")))
    return [{"label": k[0], "workload": k[1], "mode": k[2], "point": k[3], "server": k[4], "runs": len(v),
             "voluntary per request": round(statistics.median(x for x, _ in v), 2), "involuntary per request": round(statistics.median(y for _, y in v), 2)}
            for k, v in sorted(found.items())]


def syscalls(folder):
    """The system calls of the indexer per request, from the runs of
    strace -f -c of strace-trial: the counts of each workload's run less
    those of the start and the stop, over the requests answered. The cost
    of the start and the stop is the smaller count of a start with no
    request and of the run of /health, which makes no call but its read
    and its write: the start with no request read the node's files 24,000
    times once, against 470 in the other starts."""
    def counts(name):
        found = {}
        for line in open(os.path.join(folder, name + ".txt")):
            parts = line.split()
            if len(parts) >= 5 and parts[0][0].isdigit() and parts[-1] != "total":
                found[parts[-1]] = int(parts[3])
        return found
    base, out = counts("baseline"), []
    if os.path.exists(os.path.join(folder, "health.txt")):
        health = counts("health")
        base = {call: min(n, health.get(call, 0)) for call, n in base.items()}
    for name in sorted(n[:-5] for n in os.listdir(folder) if n.endswith(".json")):
        answered = json.load(open(os.path.join(folder, name + ".json")))["answered"]
        for call, n in sorted(counts(name).items(), key=lambda kv: -kv[1]):
            per = (n - base.get(call, 0)) / answered
            if per >= 0.05:
                out.append({"workload": name, "requests": answered, "system call": call, "per request": round(per, 2)})
    return out


def floor(folders):
    """The runs of the client against the trivial server of the tool: the
    answers a second that it drives in a closed loop, and the latency
    that it and the machine add at a fixed rate. The column "floor" names
    each folder by its own name."""
    out = []
    for folder in folders:
        for name in sorted(os.listdir(folder)):
            mode, _, point = name.removesuffix(".json").partition("-")
            if not name.endswith(".json") or mode not in ("closed", "open"):
                continue
            d = json.load(open(os.path.join(folder, name)))
            latency = d["latency ms"]
            out.append({"floor": os.path.basename(os.path.normpath(folder)), "mode": mode, "clients": int(point) if mode == "closed" else "",
                        "rate": int(point) if mode == "open" else "", "requests/s": round(d["requests per second"]),
                        "p50 ms": latency["p50"], "p99 ms": latency["p99"], "p99.9 ms": latency["p99.9"], "max ms": latency["max"],
                        "client threads": d.get("threads", ""), "busiest thread share": round(d["busiest thread cpu s"] / d["client wall s"], 3)})
    return sorted(out, key=lambda r: (r["floor"], r["mode"], r["clients"] or 0, r["rate"] or 0))


def soak(out, folders, label):
    """Memory and latency each second of the runs of a label, such as a
    long run at a fixed rate: the longest run of each server."""
    memory, p99, longest = {}, {}, {}
    for folder in folders:
        for r in csv.DictReader(open(os.path.join(folder, "runs.csv"))):
            if r["label"] != label:
                continue
            rows = list(csv.DictReader(open(os.path.join(folder, "raw", r["id"] + "-memory.csv"))))
            if len(rows) <= longest.get(r["server"], -1):
                continue
            longest[r["server"]] = len(rows)
            memory[r["server"]] = [(float(m["second"]), float(m["rss MiB"])) for m in rows]
            seconds = list(csv.DictReader(open(os.path.join(folder, "raw", r["id"] + "-seconds.csv"))))
            p99[r["server"]] = [(float(m["second"]), float(m["p99 ms"])) for m in seconds if m["part"] == "measure" and float(m["answers"]) > 0]
    line_panels(os.path.join(out, f"soak-memory-{file_name(label)}.svg"), "Memory during a long run at a fixed rate",
                f"Resident memory of the server's processes each second: {label}", [("", memory)], "seconds", "MiB", x_log=0)
    line_panels(os.path.join(out, f"soak-latency-{file_name(label)}.svg"), "Latency during a long run at a fixed rate",
                f"99th percentile of the requests that ended in each second: {label}", [("", p99)], "seconds", "milliseconds (log scale)",
                x_log=0, y_log=True)


if __name__ == "__main__":
    main()
