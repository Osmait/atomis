# What gpuzi and Blinky lack

Each one: what is missing, where it was needed, and what this app does meanwhile. Neither of the two was changed for it.

| Library | What is missing | Where | Meanwhile |
| --- | --- | --- | --- |
| gpuzi | The families of fonts are given when the interface starts, and cannot change later | Settings, for a font that was just installed | All the fonts of Atomis are given at start, and a new one is seen the next time |
| gpuzi | The rows of a list have one height | The inside of a value, which Atomis puts between two lines | It floats over the lines |
| gpuzi | A list of rows does not scroll sideways | Long lines in the text and in the output | The text moves its own rows, and the output wraps its lines |
| gpuzi | `Context.tell` stops the program when no handler is running | An entity that wants to tell another one while it draws | It waits for a timer of a moment |
| gpuzi | An entity cannot be leased while one of its handlers runs | A dialog that changes the field that has the focus | The page changes it, and not the field |
| gpuzi | There are 4 channels and 64 timers | Each socket and each process would have its channel | One channel says that there are news, and one inbox has them |
| gpuzi | `on_key` hears a key, and cannot stop its shortcut | A leader that is also a key of the text, as Tab | The key does both things |
| gpuzi | A dialog does not keep the focus inside | Settings, workspaces and the questions | `Escape` closes them, and a press outside too |
| gpuzi | The hover of an element ends just before a press on it is heard | The menu of the right button over a value, and over a row of the tree | The last value and the last row under the mouse are remembered |
| gpuzi | `HeadlessApp` gives what is drawn, and not its pixels | Tests that look at a picture | `ImageApp` draws it with the graphics card, in a step of its own |
| gpuzi | What is selected with the mouse does not go on from one text to the next one | The output and the problems | Each text is selected alone, and the menu copies all of them |
| gpuzi | An item of the menus of a Mac takes its keys also while nobody answers it | An Edit menu, with the keys of the boxes | There is none. Decision 36 |
| gpuzi | A `label` inside something that writes text is not in what is read aloud | The values and the errors beside the lines | They say that they are a `status` or an `alert` |
| Blinky | There is no edit without a step of undo | The text of another device | It is one step. Decision 27 |
| Blinky | Vim does not know the stops of a proposal: what is selected there would start Visual mode | A proposal with arguments, in Insert mode | `code.zig` takes the selection away before the key goes to Vim |
| Blinky | Nothing paints the other places of what is selected | A word that is selected | `code.zig` looks for it in the rows of the screen |
| Blinky | `gs` and `gc` are actions without keys | The pairs and the comments of the Vim of Atomis | `vim.zig` gives keys to the actions |
| Blinky | `commentstring` is empty for every language | `gcc` | `vim.zig` sets it when a file opens |
| Blinky | `hlsearch` and `incsearch` are off, while the Vim of Atomis has them on | A search | `vim.zig` turns them on |
| Blinky | A column is counted in bytes, UTF-16 or UTF-32, and the compilers of Atomis have their own ways | The places of errors and tests | `language.zig` has the table of each language |
| Blinky | The window example waits for one answer of a server, and forgets a question that is refused | rust-analyzer while it loads | `help.zig` asks again |

## The server of Atomis

Its Zig went from 0.16 to 0.17, and what did not work on a Mac was corrected: no program of C++ was built, no test of C ran,
and no type of TypeScript was checked. What was seen, and what this app does:

- **Zig sessions need Zig 0.17.** The server takes no other. Without it, it says so and lets somebody edit.
- **Inside a session rust-analyzer does not know the macros of the library**, such as `vec!`, so what they give has no
  hints. The same program outside of the session has them. Everything else that was asked works.
- **TypeScript has no language server here**: `typescript-language-server` is not installed. Its files have no help, and
  the line of the state says why. `gopls` and `pyright` are found where Go and Neovim put them, also if they are not in
  the `PATH`: the app adds those folders at its end.
- **An error of a macro of Rust may have its place in the library.** `println!` outside of a function is told at
  `macros.rs:145`, so no line of the file shows it. The state says that there is an error, and the list of problems
  has it.
