#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${BUILD_DIR:-$PROJECT_DIR/build}"
DIST_DIR="${DIST_DIR:-$PROJECT_DIR/dist}"
PATCH_DIR="$PROJECT_DIR/patches"
JOBS="$(nproc)"
STAGE="${STAGE:-all}"

GHC_VERSION="${GHC_VERSION:-8.8.3}"
TARGET=loongarch64-linux-musl
BOOT_URL="https://downloads.haskell.org/~ghc/${GHC_VERSION}/ghc-${GHC_VERSION}-x86_64-deb9-linux.tar.xz"
GHC_SRC_URL="https://downloads.haskell.org/~ghc/${GHC_VERSION}/ghc-${GHC_VERSION}-src.tar.xz"
CROSS_URL="https://github.com/loong64/musl-cross-make/releases/download/20260507/loongarch64-linux-musl-cross.tgz"
NCURSES_URL="https://ftp.gnu.org/gnu/ncurses/ncurses-6.5.tar.gz"
COMPAT_DEB="libtinfo5_6.2-0ubuntu2_amd64.deb"
COMPAT_DEB_URL="https://archive.ubuntu.com/ubuntu/pool/universe/n/ncurses/$COMPAT_DEB"

DOWNLOADS="$BUILD_DIR/downloads"
STAMPS="$BUILD_DIR/stamps"
TOOLCHAIN="$BUILD_DIR/toolchain/loongarch64-linux-musl-cross"
BOOT_INSTALL="$BUILD_DIR/bootstrap-install"
SRC_DIR="$BUILD_DIR/src/ghc-$GHC_VERSION"
NCURSES_PREFIX="$TOOLCHAIN/loongarch64-linux-musl"
GMP_WORK="$BUILD_DIR/gmp-source"

GHC_PATCHES=(
  "$PATCH_DIR/ghc-${GHC_VERSION}-loongarch64.patch"
)
LIBFFI_PATCHES=(
  "$PATCH_DIR/0001-Support-loongarch64.patch"
)

log() { printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

ensure_dirs() {
  mkdir -p "$DOWNLOADS" "$STAMPS" "$BUILD_DIR/src" "$BUILD_DIR/toolchain"
}

fetch() {
  local file="$1" url="$2"
  if [ ! -s "$DOWNLOADS/$file" ]; then
    log "download $file"
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 \
      -o "$DOWNLOADS/$file.part" "$url"
    mv "$DOWNLOADS/$file.part" "$DOWNLOADS/$file"
  fi
}

apply_patches() {
  local target_dir="$1" stamp_prefix="$2"
  shift 2
  local patches=("$@")
  local patch stamp hash
  for patch in "${patches[@]}"; do
    [ -f "$patch" ] || { echo "missing patch: $patch" >&2; exit 1; }
    hash="$(sha256sum "$patch" | awk '{print $1}')"
    stamp="$STAMPS/${stamp_prefix}.$(basename "$patch").applied"
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$hash" ]; then
      log "patch already applied: $(basename "$patch")"
      continue
    fi
    if [ -f "$stamp" ]; then
      echo "patch changed after application: $patch" >&2
      echo "remove $stamp and rebuild from a clean source tree" >&2
      exit 1
    fi
    log "apply patch: $(basename "$patch")"
    (cd "$target_dir" && patch -p1 --batch --forward -i "$patch")
    printf '%s\n' "$hash" > "$stamp"
  done
}

prepare_toolchain() {
  fetch "$(basename "$CROSS_URL")" "$CROSS_URL"
  if [ ! -x "$TOOLCHAIN/bin/loongarch64-linux-musl-gcc" ]; then
    log "extract cross toolchain"
    tar xf "$DOWNLOADS/$(basename "$CROSS_URL")" -C "$BUILD_DIR/toolchain"
  fi
  mkdir -p "$BUILD_DIR/ccache-bin"
  for name in gcc g++ cc c++ \
              loongarch64-linux-musl-gcc loongarch64-linux-musl-g++; do
    ln -sf /usr/bin/ccache "$BUILD_DIR/ccache-bin/$name"
  done
  export PATH="$BUILD_DIR/ccache-bin:$TOOLCHAIN/bin:$PATH"
}

prepare_libffi_source() {
  local tarball listing top work
  tarball="$(find "$SRC_DIR/libffi-tarballs" -maxdepth 1 -name 'libffi-*.tar.gz' | head -1)"
  [ -n "$tarball" ] || { echo "libffi tarball not found" >&2; exit 1; }
  listing="$(tar tzf "$tarball")"
  top="${listing%%$'\n'*}"
  top="${top%%/*}"
  case "$listing" in
    *"$top/src/loongarch64/ffi.c"*)
      log "libffi already patched"
      return
      ;;
  esac
  log "patch bundled libffi for LoongArch64"
  work="$(mktemp -d)"
  tar xf "$tarball" -C "$work"
  (cd "$work/$top" && patch -p1 --batch --forward -i "${LIBFFI_PATCHES[0]}")
  tar czf "$tarball" -C "$work" "$top"
  rm -rf "$work"
}

