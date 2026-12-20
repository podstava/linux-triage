# <Symptom name>

> **ID:** `<area>-<name>` · **Step prefix:** `XX` · **Collector:** `sudo ./collect/collect.sh <id>`

## You see

- Exact error messages, as users/logs show them (these are what people search for)
- Observable behaviour

## Quick check (30 seconds)

```bash
# 1-3 commands that confirm or rule out this symptom
```

## Decision tree

```mermaid
flowchart TD
    A["Symptom"] --> B{"First check"}
    B -->|yes| C["Cause / next check"]
    B -->|no| D["Other branch"]
```

Rules for trees: max ~15 nodes, every node label in quotes, every leaf points to a step ID or another symptom file.

## Steps

### XX-1 · <What this step answers> `[read-only]`

```bash
command
```

**Read the output:**
- If ... → it means ... → **next: XX-2**
- If ... → **next: XX-3**

### XX-2 · <...> `[changes state]`

Steps that change state are only for *diagnosis* that can't be done otherwise (e.g. a bind mount to look under a mountpoint).
Fixes go in the "Fixes" section, not here.

### XX-3 · <...> `[STOP]`

Use `[STOP]` where a human must decide before continuing (data at risk, hardware failing, production impact).

## Common causes

| Cause | How you recognise it | Step |
|---|---|---|

## Fixes

Each fix: command, what it changes, risk, reversible or not. Ordered from safest to riskiest.

## Red flags

| Don't | Why |
|---|---|

## See also

Links to related symptoms and good external references (ArchWiki, kernel docs, Brendan Gregg).
