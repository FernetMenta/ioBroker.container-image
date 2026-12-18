# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

<!--
    Placeholder for the next version (at the beginning of the line):
    ## [WORK IN PROGRESS]
-->

## [8.0.2.0] 18.12.2026

### Added
- Backups encrypted with a public key (`iobroker backup keygen`) can be restored
  through the `restore/` folder. The private key comes from a file named by the
  new `IOB_BACKUP_KEY_FILE` (use a Podman or Kubernetes secret). It takes
  precedence over `IOB_BACKUP_PASSWORD_FILE` when both are set. See
  `docs/restore-backup.md`.
## [8.0.0.1] 10.12.2026

### Added
- Encrypted backups (`*.tar.gz.enc`, from `iobroker backup --encrypt`, js-controller
  commit 86bf118) can be restored through the `restore/` folder. The password comes
  from a file named by the new `IOB_BACKUP_PASSWORD_FILE` (use a Podman or
  Kubernetes secret). An encrypted backup without a readable, non-empty password
  file stops the start with a clear error. See `docs/restore-backup.md`.

## [8.0.0.0] 10.12.2026

### Fixed
- With js-controller 8, a missing admin recorded as installed from a pinned
  source below 8.3.25 (for example `iobroker.admin@8.3.15` after upgrading from
  7.x and resetting the `node_modules` volume) is no longer reinstalled at that
  old version; the newest compatible admin >= 8.3.25 is installed instead.
  
### Changed
- The container no longer starts js-controller when a mounted `node_modules`
  volume contains a different js-controller version than the image was built
  with (upgrade or downgrade), instead of silently running the old controller.
  It does not exit, so a restart policy does not cause a restart loop: it logs
  an error naming both versions and the commands to reset the volume (repeated
  every 5 minutes), then stays up idle and reports unhealthy. Set
  `IOB_ALLOW_CONTROLLER_VERSION_MISMATCH=true` to start anyway (see
  Troubleshooting-only variables). `healthcheck.sh` reports the idle state as
  unhealthy at once with the reason. Images without a version record, empty
  volumes and setups without a `node_modules` volume are unaffected.

### Added

- Pre-release js-controller versions can be published as dev images by pushing
  e.g. `8.0.0-beta.0-dev-r1` (pinned exactly). They are dev-only: pre-release
  `-r<n>` tags are rejected, and they never move `latest`/`<version>` or
  trigger release-promote / base-refresh.
- With js-controller 8 or newer (pre-releases included), the admin bootstrap
  installs admin 8.3.25 or newer. Older admin versions show 0 updates, because
  js-controller 8 moved the repository content out of `system.repositories`.
  Applies to fresh installs and to admin reinstalled after a `node_modules`
  volume reset. Controllers below 8 are unchanged.

## [7.2.5.4] 24.11.2026

### Added

- New `IOB_CONTAINER_DOCS_URL` environment variable (default
  `https://github.com/FernetMenta/ioBroker.container-image/blob/main/docs/upgrading.md`),
  baked into the image and resolved by the defaults layer. admin reads it to
  render the documentation link in its upgrading hints — this image has no in-UI
  js-controller upgrade button, so the hint points at the image's own upgrade
  docs. Override it to pin a tag or point at a mirror. See
  `docs/environment-variables.md`.
- Native-module preflight in startup reconciliation. Every start now verifies that
  native `.node` binaries load under the running Node (the image cannot rebuild
  adapter-owned natives after a Node-major upgrade), attributes failures to the
  depending adapters, and applies `IOB_ADAPTER_INSTALL_FAILURE_POLICY` (warn or
  block unhealthy). The warning repeats until fixed. Opt out with
  `IOB_NATIVE_PREFLIGHT=false`. See `docs/environment-variables.md`.
- New networking guide, `docs/networking.md`. It explains why adapters that use
  multicast or broadcast discovery (mDNS, SSDP/UPnP, UDP discovery) need the
  container on the host network or a macvlan network, with setup instructions,
  macvlan limitations, multihost notes, and troubleshooting. It is linked from
  the README and the other docs, and `docs/examples/docker-compose-master.yml`
  now serves as the macvlan example.

### Changed

- `docs/upgrading.md`: the optional `node_modules` volume is a named volume, not
  a bind mount, so the upgrade instructions now tell you to delete and recreate
  it with `docker volume rm node_modules` (recreated empty on next start) instead
  of emptying a host directory.

