# What Atomis does, and what this version does

Four states:

- **done**: seen working, and the last column says where.
- **missing**: not written yet, or written and not seen working.
- **different**: done in another way on purpose, or not needed here. The last column says why.
- **not yet**: it cannot be done now, and the last column says why.

A name such as `run_test` is a file of `src/` or `tests/`. "Pictures" are the ones of the window on a hidden desktop.

| State | How many |
| --- | --- |
| done | 0 |
| different | 0 |
| not yet | 0 |
| missing | 306 |

## What the editor needs

The 61 rows of the study of requirements.

| | What | State | How it is known, or why not |
| --- | --- | --- | --- |
| R1 | One model per file, tab switch keeps each file's caret and scroll | missing |  |
| R2 | Typing, delete, newline, undo/redo with grouping | missing |  |
| R3 | Programmatic edits as one undo step: surround, paste, LSP formatting and code-action edits | missing |  |
| R4 | Replace text from a peer, not undoable | missing |  |
| R5 | Read-only during a workspace switch | missing |  |
| R6 | Word motions and word deletion (Ctrl+←/→, Ctrl+Backspace), double-click word (Monaco defaults; vim `w` `b` `e`) | missing |  |
| R7 | Auto-closing pairs and auto-surround | missing |  |
| R8 | Auto-indent on Enter, Python indent after `:` | missing |  |
| R9 | Toggle line comment | missing |  |
| R10 | Indent/outdent selection, Tab key (mobile Tab: `MobileEditorControls.tsx:122`) | missing |  |
| R11 | Multi-cursor (Alt+click, Ctrl+Alt+↑/↓) | missing |  |
| R12 | Ctrl+D (add next occurrence), selection-occurrence highlight | missing |  |
| R13 | Move/copy line (Alt+↑/↓, Shift+Alt+↓), delete line (Monaco defaults) | missing |  |
| R14 | System clipboard, copy line when nothing is selected | missing |  |
| R15 | IME, compose, dead keys | missing |  |
| R16 | Touch accessory keys and focus rules | missing |  |
| R17 | Monospace font choice, size, `lineHeight = size + 11`, ligatures | missing |  |
| R18 | Highlighting for Zig, Rust, Go, TS/JS, Python, C, C++ (+ JSON) | missing |  |
| R19 | Themes: 14 palettes, token colors with bold/italic, live preview, zen variant | missing |  |
| R20 | Line numbers, colored numbers for tests | missing |  |
| R21 | Glyph margin: manual-probe dots (hover-revealed, clickable) and line-decoration glyphs | missing |  |
| R22 | No current-line highlight, no minimap, no scrolling past the end, top padding | missing |  |
| R23 | No soft wrap (Monaco default) | missing |  |
| R24 | Reveal line / center / if outside viewport | missing |  |
| R25 | Overview-ruler marks for diagnostics | missing |  |
| R26 | Bracket matching highlight (Monaco default from `brackets`) | missing |  |
| R27 | Indent guides (themed, `theme.ts:49-50`; Monaco default) | missing |  |
| R28 | Bracket-pair colorization, whitespace rendering, occurrence highlight | missing |  |
| R29 | Semantic tokens | missing |  |
| R30 | Inline probe values after the line, italic, stale strike-through, selectable, clickable | missing |  |
| R31 | Inline logs | missing |  |
| R32 | Error lens: message after the line, line tint, glyph, ruler mark | missing |  |
| R33 | Test lens: label after the line, failed tint, colored line number | missing |  |
| R34 | Diagnostic squiggles from LSP and from runtime owners | missing |  |
| R35 | Hover on any decoration (markdown: value history, diagnostics, test failure) | missing |  |
| R36 | Log-source line highlight on terminal hover/click, loop line | missing |  |
| R37 | Overlays follow edits instead of sitting on stale line numbers | missing |  |
| R38 | Peek panel: a view zone under the line holding a rich, resizable panel | missing |  |
| R39 | Contextual copy menu over overlays | missing |  |
| R40 | Quick-scope `f`/`t` match highlight | missing |  |
| R41 | JSON-RPC over the `/ws/lsp` socket, one client per language, capabilities, timeouts, dead-client handling | missing |  |
| R42 | Document sync: open/change/close, monotonic versions, queue before initialize | missing |  |
| R43 | Position encodings: zls, rust-analyzer, clangd take UTF-8; gopls, pyright, typescript-language-server need UTF-16 | missing |  |
| R44 | Diagnostics → squiggles, error lens, problems | missing |  |
| R45 | Completion: trigger characters, kinds, detail/docs, sort/filter text, `textEdit` ranges | missing |  |
| R46 | Snippet completions (advertised, `LspClient.ts:149, 296-302`) | missing |  |
| R47 | Hover | missing |  |
| R48 | Go to definition, cross-file | missing |  |
| R49 | References | missing |  |
| R50 | Document formatting (⌘S, `formatAndNormal`, `LspClient.ts:371-385`) | missing |  |
| R51 | Code actions / quick fix | missing |  |
| R52 | Inlay hints mid-line | missing |  |
| R53 | Server requests and notifications: configuration, applyEdit refusal, showMessage, `atomis/lspRestarted` | missing |  |
| R54 | Word-based suggestions without a language server (Monaco default) | missing |  |
| R55 | Find/replace (Monaco's Ctrl+F/H), vim `/` `?` `n` `N` `*` | missing |  |
| R56 | Folding: vim `za zc zo zR zM`, gutter chevrons | missing |  |
| R57 | Jump to path:line:column from output, problems, tests | missing |  |
| R58 | Minimap, sticky scroll, code lens | missing |  |
| R59 | Modal engine: normal/insert/visual/line/block, operators × motions × text objects, counts, registers, `.` repeat, marks, `/` search, `:` command line, mode and command-line state for the status bar | missing |  |
| R60 | App extensions: `gd gr K gcc gc = z* ZZ`, `gs*` surround with a one-key prompt, `:w :e :bd :only`, unmapping `C-a/c/v/x` | missing |  |
| R61 | Leader-key zones gated on vim NORMAL mode, Shift+H/L tabs | missing |  |

## What the window needs

From the source of the web client.

| | What | State | How it is known, or why not |
| --- | --- | --- | --- |
| W1 | Start `atomis-server` on a spare port, wait for `ATOMIS_LISTENING`, end it on close | missing |  |
| W2 | Create a session, keep it over a lost socket, and make it again when it expired | missing |  |
| W3 | Queue edits while the socket is away, and send them again in order | missing |  |
| W4 | Auto Run after an edit, with its wait, and Run by hand (button, Ctrl+Enter) | missing |  |
| W5 | Cancel a run | missing |  |
| W6 | Output of the program: stdout, stderr, times, colours taken out, 500 entries at most | missing |  |
| W7 | Folds in the output: loops and panic traces | missing |  |
| W8 | Output row to its line in the source, with the pointer and with a click | missing |  |
| W9 | Problems panel, without repeated ones, each row goes to its place | missing |  |
| W10 | Runtime panel: state, exit code, signal, times, probes, tests, toolchain, LSP | missing |  |
| W11 | Tests drawer: score, bars, rows, failure, go to the line, history of the last 4 runs | missing |  |
| W12 | Dependencies panel: list, add, remove, output of the installer, manifest | missing |  |
| W13 | Input panel: the text of stdin, its size, clear, and the mode "typed in the terminal" | missing |  |
| W14 | Line of stdin for a run that waits, with end of file | missing |  |
| W15 | HTTP panel: run as a server, endpoints found in the code, request, answer, history | missing |  |
| W16 | Tree of files: folders, icons, badge of failed tests, active file, collapse | missing |  |
| W17 | Tree: new file, new folder, rename, delete, menus, the entry file stays | missing |  |
| W18 | Tabs: open, close, close the others, stale dot, hidden for one file | missing |  |
| W19 | Workspaces that stay: list, open, create, rename, delete, scratch session | missing |  |
| W20 | Other devices: their edits, number of devices, conflicts | missing |  |
| W21 | Load the demo, clear the workspace, ask first | missing |  |
| W22 | Gallery of demos, off for a language that cannot run | missing |  |
| W23 | Palette of files and commands, create a file by name, open and run | missing |  |
| W24 | Settings: Run, Editor, Appearance, Keyboard | missing |  |
| W25 | 14 themes, preview with the pointer, tints made from each palette | missing |  |
| W26 | Fonts and sizes of the code | missing |  |
| W27 | Leader key that can be changed | missing |  |
| W28 | Preferences on the server, in its keys, shared with the web client | missing |  |
| W29 | Layout kept: dock right or bottom, tree, panel, zen | missing |  |
| W30 | Zen mode with its small state | missing |  |
| W31 | Status bar: mode, command line, workspace, run state, path, times, cursor | missing |  |
| W32 | Formats of the values: dec, hex, bin, oct, chr (Ctrl+1 to 5) | missing |  |
| W33 | Copy menu over values, errors and logs | missing |  |
| W34 | Shortcuts of the window: Ctrl+K, comma, period, B, J, S, T | missing |  |
| W35 | Zones by keyboard: tree and terminal, `<leader>e t h l o` | missing |  |
| W36 | Layout of a phone, touch keys | missing |  |
| W37 | Session in several languages: run the language of the active file | missing |  |
| W38 | Notices when the sandbox or a toolchain is missing | missing |  |

## The checks of the earlier native version

The source of its self-test has 207 of them. The {} are filled in when it runs.

| | What | State | How it is known, or why not |
| --- | --- | --- | --- |
| C1 | first frame drawn | missing |  |
| C2 | monospace metrics from Pango | missing |  |
| C3 | every line is a row | missing |  |
| C4 | syntax highlights published for the current version | missing |  |
| C5 | `def` is a keyword | missing |  |
| C6 | the string literal is a string | missing |  |
| C7 | keyword color painted | missing |  |
| C8 | string color painted | missing |  |
| C9 | background painted | missing |  |
| C10 | screenshot {path} | missing |  |
| C11 | offscreen render | missing |  |
| C12 | click places the caret (line 2, col 5) | missing |  |
| C13 | double click selects a word | missing |  |
| C14 | triple click selects a line | missing |  |
| C15 | drag extends the selection | missing |  |
| C16 | shift-click extends | missing |  |
| C17 | ctrl-click adds a cursor | missing |  |
| C18 | Escape keeps one cursor | missing |  |
| C19 | typing redraws one row (rows {}, drawn {}, reused {}) | missing |  |
| C20 | the edit is in the document | missing |  |
| C21 | highlights follow the edit | missing |  |
| C22 | auto-close inserts the pair | missing |  |
| C23 | typing over the closing bracket | missing |  |
| C24 | Enter indents after ':' | missing |  |
| C25 | Backspace | missing |  |
| C26 | Ctrl+Backspace deletes a word | missing |  |
| C27 | Ctrl+Z undoes | missing |  |
| C28 | Ctrl+Shift+Z redoes | missing |  |
| C29 | Ctrl+A selects all | missing |  |
| C30 | paste normalizes line breaks | missing |  |
| C31 | Ctrl+/ comments the lines | missing |  |
| C32 | Ctrl+Right moves by words | missing |  |
| C33 | Down keeps the column | missing |  |
| C34 | Alt+Up moves the line | missing |  |
| C35 | preedit is drawn at the caret | missing |  |
| C36 | commit inserts the composed text | missing |  |
| C37 | PageDown scrolls | missing |  |
| C38 | the scrollbar mirrors the view | missing |  |
| C39 | moving the scrollbar scrolls the view | missing |  |
| C40 | a one-row scroll reuses rows (drawn {}, reused {}) | missing |  |
| C41 | highlight jobs ran on the worker | missing |  |
| C42 | server spawned and a session opened | missing |  |
| C43 | runtime socket connected | missing |  |
| C44 | the entry file is main.py | missing |  |
| C45 | the entry file is open in a tab | missing |  |
| C46 | vim mode is on by default: the tab opens in NORMAL | missing |  |
| C47 | the tree lists the demo files | missing |  |
| C48 | a tree click opens a tab | missing |  |
| C49 | main.py has an editor | missing |  |
| C50 | the tab shows the server's source | missing |  |
| C51 | the tab is highlighted | missing |  |
| C52 | the tab's editor draws | missing |  |
| C53 | typed with auto-closed pairs | missing |  |
| C54 | the tab is marked unsaved | missing |  |
| C55 | pushed and acknowledged (document.update → document.saved) | missing |  |
| C56 | the server wrote the file | missing |  |
| C57 | run shows the program's output | missing |  |
| C58 | the run header shows the exit code | missing |  |
| C59 | the run button is back to Run | missing |  |
| C60 | a new file opens in a tab | missing |  |
| C61 | file.create acknowledged | missing |  |
| C62 | the tree shows it under its folder | missing |  |
| C63 | screenshot {path} | missing |  |
| C64 | the server exits with the app | missing |  |
| C65 | inline value drawn at the end of its line (42 : int) | missing |  |
| C66 | inline logs drawn (⇢ total: 42, ⇢ tick 1 ×2) | missing |  |
| C67 | hovering a value sets its HOVER flag, leaving clears it | missing |  |
| C68 | annotations start after row.end_x | missing |  |
| C69 | inline values painted in the overlay color | missing |  |
| C70 | screenshot {path} | missing |  |
| C71 | offscreen render (overlays) | missing |  |
| C72 | hovering a value shows its name, type and history | missing |  |
| C73 | clicking an inline value asks for its peek | missing |  |
| C74 | the peek shows every base (hex 0x0000002A) | missing |  |
| C75 | the peek has a 32-bit grid | missing |  |
| C76 | a bit click tries a local what-if (43, 0x0000002B) | missing |  |
| C77 | the peek popover is shown | missing |  |
| C78 | hex format re-renders the value (0x0000002A : int) | missing |  |
| C79 | an enabled manual probe has its gutter glyph | missing |  |
| C80 | the glyph is painted in the probe color | missing |  |
| C81 | a glyph click toggles the line's probe | missing |  |
| C82 | after typing above it, the value moved down a line with its text | missing |  |
| C83 | and is drawn stale (struck through) | missing |  |
| C84 | the caret is reported after typing (Ln 2, Col 1) | missing |  |
| C85 | caret columns count characters (after \"é😀: Col 8) | missing |  |
| C86 | a jump to a run position maps through the edit | missing |  |
| C87 | test lens: ✓ on the passing test's line | missing |  |
| C88 | test lens: ✗ with the failure on the failing test's line | missing |  |
| C89 | test line numbers colored, the failing line tinted | missing |  |
| C90 | the failing test's red is painted | missing |  |
| C91 | error lens after the line (× ...) | missing |  |
| C92 | the squiggle covers \"$\" (a code point column after é😀) | missing |  |
| C93 | squiggle, tint and lens bar drawn | missing |  |
| C94 | the error is painted red | missing |  |
| C95 | screenshot {path} | missing |  |
| C96 | a real run's inline value is drawn (43 : int) | missing |  |
| C97 | a real run's inline log is drawn (⇢ self-test 42) | missing |  |
| C98 | clicking it opens the peek popover (hex 0x0000002B) | missing |  |
| C99 | the status bar shows the clicked caret (Ln 2, Col 7) | missing |  |
| C100 | the run strip is painted with the theme, not white | missing |  |
| C101 | the run strip renders | missing |  |
| C102 | an output line jumps to its print (line 10) and highlights it | missing |  |
| C103 | the tests panel lists the run's tests | missing |  |
| C104 | a test row opens its file at the test | missing |  |
| C105 | the tests panel shows | missing |  |
| C106 | a glyph click turns the manual probe on and runs | missing |  |
| C107 | the demo has probes | missing |  |
| C108 | Ctrl+2 shows values in hex (0x0000002B : int) | missing |  |
| C109 | the value format is stored in the server's preferences | missing |  |
| C110 | a value format set elsewhere arrives (preferences.changed) | missing |  |
| C111 | a theme change repaints the editor and is stored | missing |  |
| C112 | the light theme is painted | missing |  |
| C113 | a syntax error lists in Problems | missing |  |
| C114 | a problem jumps to its column (code points after é😀: \"$\" at Col 10) | missing |  |
| C115 | its squiggle is under \"$\" | missing |  |
| C116 | a traceback's File \"…main.py\", line 2 jumps there | missing |  |
| C117 | the runtime error has an error lens on line 2 | missing |  |
| C118 | main.zig opens | missing |  |
| C119 | zls connected over /ws/lsp and main.zig opened on it | missing |  |
| C120 | hover shows the function's signature | missing |  |
| C121 | resting the pointer on a name shows its hover popover | missing |  |
| C122 | F12 goes to the definition (line 3) | missing |  |
| C123 | Ctrl+click goes to the definition (one cursor) | missing |  |
| C124 | zls's diagnostic is in the document's MARK layer | missing |  |
| C125 | an error lens shows it | missing |  |
| C126 | Problems lists it | missing |  |
| C127 | a click on it jumps to the name | missing |  |
| C128 | typing \".\" opens the completion popup (debug among the items) | missing |  |
| C129 | typing filters the popup (debug first) | missing |  |
| C130 | Enter accepts it | missing |  |
| C131 | signature help after \"add(\" | missing |  |
| C132 | Escape closes it | missing |  |
| C133 | a snippet selects its first stop | missing |  |
| C134 | Tab goes to the next stop | missing |  |
| C135 | the last Tab ends the snippet session | missing |  |
| C136 | a snippet completion starts a session on its first parameter | missing |  |
| C137 | Escape ends the session | missing |  |
| C138 | one undo removes the whole completion | missing |  |
| C139 | Ctrl+S formats the document (zig fmt through zls) | missing |  |
| C140 | and the format is one undo step | missing |  |
| C141 | inlay hints show at the line's end | missing |  |
| C142 | Ctrl+. lists code actions | missing |  |
| C143 | a code action applies ({}) | missing |  |
| C144 | showMessageRequest: the dialog answers the chosen action | missing |  |
| C145 | applyEdit edits an open buffer and a closed file | missing |  |
| C146 | turning vim on stores atomis.vim-mode.v1 = true on the server | missing |  |
| C147 | main.zig opens under vim | missing |  |
| C148 | NORMAL: the mode chip and a block cursor | missing |  |
| C149 | i: INSERT with a bar cursor | missing |  |
| C150 | <Esc>: back to NORMAL | missing |  |
| C151 | motions: gg 2j w land on add's name | missing |  |
| C152 | f( (a shifted character) finds the parenthesis | missing |  |
| C153 | quick-scope marks the other ( targets after f( (shifted char fix) | missing |  |
| C154 | quick-scope targets are drawn (yellow) | missing |  |
| C155 | ; repeats the find and keeps quick-scope | missing |  |
| C156 | another key clears quick-scope | missing |  |
| C157 | $ goes to the line's end | missing |  |
| C158 | dw deletes a word | missing |  |
| C159 | u undoes it | missing |  |
| C160 | ci( changes inside the parentheses | missing |  |
| C161 | di\" deletes inside the quotes | missing |  |
| C162 | yy P duplicates the line above | missing |  |
| C163 | cw changes the function's name | missing |  |
| C164 | . repeats the change at the call | missing |  |
| C165 | visual block: <C-q> 2j I// comments three lines | missing |  |
| C166 | q a shows \"recording @a\" | missing |  |
| C167 | the macro replays with a count (2@a) | missing |  |
| C168 | the command line shows in the status bar (COMMAND) | missing |  |
| C169 | incsearch highlights while typing /tot | missing |  |
| C170 | pending keys show (2d) | missing |  |
| C171 | an unknown ex command shows an error message | missing |  |
| C172 | /total jumps and highlights both matches | missing |  |
| C173 | search matches are drawn (BACKGROUND layer) | missing |  |
| C174 | n goes to the next match | missing |  |
| C175 | :noh clears the highlights | missing |  |
| C176 | :s with JS regex and $1 $2 | missing |  |
| C177 | gsw\" surrounds the word | missing |  |
| C178 | gsd\" deletes the surround | missing |  |
| C179 | gcc comments the line (//) | missing |  |
| C180 | gcc again uncomments it | missing |  |
| C181 | za says folding is not available | missing |  |
| C182 | gd goes to the definition (zls) | missing |  |
| C183 | vim's cursor follows the jump | missing |  |
| C184 | gr lists the references (zls) | missing |  |
| C185 | K shows the hover (zls) | missing |  |
| C186 | visual = formats with zls | missing |  |
| C187 | = leaves VISUAL | missing |  |
| C188 | INSERT: typing std. opens completion | missing |  |
| C189 | Enter accepts the completion and stays in INSERT | missing |  |
| C190 | <Esc> leaves INSERT | missing |  |
| C191 | u undoes the insert with its completion | missing |  |
| C192 | INSERT: a snippet's stops are typed over with Tab between them | missing |  |
| C193 | jk typed quickly leaves INSERT (vimrc inoremap) | missing |  |
| C194 | j alone is typed once the 200 ms timeout passes | missing |  |
| C195 | \"+yy writes the line to the clipboard | missing |  |
| C196 | \"+p pastes the clipboard (blocking read answered) | missing |  |
| C197 | <C-a> is unmapped: the editor selects all | missing |  |
| C198 | Ctrl+S leaves INSERT (formatAndNormal) | missing |  |
| C199 | :w saves and runs | missing |  |
| C200 | ZZ runs | missing |  |
| C201 | :e notes.zig creates and opens it | missing |  |
| C202 | :e without a name opens the file palette | missing |  |
| C203 | <leader>e focuses the tree | missing |  |
| C204 | Shift+L cycles the tabs | missing |  |
| C205 | :bd closes the tab | missing |  |
| C206 | :only closes the other tabs | missing |  |
| C207 | vim off: keys type, and the preference says false | missing |  |
