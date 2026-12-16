# Atomis in a container.
#
# The image carries the toolchains, which is the tedious half of running this
# yourself: zig and zls pinned by version, plus rust, go, node, python and
# clang. Atomis never downloads a toolchain at runtime — what is here is what
# your sessions can use, and `pnpm run doctor` reports the rest as degraded.
#
# Two things to know before you run it:
#
#   * This server runs whatever code is sent to it, as the container user. The
#     container is the boundary; do not mount anything into it you would mind
#     a stranger reading.
#   * The Landlock sandbox needs Linux 6.7+ on the *host*, and a seccomp
#     profile that permits landlock_* syscalls. Without it sessions still run,
#     unconfined within the container — the doctor says which you have.

# ── build ────────────────────────────────────────────────────────────────
FROM rust:1.96-bookworm AS build

# Every download below is pinned by version AND by sha256: a tarball that a
# mirror or a MITM alters fails the build instead of entering the image.
ARG ZIG_VERSION=0.16.0
ARG ZIG_SHA256=70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00
# Same tarball + hash .github/workflows/ci.yml pins for the e2e job.
ARG ZLS_VERSION=0.16.0
ARG ZLS_SHA256=ded6d562a0b86ee878b1ddf70ffab2797ce3cdca3b02d6077548f9d56dff96b6
# 22.18+: TS sessions run on Node's own type stripping, which earlier 22s
# lack — with 22.14 the server judged Node too old and switched TS off.
ARG NODE_VERSION=22.23.3
ARG NODE_SHA256=df450af89261115ef9f9e3830c3eeb2cc9213b63c720b1af623cb5dcbe2e02de
# The official tarball, not bookworm's golang-go: the distro ships 1.19 and
# the go.mod files declare `go 1.22`, which 1.19 refuses to build. Current,
# not the floor: sessions never switch toolchains (GOTOOLCHAIN=local), so
# this Go is the newest any added module may ask for.
ARG GO_VERSION=1.27.5
ARG GO_SHA256=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
ARG UV_VERSION=0.12.7
ARG UV_SHA256=788f18abea7c5f55d6216e4f5613fd89d4d59b631efeec117b2b07fe72f1da21

RUN apt-get update && apt-get install -y --no-install-recommends \
        curl xz-utils ca-certificates git clang \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o /tmp/go.tgz \
    && echo "${GO_SHA256}  /tmp/go.tgz" | sha256sum -c - \
    && tar -xzf /tmp/go.tgz -C /usr/local && rm /tmp/go.tgz \
    && ln -s /usr/local/go/bin/go /usr/local/bin/go \
    && ln -s /usr/local/go/bin/gofmt /usr/local/bin/gofmt

# Node via the pinned tarball, so the build does not depend on a repo that
# moves. The tarball ships npm/npx under lib/node_modules — kept, because
# the Dependencies tab for TS sessions runs `npm install`.
RUN curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.txz \
    && echo "${NODE_SHA256}  /tmp/node.txz" | sha256sum -c - \
    && tar -xJf /tmp/node.txz -C /usr/local --strip-components=1 && rm /tmp/node.txz \
    && corepack enable

RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" -o /tmp/zig.txz \
    && echo "${ZIG_SHA256}  /tmp/zig.txz" | sha256sum -c - \
    && tar -xJf /tmp/zig.txz -C /opt && rm /tmp/zig.txz \
    && ln -s "/opt/zig-x86_64-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig

RUN curl -fsSL "https://builds.zigtools.org/zls-x86_64-linux-${ZLS_VERSION}.tar.xz" -o /tmp/zls.txz \
    && echo "${ZLS_SHA256}  /tmp/zls.txz" | sha256sum -c - \
    && tar -xJf /tmp/zls.txz -C /usr/local/bin zls \
    && chmod +x /usr/local/bin/zls && rm /tmp/zls.txz

# uv resolves and installs Python dependencies into each workspace's venv.
RUN curl -fsSL "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz" -o /tmp/uv.tgz \
    && echo "${UV_SHA256}  /tmp/uv.tgz" | sha256sum -c - \
    && tar -xzf /tmp/uv.tgz -C /tmp \
    && mv /tmp/uv-x86_64-unknown-linux-gnu/uv /tmp/uv-x86_64-unknown-linux-gnu/uvx /usr/local/bin/ \
    && rm -rf /tmp/uv.tgz /tmp/uv-x86_64-unknown-linux-gnu

