# Decisions

Each one says what was chosen and why. The newest is at the end.

1. **It starts from the window example of Blinky.** Its files are copied to `src/` and changed there. It already has the
   text, Vim, folds, find and the features of a language server, with 61 tests that pass.
2. **The list of parity has the 207 checks that are in the source of the earlier native version.** The task speaks of
   196, and why the numbers are not the same is not known. All of the 207 are in the list.
3. **The network is written here, over the sockets of the system.** `net.zig` has the requests and `frames.zig` the
   WebSocket. Each one has a thread that leaves what it hears in one inbox and wakes the window with one channel, as
   gpuzi has four channels at most.

## Shape of the program

4. **One entity is the window, and one is the text.** `page.zig` hears everything, and the files around it (`tree`,
   `bars`, `panel`, `drawer`, `views`, `dialogs`, `settings`) are functions that draw a part of it. A click is one
   packed number, `Press`, as a handler of gpuzi carries 8 bytes.
5. **The open files are `Files`, over `Client`.** `Client` talks with the server and knows no window, so it is tested
   alone with the real server.
6. **The app starts the server and finds it by itself**, beside the program or in the folder of Atomis next to this
   one. `--server` and `--root` change that. If it does not start, the window says why and has a button to try again.
7. **What only this window knows is in a folder of its own**: `$XDG_STATE_HOME/atomis-gpuzi/window.json` has the
   layout and the last workspace. The preferences go to the server, in the keys that the web client uses.

## Different from Atomis on purpose

8. **The inside of a value floats under its line**, or over it if there is no room. Atomis makes room between two
   lines. The rows of a list of gpuzi have one height, and this way the text does not move either.
9. **The shortcuts say `Ctrl`** on Linux and `⌘` on a Mac.
10. **The rows of the tree and of the workspaces always show their buttons.** Atomis shows them under the mouse, and
    then somebody with the keyboard does not find them.
11. **The caret does not blink**, so a window that nobody touches draws nothing.
12. **What the state line says goes away after 6 seconds.**
13. **When another device changed a file that has work of here, one button keeps the work of here.** Until then nothing
    is lost: the text on the screen is the one of here. Another button takes the text of the other device, which is one
    step of undo (27), so who wants to see it first can go back.
14. **A demo and a clean workspace are asked about first**, as in Atomis. The dialogs close when the session changes.
15. **The bar of touch keys of a phone is not here.** This is a program for a computer, which has a keyboard. The
    layout for a thin window is.
16. **The minimap is not here**, as Atomis has it off. The first lines of a function stay at the top, which Blinky
    gives for nothing.

## Vim

17. `gr` alone lists the references, as in Atomis, so `grr`, `grn` and `gra` of Neovim are not here. The rename is `F2`
    and the fixes are `Alt+Enter`.
18. The leader, and `Shift+H` and `Shift+L`, are only heard when Vim waits for nothing. In Atomis `f` and then a space
    goes to the leader.
19. `gc` works over a motion too. `=` formats what is selected, as in Atomis, and over a motion it changes only the
    indentation. Formatting the file is `Ctrl+S`.
20. `:q` closes the tab and `:qa` the window.
21. The marks after `f` are only in the rows on the screen.

## The network

22. **What the server refuses while it is busy is asked again.** rust-analyzer answers with an error, or with null,
    while it still reads its libraries. The app asks again every 300 ms for some seconds, and then says so.
23. **The hints are asked again when a server ends some work**, as not every one says that they are others.
24. **A request of the HTTP panel cannot leave its server**: a path with `.` or `..` is not sent, and the headers that
    say how the message goes (`host`, `connection`, `content-length`, `transfer-encoding`) are written by the app.

24b. **The server hears of a proposal after its other edits came.** rust-analyzer gives the `use` of a name only when it is asked
    for that one, and only for the text that the list was of. It is asked when somebody selects it. If it was accepted
    before the answer, the new text is told after it, or after one second. What needs that text meanwhile, as the
    arguments or a format, waits too, and what somebody asks by hand, as the references, does not wait: then the `use`
    is lost, and the state says so.

## What was copied

25. The icons of Lucide and of the languages, and the programs of the demos, are copies of the ones of Atomis, with
    their licences beside them.
26. All the fonts that Atomis offers are given to gpuzi when it starts, and Settings says which ones are missing here.

## Found while testing

27. **The text of another device is one step of undo.** Atomis forgets all the undo of that file. Here somebody may take
    it back, and what was written before it is still there.
28. **A language server that ends by itself is not started again until another file is shown**, or the session is another
    one. This is the rule of Atomis, and without it one that cannot start would be started for ever.
29. **Columns are the ones of the server of now.** The table of the earlier native version is older than the server,
    which gives the columns of the compilers in UTF-16 since then. `language.zig` has the new table, and
    `window_server_test.zig` checks it with Python, C and Rust.
30. **A traceback that has no place is read**, as the earlier native version did, and a press on it goes to its line.
31. **A question has the keyboard until it is answered.** Enter says yes and Escape says no, as in Atomis.
32. **Nothing is proposed without a language server.** Monaco gave the words of the file, and the editor that Atomis has
    now does not.
33. **The colours are only the ones of the lexers.** Atomis asks the language servers for more of them, and does not
    paint them, so the look would not be the same.

## After somebody used it

What Atomis does not have, and somebody missed here.

34. **The panel gives what it has.** Its texts are selected with the mouse, one at a time, and its menu copies all of the
    output or all of the problems. A press that does not move still goes to the line. The output keeps its last 500
    entries, as in Atomis, and then a row says how many there were.
35. **`Ctrl+N` makes a file, `Ctrl+O` has the workspaces, and `Ctrl` with plus, minus and 0 is for the size of the
    letters**, with `⌘` on a Mac. On Linux the first two are of Vim while the text has its keys. A sign that needs shift
    comes from gpuzi without it, so `Ctrl+Shift+[` is `ctrl+{` for the keyboard of the United States, and both are in
    the list.
36. **A Mac has the menus Atomis, File, View and Window**, with what the window always answers. There is no Edit menu:
    AppKit takes the keys of an item also while it is gray, and `⌘C` or `⌘V` would not get to a box. Linux shows no
    menus, and everything in them has another place.
37. **A folder of the tree gets another name or goes away with all that is in it.** The server knows only files, so each
    one goes by itself. The folder where the run starts stays, two folders do not become one, and other capitals are
    not another name. One without files goes away without a question.
38. **Files of the computer come in when they fall on the tree**: in the folder that is under them, or beside the entry.
    They are read in a thread. Only texts up to 1 MiB come in, and never over a file that is there. What stays out is
    said. `Show in Finder`, or `Show in folder` on Linux, is for the files of a workspace: the ones of a scratch session
    go away with it.
39. **`Ctrl+Shift+F`, or `%` in the box of the files, searches a text in all the files** of the session, which are in
    memory. It is found as it is written, but the capitals of a to z are the same as their small letters. Each line is
    one row, only the first 200 are listed, and the box says how many there are. In 8 MiB, which is the most that a
    project may have, a letter takes 14 ms at worst.
