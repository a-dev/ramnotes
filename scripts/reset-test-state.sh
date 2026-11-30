#!/bin/bash
# Remove RAMnotes data from the current macOS account before a manual test pass.
# Without --yes, the script only prints what it would remove.
set -euo pipefail

usage() {
  echo "Usage: bash scripts/reset-test-state.sh [--yes] [--builds] [--include-release]" >&2
  echo "  --yes     Remove the listed paths. Without it, only list them." >&2
  echo "  --builds  Also remove Xcode build products of RAMnotes." >&2
  echo "  --include-release  Also include installed RAMnotes and its data." >&2
}

apply=false
builds=false
include_release=false
for arg in "$@"; do
  case "$arg" in
    --yes) apply=true ;;
    --builds) builds=true ;;
    --include-release) include_release=true ;;
    *) usage; exit 1 ;;
  esac
done

bundle_ids=(
  com.ramnotes.RAMnotes.dev
  com.ramnotes.RAMnotes.dev.LoginHelper
  com.ramnotes.RAMnotes.uitests.xctrunner
)
if $include_release; then
  bundle_ids+=(
    com.ramnotes.RAMnotes
    com.ramnotes.RAMnotes.LoginHelper
    dev.ramnotes.app
  )
fi

paths=()
for id in "${bundle_ids[@]}"; do
  paths+=(
    "$HOME/Library/Containers/$id"
    "$HOME/Library/Application Scripts/$id"
    "$HOME/Library/Saved Application State/$id.savedState"
    "$HOME/Library/Preferences/$id.plist"
    "$HOME/Library/Caches/$id"
    "$HOME/Library/HTTPStorages/$id"
  )
done
if $include_release; then
  paths+=("/Applications/RAMnotes.app" "$HOME/Applications/RAMnotes.app")
fi

if $builds; then
  repo_root="$(cd "$(dirname "$0")/.." && pwd)"
  paths+=("$repo_root/build/DerivedData")
  for dir in "$HOME"/Library/Developer/Xcode/DerivedData/ramnotes-*; do
    [[ -e "$dir" ]] && paths+=("$dir")
  done
fi

# Query by bundle ID because the Debug and Release executables share a name.
osascript -l JavaScript - "$apply" "${bundle_ids[@]}" <<'JXA'
ObjC.import("AppKit");

function run(args) {
    const apply = args[0] === "true";
    for (const id of args.slice(1)) {
        const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(id);
        if (Number(apps.count) === 0) continue;
        if (!apply) {
            console.log(id + " is running. With --yes, the script quits it first.");
            continue;
        }
        console.log("Quitting " + id + ".");
        for (let index = 0; index < apps.count; index++) {
            apps.objectAtIndex(index).terminate;
        }
        const deadline = Date.now() + 10000;
        while ($.NSRunningApplication.runningApplicationsWithBundleIdentifier(id).count > 0) {
            if (Date.now() >= deadline) {
                throw new Error(id + " is still running. Quit it, then run this script again.");
            }
            $.NSThread.sleepForTimeInterval(0.2);
        }
    }
}
JXA

found=0
failed=()
for path in "${paths[@]}"; do
  [[ -e "$path" ]] || continue
  found=$((found + 1))
  if $apply; then
    echo "Remove: $path"
    rm -rf "$path" 2>/dev/null || failed+=("$path")
  else
    echo "Would remove: $path"
  fi
done

if [[ $found -eq 0 ]]; then
  echo "No RAMnotes data found."
elif ! $apply; then
  echo "Run again with --yes to remove these paths."
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  echo
  echo "macOS did not allow removal of these paths:" >&2
  printf '  %s\n' "${failed[@]}" >&2
  echo "macOS protects app containers. Give your terminal app Full Disk Access in" >&2
  echo "System Settings > Privacy & Security, then run this script again." >&2
  echo "Or drag each path to the Trash in Finder and empty the Trash." >&2
fi

echo
echo "To reset privacy permissions separately, run:"
for id in "${bundle_ids[@]}"; do
  echo "  tccutil reset All $id"
done
echo "Review the corresponding entries in System Settings > General > Login Items & Extensions."

[[ ${#failed[@]} -eq 0 ]] || exit 1
