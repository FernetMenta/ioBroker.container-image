#!/usr/bin/env bash
# reconcile.sh - thin shell glue for the reconciliation planner (design §5).
#
# Aligns the installed adapter code (`/opt/iobroker/node_modules`) with the set
# of adapters recorded in the Data_Volume, which is the source of truth
# (Req 8.5). This script performs ONLY the thin, side-effecting parts of
# reconciliation:
#
#   1. observe the environment (is the Data_Volume empty? is node_modules a
#      mount? is the adapter registry reachable? is there a Node ABI mismatch
#      against the persisted native modules?),
#   2. hand those observations to the pure planner `planReconciliation` in
#      `lib/reconcile-plan.js`, and
#   3. execute the ordered actions the planner returns.
#
# All decision logic (which branch to take, what to install, when to warn vs
# rebuild) lives in the pure module so it can be property-tested without a
# container. This mirrors the pattern of `scripts/ensure-npmrc.sh`, which drives
# `lib/npmrc.js` the same way (observe -> plan -> act).
#
# The actions map to the reconciliation flow diagram / pseudocode in design §5:
#   init-default-config  -> `iobroker setup first`          (empty Data_Volume; Req 8.6)
#   install-missing      -> `iobroker install <adapter>` for bare repo adapters,
#                            or `iobroker url <source>` for adapters recorded with
#                            a non-repo / pinned source (GitHub, URL, or a
#                            beta/"latest"-repo spec like iobroker.nut2@latest)
#                            (install desired adapter CODE not present, without
#                            creating instances; Req 8.9/8.10)
#   npm-rebuild          -> `npm rebuild <module>...`   (ABI mismatch;        Req 8.12)
#   warn-and-start       -> log a clear warning and still start               (Req 8.11/8.13)
#
# Reconciliation MUST NEVER fail startup when the persisted modules are usable
# offline (Req 8.11), and MUST warn-and-still-start on an ABI mismatch that
# cannot be rebuilt (Req 8.13). Accordingly this script does not `exit` non-zero
# for those conditions; the planner marks them warn-and-start and the
# entrypoint proceeds to `exec` js-controller afterwards.
#
# Usage:
#   reconcile.sh
#
# Environment overrides (primarily for testing / non-default layouts):
#   IOB_ROOT                ioBroker install root (default /opt/iobroker)
#   IOB_DATA_DIR            Data_Volume dir       (default $IOB_ROOT/iobroker-data)
#   IOB_NODE_MODULES_DIR    node_modules dir      (default $IOB_ROOT/node_modules)
#   IOB_HOSTNAME            this host's ioBroker name used to filter which
#                           adapters (by instance host assignment) are installed
#                           here (default: the container hostname)
#   IOB_RECONCILE_DRY_RUN   when "true", log the actions instead of running
#                           iobroker/npm (used by tests and diagnostics)
#
# Exit codes:
#   0  reconciliation completed (including the warn-and-start fallback, which is
#      NOT a failure)
#   1  an install/rebuild command the planner required actually failed, or the
#      planner returned an unexpected action
set -euo pipefail

# Resolve this script's directory so we can locate the sibling lib/ module
# regardless of the working directory the entrypoint runs us from.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." >/dev/null 2>&1 && pwd)"
RECONCILE_MODULE="${REPO_ROOT}/lib/reconcile-plan.js"
PREFLIGHT_MODULE="${REPO_ROOT}/lib/native-preflight.js"
ADAPTER_COMPAT_MODULE="${REPO_ROOT}/lib/adapter-compat.js"
# Set to "false" to skip the native-module preflight (see below the plan loop).
IOB_NATIVE_PREFLIGHT="${IOB_NATIVE_PREFLIGHT:-true}"

IOB_ROOT="${IOB_ROOT:-/opt/iobroker}"
IOB_DATA_DIR="${IOB_DATA_DIR:-${IOB_ROOT}/iobroker-data}"
IOB_LOG_DIR="${IOB_LOG_DIR:-${IOB_ROOT}/log}"
IOB_NODE_MODULES_DIR="${IOB_NODE_MODULES_DIR:-${IOB_ROOT}/node_modules}"
IOB_RECONCILE_DRY_RUN="${IOB_RECONCILE_DRY_RUN:-false}"

# IOB_NATIVE_SEED_DIR holds the PRISTINE, image-compiled copies of the native
# modules that ship IN the image (js-controller's diskusage + unix-dgram). The
# Dockerfile stashes them here, OUTSIDE the node_modules VOLUME path, so they are
# never shadowed by a mounted volume and stay available after a Node-major
# upgrade. On an ABI mismatch the reconciler overlays these onto the persisted
# volume instead of trying to `npm rebuild` from source (impossible in the
# toolchain-free runtime image). The dir contains native-module dirs mirroring
# their node_modules layout plus a `.node-abi` recording the ABI they were built
# for. Overridable for tests. (Req 8.12)
IOB_NATIVE_SEED_DIR="${IOB_NATIVE_SEED_DIR:-/opt/iobroker-native-seed}"

# IOB_RECONCILE_PHASE selects which part of the plan to execute, so the
# entrypoint can split reconciliation around database configuration:
#   * "init"    run ONLY the init-default-config action (create iobroker.json +
#               local DB on an empty Data_Volume). This must happen BEFORE
#               configure-db patches iobroker.json to point at a multihost
#               master, because there must be a file to patch.
#   * "install" run everything EXCEPT init-default-config (desired-adapter query,
#               install-missing, npm-rebuild, warn-and-start). This runs AFTER
#               configure-db so the desired-adapter query (`iobroker list
#               instances`) reads the master's shared objects DB when configured,
#               not the throwaway local one.
#   * "all"     (default) run the whole plan in one pass — standalone behavior,
#               unchanged, and what tests exercise unless they override it.
IOB_RECONCILE_PHASE="${IOB_RECONCILE_PHASE:-all}"

# IOB_ADAPTER_INSTALL_FAILURE_POLICY controls what happens when an adapter's
# code cannot be (re)installed during the install phase (e.g. its recorded
# install source is a GitHub/URL/npm spec that is currently unavailable, renamed,
# or private). The desired set is derived from the instances recorded in the
# Data_Volume, so a failed install means "an adapter the config expects is
# missing its code". Policies:
#   * strict               Any failed install is fatal.
#   * tolerate-no-instance (default) Tolerate a failed install ONLY when the
#                          adapter has no ENABLED instance on this host; a failed
#                          install for an adapter that DOES have an enabled
#                          instance here is fatal (a running instance with no
#                          code is something the operator should notice).
#   * tolerate-all         Never fatal; warn and continue for every failure.
# "Fatal" here does NOT mean exit-and-crash-loop: the entrypoint's restart policy
# would just restart us into the same failure. Instead we BLOCK (hold the
# container up) after clearing the reconcile liveness markers so the healthcheck
# reports unhealthy — the problem is visible and actionable without thrashing.
IOB_ADAPTER_INSTALL_FAILURE_POLICY="${IOB_ADAPTER_INSTALL_FAILURE_POLICY:-tolerate-no-instance}"

# Reconcile liveness markers consumed by scripts/healthcheck.sh + lib/health-state.js.
# The entrypoint runs reconciliation BEFORE js-controller starts, so `iobroker
# status` fails for the whole reconcile phase. That phase has no meaningful upper
# time bound (slow link / slow SD card / many adapters), so instead of a fixed
# grace we publish a liveness signal the healthcheck can bound by STALL:
#   * IOB_RECONCILE_MARKER   present => a reconcile is in progress.
#   * IOB_RECONCILE_HEARTBEAT its mtime is advanced around every executed step;
#     while its age stays under Reconcile_Stall_Tolerance the healthcheck treats
#     reconcile as alive and tolerates the failing status check, for any total
#     duration. If the heartbeat goes stale, reconcile is stuck and the check
#     stops being tolerated.
# Both live in the Data_Volume (same dir the healthcheck defaults to) and are
# overridable for tests.
IOB_RECONCILE_MARKER="${IOB_RECONCILE_MARKER:-${IOB_DATA_DIR}/.iob-reconciling}"
IOB_RECONCILE_HEARTBEAT="${IOB_RECONCILE_HEARTBEAT:-${IOB_DATA_DIR}/.iob-reconcile-heartbeat}"

# Fresh-install handoff marker (init phase -> install phase).
#
# The fresh-install `admin` bootstrap must seed `admin` into the desired set so
# the install phase installs the setup UI on a brand-new container. But the
# entrypoint splits reconciliation into two passes around DB configuration:
# phase=init runs `iobroker setup first` (which POPULATES the Data_Volume), then
# phase=install runs install-missing. By the time the install pass runs, the
# Data_Volume is no longer empty, so `data_volume_empty()` returns false and the
# "empty volume" signal is gone — the pass that would install admin can no longer
# see that this was a fresh start. Recomputing emptiness per pass therefore drops
# the admin bootstrap in the two-phase flow (desiredAdapters=0, admin never
# installed).
#
# We bridge the two passes with a marker: the init pass, having observed the
# volume empty BEFORE `iobroker setup first` fills it, writes this marker; the
# install pass treats the marker as "this start was a fresh install" and seeds
# admin, then clears it so a normal restart does not re-seed. In a standalone
# `phase=all` run the in-memory `data_empty` still covers the same start, so the
# marker is only strictly required for the split flow but is written/cleared
# there too for consistency. Lives in the Data_Volume; overridable for tests.
IOB_FRESH_INSTALL_MARKER="${IOB_FRESH_INSTALL_MARKER:-${IOB_DATA_DIR}/.iob-fresh-install}"

# Persistent reconcile log + end-of-run summary. Everything the run logs to the
# container's stderr (visible via `docker logs`) is ALSO appended here with a
# timestamp, and the EXIT trap writes a summary block naming the phase, the
# observations, and each action's outcome. Because reconcile runs BEFORE
# js-controller and can hang or be killed mid-run, a persisted log is the only
# way to see how far a stuck/interrupted start got after the fact. It lives in
# the Log_Volume (a log belongs with the other logs, not among ioBroker's data),
# so it survives across container recreations; best-effort, a non-writable volume
# simply means we log to stderr only. Overridable for tests.
IOB_RECONCILE_LOG="${IOB_RECONCILE_LOG:-${IOB_LOG_DIR}/reconcile.log}"

# Wall-clock start of this run (epoch seconds) for the summary's elapsed line.
RECONCILE_START_EPOCH="$(date +%s 2>/dev/null || echo 0)"

# --- Summary accumulators ----------------------------------------------------
# These are appended to as the run progresses and rendered by write_summary()
# from the EXIT trap. Kept as newline-joined strings (bash 3-friendly, no
# associative arrays needed) so the summary works on the slim image's bash.
SUMMARY_OBSERVATIONS=""   # "key=value" observation facts
SUMMARY_ACTIONS=""        # "<action>: <outcome>" one per executed plan step
SUMMARY_INSTALL_OK=""     # adapter names installed successfully
SUMMARY_INSTALL_FAIL=""   # adapter names that failed to install
RECONCILE_OUTCOME="incomplete"  # set to ok/blocked/failed by the exit paths;
                                # left "incomplete" if we are killed mid-run.

# summary_add_observation / _action: append a line to the respective accumulator.
summary_add_observation() { SUMMARY_OBSERVATIONS+="${1}"$'\n'; }
summary_add_action()      { SUMMARY_ACTIONS+="${1}"$'\n'; }

# log_init: prepare the persistent log file. The entrypoint invokes reconcile
# TWICE per start (phase=init, then phase=install) around DB configuration, and
# both passes should appear in ONE reconcile.log for the start. So we TRUNCATE
# only at the first pass (phase init or all) and APPEND for the install pass,
# giving a single chronological log of the whole start rather than the install
# pass clobbering the init pass. A standalone `all` run truncates as before.
# Best-effort: if the file/dir is not writable we silently fall back to
# stderr-only logging (LOG_FILE_OK stays false) and never abort the run.
LOG_FILE_OK=false
log_init() {
  # Ensure the containing directory exists (the Data_Volume normally does).
  local dir
  dir="$(dirname -- "${IOB_RECONCILE_LOG}")"
  [[ -d "${dir}" ]] || mkdir -p -- "${dir}" 2>/dev/null || true

  local opened=false
  if [[ "${IOB_RECONCILE_PHASE}" == "install" ]]; then
    # Second pass of a two-pass start: append to the init pass's log. Fall back
    # to truncation if the file does not exist (install run without a prior init,
    # e.g. some tests) so we still produce a log.
    if [[ -f "${IOB_RECONCILE_LOG}" ]] && : >>"${IOB_RECONCILE_LOG}" 2>/dev/null; then
      opened=true
    elif : >"${IOB_RECONCILE_LOG}" 2>/dev/null; then
      opened=true
    fi
  else
    # First pass (init) or a standalone `all` run: start a fresh log.
    if : >"${IOB_RECONCILE_LOG}" 2>/dev/null; then
      opened=true
    fi
  fi
  [[ "${opened}" == "true" ]] && LOG_FILE_OK=true
}

