#!/bin/sh
# Run on the build machine after installing rust-src. Keep Cargo's source
# replacement local to the standard library, never the user's project.
set -eu
rust-analyzer --version
rustfmt --version
library="$(rustc --print sysroot)/lib/rustlib/src/rust/library"
cd "$library"
# rust-src uses unstable Cargo manifest features even on stable Rust.
export RUSTC_BOOTSTRAP=1
config=.cargo/config.toml
if [ ! -f "$config" ]; then
    mkdir -p .cargo
    cargo vendor --locked atomis-vendor > .cargo/atomis-config.tmp
    mv .cargo/atomis-config.tmp "$config"
fi

# Verify with an empty registry, as in a new sandboxed workspace.
empty="$(mktemp -d)"
trap 'rm -rf "$empty"' EXIT
CARGO_HOME="$empty" cargo metadata --locked --offline --format-version 1 >/dev/null
