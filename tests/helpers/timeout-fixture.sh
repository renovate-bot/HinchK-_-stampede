#!/usr/bin/env bash
# tests/helpers/timeout-fixture.sh — a PATH with timeout(1) and gtimeout(1)
# really hidden (GATE-HERM-2). Sourced by the suites, never executed directly.
#
# hide_timeout_binaries OUT_DIR fills OUT_DIR with a symlink to every
# executable on the current PATH except `timeout` and `gtimeout`. Exporting
# OUT_DIR as the whole PATH then hides both: prepending a directory is not
# enough, /usr/bin/timeout is still found on Linux. Everything else the
# suites need (git, jq, Python, their own stubs) keeps resolving, through its
# symlink. The caller asserts the premise itself: `command -v timeout` and
# `command -v gtimeout` both fail under the new PATH, and a needed tool still
# resolves.

hide_timeout_binaries() { # OUT_DIR
  local out="$1" dir ent name
  local dirs=()
  [[ -n "${PATH:-}" ]] || return 0
  mkdir -p "$out"
  IFS=: read -r -a dirs <<< "$PATH"
  for dir in "${dirs[@]}"; do
    [[ "$dir" == /* && -d "$dir" ]] || continue
    for ent in "$dir"/*; do
      [[ -f "$ent" && -x "$ent" ]] || continue
      name="${ent##*/}"
      [[ "$name" == timeout || "$name" == gtimeout ]] && continue
      [[ -e "$out/$name" ]] || ln -s "$ent" "$out/$name"
    done
  done
}
