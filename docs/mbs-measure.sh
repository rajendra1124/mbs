#!/usr/bin/env bash
#
# mbs-measure.sh -- extract measurement CSVs from the OCUDU gNB log (and core)
# for the INFOCOM paper figures (docs/infocom.md, docs/infocom.tex).
#
# Produces, under an output dir, time series + histograms that back the
# analytical model:
#   mtch_throughput.csv   sec,bits_per_sec           -> Eq.(5) capacity, Fig. capacity
#   mtch_tbs_hist.csv     tbs_bytes,count            -> Eq.(3-4) TBS sizing
#   mtch_slot_hist.csv    slot_in_frame,count        -> Eq.(22) CSI-RS exclusion
#   gtpu_ingest.csv       sec,accepted_pdus,rate_bps -> Eq.(8) arrival model
#   rlc_backlog.csv       sec,queued_bytes_max       -> Eq.(9) backlog
#   pdcp_drops.csv        timestamp                  -> Eq.(10) loss onset
#   underrun.csv          timestamp                  -> Eq.(18-20) fronthaul
#   summary.txt           scalars + USB link speed + capacity estimate
#
# No sudo needed (reads the gNB log + docker). Plot with gnuplot/python after.
#
# Usage:
#   docs/mbs-measure.sh [GNB_LOG] [OUTDIR]
#   GNB_LOG default: /tmp/ocudu_gnb_sdr.log
#   OUTDIR  default: /tmp/mbs-meas-<timestamp>
set -euo pipefail

GNB_LOG="${1:-/tmp/ocudu_gnb_sdr.log}"
OUTDIR="${2:-/tmp/mbs-meas-$(date +%Y%m%d-%H%M%S)}"
GRNTI="${GRNTI:-0xfe01}"
MBS_UE="${MBS_UE:-8192}"   # internal pseudo-UE id of the MBS bearer

[[ -f "$GNB_LOG" ]] || { echo "ERROR: gNB log not found: $GNB_LOG" >&2; exit 1; }
mkdir -p "$OUTDIR"
echo "==> Reading $GNB_LOG"
echo "==> Writing CSVs to $OUTDIR"

# --- helper: strip ISO timestamp to HH:MM:SS ---------------------------------
# gNB log line: 2026-06-23T22:00:38.705160 [SCHED ] ... tbs=201

# 1) MTCH throughput per second (bytes*8) -------------------------------------
grep -a "MTCH: rnti=${GRNTI}" "$GNB_LOG" \
  | sed -nE 's/^[0-9-]+T([0-9:]{8})\.[0-9]+ .*tbs=([0-9]+).*/\1 \2/p' \
  | awk '{bytes[$1]+=$2} END{for(s in bytes) printf "%s,%d\n", s, bytes[s]*8}' \
  | sort > "$OUTDIR/mtch_throughput.csv"
sed -i '1i sec,bits_per_sec' "$OUTDIR/mtch_throughput.csv"

# 2) MTCH TBS histogram -------------------------------------------------------
grep -a "MTCH: rnti=${GRNTI}" "$GNB_LOG" \
  | grep -oE "tbs=[0-9]+" | cut -d= -f2 \
  | sort -n | uniq -c | awk '{printf "%d,%d\n",$2,$1}' > "$OUTDIR/mtch_tbs_hist.csv"
sed -i '1i tbs_bytes,count' "$OUTDIR/mtch_tbs_hist.csv"

# 3) MTCH slot-in-frame histogram (verifies CSI-RS exclusion {2,3,4}) ---------
grep -a "MTCH: rnti=${GRNTI}" "$GNB_LOG" \
  | grep -oE "\[ *[0-9]+\.[0-9]+\]" | sed -E 's/.*\.([0-9]+)\]/\1/' \
  | sort -n | uniq -c | awk '{printf "%d,%d\n",$2,$1}' > "$OUTDIR/mtch_slot_hist.csv"
sed -i '1i slot_in_frame,count' "$OUTDIR/mtch_slot_hist.csv"

# 4) N3mb GTP-U ingest: cumulative pdus + derived rate ------------------------
grep -a "Accepted G-PDU" "$GNB_LOG" \
  | sed -nE 's/^[0-9-]+T([0-9:]{8})\.[0-9]+ .*payload_bytes=([0-9]+) accepted_pdus=([0-9]+).*/\1 \2 \3/p' \
  | awk -F' ' '
      function tosec(t,  a){split(t,a,":"); return a[1]*3600+a[2]*60+a[3]}
      NR==1{pt=tosec($1); pp=$3; pb=$2; print $1","$3",0"; next}
      {ct=tosec($1); dt=ct-pt; if(dt<=0)dt=1;
       rate=($3-pp)*$2*8/dt; printf "%s,%d,%.0f\n",$1,$3,rate; pt=ct; pp=$3}' \
  > "$OUTDIR/gtpu_ingest.csv"
