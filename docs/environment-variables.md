# Environment Variable Reference

This document lists every environment variable recognized by the rootless
ioBroker container image, along with its default value, accepted range/values,
and purpose. It also documents the variables that were **removed** relative to
older reference images.

## Naming convention

- **ioBroker-specific variables use the `IOB_` prefix.** Every setting that is
  particular to this image and to ioBroker is namespaced under `IOB_` (for
  example `IOB_ADMIN_PORT`, `IOB_OBJECTSDB_HOST`, `IOB_MULTIHOST`). This keeps ioBroker
  configuration clearly separated from unrelated environment variables and
  avoids collisions with other software in an orchestrated environment.
- **Conventional variables keep their standard names (unprefixed).** `TZ` and
  `LANG` are widely understood POSIX/system variables, so they are intentionally
  left unprefixed to match the ecosystem-wide convention. They are the only two
  unprefixed variables in the retained set.

Defaults are resolved from the environment snapshot captured at container start.
When a variable that has a defined default is unset at that moment, the default
is applied. Variables mutated during early startup — after the snapshot is
captured — are ignored for default resolution.

## Retained variables

| Variable                                    | Default                | Range / values                                       | Purpose                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| ------------------------------------------- | ---------------------- | ---------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `TZ`                                        | `Etc/UTC`              | valid timezone name                                  | Container timezone. When set to a valid timezone, the container timezone is configured accordingly.                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `LANG`                                      | `en_US.UTF-8`          | valid locale                                         | Locale used by the runtime.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| `IOB_ADMIN_PORT`                            | `8081`                 | `1`–`65535`                                          | Admin UI port.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `IOB_WEB_PORT`                              | `8082`                 | `1`–`65535`                                          | Web adapter port.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `IOB_BACKUP_PASSWORD_FILE` | _(unset)_ | path to a file | Password file for restoring an **encrypted** backup (`*.tar.gz.enc`). Only read during a [restore](./restore-backup.md#encrypted-backups); mount the password as a container secret and point this variable at the file. Intentionally no plain-value variant, so the password does not appear in `inspect` output or the process environment. |
| `IOB_BACKUP_KEY_FILE` | _(unset)_ | path to a file | File with the **private key** (PEM from `iobroker backup keygen`) for restoring a backup that was encrypted with a public key. Used like `IOB_BACKUP_PASSWORD_FILE`, see [Encrypted backups](./restore-backup.md#encrypted-backups). Takes precedence over `IOB_BACKUP_PASSWORD_FILE` when both are set. |
| `IOB_MULTIHOST`                             | _(unset)_              | `master` \| `slave`                                  | Multihost role. Unset = standalone. Validated.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `IOB_OBJECTSDB_TYPE`                        | _(unset)_              | `jsonl` \| `file` \| `redis`                         | Objects database type. Validated.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `IOB_OBJECTSDB_HOST`                        | _(unset)_              | hostname / IP                                        | Objects database host (e.g. the multihost master).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `IOB_OBJECTSDB_PORT`                        | _(unset)_              | `1`–`65535`                                          | Objects database port (jsonl default 9001). Validated.                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `IOB_OBJECTSDB_NAME` / `IOB_OBJECTSDB_PASS` | _(unset)_              | string                                               | Optional objects DB name / password.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `IOB_STATESDB_TYPE`                         | _(unset)_              | `jsonl` \| `file` \| `redis`                         | States database type. Validated.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `IOB_STATESDB_HOST`                         | _(unset)_              | hostname / IP                                        | States database host.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `IOB_STATESDB_PORT`                         | _(unset)_              | `1`–`65535`                                          | States database port (jsonl default 9000). Validated.                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `IOB_STATESDB_NAME` / `IOB_STATESDB_PASS`   | _(unset)_              | string                                               | Optional states DB name / password.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `IOB_STARTUP_GRACE_PERIOD`                  | `300`                  | `0`–`3600` (seconds)                                 | Healthcheck startup grace period. During this window after start, the healthcheck does not report unhealthy.                                                                                                                                                                                                                                                                                                                                                                                                                       |
| `IOB_UPGRADE_TOLERANCE_WINDOW`              | `600`                  | `0`–`3600` (seconds)                                 | Healthcheck upgrade tolerance window. While an upgrade is in progress, the healthcheck does not report unhealthy within this window.                                                                                                                                                                                                                                                                                                                                                                                               |
| `IOB_RECONCILE_STALL_TOLERANCE`             | `120`                  | `0`–`3600` (seconds)                                 | Healthcheck reconcile stall tolerance. While first-boot/post-upgrade reconciliation (adapter installs, native rebuilds) is in progress, the healthcheck tolerates a failing status check for **any** total duration as long as reconcile keeps advancing its heartbeat. This value bounds only how long the heartbeat may go **stale** before reconcile is treated as stuck and unhealthy is reported. Raise it if a single reconcile step (e.g. one large adapter install on a very slow link) can pause longer than the default. |
| `IOB_ADAPTER_INSTALL_FAILURE_POLICY`        | `tolerate-no-instance` | `strict` \| `tolerate-no-instance` \| `tolerate-all` | What to do when an adapter's code cannot be (re)installed during startup reconciliation. See [Adapter install failure policy](#adapter-install-failure-policy) below. Validated.                                                                                                                                                                                                                                                                                                                                                   |
| `IOB_CONTAINER_DOCS_URL`                    | `https://github.com/FernetMenta/ioBroker.container-image/blob/main/docs/upgrading.md` | URL                                                  | Documentation link admin shows the user in its upgrading hints. This image has no in-UI js-controller "upgrade" button — upgrading means pulling a new image (see [Upgrading](./upgrading.md)) — so admin renders this URL as the link in those hints. Override it to pin a specific tag or point at a mirror.                                                                                                                                                                                                                                       |
| `IOB_RECONCILE_LOG`                         | `<log>/reconcile.log`  | path                                                 | Where startup reconciliation writes its persistent log and end-of-run summary. Mirrors everything reconcile prints to the container log, plus a summary block (phase, outcome, elapsed, observations, per-action results, install tallies). Lives in the Log_Volume (`/opt/iobroker/log`) so it survives container recreation and can be read after a start that hung or failed. See [Reconcile log](#reconcile-log) below.                                                                                                        |

The image also recognizes a set of low-level tuning knobs (install timeouts,
pacing, the package.json snapshot watcher, and the node_modules self-heal) that
have safe defaults and should normally be left unset. They are documented
separately under [Troubleshooting-only variables](#troubleshooting-only-variables).

### Multihost master: slave isolation during startup

Adapter installs run **before** js-controller starts. On a multihost **master**
the objects/states jsonl database binds `host: 0.0.0.0` so slaves on the LAN can
reach it (ports 9001/9000), and `multihostService.enabled` is `true`. During the
install phase, every `iobroker` CLI call stands up its own transient jsonl server
on those ports and briefly file-locks `objects.jsonl`/`states.jsonl`. Two things
can go wrong:

- If a slave is running and connected, it keeps those transient servers alive,
  holding the lock so the next install cannot acquire it — producing `Failed to
lock DB file` errors that no retry can win, and the start can hang.
- Whenever two of the master's own transient servers briefly overlap, the second
  one sees `multihostService.enabled === true` and js-controller refuses it with
  **`Objects DB is not allowed to start in the current Multihost environment`**,
  thrown as an unhandled rejection. The torn-down connection then floods the log
  with `connect ECONNREFUSED 127.0.0.1:9001` until that attempt times out. The
  install is retried and usually succeeds, so the start still completes, but it
  looks alarming and adds minutes of dead time.

To prevent both, the entrypoint applies two temporary changes to `iobroker.json`
for the install phase only, then reverts them right before starting
js-controller:

1. **Bind the objects/states DB to `127.0.0.1`.** A slave hitting the master's
   LAN address is refused, so it cannot interfere.
2. **Set `multihostService.enabled` to `false`.** Each transient server is then a
   plain standalone jsonl server: the multihost guard never fires, so there is no
   unhandled rejection and no `ECONNREFUSED` flood, and servers tear down cleanly
   (which also shrinks the residual file-lock race window). Our own
   `multihostService.role` marker is left intact so the configured role is not
   lost.

Both changes are pure `iobroker.json` patches (ports unchanged) and are restored
even if the install phase fails or the container is killed mid-install, so a
master is never left stuck on loopback or with multihost disabled — once it is
actually up it serves slaves normally.

This isolation is driven by the persisted multihost **role**, not by guessing
from the current host value: it applies only when this container is a master
(`multihostService.enabled` in `iobroker.json`, set by the `IOB_MULTIHOST=master`
configuration), and it applies unconditionally for a master — even if the host
already reads `127.0.0.1` — because the multihost guard keys off the `enabled`
flag, not the host, so it fires (and floods) even on a loopback-bound master. A
**slave** (whose objects/states host points at the remote master, and which
therefore has no local DB to lock) and a **standalone** container (which has no
slave to lock out and no multihost flag set) are left untouched.

Even with isolation in place, the pre-controller install phase paces successive
installs (`IOB_INSTALL_SETTLE`) and bounds each DB call (`IOB_INSTALL_TIMEOUT`,
`IOB_LIST_TIMEOUT`) so the container's own sequential `iobroker` calls cannot
race each other on the jsonl file lock — the isolation keeps a remote slave out,
and the pacing keeps the local calls from colliding.

### Reconcile log

Startup reconciliation runs **before** js-controller, so `iobroker status` fails
for its whole duration and a stuck or interrupted reconcile can be hard to
diagnose from `docker logs` alone. Reconciliation therefore also writes a
persistent `reconcile.log` in the Log_Volume, next to ioBroker's other logs
(override with `IOB_RECONCILE_LOG`).

Every line reconcile prints to the container log is mirrored there with a
timestamp, and each run ends with a summary block, for example:

```
reconcile: ==================== reconcile summary ====================
reconcile: phase:    install
reconcile: outcome:  ok
reconcile: elapsed:  42s
reconcile: policy:   tolerate-no-instance
reconcile: observations:
reconcile:   dataVolumeEmpty=false
reconcile:   registryReachable=true
reconcile:   abiMismatch=false
reconcile:   desiredAdapters=7
reconcile:   installedAdapters=7
reconcile:   nativeModules=2
reconcile: actions:
reconcile:   install-missing: 7 installed, 0 failures
reconcile: ===========================================================
```

The entrypoint runs reconciliation in two passes per start (an `init` pass before
database configuration and an `install` pass after). Both passes are written to
the **same** `reconcile.log` in order, each with its own header and summary, so
the file is a single chronological record of the whole start. The log is
truncated at the first pass of each start. `outcome` is `ok` on success,
`blocked` when a fatal install failure holds the container unhealthy, `failed`
on an aborting error, or `incomplete` if the run was killed mid-reconcile (e.g. a
hang followed by `docker stop`) — the last case is exactly what makes the
persisted log useful.

### Adapter install failure policy

On startup the container reconciles installed adapter **code** to match the
adapter set recorded in the Data_Volume, installing each adapter from the source
it was originally installed from (`common.installedFrom`: the repository, or a
GitHub / URL / npm spec). An install can fail — most often because a non-repository
source is currently unavailable, was renamed, made private, or removed.
`IOB_ADAPTER_INSTALL_FAILURE_POLICY` controls how such a failure is handled:

| Value                              | Behavior on a failed adapter install                                                                                                                                                                                                                                                                                                                                                                                      |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `strict`                           | Any failed install is treated as fatal.                                                                                                                                                                                                                                                                                                                                                                                   |
| `tolerate-no-instance` _(default)_ | Tolerate a failed install **only** when the adapter has no **enabled** instance on this host; a failure for an adapter that **does** have an enabled instance here is fatal. The reasoning: an adapter whose instances are all disabled (or which has no instance on this host) is not actually running, so missing code is harmless; an adapter with a running instance but no code is a real problem you should notice. |
| `tolerate-all`                     | Never fatal. Every failed install is logged as a warning and startup continues.                                                                                                                                                                                                                                                                                                                                           |

An adapter counts as having an "enabled instance on this host" when
`iobroker list instances` shows at least one of its instances assigned to this
host with an **enabled** status (a `disabled` instance does not count).

**Fail-safe when the instance state is unknown.** The `tolerate-no-instance`
decision is only sound if the enabled-instance set could actually be determined.
If the `iobroker list instances` query itself fails or times out (see
`IOB_LIST_TIMEOUT`), the container **cannot prove** an adapter has no enabled
instance, so it does **not** tolerate a failed install for it: an indeterminate
instance state is treated as "has an enabled instance" (fatal). This prevents a
contended or unavailable database from silently masking a real problem. `strict`
still blocks on everything and `tolerate-all` still tolerates everything;
only `tolerate-no-instance` consults the (now fail-safe) query.

Tolerated failures are logged as a warning and startup continues; js-controller
then reports the missing adapters as failing instances until you fix them.

**What "fatal" does — it blocks, it does not crash-loop.** A fatal failure does
**not** exit the container. Exiting would let the runtime's restart policy
restart it straight back into the same failure (a crash loop that also
re-installs the working adapters every cycle). Instead the container is held
running in an **unhealthy** state: reconciliation stops, a clear `FATAL` message
naming the offending adapter(s) is logged, and the healthcheck reports unhealthy
(the reconcile liveness markers are cleared, so the healthcheck fails once past
the startup grace window). Signals still work
(tini forwards `SIGTERM`), so `docker stop` / pod deletion terminates it
cleanly. To recover, fix the adapter source (or remove the offending
adapter/instance) — or relax the policy — and recreate the container.

### Native-module preflight

The runtime image has no compiler. After a Node-major upgrade it repairs only the
native modules it ships itself (js-controller's `diskusage` and `unix-dgram`). An
adapter's **own** native dependency (e.g. `serialport`) keeps its old-ABI binary
if the adapter publishes no prebuilt binary for the new Node, and the adapter
then fails with `NODE_MODULE_VERSION` / `ERR_DLOPEN_FAILED`.

On every start, before any repair or install step (so a fatal result leaves the volume untouched and you can roll back to the previous image), reconciliation therefore loads each
host-compatible `.node` binary under `node_modules` in a throwaway process and
reports packages that cannot be loaded, naming the adapters that depend on them.
Each one is judged by `IOB_ADAPTER_INSTALL_FAILURE_POLICY`, just like a failed
install:

| Policy                 | Unloadable native module                                                                                                                        |
| ---------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| `strict`               | Fatal.                                                                                                                                          |
| `tolerate-no-instance` | Fatal if an adapter using it has an enabled instance on this host (or the instance state is unknown), or if it belongs to js-controller itself. |
| `tolerate-all`         | Warning only.                                                                                                                                   |

"Fatal" means the same as above: the container is held **unhealthy** and
js-controller is not started (it does not exit). Tolerated cases log a `WARNING`
and start normally; the affected adapter instances will fail until fixed.

The check is **sticky**: it does not depend on the ABI marker, so the warning (or
block) repeats on every start, and is recorded in the `reconcile.log` summary,
until the module loads. Fix it by updating the adapter to a version with a
prebuilt binary for the running Node, or by using an image with the previous Node
major. Set `IOB_NATIVE_PREFLIGHT=false` to skip the check.

### Notes on UID/GID

- The runtime user and group are selected **exclusively by the container
  runtime**: `--user` on Docker/Podman, `runAsUser` / `runAsGroup` /
  `fsGroup` on Kubernetes. There is intentionally **no** `IOB_UID` / `IOB_GID`
  environment variable.
- Why: the entrypoint runs as a non-root user, and a non-root process cannot
  change its own UID/GID. An in-image UID/GID variable therefore could not be
  honored — only the container runtime can assign the UID/GID at start. The
  image supports arbitrary UIDs (OpenShift-style) via GID 0 group-writable data
  directories, so any `runAsUser` value works without extra configuration.

## Troubleshooting-only variables

These are low-level tuning knobs for the startup pipeline. **Do not set them for
normal operation** — every one has a safe default chosen for the common case, and
the image works correctly with all of them unset. Reach for them only when you
are actively diagnosing a specific problem (a slow link, a contended database, a
corrupted `node_modules`, an unusually large adapter install) and understand what
you are changing. Setting them without a reason can slow startup or mask a real
fault.

| Variable                       | Default                                                                               | Range / values               | Purpose                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| ------------------------------ | ------------------------------------------------------------------------------------- | ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `IOB_INSTALL_TIMEOUT`          | `900`                                                                                 | `0`–… (seconds)              | Maximum time a single adapter install/`iobroker url` attempt may run before it is aborted and retried (bounded by `IOB_INSTALL_LOCK_RETRIES`). Prevents a hung install from freezing the whole start. `0` disables the timeout (unbounded, legacy behavior). Raise it if one legitimately large adapter install on a very slow link can exceed the default.                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `IOB_INSTALL_SETTLE`           | `2`                                                                                   | `0`–… (seconds)              | Pause after each **successful** adapter install before the next one starts. During the pre-controller install phase each `iobroker install`/`iobroker url` call runs its own transient jsonl database server that file-locks `objects.jsonl`/`states.jsonl` and releases the lock slightly **after** the process exits; starting the next install immediately races that lagging release and can produce `Failed to lock DB file` or hang. The settle lets each server fully release before the next call opens the file. `0` disables it (only safe with a non-jsonl DB such as Redis, or when there is at most one adapter to install).                                                                                                                                                                    |
| `IOB_LIST_TIMEOUT`             | `120`                                                                                 | `0`–… (seconds)              | Maximum time an `iobroker` observation query (`list instances` and the per-adapter `object get` that reads `installedFrom`) may run before it is aborted. If the query fails or times out, the install-failure policy fails safe — see [Adapter install failure policy](#adapter-install-failure-policy). `0` disables the timeout.                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| `IOB_PKG_WATCH_INTERVAL`       | `10`                                                                                  | `0`–… (seconds)              | Poll interval for the background watcher that keeps the `package.json` snapshot on the `node_modules` volume current (it copies `package.json` to the snapshot whenever its content changes, so an adapter installed via admin survives a later recreate). `0` disables the watcher entirely — do this only if you have a reason to stop snapshotting `package.json`; the recreate-prune protection then relies solely on the last snapshot restored at start. See [package.json persistence](#packagejson-persistence-across-recreate).                                                                                                                                                                                                                                                                     |
| `IOB_HEAL_NODE_MODULES`        | `true`                                                                                | `true` \| `false`            | Whether startup runs one `npm install` (after restoring `package.json`, before js-controller) to rebuild any missing hoisted dependency in `node_modules` — the self-heal that clears `Cannot find module '<dep>'` after a tree was left incomplete. Set `false` to skip it (faster start, but a damaged tree is not repaired). See [package.json persistence](#packagejson-persistence-across-recreate).                                                                                                                                                                                                                                                                                                                                                                                                    |
| `IOB_ALLOW_CONTROLLER_VERSION_MISMATCH` | unset (`false`) | `true` \| `false` | Start even though the js-controller in the mounted `node_modules` volume differs from the one the image was built with. By default js-controller is not started in that case: the container logs an error and stays up idle and unhealthy (no exit, so no restart loop). **Do not set this for normal operation**; reset the volume instead. See [js-controller version mismatch](#js-controller-version-mismatch-container-stays-idle). |
| `IOB_HEAL_TIMEOUT`             | `1800`                                                                                | `0`–… (seconds)              | Maximum time the self-heal `npm install` may run before it is aborted (and startup continues anyway). `0` disables the timeout. Raise it only if a legitimately large first-time heal on a very slow link exceeds the default.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `IOB_NODE_OPTIONS`             | `--scavenger-max-new-space-capacity-mb=8` **on Node 24 only** (empty on other majors) | space-separated `node` flags | V8/`node` command-line flags passed to the js-controller `node` process. The default pins V8's new-space (scavenger) capacity to the pre-Node-24 size to work around a memory-usage regression in Node 24 ([nodejs/node#61967](https://github.com/nodejs/node/issues/61967)) that inflates RSS for a Buffer-heavy workload. This flag exists only on Node 24's V8 (introduced in V8 13.6, removed in V8 14.1+), so it is defaulted **only when the running Node major is 24** and left empty otherwise — passing it on Node 26+ would make `node` exit with an unknown-flag error. See [Node 24 memory workaround](#node-24-memory-workaround) below. Set to an empty string to pass no extra flags, or override with your own space-separated flags (an explicit value is used verbatim on any Node major). |
| `IOB_USE_JEMALLOC`             | `true`                                                                                | `true` \| `false`            | Whether to `LD_PRELOAD` the jemalloc allocator (`libjemalloc.so.2`, shipped in the image) into the js-controller `node` process and its adapter children. jemalloc returns freed memory to the OS far more aggressively than glibc's default `malloc`, which flattens the slow RSS creep a long-running controller otherwise shows. Opt **out** with `false` to use glibc `malloc`. See [Allocator memory retention](#allocator-memory-retention) below.                                                                                                                                                                                                                                                                                                                                                     |
| `IOB_MALLOC_ARENA_MAX`         | `2`                                                                                   | `0`–… (integer) \| empty     | Caps the number of glibc `malloc` arenas via `MALLOC_ARENA_MAX`, applied to the controller and its adapter children. glibc defaults to up to `8 × nCPU` arenas, each retaining freed memory; capping them lowers steady-state RSS. Applies whether or not jemalloc is enabled. Set to an empty string to leave glibc at its default. See [Allocator memory retention](#allocator-memory-retention) below.                                                                                                                                                                                                                                                                                                                                                                                                    |
| `IOB_MESSAGEBOX_PROBE`         | `true`                                                                                | `true` \| `false`            | Whether the healthcheck runs an active messagebox round-trip self-probe after `iobroker status` passes, to detect a host whose inbound message channel died silently after a DB reconnect ([issue #3524](#stale-messagebox-after-db-reconnect-issue-3524) below). Set `false` to revert to status-only behavior (exactly as before the probe existed).                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| `IOB_MESSAGEBOX_PROBE_TIMEOUT` | `5`                                                                                   | `1`–`15` (seconds)           | Bound for the messagebox probe's connect + round-trip. The probe must resolve within this time; a timeout where the DB was confirmed reachable is the issue #3524 signature. Matches the controller's own 5s host-liveness timeout. **Clamped to 1–15s** so the probe (plus its backstop) can never push a healthcheck cycle past its 30s per-check budget; a value outside that range (including `0` or non-numeric) falls back to `5`. See [Stale messagebox after DB reconnect](#stale-messagebox-after-db-reconnect-issue-3524) below.                                                                                                                                                                                                                                                                   |
| `IOB_HEALTHCHECK_WATCHDOG`     | `true`                                                                                | `true` \| `false`            | Whether the entrypoint starts the built-in **health watchdog** (`scripts/health-watchdog.sh`), which runs `healthcheck.sh` every `IOB_WATCHDOG_INTERVAL` seconds and restarts the container after `IOB_WATCHDOG_THRESHOLD` consecutive unhealthy results. The image has no Dockerfile `HEALTHCHECK`; this watchdog is its health checking. Set `false` to disable it, for example when you want the orchestrator to run `/opt/scripts/healthcheck.sh` itself. See [Container health](#container-health) below.                                                                                                                                                                                                                                                                                               |
| `IOB_WATCHDOG_INTERVAL`        | `30`                                                                                  | `1`–… (seconds)              | Seconds the watchdog waits between `healthcheck.sh` runs. A non-integer or `< 1` value falls back to `30`. See [Container health](#container-health) below.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `IOB_WATCHDOG_THRESHOLD`       | `3`                                                                                   | `1`–… (consecutive results)  | Number of **consecutive** unhealthy healthcheck results (exit 1) before the watchdog sends js-controller `SIGTERM` so the container exits and its restart policy starts it again. A single healthy result resets the count. At the default interval this is ~90s of sustained unhealthiness, aligned with js-controller's own ~90s database give-up so the two do not fight. A non-integer or `< 1` value falls back to `3`. See [Container health](#container-health) below.                                                                                                                                                                                                                                                                                                                                |
| `IOB_WATCHDOG_KILL_GRACE`      | `15`                                                                                  | `1`–… (seconds)              | Seconds the watchdog waits for js-controller to exit after its `SIGTERM` before escalating to a single `SIGKILL` (for example when the event loop is hung). A non-integer or `< 1` value falls back to `15`. See [Container health](#container-health) below.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `IOB_WATCHDOG_LOG_FILE`        | `${IOB_LOG_DIR:-/opt/iobroker/log}/health-watchdog.log`                               | any writable path            | Dedicated, restart-surviving log file for watchdog **issues**. On start the watchdog writes a one-time `started` note; thereafter it appends only problems — unhealthy cycles (with the healthcheck's own reason) and the restart decision/escalation. Healthy cycles are **not** logged at all (no heartbeat), so the file stays quiet and its contents after a restart tell you exactly why. Lives in the bind-mounted log volume so it outlives the pod restart it records. Issue lines also go to stderr/journald. If the path is not writable the watchdog logs to stderr only. See [Container health](#container-health) below.                                                                                                                                                                        |

### js-controller version mismatch (container stays idle)
**Symptom.** The container is running but idle: js-controller and admin never
start, the container is reported unhealthy, and `docker logs` shows this
(repeated every 5 minutes):
```
entrypoint: ERROR: js-controller version mismatch, not starting.
entrypoint:   image was built with js-controller 8.0.0
entrypoint:   node_modules volume contains    7.0.7
```
The container deliberately does not exit. With a restart policy, an exit would
restart it into the same error over and over. Instead it stays up and idle
(nothing after this check runs, no reconcile, no adapters), handles `SIGTERM`
so `docker stop` is immediate, and `healthcheck.sh` fails at once with
`startup blocked: js-controller version mismatch`. `docker ps` shows it as
`unhealthy` where a healthcheck is configured.

**Cause.** You mounted the optional `node_modules` volume
(`/opt/iobroker/node_modules`). It hides the image's own js-controller, so after
pulling a different image the volume still holds the old (or newer) version. The
check compares the volume's `iobroker.js-controller` version with the version
recorded in the image, and any difference counts, downgrades included.
**Fix.** Remove the `node_modules` volume so it is recreated from the image. The
`iobroker-data` volume is not touched:
```bash
docker compose down
docker volume ls                 # find the volume mounted at /opt/iobroker/node_modules
docker volume rm <node_modules volume>   # may have a compose-project prefix
docker compose up -d
# Podman: podman compose down / podman volume ls / podman volume rm <volume>
```
**Opt-out.** `IOB_ALLOW_CONTROLLER_VERSION_MISMATCH=true` logs a loud warning and
starts with the js-controller from the volume. Use it only when you want exactly
that, for example to test a pinned older controller against a newer image. Do
**not** use it to get past the error after an upgrade: you would keep running the
old js-controller and miss the fixes of the new image. Any value other than
`true` or `false` (case-insensitive) stops the container with an error (exit 1).
The check is skipped (the container starts normally) when there is no
`node_modules` volume, when the volume is still empty (it is seeded from the
image), when the image has no version record (images built before this check
existed), and, with a warning, when the volume's `package.json` cannot be read.
### package.json persistence across recreate

`node_modules` is a persistent volume, but `/opt/iobroker/package.json` lives in
the container layer. A `docker restart` keeps the same layer (so the two stay in
sync), but a recreate (`docker compose up` after a pull, `down`+`up`) starts a
fresh layer that resets `package.json` to the image baseline while the volume
still holds every adapter. The next `npm install` then treats the on-disk
adapters as extraneous and **prunes** them, collapsing `node_modules` and forcing
a full reinstall — a breakage that appears only after a recreate, never after a
restart.

To prevent this, the image keeps a byte-for-byte snapshot of `package.json`
inside the `node_modules` volume (`.iob-package.json`) and, on every start before
any npm/reconcile runs, copies it back over the reset file so nothing is
extraneous to prune. A lightweight background watcher
(`IOB_PKG_WATCH_INTERVAL`) keeps that snapshot current as `package.json` changes
at runtime (e.g. an adapter installed via admin), so the next recreate restores
the real manifest. The snapshot is captured verbatim rather than reconstructed
from `node_modules`, because dependency specs are heterogeneous (`github:`,
`npm:` aliases, ranges, pinned versions, vendor renames) and cannot be reliably
rebuilt by inspecting the installed tree.

Separately, `IOB_HEAL_NODE_MODULES` controls a one-shot `npm install` at startup
that repairs a `node_modules` tree left **already** incomplete by an earlier
prune (adapters depend on shared libraries npm hoists to the top level, e.g.
`express`, `@iobroker/adapter-core`; if those were pruned, the adapter crashes
with `Cannot find module '<dep>'` even though its own directory is present). It
prunes nothing and is a fast no-op when the tree is already consistent; the first
run after damage may take several minutes and logs that it is in progress.

No additional volume is required for any of this — the snapshot lives inside the
`node_modules` volume you already have.

### Node 24 memory workaround

Node 24 regressed how V8's young-generation heap (the "new space" managed by the
scavenger garbage collector) grows: the semi-space can expand well beyond its
pre-24 size, which inflates resident memory (RSS) for a Buffer-heavy workload
like js-controller and its adapters (see
[nodejs/node#61967](https://github.com/nodejs/node/issues/61967)). To restore the
pre-regression memory profile, the container starts the js-controller `node`
process with the V8 flag:

```
--scavenger-max-new-space-capacity-mb=8
```

This caps the new-space capacity at the size Node used before the regression.

**Node 24 only.** This flag is specific to Node 24's V8: it was introduced in V8
13.6 (which shipped in Node 24) and **removed in V8 14.1+**, so Node 26 (V8 14.6)
does not recognize it and `node` would exit with an unknown-flag error if it were
passed. The entrypoint therefore reads the running Node major and applies the
default **only on Node 24**, leaving `IOB_NODE_OPTIONS` empty on every other
major. Node 26 is affected by the same underlying regression but needs a
different flag; the clean resolution is the upstream V8 fix, after which no flag
is required. An explicit `IOB_NODE_OPTIONS` value you set yourself is always used
verbatim, on any Node major — the version gating applies only to the built-in
default.

**Why not `NODE_OPTIONS`?** This is a **V8** flag, not a plain Node option.
Passing it through `NODE_OPTIONS` does not reliably take effect — V8 reads its
flags from the process argument list, not from the `NODE_OPTIONS` path — so the
new-space cap is silently ignored. The flag therefore has to be placed directly
on the `node` command line, before the script argument, which is exactly what
the entrypoint does. `IOB_NODE_OPTIONS` is the knob for it.

Override `IOB_NODE_OPTIONS` to change the value (for example a different
capacity), to add other `node`/V8 flags (space-separated), or set it to an empty
string to pass no extra flags at all once the upstream regression is resolved and
the workaround is no longer needed.

### Allocator memory retention

The Node 24 workaround above addresses _garbage-collection scheduling_ — it keeps
V8's heap profile healthy. A separate, lower-level effect governs how much of the
memory the process has _already freed_ is actually returned to the operating
system. These are different things: V8 (or a native allocation) can free memory
while the process's resident set (RSS) stays high, because the C memory allocator
underneath holds onto freed pages instead of giving them back to the kernel.

For a long-running js-controller this shows up as **RSS that climbs over days and
never fully recedes, while V8's `heapUsed` stays flat.** A flat heap with a rising
RSS is the signature of **allocator retention, not a memory leak** — nothing is
leaking at the JS level; the freed memory simply isn't handed back. glibc's
default `malloc` (ptmalloc) is prone to this with the controller's steady churn of
short-lived `Buffer`/`ArrayBuffer` allocations, because it keeps freed memory in
per-thread **arenas** and is conservative about releasing it to the OS.

The image mitigates this with two complementary, independently toggleable knobs,
both applied just before js-controller starts and both inherited by the adapter
child processes the controller spawns (so the whole process tree benefits):

- **`IOB_MALLOC_ARENA_MAX` (default `2`).** glibc creates up to `8 × nCPU`
  allocation arenas, each of which can retain freed chunks; on a multi-core host
  that is a lot of independently-retained memory. Capping the arena count via
  `MALLOC_ARENA_MAX` markedly lowers steady-state RSS at a negligible lock-
  contention cost for this workload. This applies whether or not jemalloc is
  enabled. Set it to an empty string to leave glibc at its default.

- **`IOB_USE_JEMALLOC` (default `true`).** Preloads the jemalloc allocator
  (`libjemalloc.so.2`, shipped in the image via the `libjemalloc2` package) ahead
  of glibc `malloc` using `LD_PRELOAD`. jemalloc returns freed pages to the OS far
  more aggressively (via `madvise`), which flattens the slow RSS creep that
  remains under glibc even with the arena cap in place. This is the primary fix;
  the arena cap is a cheap complement and the fallback for the glibc paths
  jemalloc does not cover. Opt **out** with `IOB_USE_JEMALLOC=false` to run on
  plain glibc `malloc`.

The jemalloc library lives at an architecture-specific path
(`/usr/lib/<triplet>/libjemalloc.so.2`), so the entrypoint **discovers** it via
the dynamic-linker cache (`ldconfig`) rather than hardcoding a path — this keeps
it correct on every supported architecture. If `IOB_USE_JEMALLOC=true` but the
library cannot be found, the container logs that and starts without the preload;
the glibc arena cap still applies.

**Tuning order if RSS is still a concern.** Change one variable at a time and
observe RSS over a representative window (hours to a day):

1. Keep the defaults (jemalloc on, `MALLOC_ARENA_MAX=2`). This is the recommended
   baseline and resolves the retention growth for most installs.
2. To isolate the allocator's contribution, set `IOB_USE_JEMALLOC=false` and
   compare — glibc with a capped arena count alone already lowers RSS noticeably,
   but typically still shows a slow upward creep that jemalloc removes.
3. The two knobs are orthogonal to `IOB_NODE_OPTIONS`: the V8 flag controls GC
   behavior (heap churn), the allocator knobs control OS-level memory return.
   A healthy memory profile usually wants both.

### Stale messagebox after DB reconnect (issue #3524)

In a multihost slave, after the states (or objects) database reconnects and the
original TCP close was never observed — which happens under rootless container
networking — the host's inbound message channel
(`messagebox.system.host.<name>`) can die silently. The pub/sub subscription is
gone, so the host no longer receives any host message, yet `iobroker status`
keeps reporting healthy. The plain status check therefore never catches this
condition.

To close that gap the healthcheck performs an **active round-trip self-probe**:
after `iobroker status` passes, it acts as a states client, sends the host a
lightweight `getVersion` message, and waits (bounded by
`IOB_MESSAGEBOX_PROBE_TIMEOUT`, default 5s, clamped to 1–15s) for the host's own
reply. Receiving the reply proves the inbound messagebox subscription is still
alive. The probe runs **only** after a successful status check and **only
outside** the startup-grace and reconcile windows, so a transient absence during
boot or reconciliation is never mistaken for the bug. The probe timeout is
deliberately clamped (1–15s): the probe runs in the same healthcheck invocation
as the status check, and its own timeout plus a small backstop must stay inside
the healthcheck's 30s per-check budget, so a large value can never make the whole
check time out (which would itself be reported as unhealthy).

When the probe has **positively confirmed the database is reachable** but no
reply arrives in time, it flags the container unhealthy. The
[health watchdog](#container-health) then restarts the container; a restart
re-subscribes the messagebox on boot and recovers. A database that is simply **unreachable** is deliberately
**not** treated as a messagebox failure — that case is already caught by
`iobroker status`, and double-penalizing it would cause a restart loop.

This probe is the regression detector for operators running a patched
js-controller states client via a `node_modules` volume: a js-controller upgrade
wipes that volume patch and silently reintroduces the bug, which this healthcheck
then catches on the next cycle.

The round-trip travels through the **states** messagebox (`getVersion` is pushed
to `system.host.<name>` via the states client and the host answers from in-memory
data), so the probe directly exercises the states-side inbound channel. A dead
states-messagebox subscription is exactly the common #3524 signature. Note that
an objects-DB reconnect that killed an objects-side subscription is a related
failure the probe does not independently exercise — the recovery path, however,
is the same: any restart re-subscribes every channel, and this probe reliably
triggers that restart whenever the states-side round-trip is the one that breaks.

Set `IOB_MESSAGEBOX_PROBE=false` to disable the probe and revert to status-only
behavior. Reach for the opt-out only while diagnosing — for example if a
particular states DB type or topology makes the probe noisy, or while isolating
an unrelated fault and you want the healthcheck back to its pre-probe behavior.

### Container health

The image does its own health checking and does **not** ship a Docker-style
`HEALTHCHECK` instruction. Orchestrator-level healthchecks are unreliable for this
image: `podman kube play` and Kubernetes ignore a Dockerfile `HEALTHCHECK`
(`podman inspect` reports `State.Health` as `null`), and under `docker run` /
`podman run` it would only run the same check a second time alongside the
built-in one.

Instead, the entrypoint starts a small in-container **health watchdog**
(`scripts/health-watchdog.sh`) in the background, just before it execs
js-controller. Every `IOB_WATCHDOG_INTERVAL` seconds (default 30) the watchdog
runs `/opt/scripts/healthcheck.sh` (js-controller status, the
[messagebox self-probe](#stale-messagebox-after-db-reconnect-issue-3524), and the
startup-grace / reconcile / upgrade tolerance windows) and reads its exit code. It
counts **consecutive** unhealthy results (exit 1); a single healthy result (exit 0)
resets the count. When the count reaches `IOB_WATCHDOG_THRESHOLD` (default 3 —
about 90s at the default interval, aligned with js-controller's own ~90s database
give-up), the watchdog sends js-controller a `SIGTERM`. js-controller shuts down
gracefully, the container exits, and the restart policy of whatever runs it
(systemd `Restart=always` for a quadlet, `--restart` for docker/podman, the pod's
`restartPolicy` for Kubernetes) starts it again. If js-controller does not exit
within `IOB_WATCHDOG_KILL_GRACE` seconds (default 15), for example because its
event loop is hung, the watchdog escalates to a single `SIGKILL`.

Because the watchdog only branches on `healthcheck.sh`'s exit code, it inherits
the healthcheck's tolerance: during the startup-grace, live-reconcile, and upgrade
windows `healthcheck.sh` returns 0 (`starting`), so the container is never
restarted during boot or reconciliation. A long first-boot reconcile is covered
for as long as it keeps advancing its heartbeat (see
`IOB_RECONCILE_STALL_TOLERANCE`). The watchdog fires at most once per container
start and does not interfere with a deliberate stop.

Logging is split so a problem is easy to find without trawling `journalctl`. All
watchdog output goes to stderr (the container log / journald), but only **issues**
are also written to a dedicated, restart-surviving file, `IOB_WATCHDOG_LOG_FILE`
(default `${IOB_LOG_DIR:-/opt/iobroker/log}/health-watchdog.log`, on the log
volume). On start the watchdog writes a single `started` note there; after that
it appends only unhealthy cycles, including the healthcheck's own reason, and the
restart decision and any `SIGKILL` escalation. Healthy cycles are not logged. The
file survives the restart it records, so after a restart you can open it and see
why. If the log directory is not writable the watchdog logs to stderr only.

**Letting the orchestrator do the health checking instead.** Set
`IOB_HEALTHCHECK_WATCHDOG=false` to disable the built-in watchdog, then point your
orchestrator's own check at the same script, for example:

- `docker run` / `podman run`:
  `--health-cmd /opt/scripts/healthcheck.sh --health-interval 30s --health-timeout 30s --health-retries 3`
  (plus a restart mechanism that acts on unhealthy, since plain Docker only
  marks the container unhealthy),
- docker compose: a `healthcheck:` block with `test: ["CMD", "/opt/scripts/healthcheck.sh"]`,
- Kubernetes: an `exec` liveness probe running `/opt/scripts/healthcheck.sh` (see
  [volumes and multihost](volumes-and-multihost.md)).

Do not run both: with the watchdog enabled, an extra orchestrator check only
duplicates the work. Disabling the watchdog is also useful while diagnosing, when
you want to observe an unhealthy container without it being restarted.

## Database backends and multihost

ioBroker stores **objects** and **states** in two separate databases, each with
its own type, host, and port. The type is `jsonl` (the ioBroker default, which
is network-capable), `file`, or `redis` — **multihost does not require Redis**.

- **Standalone (default):** set none of the `IOB_OBJECTSDB_*` / `IOB_STATESDB_*`
  / `IOB_MULTIHOST` variables. The container keeps the local `jsonl` databases
  created at first start; `iobroker.json` is left untouched.
- **Multihost over networked jsonl (no Redis):** on the master, run normally; on
  a slave, point its databases at the master, e.g.:

  ```
  IOB_MULTIHOST=slave
  IOB_OBJECTSDB_TYPE=jsonl
  IOB_OBJECTSDB_HOST=iob
  IOB_OBJECTSDB_PORT=9001
  IOB_STATESDB_TYPE=jsonl
  IOB_STATESDB_HOST=iob
  IOB_STATESDB_PORT=9000
  ```

- **Redis backend:** set `IOB_OBJECTSDB_TYPE=redis` / `IOB_STATESDB_TYPE=redis`
  with the appropriate host/port (and optional name/password).

Only the fields you set are applied; the container patches exactly those and
leaves everything else as ioBroker configured it. Invalid type/port/role values
stop startup with an error naming the value.

### Per-host adapter installation in a multihost cluster

In a multihost cluster the objects DB records adapter **instances** for every
host, and each instance is assigned to a specific host (visible in the host
column of `iobroker list instances`). Adapter **code** only needs to be present
on the host that actually runs an instance, so on startup this container
installs only the adapters whose instances are assigned to **this** host — not
the entire cluster's adapter set. A slave therefore stays slim, installing code
just for the instances it runs rather than everything the master runs.

This host's ioBroker name is its container hostname (for example, set
`hostname: iobroker-sml` in Compose). The reconciler matches that name against
the instance host assignments; you can override it with `IOB_HOSTNAME` if
needed. In a standalone install every instance is assigned to the single host,
so this filtering is a no-op.

## Removed variables

The following variables are **no longer part of the environment variable set**
and are ignored by the image:

| Removed variable | Replacement / how UID/GID is now controlled                                                         |
| ---------------- | --------------------------------------------------------------------------------------------------- |
| `SETUID`         | Removed. The runtime UID is controlled by the container runtime's `runAsUser` / `--user` override.  |
| `SETGID`         | Removed. The runtime GID is controlled by the container runtime's `runAsGroup` / `--user` override. |
| `IOB_UID`        | Removed. A non-root entrypoint cannot set its own UID; use `runAsUser` / `--user`.                  |
| `IOB_GID`        | Removed. A non-root entrypoint cannot set its own GID; use `runAsGroup` / `--user`.                 |

`SETUID` and `SETGID` were used by older reference images to select the runtime
UID/GID. In the rootless image, user/group selection is handled entirely by the
container runtime's native user-override mechanism (`runAsUser` / `runAsGroup`
on Kubernetes, `--user` on Docker/Podman), so `SETUID`, `SETGID`, `IOB_UID`, and
`IOB_GID` have all been dropped — a non-root entrypoint cannot set its own
UID/GID, so an in-image variable for it would be misleading.
