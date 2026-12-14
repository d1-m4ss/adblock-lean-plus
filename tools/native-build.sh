#!/bin/sh
# Builds a router binary of the native engine and checks it. usage: sh tools/native-build.sh <output dir> [aarch64|mipsel]
# Output: <dir>/abl-engine-<arch>-musl, <dir>/SHA256SUMS (of every abl-engine-*-musl in <dir>), <dir>/BUILD-INFO-<arch>.txt
# (toolchain, source commit, how to rebuild).
#   aarch64 (default): rustup with the aarch64-unknown-linux-musl target and a linker for it (Debian/Ubuntu: gcc-aarch64-linux-gnu).
#   mipsel (OpenWrt mipsel_24kc: MT7621 and other ramips routers): a tier-3 Rust target without a prebuilt std, so
#     a nightly toolchain with rust-src (std is built with -Zbuild-std), and zig + cargo-zigbuild as the linker
#     (soft-float musl; pip install ziglang cargo-zigbuild). native/abl-engine/.cargo/config.toml makes it a
#     plain static executable (a static PIE crashes on this target).
set -eu
out="${1:?usage: native-build.sh <output dir> [aarch64|mipsel]}"
arch="${2:-aarch64}"
root="$(cd "$(dirname "$0")/.." && pwd)"
max_bytes=1048576
case "${arch}" in
	aarch64) tgt=aarch64-unknown-linux-musl elf=b700 ;;
	mipsel) tgt=mipsel-unknown-linux-musl elf=0800 ;;
	*) echo "unknown arch '${arch}' (aarch64|mipsel)"; exit 1 ;;
esac
name="abl-engine-${arch}-musl"
mkdir -p "${out}"
out="$(cd "${out}" && pwd)"
cd "${root}/native/abl-engine"
if [ "${arch}" = mipsel ]; then
	tc="${ABL_NIGHTLY:-nightly}"
	rustup toolchain install "${tc}" --profile minimal -c rust-src >/dev/null 2>&1 || true
	command -v cargo-zigbuild >/dev/null || { echo "ERROR: cargo-zigbuild not found (pip install ziglang cargo-zigbuild)"; exit 1; }
	RUSTUP_TOOLCHAIN="${tc}" cargo-zigbuild zigbuild --release --locked --target "${tgt}" -Zbuild-std=std,panic_abort
	rustc_v="$(rustc "+${tc}" --version)" cargo_v="$(cargo "+${tc}" --version)"
else
	rustup target add "${tgt}" >/dev/null 2>&1 || true
	# a static binary of pure Rust: the cross GCC is only the linker, the musl start files come with the Rust target
	if [ "$(uname -m)" != aarch64 ]; then
		CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER:-aarch64-linux-gnu-gcc}"
		export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER
	fi
	cargo build --release --locked --target "${tgt}"
	rustc_v="$(rustc --version)" cargo_v="$(cargo --version)"
fi
bin="target/${tgt}/release/abl-engine"
[ "${CARGO_TARGET_DIR:-}" ] && bin="${CARGO_TARGET_DIR}/${tgt}/release/abl-engine"
size="$(wc -c < "${bin}")"
echo "size: ${size} bytes (limit ${max_bytes})"
[ "${size}" -le "${max_bytes}" ] || { echo "ERROR: binary is larger than the limit"; exit 1; }
# must be a static executable for the target (e_machine at offset 18) without an interpreter
[ "$(od -An -tx1 -j18 -N2 "${bin}" | tr -d ' ')" = "${elf}" ] || { echo "ERROR: not a ${arch} ELF"; exit 1; }
! grep -aq 'ld-linux\|ld-musl\|ld\.so\.1' "${bin}" || { echo "ERROR: dynamic loader path found: the binary is not static"; exit 1; }
if [ "${arch}" = mipsel ]; then
	# ET_EXEC, not a static PIE; soft float (the MT7621 has no FPU)
	[ "$(od -An -tx1 -j16 -N2 "${bin}" | tr -d ' ')" = "0200" ] || { echo "ERROR: not a plain static executable (PIE?)"; exit 1; }
	if command -v readelf >/dev/null; then
		readelf -A "${bin}" | grep -q 'FP ABI: Soft float' || { echo "ERROR: not a soft-float binary"; exit 1; }
	fi
fi
cp "${bin}" "${out}/${name}"
( cd "${out}" && sha256sum abl-engine-*-musl > SHA256SUMS )
{
	echo "binary: ${name} (${tgt})"
	echo "source: $(git -C "${root}" rev-parse HEAD 2>/dev/null || echo unknown)"
	echo "rustc: ${rustc_v}"
	echo "cargo: ${cargo_v}"
	[ "${arch}" != mipsel ] || echo "zig: $(python3 -m ziglang version 2>/dev/null || zig version 2>/dev/null || echo unknown)"
	echo "rebuild: sh tools/native-build.sh <dir> ${arch}   (licence GPL-3.0-or-later; source is this repository at the commit above)"
} > "${out}/BUILD-INFO-${arch}.txt"
cat "${out}/SHA256SUMS"
