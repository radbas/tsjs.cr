#!/bin/sh
# Copies the QuickJS-ng core files of a release tag into vendor/quickjs.
#
#   tools/update-quickjs.sh v0.18.0
#
# Only the engine core is vendored (no quickjs-libc, no qjs/qjsc). After a
# bump, diff quickjs.h against the previous version and re-port the static
# inline helpers in src/radbas-tsjs/lib_quickjs/value.cr, then run the full spec suite.
set -eu

tag="${1:?usage: $0 <tag, e.g. v0.18.0>}"
repo="https://github.com/quickjs-ng/quickjs"
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="$root/vendor/quickjs"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$tag" "$repo" "$tmp/quickjs"
src="$tmp/quickjs"

files="
  LICENSE
  quickjs.c quickjs.h quickjs-atom.h quickjs-opcode.h quickjs-c-atomics.h
  libregexp.c libregexp.h libregexp-opcode.h
  libunicode.c libunicode.h libunicode-table.h
  dtoa.c dtoa.h
  cutils.h list.h
"

rm -rf "$dest"
mkdir -p "$dest"
for f in $files; do
  cp "$src/$f" "$dest/$f"
done
# Precompiled JS builtins that quickjs.c includes.
for f in "$src"/builtin-*.h; do
  [ -e "$f" ] && cp "$f" "$dest/"
done

# Fail early if the core includes a file we didn't copy.
for f in "$dest"/*.c "$dest"/*.h; do
  grep -o '^#include "[^"]*"' "$f" | sed 's/#include "\(.*\)"/\1/' | while read -r inc; do
    if [ ! -e "$dest/$inc" ]; then
      echo "missing include $inc (from $(basename "$f"))" >&2
      exit 1
    fi
  done
done

echo "${tag#v}" > "$dest/VERSION"
echo "$(git -C "$src" rev-parse HEAD)" > "$dest/COMMIT"
echo "vendored QuickJS-ng ${tag#v} into vendor/quickjs"
