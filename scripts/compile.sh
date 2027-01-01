#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
target=${1:-main}
mkdir -p .build
work=$(mktemp -d .build/compile.XXXXXX)
trap 'rm -rf "$work"' EXIT
# Compile in a private copy so neither a previous definition nor a failed
# load can supply a stale main. The installed dependency project is read-only.
cp -R .build/code "$work/db"
export UCM_DB="$work/db"
cat backend/*.u > "$work/program.u"
# Embed the atomic Redis update in both native and container builds.
printf '\nredisRecord : Text\nredisRecord = """\n' >> "$work/program.u"
cat backend/record.lua >> "$work/program.u"
printf '\n"""\n' >> "$work/program.u"
if [ "$target" != main ]; then cat "tests/$target.u" >> "$work/program.u"; fi
printf 'load %s/program.u\nupdate\ncompile %s %s/program\nquit\n' "$work" "$target" "$work" |
  scripts/ucm --no-file-watch > ".build/$target.log" 2>&1 || { cat ".build/$target.log"; exit 1; }
if [ ! -s "$work/program.uc" ]; then cat ".build/$target.log"; exit 1; fi
mv "$work/program.uc" ".build/$target.uc"
