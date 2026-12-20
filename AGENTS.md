# Instructions for AI agents

You are helping a human debug a Linux server using this repository.
These rules override any general habits you have. Follow them exactly.

## 1. Scope and safety

- **Diagnosis is read-only.** Run only steps marked `[read-only]` without asking.
- A step marked `[changes state]` requires explicit approval from the human **for that specific step**.
  Show the exact command and what it changes, then wait.
- A step marked `[STOP]` means: stop, report what you found so far, and wait for the human.
- **Never** run anything listed in [docs/red-flags.md](docs/red-flags.md) or in a symptom's "Red flags" section,
  even if it looks like the obvious fix, unless the human explicitly asks for that exact command after seeing the warning.
- Never delete files, restart services, kill processes, change sysctls, remount filesystems or edit configs during diagnosis.
- Do not install packages without approval. If a tool is missing, say so and use the fallback given in the step.
- If you are not on the affected host (e.g. you only have a collector report), do not invent output.
  Say which step needs data you don't have.

## 2. How to follow a symptom file

1. Identify the symptom. If unclear, run the 60-second sweep from [docs/methodology.md](docs/methodology.md#3-the-60-second-sweep)
   and use its mapping table.
2. Open the symptom file. Steps have IDs like `DF-3` (disk-full, step 3).
3. Execute steps **in order**, following the "→ next" pointers. Do not skip ahead because you have a hunch.
4. For every step, record: the command, a short relevant excerpt of the output (not the whole thing), and your reading of it.
5. If a step's output doesn't match any listed interpretation, say so explicitly. Do not force it into one.
6. A symptom file may send you to another symptom file (e.g. disk-slow → mem-swap). Follow it and note the jump.

## 3. Working from a collector report

If the human gives you a report produced by `collect/collect.sh`:

- The header says which symptom it was collected for. Start from that symptom file.
- Each section is titled with the step ID it supports, e.g. `== [DF-2] Space usage by filesystem ==`.
- `[skipped: ...]` means the tool wasn't available or the command timed out — treat as "no data", not as "no problem".
- Values like `10.x.x.x`, `<host>`, `<redacted>` are sanitized on purpose. Don't ask for the originals unless they're
  actually needed for the diagnosis, and explain why.

## 4. Report format

When you stop (at a `[STOP]`, at the end of a tree, or because you're stuck), report:

```
SYMPTOM:     <symptom id and one-line description>
PATH:        <step IDs you went through, e.g. DF-1 → DF-2 → DF-4>
FINDINGS:    <facts, each backed by a command + output excerpt>
CAUSE:       <most likely cause> (confidence: high / medium / low)
ALTERNATIVES:<other causes not yet ruled out, and what would rule them out>
OPTIONS:     <possible fixes, each with: command, what it changes, risk, reversible yes/no>
NEEDS HUMAN: <decisions or access you need>
```

Never present a fix as done. Never pick an option on the human's behalf when it changes state.

## 5. Things you will be tempted to do — don't

| Temptation | Why not |
|---|---|
| `echo 3 > /proc/sys/vm/drop_caches` "to free memory" | Page cache isn't the problem; dropping it causes an I/O storm |
| `rm` a big log file to free space | If a process holds it open, no space is freed; you've just lost the evidence |
| `fsck` / `xfs_repair` to "check the disk" | On a mounted filesystem this causes corruption |
| `swapoff -a` on a thrashing box | Forces everything into RAM at once: hang or OOM storm |
| Restart the service first | Destroys evidence. Collect first, then the human decides |
| `chmod 777` / `setenforce 0` | Not a fix for anything in this repo |

Full list: [docs/red-flags.md](docs/red-flags.md).
