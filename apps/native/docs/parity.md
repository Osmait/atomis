# What Atomis does, and what this version does

Four states:

- **done**: seen working, and the last column says where.
- **missing**: not written yet, or written and not seen working.
- **different**: done in another way on purpose, or not needed here. The last column says why.
- **not yet**: it cannot be done now, and the last column says why.

A name such as `editor_test` is a file of `src/`. "Pictures" are the ones of the window on a hidden desktop.

| State | How many |
| --- | --- |
| done | 284 |
| different | 20 |
| not yet | 2 |
| missing | 0 |

## What the editor needs

The 61 rows of the study of requirements.

| | What | State | How it is known, or why not |
| --- | --- | --- | --- |
| R1 | One model per file, tab switch keeps each file's caret and scroll | done | `around_test`: each tab keeps its cursor. The scroll is of the list of each file |
| R2 | Typing, delete, newline, undo/redo with grouping | done | `editor_test`: what is typed |
| R3 | Programmatic edits as one undo step: surround, paste, LSP formatting and code-action edits | done | `window_test` (pairs), `window_server_test` (a fix, a rename and a format are each one step of undo) |
| R4 | Replace text from a peer, not undoable | different | `around_test`: another device. The text comes, and one undo takes it back. Atomis forgets all the undo of the file, and Blinky has no edit without undo |
| R5 | Read-only during a workspace switch | done | `window_test`: nothing is written while another workspace is on its way |
| R6 | Word motions and word deletion (Ctrl+←/→, Ctrl+Backspace), double-click word (Monaco defaults; vim `w` `b` `e`) | done | `editor_test`: the mouse, and what is typed |
| R7 | Auto-closing pairs and auto-surround | done | `editor_test`: what is typed, and the next one that is the same |
| R8 | Auto-indent on Enter, Python indent after `:` | done | `editor_test`: what is typed, the next one that is the same, and with the keys of Vim |
| R9 | Toggle line comment | done | `editor_test`: what is typed, and the next one that is the same |
| R10 | Indent/outdent selection, Tab key (mobile Tab: `MobileEditorControls.tsx:122`) | done | `editor_test`: Tab and Shift+Tab over a selection, also of 50,000 lines |
| R11 | Multi-cursor (Alt+click, Ctrl+Alt+↑/↓) | done | `editor_test`: the mouse (Alt), and the clipboard (Ctrl+Alt+Up) |
| R12 | Ctrl+D (add next occurrence), selection-occurrence highlight | done | `editor_test`: Ctrl+D, and the marks of a selection |
| R13 | Move/copy line (Alt+↑/↓, Shift+Alt+↓), delete line (Monaco defaults) | done | `editor_test`: what is typed, a line that moves, is copied and is deleted |
| R14 | System clipboard, copy line when nothing is selected | done | `editor_test`: the clipboard |
| R15 | IME, compose, dead keys | done | `editor_test`: an input method. It was not tried with a real one of the desktop |
| R16 | Touch accessory keys and focus rules | different | A program for a computer: it has a keyboard. Decision 15 |
| R17 | Monospace font choice, size, `lineHeight = size + 11`, ligatures | done | Pictures; `fonts.zig` for the ones that are missing |
| R18 | Highlighting for Zig, Rust, Go, TS/JS, Python, C, C++ (+ JSON) | done | `editor_test` has the colours of Python; Rust and Zig were seen in the window. The other lexers are the ones of Blinky, and were not looked at here |
| R19 | Themes: 14 palettes, token colors with bold/italic, live preview, zen variant | done | `around_test`: a theme. `look.zig` compares the tints with the ones of Atomis |
| R20 | Line numbers, colored numbers for tests | done | `around_test`: a run beside its lines |
| R21 | Glyph margin: manual-probe dots (hover-revealed, clickable) and line-decoration glyphs | done | `around_test`: a dot beside the numbers |
| R22 | No current-line highlight, no minimap, no scrolling past the end, top padding | done | Pictures |
| R23 | No soft wrap (Monaco default) | done | Pictures; a long line moves sideways |
| R24 | Reveal line / center / if outside viewport | done | `editor_test` (Ctrl+End), `around_test` (a jump) |
| R25 | Overview-ruler marks for diagnostics | done | `editor_test`: the marks beside the scroll bar |
| R26 | Bracket matching highlight (Monaco default from `brackets`) | done | `editor_test`: the brackets, and the guides |
| R27 | Indent guides (themed, `theme.ts:49-50`; Monaco default) | done | `editor_test`: the brackets, and the guides |
| R28 | Bracket-pair colorization, whitespace rendering, occurrence highlight | done | `editor_test`: colours of pairs, the blanks of a selection, the others that are the same. Not the other places of the word under the cursor, which Atomis does not show either |
| R29 | Semantic tokens | different | Not painted, as in Atomis: it asks for them, but Monaco has them off (`semanticHighlighting`) and its editor of now leaves them out. The study says to drop them then. Decision 33 |
| R30 | Inline probe values after the line, italic, stale strike-through, selectable, clickable | done | `around_test`: a run beside its lines |
| R31 | Inline logs | done | `around_test`: a run beside its lines |
| R32 | Error lens: message after the line, line tint, glyph, ruler mark | done | `around_test`: a run beside its lines |
| R33 | Test lens: label after the line, failed tint, colored line number | done | `around_test`: a run beside its lines |
| R34 | Diagnostic squiggles from LSP and from runtime owners | done | `around_test` and `window_server_test`: the wave is under the letter, for Python, C and Rust |
| R35 | Hover on any decoration (markdown: value history, diagnostics, test failure) | done | `around_test`: the pointer over a value tells its history |
| R36 | Log-source line highlight on terminal hover/click, loop line | done | `around_test`: a press on what a run said leaves its line marked |
| R37 | Overlays follow edits instead of sitting on stale line numbers | done | `around_test`: the values go down with their line |
| R38 | Peek panel: a view zone under the line holding a rich, resizable panel | different | `window_test`: a value opens to its bits. It floats over the lines. Decision 8 |
| R39 | Contextual copy menu over overlays | done | `window_test`: the right button |
| R40 | Quick-scope `f`/`t` match highlight | done | `window_test`: the other keys of Atomis for Vim |
| R41 | JSON-RPC over the `/ws/lsp` socket, one client per language, capabilities, timeouts, dead-client handling | done | `window_server_test` with clangd and rust-analyzer; `blinky_lsp` has its own tests |
| R42 | Document sync: open/change/close, monotonic versions, queue before initialize | done | `window_server_test` with clangd and rust-analyzer; `blinky_lsp` has its own tests |
| R43 | Position encodings: zls, rust-analyzer, clangd take UTF-8; gopls, pyright, typescript-language-server need UTF-16 | done | `arguments.zig` and `blinky_lsp`. Only clangd and rust-analyzer were here to try |
| R44 | Diagnostics → squiggles, error lens, problems | done | `window_server_test`: clangd, both tests |
| R45 | Completion: trigger characters, kinds, detail/docs, sort/filter text, `textEdit` ranges | done | `window_server_test`: clangd, both tests |
| R46 | Snippet completions (advertised, `LspClient.ts:149, 296-302`) | done | `window_server_test`: clangd, both tests |
| R47 | Hover | done | `window_server_test`: clangd, both tests |
| R48 | Go to definition, cross-file | done | `window_server_test`: clangd, both tests |
| R49 | References | done | `window_server_test`: clangd, both tests |
| R50 | Document formatting (⌘S, `formatAndNormal`, `LspClient.ts:371-385`) | done | `window_server_test`: clangd, both tests |
| R51 | Code actions / quick fix | done | `window_server_test`: clangd, both tests |
| R52 | Inlay hints mid-line | done | `window_server_test`: clangd, both tests |
| R53 | Server requests and notifications: configuration, applyEdit refusal, showMessage, `atomis/lspRestarted` | different | The settings are answered with null, as in Atomis. An edit that a server asks for is made, and not refused. What it wants to be read is said in the state line, without a dialog |
| R54 | Word-based suggestions without a language server (Monaco default) | different | Nothing is proposed without a server. The editor that Atomis has now does not do it either. Decision 32 |
| R55 | Find/replace (Monaco's Ctrl+F/H), vim `/` `?` `n` `N` `*` | done | `editor_test`: find, replace, and Vim searching |
| R56 | Folding: vim `za zc zo zR zM`, gutter chevrons | done | `editor_test`: find, replace, and folds; Vim, all the folds |
| R57 | Jump to path:line:column from output, problems, tests | done | `around_test`: a press on what a run said, and a traceback |
| R58 | Minimap, sticky scroll, code lens | different | No minimap and no lenses, as in Atomis. The lines at the top stay. Decision 16 |
| R59 | Modal engine: normal/insert/visual/line/block, operators × motions × text objects, counts, registers, `.` repeat, marks, `/` search, `:` command line, mode and command-line state for the status bar | done | `editor_test`: the five tests of Vim |
| R60 | App extensions: `gd gr K gcc gc = z* ZZ`, `gs*` surround with a one-key prompt, `:w :e :bd :only`, unmapping `C-a/c/v/x` | done | `window_test`: pairs, and the other keys; `editor_test`: the commands of files |
| R61 | Leader-key zones gated on vim NORMAL mode, Shift+H/L tabs | done | `window_test`: the leader, and H and L |

## What the window needs

From the source of the web client.

| | What | State | How it is known, or why not |
| --- | --- | --- | --- |
| W1 | Start `atomis-server` on a spare port, wait for `ATOMIS_LISTENING`, end it on close | done | `server_test` and `sidecar.zig` |
| W2 | Create a session, keep it over a lost socket, and make it again when it expired | done | `server_test`: the connection is lost |
| W3 | Queue edits while the socket is away, and send them again in order | done | `server_test`: the connection is lost |
| W4 | Auto Run after an edit, with its wait, and Run by hand (button, Ctrl+Enter) | done | `window_server_test`: a file runs by itself, with `:w`, with `ZZ`, and with the button |
| W5 | Cancel a run | done | `server_test`: a run that is stopped |
| W6 | Output of the program: stdout, stderr, times, colours taken out, 500 entries at most | done | `output.zig`. A row says how many there were, which Atomis does not. Decision 34 |
| W7 | Folds in the output: loops and panic traces | done | `output.zig` |
| W8 | Output row to its line in the source, with the pointer and with a click | done | `around_test`: a press on what a run said |
| W9 | Problems panel, without repeated ones, each row goes to its place | done | `around_test`, and `run.zig` for the repeated ones |
| W10 | Runtime panel: state, exit code, signal, times, probes, tests, toolchain, LSP | done | `around_test`: the panels of the run and of the packages |
| W11 | Tests drawer: score, bars, rows, failure, go to the line, history of the last 4 runs | done | `window_server_test`: the drawer has its tests |
| W12 | Dependencies panel: list, add, remove, output of the installer, manifest | not yet | The list, the names and the buttons are tested in `around_test`. Installing one needs the network, which this work could not use |
| W13 | Input panel: the text of stdin, its size, clear, and the mode "typed in the terminal" | done | `window_server_test`: somebody types for the program |
| W14 | Line of stdin for a run that waits, with end of file | done | `window_server_test`: somebody types for the program |
| W15 | HTTP panel: run as a server, endpoints found in the code, request, answer, history | done | `window_server_test`: a program that serves |
| W16 | Tree of files: folders, icons, badge of failed tests, active file, collapse | done | `around_test`: the badge of a failed test; `paths.zig` |
| W17 | Tree: new file, new folder, rename, delete, menus, the entry file stays | done | `around_test`: the tree makes, renames and deletes. A folder too, which Atomis does not have |
| W18 | Tabs: open, close, close the others, stale dot, hidden for one file | done | `window_test`: a file of the tree opens in a tab |
| W19 | Workspaces that stay: list, open, create, rename, delete, scratch session | done | `window_server_test`: a workspace is made, gets another name, and goes away |
| W20 | Other devices: their edits, number of devices, conflicts | done | `around_test`: another device |
| W21 | Load the demo, clear the workspace, ask first | done | `around_test`: to clear a workspace |
| W22 | Gallery of demos, off for a language that cannot run | done | `window_server_test` opens a demo from there. Pictures |
| W23 | Palette of files and commands, create a file by name, open and run | done | `quick.zig` and `editor_test` (`:e`) |
| W24 | Settings: Run, Editor, Appearance, Keyboard | done | Pictures of its four parts; `around_test` changes some |
| W25 | 14 themes, preview with the pointer, tints made from each palette | done | `around_test`: a theme; `look.zig` |
| W26 | Fonts and sizes of the code | done | `around_test`: another size of the letters; `fonts.zig` for the fonts, and pictures |
| W27 | Leader key that can be changed | done | `window_test`: a leader may be another key |
| W28 | Preferences on the server, in its keys, shared with the web client | done | `preferences.zig` and `server_test`: the choices are there the next time |
| W29 | Layout kept: dock right or bottom, tree, panel, zen | done | `around_test`: the layout |
| W30 | Zen mode with its small state | done | `around_test`: the layout |
| W31 | Status bar: mode, command line, workspace, run state, path, times, cursor | done | `window_test` and `editor_test` |
| W32 | Formats of the values: dec, hex, bin, oct, chr (Ctrl+1 to 5) | done | `values.zig`, and `around_test` with Ctrl+2 |
| W33 | Copy menu over values, errors and logs | done | `window_test`: the right button |
| W34 | Shortcuts of the window: Ctrl+K, comma, period, B, J, S, T. Also N, O, plus, minus and 0, which Atomis does not have | done | `around_test`, `window_test` and `window_server_test` |
| W35 | Zones by keyboard: tree and terminal, `<leader>e t h l o` | done | `window_test`: the leader |
| W36 | Layout of a phone, touch keys | different | A thin window has the layout of a phone (pictures). The touch keys are not here. Decision 15 |
| W37 | Session in several languages: run the language of the active file | done | `window_server_test`: a session with two languages |
| W38 | Notices when the sandbox or a toolchain is missing | done | Seen with Zig, whose toolchain is not the one that the server wants |

## The checks of the earlier native version

The source of its self-test has 207 of them. The {} are filled in when it runs.

| | What | State | How it is known, or why not |
| --- | --- | --- | --- |
| C1 | first frame drawn | done | `window_test`: a session is seen |
| C2 | monospace metrics from Pango | different | gpuzi measures the letters, not Pango. `editor_test` clicks and lands on the right letter |
| C3 | every line is a row | done | `editor_test`: 50,000 lines |
| C4 | syntax highlights published for the current version | done | `editor_test`: a file has the colours of its language |
| C5 | `def` is a keyword | done | `editor_test`: a file has the colours of its language |
| C6 | the string literal is a string | done | `editor_test`: a file has the colours of its language |
| C7 | keyword color painted | done | `editor_test`: a file has the colours of its language |
| C8 | string color painted | done | `editor_test`: a file has the colours of its language |
| C9 | background painted | done | `editor_test`: a file has the colours of its language |
| C10 | screenshot {path} | done | `window_server_test`: pictures, without a screen |
| C11 | offscreen render | done | `window_server_test`: pictures, without a screen |
| C12 | click places the caret (line 2, col 5) | done | `editor_test`: the mouse |
| C13 | double click selects a word | done | `editor_test`: the mouse |
| C14 | triple click selects a line | done | `editor_test`: the mouse |
| C15 | drag extends the selection | done | `editor_test`: the mouse |
| C16 | shift-click extends | done | `editor_test`: the mouse |
| C17 | ctrl-click adds a cursor | different | With Alt, as in Atomis. Ctrl goes to the definition |
| C18 | Escape keeps one cursor | done | `editor_test`: the mouse |
| C19 | typing redraws one row (rows {}, drawn {}, reused {}) | different | gpuzi describes the window again and Blinky keeps the rows that did not change. What a letter costs is measured in `docs/speed.md` |
| C20 | the edit is in the document | done | `editor_test`: what is typed |
| C21 | highlights follow the edit | done | `editor_test`: what is typed |
| C22 | auto-close inserts the pair | done | `editor_test`: what is typed |
| C23 | typing over the closing bracket | done | `editor_test`: what is typed |
| C24 | Enter indents after ':' | done | `editor_test`: what is typed, also with the keys of Vim |
| C25 | Backspace | done | `editor_test`: what is typed |
| C26 | Ctrl+Backspace deletes a word | done | `editor_test`: what is typed |
| C27 | Ctrl+Z undoes | done | `editor_test`: what is typed |
| C28 | Ctrl+Shift+Z redoes | done | `editor_test`: what is typed |
| C29 | Ctrl+A selects all | done | `editor_test`: what is typed |
| C30 | paste normalizes line breaks | done | `editor_test`: the clipboard |
| C31 | Ctrl+/ comments the lines | done | `editor_test`: what is typed, and going down |
| C32 | Ctrl+Right moves by words | done | `editor_test`: what is typed, and going down |
| C33 | Down keeps the column | done | `editor_test`: what is typed, and going down |
| C34 | Alt+Up moves the line | done | `editor_test`: what is typed, and going down |
| C35 | preedit is drawn at the caret | done | `editor_test`: an input method |
| C36 | commit inserts the composed text | done | `editor_test`: an input method |
| C37 | PageDown scrolls | done | `editor_test`: a page goes down |
| C38 | the scrollbar mirrors the view | done | The bar is the one of gpuzi. Seen in the window: it was dragged, and the text went with it |
| C39 | moving the scrollbar scrolls the view | done | The bar is the one of gpuzi. Seen in the window: it was dragged, and the text went with it |
| C40 | a one-row scroll reuses rows (drawn {}, reused {}) | different | As C19: measured, and nothing is on another thread because a frame has a limit of work |
| C41 | highlight jobs ran on the worker | different | As C19: measured, and nothing is on another thread because a frame has a limit of work |
| C42 | server spawned and a session opened | done | `server_test`: a session |
| C43 | runtime socket connected | done | `server_test`: a session |
| C44 | the entry file is main.py | done | `window_test`: a session is seen, and a file of the tree |
| C45 | the entry file is open in a tab | done | `window_test`: a session is seen, and a file of the tree |
| C46 | vim mode is on by default: the tab opens in NORMAL | done | `window_test`: a session is seen, and a file of the tree |
| C47 | the tree lists the demo files | done | `window_test`: a session is seen, and a file of the tree |
| C48 | a tree click opens a tab | done | `window_test`: a session is seen, and a file of the tree |
| C49 | main.py has an editor | done | `window_test`: a session is seen, and a file of the tree |
| C50 | the tab shows the server's source | done | `window_test`: a session is seen, and a file of the tree |
| C51 | the tab is highlighted | done | `window_test`: a session is seen, and a file of the tree |
| C52 | the tab's editor draws | done | `window_test`: a session is seen, and a file of the tree |
| C53 | typed with auto-closed pairs | done | `editor_test`: what is typed |
| C54 | the tab is marked unsaved | done | `server_test`: files, and `session.zig` |
| C55 | pushed and acknowledged (document.update → document.saved) | done | `server_test`: files, and `session.zig` |
| C56 | the server wrote the file | done | `server_test`: files, and `session.zig` |
| C57 | run shows the program's output | done | `window_server_test`: a file runs |
| C58 | the run header shows the exit code | done | `window_server_test`: a file runs |
| C59 | the run button is back to Run | done | `window_server_test`: a file runs |
| C60 | a new file opens in a tab | done | `around_test`: the tree; `server_test`: files |
| C61 | file.create acknowledged | done | `around_test`: the tree; `server_test`: files |
| C62 | the tree shows it under its folder | done | `around_test`: the tree; `server_test`: files |
| C63 | screenshot {path} | done | Pictures |
| C64 | the server exits with the app | done | `sidecar.zig`, and seen when the window closes |
| C65 | inline value drawn at the end of its line (42 : int) | done | `around_test`: a run beside its lines |
| C66 | inline logs drawn (⇢ total: 42, ⇢ tick 1 ×2) | done | `around_test`: a run beside its lines |
| C67 | hovering a value sets its HOVER flag, leaving clears it | done | `around_test`: a run beside its lines |
| C68 | annotations start after row.end_x | done | `around_test`: a run beside its lines |
| C69 | inline values painted in the overlay color | done | `around_test`: a run beside its lines |
| C70 | screenshot {path} | done | Pictures |
| C71 | offscreen render (overlays) | done | Pictures |
| C72 | hovering a value shows its name, type and history | done | `around_test`: a run beside its lines |
| C73 | clicking an inline value asks for its peek | done | `window_test`: a value opens to its bits |
| C74 | the peek shows every base (hex 0x0000002A) | done | `window_test`: a value opens to its bits |
| C75 | the peek has a 32-bit grid | done | `window_test`: a value opens to its bits |
| C76 | a bit click tries a local what-if (43, 0x0000002B) | done | `window_test`: a value opens to its bits |
| C77 | the peek popover is shown | done | `window_test`: a value opens to its bits |
| C78 | hex format re-renders the value (0x0000002A : int) | done | `around_test`, with Ctrl+2. An `int` of Python has no size, so its number has no zeros before it |
| C79 | an enabled manual probe has its gutter glyph | done | `around_test`: a dot beside the numbers |
| C80 | the glyph is painted in the probe color | done | `around_test`: a dot beside the numbers |
| C81 | a glyph click toggles the line's probe | done | `around_test`: a dot beside the numbers |
| C82 | after typing above it, the value moved down a line with its text | done | `around_test`: a run beside its lines |
| C83 | and is drawn stale (struck through) | done | `around_test`: a run beside its lines |
| C84 | the caret is reported after typing (Ln 2, Col 1) | done | `window_test`: a session is seen |
| C85 | caret columns count characters (after \"é😀: Col 8) | different | The bar counts in UTF-16, as the web client does. `window_server_test`: an error of Python |
| C86 | a jump to a run position maps through the edit | done | `around_test`: a run is followed through an edit |
| C87 | test lens: ✓ on the passing test's line | done | `around_test`: a run beside its lines |
| C88 | test lens: ✗ with the failure on the failing test's line | done | `around_test`: a run beside its lines |
| C89 | test line numbers colored, the failing line tinted | done | `around_test`: a run beside its lines |
| C90 | the failing test's red is painted | done | `around_test`: a run beside its lines |
| C91 | error lens after the line (× ...) | done | `around_test`: a run beside its lines |
| C92 | the squiggle covers \"$\" (a code point column after é😀) | done | `around_test`: a run beside its lines |
| C93 | squiggle, tint and lens bar drawn | done | `around_test`: a run beside its lines |
| C94 | the error is painted red | done | `around_test`: a run beside its lines |
| C95 | screenshot {path} | done | Pictures |
| C96 | a real run's inline value is drawn (43 : int) | done | `window_server_test`: a file runs, and the pictures of a value |
| C97 | a real run's inline log is drawn (⇢ self-test 42) | done | `window_server_test`: a file runs, and the pictures of a value |
| C98 | clicking it opens the peek popover (hex 0x0000002B) | done | `window_server_test`: a file runs, and the pictures of a value |
| C99 | the status bar shows the clicked caret (Ln 2, Col 7) | done | `editor_test` and `window_test` |
| C100 | the run strip is painted with the theme, not white | done | Pictures |
| C101 | the run strip renders | done | Pictures |
| C102 | an output line jumps to its print (line 10) and highlights it | done | `around_test`: a press on what a run said |
| C103 | the tests panel lists the run's tests | done | `window_server_test`: the drawer has its tests |
| C104 | a test row opens its file at the test | done | `window_server_test`: the drawer has its tests |
| C105 | the tests panel shows | done | `window_server_test`: the drawer has its tests |
| C106 | a glyph click turns the manual probe on and runs | done | `window_server_test`: a value that is chosen by hand |
| C107 | the demo has probes | done | `window_server_test` |
| C108 | Ctrl+2 shows values in hex (0x0000002B : int) | done | `around_test` |
| C109 | the value format is stored in the server's preferences | done | `server_test`: the choices are there the next time |
| C110 | a value format set elsewhere arrives (preferences.changed) | done | `around_test`: a choice of another device is seen |
| C111 | a theme change repaints the editor and is stored | done | `around_test`: a theme, a light one |
| C112 | the light theme is painted | done | `around_test`: a theme, a light one |
| C113 | a syntax error lists in Problems | done | `window_server_test`: an error of Python. In its bar it is 2:11, as C85 says |
| C114 | a problem jumps to its column (code points after é😀: \"$\" at Col 10) | done | `window_server_test`: an error of Python. In its bar it is 2:11, as C85 says |
| C115 | its squiggle is under \"$\" | done | `window_server_test`: an error of Python. In its bar it is 2:11, as C85 says |
| C116 | a traceback's File \"…main.py\", line 2 jumps there | done | `around_test`: a traceback |
| C117 | the runtime error has an error lens on line 2 | done | `server_test` has the line of the error, and `around_test` how it is seen |
| C118 | main.zig opens | done | `editor_test` and `window_test` open it |
| C119 | zls connected over /ws/lsp and main.zig opened on it | done | `window_server_test`, the group `window_zig`: its problems, and what a name is |
| C120 | hover shows the function's signature | done | With clangd and rust-analyzer: `window_server_test` |
| C121 | resting the pointer on a name shows its hover popover | done | The pointer over a name asks what `K` asks. Seen in the window, with rust-analyzer |
| C122 | F12 goes to the definition (line 3) | done | `window_server_test`: F12 and ctrl with a press |
| C123 | Ctrl+click goes to the definition (one cursor) | done | `window_server_test`: F12 and ctrl with a press |
| C124 | zls's diagnostic is in the document's MARK layer | done | `window_server_test`, with clangd |
| C125 | an error lens shows it | done | `window_server_test`, with clangd |
| C126 | Problems lists it | done | `window_server_test`, with clangd |
| C127 | a click on it jumps to the name | done | `window_server_test`, with clangd |
| C128 | typing \".\" opens the completion popup (debug among the items) | done | `window_server_test`, with clangd and rust-analyzer |
| C129 | typing filters the popup (debug first) | done | `window_server_test`, with clangd and rust-analyzer |
| C130 | Enter accepts it | done | `window_server_test`, with clangd and rust-analyzer |
| C131 | signature help after \"add(\" | done | `window_server_test`: the arguments of a call, and a proposal with stops |
| C132 | Escape closes it | done | `window_server_test`: the arguments of a call, and a proposal with stops |
| C133 | a snippet selects its first stop | done | `window_server_test`: the arguments of a call, and a proposal with stops |
| C134 | Tab goes to the next stop | done | `window_server_test`: the arguments of a call, and a proposal with stops |
| C135 | the last Tab ends the snippet session | done | `window_server_test`: the arguments of a call, and a proposal with stops |
| C136 | a snippet completion starts a session on its first parameter | done | `window_server_test`: the arguments of a call, and a proposal with stops |
| C137 | Escape ends the session | done | `window_server_test`: the arguments of a call, and a proposal with stops |
| C138 | one undo removes the whole completion | done | `window_server_test`: the proposal is one step |
| C139 | Ctrl+S formats the document (zig fmt through zls) | done | `window_server_test`: Ctrl+S with clangd, and one undo |
| C140 | and the format is one undo step | done | `window_server_test`: Ctrl+S with clangd, and one undo |
| C141 | inlay hints show at the line's end | done | `window_server_test`: hints |
| C142 | Ctrl+. lists code actions | different | With Alt+Enter: `Ctrl+.` is the zen mode in Atomis |
| C143 | a code action applies ({}) | done | `window_server_test`: an error has a way out |
| C144 | showMessageRequest: the dialog answers the chosen action | different | The words are said in the state line, and the server hears that nobody chose, as in Atomis |
| C145 | applyEdit edits an open buffer and a closed file | done | `around_test`: a language server edits all the files or none. The words of the server are written in the test, as none that is here asks for it |
| C146 | turning vim on stores atomis.vim-mode.v1 = true on the server | done | `server_test`: the choices are there the next time, and this is one of them |
| C147 | main.zig opens under vim | done | `editor_test`: Vim, moving |
| C148 | NORMAL: the mode chip and a block cursor | done | `editor_test`: Vim, moving |
| C149 | i: INSERT with a bar cursor | done | `editor_test`: Vim, moving |
| C150 | <Esc>: back to NORMAL | done | `editor_test`: Vim, moving |
| C151 | motions: gg 2j w land on add's name | done | `editor_test`: Vim, moving |
| C152 | f( (a shifted character) finds the parenthesis | done | `editor_test`: Vim, moving |
| C153 | quick-scope marks the other ( targets after f( (shifted char fix) | done | `window_test`: the other keys of Atomis for Vim |
| C154 | quick-scope targets are drawn (yellow) | done | `window_test`: the other keys of Atomis for Vim |
| C155 | ; repeats the find and keeps quick-scope | done | `window_test`: the other keys of Atomis for Vim |
| C156 | another key clears quick-scope | done | `window_test`: the other keys of Atomis for Vim |
| C157 | $ goes to the line's end | done | `editor_test`: Vim, moving |
| C158 | dw deletes a word | done | `editor_test`: Vim, moving |
| C159 | u undoes it | done | `editor_test`: Vim, moving |
| C160 | ci( changes inside the parentheses | done | `editor_test`: Vim, moving |
| C161 | di\" deletes inside the quotes | done | `editor_test`: Vim, moving |
| C162 | yy P duplicates the line above | done | `editor_test`: Vim, moving |
| C163 | cw changes the function's name | done | `editor_test`: Vim, moving |
| C164 | . repeats the change at the call | done | `editor_test`: Vim, moving |
| C165 | visual block: <C-q> 2j I// comments three lines | done | `editor_test`: Vim, a block and macros |
| C166 | q a shows \"recording @a\" | done | `editor_test`: Vim, a block and macros |
| C167 | the macro replays with a count (2@a) | done | `editor_test`: Vim, a block and macros |
| C168 | the command line shows in the status bar (COMMAND) | done | `editor_test`: Vim, the line of commands and searching |
| C169 | incsearch highlights while typing /tot | done | `editor_test`: Vim, the line of commands and searching |
| C170 | pending keys show (2d) | done | `editor_test`: Vim, the line of commands and searching |
| C171 | an unknown ex command shows an error message | done | `editor_test`: Vim, the line of commands and searching |
| C172 | /total jumps and highlights both matches | done | `editor_test`: Vim, the line of commands and searching |
| C173 | search matches are drawn (BACKGROUND layer) | done | `editor_test`: Vim, the line of commands and searching |
| C174 | n goes to the next match | done | `editor_test`: Vim, the line of commands and searching |
| C175 | :noh clears the highlights | done | `editor_test`: Vim, the line of commands and searching |
| C176 | :s with JS regex and $1 $2 | different | `editor_test` has the groups. A pattern is one of Vim and not one of JavaScript |
| C177 | gsw\" surrounds the word | done | `window_test`: pairs, and comments |
| C178 | gsd\" deletes the surround | done | `window_test`: pairs, and comments |
| C179 | gcc comments the line (//) | done | `window_test`: pairs, and comments |
| C180 | gcc again uncomments it | done | `window_test`: pairs, and comments |
| C181 | za says folding is not available | different | Folds work here: `editor_test` |
| C182 | gd goes to the definition (zls) | done | `window_server_test`, with clangd in place of zls |
| C183 | vim's cursor follows the jump | done | `window_server_test`, with clangd in place of zls |
| C184 | gr lists the references (zls) | done | `window_server_test`, with clangd in place of zls |
| C185 | K shows the hover (zls) | done | `window_server_test`, with clangd in place of zls |
| C186 | visual = formats with zls | done | `window_server_test`: `=` over a selection, with clangd |
| C187 | = leaves VISUAL | done | `window_server_test`: `=` over a selection, with clangd |
| C188 | INSERT: typing std. opens completion | done | `window_server_test`, with clangd |
| C189 | Enter accepts the completion and stays in INSERT | done | `window_server_test`, with clangd |
| C190 | <Esc> leaves INSERT | done | `window_server_test`, with clangd |
| C191 | u undoes the insert with its completion | done | `window_server_test`, with clangd |
| C192 | INSERT: a snippet's stops are typed over with Tab between them | done | `window_server_test`: a proposal with stops |
| C193 | jk typed quickly leaves INSERT (vimrc inoremap) | different | There is no file of keys, as in the web client |
| C194 | j alone is typed once the 200 ms timeout passes | different | There is no file of keys, as in the web client |
| C195 | \"+yy writes the line to the clipboard | done | `editor_test`: Vim, the clipboard |
| C196 | \"+p pastes the clipboard (blocking read answered) | done | `editor_test`: Vim, the clipboard |
| C197 | <C-a> is unmapped: the editor selects all | done | `window_test`: the other keys of Atomis for Vim |
| C198 | Ctrl+S leaves INSERT (formatAndNormal) | done | `window_test`: the other keys of Atomis for Vim |
| C199 | :w saves and runs | done | `window_server_test`: a file runs |
| C200 | ZZ runs | done | `window_server_test`: a file runs |
| C201 | :e notes.zig creates and opens it | done | `editor_test`: Vim, the commands of files |
| C202 | :e without a name opens the file palette | done | `editor_test`: Vim, the commands of files |
| C203 | <leader>e focuses the tree | done | `window_test`: the leader, and H and L |
| C204 | Shift+L cycles the tabs | done | `window_test`: the leader, and H and L |
| C205 | :bd closes the tab | done | `editor_test`: Vim, the commands of files |
| C206 | :only closes the other tabs | done | `editor_test`: Vim, the commands of files |
| C207 | vim off: keys type, and the preference says false | done | `editor_test`: Vim, one that is off |
