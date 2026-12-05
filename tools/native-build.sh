#!/bin/sh
# Builds the router binary of the native engine and checks it. usage: sh tools/native-build.sh <output dir>
# Output: <dir>/abl-engine-aarch64-musl, <dir>/SHA256SUMS, <dir>/BUILD-INFO.txt (toolchain, source commit, how to rebuild).
# Needs: rustup with the aarch64-unknown-linux-musl target and a linker for it (Debian/Ubuntu: gcc-aarch64-linux-gnu).
set -eu
out="${1:?usage: native-build.sh <output dir>}"
root="$(cd "$(dirname "$0")/.." && pwd)"
tgt=aarch64-unknown-linux-musl
max_bytes=1048576
mkdir -p "${out}"
out="$(cd "${out}" && pwd)"
cd "${root}/native/abl-engine"
rustup target add "${tgt}" >/dev/null 2>&1 || true
# a static binary of pure Rust: the cross GCC is only the linker, the musl start files come with the Rust target
if [ "$(uname -m)" != aarch64 ]; then
	CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER:-aarch64-linux-gnu-gcc}"
	export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER
fi
cargo build --release --locked --target "${tgt}"
bin="target/${tgt}/release/abl-engine"
[ "${CARGO_TARGET_DIR:-}" ] && bin="${CARGO_TARGET_DIR}/${tgt}/release/abl-engine"
size="$(wc -c < "${bin}")"
echo "size: ${size} bytes (limit ${max_bytes})"
[ "${size}" -le "${max_bytes}" ] || { echo "ERROR: binary is larger than the limit"; exit 1; }
# must be a static aarch64 executable (e_machine 0xb7 at offset 18) without an interpreter
[ "$(od -An -tx1 -j18 -N2 "${bin}" | tr -d ' ')" = "b700" ] || { echo "ERROR: not an aarch64 ELF"; exit 1; }
! grep -aq 'ld-linux\|ld-musl' "${bin}" || { echo "ERROR: dynamic loader path found: the binary is not static"; exit 1; }
cp "${bin}" "${out}/abl-engine-aarch64-musl"
( cd "${out}" && sha256sum abl-engine-aarch64-musl > SHA256SUMS )
{
	echo "source: $(git -C "${root}" rev-parse HEAD 2>/dev/null || echo unknown)"
	echo "rustc: $(rustc --version)"
	echo "cargo: $(cargo --version)"
	echo "rebuild: sh tools/native-build.sh <dir>   (licence GPL-3.0-or-later; source is this repository at the commit above)"
} > "${out}/BUILD-INFO.txt"
cat "${out}/SHA256SUMS"