# A short banner at the top of each pass so the two passes are visually separable
# in the single reconcile.log, and the reader can see which pass a summary
# belongs to. Written after log_init so it lands in the file too.
log_run_header() {
  log "----- reconcile run: phase=${IOB_RECONCILE_PHASE} pid=$$ $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '?') -----"
}

# log: emit to stderr (unchanged, for `docker logs`) AND append a timestamped
# copy to the persistent log file when it is writable. The stderr line keeps its
# familiar "reconcile: ..." prefix; the file line is prefixed with an ISO-ish
# timestamp so a reader can reconstruct timing (and spot where a hang occurred).
log() {
  echo "reconcile: $*" >&2
  if [[ "${LOG_FILE_OK}" == "true" ]]; then
    printf '%s reconcile: %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo '?')" "$*" \
      >>"${IOB_RECONCILE_LOG}" 2>/dev/null || true
  fi
}

# write_summary: render the end-of-run summary block to stderr and the log file.
# Invoked from the EXIT trap (see end_reconcile / block_unhealthy) so it runs on
# success, tolerated-failure, fatal-block, AND ordinary interruption. It reports
# the phase, outcome, elapsed time, the observation snapshot, and each executed
# action's outcome plus the install tallies, so a single glance at the tail of
# reconcile.log explains what this start did or where it got stuck.
write_summary() {
  local now elapsed
  now="$(date +%s 2>/dev/null || echo 0)"
  elapsed=$(( now - RECONCILE_START_EPOCH ))
  [[ "${elapsed}" -lt 0 ]] && elapsed=0

  # emit: write a single summary line to BOTH sinks (stderr + log file), without
  # the per-line timestamp the normal log() adds (the summary is a block).
  emit() {
    echo "reconcile: $*" >&2
    if [[ "${LOG_FILE_OK}" == "true" ]]; then
      printf 'reconcile: %s\n' "$*" >>"${IOB_RECONCILE_LOG}" 2>/dev/null || true
    fi
  }

  emit "==================== reconcile summary ===================="
  emit "phase:    ${IOB_RECONCILE_PHASE}"
  emit "outcome:  ${RECONCILE_OUTCOME}"
  emit "elapsed:  ${elapsed}s"
  emit "policy:   ${IOB_ADAPTER_INSTALL_FAILURE_POLICY}"

  emit "observations:"
  if [[ -n "${SUMMARY_OBSERVATIONS}" ]]; then
    while IFS= read -r line; do [[ -n "${line}" ]] && emit "  ${line}"; done \
      <<<"${SUMMARY_OBSERVATIONS}"
  else
    emit "  (none recorded)"
  fi

  emit "actions:"
  if [[ -n "${SUMMARY_ACTIONS}" ]]; then
    while IFS= read -r line; do [[ -n "${line}" ]] && emit "  ${line}"; done \
      <<<"${SUMMARY_ACTIONS}"
  else
    emit "  (no actions executed)"
  fi

  # Install tallies (only meaningful when an install-missing step ran).
  local ok_count fail_count
  ok_count="$(printf '%s' "${SUMMARY_INSTALL_OK}" | grep -c . || true)"
  fail_count="$(printf '%s' "${SUMMARY_INSTALL_FAIL}" | grep -c . || true)"
  if [[ "${ok_count}" -gt 0 || "${fail_count}" -gt 0 ]]; then
    emit "adapters installed ok (${ok_count}): $(printf '%s' "${SUMMARY_INSTALL_OK}" | tr '\n' ' ')"
    emit "adapters failed    (${fail_count}): $(printf '%s' "${SUMMARY_INSTALL_FAIL}" | tr '\n' ' ')"
  fi

  emit "==========================================================="
}

log_init
log_run_header

# -- Reconcile liveness signalling -------------------------------------------

# heartbeat: advance the heartbeat file's mtime to "now". Best-effort — a
# non-writable Data_Volume must not abort reconciliation, it just means the
# healthcheck falls back to the other tolerance conditions. Creates the file on
# first call and touches it thereafter.
heartbeat() {
  : >>"${IOB_RECONCILE_HEARTBEAT}" 2>/dev/null || return 0
  touch -- "${IOB_RECONCILE_HEARTBEAT}" 2>/dev/null || true
}

# begin_reconcile: mark reconcile in progress and lay down an initial heartbeat.
begin_reconcile() {
  : >>"${IOB_RECONCILE_MARKER}" 2>/dev/null || \
    log "could not create reconcile marker ${IOB_RECONCILE_MARKER} (healthcheck will rely on other tolerance windows)"
  heartbeat
}

# end_reconcile: write the run summary, then remove the in-progress marker and
# the heartbeat. Registered on EXIT so the markers are cleared AND the summary is
# written whether reconciliation succeeds, fails, or the script is interrupted —
# a leftover marker must never make a dead reconcile look alive, and a killed run
# still leaves an "incomplete" summary showing how far it got. write_summary is
# best-effort and must never itself abort the trap.
end_reconcile() {
  write_summary || true
  rm -f -- "${IOB_RECONCILE_MARKER}" "${IOB_RECONCILE_HEARTBEAT}" 2>/dev/null || true
}
# block_unhealthy: hold the container up in a clearly-unhealthy state instead of
# exiting. Exiting on a fatal reconcile error would let the container's restart
# policy restart us straight back into the same failure (a crash loop that also
# re-installs the working adapters every cycle). Blocking avoids that while
# keeping the failure visible: we FIRST remove the reconcile liveness markers so
# the healthcheck no longer tolerates the failing `iobroker status` (a live
# reconcile is the only reason it would), which makes it report UNHEALTHY once
# past the startup grace window; then we sleep forever. tini (PID 1) still
# forwards SIGTERM, so `docker stop` / pod deletion terminates us cleanly.
block_unhealthy() {
  local reason="$1"
  RECONCILE_OUTCOME="blocked"
  summary_add_action "block-unhealthy: ${reason}"
  # Drop the EXIT trap's job explicitly and now, up front: with the markers gone
  # the healthcheck stops treating us as an in-progress (tolerated) reconcile.
  # We write the summary here (the EXIT trap is being disarmed) so the blocked
  # run is still explained in reconcile.log before we sleep forever.
  write_summary || true
  rm -f -- "${IOB_RECONCILE_MARKER}" "${IOB_RECONCILE_HEARTBEAT}" 2>/dev/null || true
  trap - EXIT
  log "FATAL: ${reason}"
  log "FATAL: not starting js-controller. Holding the container in an unhealthy"
  log "FATAL: state (healthcheck will report unhealthy) instead of exiting, to"
  log "FATAL: avoid a restart loop. Fix the adapter source or set"
  log "FATAL: IOB_ADAPTER_INSTALL_FAILURE_POLICY=tolerate-all (or remove the"
  log "FATAL: offending adapter/instance), then recreate the container."
  # Sleep in a way that stays responsive to signals under tini.
  while :; do sleep 3600 & wait $! || break; done
  # If the sleep loop is ever interrupted, exit non-zero as a last resort.
  exit 1
}

trap end_reconcile EXIT

begin_reconcile

# --- Validate the install-failure policy (fail fast on a typo) ---------------
case "${IOB_ADAPTER_INSTALL_FAILURE_POLICY}" in
  strict | tolerate-no-instance | tolerate-all) : ;;
  *)
    log "invalid IOB_ADAPTER_INSTALL_FAILURE_POLICY='${IOB_ADAPTER_INSTALL_FAILURE_POLICY}'" \
      "(expected: strict | tolerate-no-instance | tolerate-all)"
    exit 1
    ;;
esac

# -- Observations (thin, side-effect-free where possible) --------------------

# data_volume_empty: an absent or empty Data_Volume needs default init (Req 8.6).
# "empty" means the directory does not exist, or exists but contains no entries.
data_volume_empty() {
  if [[ ! -d "${IOB_DATA_DIR}" ]]; then
    return 0
  fi
  # `find ... -mindepth 1` prints nothing for an empty dir; use it so we do not
  # depend on `ls` output formatting or hidden-file globbing quirks.
  #
  # Exclude our OWN reconcile markers (.iob-reconciling / .iob-reconcile-heartbeat
  # / .iob-fresh-install): begin_reconcile and the fresh-install handoff write
  # them into IOB_DATA_DIR, so counting them would make a genuinely fresh volume
  # look non-empty and skip `iobroker setup first`. (The reconcile log lives in
  # the Log_Volume, not here, so it is not a concern for this check.) We match on
  # the marker file names so the check reflects real ioBroker content only.
  local marker_name heartbeat_name fresh_name
  marker_name="$(basename -- "${IOB_RECONCILE_MARKER}")"
  heartbeat_name="$(basename -- "${IOB_RECONCILE_HEARTBEAT}")"
  fresh_name="$(basename -- "${IOB_FRESH_INSTALL_MARKER}")"
  if [[ -z "$(find "${IOB_DATA_DIR}" -mindepth 1 \
    ! -name "${marker_name}" ! -name "${heartbeat_name}" ! -name "${fresh_name}" \
    -print -quit 2>/dev/null)" ]]; then
    return 0
  fi
  return 1
}

# registry_reachable: can we reach the adapter registry to install/repair?
# A reachable registry enables install-missing; otherwise the planner falls back
# to warn-and-start (Req 8.9-8.11).
#
# We probe with `npm` itself, NOT raw curl: npm is the tool that actually
# performs the installs and it ships its own CA bundle, so it succeeds over
# HTTPS even on the slim runtime image. A curl-based probe here gave false
# negatives because the slim image's curl could not verify the registry TLS
# certificate, which made every online start wrongly look offline. `npm ping`
# performs a lightweight registry round-trip and honors the configured registry.
registry_reachable() {
  command -v npm >/dev/null 2>&1 || return 1
  # Short timeouts so an genuinely offline start is not delayed. `npm ping`
  # returns non-zero when the registry cannot be reached.
  npm ping --fetch-timeout=5000 --fetch-retries=0 >/dev/null 2>&1
}

# abi_mismatch: does the running Node ABI differ from what the present native
# modules were built for (Req 8.12)? Only meaningful when an ABI marker exists
# beside node_modules (written by the build/install step). We compare the
# running Node ABI (process.versions.modules) against that marker.
abi_mismatch() {
  local marker="${IOB_NODE_MODULES_DIR}/.node-abi"
  [[ -r "${marker}" ]] || return 1
  local built running
  built="$(cat -- "${marker}" 2>/dev/null | tr -dc '0-9')"
  running="$(node -e 'process.stdout.write(String(process.versions.modules))' 2>/dev/null || true)"
  [[ -n "${built}" && -n "${running}" && "${built}" != "${running}" ]]
}

# desired_adapters: the adapter set RECORDED in the Data_Volume (the source of
# truth; Req 8.5) that must have CODE present ON THIS HOST — i.e. the adapters
# the Data_Volume says SHOULD be installed here, regardless of what is
# physically present in node_modules.
#
# This is derived from the configured adapter INSTANCES in the objects DB
# (`system.adapter.<name>.<n>`), NOT from `iobroker list adapters` (which lists
# what is currently INSTALLED in node_modules — the wrong source, and empty on a
# stripped/fresh image).
#
# MULTIHOST HOST FILTER: `iobroker list instances` lists instances for EVERY
# host in the cluster, and prints the host each instance is assigned to. Adapter
# CODE only needs to be present on the host that actually RUNS the instance, so
# on a multihost slave we install only the adapters whose instances are assigned
# to THIS host — not the whole cluster's adapter set. Without this filter a
# slave would pointlessly install code for every adapter running on the master.
# In a standalone install every instance is assigned to this host, so the filter
# is a no-op there.
#
# This host's ioBroker name is its hostname (ioBroker registers the host under
# the container hostname; e.g. `iobroker-sml`). Overridable via IOB_HOSTNAME for
# testing / non-default layouts.
#
# Output format of `iobroker list instances` (columns separated by " : "):
#   <flag> system.adapter.<name>.<n> : <name> : <host>  -  <status...>
# The <status> tail (after " - ") can itself contain colons (e.g. "port: 8081"),
# so we split on " : " for the three stable columns and strip the " - <status>"
# tail off the host column. Missing data yields an empty set, which the planner
# handles gracefully. The fresh-install bootstrap (installing `admin`) is handled
# separately by the shell glue, not here.
desired_adapters() {
  command -v iobroker >/dev/null 2>&1 || return 0
  local this_host="${IOB_HOSTNAME:-$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || true)}"
  # If we somehow cannot determine our host name, fall back to the unfiltered
  # set rather than installing nothing.
  iobroker list instances 2>/dev/null \
    | awk -F' : ' -v this_host="${this_host}" '
        /system\.adapter\./ {
          name = $2; gsub(/^[ \t]+|[ \t]+$/, "", name)
          host = $3; sub(/[ \t]+-.*$/, "", host); gsub(/^[ \t]+|[ \t]+$/, "", host)
          if (name == "") next
          # No host column parsed, or no known host to match against: do not
          # drop the adapter (keeps standalone / unexpected formats working).
          if (host == "" || this_host == "") { print name; next }
          if (host == this_host) print name
        }
      ' \
    | sort -u || true
}

