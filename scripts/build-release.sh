#!/usr/bin/env bash
set -euo pipefail

VERSION="0.1.0"
TAG="v${VERSION}"
DIST_DIR="dist/${TAG}"
STAGE_DIR="${DIST_DIR}/stage"
ARCHIVE="libzshell-${TAG}.tar.gz"

STATIC_UNIX_TARGETS=(
  "x86_64-linux-musl"
  "aarch64-linux-musl"
  "riscv64-linux-musl"
  "aarch64-macos"
  "x86_64-macos"
  "x86_64-freebsd"
  "aarch64-freebsd"
)

DYNAMIC_LINUX_TARGETS=(
  "x86_64-linux-gnu"
  "aarch64-linux-gnu"
  "riscv64-linux-gnu"
)

WINDOWS_TARGETS=(
  "x86_64-windows-gnu"
  "aarch64-windows-gnu"
)

rm -rf "${DIST_DIR}"
mkdir -p "${STAGE_DIR}/include" "${STAGE_DIR}/lib"
cp include/zshell.h "${STAGE_DIR}/include/"
cp LICENSE README.md "${STAGE_DIR}/"

echo "=== Building libzshell ${TAG} (9 static zero-libc + 5 dynamic targets, ReleaseFast) ==="

for target in "${STATIC_UNIX_TARGETS[@]}"; do
  echo "--> [${target}] Building libzshell.a..."
  rm -rf zig-out
  zig build lib -Dlinkage=static -Doptimize=ReleaseFast -Dtarget="${target}"
  mkdir -p "${STAGE_DIR}/lib/${target}"
  cp zig-out/lib/libzshell.a "${STAGE_DIR}/lib/${target}/"
done

for target in "${DYNAMIC_LINUX_TARGETS[@]}"; do
  echo "--> [${target}] Building libzshell.so..."
  rm -rf zig-out
  zig build lib -Dlinkage=dynamic -Doptimize=ReleaseFast -Dtarget="${target}"
  mkdir -p "${STAGE_DIR}/lib/${target}"
  cp -a zig-out/lib/libzshell.so* "${STAGE_DIR}/lib/${target}/"
done

for target in "${WINDOWS_TARGETS[@]}"; do
  echo "--> [${target}] Building static zshell.lib..."
  rm -rf zig-out
  zig build lib -Dlinkage=static -Doptimize=ReleaseFast -Dtarget="${target}"
  mkdir -p "${STAGE_DIR}/lib/${target}"
  cp zig-out/lib/zshell.lib "${STAGE_DIR}/lib/${target}/"

  echo "--> [${target}] Building dynamic zshell.dll..."
  rm -rf zig-out
  zig build lib -Dlinkage=dynamic -Doptimize=ReleaseFast -Dtarget="${target}"
  mkdir -p "${STAGE_DIR}/lib/${target}-shared"
  cp zig-out/bin/zshell.dll "${STAGE_DIR}/lib/${target}-shared/"
  cp zig-out/lib/zshell.lib "${STAGE_DIR}/lib/${target}-shared/"
done

tar -czf "${DIST_DIR}/${ARCHIVE}" -C "${STAGE_DIR}" .
rm -rf "${STAGE_DIR}"

echo ""
echo "=== Generating SHA256SUMS.txt ==="
(cd "${DIST_DIR}" && sha256sum "${ARCHIVE}" > SHA256SUMS.txt)
cat "${DIST_DIR}/SHA256SUMS.txt"

SIZE=$(du -h "${DIST_DIR}/${ARCHIVE}" | cut -f1)
echo ""
echo "OK: ${DIST_DIR}/${ARCHIVE} (${SIZE})"
