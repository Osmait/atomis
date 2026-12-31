#!/bin/sh
# Puts the server of Atomis, and what it reads, inside the app that `zig build bundle` made, and
# installs it: sh packing/mac.sh [REPOSITORY [FOLDER]], from apps/native
set -e
from=${1:-../..}
to="${2:-$HOME/Applications}/Atomis Native.app"
new="$to.new"
mkdir -p "$(dirname "$to")"
rm -rf "$new"
cp -R zig-out/atomis.app "$new"
cp "$from/apps/server-rs/target/release/atomis-server" "$new/Contents/MacOS/"
root="$new/Contents/Resources/atomis"
for one in zig-out/bin/runzig-instrument zig/runtime zig/session-template zig/test-runner rust/runtime \
    rust/session-template rust/instrumenter/target/release/rustlive-instrument go/runtime go/session-template \
    go/instrumenter/bin/golive-instrument ts/instrumenter ts/runtime ts/session-template python/instrumenter \
    python/runtime python/session-template python/test-runner cfamily/instrumenter cfamily/runtime; do
    if [ ! -e "$from/$one" ]; then echo "without $one"; continue; fi
    mkdir -p "$root/$(dirname "$one")"
    cp -R "$from/$one" "$root/$one"
done
mkdir -p "$root/ts/instrumenter/node_modules"
cp -RL "$from/node_modules/typescript-ast" "$root/ts/instrumenter/node_modules/"
# What the names of Node are. Without them the types of no program are checked.
mkdir -p "$root/node_modules/@types"
cp -RL "$from/node_modules/@types/node" "$root/node_modules/@types/"
cp -RL "$from/node_modules/undici-types" "$root/node_modules/"
codesign -s - --force "$new/Contents/MacOS/atomis-server"
for one in rust/instrumenter/target/release/rustlive-instrument go/instrumenter/bin/golive-instrument zig-out/bin/runzig-instrument; do
    if [ -e "$root/$one" ]; then codesign -s - --force "$root/$one"; fi
done
codesign -s - --force "$new"
codesign --verify --strict "$new"
# The one of before, if there is one, only goes when the new one is whole.
rm -rf "$to"
mv "$new" "$to"
echo "installed: $to"
