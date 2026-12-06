# The tables and the charts of a load benchmark against haskoin-store:
# every run and summary tables as CSV, and charts as SVG, from the
# results of store_load.py (runs.csv) and store_timing.py (summary.csv),
# for a report that is kept outside the repository.
#
#   python3 -I bench/check/load_report.py OUT --runs DIR...
#       [--timing LABEL=DIR...] [--soak DIR] [--ctx LOG...] [--strace DIR]
#       [--floor DIR] [--servers NAME=TEXT...]
#
# OUT receives the CSV tables and the SVG charts. --runs names the folders
# of store_load.py run (their runs.csv are read together, told apart by
# their labels). --servers names the servers of the runs, in the order of
# the legends, each with the text of its legend: by default
# indexer=haskoin-indexer store=haskoin-store; the runs of a server that
# it leaves out are not drawn. --timing names the folders of store_timing.py, each with
# the label of its setting, such as small=DIR. --soak names the folder of
# the runs whose memory each second is drawn (the longest run of each
# server with the label "soak"). --ctx names the logs of the context
# switches of the servers, each second (CSV: time, then for each server
# NAME its "NAME voluntary" and "NAME involuntary" counts), from which
# each run gets its switches per request. --strace names a folder of
# counts of strace -f -c of the indexer: NAME.txt and the tool's
# NAME.json for each workload, and baseline.txt for a start with no
# request. --floor names a folder of results of store_load run against
# store_load serve (closed-N.json, open-RATE.json): the limits of the
# client itself, which a server must stay below for its measures to hold.
#
# Why this script: no plotting library is installed on the machines of
# the measures; the charts are plain SVG, which GitHub shows, with the
# colours of the light and the dark theme (prefers-color-scheme). Each
# server takes the slot of the palette of its place in --servers: by
# default the indexer is blue and haskoin-store orange in every chart.
import csv, json, math, os, statistics, sys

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
# The text of each server in the legends, in their order
NAMES = dict(spec.split("=", 1) for spec in values("--servers")) or {"indexer": "haskoin-indexer", "store": "haskoin-store"}
SERVERS = list(NAMES)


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


def read_runs():
    rows = []
    for folder in values("--runs"):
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


def timing_table(label, folder):
    """The cases of a folder of store_timing.py, with the columns of each
    server of --servers that it timed."""
    rows = list(csv.DictReader(open(os.path.join(folder, "summary.csv"))))
    timed = [s for s in SERVERS if rows and f"{s} median ms" in rows[0]]
    each = lambda r, key: {f"{s} {key}": r.get(f"{s} {key}", "") for s in timed}
    return [{"setting": label, "route": r["route"], "input": r["input"]} | each(r, "median ms") | each(r, "p95 ms")
            | {k: v for k, v in r.items() if k.startswith("ratio store/") and k.split("/", 1)[1] in timed}
            | each(r, "bytes") | {"same bytes": r["same bytes"]} | each(r, "cpu ms/request") for r in rows]


def case_label(row, busy):
    """The label of a case of store_timing.py, with the busy addresses
    named by their rank: "busiest" and "second busiest"."""
    route, what = row["route"].split(" ", 1)[1], row["input"]
    if "…" in what and "): " in what:
        address, rest = what.split(" (", 1)[0], what.split("): ", 1)[1]
        if address not in busy:
            busy.append(address)
        what = f"{['busiest', 'second busiest'][busy.index(address)]} address, {rest}"
    return f"{route}: {what}"