prepare_gmp_source() {
  local tarball="$SRC_DIR/libraries/integer-gmp/gmp/gmp-tarballs/gmp-6.1.2-nodoc.tar.bz2"
  local dirname="gmp-6.1.2"
  local stamp="$STAMPS/gmp-config-updated.done"
  if [ ! -f "$stamp" ]; then
    log "update bundled gmp config.sub/config.guess"
    rm -rf "$GMP_WORK"
    mkdir -p "$GMP_WORK"
    tar xf "$tarball" -C "$GMP_WORK"
    cp "$SRC_DIR/config.sub" "$SRC_DIR/config.guess" "$GMP_WORK/$dirname/"
    tar cjf "$tarball" -C "$GMP_WORK" "$dirname"
    touch "$stamp"
  fi
}

prepare_ghc_source() {
  if [ ! -d "$SRC_DIR" ]; then
    log "extract ghc source"
    fetch "$(basename "$GHC_SRC_URL")" "$GHC_SRC_URL"
    tar xf "$DOWNLOADS/$(basename "$GHC_SRC_URL")" -C "$BUILD_DIR/src"
    rm -f "$STAMPS/ghc."*.applied "$STAMPS/ghc-autoreconf.done"
  fi
  apply_patches "$SRC_DIR" ghc "${GHC_PATCHES[@]}"
  if [ ! -f "$STAMPS/ghc-autoreconf.done" ]; then
    log "regenerate configure scripts"
    : > "$BUILD_DIR/ghc-autoreconf.log"
    while IFS= read -r -d '' conf; do
      (cd "$(dirname "$conf")" && autoreconf -fi >>"$BUILD_DIR/ghc-autoreconf.log" 2>&1)
    done < <(find "$SRC_DIR" -name configure.ac -print0)
    touch "$STAMPS/ghc-autoreconf.done"
  fi
  prepare_libffi_source
  prepare_gmp_source
}

prepare_ncurses() {
  fetch "$(basename "$NCURSES_URL")" "$NCURSES_URL"
  if [ ! -f "$NCURSES_PREFIX/lib/libtinfo.a" ]; then
    log "build ncurses for terminfo"
    mkdir -p "$BUILD_DIR/ncurses-build"
    tar xf "$DOWNLOADS/$(basename "$NCURSES_URL")" -C "$BUILD_DIR/ncurses-build"
    (cd "$BUILD_DIR/ncurses-build/ncurses-6.5" &&
      ./configure \
        --build=x86_64-pc-linux-gnu --host="$TARGET" --prefix="$NCURSES_PREFIX" \
        --enable-static --disable-shared --without-cxx --without-ada \
        --disable-db-install --with-normal \
        CC="ccache loongarch64-linux-musl-gcc" \
        CFLAGS="-O2 -fcommon -mcmodel=medium" \
        >"$BUILD_DIR/ncurses-configure.log" 2>&1 &&
      make -j"$JOBS" >"$BUILD_DIR/ncurses-make.log" 2>&1 &&
      make install.libs install.includes >"$BUILD_DIR/ncurses-install.log" 2>&1)
    ln -sf libncursesw.a "$NCURSES_PREFIX/lib/libtinfo.a"
    ln -sf libncursesw.a "$NCURSES_PREFIX/lib/libncurses.a"
  fi
}

prepare_compat_libs() {
  local root="$BUILD_DIR/compat/root"
  if [ ! -e "$root/lib/x86_64-linux-gnu/libtinfo.so.5" ]; then
    log "prepare libtinfo5"
    fetch "$COMPAT_DEB" "$COMPAT_DEB_URL"
    mkdir -p "$root"
    dpkg-deb -x "$DOWNLOADS/$COMPAT_DEB" "$root"
  fi
  export LD_LIBRARY_PATH="$root/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
}