## [7.2.5.3] 30.10.2026

### Added

- An in-container **health watchdog** (`scripts/health-watchdog.sh`, started in
  the background by the entrypoint) now runs `healthcheck.sh` on a schedule and
  restarts the container on sustained unhealthy. It exists because under
  `podman kube play` the runtime does **not** schedule the image `HEALTHCHECK`
  (`podman inspect` shows `State.Health` as `null` and `podman healthcheck run`
  errors "has no defined healthcheck"), so the Dockerfile `--retries=3` budget is
  inert and nothing reacts to an unhealthy container in that deployment. The
  watchdog runs the existing `healthcheck.sh` every `IOB_WATCHDOG_INTERVAL`
  seconds (default `30`) and, after `IOB_WATCHDOG_THRESHOLD` **consecutive**
  unhealthy results (default `3`, ~90s — aligned with js-controller's own ~90s
  database give-up), sends the controller a single `SIGTERM` so it shuts down
  gracefully, the pod exits, and systemd's quadlet `Restart=always` restarts it.
  A single healthy result resets the count; it fires at most once (latches, no
  signal spam) and exits quietly on a deliberate stop so it never fights
  `systemctl stop`. Because it only branches on `healthcheck.sh`'s exit code, it
  inherits the startup-grace / live-reconcile tolerance for free (the healthcheck
  returns `starting` during boot/reconcile, so the watchdog never restarts then).
  If the controller does not exit within `IOB_WATCHDOG_KILL_GRACE` seconds of the
  `SIGTERM` (e.g. an event-loop hang), the watchdog escalates to a single
  `SIGKILL` so the pod is torn down and restarted even in that case. Watchdog
  **issues** (unhealthy cycles with the healthcheck's reason, and the restart
  decision/escalation) are additionally written to a dedicated, restart-surviving
  log file, `IOB_WATCHDOG_LOG_FILE` (default
  `${IOB_LOG_DIR:-/opt/iobroker/log}/health-watchdog.log`, on the bind-mounted log
  volume); healthy cycles are not logged, so the file stays empty apart from a
  startup `started` note until something goes wrong and survives the restart it
  records. All watchdog output also goes to stderr/journald.
  Disable it entirely with `IOB_HEALTHCHECK_WATCHDOG=false` (default enabled),
  for example to let the orchestrator run `/opt/scripts/healthcheck.sh` instead.
  The pure consecutive-count/
  debounce logic lives in `lib/watchdog-state.js` and is covered by
  `test/watchdog-state.test.js` and `test/watchdog-state.property.test.js`; the
  shell wiring (loop, single SIGTERM, reset, knob fallback) is covered by
  `test/smoke/health-watchdog.sh`. See
  [environment-variables.md](docs/environment-variables.md) ("Container health").

### Fixed

- Pushing a release-signal tag (e.g. `7.2.5.2`) no longer also cuts a new
  release revision for the previous version (e.g. `7.2.2-r<n>`). The
  `release-promote` workflow now creates a release tag only for the version the
  signal refers to. A manual `release-promote` run takes a required `version`
  input. The scheduled base-refresh still maintains the latest 2 versions.

### Removed

- The Dockerfile `HEALTHCHECK` instruction. `podman kube play` and Kubernetes
  ignore it, and under `docker run` / `podman run` it would run the healthcheck a
  second time alongside the built-in watchdog. The image now enforces its own
  health through the watchdog (enabled by default). To have the orchestrator do
  the health checking instead, set `IOB_HEALTHCHECK_WATCHDOG=false` and point
  `--health-cmd`, a compose `healthcheck:`, or a Kubernetes `exec` probe at
  `/opt/scripts/healthcheck.sh`.

## [7.2.2.4] 07.10.2026

### Added

