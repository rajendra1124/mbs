#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GNB_BIN="$(readlink -f "$SCRIPT_DIR/../ocudu/build/apps/gnb/gnb")"
GNB_CFG="$SCRIPT_DIR/ocudu-host-gnb-b210.yml"
AF_CONTAINER="${AF_CONTAINER:-test_mbs_af_as}"

if [[ ! -x "$GNB_BIN" ]]; then
  echo "ERROR: gnb binary not found at $GNB_BIN" >&2
  exit 1
fi
if [[ ! -f "$GNB_CFG" ]]; then
  echo "ERROR: gnb config not found at $GNB_CFG" >&2
  exit 1
fi

find_existing_gnb_pids() {
  local pid command

  while read -r pid; do
    [[ -n "$pid" ]] || continue
    command="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | head -n 1 || true)"
    [[ -n "$command" ]] && command="$(readlink -f "$command")"
    [[ "$command" == "$GNB_BIN" ]] && printf '%s\n' "$pid"
  done < <(pgrep -x gnb || true)
}

wait_for_gnb_exit() {
  local timeout=$1
  shift

  for ((i = 0; i < timeout * 10; i++)); do
    local alive=0 pid state
    for pid in "$@"; do
      state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || true)"
      if [[ -n "$state" && "$state" != "Z" ]]; then
        alive=1
        break
      fi
    done
    (( alive == 0 )) && return 0
    sleep 0.1
  done
  return 1
}

# Stop any AF/AS sender (video or text) left running in the container from a
# previous session. Called both before a fresh start and on shutdown, so a new
# gNB run never inherits a stale multicast tunnel, bitrate, or media file, and
# a stopped gNB never leaves an orphaned sender pushing into a dead tunnel.
stop_af_as_senders() {
  if ! docker inspect "$AF_CONTAINER" >/dev/null 2>&1; then
    return 0
  fi
  local pids
  pids="$(docker exec "$AF_CONTAINER" sh -lc \
    "ps -eo pid,args | awk '/[m]bs_(video|text)_stream\.py/ {print \$1}'" 2>/dev/null || true)"
  if [[ -n "$pids" ]]; then
    echo "==> Stopping stale AF/AS sender(s) in $AF_CONTAINER (pid(s): $pids)..."
    docker exec "$AF_CONTAINER" sh -lc \
      "kill $pids 2>/dev/null; sleep 1; kill -9 $pids 2>/dev/null; true" >/dev/null 2>&1 || true
  fi
}

# --- Managed shutdown -------------------------------------------------------
# Populated once the gNB and (optionally) the auto-activate helper are
# launched. cleanup() runs on any exit path: normal exit, Ctrl+C, SIGTERM, or
# a `set -e` error -- so nothing this script started is ever left running.
GNB_PID=""
ACTIVATE_HELPER_PID=""

cleanup() {
  local exit_code=$?
  trap - EXIT INT TERM
  echo
  echo "==> Shutting down (stopping AF/AS sender, gNB, and helper processes)..."

  # Stop the AF/AS sender FIRST and let the radio queue drain briefly. Tearing
  # down an MBS session while it is actively transmitting has been observed to
  # crash the gNB during its own shutdown path; stopping the source first
  # avoids that race.
  stop_af_as_senders
  sleep 1

  if [[ -n "$GNB_PID" ]] && kill -0 "$GNB_PID" 2>/dev/null; then
    echo "==> Stopping gNB (pid $GNB_PID)..."
    sudo kill -INT "$GNB_PID" 2>/dev/null || true
    if ! wait_for_gnb_exit 5 "$GNB_PID"; then
      echo "    Graceful shutdown timed out; sending SIGTERM..."
      sudo kill -TERM "$GNB_PID" 2>/dev/null || true
    fi
    if ! wait_for_gnb_exit 3 "$GNB_PID"; then
      echo "    Still running; sending SIGKILL..."
      sudo kill -KILL "$GNB_PID" 2>/dev/null || true
    fi
    wait "$GNB_PID" 2>/dev/null || true
    echo "    gNB stopped."
  fi

  if [[ -n "$ACTIVATE_HELPER_PID" ]]; then
    sudo pkill -TERM -P "$ACTIVATE_HELPER_PID" 2>/dev/null || true
    sudo kill -TERM "$ACTIVATE_HELPER_PID" 2>/dev/null || true
  fi
  # Belt-and-braces: the helper detaches via setsid and may have reparented to
  # init by the time we get here, so also match it by name.
  sudo pkill -f "activate-live-mbs\.sh|activate-text-mbs\.sh" 2>/dev/null || true

  echo "    Done."
  exit "$exit_code"
}
trap cleanup EXIT INT TERM