sed -i '1i sec,accepted_pdus,rate_bps' "$OUTDIR/gtpu_ingest.csv"

# 5) RLC backlog (max queued_bytes per second for the MBS bearer) -------------
grep -a "ue=${MBS_UE} DRB1 DL: TX SDU" "$GNB_LOG" \
  | sed -nE 's/^[0-9-]+T([0-9:]{8})\.[0-9]+ .*queued_bytes=([0-9]+).*/\1 \2/p' \
  | awk '{if($2>mx[$1])mx[$1]=$2} END{for(s in mx) printf "%s,%d\n",s,mx[s]}' \
  | sort > "$OUTDIR/rlc_backlog.csv"
sed -i '1i sec,queued_bytes_max' "$OUTDIR/rlc_backlog.csv"

# 6) PDCP discard events (loss onset, Eq.10) ----------------------------------
# (header first, then append -- these greps can legitimately match nothing)
echo "timestamp" > "$OUTDIR/pdcp_drops.csv"
grep -a "ue=${MBS_UE} DRB1 DL: Dropping SDU" "$GNB_LOG" \
  | grep -oE "^[0-9-]+T[0-9:.]+" >> "$OUTDIR/pdcp_drops.csv" || true

# 7) RF under-run events (fronthaul, Eq.18-20) --------------------------------
echo "timestamp" > "$OUTDIR/underrun.csv"
grep -a "Real-time failure in RF" "$GNB_LOG" \
  | grep -oE "^[0-9-]+T[0-9:.]+" >> "$OUTDIR/underrun.csv" || true

# --- summary scalars ---------------------------------------------------------
{
  echo "# MBS measurement summary"
  echo "generated: $(date -u +%FT%TZ)"
  echo "gnb_log: $GNB_LOG"
  echo
  echo "## MTCH"
  echo "max_tbs_bytes: $(grep -a "MTCH: rnti=${GRNTI}" "$GNB_LOG" | grep -oE 'tbs=[0-9]+' | cut -d= -f2 | sort -n | tail -1)"
  echo "mtch_eligible_slots_in_frame: $(($(wc -l < "$OUTDIR/mtch_slot_hist.csv")-1))"
  echo "mtch_slots_2_3_4_present (should be empty/0):"
  awk -F, 'NR>1 && ($1==2||$1==3||$1==4){print "  slot "$1": "$2}' "$OUTDIR/mtch_slot_hist.csv" || true
  peak=$(awk -F, 'NR>1{if($2>m)m=$2}END{print m+0}' "$OUTDIR/mtch_throughput.csv")
  echo "peak_mtch_throughput_bps: $peak"
  echo "capacity_model_eq6_bps: ~1770000   # 8*100*11*201"
  echo
  echo "## Transport / loss"
  echo "pdcp_drop_events: $(($(wc -l < "$OUTDIR/pdcp_drops.csv")-1))"
  echo "rf_underrun_events: $(($(wc -l < "$OUTDIR/underrun.csv")-1))"
  echo
  echo "## SDR fronthaul (Eq.18-20)"
  spd="n/a"
  for d in /sys/bus/usb/devices/*/idVendor; do
    [[ "$(cat "$d" 2>/dev/null)" == "2500" ]] && spd="$(cat "$(dirname "$d")/speed" 2>/dev/null)"
  done
  echo "b210_usb_speed_mbps: $spd   # 480=USB2 (FAILS Eq.20), 5000=USB3 (OK)"
  echo "fronthaul_req_bps_per_dir_eq19: ~737000000   # 8 * 23.04e6 * 4 (sc16)"
} > "$OUTDIR/summary.txt"

echo "==> Done. Files:"
ls -1 "$OUTDIR"
echo
echo "Summary:"; cat "$OUTDIR/summary.txt"
echo
cat <<'PLOT'
Plot hints (gnuplot):
  set datafile separator ","
  plot "mtch_throughput.csv" every ::1 using 0:2 with lines title "MTCH bps"
  plot "gtpu_ingest.csv"     every ::1 using 0:3 with lines title "N3mb bps"
  plot "rlc_backlog.csv"     every ::1 using 0:2 with lines title "RLC backlog B"
  plot "mtch_slot_hist.csv"  every ::1 using 1:2 with boxes title "MTCH per slot idx"
PLOT