# The LSP servers the editor speaks to. rust-analyzer rides the toolchain
# (rustup proxies it through /usr/local/cargo/bin); the TS and Python ones
# land in /usr/local/lib/node_modules beside npm. The TS server brings no
# TypeScript of its own: a session has no node_modules, so it falls back to
# whatever `require('typescript')` finds from its install — a global one
# beside it. 5.x, because TypeScript 7 ships no tsserver.js.
# rust-src too: without the standard library's sources rust-analyzer knows
# nothing about std — no hover, no completion on anything from it.
COPY scripts/prepare-rust-lsp.sh /tmp/prepare-rust-lsp.sh
RUN rustup component add rust-analyzer rust-src rustfmt \
    && sh /tmp/prepare-rust-lsp.sh \
    && npm install -g typescript-language-server@6.0.0 typescript@5.9.3 pyright@1.1.413

# gopls for Go's editor features, matched to the Go above (0.24 needs 1.27).
ARG GOPLS_VERSION=v0.24.0
RUN GOBIN=/usr/local/bin GOTOOLCHAIN=local go install "golang.org/x/tools/gopls@${GOPLS_VERSION}"

WORKDIR /src
COPY . .
RUN corepack prepare --activate && pnpm install --frozen-lockfile && pnpm build

# pnpm links packages into a content store, and COPY --from copies a symlink
# as a symlink — which would arrive in the runtime image pointing at nothing.
#
# TypeScript 7's tsc is a launcher for a native binary in a per-platform
# package, a pnpm *sibling* of `typescript` rather than something inside
# it; and the sessions' tsconfig asks for the Node types by path. Without
# either, tsc failed before checking anything and every TS run read as
# "no type errors". Both are staged beside it, with the one package the
# Node types import (undici-types: fetch, WebSocket, BroadcastChannel…),
# which without it read as `any` and checked nothing.
RUN cp -rL /src/node_modules/typescript /opt/typescript \
    && cp -rL /src/node_modules/typescript-ast /opt/typescript-ast \
    && mkdir -p /opt/ts-support/@types \
    && cp -rL "$(readlink -f /src/node_modules/typescript)/../@typescript" /opt/ts-support/@typescript \
    && cp -rL /src/node_modules/@types/node /opt/ts-support/@types/node \
    && cp -rL "$(readlink -f /src/node_modules/@types/node)/../../undici-types" /opt/ts-support/undici-types

# Every Rust build is done. The registry and git checkouts are the server's
# own dependencies — sessions keep theirs in their workspace — and were the
# bulk of /usr/local/cargo, copied whole into the runtime image below.
RUN rm -rf /usr/local/cargo/registry /usr/local/cargo/git

# The same trap for the launchers npm puts in /usr/local/bin: each is a
# relative symlink into lib/node_modules, and a symlink NAMED in a COPY is
# dereferenced — it arrived as a plain copy of its script, whose relative
# require() then looked beside /usr/local/bin and failed. pyright, the TS
# language server and npm itself were all dead in the image. A directory
# COPY keeps the links inside it as links, so stage them in one.
RUN mkdir /opt/node-bin \
    && cp -P /usr/local/bin/npm /usr/local/bin/npx \
        /usr/local/bin/typescript-language-server \
        /usr/local/bin/pyright /usr/local/bin/pyright-langserver \
        /opt/node-bin/

# ── run ──────────────────────────────────────────────────────────────────
# Trixie, not bookworm: C and C++ sessions need clang 15+, and bookworm's
# is 14 — the server found it, judged it too old and switched both
# languages off. Trixie ships clang 19 from Debian itself, so no extra apt
# repository joins the image. The build stage stays on bookworm: it only
# compiles, and a binary linked against bookworm's glibc runs on trixie's.
FROM debian:trixie-slim

ARG ZIG_VERSION=0.16.0

