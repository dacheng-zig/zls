#!/usr/bin/env bash
set -euo pipefail

# Cross-compile and package zls for mainstream platforms and architectures.
# Outputs release archives and SHA256SUMS.txt into $OUT_DIR (default: ./dist).

ROOT_DIR="${ZLS_RELEASE_ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT_DIR"

OPTIMIZE="${ZLS_RELEASE_OPTIMIZE:-ReleaseFast}"
STRIP="${ZLS_RELEASE_STRIP:-true}"
SKIP_TESTS="${ZLS_RELEASE_SKIP_TESTS:-0}"
OUT_DIR_RAW="${1:-$ROOT_DIR/dist}"

if [[ -n "${ZLS_RELEASE_TARGETS:-}" ]]; then
  read -r -a TARGETS <<< "$ZLS_RELEASE_TARGETS"
else
  TARGETS=(
    "aarch64-macos"
    "x86_64-macos"
    "x86_64-linux-musl"
    "aarch64-linux-musl"
    "x86_64-windows-gnu"
    "aarch64-windows-gnu"
  )
fi

extract_version() {
  local file="$1"
  sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -n 1
}

BUILD_ZON_VERSION="$(extract_version "$ROOT_DIR/build.zig.zon")"
RIG_ZON_VERSION="$(extract_version "$ROOT_DIR/rig.zon")"

if [[ -z "$BUILD_ZON_VERSION" || -z "$RIG_ZON_VERSION" ]]; then
  echo "error: failed to read version from build.zig.zon or rig.zon" >&2
  exit 1
fi

if [[ "$BUILD_ZON_VERSION" != "$RIG_ZON_VERSION" ]]; then
  echo "error: version mismatch: build.zig.zon ($BUILD_ZON_VERSION) != rig.zon ($RIG_ZON_VERSION); run 'rig sync'" >&2
  exit 1
fi

if [[ ! "$BUILD_ZON_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "error: invalid SemVer version '$BUILD_ZON_VERSION'" >&2
  exit 1
fi

VERSION="$BUILD_ZON_VERSION"
echo "Packaging zls v${VERSION} (optimize=${OPTIMIZE}, strip=${STRIP})"
echo "Zig toolchain: $(zig version)"

if command -v sha256sum >/dev/null 2>&1; then
  SHA256_CMD=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  SHA256_CMD=(shasum -a 256)
else
  echo "error: neither sha256sum nor shasum found" >&2
  exit 1
fi

if [[ "$SKIP_TESTS" != "1" ]]; then
  echo "==> Running unit tests (zig build test-unit)..."
  zig build test-unit
fi

WORK_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

rm -rf "$OUT_DIR_RAW"
mkdir -p "$OUT_DIR_RAW"
OUT_DIR="$(cd "$OUT_DIR_RAW" && pwd)"

ARCHIVES=()

for target in "${TARGETS[@]}"; do
  echo "==> Building ${target}..."
  prefix_dir="${WORK_DIR}/prefix-${target}"
  pkg_name="zls-${VERSION}-${target}"
  stage_dir="${WORK_DIR}/${pkg_name}"

  zig build \
    --prefix "$prefix_dir" \
    -Dtarget="$target" \
    -Doptimize="$OPTIMIZE" \
    -Dstrip="$STRIP"

  mkdir -p "$stage_dir"

  if [[ "$target" == *-windows-* ]]; then
    cp "${prefix_dir}/bin/zls.exe" "${stage_dir}/zls.exe"
    cp "$ROOT_DIR/LICENSE" "${stage_dir}/LICENSE"
    cp "$ROOT_DIR/README.md" "${stage_dir}/README.md"

    archive="${pkg_name}.zip"
    (
      cd "$WORK_DIR"
      zip -q -r -X "${OUT_DIR}/${archive}" "$pkg_name"
    )
  else
    cp "${prefix_dir}/bin/zls" "${stage_dir}/zls"
    chmod 0755 "${stage_dir}/zls"
    cp "$ROOT_DIR/LICENSE" "${stage_dir}/LICENSE"
    cp "$ROOT_DIR/README.md" "${stage_dir}/README.md"

    archive="${pkg_name}.tar.gz"
    COPYFILE_DISABLE=1 tar -czf "${OUT_DIR}/${archive}" -C "$WORK_DIR" "$pkg_name"
  fi

  ARCHIVES+=("$archive")
done

(
  cd "$OUT_DIR"
  "${SHA256_CMD[@]}" "${ARCHIVES[@]}" > SHA256SUMS.txt
  "${SHA256_CMD[@]}" -c SHA256SUMS.txt
)

echo ""
echo "Release artifacts written to ${OUT_DIR}:"
ls -lh "$OUT_DIR"
