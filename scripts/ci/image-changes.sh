#!/usr/bin/env bash
# Usage: image-changes.sh <base-ref>
# Prints one tab-separated line per changed $imagepolicy marker: bump, policy, from, to, file count. Majors first.
set -euo pipefail

git diff -U0 "$1" | awk '
  function bump(a, b,    x, y, nx, ny) {
    sub(/^[^0-9]*/, "", a); sub(/^[^0-9]*/, "", b)
    nx = split(a, x, /[.-]/); ny = split(b, y, /[.-]/)
    if (nx < 2 || ny < 2) return "other"
    if (x[1] != y[1]) return "major"
    if (x[2] != y[2]) return "minor"
    return "patch"
  }
  /^\+\+\+ / { file = substr($0, 7); next }
  file ~ /\.ya?ml$/ && /^[-+][^-+].*\{"\$imagepolicy": *"[^"]+"\}/ {
    match($0, /"\$imagepolicy": *"[^"]+"/)
    policy = substr($0, RSTART, RLENGTH); sub(/^[^:]*: *"/, "", policy); sub(/"$/, "", policy)
    if (policy ~ /:digest$/) next
    value = substr($0, 2); sub(/ *#.*/, "", value); sub(/^[^:]*: */, "", value); gsub(/["\047]/, "", value)
    if (policy !~ /:tag$/) { n = split(value, parts, ":"); value = parts[n] }
    sub(/^[^:]*:/, "", policy); sub(/:tag$/, "", policy)
    if (substr($0, 1, 1) == "-") old[file, policy] = value; else new[file, policy] = value
  }
  END {
    for (k in new) {
      if (old[k] == new[k]) continue
      split(k, kp, SUBSEP)
      count[kp[2] SUBSEP old[k] SUBSEP new[k]]++
    }
    for (row in count) {
      split(row, r, SUBSEP)
      kind = bump(r[2], r[3])
      printf "%d\t%s\t%s\t%s\t%s\t%d\n", (kind == "major" ? 0 : 1), kind, r[1], r[2], r[3], count[row]
    }
  }' | sort -t$'\t' -k1,1n -k3,3 | cut -f2-
