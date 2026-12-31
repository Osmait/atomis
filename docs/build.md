# How to build it

It needs Zig 0.17.1, `glslc`, and the libraries of Wayland and Vulkan. Nothing is downloaded: the three packages
that gpuzi asks for must already be in the cache of Zig.

## The two dependencies

They are copies in `deps/`, which git ignores. Each one is a commit of a repository beside this one:

| Folder | Commit | Version |
| --- | --- | --- |
| `deps/gpuzi` | `89f4657`, `main` of `../gpuzi` | 0.9.0 |
| `deps/blinky` | `91b9c14d` of `../editor-core` | 0.8.0 |

```sh
mkdir -p deps/gpuzi deps/blinky
git -C ../gpuzi archive 89f4657 | tar -x -C deps/gpuzi
git -C ../editor-core archive 91b9c14d | tar -x -C deps/blinky
```

Nobody changes what is in `deps/`. What they lack is in `gaps.md`.

## On a Mac

It needs Zig 0.17.1 and, of Homebrew, `freetype`, `harfbuzz` and `pkgconf`. The server is the one of Atomis:

```sh
(cd ATOMIS/apps/server-rs && cargo build --release)
(cd ATOMIS/rust/instrumenter && cargo build --release)
(cd ATOMIS/go/instrumenter && go build -o bin/golive-instrument .)
zig build bundle -Doptimize=safe
sh packing/mac.sh ATOMIS          # ~/Applications/Atomis Native.app, with the server inside
```

It is signed only for that Mac. Command has the keys that control has on Linux, and control keeps its own too, because Vim
uses them: `src/action.zig` makes one list from the other. Programs in Zig need Zig 0.16 in `~/.local/share/zig-0.16`, and
its instrumenter in `ATOMIS/zig-out/bin`.

## Commands

```sh
zig build               # zig-out/bin/atomis
zig build core          # the tests of what needs no window: seconds
zig build test          # the window, without a screen
zig build server        # the real server of Atomis, with `-Dserver=<path>` if it is in another place
zig build -Doptimize=ReleaseFast
```

The computer is shared, so a heavy command goes with a limit:

```sh
systemd-run --user --scope -q -p MemoryMax=6G nice -n 15 zig build test -j3
```