mapfile -t existing_gnb_pids < <(find_existing_gnb_pids)
if (( ${#existing_gnb_pids[@]} > 0 )); then
  echo "==> Stopping existing OCUDU gNB process(es): ${existing_gnb_pids[*]}..."

  # A shell-stopped process cannot handle SIGINT until it is continued.
  sudo kill -CONT "${existing_gnb_pids[@]}" 2>/dev/null || true
  sudo kill -INT "${existing_gnb_pids[@]}" 2>/dev/null || true

  if ! wait_for_gnb_exit 5 "${existing_gnb_pids[@]}"; then
    echo "    Graceful shutdown timed out; sending SIGTERM..."
    sudo kill -TERM "${existing_gnb_pids[@]}" 2>/dev/null || true
  fi

  if ! wait_for_gnb_exit 3 "${existing_gnb_pids[@]}"; then
    echo "    Process still running; sending SIGKILL..."
    sudo kill -KILL "${existing_gnb_pids[@]}" 2>/dev/null || true
    wait_for_gnb_exit 2 "${existing_gnb_pids[@]}" || {
      echo "ERROR: unable to stop the existing OCUDU gNB." >&2
      exit 1
    }
  fi

  echo "    Existing gNB stopped."
fi

# Defensive cleanup even when no gNB process was found above: a prior run
# that was killed externally (e.g. `kill -9`, terminal closed) can leave its
# AF/AS sender running with a stale tunnel/bitrate/media file. Never start a
# fresh gNB session on top of that.
stop_af_as_senders

# Rotate stale runtime files before the root-launched gNB opens them. On systems
# with fs.protected_regular enabled, reopening a user-owned file in /tmp from a
# privileged process can fail even when its mode bits appear writable.
runtime_timestamp="$(date +%Y%m%d-%H%M%S)"
for runtime_file in \
  /tmp/ocudu_gnb_sdr.log \
  /tmp/ocudu_gnb_sdr_mac.pcap \
  /tmp/ocudu_gnb_sdr_ngap.pcap; do
  if [[ -e "$runtime_file" ]]; then
    archived_file="${runtime_file}.${runtime_timestamp}"
    echo "==> Archiving $runtime_file as $archived_file..."
    sudo mv -- "$runtime_file" "$archived_file"
  fi
done

# Disable deep CPU C-states (C1E and higher) to prevent USB SDR timing jitter.
# Keeps only POLL (state0) and C1 (state1) active.
echo "==> Disabling deep CPU C-states (C1E and higher)..."
for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
  for state in "$cpu"/cpuidle/state[2-9] "$cpu"/cpuidle/state1[0-9]; do
    [[ -f "$state/disable" ]] && echo 1 | sudo tee "$state/disable" >/dev/null
  done
done
echo "    Done."

# Set network buffers (improves USB throughput consistency under load).
echo "==> Tuning network buffers..."
sudo sysctl -qw net.core.wmem_max=33554432
sudo sysctl -qw net.core.rmem_max=33554432
sudo sysctl -qw net.core.wmem_default=33554432
sudo sysctl -qw net.core.rmem_default=33554432
echo "    Done."

# Stop irqbalance and pin all IRQs to CPUs 0-3,8-11.
# This leaves physical cores 4-7 (CPUs 4-7,12-15) free of interrupt handling
# so gNB's RT threads are never preempted by NIC/USB/timer IRQs.
echo "==> Pinning IRQs to CPUs 0-3,8-11 (freeing cores 4-7 for gNB)..."
sudo systemctl stop irqbalance 2>/dev/null || true
for irq_dir in /proc/irq/[0-9]*/; do
  irq=$(basename "$irq_dir")
  [[ "$irq" == "0" ]] && continue
  echo "0-3,8-11" | sudo tee "$irq_dir/smp_affinity_list" >/dev/null 2>&1 || true
done
echo "    Done."

# Auto-run activate-live-mbs.sh after the gNB comes up, so the MBS session and
# media stream do not have to be started by hand. The gNB now runs as a
# managed background job (not exec'd) so this script stays alive to supervise
# an orderly shutdown; this helper is spawned detached first, waits
# ACTIVATE_DELAY seconds, then waits for the gNB to connect to the AMF
# (a flat 2s is too early -- NG Setup lands ~4s after start), then activates.
#   AUTO_ACTIVATE=0            disable this entirely
#   ACTIVATE_DELAY=2           grace seconds before watching for readiness
#   ACTIVATE_READY_TIMEOUT=90  max seconds to wait for the AMF connection
#   MEDIA_FILE=/test/media/demo.ts  passed through to the AF/AS sender
#   BITRATE_KBPS=1500               passed through (use `sudo -E` or `sudo VAR=...`)
#   SENDER_PACE=rate|pcr            rate = constant BITRATE_KBPS (demo.ts, CBR);
#                                   pcr  = bursty, follows the file's PCR clock, never above BITRATE_KBPS
#                                          (use with MEDIA_FILE=/test/media/demo_bursty.ts)
#   LOOKAHEAD_MS=1000               pcr pacing lookahead (must cover the encoder VBV delay, 1 s for demo_bursty.ts)
#                                    (matches demo.ts's actual ~2.0 Mb/s encode, with margin)
#   STREAM_START_DELAY=30           seconds to wait after MBS tunnel assignment before streaming
#   VIDEO_DURATION=1200             optional video send duration in seconds (empty/0 = forever)
AUTO_ACTIVATE="${AUTO_ACTIVATE:-1}"
ACTIVATE_DELAY="${ACTIVATE_DELAY:-2}"
ACTIVATE_READY_TIMEOUT="${ACTIVATE_READY_TIMEOUT:-90}"
STREAM_START_DELAY="${STREAM_START_DELAY:-30}"
VIDEO_DURATION="${VIDEO_DURATION:-}"
ACTIVATE_SCRIPT="$SCRIPT_DIR/activate-live-mbs.sh"
ACTIVATE_GNB_LOG="/tmp/ocudu_gnb_sdr.log"

launch_auto_activate() {
  local run_user="${SUDO_USER:-$USER}"
  local activate_log="/tmp/activate-live-mbs.${runtime_timestamp}.log"

  if [[ ! -x "$ACTIVATE_SCRIPT" ]]; then
    echo "==> WARNING: $ACTIVATE_SCRIPT not found/executable; skipping auto-activate." >&2
    return 0
  fi

  # Body that waits for the gNB <-> AMF connection, then runs activation.
  local helper
  helper="$(cat <<HELPER
set -u
echo '==> [auto-activate] waiting ${ACTIVATE_DELAY}s for the gNB to spin up...'
sleep ${ACTIVATE_DELAY}
echo '==> [auto-activate] waiting (<=${ACTIVATE_READY_TIMEOUT}s) for gNB to connect to the AMF...'
for _i in \$(seq 1 ${ACTIVATE_READY_TIMEOUT}); do
  grep -aqE 'Connected to AMF|Rx PDU: NGSetupResponse' '${ACTIVATE_GNB_LOG}' 2>/dev/null && break
  sleep 1
done
if ! grep -aqE 'Connected to AMF|Rx PDU: NGSetupResponse' '${ACTIVATE_GNB_LOG}' 2>/dev/null; then
  echo 'ERROR: [auto-activate] gNB did not connect to the AMF in time; not activating.' >&2
  echo '       Start it by hand once the gNB is up:  BITRATE_KBPS=${BITRATE_KBPS:-1500} ${ACTIVATE_SCRIPT}' >&2
  exit 1
fi
echo '==> [auto-activate] gNB connected; running activate-live-mbs.sh...'
MEDIA_FILE='${MEDIA_FILE:-/test/media/demo.ts}' BITRATE_KBPS='${BITRATE_KBPS:-1500}' SENDER_PACE='${SENDER_PACE:-rate}' LOOKAHEAD_MS='${LOOKAHEAD_MS:-1000}' STREAM_START_DELAY='${STREAM_START_DELAY}' VIDEO_DURATION='${VIDEO_DURATION}' '${ACTIVATE_SCRIPT}'
HELPER
)"

  # Run activation detached (own session, via setsid) so it survives this
  # script's own signal handling and is reliable under sudo, headless, and on
  # a desktop. Its PID is captured so cleanup() can stop it explicitly instead
  # of relying on it to notice the gNB went away on its own.
  echo "==> Auto-activating MBS in the background as '$run_user'."
  echo "    Log:         $activate_log"
  echo "    Follow with: tail -f $activate_log"
  setsid sudo -u "$run_user" bash -lc "$helper" >"$activate_log" 2>&1 &
  ACTIVATE_HELPER_PID=$!

  # Best-effort bonus: if a desktop session is reachable, also open a terminal
  # that just tails that log so the output is visible in its own window. This
  # is non-fatal -- if it fails, activation still proceeds in the background
  # above. gnome-terminal needs DBUS_SESSION_BUS_ADDRESS and XDG_RUNTIME_DIR to
  # reach gnome-terminal-server, so preserve those too.
  if [[ -n "${DISPLAY:-}" ]]; then
    local term watch_cmd
    watch_cmd="echo 'Following auto-activation log: $activate_log'; tail -n +1 -f '$activate_log'"
    for term in x-terminal-emulator gnome-terminal konsole xfce4-terminal xterm; do
      command -v "$term" >/dev/null 2>&1 || continue
      echo "==> Also opening a $term window to follow the activation log..."
      case "$term" in
        gnome-terminal)
          ( setsid sudo -u "$run_user" \
            --preserve-env=DISPLAY,XAUTHORITY,DBUS_SESSION_BUS_ADDRESS,XDG_RUNTIME_DIR \
            "$term" --title="activate-live-mbs" -- bash -lc "$watch_cmd" >/dev/null 2>&1 & )
          ;;
        *)
          ( setsid sudo -u "$run_user" \
            --preserve-env=DISPLAY,XAUTHORITY,DBUS_SESSION_BUS_ADDRESS,XDG_RUNTIME_DIR \
            "$term" -e bash -lc "$watch_cmd" >/dev/null 2>&1 & )
          ;;
      esac
      break
    done
  fi
}

