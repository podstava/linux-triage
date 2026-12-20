# linux-triage
**Before you reboot.**
Symptom-driven decision trees for debugging Linux servers — written for humans **and** AI agents.

Most Linux troubleshooting material is either a wall of commands or a single blog post about one bug.
This repo is neither. For every symptom it gives you:

| Part | What it is | Who it's for |
|---|---|---|
| **Decision tree** | Mermaid flowchart: what to check, in which order, what each result means | Humans |
| **Steps** | Numbered, ID'd steps with exact commands and how to read the output | Humans and agents |
| **`collect`** | Read-only script that gathers exactly the context this symptom needs, sanitized, in one file | Feeding an LLM, a colleague, or a ticket |
| **Red flags** | Commands that look like fixes and make things worse | Everyone, especially agents |

> The goal is not to replace your favourite AI assistant. The goal is to make sure it gets the **right** evidence
> and doesn't talk you into `fsck` on a mounted filesystem.

## How to use

**You are debugging by hand** — find your symptom in the map below, start at the top of its tree.
New to methodical debugging? Read [methodology](docs/methodology.md) first (5 minutes).

**You want an AI agent to help** — point the agent at [`AGENTS.md`](AGENTS.md) and the symptom file.
It contains the rules the agent must follow (read-only by default, stop points, report format).

**You want to hand the problem to someone (or something) else** — run the collector and send the file:

```bash
sudo ./collect/collect.sh disk-full          # writes /tmp/lt-disk-full-<timestamp>.txt
./collect/collect.sh                          # lists available symptoms
```

The collector is read-only, has no dependencies beyond bash + coreutils, skips tools that aren't installed,
and redacts IPs, hostnames, home dirs, emails and obvious secrets by default.

## Map

Not sure where to start? → [methodology: the 60-second sweep](docs/methodology.md#3-the-60-second-sweep)

### Core — Disk & filesystem

| Symptom | You see | Guide | Collector |
|---|---|---|---|
| Disk full | `No space left on device`, writes fail, `df` at 100% (or not!) | [disk-full](core/disk/disk-full.md) | `disk-full` |
| Read-only / I/O errors | `Read-only file system`, `Input/output error`, FS errors in `dmesg` | [disk-readonly](core/disk/disk-readonly.md) | `disk-readonly` |
| Slow disk | High load with idle CPU, processes stuck in `D` state, high iowait | [disk-slow](core/disk/disk-slow.md) | `disk-slow` |

### Core — Memory

| Symptom | You see | Guide | Collector |
|---|---|---|---|
| OOM kill | Process vanished, exit code 137, `Killed`, `Out of memory` in kernel log | [mem-oom](core/memory/mem-oom.md) | `mem-oom` |
| Memory keeps growing | Used memory climbs for hours/days, ends in OOM or restart | [mem-leak](core/memory/mem-leak.md) | `mem-leak` |
| Swap thrashing | Box is unusably slow, constant swap in/out, load through the roof | [mem-swap](core/memory/mem-swap.md) | `mem-swap` |

### Core — CPU

| Symptom | You see | Guide | Collector |
|---|---|---|---|
| High CPU / high load | Load above `nproc`, CPUs at 100%, high steal or softirq, a container slow while the host is idle | [cpu-high](core/cpu/cpu-high.md) | `cpu-high` |

### Modules (planned)

- **nginx** — connection limits, 502/504, upstream & network-level exhaustion
- **postgresql** — connection exhaustion, locks, WAL eating the disk

Modules link back into Core: an nginx 504 often ends in a Postgres lock, which often ends in a full disk.

### Reference

- [Red flags](docs/red-flags.md) — all "fixes" that hurt, in one place
- [Methodology](docs/methodology.md) — the common core behind every tree

## Principles

1. **Diagnosis is read-only.** Every step is marked `[read-only]` or `[changes state]`. Collectors never change anything.
2. **Evidence before fixes.** Restarting a process destroys the evidence of why it broke. Collect first.
3. **Distro-agnostic.** Debian/Ubuntu, RHEL/Fedora and Arch families. Differences go in tables, not prose.
4. **Degrade gracefully.** Missing tool → skip the step and say so, never fail.
5. **No autofix.** The guide tells you what's wrong and what the options are. A human decides.

## Non-goals

Not a Linux course, not monitoring/alerting, not an auto-remediation tool, no Kubernetes (for now).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and the [symptom template](templates/symptom.md).

## License

TBD.
