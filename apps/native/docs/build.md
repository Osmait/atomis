# How to build it

All of this is done in `apps/native`.

It needs Zig 0.17.1, `glslc`, and the libraries of Wayland and Vulkan. On Ubuntu:

```sh
sudo apt-get install glslc libvulkan-dev libwayland-dev wayland-protocols libharfbuzz-dev libfreetype-dev \
  libfontconfig-dev libxkbcommon-dev xkb-data libx11-data mesa-vulkan-drivers
```

## The two dependencies

[gpuzi](https://github.com/Osmait/gpuzi) makes the window and [Blinky](https://github.com/Osmait/blinky) the text. `build.zig.zon` names
one commit of each, with its hash, and Zig downloads them the first time. To go to another commit:

```sh
zig fetch --save=blinky git+https://github.com/Osmait/blinky#COMMIT
```

Nobody changes them here. What they lack is in `gaps.md`.

## On a Mac

It needs Zig 0.17.1 and, of Homebrew, `freetype`, `harfbuzz` and `pkgconf`. The server is the one of this repository:

```sh
(cd ../server-rs && cargo build --release)
(cd ../../rust/instrumenter && cargo build --release)
(cd ../.. && zig build)
(cd ../../go/instrumenter && go build -o bin/golive-instrument .)
zig build bundle -Doptimize=safe
sh packing/mac.sh                 # ~/Applications/Atomis Native.app, with the server inside
```

It is signed only for that Mac. Command has the keys that control has on Linux, and control keeps its own too, because Vim
uses them: `src/action.zig` makes one list from the other. Programs in Zig need Zig 0.17, and its
language server the same version of ZLS.

The window has no strip for its title there: `src/top.zig` leaves the corner to the three buttons of the system, in the line of
the side bar, or in the one of the tabs when it is hidden. `zig build pictures` draws it, without the buttons, which are of the system.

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