# Open the MBS/scheduler monitor (docs/mbs-monitor.py) in its own terminal window: it shows the MTCH MCS, rate,
# PRB share, slot usage, MCCH placement, MRB queue and unicast UE grants, which the gNB's own "t" table does not.
#   MONITOR=0   do not open it (run it by hand: python3 docs/mbs-monitor.py)
MONITOR="${MONITOR:-1}"
launch_monitor_window() {
  local run_user="${SUDO_USER:-$USER}" term cmd
  [[ -n "${DISPLAY:-}" ]] || { echo "==> No DISPLAY: run the monitor by hand: python3 $SCRIPT_DIR/mbs-monitor.py"; return 0; }
  cmd="sleep 3; python3 '$SCRIPT_DIR/mbs-monitor.py'; exec bash"
  for term in gnome-terminal x-terminal-emulator konsole xfce4-terminal xterm; do
    command -v "$term" >/dev/null 2>&1 || continue
    echo "==> Opening the MBS/scheduler monitor in a $term window."
    if [[ "$term" == gnome-terminal ]]; then
      ( setsid sudo -u "$run_user" --preserve-env=DISPLAY,XAUTHORITY,DBUS_SESSION_BUS_ADDRESS,XDG_RUNTIME_DIR \
          "$term" --title="gNB MBS monitor" --geometry=100x40 -- bash -lc "$cmd" >/dev/null 2>&1 & )
    else
      ( setsid sudo -u "$run_user" --preserve-env=DISPLAY,XAUTHORITY,DBUS_SESSION_BUS_ADDRESS,XDG_RUNTIME_DIR \
          "$term" -e bash -lc "$cmd" >/dev/null 2>&1 & )
    fi
    return 0
  done
  echo "==> No terminal emulator found: run the monitor by hand: python3 $SCRIPT_DIR/mbs-monitor.py"
}
[[ "$MONITOR" == "1" ]] && launch_monitor_window

