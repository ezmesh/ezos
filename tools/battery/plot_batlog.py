#!/usr/bin/env python3
"""Plot and compare ezOS battery logs (services.battery_log, /sd/batlog/*.csv).

Usage:
    python tools/battery/plot_batlog.py A.csv B.csv -o compare.png
    python tools/battery/plot_batlog.py --pull /dev/ttyACM0 -d logs/   # copy all logs off a device

Every file becomes one run. Its legend name is the header label (or the
file name) plus the build sha. The chart shows battery % (solid, left axis)
and voltage (dashed, right axis) against hours since the run's first row.
Each run starts at t=0 = the first sample after the device was last on
USB (column usb, or charging when the log has no usb values), so time spent
plugged in before the test is left out of the chart and the table. Use
--include-usb to show whole logs. The table lists, per run: hours logged, hours until the logged % first hit
0 (blank when it never did), the drain rate in %/h and mV/h over the
unplugged part of the run, and the last row (the device's shutdown when
the battery ran out).
"""
import argparse
import os
import sys


def parse(path):
    info, rows = {}, []
    with open(path, encoding="ascii", errors="replace") as f:
        for line in f:
            line = line.strip()
            if line.startswith("#"):
                k, sep, v = line[1:].strip().partition("=")
                if sep:
                    info[k.strip()] = v.strip()
                continue
            if not line or not line[0].isdigit():
                continue
            parts = line.split(",")

            def num(i):
                try:
                    return float(parts[i])
                except (IndexError, ValueError):
                    return None

            up = num(1)
            if up is None:
                continue
            rows.append({"unix": num(0), "up": up, "pct": num(2), "mv": num(3),
                         "charging": num(4), "stage": num(5), "mhz": num(6),
                         "usb": num(7)})
    return info, rows


def unplug_index(rows):
    """Index of the first row after the last on-power row (Python twin of
    services.battery_log.unplug_index); None while still on power."""
    key = "usb" if any(r["usb"] is not None for r in rows) else "charging"
    last = -1
    for i, r in enumerate(rows):
        if r[key] == 1:
            last = i
    if rows and last == len(rows) - 1:
        return None
    return last + 1


def rate(rows, key):
    """Drain per hour between the first and last non-charging rows."""
    pts = [r for r in rows if r[key] is not None and not r["charging"]]
    if len(pts) < 2:
        return None
    h = (pts[-1]["up"] - pts[0]["up"]) / 3600.0
    return (pts[0][key] - pts[-1][key]) / h if h > 0 else None


def summarize(name, rows):
    t0 = rows[0]["up"]
    hours = (rows[-1]["up"] - t0) / 3600.0
    to_zero = next(((r["up"] - t0) / 3600.0 for r in rows
                    if r["pct"] is not None and r["pct"] <= 0), None)
    return {"run": name, "hours": hours, "to_zero": to_zero,
            "pct_h": rate(rows, "pct"), "mv_h": rate(rows, "mv"),
            "first": rows[0], "last": rows[-1]}


def fmt(v, spec):
    return "-" if v is None else format(v, spec)


def pull(port, dest):
    """Copy every /sd/batlog/*.csv off a device with the remote tool."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "remote"))
    from ez_remote import EzRemote  # noqa: E402
    os.makedirs(dest, exist_ok=True)
    r = EzRemote(port)
    names = r.lua_exec(
        "local t={} for _,e in ipairs(require('services.battery_log').list()) do "
        "t[#t+1]=e.name end return t") or []
    out = []
    for n in names:
        # READ_FILE only reaches LittleFS, so read the SD file through Lua
        # (ez.storage.read_bytes) in chunks that fit one LUA_EXEC reply.
        data, chunk = b"", 4096
        while True:
            part = r.lua_exec("return ez.storage.read_bytes(%r, %d, %d) or ''"
                              % ("/sd/batlog/" + n, len(data), chunk)) or ""
            data += part.encode("ascii", "replace")
            if len(part) < chunk:
                break
        p = os.path.join(dest, n)
        with open(p, "wb") as f:
            f.write(data)
        out.append(p)
        print("pulled", p)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv", nargs="*", help="battery log CSV files")
    ap.add_argument("-o", "--out", default="batlog.png", help="output PNG (default batlog.png)")
    ap.add_argument("--pull", metavar="PORT", help="first copy all logs from a device on PORT")
    ap.add_argument("-d", "--dir", default="batlog", help="destination for --pull (default ./batlog)")
    ap.add_argument("--include-usb", action="store_true",
                    help="keep the part of each log before the last unplug")
    ap.add_argument("--no-plot", action="store_true", help="print the table only")
    args = ap.parse_args()

    files = list(args.csv)
    if args.pull:
        files += pull(args.pull, args.dir)
    if not files:
        ap.error("no CSV files given")

    runs = []
    for path in files:
        info, rows = parse(path)
        if not rows:
            print(f"{path}: no rows, skipped", file=sys.stderr)
            continue
        if not args.include_usb:
            i = unplug_index(rows)
            if i is None:
                print(f"{path}: still on USB at the last row, skipped "
                      "(use --include-usb)", file=sys.stderr)
                continue
            rows = rows[i:]
            if not rows:
                continue
        label = info.get("label") or os.path.splitext(os.path.basename(path))[0]
        name = f"{label} ({info.get('sha', '?')[:7]})"
        runs.append((name, info, rows))

    print(f"{'run':40} {'hours':>7} {'to 0%':>7} {'%/h':>7} {'mV/h':>7}  last row")
    for name, info, rows in runs:
        s = summarize(name, rows)
        last = s["last"]
        print(f"{name[:40]:40} {s['hours']:7.2f} {fmt(s['to_zero'], '7.2f'):>7} "
              f"{fmt(s['pct_h'], '7.2f'):>7} {fmt(s['mv_h'], '7.1f'):>7}  "
              f"{fmt(last['pct'], '.0f')}% {fmt(last['mv'], '.0f')} mV")

    if args.no_plot or not runs:
        return
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    fig, ax = plt.subplots(figsize=(10, 5.5))
    ax2 = ax.twinx()
    colors = plt.rcParams["axes.prop_cycle"].by_key()["color"]
    for i, (name, info, rows) in enumerate(runs):
        c = colors[i % len(colors)]
        t0 = rows[0]["up"]
        hp = [((r["up"] - t0) / 3600.0, r["pct"]) for r in rows if r["pct"] is not None]
        hv = [((r["up"] - t0) / 3600.0, r["mv"]) for r in rows if r["mv"] is not None]
        if hp:
            ax.plot(*zip(*hp), color=c, lw=1.8, label=f"{name} %")
        if hv:
            ax2.plot(*zip(*hv), color=c, lw=1, ls="--", alpha=0.7, label=f"{name} mV")
    ax.set_xlabel("hours since start")
    ax.set_ylabel("battery %  (solid)")
    ax2.set_ylabel("battery mV  (dashed)")
    ax.set_ylim(0, 105)
    ax.grid(alpha=0.3)
    h1, l1 = ax.get_legend_handles_labels()
    h2, l2 = ax2.get_legend_handles_labels()
    ax.legend(h1 + h2, l1 + l2, loc="lower left", fontsize=8)
    ax.set_title("ezOS battery runs")
    fig.tight_layout()
    fig.savefig(args.out, dpi=120)
    print("wrote", args.out)


if __name__ == "__main__":
    main()
