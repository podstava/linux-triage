# Contributing

## Adding a symptom

1. Copy [templates/symptom.md](templates/symptom.md) to `core/<area>/<id>.md` (or `modules/<service>/<id>.md`).
2. Pick a unique two-letter step prefix and list it in the table below.
3. Write the collector: `collect/symptoms/<id>.sh`. Section titles must reference step IDs: `section "[XX-2] ..."`.
4. Add the symptom to the map in [README.md](README.md) and to the mapping table in [docs/methodology.md](docs/methodology.md).
5. Add its red flags to [docs/red-flags.md](docs/red-flags.md).

## Rules

- **Every command must be tested** on at least one distro family, and say so in the PR (`tested: Ubuntu 24.04, Rocky 9`).
- **Mark every step** `[read-only]`, `[changes state]` or `[STOP]`. When in doubt, it changes state.
- **Collectors are read-only. No exceptions.** No writes outside the report file, no mounts, no sysctl, no package installs.
- Collectors must not fail on a missing tool. Use `have` / `run` from `collect/lib/common.sh`.
- Prefer stable interfaces (`/proc`, `/sys`, coreutils, util-linux) over tools that may not be installed.
- Explain **how to read the output**. A command without interpretation is just a cheatsheet line.
- Keep trees small. If a tree grows past ~15 nodes, split the symptom.

## Step prefixes in use

| Prefix | Symptom |
|---|---|
| DF | disk-full |
| DR | disk-readonly |
| DS | disk-slow |
| MO | mem-oom |
| ML | mem-leak |
| MS | mem-swap |
| CP | cpu-high |
