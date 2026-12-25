# Speed and memory

Measured on the computer of the owner (12 cores, an NVIDIA card, Hyprland) with the fast build, `-Doptimize=ReleaseFast`.
Other work was going on in the computer, so the worst numbers are not only of the app.

## The text

`zig-out/bin/atomis_bench FILE LINES` opens a file, repeats it up to some lines and uses it without a screen.

| | With other work in the computer | Later, with less |
| --- | --- | --- |
| Opened and drawn | 12 ms | 7.6 ms |
| A letter, the usual one | 0.32 ms | 0.15 ms |
| A letter, 99 of each 100 | 1.2 ms | 0.66 ms |
| A letter, the worst one | 14.5 ms | 7.5 ms |
| The wheel, the usual one | 0.16 ms | 0.08 ms |
| The wheel, 99 of each 100 | 0.26 ms | 0.11 ms |
| A jump to another place, the usual one | 0.67 ms | 0.33 ms |
| A jump, 99 of each 100 | 1.3 ms | 0.67 ms |

These are of a file of more than 50,000 lines. With 2,255 lines, and the computer busy, it opens in 5.8 ms, and a letter
is 0.21 ms, the wheel 0.16 ms and a jump 0.65 ms.

This is the time of the program to have a frame ready. What the card and the desktop take is not in it.

## Opening

From the start of the process, with the messages of Wayland:

| | Time |
| --- | --- |
| The first frame | 260 to 290 ms, and once 420 ms with the computer busy |
| The text of the session | About 350 ms |
| The first time after a build | About 1.1 s, as the driver fills its own cache |

## Memory

Just opened, the app has 103 MB as the system shares them out (PSS), and 53 that no other program has. With eight files
open it has 122 and 74, so each file takes from 1 to 3 MB. It was 285 and 237 before the allocator of `model.zig` asked
Linux for small pages: the system gave 2 MB for each byte that Blinky wrote, and each file took some 17 MB. A test says how
much a small file may take. A long session with a language server was not measured again. The server has from 19 to 23 MB more, without the language servers.

## At rest

Nothing is drawn, and the app uses no processor.