- The image now ships the jemalloc allocator (`libjemalloc2`) and
  `LD_PRELOAD`s it into the js-controller `node` process (and its adapter
  children) **by default**, as an opt-out via `IOB_USE_JEMALLOC=false`. A
  long-running controller churns short-lived `Buffer`/`ArrayBuffer`
  allocations; glibc's default `malloc` retains freed arenas and returns them to
  the OS poorly, so RSS ratchets upward over days even though V8's heap stays
  flat (allocator retention, not a leak — `heapUsed` constant while RSS climbs).
  jemalloc returns freed pages to the OS aggressively, flattening that growth.
  The library path is architecture-specific, so the entrypoint discovers it via
  `ldconfig` rather than hardcoding a path (keeping multi-arch correct), and
  falls back cleanly if it is missing. A complementary knob
  `IOB_MALLOC_ARENA_MAX` (default `2`) caps glibc's arena count for the cases
  jemalloc does not cover and when it is disabled. The runtime verification gate
  now also asserts `libjemalloc2` is present. See
  [environment-variables.md](docs/environment-variables.md) ("Allocator memory
  retention").
- On **Node 24**, the js-controller `node` process now starts with the V8 flag
  `--scavenger-max-new-space-capacity-mb=8` to work around a Node 24 memory
  regression ([nodejs/node#61967](https://github.com/nodejs/node/issues/61967)).
  Node 24's V8 raised the default new-space (scavenger) capacity from 8 to 32 MB,
  which lets a 64 MB external-memory soft limit be reached before the cheap young
  Scavenge fires — turning routine short-lived Buffer/ArrayBuffer churn into
  frequent Mark-Compacts and inflating RSS. Pinning the capacity back to 8 MB
  restores the pre-24 memory profile. This is a V8 flag, so it is placed on the
  `node` command line (it does not take effect via `NODE_OPTIONS`). The default
  is **version-gated**: the flag exists only on Node 24's V8 (introduced in V8
  13.6, removed in V8 14.1+), so the entrypoint applies it only when the running
  Node major is 24 and leaves it empty on other majors — passing it on Node 26+
  would make `node` exit with an unknown-flag error. The value is overridable via
  the new `IOB_NODE_OPTIONS` environment variable (set empty to pass no extra
  flags, or set your own flags, used verbatim on any Node major). See
  [environment-variables.md](docs/environment-variables.md) for the full
  explanation and the Node 26 note.

### Fixed

- Native modules that ship IN the image (js-controller's `diskusage` and
  `unix-dgram`) are now repaired correctly after a Node-major upgrade. These are
  source-only NAN addons bound to the Node ABI, and the slim runtime image has
  no compiler, so a Node 22 → 24 upgrade (ABI 127 → 137) that reuses the
  persisted `node_modules` volume left `unix-dgram` with no loadable binary. It
  has no JS fallback (it backs `winston-syslog`), so it threw on load. The build
  stage now stashes pristine, correct-ABI copies of these modules under
  `/opt/iobroker-native-seed` (outside the `node_modules` volume mount, so a
  mounted volume cannot shadow them), and on an ABI mismatch the reconciler
  OVERLAYS those binaries onto the volume — a copy, not a compile — then verifies
  they actually load before advancing the ABI marker. This replaces the previous
  `npm rebuild`, which could not work without a toolchain and would fail startup.
- `scripts/heal-node-modules.sh` now runs its `npm install` with
  `--ignore-scripts`. Without it, npm attempted a native (node-gyp) build of
  source-only modules on the toolchain-free runtime image; that build failed and
  npm then pruned the package, DELETING a previously-working `.node` binary. Heal
  is scoped to materializing missing hoisted JS dependencies only; native-module
  ABI repair is owned by the reconciler.
- The ABI marker (`node_modules/.node-abi`) is now advanced only after the
  image's native modules are verified to load under the running Node, so a stale
  or missing binary can no longer be silently masked by a marker that claims the
  new ABI.
- Native-module repair is now triggered by TWO independent signals, so an
  ALREADY-corrupted volume is detected and healed on the next start — not just a
  future ABI change. In addition to the classic ABI-marker mismatch, the
  reconciler now probes whether the image's seeded native modules actually
  `require()`; if a seeded module fails to load while the marker nonetheless
  matches the running ABI (exactly the state a pre-fix upgrade left behind), it
  schedules the overlay repair anyway. This means upgrading a broken container to
  the fixed image self-heals with no manual volume recreation.
- An ABI mismatch can now be repaired fully offline (via the local native seed),
  not only when the npm registry is reachable.
- Native-module detection (`native_modules()` and the build-stage seed step) now
  finds compiled addons at their real depth (`<pkg>/build/Release/*.node`) and
  handles scoped packages; the previous depth limit silently matched nothing.

### Changed

- An ABI mismatch that cannot be repaired no longer fails startup: uncovered or
  uncompilable native modules (e.g. optional/fallback adapter natives) are logged
  as warnings and the container still starts, consistent with the warn-and-start
  policy.
- Dropped the no-op `--build-from-source` flag from the build-stage
  `npm rebuild` (npm does not recognize it and only emitted an "Unknown cli
  config" warning).
- The image now sets `IOB_NO_SETCAP=true` by default. On a Node version change
  js-controller otherwise runs `sudo setcap … /usr/local/bin/node`, which cannot
  succeed in this rootless image ("sudo: a password is required"). Because the
  controller writes the detected Node version back AFTER that call in the same
  try block, the failure skipped the write-back, so `system.host.<host>
.nodeVersion` stayed stale and the controller re-detected a "version change" —
  re-attempting setcap and logging the warning — on EVERY start. Skipping setcap
  (which is intentionally incompatible with the image's no-file-capability
  rootless model; NET_BIND_SERVICE / NET_RAW are delivered as runtime ambient
  caps instead) both silences the recurring warning and lets the version
  write-back complete. Override with `-e IOB_NO_SETCAP=false` for rootful runs.

## [7.2.2.3] 30.09.2026

### Changed

- bump node major to 24
- bump node in github action to 24

## [7.2.2.2] 26.09.2026

### Added

- Image version tag is baked into the image and logged out with the banner on entrypoint.
- Backups can now be restored at container startup. Because `iobroker restore`
  requires a stopped js-controller (and stopping it terminates the container),
  the entrypoint performs the restore during startup: if a `restore/` folder
  with a single backup archive is present in the Data_Volume, it runs
  `iobroker restore` before js-controller starts, logs the full CLI transcript
  to `log/restore.log`, deletes the `restore/` folder on success, and refuses to
  start on any error (leaving the folder in place for inspection). It runs after
  the init phase and before database configuration, so it also works on a fresh
  container with no prior data — allowing a backup to be restored onto a new
  system. See [docs/restore-backup.md](docs/restore-backup.md).
- Example rootful Podman `kube play` manifest
  ([docs/examples/iobroker-podman-kube.yaml](docs/examples/iobroker-podman-kube.yaml)),
  including macvlan networking and PVC-backed volumes. It documents that rootful
  Podman is required for setups like macvlan and that, under rootful Podman, the
  container uid/gid map directly to the host so `runAsUser: 1000` selects a
  non-root runtime user.

### Changed

- Corrected the run examples for the rootless vs. rootful distinction. The
  README quick start now shows that `--user $(id -u):$(id -g)` applies to
  **rootful** Docker/Podman (where the container uid maps directly to the host),
  while under **rootless** Podman the default user is already unprivileged: use
  named volumes with the default user, or run as `--user 0:0` for bind mounts
  (container uid 0 maps to your host user), and avoid `--userns=keep-id` (it
  forces a slow one-time image-layer remap on first start). The backup restore
  guide ([docs/restore-backup.md](docs/restore-backup.md)) gained a matching
  rootless-Podman ownership note. The README also documents an advanced
  alternative for rootless Podman: keep the default non-root user (uid 1000) and
  grant its mapped host subuid access to volumes/bind mounts via POSIX ACLs
  (`setfacl`), avoiding container uid 0 entirely.

## [7.2.2.1] 15.09.2026

### Added

- The `build-publish` workflow now posts a Slack notification when a new
  container image is published to GHCR. After the multi-arch manifest push
  succeeds, the `publish` job posts a message with the published image
  reference and the workflow run URL to a Slack channel via an incoming webhook
  (`SLACK_WEBHOOK_URL` repository secret).
- Pushing a plain `<version>` release-signal tag (e.g. `7.2.3`) now also creates
  a matching GitHub Release. The `release-promote` workflow creates the release
  for the signal tag, drawing its notes from the corresponding `## [<version>]`
  CHANGELOG section (falling back to auto-generated notes when absent). The
  per-revision `<version>-r<n>` image tags do NOT each create a release, so a
  GitHub Release stays in sync with the CHANGELOG.

### Changed

- Build-only tooling is now separated from the runtime files. The local build
  path and CI helper scripts (`build-local.sh`, `check-base-refresh.sh`,
  `plan-release-tags.sh`) moved from `scripts/` to `build/scripts/`, and their
  build-time decision modules (`build-config.js`, `node-major.js`) moved from
  `lib/` to `build/lib/`. The Dockerfile's `COPY scripts/` / `COPY lib/` now
  bring only runtime files into the image, so build-only code is no longer
  shipped in the runtime image. References in `package.json`, the CI workflows,
  the tests, and the documentation were updated accordingly.

### Fixed

- A fresh container now actually comes up with a working Admin UI. On an empty
  Data_Volume the `admin` bootstrap was lost between the entrypoint's two
  reconcile passes: the init pass runs `iobroker setup first` (which POPULATES
  the volume), and the install pass — where adapters are actually installed —
  then saw a non-empty volume, recomputed "fresh install" as false, and dropped
  the `admin` seed (`desiredAdapters=0`, no install). The fresh-install signal is
  now carried across the passes with a `.iob-fresh-install` marker written by the
  init pass and consumed (then cleared) by the install pass, so `admin` is seeded
  and installed on first run and never re-seeded on a routine restart.
- The fresh-install bootstrap now also CREATES the `admin.0` instance, not just
  the admin code. Reconciliation installs adapter code only (the desired set is
  normally derived from instances that already exist), so on a brand-new
  container admin had code but no instance — js-controller started with nothing
  to run, nothing bound the Admin UI port, and the container appeared to hang
  after "starting js-controller". A fresh install now runs
  `iobroker add admin 0 --enabled` after the code is present (idempotent: skipped
  when an admin instance already exists; non-fatal: a failure warns and still
  starts js-controller rather than crash-looping). Covered by
  `test/smoke/fresh-install-admin-bootstrap.sh`.
- `js-controller` is no longer miscounted as an installed adapter. The controller
  ships in the image as `node_modules/iobroker.js-controller`, which matched the
  `iobroker.*` adapter glob, so a freshly built image reported a phantom
  `installedAdapters=1`. It is the runtime core, not an adapter (and never
  appears in the desired set, which is derived from adapter instances), so it is
  now excluded from the installed-adapter set. Covered by
  `test/smoke/installed-adapters-complete.sh`.

## [7.2.2] 13.09.2026

### Added

- Startup now **self-heals the `node_modules` dependency tree**. Adapters depend
  on shared libraries npm hoists to the top of `node_modules` (e.g. `express`,
  `@iobroker/adapter-core`, `http-mitm-proxy`). A tree left incomplete by an
  earlier prune — the adapter directory present but a hoisted dependency gone —
  makes the adapter crash at runtime with `Cannot find module '<dep>'` even
  though reconciliation sees the adapter as installed and does nothing. After
  restoring `package.json` (and before the reconcile passes / js-controller
  start, where there is no concurrent writer), the entrypoint now runs one
  `npm install` against the complete manifest to materialize any missing
  dependency. It prunes nothing (the manifest is the full set) and is a fast
  no-op when the tree is already consistent; the first run after damage may take
  several minutes and logs that it is in progress. Disable with
  `IOB_HEAL_NODE_MODULES=false`; bound it with `IOB_HEAL_TIMEOUT` (default
  1800s). See `scripts/heal-node-modules.sh`, covered by
  `test/smoke/heal-node-modules.sh`.

### Fixed

- Container **recreate** no longer prunes the persisted adapters out of
  `node_modules`. `node_modules` is a persistent volume but `/opt/iobroker/
package.json` is not — it lives in the container layer. js-controller and
  adapters (e.g. the javascript adapter installing script modules) grow
  `package.json`'s dependency list at runtime to match the installed adapters. A
  `docker restart` keeps the same layer, so that grown manifest survives and
  stays in sync with the volume. A `docker compose up`/recreate starts a FRESH
  layer, resetting `package.json` to the image baseline (only
  `iobroker.js-controller`) while the volume still holds every adapter — out of
  sync, so the next `npm install` (reconcile OR a runtime adapter install) treats
  every adapter as extraneous and PRUNES it, collapsing `node_modules` and
  forcing a full reinstall (the "broken admin / reinstall all adapters only after
  a recreate, never after a restart" symptom). A byte-for-byte SNAPSHOT of
  `package.json` is now kept inside the persistent `node_modules` volume
  (`.iob-package.json`) and copied over the reset file on every start BEFORE any
  npm/reconcile runs, re-syncing it with the volume so nothing prunes. The
  snapshot is kept current by a lightweight background watcher that copies
  `package.json` to it whenever its content changes at runtime (an adapter
  installed via admin, a javascript-adapter module install, a js-controller
  rewrite), so the next recreate restores the real manifest — including adapters
  added after the last start. The snapshot is captured VERBATIM rather than
  reconstructed from `node_modules`: dependency specs are heterogeneous
  (`github:`, `npm:` aliases, ranges, pinned, vendor renames) and cannot be
  reliably rebuilt by inspecting the installed tree. No extra volume is required;
  the watcher poll interval is `IOB_PKG_WATCH_INTERVAL` (default 10s, `0`
  disables it). See `scripts/persist-package-json.sh`, covered by
  `test/smoke/persist-package-json.sh`.
- Reconciliation now detects and repairs a **present-but-incomplete** adapter
  install instead of trusting bare directory presence. An interrupted
  `npm install`, an npm prune that stripped a package's files, or a truncated
  copy can leave `node_modules/iobroker.<name>` in place while its contents are
  incomplete. The old "is the directory there?" check counted such a tree as
  installed, so reconciliation SKIPPED it and js-controller crashed at runtime
  on the missing files — most visibly `iobroker.admin` whose built UI directory
  `adminWww/` was gone, throwing
  `ENOENT ... scandir '.../iobroker.admin/adminWww'` on every request while
  reconcile reported "no actions". An adapter now counts as installed only when
  its package is COMPLETE (`package.json` readable AND the entry point its
  `main` field declares, default `main.js`, exists on disk); an incomplete tree
  is treated as missing so the planner reinstalls it. The install path also
  `rm -rf`s a present-but-incomplete directory before `iobroker install` /
  `iobroker url`, because npm would otherwise see the requested version as
  already satisfied and short-circuit to "up to date" WITHOUT re-extracting the
  tarball — so a reinstall now actually repairs the tree rather than leaving it
  broken. Covered by `test/smoke/installed-adapters-complete.sh`.
- Multihost master install phase no longer floods the log with `Objects DB is not
allowed to start in the current Multihost environment` and
  `connect ECONNREFUSED 127.0.0.1:9001`. On a master, `multihostService.enabled`
  is `true`, and whenever two of the pre-controller install-time transient jsonl
  servers briefly overlapped, js-controller's multihost guard rejected the second
  one as an unhandled rejection and tore the connection down, spewing
  `ECONNREFUSED` until the attempt timed out (the install was retried and usually
  succeeded, but the start looked alarming and lost minutes). The install-phase
  DB isolation now also sets `multihostService.enabled` to `false` for the
  duration of the install phase (restored before js-controller starts, with the
  `multihostService.role` marker left intact), so each transient server is a
  plain standalone jsonl server: the guard never fires and servers tear down
  cleanly, which also shrinks the residual file-lock race window. Restored even
  on failure or a mid-install kill, so a master is never left with multihost
  disabled. See
  [docs/environment-variables.md](docs/environment-variables.md#multihost-master-slave-isolation-during-startup).

### Added

- The `ping` adapter's system `ping` binary now ships in the image
  (`iputils-ping` added to the runtime package set). The slim base image does
  not include it, so the adapter previously failed with a missing binary.
  Consistent with the rootless-first design, the image does **not**
  `setcap cap_net_raw+ep /bin/ping` (the effective bit would make the kernel
  refuse to exec `ping` in a fully-rootless container). ICMP therefore still
  requires the runtime to grant `NET_RAW` (ambient) or the host to enable the
  `net.ipv4.ping_group_range` sysctl. See
  [docs/rootless-capabilities.md](docs/rootless-capabilities.md#functions-that-require-explicitly-granted-runtime-capabilities-req-75).
- Multihost master keeps a running slave OUT during startup. Adapter installs run
  before js-controller, and on a master the objects/states jsonl DB is served on
  the network; a connected slave holds the transient install-time DB servers
  open, causing `Failed to lock DB file` errors that no retry can win (the start
  hangs). The entrypoint now temporarily binds the objects/states DB to
  `127.0.0.1` for the install phase and restores the original host before
  starting js-controller, so a slave cannot interfere during startup. Isolation
  is driven by the persisted multihost **role** (`multihostService.enabled`), not
  by inspecting the current host: it applies unconditionally on a master (even if
  the host already reads loopback) and is a no-op for a slave (whose DB points at
  the remote master) or a standalone. The rewrite is restored even on failure or
  a mid-install kill, so a master is never left stuck on loopback. See
  [docs/environment-variables.md](docs/environment-variables.md#multihost-master-slave-isolation-during-startup).
- `IOB_INSTALL_TIMEOUT` (default `900`s) bounds a single adapter install attempt
  so a hung `iobroker install`/`iobroker url` is aborted and retried instead of
  freezing the whole start; `0` disables it.
- `IOB_LIST_TIMEOUT` (default `120`s) bounds the `iobroker` observation queries
  (`list instances` and the per-adapter `object get` that reads `installedFrom`),
  so a stuck database cannot hang the observation phase.
- `IOB_INSTALL_SETTLE` (default `2`s) paces the pre-controller install phase:
  after each successful adapter install the next one waits briefly so the
  transient jsonl database server the previous call started can release its
  `objects.jsonl`/`states.jsonl` lock before the next call opens the file. `0`
  disables it.
- Persistent reconcile log with an end-of-run summary. Startup reconciliation
  now mirrors its output to `reconcile.log` and appends a summary block naming
  the phase, outcome, elapsed time, the observation snapshot, each executed
  action's result, and the install tallies. The log lives in the Log_Volume
  (`/opt/iobroker/log`) next to ioBroker's other logs (override with
  `IOB_RECONCILE_LOG`). Both reconcile passes of a start (init and install) are
  written to the same file in order. Because reconciliation runs before
  js-controller and can hang or be killed mid-run, the log is written on
  success, on a fatal block, and on interruption (`outcome: incomplete`), making
  a stuck or failed start diagnosable after the fact. See
  [docs/environment-variables.md](docs/environment-variables.md#reconcile-log).
- `IOB_ADAPTER_INSTALL_FAILURE_POLICY` to control what happens when an adapter's
  code cannot be (re)installed during startup reconciliation: `strict` (any
  failure fatal), `tolerate-no-instance` (default — fatal only if the adapter
  has an enabled instance on this host), or `tolerate-all` (never fatal). A
  fatal failure does not exit the container (which the restart policy would turn
  into a crash loop); instead the container is held running in an unhealthy
  state with a clear `FATAL` log naming the offending adapter(s), so the
  healthcheck reports unhealthy while `SIGTERM` still stops it cleanly. See
  [docs/environment-variables.md](docs/environment-variables.md#adapter-install-failure-policy).

### Fixed

- Startup no longer hangs indefinitely when an adapter install stalls. Each
  install attempt is now bounded by `IOB_INSTALL_TIMEOUT`; a stalled attempt is
  aborted and retried (bounded by the existing lock-retry count) instead of
  freezing the start until a manual container restart. This addresses the case
  where a transient install-time DB server blocked forever waiting on a file
  lock held by a connected slave.
- The install-failure policy no longer silently tolerates a failure it cannot
  classify. `tolerate-no-instance` decides based on whether an adapter has an
  enabled instance on this host, read from `iobroker list instances`. If that
  query fails or times out, the enabled set is now treated as **indeterminate**
  and the failure is treated as fatal (fail safe) rather than tolerated — so a
  contended database can no longer mask a real problem (e.g. an adapter with a
  running instance whose install failed). Previously a failed query produced an
  empty set indistinguishable from "no enabled instances," wrongly tolerating
  such failures.
- The pre-controller install phase no longer hangs on the jsonl "Failed to lock
  DB file" race. With js-controller not yet running, each `iobroker install`/
  `iobroker url` call runs its own transient jsonl database server that locks
  `objects.jsonl`/`states.jsonl` and releases the lock slightly **after** the
  process exits; running the next install immediately raced that lagging release
  and could fail to acquire the lock or hang the whole start (observed on a
  master's first migration start). Successful installs are now paced by
  `IOB_INSTALL_SETTLE` (default `2`s) so each server fully releases before the
  next call opens the file. The retry (now also covering transient connection
  drops seen on the jsonl backend when a sibling transient server is momentarily
  not listening: `Connection is closed` / `ECONNRESET` / `ECONNREFUSED` /
  `ETIMEDOUT`) remains as a residual safety net; genuine failures still surface
  immediately (a Redis backend was not tested, but its `NOAUTH`/`WRONGPASS` auth
  errors are deliberately excluded from the retry). The per-adapter `object get`
  that reads `installedFrom` is now bounded by `IOB_LIST_TIMEOUT` too, so a
  lock-stuck lookup can no longer hang the phase before the retry logic is even
  reached.
- Startup reconciliation now installs each adapter from the source it was
  originally installed from (`common.installedFrom`): repository adapters via
  `iobroker install <name>`, and non-repository adapters (GitHub tarball, custom
  URL, npm spec, or a package not in the active repo) via `iobroker url
<source>`. Previously every adapter was installed by name against the default
  repository, so a non-repository adapter failed with "Unknown packet name" and
  aborted the whole startup. A single adapter that still cannot be installed is
  now skipped with a warning instead of preventing the host from starting.
- Multihost role is applied by patching `iobroker.json`
  (`multihostService.enabled`) instead of running `iobroker multihost
enable/disable` during early startup. That CLI connects to the objects/states
  database, which is not serving yet at that point (js-controller starts later),
  so `IOB_MULTIHOST=master` failed with `ECONNREFUSED` on the database port.
- Startup no longer hangs in the reconcile init phase. The init pass gathered
  every observation up front, including `iobroker list instances` (which needs
  the objects/states database) and `npm ping`, before running its only action
  (`iobroker setup first` on an empty volume). Because the database is not
  configured or served yet at that point, `iobroker list instances` could block
  indefinitely, hanging the whole start right after "running reconciliation
  (init phase)". The init pass now computes only the filesystem emptiness check
  it actually needs; the database/registry observations run only in the install
  pass, where they are used and the database is available.

## [0.1.0] - Work in progress

Initial release of the rootless, multi-architecture ioBroker container image — a
revamp of [buanet/ioBroker.docker](https://github.com/buanet/ioBroker.docker).

### Added

- Slim, multi-stage container image built on the official Node.js 22 LTS base.
  The build toolchain and `-dev` headers used to compile ioBroker's native
  modules stay in the build stage and never reach the shipped runtime image.
- Rootless operation as a non-root user (uid/gid 1000), with arbitrary-UID
  (OpenShift-style) support via GID 0 group-writable data directories.
- Multi-architecture publishing as a single manifest for `linux/amd64` and
  `linux/arm64` to `ghcr.io/fernetmenta/iobroker`.
- Reconciliation-based startup: the Data_Volume is the source of truth for the
  installed adapter set; a fresh Data_Volume is initialized on first run and the
  admin adapter is bootstrapped so a new container comes up with a working setup
  UI. Offline start is supported when a persisted `node_modules` volume is
  present.
- Persistence layout with declared volumes for `iobroker-data`, `log`, and the
  optional `node_modules` (adapter code across upgrades).
- Objects/states database backend and multihost configuration via `IOB_*`
  environment variables (networked jsonl or Redis; multihost does not require
  Redis).
- Upgrade-tolerant `HEALTHCHECK` (also usable as Kubernetes liveness/readiness
  probes) with configurable startup grace and upgrade tolerance windows.
- `tini` as PID 1 for signal forwarding and zombie reaping.
- Local build path (`scripts/build-local.sh`) that mirrors CI, reading the Node
  major and Debian codename build knobs from `package.json`.
- Optional `CONTAINER_ENGINE` override for the local build script (`docker`
  default; `podman` selectable — see documentation for the buildah/heredoc
  limitation).
- Documentation: environment variable reference, rootless capabilities and
  limitations, volumes/persistence/multihost, and local build instructions.
- MIT license.

### Changed

- The Node binary is shipped with **no file capabilities**. The previous
  `setcap cap_net_bind_service,cap_net_raw+ep` was removed because its effective
  bit makes the kernel refuse to execute `node` in a fully-rootless container
  (for example rootless Podman with no allowed capabilities), which prevented
  startup. Privileged ports and raw sockets are now handled at the runtime layer
  (ambient capability, the `net.ipv4.ip_unprivileged_port_start` sysctl, or port
  mapping / reverse proxy).

### Removed

- The `SETUID`, `SETGID`, `IOB_UID`, and `IOB_GID` environment variables. The
  runtime user and group are selected exclusively by the container runtime
  (`--user` on Docker/Podman, `runAsUser` / `runAsGroup` / `fsGroup` on
  Kubernetes); a non-root entrypoint cannot change its own UID/GID.

[Unreleased]: https://github.com/FernetMenta/ioBroker.container-image/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/FernetMenta/ioBroker.container-image/releases/tag/v0.1.0