if [[ "$AUTO_ACTIVATE" == "1" ]]; then
  launch_auto_activate
else
  echo "==> AUTO_ACTIVATE=0; not auto-running activate-live-mbs.sh."
fi

# Launch gnb with SCHED_FIFO priority 50, restricted to physical cores 4-7
# (logical CPUs 4-7 and their HT siblings 12-15).  This keeps gNB threads off
# the same physical cores as Xorg/IRQ handlers without needing isolcpus.
#
# Run via setsid, in its own session, and as a background job (not exec'd):
# this keeps run-gnb.sh alive as a supervisor so Ctrl+C reaches this script
# first instead of hitting the gNB directly. cleanup() then stops the AF/AS
# sender and lets the radio queue drain BEFORE signalling the gNB, avoiding a
# shutdown-path crash observed when an MBS session is torn down mid-transmit.
# The gNB's interactive console (`Type <h> to view help`) is not usable in
# this mode -- Ctrl+C in this terminal is the supported way to stop it.
echo "==> Starting gnb (SCHED_FIFO 50, CPUs 4-7,12-15)..."
# MKL_THREADING_LAYER=SEQUENTIAL avoids MKL's threaded backend (libmkl_intel_thread.so), which requires
# Intel's OpenMP runtime (libiomp5) to resolve symbols like omp_get_num_procs. Without it, gnb fails to
# start with "symbol lookup error: ... undefined symbol: omp_get_num_procs".
setsid sudo MKL_THREADING_LAYER=SEQUENTIAL MKL_NUM_THREADS=1 \
  taskset -c 4-7,12-15 chrt -f 50 "$GNB_BIN" -c "$GNB_CFG" < /dev/null &
GNB_PID=$!
wait "$GNB_PID"
