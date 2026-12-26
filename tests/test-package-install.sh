#!/usr/bin/env bash

# Simulates the PKGBUILD package() step with the pinned upstream source and
# verifies the installed payload actually runs: /opt/shared_dir/shared_dir
# --help must work from the packaging tree, which is only true when helper/
# and scripts/ were installed next to the main script.
#
# Source resolution, first match wins:
#   1. SHARED_DIR_SRC      path to an upstream git checkout (tarball is
#                          rebuilt with git archive and its SHA-256 must
#                          match the checksum pinned in PKGBUILD)
#   2. ../aur-shared_dir           sibling checkout, same rules
#   3. SHARED_DIR_TARBALL  path to a ready-made release tarball
#   4. the PKGBUILD source URL (works once the upstream repo is public)
# With no source at all the test SKIPs with exit 0.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
PACKAGE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly PACKAGE_DIR
readonly PKGBUILD_PATH="$PACKAGE_DIR/PKGBUILD"
readonly UPSTREAM_REPO="haku-os/aur-shared_dir"

die() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

read_pkgver() {
  awk -F= '/^pkgver=/{gsub(/ /, "", $2); print $2; exit}' "$PKGBUILD_PATH"
}

read_archive_checksum() {
  awk -F "'" '
    /^sha256sums=\(/ { in_checksums = 1; next }
    in_checksums && /^\)/ { exit }
    in_checksums && NF >= 2 { print $2; exit }
  ' "$PKGBUILD_PATH"
}

pkgver="$(read_pkgver)"
readonly pkgver
archive_prefix="aur-shared_dir-${pkgver}/"
readonly archive_prefix

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
src_dir="$tmp_dir/src"
pkg_dir="$tmp_dir/pkg"

resolve_source_dir() {
  if [[ -n ${SHARED_DIR_SRC:-} ]]; then
    printf '%s\n' "$SHARED_DIR_SRC"
    return 0
  fi
  if [[ -d "$PACKAGE_DIR/../aur-shared_dir" ]]; then
    printf '%s\n' "$PACKAGE_DIR/../aur-shared_dir"
    return 0
  fi
  return 1
}

verify_tarball_checksum() {
  local tarball=$1
  local checksum
  checksum="$(sha256sum "$tarball" | awk '{print $1}')"
  [[ $checksum == "$(read_archive_checksum)" ]] ||
    die "tarball checksum $checksum does not match the one pinned in PKGBUILD"
}

assert_mode() {
  local path=$1 expected_mode=$2 label=$3
  local actual_mode
  actual_mode="$(stat -c '%a' "$path" 2>/dev/null || echo ausente)"
  [[ $actual_mode == "$expected_mode" ]] ||
    die "$label no quedó instalado con $expected_mode (está: $actual_mode)"
}

# Reproduce the byte-exact GitHub web tarball from a git checkout.
build_tarball_from_checkout() {
  local checkout=$1
  local tarball=$2
  git -C "$checkout" archive --format=tar \
    --prefix="$archive_prefix" "v${pkgver}" | gzip -n -6 >"$tarball"
  verify_tarball_checksum "$tarball"
}

# A plain source tree (no .git): tar it under the expected prefix. The
# checksum cannot be verified in this mode.
build_tarball_from_tree() {
  local tree=$1
  local tarball=$2
  cp -a "$tree" "$tmp_dir/$archive_prefix"
  tar -C "$tmp_dir" -czf "$tarball" "$archive_prefix"
}

