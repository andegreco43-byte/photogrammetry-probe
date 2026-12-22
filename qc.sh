#!/bin/bash
# qc.sh — quick log QC for every reconstruction under a Drive path.
#
#   ./qc.sh                                              # whole R01 Lymphedema Project
#   ./qc.sh "R01 Lymphedema Project/Rat Volumes/Study 1" # one subtree
#
# Downloads every .log (small files) to ~/scratch/qclogs and prints:
#   logs / models     should be equal
#   downsampled       every line should be false
#   invalid           every line should be 0
#   parameters        every line should be full / sequential / normal
#   incomplete        logs without "=== complete ===" (should be none)
#   skipped 10+       captures with 10 or more skipped samples (should be none)
# For per-capture verdicts (READY / REVIEW / TODO), use ./recon_all.sh instead.

set -u
export PATH="$HOME/bin:$PATH"

P="gdrive:${1:-R01 Lymphedema Project}"
D="$HOME/scratch/qclogs"

command -v rclone >/dev/null || { echo "ERROR: rclone not on PATH (run ./setup.sh)"; exit 1; }

rm -rf "$D"; mkdir -p "$D"
echo "Downloading logs from $P ..."
rclone copy "$P" "$D" --ignore-case --include "*.log" \
  --transfers 16 --retries 8 --low-level-retries 20 \
  || echo "WARN: some logs failed to download; counts may be low"
cd "$D" || exit 1

nlogs=$(find . -type f -iname '*.log' | wc -l | tr -d ' ')
nmod=$(rclone lsf "$P" -R --files-only --ignore-case --include "*.usdz" --retries 8 | wc -l | tr -d ' ')
echo
echo "logs:   $nlogs"
echo "models: $nmod"
[ "$nlogs" = "$nmod" ] || echo "  -> not equal: some captures have a log but no model, or extra logs/models"

echo
echo "downsampled:"
grep -rah '^downsampled' . | sort | uniq -c

echo
echo "invalid:"
grep -rah '^invalid_total' . | sort | uniq -c

echo
echo "parameters (detail / ordering / sensitivity):"
grep -rahE '^(detail|ordering|sensitivity)' . | tr -s ' ' | sort | uniq -c

echo
echo "incomplete (no '=== complete ==='):"
inc=$(find . -type f -iname '*.log' -exec grep -aL '=== complete ===' {} + 2>/dev/null)
[ -n "$inc" ] && printf '%s\n' "$inc" | sed 's/^/  /' || echo "  none"

echo
echo "skipped 10+:"
sk=$(grep -raE '^skipped_total:[[:space:]]*[1-9][0-9]' . 2>/dev/null)
[ -n "$sk" ] && printf '%s\n' "$sk" | sed 's/^/  /' || echo "  none"
