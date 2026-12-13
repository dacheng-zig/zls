# User Guide

> **Document type**: How-To Guide (building, installing, editor setup, CLI workflow, and troubleshooting).
> **Minimum requirement**: Zig `0.17.1` or newer (verified against `build.zig.zon`).

## 1. Prerequisites

Ensure Zig 0.17.1+ is installed and available on your `PATH`:

```bash
zig version
```

`zls` has **zero external dependencies** (`dependencies = .{}` in `build.zig.zon`) and discovers the active Zig toolchain (`zig_exe`, `lib_dir`, `std_dir`, `version`) automatically via `zig env`.

## 2. Building & Installing

Clone the repository and build an optimized binary:

```bash
# Run the full unit and end-to-end in-memory LSP test suite
zig build test --summary all

# Build a ReleaseFast binary -> ./zig-out/bin/zls
zig build -Doptimize=ReleaseFast
```

### Build Options & Steps (`build.zig`)

| Command | Purpose |
| --- | --- |
| `zig build -Doptimize=ReleaseFast` | Build optimized `zls` executable into `zig-out/bin/zls` |
| `zig build -Dtarget=<triple> -Doptimize=ReleaseFast` | Cross-compile `zls` for a specific target |
| `zig build test --summary all` | Run library (`src/root.zig`) and executable (`src/main.zig`) tests with leak checks |
| `zig build check` | Type-check executable and tests without emitting binaries (also used by BSP `check` step) |
| `zig build fmt` | Format `src/`, `build.zig`, and `build.zig.zon` |
| `zig build run -- <args>` | Build and run `zls` directly with passthrough arguments |

Install the compiled binary onto your `PATH` (for example `/usr/local/bin` or `~/.local/bin`):

```bash
cp zig-out/bin/zls ~/.local/bin/zls
```

Verify installation and Zig toolchain discovery:

```bash
zls --version
# Expected: zls 0.1.0-zig0.17 (zig 0.17.1, std: /path/to/lib/zig/std)
```

## 3. Enabling Fast On-Save Compiler Checks (`check` Step & Monorepo Support)

`zls` connects directly to `zig build --listen=-` using Zig 0.17's native Build System Protocol (BSP). When a project's `build.zig` defines a top-level `check` step (or you set `build_on_save_step` in settings), `zls` selects it automatically. If no `check` step exists, `zls` automatically falls back to running reachable `.compile` steps directly — skipping heavy `install` artifact copies and `zig-out/` writes — and deduplicates identical diagnostics across compile steps.

In monorepos containing multiple nested `build.zig` files, `zls` resolves the nearest enclosing `build.zig` per file (`BuildHost.findNearestBuildRoot`), persists each subproject's module graph independently of process eviction, and runs persistent BSP builds on a dedicated background worker thread (with rapid-save coalescing and immutable snapshot swaps) so interactive `hover`/`completion`/`didChange` requests never stall behind `zig build`.

Add a lightweight `check` step to your project's `build.zig` that runs semantic analysis without emitting artifacts:

```zig
const check_step = b.step("check", "Type-check without emitting binaries");
check_step.dependOn(&exe.step);
check_step.dependOn(&tests.step);
```

Verify that `zls` discovers your modules and runs the `check` step cleanly:

```bash
zls --check /path/to/your-zig-project
```

## 4. Editor Configuration & Runtime Settings

Ensure `zls` is on your `PATH`, or replace `"zls"` with the absolute path to `zig-out/bin/zls`.

