#!/usr/bin/env python3
"""Line coverage of the firmware sources built into the host binding tests.

Reads the gcov counters left by `make coverage` (build/cov), prints one row
per firmware source file and compares the result with
coverage-baseline.json:

  * a file may not fall more than `tolerance_pp` percentage points below
    its `baseline`,
  * a file may not fall below its `floor`,
  * the total may not fall below the baseline total,
  * every measured file must be listed in the baseline and the other way
    round, so a new binding file gets a floor when it is added.

Usage (normally through the Makefile):

  coverage.py --objdir build/cov/src --root ../../.. --check
  coverage.py --objdir build/cov/src --root ../../.. --update
  coverage.py ... --markdown summary.md --json coverage.json

--update raises baselines (and the total) to the measured values and never
lowers one; a new file gets a floor 10 points under its coverage, rounded
down to a multiple of 5. Lower a baseline or a floor by editing the JSON
by hand, and say why in the commit.

Only the Python standard library and gcov (GCC 9 or newer, for
--json-format) are needed.
"""
import argparse
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
BASELINE = os.path.join(HERE, "coverage-baseline.json")


def measure(gcov, objdir, root):
    """Returns {repo-relative source path: (covered, total)} for src/**.cpp."""
    root = os.path.realpath(root)
    notes = []
    for folder, _, names in os.walk(objdir):
        notes += [os.path.join(folder, n) for n in names if n.endswith(".gcno")]
    if not notes:
        sys.exit(f"coverage.py: no .gcno files under {objdir}; run `make coverage` first")
    # line number -> hit, per file. A line counts once even if gcov lists it
    # for several functions or translation units.
    lines = {}
    for note in sorted(notes):
        out = subprocess.run(gcov.split() + ["--json-format", "--stdout", note],
                             check=True, capture_output=True, text=True).stdout
        for doc in out.splitlines():
            if not doc.strip():
                continue
            report = json.loads(doc)
            cwd = report.get("current_working_directory", ".")
            for entry in report["files"]:
                path = os.path.realpath(os.path.join(cwd, entry["file"]))
                rel = os.path.relpath(path, root)
                if not rel.startswith("src" + os.sep) or not rel.endswith(".cpp"):
                    continue
                hits = lines.setdefault(rel.replace(os.sep, "/"), {})
                for line in entry["lines"]:
                    n = line["line_number"]
                    hits[n] = hits.get(n, False) or line["count"] > 0
    return {f: (sum(h.values()), len(h)) for f, h in sorted(lines.items())}


def pct(covered, total):
    # Rounded down to one decimal, so 99.96 % never shows as 100.0.
    return int(1000 * covered / total) / 10 if total else 100.0


def check(measured, total_pct, base):
    tol = base.get("tolerance_pp", 1.0)
    problems = []
    files = base.get("files", {})
    for name, (cov, tot) in measured.items():
        if name not in files:
            problems.append(f"{name}: not in coverage-baseline.json; run `make coverage-update` "
                            "and commit the file")
            continue
        p, entry = pct(cov, tot), files[name]
        if p < entry["baseline"] - tol:
            problems.append(f"{name}: {p}% is more than {tol} points below its baseline "
                            f"{entry['baseline']}%")
        if p < entry["floor"]:
            problems.append(f"{name}: {p}% is below its floor {entry['floor']}%")
    for name in files:
        if name not in measured:
            problems.append(f"{name}: listed in coverage-baseline.json but not built by the "
                            "harness; remove the entry if the file is gone")
    if total_pct < base.get("total", 0):
        problems.append(f"total: {total_pct}% is below the baseline total {base['total']}%")
    return problems


def table(measured, total, base):
    files = base.get("files", {})
    rows = ["| File | Lines | Covered | Coverage | Baseline | Floor |",
            "|------|------:|--------:|---------:|---------:|------:|"]
    for name, (cov, tot) in measured.items():
        entry = files.get(name, {})
        rows.append(f"| `{name}` | {tot} | {cov} | {pct(cov, tot)}% | "
                    f"{entry.get('baseline', '-')}% | {entry.get('floor', '-')}% |")
    rows.append(f"| **Total** | {total[1]} | {total[0]} | **{pct(*total)}%** | "
                f"{base.get('total', '-')}% | |")
    return "\n".join(rows)


def update(measured, total_pct, base):
    files = base.setdefault("files", {})
    for name, (cov, tot) in measured.items():
        p = pct(cov, tot)
        if name in files:
            files[name]["baseline"] = max(files[name]["baseline"], p)
        else:
            files[name] = {"baseline": p, "floor": max(0, int((p - 10) // 5) * 5)}
    for name in [n for n in files if n not in measured]:
        del files[name]
    base["files"] = dict(sorted(files.items()))
    base["total"] = max(base.get("total", 0), total_pct)
    with open(BASELINE, "w") as f:
        json.dump(base, f, indent=2)
        f.write("\n")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--gcov", default="gcov", help="gcov command matching the compiler")
    ap.add_argument("--objdir", required=True, help="folder with the .gcno/.gcda files")
    ap.add_argument("--root", required=True, help="repository root")
    ap.add_argument("--check", action="store_true", help="fail when the gate is not met")
    ap.add_argument("--update", action="store_true", help="raise the baseline file")
    ap.add_argument("--markdown", help="also write the table to this file")
    ap.add_argument("--json", help="also write the measured numbers to this file")
    args = ap.parse_args()

    measured = measure(args.gcov, args.objdir, args.root)
    total = (sum(c for c, _ in measured.values()), sum(t for _, t in measured.values()))
    total_pct = pct(*total)
    base = {}
    if os.path.exists(BASELINE):
        with open(BASELINE) as f:
            base = json.load(f)

    if args.update:
        update(measured, total_pct, base)
        print(f"coverage.py: wrote {os.path.relpath(BASELINE)}")

    text = table(measured, total, base)
    print(text)
    problems = check(measured, total_pct, base) if args.check else []
    if args.markdown:
        with open(args.markdown, "w") as f:
            f.write("### Binding test coverage\n\n" + text + "\n")
            if problems:
                f.write("\n**Coverage gate failed**\n\n" + "\n".join(f"- {p}" for p in problems) + "\n")
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"total": total_pct,
                       "files": {n: pct(c, t) for n, (c, t) in measured.items()}}, f, indent=2)
            f.write("\n")
    if problems:
        print("\ncoverage gate failed:", file=sys.stderr)
        for p in problems:
            print(f"  {p}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
