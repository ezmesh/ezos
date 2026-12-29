---
name: size-report
description: Generate the flash usage report (partition usage, what each part of the firmware image costs in KB and %, static RAM, delta against the previous report) and put the summary in the PR body. Use whenever a PR is opened or updated that can change flash or RAM use -- C++ under src/, Lua under lua/ (embedded), docs under lua/docs/, fonts, generated tables, sdkconfig.defaults, platformio.ini, partitions -- and when the user asks about flash/RAM/partition usage or "how full is the firmware".
---

# Goal

Every PR that can change the firmware size carries a short size line in
its body, so a reviewer sees what the change cost. The report itself is
**not committed**: `docs/size/` is git-ignored. CI computes it on every PR
(job summary of "Firmware (t-deck-plus)") against the baseline that
`test-artifacts.yml` uploads to the `rolling-test` release.

# When to skip

Skip when the diff touches none of: `src/`, `lua/`, `tools/contours/`,
`scripts/`, `sdkconfig.defaults`, `platformio.ini`, `partitions_16MB.csv`,
`CMakeLists.txt`. Say so in one line instead.

# Steps

1. Build the branch: `pio run -e t-deck-plus` (needs `tools/bin/luac32`;
   copy it from another worktree or build it as the embedder's error says).
2. Fetch the baseline for `test`, then generate the report:

   ```
   gh release download rolling-test -p flash-usage.md -O /tmp/size_base.md --clobber
   python tools/size/size_report.py --env t-deck-plus --baseline /tmp/size_base.md
   ```

   Without a baseline the delta column is left out.
3. Read the report. Call out anything that moved by more than ~10 KB, an
   app slot above 90 %, or a new category, and say which change caused it.
4. Do not commit the report (it is git-ignored; committing it made
   every merge into `test` conflict with every open PR).
5. Add to the PR body a `## Size` section: image KB and % of the app
   slot, free KB, and the rows whose delta is not 0.

# Notes

- Numbers are static (partition table, `firmware.bin`, `firmware.map`).
  Runtime heap and LittleFS usage need a device: Settings > Storage or
  `ez.system.get_memory_info()` over `tools/remote`.
- Categories are path rules in `CATEGORIES` in `tools/size/size_report.py`.
  If a big chunk lands in "ESP-IDF and other libraries" or the wrong row,
  add a rule there in the same PR.
- The linker merges identical strings into the first object that uses
  them, so one object can look bigger than its own code (the old
  "181 KB mic.cpp" was the merged string section).

## CI counterparts

- `pr-build.yml` (Firmware (t-deck-plus) job, step "Firmware size report")
  runs the same script against `flash-usage.md` on the `rolling-test`
  release, writes it to the job
  summary, fails when the image fills more than 90% of the app slot
  (`--max-slot-pct 90`) and warns on growth over 50 KB (`--warn-delta-kb 50`).
- `test-artifacts.yml` regenerates `flash-usage.md` (the PR baseline) on
  every push to `test` and uploads it to the `rolling-test` release; it
  does not push to the branch. It also appends one row per test build
  (`--history`) to `size-history.csv` on the same release: date, sha, image,
  slot, slot %, free and bytes per category. Download it with
  `gh release download rolling-test -p size-history.csv`.