# clangd and lld come from apt like clang so they always match it; the
# server links C/C++ sessions with lld when present, ~15 ms faster per run.
# curl stays for the healthcheck. tini is PID 1: whatever a run leaves
# behind is reparented to PID 1, and the server — which only waits for its
# own children — would leave every one of them a zombie.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils clang clangd lld python3 python3-venv tini \
    && rm -rf /var/lib/apt/lists/*

# Toolchains, copied from the build stage rather than reinstalled — each one
# was downloaded (and checksummed) exactly once.
COPY --from=build /opt/zig-x86_64-linux-${ZIG_VERSION} /opt/zig
COPY --from=build /usr/local/go /usr/local/go
# The full Rust toolchain: without rustc/cargo every Rust session died at
# its first compile, despite the header up top promising Rust. rust-analyzer
# is a rustup component, reached through the cargo bin proxies.
COPY --from=build /usr/local/rustup /usr/local/rustup
COPY --from=build /usr/local/cargo /usr/local/cargo
COPY --from=build /usr/local/bin/node /usr/local/bin/node
COPY --from=build /usr/local/bin/zls /usr/local/bin/zls
COPY --from=build /usr/local/bin/gopls /usr/local/bin/gopls
COPY --from=build /usr/local/bin/uv /usr/local/bin/uvx /usr/local/bin/
# npm/npx and the global language servers live inside this tree; their
# launchers are relative symlinks into it, copied as a directory so they
# stay links (see /opt/node-bin in the build stage).
COPY --from=build /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=build /opt/node-bin/ /usr/local/bin/
RUN ln -s /opt/zig/zig /usr/local/bin/zig \
    && ln -s /usr/local/go/bin/go /usr/local/bin/go \
    && ln -s /usr/local/go/bin/gofmt /usr/local/bin/gofmt

# The app: the server binary, the built UI, and the instrumenters and
# templates it reads at runtime through ATOMIS_ROOT.
WORKDIR /app
COPY --from=build /src/apps/server-rs/target/release/atomis-server /usr/local/bin/atomis-server
COPY --from=build /src/apps/web/dist /app/apps/web/dist
COPY --from=build /src/zig-out /app/zig-out
COPY --from=build /src/rust/instrumenter/target/release/rustlive-instrument /app/rust/instrumenter/target/release/rustlive-instrument
COPY --from=build /src/go/instrumenter/bin /app/go/instrumenter/bin
# Whole language directories rather than a list of files: each holds an
# instrumenter, a runtime shim, a session template and sometimes a test
# runner, and the server opens all of them by path. `rust/` is the exception
# — its build directory is enormous, so only the binary comes across.
COPY --from=build /src/zig /app/zig
COPY --from=build /src/ts /app/ts
COPY --from=build /src/python /app/python
COPY --from=build /src/cfamily /app/cfamily
COPY --from=build /src/go/runtime /app/go/runtime
COPY --from=build /src/go/session-template /app/go/session-template
COPY --from=build /src/rust/runtime /app/rust/runtime
COPY --from=build /src/rust/session-template /app/rust/session-template
# TypeScript sessions type-check with this exact tsc, found by path.
COPY --from=build /opt/typescript /app/node_modules/typescript
COPY --from=build /opt/ts-support/ /app/node_modules/
# The TS instrumenter parses with the `typescript-ast` alias (TypeScript 5's
# compiler API; 7's tsc above has none). Without it every TS run failed with
# "Instrumentation failed" — unseen while the old Node kept TS switched off.
COPY --from=build /opt/typescript-ast /app/node_modules/typescript-ast
COPY --from=build /src/build.zig /src/build.zig.zon /app/

# Not root: this process runs other people's code. The image starts as root
# only so the entrypoint can take ownership of a volume mounted as root
# (Railway's are), then runs the server as atomis — see the script.
RUN useradd --create-home --uid 10001 atomis \
    && mkdir -p /data && chown -R atomis /data /app
COPY deploy/atomis-entrypoint.sh /usr/local/bin/atomis-entrypoint

# RUSTUP_HOME/CARGO_HOME point cargo's rustup proxies at the copied
# toolchain; sessions override CARGO_HOME per workspace for their own
# registries, which only ever needs these directories read-only.
ENV NODE_ENV=production \
    ATOMIS_ROOT=/app \
    ATOMIS_HOST=0.0.0.0 \
    RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH \
    XDG_DATA_HOME=/data \
    XDG_CACHE_HOME=/data/cache \
    ATOMIS_RELEASE_CACHE_SECS=120

# Workspaces, preferences and the compiler cache live in /data: mount a
# volume there to keep them (`docker run -v atomis-data:/data`, a Railway
# volume). Not declared with VOLUME, which Railway refuses.
EXPOSE 4317

# ATOMIS_TOKEN has no default on purpose: the server refuses to listen on
# 0.0.0.0 without one, so a container cannot come up open by accident.
# Shell form so the check follows the port the server picks: ATOMIS_PORT,
# else the PORT a host injects, else 4317.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s \
    CMD curl -fsS "http://127.0.0.1:${ATOMIS_PORT:-${PORT:-4317}}/api/health" || exit 1

ENTRYPOINT ["tini", "--", "atomis-entrypoint"]
