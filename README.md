<div align="center">

# zls

**A small, zero-dependency, Zig 0.17 native Language Server.**

[![Zig 0.17.1+](https://img.shields.io/badge/zig-0.17.1%2B-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Dependencies: Zero](https://img.shields.io/badge/dependencies-zero-brightgreen.svg)](#why-this-project)

**English** | [简体中文](README.zh_CN.md)

</div>

---

`zls` is an independent, from-scratch Language Server for **Zig 0.17+** — not a fork of [`zigtools/zls`](https://github.com/zigtools/zls). It is built around three constraints: **deep-module design** (five strictly acyclic modules), **Data-Oriented Design**, and **direct integration with Zig 0.17's native Build System Protocol (`zig build --listen=-`)**.

## Why This Project

- **Zig 0.17 native, zero dependencies** — Uses Zig's standard library end-to-end (`std.zig`, `std.Build.Configuration`, `std.Io`), compiling to a single **~1.9 MB** `ReleaseFast` binary.
- **Native binary BSP, no `build_runner.zig` hacks** — Maintains a persistent `zig build --listen=-` session, resolves `b.addOptions()` on cold start with zero build execution, isolates per-module and `build.zig` imports, and supports live `watch` and `test` execution.
- **Three-stage diagnostics (push & pull)** — Real-time syntax errors (`zls.ast`), instant in-process ZIR lowering errors (`zls.zir`), and compiler ground truth on save (`zig.bsp`), served via both `publishDiagnostics` and LSP 3.17 pull diagnostics.
- **Sub-millisecond interactive feel** — Content-hashed incremental documents, flat DOD scope/declaration tables, stack-allocated generic instantiation (`TypeEnv`), and `O(viewport)` range semantic highlighting.

## What Works Out of the Box

| Area | Highlights |
| :--- | :--- |
| **Navigation & Understanding** | Rich hover (struct/enum previews & evaluated `comptime` values), Go to Definition / Declaration / Type Definition, References, Call Hierarchy, Document & Workspace Symbols, `@import` / `@embedFile` Document Links |
| **Completion & Editing** | Ranked completions (dot members, `.field = ` struct literals, pruned `switch` tags, Zig 0.17 `@builtins`, `@import` paths, snippets & 9 postfix templates), lazy `completionItem/resolve`, Signature Help, noise-filtered Inlay Hints (types, params, captures), Selection Range, Folding, in-process `zig fmt` |
| **Refactoring & Code Actions** | Safe cross-file Rename (`prepareRename`), Document Highlight, Fill missing `switch` arms & struct fields, `source.organizeImports`, `source.fixAll` (unused discards, `var → const`, pointless discards) |
| **Highlighting, Tests & CLI** | Dot-chain semantic tokens (`method` / `function` / `namespace` / `property` / `struct` / `enum`) + 4 standard LSP modifiers (`full` & `range`), runnable `test` CodeLens via BSP, standalone CLI (`--check`, `--test`, `--watch`, `--bench`) |

See the full 39-method matrix in [LSP Capabilities & Reference](docs/lsp-capabilities.md).

## Installation & Quickstart

**Prerequisite**: Zig `0.17.1` or newer.

```bash
git clone https://github.com/dacheng-zig/zls.git
cd zls

# Build and install to ~/.local/bin/zls
zig build -Doptimize=ReleaseFast --prefix ~/.local
```

Verify your installation and try the built-in CLI tools:

```bash
zls --version
zls --check .               # Inspect BSP build graph, -D options, and run check diagnostics
zls --test .                # Run project unit tests through Zig 0.17 BSP
zls --watch .               # Stream live incremental rebuilds via BSP watch mode
zls --bench src/Workspace.zig
```

## Editor Setup

Ensure `zls` is on your `PATH` (or point your editor to `/absolute/path/to/zls`).

<details>
<summary><b>Neovim</b> (0.11+ native <code>vim.lsp.config</code>)</summary>

```lua
vim.lsp.config("zls", {
  cmd = { "zls" },
  filetypes = { "zig", "zon" },
  root_markers = { "build.zig", "build.zig.zon", ".git" },
})
vim.lsp.enable("zls")
```

</details>

<details>
<summary><b>Zed</b> (<code>settings.json</code>)</summary>

```json
{
  "lsp": {
    "zls": {
      "binary": {
        "path": "zls"
      }
    }
  }
}
```

</details>

<details>
<summary><b>Helix</b> (<code>~/.config/helix/languages.toml</code>)</summary>

```toml
[language-server.zls]
command = "zls"

[[language]]
name = "zig"
language-servers = ["zls"]
auto-format = true
```

</details>

<details>
<summary><b>VS Code</b> (<code>settings.json</code> with <code>ziglang.vscode-zig</code>)</summary>

```json
{
  "zig.zls.path": "/absolute/path/to/zls",
  "zig.zls.enabled": "on"
}
```

</details>

<details>
<summary><b>Optional Configuration</b> (zero-config by default; 8 settings supported via <code>initializationOptions</code> or <code>didChangeConfiguration</code>)</summary>

```json
{
  "zig_exe_path": null,
  "enable_bsp_on_save": true,
  "build_on_save_step": "check",
  "build_on_save_args": [],
  "enable_snippets": true,
  "inlay_hints_show_variable_type_hints": true,
  "inlay_hints_show_parameter_name": true,
  "inlay_hints_show_capture_types": true
}
```

</details>

For adding a fast `check` step to your `build.zig` and troubleshooting, see the [User Guide](docs/user-guide.md).

## Architecture

The codebase is organized as **five deep modules** in a strict acyclic dependency graph (plus a thin CLI entrypoint):

```mermaid
flowchart LR
    Main["main.zig"] --> Server["Server.zig"]
    Server --> Transport["Transport.zig"]
    Server --> Features["Features.zig"]
    Server --> BuildHost["BuildHost.zig"]
    Server --> Workspace["Workspace.zig"]
    Features --> Workspace
    Features --> BuildHost
```

| Module | Secret Hidden |
| :--- | :--- |
| `src/Transport.zig` | `Content-Length` framing, reusable write buffer, JSON-RPC 2.0 & LSP wire codecs, URI↔path encoding |
| `src/BuildHost.zig` | Persistent Zig 0.17 BSP (`--listen=-`), binary `std.Build.Configuration` decoding, cold-start `Step.Options`, `ErrorBundle` spans/notes |
| `src/Workspace.zig` | Content-hashed incremental text & UTF-16 `LineIndex`, flat DOD `Scope`/`Decl` index, lazy `AstGen` ZIR, generic `TypeEnv` & bounded `comptime` engine |
| `src/Features.zig` | Pure request-scoped LSP queries allocating exclusively in a per-request `ArenaAllocator` |
| `src/Server.zig` | Transport-agnostic LSP state machine, cancellation, configuration, and diagnostic coordination |

Deep dive: [Architecture & Deep-Module Design](docs/architecture.md).

## Benchmarks

Measured on Apple M3 (`arm64`, macOS `27.0`), Zig `0.17.1`, `ReleaseFast` (`1.9 MB` binary):

| File | Size | Cold (AST + Index + ZIR) | Warm `hover` | Warm `definition` | Warm `completion` | `semanticTokens/range` (100 lines) | Warm `resolve+type` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `std/Build/Configuration.zig` | 117 KB | 2.21 ms | 0.4 µs | 0.2 µs | 8.1 µs | 37.7 µs (`57.2x` vs full) | 0.51 µs/query |
| `src/Workspace.zig` | 303 KB | 8.13 ms | 0.3 µs | 0.3 µs | 23.7 µs | 75.1 µs (`98.0x` vs full) | 0.67 µs/query |
| `std/zig/AstGen.zig` | 568 KB | 14.35 ms | 0.3 µs | 0.2 µs | 25.9 µs | 69.8 µs (`216.8x` vs full) | 1.16 µs/query |

Live Zig 0.17 BSP timings:
- `zls --check .`: `76.7 ms` (6 steps, 0 diagnostics)
- `zls --test .`: `74.2 ms` (5 steps passed, exit `0`)
- `zls --watch .`: `75.6 ms` incremental rebuild
- Multi-package workspace (20 modules, 62 scoped imports, 4 cold-start `Step.Options`, 5 `-D` options): `167.4 ms`

Reproduce locally: `zls --bench <file.zig>`. Full methodology in [Performance & Benchmarks](docs/performance.md).

## Scope & Non-Goals

- **Zig 0.17+ only** — Targets Zig `0.17.1+` directly so the codebase stays lean without multi-version compatibility layers or legacy `@cImport` shims.
- **Compiler `Sema` remains the source of truth** — Complex Turing-complete `comptime` metaprogramming (such as loop-generated `@Struct` layouts) and uninstantiated `anytype` bodies without call sites belong to the Zig compiler's own semantic analyzer; `zls` pairs fast bounded inference with ground-truth `zig.bsp` diagnostics instead of duplicating a 100k-LOC compiler backend.
- **Zero-config ergonomics** — Intentionally keeps configuration to 8 high-value knobs rather than dozens of overlapping toggles.

## Documentation

- [User Guide](docs/user-guide.md) — Installation, editor setup, `build.zig` `check` step, CLI workflows, and troubleshooting
- [LSP Capabilities & Reference](docs/lsp-capabilities.md) — Complete protocol matrix, diagnostic stages, semantic coverage, and known limits
- [Architecture & Deep-Module Design](docs/architecture.md) — Module secrets, DOD layouts, Zig 0.17 BSP internals, and design tradeoffs
- [Performance & Benchmarks](docs/performance.md) — Optimization strategy, reproducible commands, and detailed measurements

## Development

```bash
zig build fmt                 # Format source files
zig build test --summary all  # Run all unit & end-to-end LSP tests (leak-checked)
zig build check               # Fast type-check without emitting binaries
```

## License

[MIT](LICENSE) © 2026 Dacheng Gao