`zls` works with zero configuration out of the box and supports 8 optional ZLS-compatible settings via `initializationOptions` or `workspace/didChangeConfiguration` (see [LSP Capabilities & Reference](lsp-capabilities.md#4-runtime-configuration-serverconfig)):
`zig_exe_path`, `enable_bsp_on_save` (or `enable_build_on_save`), `build_on_save_step`, `build_on_save_args`, `enable_snippets`, `inlay_hints_show_variable_type_hints`, `inlay_hints_show_parameter_name`, and `inlay_hints_show_capture_types`.

### Neovim (`nvim-lspconfig` / Neovim 0.11+ native `vim.lsp.config`)

With Neovim 0.11+ native LSP configuration:

```lua
vim.lsp.config("zls", {
  cmd = { "zls" },
  filetypes = { "zig", "zon" },
  root_markers = { "build.zig", "build.zig.zon", ".git" },
  settings = {
    zls = {
      enable_bsp_on_save = true,
      build_on_save_step = "check",
      enable_snippets = true,
    },
  },
})
vim.lsp.enable("zls")
```

With `nvim-lspconfig`:

```lua
require("lspconfig").zls.setup({
  cmd = { "zls" },
})
```

### Zed

Add to your Zed `settings.json`:

```json
{
  "lsp": {
    "zls": {
      "binary": {
        "path": "zls"
      },
      "initialization_options": {
        "enable_bsp_on_save": true,
        "build_on_save_step": "check",
        "enable_snippets": true
      }
    }
  }
}
```

### Helix

Add to `~/.config/helix/languages.toml`:

```toml
[language-server.zls]
command = "zls"

[[language]]
name = "zig"
language-servers = ["zls"]
auto-format = true
```

### VS Code

Install the official Zig Language extension (`ziglang.vscode-zig`) and point it to your `zls` binary in `settings.json`:

```json
{
  "zig.zls.path": "/absolute/path/to/zls",
  "zig.zls.enabled": "on"
}
```

## 5. CLI Subcommands

`zls` ships with built-in diagnostic, test, watch, and benchmarking commands for fast local feedback:

| Command | Behavior |
| --- | --- |
| `zls [--config-path <file>]` | Start the LSP server over stdio (`Content-Length` framed JSON-RPC 2.0, background BSP worker enabled); loads ZLS JSON config when `--config-path` is given and accepts `--log-level`, `--log-file`, and `--enable-debug-log` for editor client compatibility; exits `0` after clean `shutdown`/`exit`, `1` otherwise (unknown CLI flags exit `2` with an error on stderr) |
| `zls --version` (or `zls version`) | Print `zls` version (`0.1.0-zig0.17`) and discovered Zig executable / `std` directory |
| `zls --check [dir]` | Connect to `zig build --listen=-` in `[dir]` (default `.`), print BSP watch support, steps, discovered `@import` module graph, scoped import edges, cold-start `in_memory` `Step.Options` count, `-D` `available_options` summary, generated file count, check status/duration, and compiler diagnostic spans + notes (exits `0` on ok, `1` on failure) |
| `zls --test [dir]` | Run project tests natively via Zig 0.17 BSP (`BuildHost.runOnce(..., .@"test")`), printing per-step status, duration, and compiler/test diagnostics (exits `0` on pass, `1` on fail) |
| `zls --watch [dir]` | Stream live incremental Zig 0.17 BSP rebuilds (`watch: true` via `PersistentSession.startWatch(.check)`), printing build status, duration, and diagnostics on every file change |
| `zls --bench <file.zig>` | Run cold (`AST + DOD Index + ZIR` + index allocation count), incremental single-line edit (`applyChanges` latency + allocation count), and warm cached query benchmarks (`hover`, `definition`, `completion`, `semanticTokens/full`, `semanticTokens/range` 100-line viewport + speedup ratio, and `resolve+type sweep`) on `<file.zig>` |
| `zls --help` (or `zls -h`) | Print CLI usage summary |

## 6. Troubleshooting

### `zls --version` does not show `(zig 0.17.x, std: ...)`

- **Symptom**: Only `zls 0.1.0-zig0.17` is printed, and `@import("std")` does not resolve.
- **Check**: Run `zig env` in the same shell/environment your editor uses.
- **Fix**: Ensure the directory containing Zig 0.17.1+ is in your editor's `PATH`.

### Cross-package `@import("my_dep")` fails to resolve

- **Symptom**: Hover or go-to-definition works for relative `.zig` files and `std`, but not for modules declared in `build.zig`.
- **Check**: Run `zls --check /path/to/project` and inspect the `module:` lines printed from Zig 0.17 BSP.
- **Fix**:
  1. Ensure your editor sends the workspace `rootUri` / `rootPath` pointing to the directory containing `build.zig`.
  2. Fix any `build.zig` configuration errors reported under `bsp_configuration_failed` so `std.Build.Configuration` can be generated.

### Formatting returns no edits

- **Symptom**: Running format in your editor leaves the file unchanged even though spacing is unformatted.
- **Check**: Check for `zls.ast` syntax errors in the file.
- **Fix**: `zls` intentionally refuses to format files with AST parse errors (`tree.errors.len != 0`) to avoid corrupting incomplete edits. Fix the syntax error and format again.

### On-save diagnostics (`zig.bsp`) are slow

- **Symptom**: Saving a file takes several seconds before `zig.bsp` diagnostics update.
- **Check**: Run `zls --check .` to see which steps exist in your project.
- **Fix**: Define a dedicated `check` step in `build.zig` that compiles without installing binaries or running slow tests; `zls` prefers the `check` step automatically over the default step.
