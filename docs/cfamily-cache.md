# C/C++ precompiled runtime cache

The runtime of C and C++ has two parts, in `cfamily/runtime/`. The headers
(`atomis_runtime.h`, and `atomis_runtime.hpp` for C++) go before the first
line of the program, and only declare names that begin with `__atomis`: what
they included used to clash with the program's own `read` or `count`. The
code (`atomis_runtime.c`, and `atomis_stream.cpp` for C++) is compiled apart,
once for a session, and linked before the program.

The `#include <…>` lines that a program starts with are precompiled with the
runtime header, and the same file serves to read the program (its
instrumenter) and to compile it. Only comments, blank lines and one-line
`#define`s may be between them. When the files of a project start in
different ways, or a header comes later, there is a second one to read with:
all the headers that the project names. It is never compiled with.

Atomis stores the precompiled headers and the objects of the runtime in each
workspace's `target/` directory: the four headers used last. Clang records
the runtime header's absolute path inside the PCH. AppImage mount paths
change between launches, so a compiler-only cache key is not sufficient,
even when the header contents are unchanged.

The runner reuses one only when its stamp matches the compiler identity, the
canonical runtime header path, every file of the runtime and its own text.
Legacy compiler-only stamps are rejected automatically. Before rebuilding,
the old success stamp is removed so an interrupted compile cannot certify a
partial PCH. If precompilation fails, the runner uses the ordinary header.

Desktop and Tailscale are separate installations. Updating the web service
does not update an installed AppImage. Build and install both when a server
or instrumenter fix must reach both entry points. Older desktop builds can
still write legacy cache entries into shared workspaces; keep them closed
and replace the launcher target, not only a downloaded copy elsewhere.

Regression coverage:

- `cargo test --manifest-path apps/server-rs/Cargo.toml pch_` uses real C and
  C++ PCHs to check relocation, legacy stamps, unchanged cache reuse, and
  incomplete cache rejection.
- `pnpm cfamily:test` checks instrumented source, including compilation of
  output statements inside C++ `try/catch` blocks.

Never delete a workspace to repair a PCH. On an updated build, rerunning the
program regenerates an invalid cache without changing the source files.