# enabled_instance_adapters: adapter names that have at least one ENABLED
# instance assigned to THIS host. Used by the install-failure policy to decide
# whether a failed install is tolerable: an adapter with a running (enabled)
# instance but no code is a real problem the operator should notice, whereas an
# adapter whose instances are all disabled (or which has no instance here) can
# be skipped.
#
# Same source and host filter as desired_adapters(), but additionally inspects
# the STATUS tail. `iobroker list instances` prints, after the " - " separator,
# a status that begins with "enabled" or "disabled" (e.g.
#   "... system.adapter.admin.0 : admin : host  -  enabled, port: 8081"
#   "... system.adapter.foo.0   : foo   : host  -  disabled").
# We split the raw line on " - " to isolate that status tail and emit the
# adapter name only when the tail starts with "enabled". A disabled-only adapter
# is therefore NOT reported (treated as no active instance here).
#
# QUERY RELIABILITY (fail-safe): the install-failure policy `tolerate-no-instance`
# tolerates a failed install ONLY when the adapter has no enabled instance here.
# That decision is only sound if we could actually DETERMINE the enabled set. If
# `iobroker list instances` itself fails (DB contention, timeout, ...), a naive
# implementation returns an EMPTY set, which looks identical to "no enabled
# instances anywhere" and would wrongly tolerate a failed install for an adapter
# that DOES have a running instance. So we track whether the query SUCCEEDED in
# the global ENABLED_INSTANCE_QUERY_OK; when it did not, the policy treats every
# adapter as if it had an enabled instance (fail safe -> block), rather than
# silently tolerating. We also bound the query with `timeout` so it cannot hang.
ENABLED_INSTANCE_QUERY_OK=false
IOB_LIST_TIMEOUT="${IOB_LIST_TIMEOUT:-120}"

# _iobroker_list_instances_raw: run `iobroker list instances`, printing its
# stdout, and RETURN its exit status (0 on success). Bounded by IOB_LIST_TIMEOUT
# so a stuck DB connection cannot hang the observation phase. Kept separate from
# the awk parsing so callers can distinguish "query failed" from "empty result".
_iobroker_list_instances_raw() {
  local -a runner=()
  if [[ "${IOB_LIST_TIMEOUT}" =~ ^[0-9]+$ ]] && [[ "${IOB_LIST_TIMEOUT}" -gt 0 ]] \
    && command -v timeout >/dev/null 2>&1; then
    runner=(timeout "${IOB_LIST_TIMEOUT}")
  fi
  "${runner[@]}" iobroker list instances 2>/dev/null
}

enabled_instance_adapters() {
  ENABLED_INSTANCE_QUERY_OK=false
  command -v iobroker >/dev/null 2>&1 || return 0
  local this_host="${IOB_HOSTNAME:-$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || true)}"

  # Capture the raw output and its exit status separately so a failed query is
  # not indistinguishable from an empty (no-enabled-instances) result.
  local raw rc=0
  raw="$(_iobroker_list_instances_raw)" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    # Query failed (non-zero or timeout). Leave ENABLED_INSTANCE_QUERY_OK=false
    # so the caller fails safe; emit nothing.
    return 0
  fi
  ENABLED_INSTANCE_QUERY_OK=true

  printf '%s\n' "${raw}" \
    | awk -v this_host="${this_host}" '
        /system\.adapter\./ {
          # Columns (name/host) are split on " : "; the status tail is after " - ".
          line = $0
          # status tail: everything after the FIRST " - "
          status = ""
          si = index(line, " - ")
          if (si > 0) status = substr(line, si + 3)
          # trim leading space and lowercase the first word of the status
          sub(/^[ \t]+/, "", status)

          # parse name and host from the " : "-separated columns
          n = split(line, col, " : ")
          if (n < 2) next
          name = col[2]; gsub(/^[ \t]+|[ \t]+$/, "", name)
          host = (n >= 3 ? col[3] : "")
          sub(/[ \t]+-.*$/, "", host); gsub(/^[ \t]+|[ \t]+$/, "", host)
          if (name == "") next

          # host filter (same rule as desired_adapters)
          if (!(host == "" || this_host == "" || host == this_host)) next

          # only ENABLED instances count as an active instance here
          if (status ~ /^enabled([, \t]|$)/) print name
        }
      ' \
    | sort -u || true
}

# adapter_install_source: the recorded install SOURCE for an adapter, i.e. the
# exact npm-url / package spec js-controller installed it from. ioBroker writes
# this into each adapter's io-package.json as `common.installedFrom` when it
# installs (see js-controller setupInstall), and it is mirrored on the adapter
# object `system.adapter.<name>` in the objects DB. We need it because an
# adapter may have been installed from OUTSIDE the standard repository (a GitHub
# tarball, a custom URL, an npm spec, a beta/latest repo). For those,
# `iobroker install <name>` fails with "Unknown packet name <name>" — they must
# be (re)installed via `iobroker url <source>`. The desired set is derived from
# the objects DB, so we read the source from the DB object (present even when
# the adapter code is NOT yet in node_modules — exactly the case we install for)
# and fall back to a locally-present io-package.json.
#
# Prints the raw installedFrom string (may be empty) for one adapter name.
adapter_install_source() {
  local name="$1"
  [[ -n "${name}" ]] || return 0

  # Preferred: the objects DB, which knows the source even for not-yet-installed
  # adapters. `iobroker object get` prints the object JSON on stdout.
  #
  # Bound it with `timeout` (IOB_LIST_TIMEOUT, shared with the other observation
  # queries): like every pre-controller CLI call this stands up its own transient
  # jsonl DB server, which can get stuck acquiring the objects.jsonl lock while a
  # sibling server is still tearing down. Unbounded, that stall hangs the whole
  # install phase BEFORE the retry harness (run_install) is ever reached, because
  # this observation call runs outside it. A finite bound turns a stuck lookup
  # into an empty result (we then fall back to the local io-package.json) instead
  # of a hang.
  if command -v iobroker >/dev/null 2>&1; then
    local obj
    local -a _og_runner=()
    if [[ "${IOB_LIST_TIMEOUT}" =~ ^[0-9]+$ ]] && [[ "${IOB_LIST_TIMEOUT}" -gt 0 ]] \
      && command -v timeout >/dev/null 2>&1; then
      _og_runner=(timeout "${IOB_LIST_TIMEOUT}")
    fi
    obj="$("${_og_runner[@]}" iobroker object get "system.adapter.${name}" 2>/dev/null || true)"
    if [[ -n "${obj}" ]]; then
      local from
      from="$(printf '%s' "${obj}" | IOB_ADAPTER_NAME="${name}" node --input-type=module -e '
        let s = "";
        process.stdin.on("data", (d) => (s += d)).on("end", () => {
          try {
            const o = JSON.parse(s);
            const v = o && o.common && o.common.installedFrom;
            process.stdout.write(typeof v === "string" ? v : "");
          } catch { process.stdout.write(""); }
        });
      ' 2>/dev/null || true)"
      if [[ -n "${from}" ]]; then
        printf '%s' "${from}"
        return 0
      fi
    fi
  fi

  # Fallback: a locally-present io-package.json (adapter already in node_modules).
  local iopack="${IOB_NODE_MODULES_DIR}/iobroker.${name}/io-package.json"
  if [[ -r "${iopack}" ]]; then
    IOB_IOPACK_PATH="${iopack}" node --input-type=module -e '
      import { readFileSync } from "node:fs";
      try {
        const o = JSON.parse(readFileSync(process.env.IOB_IOPACK_PATH, "utf8"));
        const v = o && o.common && o.common.installedFrom;
        process.stdout.write(typeof v === "string" ? v : "");
      } catch { process.stdout.write(""); }
    ' 2>/dev/null || true
  fi
}

# source_is_url: decide whether an install source must go through `iobroker url`
# (non-repo source) rather than `iobroker install <name>` (repo by name).
#
# `common.installedFrom` is the npm install spec js-controller used. We install
# via `iobroker url <source>` (a direct `npm install <source>`, no repository
# name lookup) whenever the source is anything OTHER than a bare, unversioned
# `iobroker.<name>`, because only a bare name is guaranteed to resolve in the
# active repository. Cases that MUST go through `iobroker url`:
#   * http(s):// or git+... or git://       (tarball / git)
#   * a filesystem path (/... or file:)      (local install)
#   * "owner/repo" or "owner/repo#ref"       (GitHub shorthand)
#   * a PINNED registry spec `iobroker.<name>@<version-or-tag>` (e.g.
#     `iobroker.nut2@latest`, `iobroker.foo@1.2.3`). This is the beta/latest-repo
#     (and pinned-version) case: js-controller records the version/tag it
#     installed into `installedFrom`, but `iobroker install <name>` resolves the
#     name ONLY in the currently-active repository. An adapter installed from the
#     beta ("latest") repo — or pinned to a version no longer offered by the
#     active (e.g. stable) repo — is therefore NOT found by name and fails with
#     "Unknown packet name <name>". `iobroker url iobroker.<name>@<version>` runs
#     `npm install iobroker.<name>@<version>` straight against the npm registry,
#     bypassing the repo-name lookup, and js-controller still derives the correct
#     adapter folder from the spec. This faithfully reproduces the recorded
#     source regardless of which repository is active.
# Only an EMPTY source or a bare, unversioned `iobroker.<name>` is treated as a
# normal repo adapter and installed by name via `iobroker install <name>` (which
# also lets the active repo pick the current version rather than pinning a stale
# one).
source_is_url() {
  local src="$1"
  [[ -n "${src}" ]] || return 1
  case "${src}" in
    http://* | https://* | git+* | git://* | file:* | /*) return 0 ;;
    iobroker.*@* | *iobroker.*@*) return 0 ;; # pinned registry spec -> use `iobroker url`
    iobroker.*) return 1 ;;                    # bare repo spec (no version) -> install by name
    */*) return 0 ;;                           # owner/repo (GitHub shorthand)
    *) return 1 ;;
  esac
}

# adapter_dir_complete: is the on-disk package at node_modules/iobroker.<name> a
# COMPLETE, usable install rather than a present-but-partial tree?
#
# WHY THIS MATTERS: an interrupted `npm install`, an npm prune that removed a
# package's files, or a copy that was cut short can leave the top-level
# `iobroker.<name>` DIRECTORY in place while its contents are incomplete. A bare
# presence check (`is the directory there?`) then reports the adapter as
# installed, so reconciliation SKIPS it and js-controller later crashes at
# runtime on the missing files — e.g. iobroker.admin whose built UI directory
# `adminWww/` is gone throws `ENOENT ... scandir '.../iobroker.admin/adminWww'`
# on every request. Treating such a tree as "installed" also means a reinstall
# never runs to repair it. We therefore require the minimal invariants of a
# usable adapter package before counting it:
#
#   1. package.json is present and readable (the npm package manifest), and
#   2. the file its `main` field points at exists (default `main.js` when the
#      field is absent, matching Node's resolution) — i.e. the adapter's entry
#      point is actually on disk, not just the directory shell.
#
# This is intentionally minimal (manifest + entry point) rather than a deep file
# census: it reliably catches the "directory present but tree truncated" class
# without needing to know each adapter's full file list. An incomplete tree
# fails the check, so installed_adapters() omits it, the planner sees it as
# missing, and the install path (which removes the stale dir first) re-extracts
# a complete package. (Fixes the adminWww crash / non-self-healing reinstall.)
adapter_dir_complete() {
  local dir="$1"
  [[ -d "${dir}" ]] || return 1
  local pkg="${dir}/package.json"
  [[ -r "${pkg}" ]] || return 1
  # Resolve the entry point from package.json `main` (default main.js) and
  # require it to exist. node is always present in this image; if it somehow is
  # not, fall back to requiring package.json only rather than failing closed.
  if command -v node >/dev/null 2>&1; then
    local main_rel
    main_rel="$(IOB_ADC_PKG="${pkg}" node -e '
      try {
        const m = require(process.env.IOB_ADC_PKG).main;
        process.stdout.write(typeof m === "string" && m.length ? m : "main.js");
      } catch { process.stdout.write("main.js"); }
    ' 2>/dev/null)" || main_rel="main.js"
    [[ -n "${main_rel}" ]] || main_rel="main.js"
    [[ -e "${dir}/${main_rel}" ]] || return 1
  fi
  return 0
}

# installed_adapters: adapter names whose code is present AND complete under
# node_modules (see adapter_dir_complete for what "complete" means). A
# present-but-partial `iobroker.<name>` is deliberately NOT reported, so the
# planner treats it as missing and the install path repairs it. ioBroker adapter
# packages are published as `iobroker.<name>` directories.
#
# EXCLUDES `iobroker.js-controller`: the controller is baked into the image and
# lives in node_modules as `iobroker.js-controller`, so it matches the
# `iobroker.*` glob — but it is the RUNTIME CORE, not an adapter. Counting it
# would report a phantom "installed adapter" (installedAdapters=1 on a
# freshly-built image that ships only the controller) that never appears in the
# desired set (which is derived from `system.adapter.*` INSTANCES, and the
# controller has a `system.host.*` object, not an adapter instance). Reporting it
# is misleading in the logs/summary and conceptually wrong, so it is filtered out
# here — reconciliation converges the ADAPTER set only.
installed_adapters() {
  [[ -d "${IOB_NODE_MODULES_DIR}" ]] || return 0
  local dir name
  # -maxdepth 1 -type d matches only real top-level package directories (a
  # symlink is -type l and would not be a normal adapter install here).
  while IFS= read -r dir; do
    [[ -n "${dir}" ]] || continue
    adapter_dir_complete "${dir}" || continue
    name="${dir##*/iobroker.}"
    # The controller is not an adapter; never report it as an installed adapter.
    [[ "${name}" == "js-controller" ]] && continue
    printf '%s\n' "${name}"
  done < <(find "${IOB_NODE_MODULES_DIR}" -maxdepth 1 -type d -name 'iobroker.*' 2>/dev/null) |
    sort -u || true
}

