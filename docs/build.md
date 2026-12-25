# How to build it

It needs Zig 0.17.1, `glslc`, and the libraries of Wayland and Vulkan. Nothing is downloaded: the three packages
that gpuzi asks for must already be in the cache of Zig.

## The two dependencies

They are copies in `deps/`, which git ignores. Each one is a commit of a repository beside this one:

| Folder | Commit | Version |
| --- | --- | --- |
| `deps/gpuzi` | `b6ca7cd` of `../gpuzi` | 0.6.0 |
| `deps/blinky` | `0ddb24e6196fd347a9a9a7e86bd624111400cbde`, `main` of `../editor-core` | 0.8.0 |

```sh
mkdir -p deps/gpuzi deps/blinky
git -C ../gpuzi archive b6ca7cd | tar -x -C deps/gpuzi
git -C ../editor-core archive 0ddb24e6196fd347a9a9a7e86bd624111400cbde | tar -x -C deps/blinky
```

Nobody changes what is in `deps/`. What they lack is in `gaps.md`.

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
