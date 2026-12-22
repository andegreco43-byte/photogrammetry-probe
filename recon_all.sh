#!/bin/bash
# recon_all.sh — inventory and reconstruct every capture under a Drive root.
#
#   ./recon_all.sh                        # LIST (default): inventory only, changes nothing
#   ./recon_all.sh list "<drive root>"    # inventory a different root
#   ./recon_all.sh run                    # reconstruct every TODO row of the last inventory
#
# A capture = any folder that directly contains .HEIC files, at any depth.
# DONE = that folder already holds a .usdz (any name). TODO = it does not.
# Differences from drive_batch2.sh:
#   - no Mouse* exclusion
#   - "done" does not depend on the output file name, so it is safe from any root
#   - downloads only the capture folder's own files (--max-depth 1), never subfolders
#   - reads invalid_total / skipped_total correctly (old scripts used awk $3,
#     which is blank for "invalid_total: 0" — why the manifest skipped column was empty)
#
# Inventory: ~/scratch/inventory_all.tsv, one row per capture (tab-separated):
#   status  heic  tif  txt  zero_byte  flags  path
# list also writes ~/scratch/delete_check.tsv (copied to Drive under _QC/):
#   READY  = has .usdz, log passes (complete, downsampled false, invalid 0,
#            skipped < 10, full/sequential/normal), every HEIC has its _depth.TIF
#            and _gravity.TXT, no empty/tiny files, >= 20 images
#   REVIEW = has .usdz but something above is flagged
#   TODO   = not reconstructed yet
# and ~/scratch/drive_md5.txt: Drive MD5 of every original, for comparing
# against the phone / external-drive copy.
# Flags: LOW   (<20 HEIC)
#        BIG   (>60 HEIC; possibly several runs in one folder)
#        DEPTH (a HEIC has no matching _depth.TIF)
#        GRAV  (a HEIC has no matching _gravity.TXT)
#        ZERO  (zero-byte files present)
# run mode skips BIG rows. To skip anything else, delete its line from the TSV.

set -u
export LC_ALL=C
export PATH="$HOME/bin:$PATH"

MODE="${1:-list}"
ROOT="${2:-R01 Lymphedema Project}"
REMOTE="gdrive"
INV="$HOME/scratch/inventory_all.tsv"
ROOTFILE="$HOME/scratch/inventory_all.root"
WORK="$HOME/scratch/work_all"
MANIFEST="$HOME/scratch/manifest_all.csv"
LOCK="$HOME/scratch/recon_all.lock"
BIN="$(cd "$(dirname "$0")" && pwd)/photogrammetry"
MAXDEPTH=10
TAB=$(printf '\t')
NNBSP=$(printf '\342\200\257')   # U+202F narrow no-break space

mkdir -p "$HOME/scratch"
command -v rclone >/dev/null || { echo "ERROR: rclone not on PATH. Run: export PATH=\"\$HOME/bin:\$PATH\""; exit 1; }

logval() {   # logval <key> <logfile>  ->  value after the colon
  grep -a "^$1" "$2" 2>/dev/null | head -1 | sed 's/^[^:]*:[[:space:]]*//'
}

check_log() {   # check_log <logfile>  ->  "" if it passes, else ,REASON,REASON
  local L="$1" r="" ds iv sk dt or se
  grep -aq '=== complete ===' "$L" || r="$r,LOG_INCOMPLETE"
  ds=$(logval downsampled "$L");   [ "$ds" = "false" ] || r="$r,DOWNSAMPLED=${ds:-?}"
  iv=$(logval invalid_total "$L"); [ "${iv:-x}" = "0" ] || r="$r,INVALID=${iv:-?}"
  sk=$(logval skipped_total "$L")
  case "$sk" in ''|*[!0-9]*) r="$r,SKIPPED=?" ;; *) [ "$sk" -lt 10 ] || r="$r,SKIPPED=$sk" ;; esac
  dt=$(logval detail "$L"); or=$(logval ordering "$L"); se=$(logval sensitivity "$L")
  [ "$dt/$or/$se" = "full/sequential/normal" ] || r="$r,PARAMS=$dt/$or/$se"
  printf '%s' "$r"
}

