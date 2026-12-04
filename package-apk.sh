#!/bin/sh
# Run on Alpine loongarch64 with abuild and a configured signing key.
set -eu

GHC_VERSION=${GHC_VERSION:-8.8.3}
export GHC_VERSION

root=$(cd "$(dirname "$0")" && pwd)
dist_dir=${DIST_DIR:-"$root/dist"}
archive="$dist_dir/ghc-$GHC_VERSION-loongarch64-unknown-linux.tar.xz"

apk add --no-cache abuild build-base gmp-dev libffi-dev ncurses-dev openssl perl pigz sudo xz
abuild-keygen -a -i -n

dist_dir=$(cd "$dist_dir" && pwd)
archive="$dist_dir/ghc-$GHC_VERSION-loongarch64-unknown-linux.tar.xz"
work=$(mktemp -d)

trap 'rm -rf "$work"' EXIT
mkdir -p "$work/ghc" "$work/repo"
cp "$root/alpine/APKBUILD" "$work/ghc/APKBUILD"
for f in "$root/alpine/"*.post-install; do
	[ -e "$f" ] || continue
	cp "$f" "$work/ghc/"
done
ln -s "$archive" "$work/ghc/$(basename "$archive")"

cd "$work/ghc"
set --
if [ "$(id -u)" = 0 ]; then set -- -F; fi
abuild "$@" checksum
abuild "$@" -P "$work/repo" -s "$work/ghc" -d
apk=$(find "$work/repo" -name "ghc-$GHC_VERSION-r0.apk" -print -quit)
[ -n "$apk" ] || { echo "abuild did not produce ghc-$GHC_VERSION-r0.apk" >&2; exit 1; }
cp "$apk" "$dist_dir/ghc-$GHC_VERSION-r0.apk"
echo "Created $dist_dir/ghc-$GHC_VERSION-r0.apk"