# native_module_names_under: print the top-level PACKAGE names (one per line)
# of every native module under the given node_modules-style root — i.e. each
# package dir that contains a compiled `*.node` somewhere inside it. Handles both
# unscoped (`pkg`) and scoped (`@scope/pkg`) packages, and the usual
# `<pkg>/build/Release/<name>.node` layout (the binary sits a few levels deep, so
# we search deep and then fold each hit back to its top-level package name).
# Shared by native_modules() (volume) and seed_native_modules() (image seed).
native_module_names_under() {
  local root="$1"
  [[ -d "${root}" ]] || return 0
  find "${root}" -name '*.node' -printf '%P\n' 2>/dev/null |
    awk -F/ '{ if ($1 ~ /^@/ && NF >= 2) print $1 "/" $2; else print $1 }' |
    sort -u || true
}

# native_modules: native modules subject to an ABI rebuild. Names the affected
# modules in the rebuild action / warning (Req 8.12, 8.13).
native_modules() {
  native_module_names_under "${IOB_NODE_MODULES_DIR}"
}

# seed_native_modules: the native modules the IMAGE can authoritatively supply,
# i.e. the top-level package names stashed under IOB_NATIVE_SEED_DIR by the
# Dockerfile (today js-controller's diskusage + unix-dgram). These are the only
# modules we can repair by COPY on an ABI mismatch, because the image compiled
# them against its own Node and the runtime image has no toolchain to rebuild
# anything from source. Prints one package name per line.
seed_native_modules() {
  # Each entry is a package dir (possibly scoped, e.g. @scope/pkg) that mirrors
  # its node_modules layout; list the ones that actually contain a *.node so we
  # never "repair" something that is not a compiled module.
  native_module_names_under "${IOB_NATIVE_SEED_DIR}"
}

# overlay_native_seed: copy the image's pristine, correct-ABI native modules
# from IOB_NATIVE_SEED_DIR over the persisted volume's copies. This REPLACES the
# impossible "npm rebuild from source" for the image-shipped NAN modules
# (diskusage, unix-dgram) on a Node-major upgrade: the runtime image has no
# compiler, but it DID compile these against its own Node at build time, so a
# straight copy restores a loadable binary.
#
# Returns:
#   0  at least one module was overlaid successfully (or dry-run)
#   1  the seed dir is missing/empty, or every copy failed
#
# Only modules present in the seed are touched; anything else (e.g. an adapter's
# own native module installed into the volume) is left to the caller. Idempotent:
# re-copying an already-correct module is harmless.
overlay_native_seed() {
  local seed_dir="${IOB_NATIVE_SEED_DIR}"
  if [[ ! -d "${seed_dir}" ]]; then
    log "native-seed: no seed directory at ${seed_dir}; cannot overlay image modules"
    return 1
  fi

  local mods
  mods="$(seed_native_modules)"
  if [[ -z "${mods}" ]]; then
    log "native-seed: seed directory ${seed_dir} contains no native modules; nothing to overlay"
    return 1
  fi

  if [[ "${IOB_RECONCILE_DRY_RUN}" == "true" ]]; then
    local n
    n="$(printf '%s\n' "${mods}" | grep -c . || true)"
    log "native-seed: [dry-run] would overlay ${n} image native module(s): $(printf '%s' "${mods}" | tr '\n' ' ')"
    return 0
  fi

  mkdir -p "${IOB_NODE_MODULES_DIR}" 2>/dev/null || true

  local ok=0 fail=0 m src dst
  while IFS= read -r m; do
    [[ -n "${m}" ]] || continue
    src="${seed_dir}/${m}"
    dst="${IOB_NODE_MODULES_DIR}/${m}"
    [[ -d "${src}" ]] || continue
    # Replace the volume copy atomically-enough: remove then copy. A partial
    # failure is recorded and surfaced; it is never fatal here (the caller
    # decides how to react), so one bad module does not abort the whole overlay.
    if rm -rf "${dst}" 2>/dev/null \
       && mkdir -p "$(dirname -- "${dst}")" 2>/dev/null \
       && cp -a "${src}" "${dst}" 2>/dev/null; then
      ok=$((ok + 1))
      log "native-seed: overlaid ${m} from image seed"
    else
      fail=$((fail + 1))
      log "native-seed: WARNING could not overlay ${m} (copy failed)"
    fi
  done <<<"${mods}"

  log "native-seed: overlay complete (${ok} ok, ${fail} failed)"
  [[ "${ok}" -ge 1 ]]
}

# build_tools_available: true iff a C/C++ toolchain capable of a node-gyp build
# is present. The runtime image is deliberately toolchain-free, so this is
# normally false there; it lets the npm-rebuild handler decide between a real
# source rebuild (dev/build environments) and the copy-only path (shipped
# runtime image). We require a C compiler AND make — node-gyp needs both.
build_tools_available() {
  local cc=false mk=false
  command -v cc >/dev/null 2>&1 || command -v gcc >/dev/null 2>&1 || command -v clang >/dev/null 2>&1 && cc=true
  command -v make >/dev/null 2>&1 && mk=true
  [[ "${cc}" == "true" && "${mk}" == "true" ]]
}

# native_module_loads: returns 0 iff `require()`-ing the given installed module
# succeeds under the running Node (i.e. its compiled binding matches the running
# ABI and is present). Used to VERIFY a repair actually took, so we only advance
# the ABI marker when the image-shipped modules genuinely load — never on the
# strength of a copy that might have silently produced an unloadable binding.
# A missing module path counts as "does not load".
native_module_loads() {
  local mod="$1"
  local path="${IOB_NODE_MODULES_DIR}/${mod}"
  [[ -d "${path}" ]] || return 1
  node -e 'require(process.argv[1])' "${path}" >/dev/null 2>&1
}

# seed_modules_all_load: returns 0 iff EVERY native module the image seed
# provides currently loads from the volume. This is the honest post-repair
# check that gates advancing the ABI marker.
seed_modules_all_load() {
  local mods m
  mods="$(seed_native_modules)"
  [[ -n "${mods}" ]] || return 1
  while IFS= read -r m; do
    [[ -n "${m}" ]] || continue
    native_module_loads "${m}" || return 1
  done <<<"${mods}"
  return 0
}

# -- Collect observations -----------------------------------------------------
#
# PHASE GATING OF OBSERVATIONS (important): the "init" phase runs ONLY the
# init-default-config action, whose sole input is data_volume_empty (a pure
# filesystem check). The remaining observations are consumed exclusively by the
# install phase and several of them touch the network or the objects/states DB:
#   * registry_reachable()          -> `npm ping`
#   * desired_adapters()            -> `iobroker list instances`
#   * enabled_instance_adapters()   -> `iobroker list instances`
# During the init pass the DB has NOT been configured yet (configure-db runs
# AFTER init in the entrypoint), so `iobroker.json` is missing or still points at
# the throwaway local config. On a multihost slave whose configured DB host is
# unreachable, `iobroker list instances` blocks on the connect with no timeout,
# hanging the whole init phase before `iobroker setup first` even runs. We
# therefore SKIP every DB/registry observation in the init phase and gather them
# only when they will actually be used (install/all). Init needs data_empty only.

data_empty=false
registry_ok=false
abi_bad=false

if data_volume_empty; then data_empty=true; fi

desired_list=""
installed_list=""
native_list=""
enabled_instance_list=""

native_seed_ok=false

if [[ "${IOB_RECONCILE_PHASE}" != "init" ]]; then
  if registry_reachable; then registry_ok=true; fi

  # Whether the image ships a pristine, correct-ABI native-module seed we can
  # overlay locally (no registry/toolchain needed). This lets the planner emit
  # npm-rebuild (-> overlay) on an ABI mismatch even fully offline. (Req 8.12)
  if [[ -n "$(seed_native_modules)" ]]; then native_seed_ok=true; fi

  # Decide whether the native modules need repair ("ABI bad"). TWO independent
  # triggers, because the ABI marker alone is not trustworthy:
  #
  #   (a) marker mismatch — the recorded .node-abi differs from the running Node
  #       ABI (the classic Node-major upgrade signal).
  #
  #   (b) a seeded image module does not actually LOAD — even when the marker
  #       MATCHES. This catches an already-corrupted volume where the marker was
  #       wrongly advanced to the new ABI while a binary was left stale/missing
  #       (exactly the state a pre-fix upgrade produced: unix-dgram's .node gone,
  #       marker reading the new ABI, so a marker-only check sees "fine"). We
  #       only run this load probe when a seed exists AND the marker did not
  #       already flag a mismatch — if there is no seed we could not repair it
  #       here anyway, and if the marker already mismatched the repair is already
  #       scheduled. The probe require()s the tiny seeded addons, so it is cheap.
  if abi_mismatch; then
    abi_bad=true
  elif [[ "${native_seed_ok}" == "true" ]] && ! seed_modules_all_load; then
    abi_bad=true
    log "native modules: ABI marker matches but a seeded image module failed to load; scheduling overlay repair"
  fi

  # Newline-separated lists for the observation snapshot.
  desired_list="$(desired_adapters)"
  installed_list="$(installed_adapters)"
  native_list="$(native_modules)"
  # Adapters that have an ENABLED instance on this host — consulted by the
  # install-failure policy (tolerate-no-instance) to classify a failed install.
  #
  # We must capture BOTH the list AND whether the query succeeded
  # (ENABLED_INSTANCE_QUERY_OK), but command substitution runs in a subshell, so
  # a flag set inside enabled_instance_adapters there would not survive. Run it
  # directly into a temp file so the function executes in THIS shell and its
  # ENABLED_INSTANCE_QUERY_OK global propagates; then read the list back.
  _eia_tmp="$(mktemp 2>/dev/null || echo "${IOB_DATA_DIR}/.iob-eia.$$")"
  enabled_instance_adapters >"${_eia_tmp}" 2>/dev/null
  enabled_instance_list="$(cat "${_eia_tmp}" 2>/dev/null || true)"
  rm -f -- "${_eia_tmp}" 2>/dev/null || true
  log "enabled-instance query: ok=${ENABLED_INSTANCE_QUERY_OK} count=$(printf '%s' "${enabled_instance_list}" | grep -c . || true)"
fi

# Fresh-install bootstrap: on an empty Data_Volume there are no recorded adapter
# instances yet, so seed the desired set with `admin` (only admin) so a brand-new
# container installs the setup UI. `iobroker setup first` (init-default-config)
# runs first via the plan; the admin install then flows through install-missing.
#
# The emptiness signal must cross the entrypoint's two-phase split: the init pass
# sees the volume empty but has no install-missing step, and by the install pass
# `iobroker setup first` has already filled the volume so `data_empty` is false.
# We therefore treat "fresh install" as (volume empty now) OR (the init pass left
# a fresh-install marker), and seed admin on that combined signal. The init pass
# writes the marker; the install/all pass consumes it and clears it so a normal
# restart does not re-seed admin.
fresh_install=false
if [[ "${data_empty}" == "true" ]]; then
  fresh_install=true
  # Record the fresh start so the later install pass can still see it after
  # `iobroker setup first` has populated the volume. On a brand-new container the
  # Data_Volume directory may not exist yet (that is exactly why data_empty is
  # true), so ensure it exists before writing the marker into it. Best-effort: a
  # non-writable volume just means the standalone `all` path (which keeps
  # data_empty in memory) still works; only the split init/install flow depends
  # on this marker.
  mkdir -p -- "$(dirname -- "${IOB_FRESH_INSTALL_MARKER}")" 2>/dev/null || true
  : >>"${IOB_FRESH_INSTALL_MARKER}" 2>/dev/null || true
elif [[ -f "${IOB_FRESH_INSTALL_MARKER}" ]]; then
  # The volume looks populated, but the init pass of THIS start flagged it as a
  # fresh install. Honor the bootstrap.
  fresh_install=true
fi

if [[ "${fresh_install}" == "true" ]]; then
  desired_list="$(printf '%s\nadmin\n' "${desired_list}")"
fi

# Clear the fresh-install marker once we are in the pass that actually installs
# adapters (install or all). The init pass leaves it in place precisely so the
# install pass can observe it; after the install pass has consumed it there is
# no more work gated on it, and leaving it would re-seed admin on every restart.
if [[ "${IOB_RECONCILE_PHASE}" != "init" && -f "${IOB_FRESH_INSTALL_MARKER}" ]]; then
  rm -f -- "${IOB_FRESH_INSTALL_MARKER}" 2>/dev/null || true
