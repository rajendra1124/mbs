#!/usr/bin/env bash
#
# Restart the MBS core network functions to clear accumulated MBS sessions and
# free the MB-SMF TMGI pool.
#
# Why this is needed: the AF/AS create-session test skips MBS session release
# (the container image crashes on release), so every activation leaks a TMGI /
# MBS context. Once the pool is exhausted, MB-SMF answers TMGI allocation with
# "403 Forbidden: Cannot allocate [tmgiNumber] of TMGIs" and
# docs/activate-live-mbs.sh fails at session creation. Restarting these NFs
# resets that in-memory state.
#
# NOTE: restarting amf_with_mbs drops the gNB N2 (NGAP) connection. After this
# script, (re)start the gNB with docs/run-gnb.sh so it re-runs NG Setup and
# re-activates MBS (run-gnb.sh auto-activates once the gNB connects).
#
# Env overrides:
#   MBS_NFS="smf_mb-smf upf_mb-upf amf_with_mbs"   NFs to restart (in order)
#   READY_TIMEOUT=40                               seconds to wait per readiness check
set -euo pipefail

MBS_NFS="${MBS_NFS:-smf_mb-smf upf_mb-upf amf_with_mbs}"
READY_TIMEOUT="${READY_TIMEOUT:-40}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

command -v docker >/dev/null 2>&1 || die "missing required command: docker"

# Verify all target containers exist before touching anything.
missing=()
for nf in $MBS_NFS; do
  docker inspect "$nf" >/dev/null 2>&1 || missing+=("$nf")
done
(( ${#missing[@]} == 0 )) || die "container(s) not found: ${missing[*]} (is the core up?)"

echo "==> Restarting MBS core NFs: $MBS_NFS"
restart_epoch="$(date +%s)"
# shellcheck disable=SC2086
docker restart $MBS_NFS

echo "==> Waiting for containers to report running..."
for nf in $MBS_NFS; do
  for ((i = 0; i < READY_TIMEOUT; i++)); do
    [[ "$(docker inspect -f '{{.State.Running}}' "$nf" 2>/dev/null || echo false)" == "true" ]] && break
    sleep 1
  done
  [[ "$(docker inspect -f '{{.State.Running}}' "$nf" 2>/dev/null || echo false)" == "true" ]] \
    || die "$nf did not return to running state within ${READY_TIMEOUT}s"
  echo "    $nf: running"
done

# Confirm the AMF NGAP/SCTP server is back so the gNB can re-attach. Only logs
# emitted after the restart are considered (avoids matching a stale line).
if [[ " $MBS_NFS " == *" amf_with_mbs "* ]]; then
  echo "==> Waiting for AMF NGAP server (SCTP 38412) to come up..."
  ready=0
  for ((i = 0; i < READY_TIMEOUT; i++)); do
    if docker logs --since "$restart_epoch" amf_with_mbs 2>&1 | grep -q "ngap_server()"; then
      ready=1
      break
    fi
    sleep 1
  done
  if (( ready == 1 )); then
    echo "    AMF NGAP server is listening."
  else
    echo "    WARNING: did not see 'ngap_server()' in AMF logs within ${READY_TIMEOUT}s." >&2
    echo "             Check: docker logs --tail 80 amf_with_mbs" >&2
  fi
fi

echo
echo "OK: MBS core NFs restarted; TMGI pool and accumulated MBS contexts cleared."
echo "Next steps (from the repo root):"
echo "  1) (Re)start the gNB -- it auto-activates once it connects to the AMF:"
echo "       sudo BITRATE_KBPS=512 docs/run-gnb.sh"
echo "  2) Or, if the gNB is already up and has reconnected, activate manually:"
echo "       BITRATE_KBPS=512 docs/activate-live-mbs.sh"