prepare_bootstrap_ghc() {
  fetch "$(basename "$BOOT_URL")" "$BOOT_URL"
  if [ "$("$BOOT_INSTALL/bin/ghc" --numeric-version 2>/dev/null || true)" != "$GHC_VERSION" ] ||
     ! "$BOOT_INSTALL/bin/ghc-pkg" latest ghc-prim >/dev/null 2>&1; then
    log "install x86_64 bootstrap ghc"
    rm -rf "$BOOT_INSTALL" "$BUILD_DIR/bootstrap-src"
    mkdir -p "$BUILD_DIR/bootstrap-src"
    tar xf "$DOWNLOADS/$(basename "$BOOT_URL")" -C "$BUILD_DIR/bootstrap-src"
    (cd "$BUILD_DIR/bootstrap-src/ghc-$GHC_VERSION" &&
      ./configure --prefix="$BOOT_INSTALL" >"$BUILD_DIR/bootstrap-configure.log" 2>&1 &&
      make install >"$BUILD_DIR/bootstrap-install.log" 2>&1)
  fi
  export PATH="$BOOT_INSTALL/bin:$PATH"
}

configure_ghc() {
  local cflags="-O2 -fcommon -mcmodel=medium -Wno-error=implicit-function-declaration -Wno-error=implicit-int"
  local cfg="$GHC_VERSION|$TARGET|$NCURSES_PREFIX|$BOOT_INSTALL|$cflags"
  local stamp="$STAMPS/ghc-configure.done"
  if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$cfg" ] && [ -f "$SRC_DIR/config.status" ]; then
    log "ghc already configured"
    return
  fi
  rm -f "$SRC_DIR/config.status"
  log "configure ghc cross build"
  if ! (cd "$SRC_DIR" && \
    GHC="$BOOT_INSTALL/bin/ghc" \
    CC=loongarch64-linux-musl-gcc \
    CXX=loongarch64-linux-musl-g++ \
    LD=loongarch64-linux-musl-ld \
    AR=loongarch64-linux-musl-ar \
    NM=loongarch64-linux-musl-nm \
    RANLIB=loongarch64-linux-musl-ranlib \
    OBJDUMP=loongarch64-linux-musl-objdump \
    STRIP=loongarch64-linux-musl-strip \
    CC_STAGE0=gcc LD_STAGE0=ld AR_STAGE0=ar \
    ./configure \
      --build=x86_64-pc-linux-gnu \
      --host=x86_64-pc-linux-gnu \
      --target="$TARGET" \
      --prefix="$BUILD_DIR/install" \
      --enable-unregisterised \
      CFLAGS="$cflags" \
      >"$BUILD_DIR/ghc-configure.log" 2>&1); then
    cat "$BUILD_DIR/ghc-configure.log" >&2
    return 1
  fi
  printf '%s\n' "$cfg" > "$stamp"
}

build_ghc() {
  log "build ghc stage1 + stage2"
  local docs=(HADDOCK_DOCS=NO BUILD_DOCBOOK_HTML=NO BUILD_DOCBOOK_PS=NO BUILD_DOCBOOK_PDF=NO)
  local opts=(BUILD_PROF_LIBS=NO)
  (cd "$SRC_DIR" && make -j"$JOBS" PARALLEL="$JOBS" V=1 "${docs[@]}" "${opts[@]}")
  log "build binary distribution"
  (cd "$SRC_DIR" && make binary-dist PARALLEL="$JOBS" V=1 "${docs[@]}" "${opts[@]}")
}

collect_dist() {
  local tarball="$SRC_DIR/ghc-${GHC_VERSION}-loongarch64-unknown-linux.tar.xz"
  [ -f "$tarball" ] || { echo "binary dist not found: $tarball" >&2; exit 1; }
  mkdir -p "$DIST_DIR"
  cp -f "$tarball" "$DIST_DIR/"
  log "dist: $DIST_DIR/$(basename "$tarball")"
}

main() {
  ensure_dirs
  prepare_toolchain
  prepare_ghc_source
  prepare_ncurses
  prepare_compat_libs
  prepare_bootstrap_ghc
  configure_ghc
  if [ "$STAGE" = "prepare" ]; then
    return 0
  fi
  build_ghc
  collect_dist
}

main "$@"
