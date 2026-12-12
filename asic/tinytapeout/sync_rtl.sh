#!/usr/bin/env bash
# Copy the RTL into the Tiny Tapeout project (which must be self-contained),
# or with --check only report whether the copies are up to date.
set -euo pipefail
cd "$(dirname "$0")/../.."
dst=asic/tinytapeout/project/src
status=0
for f in $(grep -v '^\s*#' rtl/files.f | sed '/^\s*$/d'); do
  if [ "${1:-}" = "--check" ]; then
    cmp -s "$f" "$dst/$(basename "$f")" || { echo "out of date: $dst/$(basename "$f")"; status=1; }
  else
    cp "$f" "$dst/"
  fi
done
[ "${1:-}" = "--check" ] && [ $status -eq 0 ] && echo "Tiny Tapeout RTL copies are up to date"
exit $status