def main():
    out = ARGS[0] if ARGS and not ARGS[0].startswith("--") else sys.exit("usage: load_report.py OUT --runs DIR... [--timing LABEL=DIR...]")
    os.makedirs(out, exist_ok=True)
    timing = {}
    for spec in values("--timing"):
        label, folder = spec.split("=", 1)
        timing[label] = timing_table(label, folder)
        write_csv(os.path.join(out, f"one-at-a-time-{label}.csv"), timing[label])
    if "small" in timing:
        busy = []
        rows = [(case_label(r, busy), {s: float(r[f"{s} median ms"]) for s in SERVERS if r.get(f"{s} median ms")})
                for r in timing["small"] if r["route"] != "POST /transactions" or "new" not in r["input"]]
        dot_rows(os.path.join(out, "one-at-a-time.svg"), "Every route, one request at a time",
                 "Median time of a request, testnet4, each server on 4 cores and 8 GB, warm caches", rows, "milliseconds (log scale)",
                 width=980, label_width=550)
    runs = read_runs()
    if not runs:
        return
    # every run with all its measures, which the summary takes medians of
    write_csv(os.path.join(out, "runs.csv"), sorted(runs, key=lambda r: r["started"]))
    table = summary(runs)
    write_csv(os.path.join(out, "load-summary.csv"), table)
    closed = [r for r in table if r["mode"] == "closed" and r["label"] in ("small", "large", "small gzip")]
    settings = {"small": "4 cores and 8 GB each", "large": "8 cores and 16 GB each", "small gzip": "4 cores and 8 GB each, gzip asked"}
    for label in sorted({r["label"] for r in closed}):
        for workload in sorted({r["workload"] for r in by(closed, label=label)}):
            rows = by(closed, label=label, workload=workload)
            name = f"{label.replace(' ', '-')}-{workload}"
            title = WORKLOAD_NAMES.get(workload, workload)
            title = title[0].upper() + title[1:]
            line_panels(os.path.join(out, f"throughput-{name}.svg"), f"{title}: answers a second against clients",
                        f"Closed loop, testnet4, {settings[label]}; median of the runs", [("", series(rows, "clients", "ok requests/s"))],
                        "clients at once (log scale)", "answers a second")
            line_panels(os.path.join(out, f"latency-{name}.svg"), f"{title}: latency against clients",
                        f"Closed loop, testnet4, {settings[label]}: median (left) and 99th percentile (right)",
                        [("median", series(rows, "clients", "p50 ms")), ("99th percentile", series(rows, "clients", "p99 ms"))],
                        "clients at once (log scale)", "milliseconds (log scale)", y_log=True)
    # the headline: sync in both settings, side by side
    sync = [(settings[label].split(" each")[0], series(by(closed, label=label, workload="sync"), "clients", "ok requests/s"))
            for label in ("small", "large") if by(closed, label=label, workload="sync")]
    if sync:
        line_panels(os.path.join(out, "throughput-sync.svg"), "The sync of a wallet: answers a second against clients",
                    "Closed loop, testnet4, the requests of 250 full syncs of hw; median of the runs", sync,
                    "clients at once (log scale)", "answers a second")
    # processor time per request, by workload, at 8 clients
    eight = [r for r in by(closed, label="small") if r["clients"] == 8.0]
    if eight:
        rows = [(WORKLOAD_NAMES[w], {s: by(eight, workload=w, server=s)[0]["server cpu ms/request"] for s in SERVERS if by(eight, workload=w, server=s)})
                for w in WORKLOADS if by(eight, workload=w)]
        dot_rows(os.path.join(out, "cpu-per-request.svg"), "Processor time of a request, by workload",
                 "Processor time of every process of the server, divided by the requests; 8 clients, 4 cores", rows,
                 "milliseconds of processor time (log scale)", width=760, label_width=200)
    opened = by(table, label="small", mode="open", workload="sync")
    if opened:
        line_panels(os.path.join(out, "open-loop-sync.svg"), "The sync at a fixed rate: latency against the rate",
                    "Open loop, testnet4, 4 cores and 8 GB each: median (left) and 99th percentile (right), from the time each request was due",
                    [("median", series(opened, "rate", "p50 ms")), ("99th percentile", series(opened, "rate", "p99 ms"))],
                    "requests a second asked", "milliseconds (log scale)", x_log=0, y_log=True)
    mixed = by(table, label="small", mode="mixed")
    if mixed:
        line_panels(os.path.join(out, "mixed.svg"), "Light requests beside heavy pages",
                    "Balances and transactions at a fixed rate, while N clients ask pages of 200,000 transactions: median (left) and 99th percentile (right)",
                    [("median", series(mixed, "heavy clients", "p50 ms")), ("99th percentile", series(mixed, "heavy clients", "p99 ms"))],
                    "clients that ask heavy pages", "milliseconds (log scale)", x_log=0, y_log=True)
    # the series of 1 to 16 clients only: the overload ran on servers
    # started again, whose memory had another history
    heavy = [r for r in table if r["label"] == "small" and r["mode"] == "closed" and r["workload"] in ("heavytxs", "heavyunspent")]
    if heavy:
        panels = [(title, series(by(heavy, workload=w), "clients", "rss max MiB", refused=True)) for w, title in
                  [("heavytxs", "pages of 200,000 transactions"), ("heavyunspent", "pages of 200,000 unspent outputs")]]
        line_panels(os.path.join(out, "memory-heavy.svg"), "Memory under heavy pages",
                    "Most resident memory of the server's processes during a run, 4 cores and a limit of 8 GiB", panels,
                    "clients at once (log scale)", "MiB", limit=(8192, "limit 8 GiB"))
    for label in ("small", "large"):
        found = capacities(table, label)
        if found:
            write_csv(os.path.join(out, f"capacity-{label}.csv"), found)
            rows = [(WORKLOAD_NAMES[w], {r["server"]: r["most requests/s"] for r in found if r["workload"] == w})
                    for w in WORKLOADS if any(r["workload"] == w for r in found)]
            dot_rows(os.path.join(out, f"capacity-{label}.svg"), "The most answers a second, by workload",
                     f"Closed loop, testnet4, {settings[label]}: the best point of 1 to 128 clients", rows,
                     "answers a second (log scale)", width=760, label_width=210)
    if values("--ctx"):
        found = switches(table, values("--ctx"))
        write_csv(os.path.join(out, "context-switches.csv"), found)
        # 8 clients: past the knee of the indexer, and below the refusals
        # of haskoin-store, whose 429 answers cost almost nothing; the
        # sync of a wallet was logged with gzip only
        at8 = [r for r in found if r["label"] in ("small", "small gzip") and r["mode"] == "closed" and r["point"] == 8.0]
        rows = [(WORKLOAD_NAMES[w] + (" (gzip)" if label == "small gzip" else ""),
                 {r["server"]: r["voluntary per request"] + r["involuntary per request"] for r in at8 if (r["workload"], r["label"]) == (w, label)})
                for w in WORKLOADS for label in ("small", "small gzip") if any((r["workload"], r["label"]) == (w, label) for r in at8)]
        if rows:
            dot_rows(os.path.join(out, "context-switches.svg"), "Context switches of the server's threads, per request",
                     "Closed loop, 8 clients, testnet4, 4 cores and 8 GB each", rows, "context switches a request (log scale)",
                     width=760, label_width=210)
    if values("--strace"):
        write_csv(os.path.join(out, "system-calls.csv"), syscalls(values("--strace")[0]))
    if values("--floor"):
        write_csv(os.path.join(out, "client-floor.csv"), floor(values("--floor")[0]))
    soak(out)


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
        for s in SERVERS:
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