do_list() {
  SRC="$REMOTE:$ROOT"
  echo "[1/3] Listing every file under $SRC with sizes and MD5 checksums"
  echo "      (one pass; can take several minutes)"
  if ! rclone lsf "$SRC" -R --files-only --max-depth "$MAXDEPTH" \
        --format "sph" --hash MD5 --separator "$TAB" \
        --ignore-case --include "*.{heic,tif,txt,usdz,log,jpg,jpeg,png}" \
        --retries 8 --low-level-retries 20 \
        > /tmp/_ra_files.tsv 2>/tmp/_ra_err.txt; then
    echo "ERROR: listing failed or was incomplete. Do not trust a partial inventory."
    tail -5 /tmp/_ra_err.txt
    echo "Check 'rclone lsd gdrive:' works, then rerun."
    exit 1
  fi

  echo "[2/3] Checking pairs, sizes and duplicates"
  awk -F'\t' -v INV=/tmp/_ra_rows.tsv -v EXT=/tmp/_ra_ext.tsv '
  {
    size = $1 + 0; p = $2; hh = $3
    n = split(p, a, "/"); f = a[n]
    d = (n > 1) ? substr(p, 1, length(p) - length(f) - 1) : "."
    lf = tolower(f); stem = lf; sub(/\.[^.]*$/, "", stem)
    if (lf ~ /\.heic$/) {
      h[d]++; hs[d SUBSEP stem] = 1
      if (size == 0) z[d]++; else if (size < 100000) tiny[d]++
      if (hh != "") {
        if ((hh in owner) && owner[hh] != d) { sh[d]++; sh[owner[hh]]++; pt[d] = owner[hh]; pt[owner[hh]] = d }
        else if (!(hh in owner)) owner[hh] = d
      }
    } else if (lf ~ /\.tif$/) {
      t[d]++; if (size == 0) z[d]++
      sub(/_depth$/, "", stem); ds[d SUBSEP stem] = 1
    } else if (lf ~ /\.txt$/) {
      g[d]++; if (size == 0) z[d]++
      sub(/_gravity$/, "", stem); gs[d SUBSEP stem] = 1
    } else if (lf ~ /\.usdz$/) { u[d]++; if (size < 1000000) smallu[d]++ }
    else if (lf ~ /\.log$/)    lg[d]++
    else                       jp[d]++
  }
  END {
    for (k in hs) { split(k, b, SUBSEP); if (!(k in ds)) md[b[1]]++; if (!(k in gs)) mg[b[1]]++ }
    for (d in h) {
      fl = ""
      if (h[d] < 20)         fl = fl "LOW,"
      if (h[d] > 60)         fl = fl "BIG,"
      if (md[d] + 0 > 0)     fl = fl "DEPTH,"
      if (mg[d] + 0 > 0)     fl = fl "GRAV,"
      if (z[d] + 0 > 0)      fl = fl "ZERO,"
      if (fl == "") fl = "ok"; else sub(/,$/, "", fl)
      st = (u[d] + 0 > 0) ? "DONE" : "TODO"
      printf "%s\t%d\t%d\t%d\t%d\t%s\t%s\n", st, h[d], t[d], g[d], z[d], fl, d > INV
      dup = (sh[d] + 0 >= h[d] / 2) ? pt[d] : "-"
      printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\n", h[d], md[d], mg[d], z[d], tiny[d], jp[d], u[d], smallu[d], lg[d], sh[d], dup, d > EXT
    }
  }' /tmp/_ra_files.tsv

  if [ ! -s /tmp/_ra_rows.tsv ]; then
    echo "ERROR: no folders with .HEIC found under $SRC. Check the root name with: rclone lsd gdrive:"
    exit 1
  fi
  sort -t "$TAB" -k7 /tmp/_ra_rows.tsv -o /tmp/_ra_rows.tsv
  sort -t "$TAB" -k12 /tmp/_ra_ext.tsv -o /tmp/_ra_ext.tsv
  { printf 'status\theic\ttif\ttxt\tzero_byte\tflags\tpath\n'; cat /tmp/_ra_rows.tsv; } > "$INV"
  printf '%s\n' "$ROOT" > "$ROOTFILE"

  echo "[3/3] Downloading reconstruction logs and checking them"
  LOGS="$HOME/scratch/logs_all"
  rm -rf "$LOGS"; mkdir -p "$LOGS"
  rclone copy "$SRC" "$LOGS" --max-depth "$MAXDEPTH" --ignore-case --include "*.log" \
    --transfers 16 --retries 8 --low-level-retries 20 2>/dev/null \
    || echo "  WARN: some logs failed to download; affected captures will show NO_LOG"

  CHECK="$HOME/scratch/delete_check.tsv"
  printf 'verdict\theic\tproblems\tnotes\tpath\n' > "$CHECK"
  while IFS="$TAB" read -r h md mg z tiny jp u smallu lg sh dup d <&3; do
    r=""; nt=""
    [ "$h" -lt 20 ]    && r="$r,LOW_IMAGES=$h"
    [ "$h" -gt 60 ]    && r="$r,BIG=$h"
    [ "$md" -gt 0 ]    && r="$r,MISSING_DEPTH=$md"
    [ "$mg" -gt 0 ]    && r="$r,MISSING_GRAVITY=$mg"
    [ "$z" -gt 0 ]     && r="$r,EMPTY_FILES=$z"
    [ "$tiny" -gt 0 ]  && r="$r,TINY_HEIC=$tiny"
    [ "$jp" -gt 0 ]    && r="$r,JPG_PNG=$jp"
    [ "$dup" != "-" ]  && nt="$nt,DUPLICATE_OF=$dup"
    [ "$u" -gt 1 ]     && nt="$nt,USDZ_COUNT=$u"
    if [ "$u" -eq 0 ]; then
      verdict="TODO"
    else
      [ "$smallu" -gt 0 ] && r="$r,USDZ_UNDER_1MB"
      best="NO_LOG"
      if [ "$d" = "." ]; then ldir="$LOGS"; else ldir="$LOGS/$d"; fi
      for L in "$ldir"/*.log; do
        [ -f "$L" ] || continue
        lr=$(check_log "$L")
        if [ -z "$lr" ]; then best=""; break; fi
        best="${lr#,}"
      done
      [ -n "$best" ] && r="$r,$best"
      if [ -z "$r" ]; then verdict="READY"; else verdict="REVIEW"; fi
    fi
    r="${r#,}"; nt="${nt#,}"
    printf '%s\t%s\t%s\t%s\t%s\n' "$verdict" "$h" "${r:--}" "${nt:--}" "$d" >> "$CHECK"
  done 3< /tmp/_ra_ext.tsv

  # Drive checksums of every original, layout-independent, for comparing with the
  # phone / external-drive copy later (md5sum format: hash, two spaces, path).
  awk -F'\t' 'tolower($2) ~ /\.(heic|tif|txt)$/ {print $3 "  " $2}' /tmp/_ra_files.tsv > "$HOME/scratch/drive_md5.txt"

  stamp=$(date +%Y%m%d_%H%M)
  QCDIR="$SRC/_QC"
  rclone copyto "$CHECK" "$QCDIR/delete_check_$stamp.tsv" --retries 5 2>/dev/null \
    && rclone copyto "$HOME/scratch/drive_md5.txt" "$QCDIR/drive_md5_$stamp.txt" --retries 5 2>/dev/null \
    && uploaded="yes" || uploaded="no"

  nready=$(grep -c "^READY$TAB" "$CHECK"); nrev=$(grep -c "^REVIEW$TAB" "$CHECK")
  ntodo=$(grep -c "^TODO$TAB" "$CHECK"); total=$((nready + nrev + ntodo))
  echo
  echo "=============================================================="
  echo " Captures found: $total"
  echo "   READY  : $nready   reconstructed, log passes, files complete"
  echo "   REVIEW : $nrev   reconstructed but something is flagged"
  echo "   TODO   : $ntodo   not reconstructed yet"
  echo "=============================================================="
  echo
  echo "By top-level folder (READY / REVIEW / TODO):"
  awk -F'\t' 'NR > 1 {split($5, a, "/"); k = a[1]; c[k, $1]++; seen[k] = 1}
       END {for (k in seen) printf "   %-28s %5d / %d / %d\n", k, c[k, "READY"], c[k, "REVIEW"], c[k, "TODO"]}' "$CHECK"
  echo
  echo "Problem counts (all verdicts):"
  awk -F'\t' 'NR > 1 && $3 != "-" {n = split($3, a, ","); for (i = 1; i <= n; i++) {k = a[i]; sub(/=.*/, "", k); c[k]++}}
       END {for (k in c) printf "   %-18s %d\n", k, c[k]}' "$CHECK" | sort
  echo
  echo "REVIEW rows (heic, problems, path):"
  awk -F'\t' '$1 == "REVIEW" {print "   " $2 "\t" $3 "\t" $5}' "$CHECK" | head -40
  echo
  echo "TODO rows with problems (heic, problems, path):"
  awk -F'\t' '$1 == "TODO" && $3 != "-" {print "   " $2 "\t" $3 "\t" $5}' "$CHECK" | head -40
  echo
  echo "Full report: $CHECK"
  [ "$uploaded" = "yes" ] && echo "Copied to Drive: $ROOT/_QC/delete_check_$stamp.tsv (open on Windows)" \
                          || echo "WARN: could not copy the report to Drive"
  echo "Next: review, then   ./recon_all.sh run"
}