main() {
  local source_dir="" tarball=""

  if source_dir="$(resolve_source_dir)"; then
    tarball="$tmp_dir/source.tar.gz"
    if [[ -d "$source_dir/.git" ]]; then
      build_tarball_from_checkout "$source_dir" "$tarball"
    else
      printf 'WARN: %s no es un checkout git; no se puede verificar el checksum\n' "$source_dir" >&2
      build_tarball_from_tree "$source_dir" "$tarball"
    fi
  elif [[ -n ${SHARED_DIR_TARBALL:-} ]]; then
    tarball="$SHARED_DIR_TARBALL"
    verify_tarball_checksum "$tarball"
  else
    tarball="$tmp_dir/source.tar.gz"
    if ! curl --fail --location --silent --show-error \
      "https://github.com/${UPSTREAM_REPO}/archive/refs/tags/v${pkgver}.tar.gz" \
      --output "$tarball"; then
      printf 'SKIP: no hay fuente de %s v%s disponible (repo privado y sin checkout)\n' \
        "$UPSTREAM_REPO" "$pkgver"
      exit 0
    fi
    verify_tarball_checksum "$tarball"
  fi

  [[ $pkgver != '0.3.0' ]] || die "el paquete sigue anclado a v0.3.0; debe empaquetar el release nuevo"
  [[ $pkgver != '0.3.2' ]] || die "el paquete sigue anclado a v0.3.2; debe empaquetar v0.3.3"

  mkdir -p "$src_dir"
  tar -C "$src_dir" -xzf "$tarball"
  cp "$PACKAGE_DIR/shared_dir" "$src_dir/shared_dir"

  # package() tal como la correría makepkg.
  (cd "$PACKAGE_DIR" && srcdir="$src_dir" pkgdir="$pkg_dir" bash -c 'source ./PKGBUILD && package')
  [[ -x "$pkg_dir/usr/bin/shared_dir" ]] || die "falta el wrapper /usr/bin/shared_dir"

  # Todo .sh de helper/ y scripts/ debe estar instalado, ejecutable y 755.
  local rel
  while IFS= read -r rel; do
    assert_mode "$pkg_dir/opt/shared_dir/$rel" 755 "helper/scripts: $rel"
  done < <(cd "$src_dir/$archive_prefix" && find helper scripts -name '*.sh' | sort)

  # La sonda que atrapa este bug: el script corre desde el pkgdir y expone el producto nuevo.
  local help_out
  if ! help_out="$("$pkg_dir/opt/shared_dir/shared_dir" --help 2>&1)"; then
    die "shared_dir --help no corre desde el pkgdir (¿falta helper/ o scripts/?)"
  fi
  grep -Fq -- '--slice' <<< "$help_out" ||
    die "shared_dir --help no expone --slice (release viejo empaquetado: v${pkgver})"

  # --slice copia wrappers y entorno Android desde $SCRIPT_DIR/assets/.
  [[ -d "$pkg_dir/opt/shared_dir/assets" ]] ||
    die "falta /opt/shared_dir/assets (--slice no puede entregar wrappers ni Android)"
  local wrapper android_file
  for wrapper in nvim rvim cvim 2kvim craftvim; do
    assert_mode "$pkg_dir/opt/shared_dir/assets/nvim-wrappers/$wrapper" 755 \
      "wrapper /opt/shared_dir/assets/nvim-wrappers/$wrapper"
  done
  for android_file in 10-android.conf android.sh android.fish; do
    assert_mode "$pkg_dir/opt/shared_dir/assets/android/$android_file" 644 \
      "asset /opt/shared_dir/assets/android/$android_file"
  done

  # Reparación continua: script de reparación, 6 watchers, 6 services y 6 timers.
  local fix_bin="$pkg_dir/usr/bin/fix_shared_dir_perms.sh"
  assert_mode "$fix_bin" 755 "/usr/bin/fix_shared_dir_perms.sh"
  bash -n "$fix_bin" || die "/usr/bin/fix_shared_dir_perms.sh tiene error de sintaxis"

  local -a monitored_units=(
    android-projects-perms
    android-sdk-perms
    z-drive-perms
    z-home-repos-perms
    z-perms
    zt-perms
  )
  local unit watcher service timer suffix
  for unit in "${monitored_units[@]}"; do
    watcher="$pkg_dir/usr/bin/${unit}_watcher.sh"
    assert_mode "$watcher" 755 "watcher /usr/bin/${unit}_watcher.sh"
    bash -n "$watcher" || die "watcher ${unit}_watcher.sh tiene error de sintaxis"
    grep -Fxq 'FIX_SCRIPT="/usr/bin/fix_shared_dir_perms.sh"' "$watcher" ||
      die "watcher ${unit}_watcher.sh no apunta a /usr/bin/fix_shared_dir_perms.sh"

    service="$pkg_dir/usr/lib/systemd/system/${unit}.service"
    assert_mode "$service" 644 "unidad /usr/lib/systemd/system/${unit}.service"
    grep -Fxq "ExecStart=/usr/bin/${unit}_watcher.sh" "$service" ||
      die "unidad ${unit}.service no apunta a ExecStart=/usr/bin/${unit}_watcher.sh"

    timer="$pkg_dir/usr/lib/systemd/system/${unit}.timer"
    assert_mode "$timer" 644 "timer /usr/lib/systemd/system/${unit}.timer"
    grep -Fxq '[Timer]' "$timer" ||
      die "timer ${unit}.timer no contiene sección [Timer]"

    for suffix in service timer; do
      assert_mode "$pkg_dir/opt/shared_dir/systemd/${unit}.${suffix}" 644 \
        "payload /opt/shared_dir/systemd/${unit}.${suffix}"
    done
  done

  printf 'ok package() instaló v%s, payload completo, assets de --slice, script de reparación, watchers, timers y unidades\n' "$pkgver"
}

main
