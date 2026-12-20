# Red flags

Commands that look like fixes and make things worse. Agents: never run these without explicit human approval
for that exact command after the human has seen the warning. See [AGENTS.md](../AGENTS.md).

## Everywhere

| Command | Looks like | Actually | Seen in |
|---|---|---|---|
| `echo 3 > /proc/sys/vm/drop_caches` | "Free memory" | Throws away page cache → I/O storm. Page cache is never the cause of an OOM | mem-*, disk-slow |
| Restart the service first | "Fix it" | Destroys all evidence. Collect first | all |
| `kill -9` a process in `D` state | "Unstick it" | Can't be killed until its I/O completes | disk-slow |
| `chmod -R 777` | "Fix permissions" | Security hole; doesn't fix anything in this repo | — |
| `setenforce 0` / disable AppArmor | "Fix access denied" | Removes a security layer instead of fixing a policy | — |

## Disk & filesystem

| Command | Looks like | Actually | Seen in |
|---|---|---|---|
| `rm` a log file a service writes to | "Free space" | Space isn't freed while the file is open; evidence lost. Use `truncate -s 0` | disk-full |
| `rm -rf /var/log/*` | "Free space" | Services expecting log dirs fail; all evidence gone | disk-full |
| Deleting files in `pg_wal` | "Free space" | Corrupts PostgreSQL | disk-full |
| `docker system prune -a --volumes` | "Clean docker" | `--volumes` deletes named volumes = data | disk-full |
| `tune2fs -m 0` on `/` | "Get 5% back" | Root loses its reserve; next full disk locks root out too | disk-full |
| `fsck`/`e2fsck`/`xfs_repair` on a mounted FS | "Check disk" | Causes corruption | disk-readonly |
| `xfs_repair -L` | "Repair XFS" | Zeroes the log, loses recent metadata. Last resort | disk-readonly |
| `mount -o remount,rw` after an error remount | "Make it writable" | Removes the kernel's protection; more corruption | disk-readonly |
| Reboot with a dying disk before backup | "Reset it" | It may not come back | disk-readonly |
| `badblocks -w` | "Test disk" | Destructive write test — erases the disk | disk-readonly |
| Changing I/O scheduler on prod blindly | "Tune" | Can make latency worse | disk-slow |

## Memory

| Command | Looks like | Actually | Seen in |
|---|---|---|---|
| `swapoff -a` on a thrashing box | "Stop swapping" | Forces swap into RAM that isn't there: hang/OOM storm | mem-swap |
| `vm.swappiness=0` | "Disable swap" | Doesn't disable swap | mem-swap |
| Huge swapfile | "More memory" | Replaces a quick OOM with hours of thrashing | mem-swap, mem-oom |
| `oom_score_adj=-1000` on the leaking process | "Protect the app" | Kernel kills sshd, monitoring, DB first | mem-oom |
| `vm.overcommit_memory=2` without calculating | "Prevent OOM" | Many apps fail to allocate at all | mem-oom |
| `vm.panic_on_oom=1` | "Fail fast" | Whole host reboots instead of one process dying | mem-oom |
| Nightly restart cron as "the fix" | "Solved" | It's a mitigation. Label it, keep the ticket open | mem-leak |

## CPU

| Command | Looks like | Actually | Seen in |
|---|---|---|---|
| `kill -9` the top process before looking at it | "Stop the spike" | Evidence gone; a restart loop brings it right back | cpu-high |
| `renice -n -20` your application | "Give it priority" | Starves sshd, kernel helpers and monitoring; you lose the box | cpu-high |
| Killing `ksoftirqd` / `kworker` / `kswapd` | "Stop the kernel hog" | Kernel threads are the messenger; find what makes them busy | cpu-high |
| `mitigations=off` | "Get CPU back" | Opens a real security hole for a single-digit gain | cpu-high |
| Removing all container CPU limits | "Stop throttling" | One noisy container then starves the whole host | cpu-high |
| `cpulimit` / `SIGSTOP` loops on a service | "Throttle it" | Freezes it mid-request with locks held | cpu-high |
| Raising `kernel.pid_max` / `ulimit -u` in a fork storm | "Allow more processes" | Lets the storm grow; find who forks | cpu-high |
