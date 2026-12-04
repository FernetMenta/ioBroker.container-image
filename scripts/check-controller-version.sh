#!/usr/bin/env bash
# check-controller-version.sh - block startup when a mounted node_modules
# volume shadows the image's js-controller with a DIFFERENT version.
#
# A mounted node_modules volume hides the image's own copy, so after pulling a
# new image the container would silently keep running the OLD (or, after a
# rollback, the NEWER) js-controller from the volume. The image records the
# js-controller version it was built with in IOB_IMAGE_JSC_VERSION_FILE (outside
# the node_modules path, so the volume cannot hide it). This script compares it
# with the version actually present in ${IOBROKER_DIR}/node_modules.
#
# Exit codes: 0 start normally (match, skipped, or opted out);
#             1 version mismatch (the entrypoint then idles instead of exiting);
#             2 invalid IOB_ALLOW_CONTROLLER_VERSION_MISMATCH value.
#
# Lenient cases (start normally): no marker file (older image), no controller in
# the volume yet (empty/fresh volume; seeded or reported by the later
# "js-controller not found" check), or an unreadable/unparsable volume
# package.json (warning only: the mismatch is unknown, not proven).
#
# Opt out with IOB_ALLOW_CONTROLLER_VERSION_MISMATCH=true (loud warning, start).
set -u
IOBROKER_DIR="${IOBROKER_DIR:-/opt/iobroker}"
MARKER="${IOB_IMAGE_JSC_VERSION_FILE:-/opt/iobroker-image/js-controller-version}"
VOLUME_PKG="${IOBROKER_DIR}/node_modules/iobroker.js-controller/package.json"
log() { echo "entrypoint: $*" >&2; }

allow="${IOB_ALLOW_CONTROLLER_VERSION_MISMATCH:-false}"
allow="${allow,,}"
case "${allow}" in
  true | false) ;;
  *)
    log "invalid IOB_ALLOW_CONTROLLER_VERSION_MISMATCH='${IOB_ALLOW_CONTROLLER_VERSION_MISMATCH}' (expected true or false)"
    exit 2
    ;;
esac

if [[ ! -r "${MARKER}" ]]; then
  log "no image js-controller version marker (${MARKER}); skipping volume version check"
  exit 0
fi
image_ver="$(tr -d '[:space:]' <"${MARKER}" 2>/dev/null || true)"
if [[ -z "${image_ver}" ]]; then
  log "image js-controller version marker is empty; skipping volume version check"
  exit 0
fi
if [[ ! -e "${VOLUME_PKG}" ]]; then
  log "no js-controller in ${IOBROKER_DIR}/node_modules yet; skipping volume version check"
  exit 0
fi
volume_ver="$(node -p "require(process.argv[1]).version" "${VOLUME_PKG}" 2>/dev/null || true)"
if [[ -z "${volume_ver}" || "${volume_ver}" == "undefined" ]]; then
  log "WARNING: cannot read the js-controller version from ${VOLUME_PKG}; skipping volume version check"
  exit 0
fi
if [[ "${volume_ver}" == "${image_ver}" ]]; then
  log "js-controller ${volume_ver} in node_modules matches the image"
  exit 0
fi

if [[ "${allow}" == "true" ]]; then
  {
    echo "entrypoint: ================================================================"
    echo "entrypoint: WARNING: js-controller version MISMATCH (continuing anyway)"
    echo "entrypoint:   image was built with js-controller ${image_ver}"
    echo "entrypoint:   node_modules volume contains    ${volume_ver}"
    echo "entrypoint: The container runs the volume's copy (${volume_ver}), NOT the image's."
    echo "entrypoint: IOB_ALLOW_CONTROLLER_VERSION_MISMATCH=true is set. Remove it once you"
    echo "entrypoint: reset the node_modules volume (see docs/upgrading.md)."
    echo "entrypoint: ================================================================"
  } >&2
  exit 0
fi

cat >&2 <<MSG
entrypoint: ERROR: js-controller version mismatch, not starting.
entrypoint:   image was built with js-controller ${image_ver}
entrypoint:   node_modules volume contains    ${volume_ver}
entrypoint: The mounted node_modules volume (${IOBROKER_DIR}/node_modules) hides the
entrypoint: image's own copy, so the container would keep running js-controller
entrypoint: ${volume_ver} instead of ${image_ver} (this applies to upgrades and downgrades).
entrypoint:
entrypoint: To fix: remove the node_modules volume so it is recreated from this image.
entrypoint: Your iobroker-data volume is NOT touched (needs internet to reinstall adapters):
entrypoint:   docker compose down
entrypoint:   docker volume ls                  # find the volume mounted at ${IOBROKER_DIR}/node_modules
entrypoint:   docker volume rm <node_modules volume>   # may carry a compose-project prefix, e.g. iobroker_iobroker-node
entrypoint:   docker compose up -d
entrypoint: Podman: use "podman compose down", "podman volume ls", "podman volume rm <volume>".
entrypoint:
entrypoint: To start anyway with the js-controller from the volume (e.g. testing a pinned
entrypoint: older controller), set IOB_ALLOW_CONTROLLER_VERSION_MISMATCH=true.
entrypoint: See docs/upgrading.md and docs/environment-variables.md.
MSG
exit 1
