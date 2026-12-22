#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# Prints the total number of allocation calls in one heaptrack profile.
#
# heaptrack_print also lists "N calls to allocation functions" for each
# allocator, starting with the largest one. Only the summary line has the
# total, so a check that reads the first match misses growth in any smaller
# allocator. A profile without a summary is an error, never zero allocations.
#
# Usage: heaptrack-allocation-total.sh PROFILE

set -eu

[ -r "$1" ] || { echo "error: heaptrack profile is not readable: $1" >&2; exit 1; }
total=$(heaptrack_print "$1" 2>/dev/null | sed -n 's/^calls to allocation functions: \([0-9][0-9]*\).*/\1/p')
case $total in
    ''|*[!0-9]*) echo "error: heaptrack profile has no allocation total: $1" >&2; exit 1 ;;
esac
printf '%s\n' "$total"