do_run() {
  [ -x "$BIN" ] || { echo "ERROR: photogrammetry not built (run ./setup.sh)"; exit 1; }
  { [ -f "$INV" ] && [ -f "$ROOTFILE" ]; } || { echo "ERROR: no inventory. Run ./recon_all.sh list first."; exit 1; }
  ROOT=$(cat "$ROOTFILE"); SRC="$REMOTE:$ROOT"

  if ! mkdir "$LOCK" 2>/dev/null; then
    echo "ERROR: another run holds $LOCK."
    echo "If 'pgrep -fl recon_all' shows nothing else running, remove it with: rmdir $LOCK"
    exit 1
  fi
  trap 'rmdir "$LOCK" 2>/dev/null' EXIT

  mkdir -p "$WORK"
  [ -f "$MANIFEST" ] || \
    echo "capture,status,heic,flags,elapsed_sec,invalid,skipped,downsampled,finished_utc,path" > "$MANIFEST"

  grep "^TODO$TAB" "$INV" > /tmp/_ra_todo.tsv
  total=$(grep -c . /tmp/_ra_todo.tsv)
  echo "Root: $SRC"
  echo "$total TODO captures. Locked parameters: --detail full --ordering sequential --sensitivity normal"
  echo
  i=0
  while IFS="$TAB" read -r st heic tif txt zero flags rel <&3; do
    [ -n "$rel" ] || continue
    i=$((i + 1))
    if [ "$rel" = "." ]; then capsrc="$SRC"; base="$ROOT"; else capsrc="$SRC/$rel"; base="$rel"; fi
    slug=$(printf '%s' "$base" | sed "s/$NNBSP/_/g" | tr '/ ,:' '____' | tr -s '_' | cut -c1-200)

    echo "=============================================================="
    echo " [$i/$total] $rel"
    echo "  $heic HEIC, $tif TIF, $txt TXT, flags: $flags"

    case ",$flags," in
      *,BIG,*) echo "  [skip] BIG (>60 images; review by hand)"; continue ;;
    esac

    if rclone lsf "$capsrc" --files-only --max-depth 1 --ignore-case --include "*.usdz" \
         --retries 5 2>/dev/null | grep -q .; then
      echo "  [skip] a .usdz appeared since the inventory"
      continue
    fi

    echo "  [pull] downloading..."
    rm -rf "${WORK:?}/$slug"; mkdir -p "$WORK/$slug"
    if ! rclone copy "$capsrc" "$WORK/$slug" --max-depth 1 \
          --ignore-case --include "*.{heic,tif,txt}" \
          --transfers 8 --retries 5 --low-level-retries 20; then
      echo "  [FAIL] download"
      echo "$slug,DOWNLOAD_FAILED,$heic,${flags//,/;},,,,,$(date -u +%Y-%m-%dT%H:%M:%SZ),\"$rel\"" >> "$MANIFEST"
      rm -rf "${WORK:?}/$slug"; continue
    fi

    n=$(find "$WORK/$slug" -maxdepth 1 -type f -iname '*.heic' | wc -l | tr -d ' ')
    echo "  [imgs] $n HEIC downloaded"
    [ "$n" -lt 20 ] && echo "  [WARN] fewer than 20 images"
    if [ "$n" -eq 0 ]; then echo "  [FAIL] no images"; rm -rf "${WORK:?}/$slug"; continue; fi

    out="$WORK/$slug.usdz"; log="$WORK/$slug.log"
    echo "  [run ] reconstructing..."
    if "$BIN" "$WORK/$slug" "$out" --detail full --ordering sequential --sensitivity normal > "$log" 2>&1; then
      status="ok"
    else
      status="FAILED"; echo "  [FAIL] reconstruction:"; tail -3 "$log"
    fi

    if [ -f "$out" ]; then
      echo "  [push] $(du -h "$out" | cut -f1) -> Drive"
      rclone copy "$out" "$capsrc/" --retries 5 || status="UPLOAD_FAILED"
    fi
    rclone copy "$log" "$capsrc/" --retries 5 >/dev/null 2>&1

    el=$(logval elapsed_sec "$log"); iv=$(logval invalid_total "$log")
    sk=$(logval skipped_total "$log"); ds=$(logval downsampled "$log")
    echo "$slug,$status,$n,${flags//,/;},${el:-},${iv:-},${sk:-},${ds:-},$(date -u +%Y-%m-%dT%H:%M:%SZ),\"$rel\"" >> "$MANIFEST"
    echo "  [done] $status  invalid=${iv:-?} skipped=${sk:-?} downsampled=${ds:-?}"
    rm -rf "${WORK:?}/$slug" "$out" "$log"
  done 3< /tmp/_ra_todo.tsv

  echo
  echo "=============================================================="
  echo " Run finished. Manifest: $MANIFEST"
  echo " Problems (not ok, downsampled true, invalid > 0, skipped >= 10):"
  awk -F',' 'NR > 1 && ($2 != "ok" || $8 == "true" || ($6 + 0) > 0 || ($7 + 0) >= 10)' "$MANIFEST" \
    | sed 's/^/   /' | grep . || echo "   none"
  echo
  echo " Then rerun   ./recon_all.sh list   : TODO should be only BIG rows."
}

case "$MODE" in
  list) do_list ;;
  run)  do_run ;;
  *)    echo "usage: ./recon_all.sh [list [\"<drive root>\"] | run]"; exit 2 ;;
esac
