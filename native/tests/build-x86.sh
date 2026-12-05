#!/bin/sh
# Static x86_64 musl build of abl-engine (to run in the openwrt/rootfs test containers) via the rust:alpine image.
# usage: sh build-x86.sh <repo-dir> <out-dir>
docker run --rm -v "${1:?}":/src -v "${2:?}":/out -w /src/native/abl-engine -e CARGO_TARGET_DIR=/tmp/t rust:alpine sh -c '
	rustup target add x86_64-unknown-linux-musl >/dev/null 2>&1
	cargo test --release 2>&1 | grep -E "^test result|FAILED|error" 
	RUSTFLAGS="-C linker=rust-lld" cargo build --release --target x86_64-unknown-linux-musl 2>&1 | grep -E "^(error|warning)" -A6
	cp /tmp/t/x86_64-unknown-linux-musl/release/abl-engine /out/ && echo built'