def switches(table, logs):
    """The context switches of a request, for each line of the table that
    a log of ctxlog.py covers: the counts of the server's threads over
    the measured seconds of each of its runs (the median of the runs)."""
    import datetime as dt
    t = lambda text: dt.datetime.strptime(text, "%Y-%m-%d %H:%M:%S")
    log = [row for path in logs for row in csv.DictReader(open(path))]
    found = {}
    for r in read_runs():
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


def floor(folder):
    """The runs of the client against the trivial server of the tool: the
    answers a second that it drives in a closed loop, and the latency
    that it and the machine add at a fixed rate."""
    out = []
    for name in sorted(os.listdir(folder)):
        mode, _, point = name.removesuffix(".json").partition("-")
        if not name.endswith(".json") or mode not in ("closed", "open"):
            continue
        d = json.load(open(os.path.join(folder, name)))
        latency = d["latency ms"]
        out.append({"mode": mode, "clients": int(point) if mode == "closed" else "", "rate": int(point) if mode == "open" else "",
                    "requests/s": round(d["requests per second"]),
                    "p50 ms": latency["p50"], "p99 ms": latency["p99"], "p99.9 ms": latency["p99.9"], "max ms": latency["max"],
                    "client threads": d.get("threads", ""), "busiest thread share": round(d["busiest thread cpu s"] / d["client wall s"], 3)})
    return sorted(out, key=lambda r: (r["mode"], r["clients"] or 0, r["rate"] or 0))


def soak(out):
    """Memory and latency each second of the soak runs."""
    folder = (values("--soak") or [None])[0]
    if not folder:
        return
    runs = [r for r in csv.DictReader(open(os.path.join(folder, "runs.csv"))) if r["label"] == "soak"]
    memory, p99 = {}, {}
    for r in runs:
        rows = list(csv.DictReader(open(os.path.join(folder, "raw", r["id"] + "-memory.csv"))))
        memory[r["server"]] = [(float(m["second"]), float(m["rss MiB"])) for m in rows]
        seconds = list(csv.DictReader(open(os.path.join(folder, "raw", r["id"] + "-seconds.csv"))))
        p99[r["server"]] = [(float(m["second"]), float(m["p99 ms"])) for m in seconds if m["part"] == "measure" and float(m["answers"]) > 0]
    line_panels(os.path.join(out, "soak-memory.svg"), "Memory during 5 minutes of sync at 70 % of capacity",
                "Resident memory of the server's processes each second, 4 cores and 8 GB", [("", memory)], "seconds", "MiB", x_log=0)
    line_panels(os.path.join(out, "soak-latency.svg"), "Latency during 5 minutes of sync at 70 % of capacity",
                "99th percentile of the requests that ended in each second, 4 cores and 8 GB", [("", p99)], "seconds", "milliseconds (log scale)",
                x_log=0, y_log=True)


if __name__ == "__main__":
    main()
