# Atomis Native

The same Atomis without a browser: a window in Zig that uses the server of `apps/server-rs`, so the languages, the workspaces and
the settings are the ones of the web version. The window is made with [gpuzi](https://github.com/Osmait/gpuzi), and the text with
[Blinky](https://github.com/Osmait/blinky), an editor core in C with Vim, language servers and many cursors.

| Page | What it has |
| --- | --- |
| [docs/build.md](docs/build.md) | How to build it, test it and install it on a Mac |
| [docs/decisions.md](docs/decisions.md) | What was decided, and what is not as in the web version |
| [docs/parity.md](docs/parity.md) | Each thing of the web version, and where it is here |
| [docs/speed.md](docs/speed.md) | What it costs, measured |
| [docs/gaps.md](docs/gaps.md) | What gpuzi and Blinky lack |

It works on Linux with Wayland and on macOS.
