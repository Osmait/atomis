# Decisions

Each one says what was chosen and why. The newest is at the end.

1. **It starts from the window example of Blinky.** Its files are copied to `src/` and changed there. It already has the
   text, Vim, folds, find and the features of a language server, with 61 tests that pass.
2. **The list of parity has the 207 checks that are in the source of the earlier native version.** The task speaks of
   196, and why the numbers are not the same is not known. All of the 207 are in the list.
3. **The network is written here, over the sockets of the system.** `net.zig` has the requests and `frames.zig` the
   WebSocket. Each one has a thread that leaves what it hears in one inbox and wakes the window with one channel, as
   gpuzi has four channels at most.