fi

log "observed: dataVolumeEmpty=${data_empty} registryReachable=${registry_ok} abiMismatch=${abi_bad}"

# Record the observation snapshot for the end-of-run summary. Adapter counts are
# more useful than the full lists here; the lists themselves are already in the
# per-line log above if a reader needs them.
summary_add_observation "dataVolumeEmpty=${data_empty}"
summary_add_observation "registryReachable=${registry_ok}"
summary_add_observation "abiMismatch=${abi_bad}"
summary_add_observation "nativeSeedAvailable=${native_seed_ok}"
if [[ "${IOB_RECONCILE_PHASE}" != "init" ]]; then
  summary_add_observation "desiredAdapters=$(printf '%s' "${desired_list}" | grep -c . || true)"
  summary_add_observation "installedAdapters=$(printf '%s' "${installed_list}" | grep -c . || true)"
  summary_add_observation "nativeModules=$(printf '%s' "${native_list}" | grep -c . || true)"
fi

# -- Native-module PREFLIGHT ---------------------------------------------------
#
# Runs on EVERY install/all pass (not only on an ABI-marker mismatch), BEFORE any
# repair or install step, so a fatal result leaves the volume untouched and the
# operator can still roll back to the previous image. It dlopen()s every host-compatible .node binary under
# node_modules in a throwaway process and reports packages none of whose
# binaries load under the running Node (typically an adapter's own native
# dependency left at the old ABI after a Node-major upgrade; the toolchain-free
# image cannot rebuild those). Each broken package is attributed to the adapters
# that depend on it (modules the image seed will overlay are skipped: repairable)
# and judged by IOB_ADAPTER_INSTALL_FAILURE_POLICY, like a
# failed install:
#   * tolerated -> loud WARNING, startup continues
#   * fatal     -> block_unhealthy (no js-controller, healthcheck unhealthy)
# STICKY: because it re-runs every start and ignores the ABI marker (which is
# advanced once the image-shipped modules load), the warning/block repeats until
# the module actually loads. Disable with IOB_NATIVE_PREFLIGHT=false.
if [[ "${IOB_RECONCILE_PHASE}" != "init" ]]; then
  if [[ "${IOB_NATIVE_PREFLIGHT}" == "false" ]]; then
    log "native preflight: disabled via IOB_NATIVE_PREFLIGHT=false; skipping"
  elif [[ "${IOB_RECONCILE_DRY_RUN}" == "true" ]]; then
    log "native preflight: [dry-run] would probe native modules under ${IOB_NODE_MODULES_DIR}"
  elif [[ -d "${IOB_NODE_MODULES_DIR}" ]]; then
    heartbeat
    log "native preflight: probing native modules under ${IOB_NODE_MODULES_DIR}"
    pf_rc=0
    pf_out="$(
      IOB_P_POLICY="${IOB_ADAPTER_INSTALL_FAILURE_POLICY}" \
      IOB_P_ENABLED="${enabled_instance_list}" \
      IOB_P_ENABLED_OK="${ENABLED_INSTANCE_QUERY_OK}" \
      IOB_P_SKIP="$(seed_native_modules)" \
      node "${PREFLIGHT_MODULE}" "${IOB_NODE_MODULES_DIR}" 2>/dev/null
    )" || pf_rc=$?
    heartbeat
    if [[ "${pf_rc}" -ne 0 ]]; then
      log "native preflight: WARNING probe itself failed (exit ${pf_rc}); skipping"
      summary_add_action "native-preflight: WARN probe failed (exit ${pf_rc})"
    else
      pf_fatal=()
      pf_tolerated=()
      while IFS=$'\t' read -r pf_kind pf_pkg pf_owners pf_err; do
        [[ -n "${pf_kind}" ]] || continue
        pf_desc="${pf_pkg} (used by: ${pf_owners}) - ${pf_err}"
        if [[ "${pf_kind}" == "fatal" ]]; then
          pf_fatal+=("${pf_desc}")
        else
          pf_tolerated+=("${pf_desc}")
        fi
      done <<<"${pf_out}"

      if [[ ${#pf_fatal[@]} -eq 0 && ${#pf_tolerated[@]} -eq 0 ]]; then
        log "native preflight: all native modules load under the running Node"
        summary_add_action "native-preflight: ok"
      else
        for d in "${pf_tolerated[@]}"; do
          log "WARNING: native preflight: cannot load native module: ${d}"
          summary_add_action "native-preflight: WARN unloadable ${d}"
        done
        if [[ ${#pf_tolerated[@]} -gt 0 ]]; then
          log "WARNING: native preflight: the affected adapters will fail to start. The image has no build toolchain; wait for an adapter update with a prebuilt binary for this Node, or use an image with the previous Node major. This warning repeats on every start until the modules load."
        fi
        if [[ ${#pf_fatal[@]} -gt 0 ]]; then
          for d in "${pf_fatal[@]}"; do
            summary_add_action "native-preflight: FATAL unloadable ${d}"
          done
          block_unhealthy "native modules cannot be loaded under the running Node and policy '${IOB_ADAPTER_INSTALL_FAILURE_POLICY}' does not tolerate it: $(printf '%s; ' "${pf_fatal[@]}")"
        fi
      fi
    fi
  fi
fi

# -- Ask the pure planner for the ordered actions -----------------------------
#
# We pass observations via environment variables to avoid shell-quoting hazards,
# and emit the plan as one action per line: "<action>\t<tab-separated args>".
# For install steps the args are adapter names; for npm-rebuild they are the
# native module names; for warn-and-start the single arg is the reason string.
plan="$(
  IOB_R_DATA_EMPTY="${data_empty}" \
  IOB_R_REGISTRY_OK="${registry_ok}" \
  IOB_R_ABI_BAD="${abi_bad}" \
  IOB_R_NATIVE_SEED_OK="${native_seed_ok}" \
  IOB_R_DESIRED="${desired_list}" \
  IOB_R_INSTALLED="${installed_list}" \
  IOB_R_NATIVE="${native_list}" \
  node --input-type=module -e "
    import { planReconciliation, RECONCILE_ACTIONS } from '${RECONCILE_MODULE}';
    const lines = (v) => (v ?? '').split('\n').map((s) => s.trim()).filter(Boolean);
    const plan = planReconciliation({
      dataVolumeEmpty: process.env.IOB_R_DATA_EMPTY === 'true',
      registryReachable: process.env.IOB_R_REGISTRY_OK === 'true',
      abiMismatch: process.env.IOB_R_ABI_BAD === 'true',
      rebuildResourcesReachable: process.env.IOB_R_REGISTRY_OK === 'true',
      nativeSeedAvailable: process.env.IOB_R_NATIVE_SEED_OK === 'true',
      desiredAdapters: lines(process.env.IOB_R_DESIRED),
      installedAdapters: lines(process.env.IOB_R_INSTALLED),
      nativeModules: lines(process.env.IOB_R_NATIVE),
    });
    for (const step of plan.steps) {
      const args =
        step.action === RECONCILE_ACTIONS.WARN_AND_START
          ? [step.reason ?? '']
          : step.action === RECONCILE_ACTIONS.NPM_REBUILD
            ? (step.modules ?? [])
            : (step.adapters ?? []);
      process.stdout.write(step.action + '\t' + args.join('\t') + '\n');
    }
  "
)"

# -- Fresh-install admin / js-controller compatibility --------------------------
#
# On a FRESH container the desired set is seeded with `admin` (see the
# fresh_install block above) and the install-missing step would run
# `iobroker install admin`, installing the newest STABLE admin from the active
# repo. The js-controller is baked into the image at a FIXED version. A newer
# stable admin can require a newer controller than the image ships (the real
# case: admin 8.3.5 requires js-controller >=7.2.5 while the image ships 7.2.2),
# so the unpinned install lands an admin incompatible with the controller.
#
# These helpers resolve the NEWEST admin version COMPATIBLE with the installed
# controller and return the exact version to install, or signal that none is
# compatible (a FATAL condition -> block_unhealthy). This is applied ONLY to the
# fresh-install admin bootstrap; every other adapter install is unchanged.
#
# The pure decision logic (semver range satisfaction, newest-first ordering)
# lives in lib/adapter-compat.js; the shell here does only the side effects:
# read the controller version, enumerate candidate admin versions, fetch each
# version's io-package.json controller requirement (GitHub raw by tag, npm
# tarball as a documented fallback), and stop at the first compatible version.

# installed_jscontroller_version: the js-controller version baked into the image,
# read from node_modules/iobroker.js-controller/package.json (.version). Honors
# the IOB_NODE_MODULES_DIR override like the rest of reconcile. Prints the
# version string, or nothing if it cannot be determined.
installed_jscontroller_version() {
  local pj="${IOB_NODE_MODULES_DIR}/iobroker.js-controller/package.json"
  [[ -r "${pj}" ]] || return 0
  IOB_JSC_PJ="${pj}" node --input-type=module -e '
    import { readFileSync } from "node:fs";
    try {
      const o = JSON.parse(readFileSync(process.env.IOB_JSC_PJ, "utf8"));
      process.stdout.write(typeof o.version === "string" ? o.version : "");
    } catch { process.stdout.write(""); }
  ' 2>/dev/null || true
}

# IOB_ADMIN_COMPAT_PROBE_MAX bounds how many admin versions we probe newest->
# oldest before giving up (a safety net so a pathological repo cannot make us
# fetch hundreds of io-package.json files). The compatible version is normally
# found within the first couple of candidates.
IOB_ADMIN_COMPAT_PROBE_MAX="${IOB_ADMIN_COMPAT_PROBE_MAX:-40}"
# GitHub org/repo for the admin adapter; overridable for testing/mirrors.
IOB_ADMIN_GITHUB_REPO="${IOB_ADMIN_GITHUB_REPO:-ioBroker/ioBroker.admin}"

# admin_controller_range_for_version <version>: print the js-controller RANGE
# that admin <version> requires, by reading that version's io-package.json
# `common.dependencies`. PREFERRED source is the GitHub raw io-package.json by
# tag (a few KB); the ~24MB npm tarball is only a documented FALLBACK when the
# GitHub fetch fails or the tag is absent. Prints the range (may be empty for a
# version with no js-controller requirement). Returns non-zero only when NEITHER
# source could be read (so the caller can skip that version rather than treat an
# unreadable manifest as "no requirement"). Advances the heartbeat around the
# network calls like the rest of reconcile.
admin_controller_range_for_version() {
  local ver="$1"
  [[ -n "${ver}" ]] || return 1

  local iopack=""
  # 1) Preferred: GitHub raw io-package.json by tag (small file).
  if command -v curl >/dev/null 2>&1; then
    heartbeat
    iopack="$(curl -fsSL --max-time 20 \
      "https://raw.githubusercontent.com/${IOB_ADMIN_GITHUB_REPO}/v${ver}/io-package.json" \
      2>/dev/null || true)"
    heartbeat
  fi

  # 2) Fallback: the npm tarball. Only reached when the GitHub fetch returned
  #    nothing (network error, missing tag, or curl unavailable). Documented as
  #    heavy (downloads the package tarball) and therefore the non-preferred
  #    path; extract ONLY package/io-package.json from it.
  if [[ -z "${iopack}" ]]; then
    local tarball tmpd=""
    heartbeat
    tarball="$(npm view "iobroker.admin@${ver}" dist.tarball 2>/dev/null | head -n1 || true)"
    heartbeat
    if [[ -n "${tarball}" ]] && command -v curl >/dev/null 2>&1; then
      tmpd="$(mktemp -d 2>/dev/null || true)"
      if [[ -n "${tmpd}" ]]; then
        if curl -fsSL --max-time 60 "${tarball}" -o "${tmpd}/admin.tgz" 2>/dev/null; then
          iopack="$(tar -xzO -f "${tmpd}/admin.tgz" package/io-package.json 2>/dev/null || true)"
        fi
        rm -rf -- "${tmpd}" 2>/dev/null || true
      fi
      heartbeat
    fi
  fi

  [[ -n "${iopack}" ]] || return 1
  printf '%s' "${iopack}" | node "${ADAPTER_COMPAT_MODULE}" extract
}

# resolve_compatible_admin_version: resolve the newest admin version COMPATIBLE
# with the installed js-controller. Echoes the chosen version on stdout and
# returns 0 on success; returns 1 and echoes nothing when NO compatible version
# can be found (the caller then treats this as fatal -> block_unhealthy). Logs
# its reasoning to the reconcile log. Honors IOB_RECONCILE_DRY_RUN (no network).
#
# Globals set for the caller's diagnostics:
#   ADMIN_COMPAT_CONTROLLER   the installed controller version observed
#   ADMIN_COMPAT_MIN          minimum admin required by the controller (may be empty)
#   ADMIN_COMPAT_REQUIREMENT  the newest-probed admin's controller requirement
resolve_compatible_admin_version() {
  ADMIN_COMPAT_CONTROLLER=""
  ADMIN_COMPAT_REQUIREMENT=""
  ADMIN_COMPAT_MIN=""

  local controller
  controller="$(installed_jscontroller_version)"
  ADMIN_COMPAT_CONTROLLER="${controller}"
  if [[ -z "${controller}" ]]; then
    # Cannot read the controller version: we cannot resolve compatibility, so do
    # NOT pin — fall through to the normal unpinned install (return empty, rc 0).
    log "admin-compat: could not read installed js-controller version; installing admin unpinned"
    return 0
  fi
  log "admin-compat: installed js-controller version is ${controller}"
  # js-controller >= 8 needs admin >= a minimum (see lib/adapter-compat.js
  # ADMIN_MIN_VERSION_FOR_JSC8); empty for older controllers (unchanged behavior).
  local min_admin
  min_admin="$(node "${ADAPTER_COMPAT_MODULE}" min "${controller}" 2>/dev/null || true)"
  ADMIN_COMPAT_MIN="${min_admin}"
  [[ -z "${min_admin}" ]] || log "admin-compat: js-controller ${controller} requires admin >= ${min_admin}"

  if [[ "${IOB_RECONCILE_DRY_RUN}" == "true" ]]; then
    # Dry-run: do not hit the network. Log the intent and leave the install to
    # the normal path (which itself only logs in dry-run).
    log "admin-compat: [dry-run] would resolve newest admin compatible with js-controller ${controller} (no network)"
    return 0
  fi

  # Enumerate candidate admin versions from npm, newest-first, stable only
  # (the pure module drops prereleases and sorts by semver).
  local versions_json ordered
  heartbeat
  versions_json="$(npm view iobroker.admin versions --json 2>/dev/null || true)"
  heartbeat
  if [[ -z "${versions_json}" ]]; then
    log "admin-compat: could not enumerate admin versions from npm; installing admin unpinned"
    return 0
  fi
  # Parse + order newest-first (stable only) in the pure module.
  ordered="$(node "${ADAPTER_COMPAT_MODULE}" sort "${versions_json}" "${min_admin}" 2>/dev/null || true)"
  if [[ -z "${ordered}" && -n "${min_admin}" ]]; then
    log "admin-compat: no stable admin >= ${min_admin} found on npm"
    return 1
  fi
  if [[ -z "${ordered}" ]]; then
    log "admin-compat: no stable admin versions parsed from npm output; installing admin unpinned"
    return 0
  fi

  # Probe newest->oldest, STOP at the first compatible version. Bounded by
  # IOB_ADMIN_COMPAT_PROBE_MAX so we never fetch an unbounded number of files.
  local probed=0 ver range verdict
  local newest_probed_range="" newest_recorded=false
  while IFS= read -r ver; do
    [[ -n "${ver}" ]] || continue
    probed=$((probed + 1))
    if [[ "${probed}" -gt "${IOB_ADMIN_COMPAT_PROBE_MAX}" ]]; then
      log "admin-compat: reached probe limit (${IOB_ADMIN_COMPAT_PROBE_MAX}) without a compatible version"
      break
    fi

    if ! range="$(admin_controller_range_for_version "${ver}")"; then
      log "admin-compat: could not read io-package.json for admin ${ver}; skipping"
      continue
    fi
    if [[ "${newest_recorded}" != "true" ]]; then
      newest_probed_range="${range}"
      ADMIN_COMPAT_REQUIREMENT="${range}"
      newest_recorded=true
    fi

    verdict="$(node "${ADAPTER_COMPAT_MODULE}" check "${controller}" "${range}" 2>/dev/null || true)"
    case "${verdict}" in
      compatible)
        log "admin-compat: admin ${ver} requires js-controller '${range:-<none>}'; compatible with installed ${controller}"
        printf '%s' "${ver}"
        return 0
        ;;
      incompatible)
        log "admin-compat: admin ${ver} requires js-controller '${range}'; not satisfied by installed ${controller}; trying older"
        ;;
      *)
        log "admin-compat: admin ${ver} js-controller requirement '${range}' could not be evaluated; skipping"
        ;;
    esac
  done <<<"${ordered}"

  # Nothing compatible found.
  return 1
}

# admin_recorded_source_below_min: true (rc 0) when js-controller major >= 8 and
# the recorded admin source `iobroker.admin@<version|tag>` resolves to a version
# below the minimum admin. A pin >= the minimum returns 1 (kept as is). A
# URL/GitHub source whose version cannot be determined returns 1 and is logged.
# On rc 0 it sets ADMIN_RECORDED_BELOW_SRC; the caller logs the replacement.
admin_recorded_source_below_min() {
  local src="$1" controller cls status val resolved
  ADMIN_RECORDED_BELOW_SRC=""
  [[ -n "${src}" ]] || return 1
  controller="$(installed_jscontroller_version)"
  [[ -n "${controller}" ]] || return 1
  cls="$(node "${ADAPTER_COMPAT_MODULE}" recorded "${controller}" "${src}" 2>/dev/null || true)"
  status="${cls%% *}"
  val=""
  [[ "${cls}" == *" "* ]] && val="${cls#* }"
  if [[ "${status}" == "tag" ]]; then
    if [[ "${IOB_RECONCILE_DRY_RUN}" == "true" ]]; then
      return 1
    fi
    heartbeat
    resolved="$(npm view "iobroker.admin@${val}" version 2>/dev/null | tail -n1 | awk '{print $NF}' | tr -d "'\"" || true)"
    heartbeat
    if [[ -z "${resolved}" ]]; then
      log "admin-compat: could not resolve recorded admin source ${src} to a version; leaving it untouched"
      return 1
    fi
    cls="$(node "${ADAPTER_COMPAT_MODULE}" recorded "${controller}" "iobroker.admin@${resolved}" 2>/dev/null || true)"
    status="${cls%% *}"
    val="${cls#* }"
  fi
  case "${status}" in
    below)
      ADMIN_RECORDED_BELOW_SRC="${src}"
      return 0
      ;;
    unknown)
      log "admin-compat: recorded admin source ${src} has no determinable version; leaving it untouched (js-controller ${controller} needs admin >= $(node "${ADAPTER_COMPAT_MODULE}" min "${controller}" 2>/dev/null || true))"
      return 1
      ;;
  esac
  return 1
}
# -- Execute the ordered actions ----------------------------------------------
#
# In dry-run mode we log the concrete command instead of running it, so tests
# and diagnostics can assert the mapping without a real ioBroker install.
run() {
  # Advance the liveness heartbeat immediately before AND after each executed
  # command. The before-touch resets the stall clock so a long-but-alive command
  # (a slow `iobroker add` / `npm rebuild`) does not look stalled while it runs;
  # the after-touch records that the step made progress. This is the coarse,
  # per-step liveness signal (no per-command output watchdog by design).
  heartbeat
  if [[ "${IOB_RECONCILE_DRY_RUN}" == "true" ]]; then
    log "[dry-run] $*"
    heartbeat
    return 0
  fi
  # Capture the command's exit status without letting `set -e` abort here: the
  # callers decide how to react to a failure (the planner's required install/
  # rebuild steps are invoked bare so their failure still propagates), and we
  # want the after-touch to run regardless. `|| rc=$?` keeps the pipeline's
  # status in `rc` while neutralising set -e for this one line.
  local rc=0
  "$@" || rc=$?
  heartbeat
  return "${rc}"
}

# bootstrap_admin_instance: create the admin.0 instance on a FRESH install.
#
# Reconciliation installs adapter CODE only; it never creates instances, because
# the desired set is normally derived from instances that already exist. The
# fresh-install `admin` seed is the sole exception: a brand-new container has the
# admin CODE installed but no `admin.0` INSTANCE, so js-controller starts with
# nothing to run and the Admin UI never comes up (the container appears to hang
# after "starting js-controller"). This creates that first instance, the same
# thing the classic ioBroker images do with `iobroker add admin 0` on first boot.
#
# Idempotent + safe:
#   * Only called when fresh_install=true (once per new Data_Volume).
#   * Skips if an admin instance already exists (guards against a double run and
#     against `iobroker add` failing on an existing singleton instance).
#   * Non-fatal: if instance creation fails we WARN and still start js-controller
#     rather than blocking — the operator can create the instance from the CLI.
#     A missing Admin UI is a degraded start, not a reason to crash-loop.
bootstrap_admin_instance() {
  # In dry-run we only log the intended command (tests assert the mapping).
  if [[ "${IOB_RECONCILE_DRY_RUN}" == "true" ]]; then
    log "admin instance bootstrap: would create admin.0 (fresh install)"
    run iobroker add admin 0 --enabled || true
    summary_add_action "admin-instance-bootstrap: dry-run (admin.0)"
    return 0
  fi

  # Already have an admin instance? Then this is not really a first boot for
  # admin (e.g. a re-run against a partially-initialized volume); do nothing.
  local existing rc=0
  existing="$(_iobroker_list_instances_raw 2>/dev/null | grep -E 'system\.adapter\.admin\.[0-9]+' || true)"
  if [[ -n "${existing}" ]]; then
    log "admin instance bootstrap: admin instance already exists; skipping"
    summary_add_action "admin-instance-bootstrap: skipped (already exists)"
    return 0
  fi

  log "admin instance bootstrap: creating admin.0 (fresh install; setup UI)"
  run iobroker add admin 0 --enabled || rc=$?
  if [[ "${rc}" -eq 0 ]]; then
    log "admin instance bootstrap: admin.0 created and enabled"
    summary_add_action "admin-instance-bootstrap: created admin.0"
  else
    # Non-fatal: warn and continue to start js-controller. The Admin UI will be
    # absent until the operator creates the instance, but blocking/crash-looping
    # would be worse than a degraded-but-running host.
    log "admin instance bootstrap: WARNING could not create admin.0 (exit ${rc}); starting anyway." \
      "Create it later with: iobroker add admin 0"
    summary_add_action "admin-instance-bootstrap: FAILED (exit ${rc}; non-fatal)"
  fi
  return 0
}

# run_install: like `run`, but (1) paces successful installs with IOB_INSTALL_SETTLE
# and (2) retries the TRANSIENT pre-controller DB races an `iobroker install`/
# `iobroker url` invocation can hit while js-controller is not yet running. Two
# flavours, depending on the configured DB backend:
#
# 1. jsonl (file) backend — DB-file LOCK race (the primary problem). js-controller
#    is NOT running yet during reconcile, so every CLI invocation stands up its
#    OWN transient in-memory jsonl server that opens and file-LOCKS objects.jsonl
#    / states.jsonl for the duration of that one call, then releases the lock as
#    the process exits. Because that release is not perfectly synchronous with
#    process exit (the server shuts down slightly after the CLI returns), running
#    the NEXT sequential install IMMEDIATELY races the lagging release and can
#    fail to acquire — or hang — with:
#        Server Cannot start inMem-objects on port 9001: Failed to lock DB file "...objects.jsonl"!
#    The main fix is the IOB_INSTALL_SETTLE pause between successful installs (see
#    below), which lets each transient server unlock before the next call opens
#    the file; the retry here is the residual safety net. (A remote slave that
#    keeps reconnecting to the master's DB port can also hold a transient server
#    alive longer, widening the window — the entrypoint binds the DB to loopback
#    for the install phase so a slave cannot reach it, see entrypoint.sh.)
#
# 2. transient CONNECTION drop while a sibling transient server is not (yet)
#    listening. Between the per-call servers of case 1 there are brief windows
#    where the CLI's client half tries to reach objects/states (ports 9001/9000)
#    but no server is listening at that instant, so the connection is refused or
#    closed mid-operation. ioBroker's client transport surfaces these as
#    ioredis-style errors REGARDLESS of the configured backend (the jsonl client
#    speaks the same protocol), e.g.:
#        States database error: connect ECONNREFUSED 127.0.0.1:9000
#        Error: Connection is closed.
#    (also ECONNRESET / ETIMEDOUT). OBSERVED on this project's jsonl setup: a
#    master's first install phase produced a flood of these against 127.0.0.1:9000
#    and a `Connection is closed.` on an `iobroker url` install that then
#    succeeded after a restart — the hallmark of a startup timing race, not a real
#    failure. The same messages would also apply to a genuine Redis backend, but
#    that has NOT been tested here; the patterns are matched purely because they
#    are what the jsonl transport emits during these gaps.
#
# Both are timing races, not genuine failures, so we absorb them by retrying the
# SAME command a few times with a short backoff when — and only when — the output
# matches one of these known-transient patterns. Any OTHER failure (including
# Redis auth errors like NOAUTH/WRONGPASS, if Redis is ever used) returns
# immediately so genuine problems still surface to the caller.
#
# Captures combined output so it can both inspect it AND surface it to the log.
IOB_INSTALL_LOCK_RETRIES="${IOB_INSTALL_LOCK_RETRIES:-6}"
IOB_INSTALL_LOCK_BACKOFF="${IOB_INSTALL_LOCK_BACKOFF:-2}"
# IOB_INSTALL_TIMEOUT bounds how long a SINGLE install attempt may run before it
# is aborted and treated as a failed (lock-like) attempt. Without this, a
# `iobroker install`/`iobroker url` that HANGS instead of exiting (e.g. its
# transient jsonl server blocks forever waiting on a DB file lock held by another
# process) freezes the whole start: the command-substitution below never returns,
# no further attempt is logged, and only a manual container restart recovers.
# This is the real-world hang we observed. The default is generous (a large
# adapter install on a slow link is legitimately slow), but finite. Set to 0 to
# disable the timeout entirely (revert to the old unbounded behavior).
IOB_INSTALL_TIMEOUT="${IOB_INSTALL_TIMEOUT:-900}"
# IOB_INSTALL_SETTLE is the short pause (seconds) after a SUCCESSFUL DB-touching
# install call, before the next one starts. This is the primary fix for the
# self-collision that caused the "Failed to lock DB file" hang on a master's
# first start: with js-controller not yet running, each `iobroker install`/`url`
# stands up its OWN transient jsonl DB server that file-locks objects.jsonl /
# states.jsonl and releases the lock only slightly AFTER the CLI process exits.
# Running the next install immediately then races that lagging release and can
# fail to acquire the lock — or hang. A brief settle lets the previous server
# fully tear down and unlock before the next call opens the file, so sequential
# installs stop stepping on each other. Default 2s; set 0 to disable.
IOB_INSTALL_SETTLE="${IOB_INSTALL_SETTLE:-2}"
run_install() {
  if [[ "${IOB_RECONCILE_DRY_RUN}" == "true" ]]; then
    heartbeat
    log "[dry-run] $*"
    heartbeat
    return 0
  fi

  # Prefix the command with `timeout` when it is available and a positive limit
  # is configured, so a single hung attempt is aborted (exit 124) rather than
  # blocking forever. `timeout` forwards the command's own exit code otherwise.
  # If `timeout` is missing (unexpected on the runtime image) we run bare.
  local -a runner=()
  if [[ "${IOB_INSTALL_TIMEOUT}" =~ ^[0-9]+$ ]] && [[ "${IOB_INSTALL_TIMEOUT}" -gt 0 ]] \
    && command -v timeout >/dev/null 2>&1; then
    runner=(timeout "${IOB_INSTALL_TIMEOUT}")
  fi

  local attempt=1 rc=0 out
  while :; do
    heartbeat
    rc=0
    out="$("${runner[@]}" "$@" 2>&1)" || rc=$?
    # Always echo the tool's own output so `docker logs` keeps its detail.
    [[ -n "${out}" ]] && printf '%s\n' "${out}" >&2
    heartbeat

    if [[ "${rc}" -eq 0 ]]; then
      # Let the transient DB server this call started fully tear down and release
      # its objects.jsonl / states.jsonl lock before the next install opens the
      # file, so sequential installs do not race the lagging lock release.
      if [[ "${IOB_INSTALL_SETTLE}" =~ ^[0-9]+$ ]] && [[ "${IOB_INSTALL_SETTLE}" -gt 0 ]]; then
        sleep "${IOB_INSTALL_SETTLE}"
      fi
      return 0
    fi

    # A timeout (exit 124) means the attempt hung — most likely on the same DB
    # file-lock contention the lock retry handles, just manifesting as a stall
    # rather than a clean error. Treat it as a retryable lock-like failure so a
    # single stuck attempt does not doom the whole install, but keep it bounded
    # by the SAME retry count so we can never loop forever.
    if [[ "${rc}" -eq 124 ]]; then
      log "  attempt timed out after ${IOB_INSTALL_TIMEOUT}s (treating as busy/stalled)"
      if [[ "${attempt}" -lt "${IOB_INSTALL_LOCK_RETRIES}" ]]; then
        log "  retrying (attempt $((attempt + 1))/${IOB_INSTALL_LOCK_RETRIES}) in ${IOB_INSTALL_LOCK_BACKOFF}s"
        sleep "${IOB_INSTALL_LOCK_BACKOFF}"
        attempt=$((attempt + 1))
        continue
      fi
      log "  still timing out after ${IOB_INSTALL_LOCK_RETRIES} attempts; giving up on this command"
      return "${rc}"
    fi

    # Retry ONLY the known-transient pre-controller DB races; everything else is
    # a real failure. Two patterns (see the header comment):
    #   * file-lock race: "Failed to lock DB file" / "Cannot start inMem-*"
    #   * connection-gap drop: "Connection is closed" / ECONNRESET /
    #     ECONNREFUSED / ETIMEDOUT (emitted by the client transport when a sibling
    #     transient server is not listening at that instant; seen on jsonl here).
    #     Deliberately NOT matched: NOAUTH / WRONGPASS (genuine auth/config
    #     errors, never transient — relevant only if Redis is ever used).
    if printf '%s' "${out}" | grep -qiE \
      'Failed to lock DB file|Cannot start inMem-(objects|states)|Connection is closed|ECONNRESET|ECONNREFUSED|ETIMEDOUT'; then
      if [[ "${attempt}" -lt "${IOB_INSTALL_LOCK_RETRIES}" ]]; then
        log "  transient DB race (attempt ${attempt}/${IOB_INSTALL_LOCK_RETRIES}); retrying in ${IOB_INSTALL_LOCK_BACKOFF}s"
        sleep "${IOB_INSTALL_LOCK_BACKOFF}"
        attempt=$((attempt + 1))
        continue
      fi
      log "  transient DB race still failing after ${IOB_INSTALL_LOCK_RETRIES} attempts; giving up on this command"
    fi
    return "${rc}"
  done
}

# Iterate over the plan lines. Empty plan (no steps) is valid and does nothing.
while IFS=$'\t' read -r action args_rest; do
  [[ -n "${action}" ]] || continue
  # Mark progress at the start of every plan step so the heartbeat advances even
  # for steps that do not go through run() (e.g. a pure log line).
  heartbeat
  # Split the tab-separated remainder back into an array of arguments.
  args=()
  if [[ -n "${args_rest}" ]]; then
    IFS=$'\t' read -r -a args <<<"${args_rest}"
  fi

  # Phase gating: the entrypoint may run reconciliation in two passes around
  # database configuration (see IOB_RECONCILE_PHASE above). "init" performs only
  # the init-default-config action; "install" performs everything else; "all"
  # (default) performs the whole plan. Skipping is silent so the two-pass log
  # stays clean.
  case "${IOB_RECONCILE_PHASE}" in
    init)
      [[ "${action}" == "init-default-config" ]] || continue
      ;;
    install)
      [[ "${action}" != "init-default-config" ]] || continue
      ;;
    all) : ;;
    *)
      log "unknown IOB_RECONCILE_PHASE='${IOB_RECONCILE_PHASE}'; treating as 'all'"
      ;;
  esac

  case "${action}" in
    init-default-config)
      # Empty Data_Volume: initialize default ioBroker config + state (Req 8.6).
      # The fresh-install `admin` bootstrap is NOT done here; `admin` was seeded
      # into the desired set above, so it is installed by the install-missing
      # step below (when the registry is reachable) — a single install path for
      # both the fresh admin bootstrap and normal adapter convergence.
      log "initializing default ioBroker config and state (empty Data_Volume)"
      # `iobroker setup first` is required: if it fails, reconciliation cannot
      # continue and the script must abort non-zero (the entrypoint then refuses
      # to start js-controller). Capture the outcome for the summary WITHOUT
      # letting the `if` swallow the failure — re-raise it via `exit` so the
      # behavior matches the original bare invocation under `set -e`.
      idc_rc=0
      run iobroker setup first || idc_rc=$?
      if [[ "${idc_rc}" -eq 0 ]]; then
        summary_add_action "init-default-config: ok"
      else
        summary_add_action "init-default-config: FAILED (exit ${idc_rc})"
        RECONCILE_OUTCOME="failed"
        exit "${idc_rc}"
      fi
      ;;

    install-missing)
      # Registry reachable: install the Data_Volume adapters not already present
      # in node_modules (content-based convergence, Req 8.9/8.10). On a fresh
      # node_modules this is the full desired set (including the bootstrapped
      # admin); on a populated one it is only the difference.
      if [[ ${#args[@]} -eq 0 ]]; then
        log "install-missing: node_modules already has the desired adapter set"
        summary_add_action "install-missing: nothing to install (already converged)"
      else
        log "installing missing adapters (${#args[@]}): ${args[*]}"
        # has_enabled_instance: is <adapter> in the enabled-instance set (newline
        # list captured in the observation snapshot)?
        #
        # FAIL SAFE: if the enabled-instance query could NOT be determined
        # (ENABLED_INSTANCE_QUERY_OK=false — e.g. `iobroker list instances`
        # failed or timed out), we CANNOT prove the adapter has no enabled
        # instance, so we must not tolerate a failed install for it. Return true
        # in that case so `tolerate-no-instance` treats the failure as fatal
        # (block) rather than silently continuing. When the query succeeded we
        # answer precisely from the captured set.
        has_enabled_instance() {
          local a="$1"
          if [[ "${ENABLED_INSTANCE_QUERY_OK}" != "true" ]]; then
            return 0  # indeterminate -> assume it has one (fail safe)
          fi
          printf '%s\n' "${enabled_instance_list}" | grep -qxF "${a}"
        }
        install_failures=()          # human-readable "<adapter> (...)" for logging
        install_failures_fatal=()    # subset that violates the active policy
        for adapter in "${args[@]}"; do
          # Choose the install COMMAND based on where the adapter was originally
          # installed FROM (common.installedFrom, recorded in the objects DB):
          #
          #   * repo adapter (empty source, or a bare unversioned
          #     `iobroker.<name>`) -> `iobroker install <name>` installs ONLY the
          #     adapter code from the configured repository; it does NOT create an
          #     instance. That is exactly what reconciliation needs: the desired
          #     set is derived from the instances already recorded in the
          #     Data_Volume (the source of truth), so the instances exist already
          #     and our job is purely to converge node_modules to match. (Using
          #     `iobroker add` would instead try to CREATE an instance,
          #     duplicating it and hard-failing for singleton adapters, e.g. on a
          #     multihost slave sharing the master's DB.)
          #
          #   * non-repo OR pinned adapter (GitHub tarball, custom URL, npm spec,
          #     or a PINNED registry spec `iobroker.<name>@<version-or-tag>` such
          #     as a beta/"latest"-repo install like `iobroker.nut2@latest`)
          #     -> `iobroker url <source>`. These CANNOT reliably be installed by
          #     name: `iobroker install <name>` resolves the name in the currently
          #     ACTIVE repository only, so an adapter that came from the beta repo
          #     (or is pinned to a version the active repo no longer offers) fails
          #     with "Unknown packet name <name>. Please install ... using iobroker
          #     url". `iobroker url` runs `npm install <source>` directly, so we
          #     reinstall the code from the SAME source js-controller originally
          #     recorded; a container recreate then faithfully rebuilds the
          #     recorded adapter set regardless of where each adapter came from or
          #     which repository is active. `iobroker url` likewise installs code
          #     without creating instances.
          # record_failure: note a failed install and decide, per the active
          # IOB_ADAPTER_INSTALL_FAILURE_POLICY, whether THIS failure is fatal.
          #   strict               -> always fatal
          #   tolerate-no-instance -> fatal only if the adapter has an enabled
          #                           instance on this host
          #   tolerate-all         -> never fatal
          record_failure() {
            local a="$1" detail="$2"
            install_failures+=("${detail}")
            case "${IOB_ADAPTER_INSTALL_FAILURE_POLICY}" in
              strict)
                install_failures_fatal+=("${detail}")
                ;;
              tolerate-no-instance)
                if has_enabled_instance "${a}"; then
                  if [[ "${ENABLED_INSTANCE_QUERY_OK}" == "true" ]]; then
                    install_failures_fatal+=("${detail} [has enabled instance]")
                  else
                    install_failures_fatal+=("${detail} [enabled-instance state unknown; failing safe]")
                  fi
                fi
                ;;
              tolerate-all) : ;;
            esac
          }

          # Repair guard: if the adapter's directory is PRESENT but INCOMPLETE
          # (adapter_dir_complete fails), npm would see the requested version as
          # already satisfied and short-circuit to "up to date" WITHOUT
          # re-extracting the tarball — leaving the partial tree unrepaired
          # (this is exactly how a missing iobroker.admin/adminWww survives a
          # reinstall). Remove the stale directory first so `iobroker install` /
          # `iobroker url` re-extract a complete package. Only touch dirs that
          # are present-but-incomplete: a complete dir would not be in the
          # install list (installed_adapters counts it), and a wholly absent one
          # needs no removal. Best-effort; a failed remove still lets the install
          # attempt proceed.
          adapter_dir="${IOB_NODE_MODULES_DIR}/iobroker.${adapter}"
          if [[ -d "${adapter_dir}" ]] && ! adapter_dir_complete "${adapter_dir}"; then
            log "  ${adapter}: present but incomplete install; removing ${adapter_dir} to force a clean re-extract"
            if [[ "${IOB_RECONCILE_DRY_RUN}" != "true" ]]; then
              rm -rf -- "${adapter_dir}" 2>/dev/null \
                || log "  ${adapter}: WARNING could not remove ${adapter_dir}; reinstall may not repair the tree"
            fi
          fi

          # Fresh-install admin / js-controller COMPATIBILITY bootstrap.
          #
          # ONLY on a fresh install, and ONLY for `admin`: the newest STABLE
          # admin can require a newer js-controller than the image ships. Resolve
          # the newest admin version COMPATIBLE with the installed controller and
          # install THAT exact version via `iobroker url iobroker.admin@<ver>`,
          # rather than the unpinned `iobroker install admin`. If NO compatible
          # version exists this is FATAL: block_unhealthy (never exit). This does
          # NOT touch any other adapter or a normal (non-fresh) restart.
          # Also applies to a bare repo-name admin install on a non-fresh start
          # (e.g. node_modules volume reset) when the controller is >= 8, where
          # the repo admin may be older than the required minimum. A recorded
          # url/pinned source is left alone.
          admin_compat_apply=false
          ADMIN_RECORDED_BELOW_SRC=""
          if [[ "${adapter}" == "admin" ]]; then
            if [[ "${fresh_install}" == "true" ]]; then
              admin_compat_apply=true
            elif ! source_is_url "$(adapter_install_source admin)" \
              && [[ -n "$(node "${ADAPTER_COMPAT_MODULE}" min "$(installed_jscontroller_version)" 2>/dev/null || true)" ]]; then
              admin_compat_apply=true
            elif admin_recorded_source_below_min "$(adapter_install_source admin)"; then
              # Recorded pin (or tag) resolves below the minimum for js-controller >= 8.
              admin_compat_apply=true
            fi
          fi
          if [[ "${admin_compat_apply}" == "true" ]]; then
            admin_pinned=""
            admin_rc=0
            admin_pinned="$(resolve_compatible_admin_version)" || admin_rc=$?
            if [[ "${admin_rc}" -ne 0 ]]; then
              # Resolver exhausted all candidates without a compatible version.
              block_unhealthy "no compatible iobroker.admin version found for the installed js-controller ${ADMIN_COMPAT_CONTROLLER:-unknown}: the newest admin requires js-controller '${ADMIN_COMPAT_REQUIREMENT:-unknown}'${ADMIN_COMPAT_MIN:+; js-controller >= 8 also needs admin >= ${ADMIN_COMPAT_MIN}}. Bake a newer js-controller into the image or pin an older admin. (Fresh-install admin bootstrap cannot proceed.)"
            fi
            if [[ -n "${admin_pinned}" ]]; then
              if [[ -n "${ADMIN_RECORDED_BELOW_SRC:-}" ]]; then
                admin_jsc_ver="$(installed_jscontroller_version)"
                log "  admin: recorded source ${ADMIN_RECORDED_BELOW_SRC} is below the minimum $(node "${ADAPTER_COMPAT_MODULE}" min "${admin_jsc_ver}" 2>/dev/null || true) required with js-controller ${admin_jsc_ver%%.*}; installing ${admin_pinned} instead"
              fi
              log "  admin: installing compatibility-resolved version ${admin_pinned}"
              if run_install iobroker url "iobroker.admin@${admin_pinned}"; then
                SUMMARY_INSTALL_OK+="${adapter}"$'\n'
                summary_add_action "admin-compat: installed iobroker.admin@${admin_pinned}"
              else
                record_failure "${adapter}" "${adapter} (url: iobroker.admin@${admin_pinned})"
                SUMMARY_INSTALL_FAIL+="${adapter}"$'\n'
              fi
              continue
            fi
            # Empty pin with rc 0: resolution was skipped (dry-run, or the
            # controller/version lookup was unavailable). Fall through to the
            # normal unpinned install path below.
          fi

          src="$(adapter_install_source "${adapter}")"
          if source_is_url "${src}"; then
            log "  ${adapter}: installing from recorded source: ${src}"
            if run_install iobroker url "${src}"; then
              SUMMARY_INSTALL_OK+="${adapter}"$'\n'
            else
              record_failure "${adapter}" "${adapter} (url: ${src})"
              SUMMARY_INSTALL_FAIL+="${adapter}"$'\n'
            fi
          else
            [[ -n "${src}" ]] && log "  ${adapter}: repo install (source: ${src})" \
              || log "  ${adapter}: repo install"
            if run_install iobroker install "${adapter}"; then
              SUMMARY_INSTALL_OK+="${adapter}"$'\n'
            else
              record_failure "${adapter}" "${adapter}"
              SUMMARY_INSTALL_FAIL+="${adapter}"$'\n'
            fi
          fi
        done

        # Apply the install-failure policy. Tolerated failures are logged as a
        # warning and we continue (js-controller will simply report the missing
        # adapters as failing instances). A failure that VIOLATES the policy is
        # not tolerated: rather than exit (which the restart policy would turn
        # into a crash loop, re-installing the working adapters every cycle) we
        # BLOCK the container in an unhealthy state so the problem is visible and
        # actionable without thrashing (see block_unhealthy).
        if [[ ${#install_failures[@]} -gt 0 ]]; then
          log "WARNING: ${#install_failures[@]} adapter(s) could not be installed: ${install_failures[*]}"
          log "install-failure policy: ${IOB_ADAPTER_INSTALL_FAILURE_POLICY}"
        fi
        if [[ ${#install_failures_fatal[@]} -gt 0 ]]; then
          block_unhealthy "adapter install failed and is not tolerated by policy '${IOB_ADAPTER_INSTALL_FAILURE_POLICY}': ${install_failures_fatal[*]}"
        fi
        if [[ ${#install_failures[@]} -gt 0 ]]; then
          log "continuing despite ${#install_failures[@]} tolerated install failure(s)"
        fi
        # Record the install-missing outcome for the summary. If we reached here
        # (block_unhealthy exits otherwise), any failures were tolerated.
        installed_ok=$(( ${#args[@]} - ${#install_failures[@]} ))
        if [[ ${#install_failures[@]} -gt 0 ]]; then
          summary_add_action "install-missing: ${installed_ok} ok, ${#install_failures[@]} tolerated failure(s)"
        else
          summary_add_action "install-missing: ${installed_ok} installed, 0 failures"
        fi
      fi

      # Fresh-install admin INSTANCE bootstrap.
      #
      # install-missing only installs adapter CODE, never instances — because the
      # desired set is normally derived from instances that ALREADY exist in the
      # Data_Volume (reconciliation just converges node_modules to match). The
      # fresh-install bootstrap is the one exception: on a brand-new container
      # `admin` is seeded into the desired set with NO pre-existing instance, so
      # after its code is installed there is still no `admin.0` for js-controller
      # to run — nothing binds the Admin UI port and the container looks "hung".
      # So on a fresh install we additionally CREATE the admin.0 instance here,
      # after the code is present. This mirrors what the classic ioBroker images
      # do (`iobroker add admin 0` on first boot) and is what actually brings the
      # setup UI up.
      #
      # Gated on fresh_install so it runs ONCE per new Data_Volume: a normal
      # restart has fresh_install=false (admin already has an instance recorded),
      # and a multihost slave never sets fresh_install on the shared DB either.
      # Guarded by an existence check so it is idempotent even if reached twice.
      if [[ "${fresh_install}" == "true" ]]; then
        bootstrap_admin_instance
      fi
      ;;

    npm-rebuild)
      # Node ABI mismatch: the persisted native modules were compiled for a
      # DIFFERENT Node ABI than the one now running (e.g. a Node-major image
      # upgrade, 22 -> 24). Make them loadable again. (Req 8.12)
      #
      # The runtime image is TOOLCHAIN-FREE by design, so a source `npm rebuild`
      # of a NAN module cannot work there — and worse, a failed build can DELETE
      # the stale binary, leaving the module unloadable with no way back. So the
      # repair is split by WHO can authoritatively provide a correct-ABI binary:
      #
      #   1. Modules the IMAGE ships (js-controller's diskusage + unix-dgram):
      #      the build stage already compiled them against THIS image's Node and
      #      stashed them under IOB_NATIVE_SEED_DIR (outside the volume mount).
      #      We OVERLAY those pristine binaries onto the volume — a copy, not a
      #      compile — which always works regardless of the toolchain.
      #
      #   2. Modules only present in the volume (e.g. an adapter's own native
      #      dep): the image has no seed for these. We attempt a real
      #      `npm rebuild` ONLY if a toolchain is actually present; otherwise we
      #      cannot fix them here. These are the optional/fallback cases
      #      (ssh2/cpu-features via plugin-docker's remote-SSH path, etc.), so a
      #      failure is DEGRADED to a warning, never a fatal crash-loop.
      #
      # The ABI marker is advanced ONLY after we VERIFY the image-shipped modules
      # actually load under the running Node (seed_modules_all_load), so we never
      # again paper over a broken binding the way the old single-marker scheme
      # did.
      nrb_warnings=()

      # --- 1. Overlay image-shipped native modules from the pristine seed -----
      seed_mods="$(seed_native_modules)"
      if [[ -n "${seed_mods}" ]]; then
        log "npm-rebuild: overlaying image-shipped native modules from seed instead of recompiling (toolchain-free runtime)"
        if overlay_native_seed; then
          summary_add_action "native-seed: overlaid image modules ($(printf '%s' "${seed_mods}" | tr '\n' ' ' | sed 's/ *$//'))"
        else
          nrb_warnings+=("could not overlay image native modules from ${IOB_NATIVE_SEED_DIR}")
        fi
      else
        log "npm-rebuild: no image native-module seed found; nothing to overlay"
      fi

      # --- 2. Handle any affected modules NOT covered by the image seed -------
      # Compute affected-but-not-seeded modules (args are the planner's affected
      # list; the seed covers the image-shipped ones). In dry-run we skip the
      # set math and real rebuild so tests observe deterministic behavior.
      if [[ "${IOB_RECONCILE_DRY_RUN}" != "true" && ${#args[@]} -gt 0 ]]; then
        uncovered=()
        for m in "${args[@]}"; do
          if ! printf '%s\n' "${seed_mods}" | grep -qxF -- "${m}"; then
            uncovered+=("${m}")
          fi
        done
        if [[ ${#uncovered[@]} -gt 0 ]]; then
          if build_tools_available; then
            log "npm-rebuild: toolchain present; rebuilding ${#uncovered[@]} non-image module(s) from source: ${uncovered[*]}"
            urc=0
            run npm rebuild "${uncovered[@]}" || urc=$?
            if [[ "${urc}" -eq 0 ]]; then
              summary_add_action "npm-rebuild: ok (${#uncovered[@]} non-image module(s))"
            else
              nrb_warnings+=("source rebuild of ${uncovered[*]} failed (exit ${urc}); these are optional/fallback natives, continuing")
            fi
          else
            # No compiler: cannot repair these in place. They are the
            # optional/fallback adapter natives, so we warn and start rather
            # than refuse (Req 8.13-style graceful degradation).
            nrb_warnings+=("no build toolchain to rebuild non-image native module(s): ${uncovered[*]}; these are optional/fallback, continuing")
          fi
        fi
      fi

      # --- 3. Advance the ABI marker ONLY if the image modules truly load ------
      # Skipped in dry-run so tests observe only the overlay decision. On the
      # real path we require every seeded module to load before advancing the
      # marker; otherwise we leave the marker stale so a later start (or a fixed
      # seed) retries the repair instead of silently masking a broken binding.
      if [[ "${IOB_RECONCILE_DRY_RUN}" != "true" ]]; then
        if seed_modules_all_load; then
          if node -e 'process.stdout.write(String(process.versions.modules))' \
              > "${IOB_NODE_MODULES_DIR}/.node-abi" 2>/dev/null; then
            log "npm-rebuild: image native modules verified loadable; updated ABI marker to running Node ABI"
          else
            log "npm-rebuild: WARNING could not update ABI marker (continuing; may re-run repair next start)"
          fi
        else
          nrb_warnings+=("image native modules still not loadable after overlay; leaving ABI marker stale to retry next start")
        fi
      fi

      # --- 4. Surface any degraded outcomes as warnings (never fatal here) ----
      if [[ ${#nrb_warnings[@]} -gt 0 ]]; then
        for w in "${nrb_warnings[@]}"; do
          log "WARNING: npm-rebuild: ${w}"
          summary_add_action "npm-rebuild: WARN ${w}"
        done
      fi
      ;;

    warn-and-start)
      # A condition prevents full reconciliation (registry unreachable with no
      # persisted modules, or an unrebuildable ABI mismatch). Log a clear
      # warning naming the reason and STILL start (Req 8.11, 8.13). This is not
      # a failure -> do not exit non-zero.
      reason="${args[0]:-reconciliation incomplete}"
      log "WARNING: ${reason}"
      summary_add_action "warn-and-start: ${reason}"
      ;;

    *)
      log "unexpected action from reconciliation planner: '${action}'"
      summary_add_action "unexpected-action: '${action}'"
      RECONCILE_OUTCOME="failed"
      exit 1
      ;;
  esac
done <<<"${plan}"

# Reached the end of the plan without a fatal error or a block: this run is a
# success (the EXIT trap writes the summary with this outcome). A no-op init
# pass on a populated volume also lands here, which is correct.
RECONCILE_OUTCOME="ok"
log "reconciliation complete; starting Iobroker_Runtime"
exit 0
