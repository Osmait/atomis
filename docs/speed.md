# Speed and memory

Measured on the computer of the owner (12 cores, an NVIDIA card, Hyprland) with the fast build, `-Doptimize=ReleaseFast`.
Other work was going on in the computer, so the worst numbers are not only of the app.

## The text

`zig-out/bin/atomis_bench FILE LINES` opens a file, repeats it up to some lines and uses it without a screen.

| | 2,255 lines | 51,865 lines |
| --- | --- | --- |
| Opened and drawn | 5.8 ms | 12 ms |
| A letter, the usual one | 0.21 ms | 0.32 ms |
| A letter, 99 of each 100 | | 1.2 ms |
| A letter, the worst one | | 14.5 ms |
| The wheel, the usual one | 0.16 ms | 0.16 ms |
| The wheel, 99 of each 100 | | 0.26 ms |
| A jump to another place, the usual one | 0.65 ms | 0.67 ms |
| A jump, 99 of each 100 | | 1.3 ms |

This is the time of the program to have a frame ready. What the card and the desktop take is not in it.

## Opening

From the start of the process, with the messages of Wayland:

| | Time |
| --- | --- |
| The first frame | 260 to 290 ms, and once 420 ms with the computer busy |
| The text of the session | About 350 ms |
| The first time after a build | About 1.1 s, as the driver fills its own cache |

## Memory

The app has from 206 to 220 MB: 75 of its own, 118 of files that the system shares (the driver and the fonts), and
13 shared with the desktop. The server has 19 MB more, without the language servers.

## At rest

Nothing is drawn, and the app uses no processor.
