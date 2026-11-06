#!/usr/bin/env bash
# Make a copied engine executable on Apple silicon.
#
# `rsync -a` / `cp` into a synced folder can carry FinderInfo and resource
# forks.  The kernel then rejects the ad-hoc signature and kills the process
# with SIGKILL before it prints anything, which looks exactly like a crash.
# Clearing the detritus and re-signing ad-hoc restores a runnable binary.
set -euo pipefail

[[ $# -ge 1 ]] || { echo "usage: sign-engine.sh PATH [PATH...]" >&2; exit 2; }

status=0
for target in "$@"; do
  [[ -f "$target" ]] || continue
  xattr -cr "$target" 2>/dev/null || true
  # The engine links its Homebrew-free dependency libraries through @rpath but
  # was built with only /tmp/vela-env/lib in LC_RPATH, so a bundle copied to
  # another machine could not find them.  Anchoring on @loader_path makes the
  # libraries that sit next to the executable authoritative.
  if ! otool -l "$target" 2>/dev/null | grep -q "@loader_path"; then
    install_name_tool -add_rpath "@loader_path" "$target" 2>/dev/null || true
  fi
  if ! codesign --force --sign - --timestamp=none "$target" >/dev/null 2>&1; then
    echo "warning: could not re-sign $target" >&2
    status=1
    continue
  fi
  if ! "$target" --version >/dev/null 2>&1; then
    echo "error: $target is still not runnable after signing" >&2
    status=1
  fi
done
exit "$status"
