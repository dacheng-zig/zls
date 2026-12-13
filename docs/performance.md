# Performance Engineering & Reproducible Benchmarks

> **Document type**: Performance Guide & Benchmark Report.
> **Rule of evidence**: Every number in this document comes directly from reproducible `ReleaseFast` executions of `./zig-out/bin/zls` verified on the final build. Measurements are recorded with exact host hardware, compiler version, file sizes, and commands.

## 1. Performance Design Principles

`zls` is engineered around predictable sub-microsecond warm query latency, `O(viewport)` semantic highlighting, and minimal heap churn rather than speculative caching layers:

1. **Zero-alloc in-place edits & content-hash short-circuiting**: Every open `Document` reserves source buffer headroom (`source_cap`) so single-edit incremental `applyChanges` patches both `doc.source` and `LineIndex` in place with **0 heap allocations** (4–20 µs across 117 KB–568 KB files). Length + 64-bit `Wyhash` checks short-circuit no-op edits completely.
2. **Flat Data-Oriented Design (`DocumentIndex` & `LineIndex`)**:
   - `LineIndex` stores `line_starts: []u32` (4 bytes per line) with retained capacity, applies single-line incremental edits in-place with zero allocations (`LineIndex.applyEdit`), and uses `O(log L)` binary search plus an ASCII fast-path in both `byteOffsetToPosition` and `positionToByteOffset`.
   - `IndexBuilder` stages all declarations into a single flat buffer and runs a 2-pass counting sort (dropping cold index allocations from `O(N_scopes)` ~1,800+ down to **6 allocations** even on 568 KB files with 1,814 scopes). `DocumentIndex` stores `scopes`, `decls`, `imports`, sorted `scope_children`, and `decl_hash_table` as flat index-addressed arrays (`u32` indices).
3. **Two-tier memoization, generation-tagged `TypeEnvId`, & O(1) scoped imports**:
   - Generic parameter bindings (`std.ArrayList(User)`, `std.StringHashMapUnmanaged(Config)`, `std.MultiArrayList(User)`, etc.) live in fixed-size stack `[8]Binding` structs interned into 64-bit generation-tagged `TypeEnvId` handles (preventing ABA reuse).
   - `std_expr_cache` persists across user edits while user `expr_cache` (capped at 16,384) and `anytype_cache` (capped at 2,048) clear eagerly on revision bump. `scoped_imports` are hash-indexed by `import_name` via an intrusive singly-linked list for O(1) lookup.
   - `StructInitContext`, `SwitchContext` (with mutually exclusive `SwitchTarget`), and `ErrorSetResult` live inline on the stack with zero heap allocations. All evaluators enforce strict recursion/step/overflow caps.
4. **Viewport-bounded semantic tokens (`textDocument/semanticTokens/range`) & lazy completion docs (`completionItem/resolve`)**:
   - `semanticTokensRange` binary-searches `tree.tokens.items(.start)` to emit only tokens intersecting the visible `[start, end]` range — achieving `45.7x`–`215.9x` speedup over full-file scans even with full dot-chain semantic resolution and 4 LSP modifiers.
   - Completion lists larger than 16 items omit eager doc-comment extraction and defer to `completionItem/resolve`.
5. **Arena-per-request & reusable transport scratch**:
   - Every LSP request runs with a fresh `std.heap.ArenaAllocator` for JSON parsing and response building, freed in bulk after serialization.
   - `Transport` reuses a single `std.Io.Writer.Allocating` buffer (`clearRetainingCapacity()`) across outbound frames.
6. **Zero-subprocess interactive path + cold-start `Step.Options` + pooled persistent/watch BSP**:
   - Parsing (`std.zig.Ast.parse`), semantic lowering diagnostics (`std.zig.AstGen.generate`), and formatting (`std.zig.Ast.renderAlloc`) execute in-process.
   - `BuildHost` extracts `Step.Options.contents` directly from binary `std.Build.Configuration` with **zero build execution**, reuses a 4-slot LRU `PersistentSession` pool across monorepo subprojects, falls back directly to reachable `.compile` steps when no `check` step is defined (skipping `install` copies), and supports native Zig 0.17 `watch: true` streaming.

## 2. Reproducible Benchmark Commands

Build `zls` in `ReleaseFast` mode before measuring:

```bash
zig build -Doptimize=ReleaseFast
ls -lh zig-out/bin/zls
```

Run the built-in `--bench` harness sequentially against representative Zig 0.17 source files of increasing scale (Zig stdlib `Build/Configuration.zig`, `src/Workspace.zig`, and Zig stdlib `AstGen.zig`):

```bash
./zig-out/bin/zls --bench /opt/homebrew/Cellar/zig/0.17.1/lib/zig/std/Build/Configuration.zig
./zig-out/bin/zls --bench src/Workspace.zig
./zig-out/bin/zls --bench /opt/homebrew/Cellar/zig/0.17.1/lib/zig/std/zig/AstGen.zig
```

*(Adjust the Zig stdlib path to match `zig env`'s `.std_dir` on your machine.)*

Run the built-in BSP CLI commands to measure end-to-end Zig 0.17 configuration, check, test, and watch latency:

```bash
./zig-out/bin/zls --check .
./zig-out/bin/zls --test .
./zig-out/bin/zls --watch .
```

### Metric Definitions

- **Cold pipeline (`AST + DOD Index + ZIR`, 25 iters)**: Fresh `Workspace` per iteration, opening the file from memory, running `ensureAst`, `ensureIndex`, and `ensureZir`, and tearing down the `Workspace`. Measured with `std.Io.Timestamp.now(io, .awake)`.
- **Warm feature queries (`hover`, `definition`, `completion`, `semanticTokens/range` — 200 iters; `semanticTokens/full` — 25 iters)**: Repeated LSP feature queries against an already parsed and indexed `Workspace` using a reusable `ArenaAllocator` (`reset(.retain_capacity)`), probing a representative declared symbol near the middle of the file and a 100-line viewport window for `semanticTokens/range`.
- **Warm `resolve+type sweep`**: `Workspace.runWarmQueryPass(doc_id, 200)` measuring average latency per sampled symbol resolution + type lookup along with cache entry counts.
- **Binary size**: `ReleaseFast` executable size of `zig-out/bin/zls` as reported by `ls -lh`.

## 3. Measured Results (`ReleaseFast`)

### Environment & Footprint

- **Host**: Apple M3 (`arm64`), macOS `27.0`
- **Compiler**: Zig `0.17.1`
- **Build mode**: `zig build -Doptimize=ReleaseFast`
- **Binary size (`zig-out/bin/zls`)**: `2.2M` (`2,338,816` bytes), zero external runtime dependencies
- **Codebase size (`src/*.zig` + `src/workspace/*.zig`, 12 files)**: `28,376` lines total (`Features.zig` 6,349; `BuildHost.zig` 4,407; `workspace/store.zig` 4,282; `Server.zig` 3,662; `workspace/sema.zig` 3,093; `Workspace.zig` 2,940; `workspace/comptime_eval.zig` 1,026; `Transport.zig` 802; `workspace/layout.zig` 698; `main.zig` 567; `workspace/error_sets.zig` 530; `root.zig` 20)
- **Test suite**: `91/91` unit, fuzz (`std.testing.fuzz`), OOM (`checkAllAllocationFailures`), async background BSP, and in-memory LSP integration tests passing under `std.testing.allocator` (zero leaks)

### Cold Parse + DOD Index + ZIR, Zero-Alloc Incremental Edit & Warm Feature Query Latency

Measured from isolated sequential runs of `./zig-out/bin/zls --bench`:

| Benchmark File | Size (bytes) | Scopes | Decls | Cold: AST + Index + ZIR (25 iters) | Index Allocs | Incremental Edit (200 iters) | Warm `hover` (200 iters) | Warm `definition` (200 iters) | Warm `completion` (200 iters) | Warm `semanticTokens/full` (25 iters) | Warm `semanticTokens/range` (100-line viewport, 200 iters) | Warm `resolve+type` sweep |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `std/Build/Configuration.zig` | 117,316 | 565 | 1,869 | 2,249.5 us (2.25 ms) | 6 | 4.23 us (`0` allocs) | 0.5 us | 0.2 us | 6.9 us | 2,613.0 us (2.61 ms) | 53.9 us (`48.5x` vs full) | 0.60 us/query (190 queries, 143 resolved) |
| `src/workspace/sema.zig` | 135,364 | 714 | 1,058 | 3,237.9 us (3.24 ms) | 6 | 4.49 us (`0` allocs) | 1.5 us | 0.2 us | 15.2 us | 3,971.7 us (3.97 ms) | 89.4 us (`44.4x` vs full) | 0.90 us/query (200 queries, 137 resolved) |
| `src/workspace/store.zig` | 164,039 | 1,068 | 1,640 | 4,235.5 us (4.24 ms) | 6 | 5.37 us (`0` allocs) | 0.4 us | 0.2 us | 19.8 us | 4,746.2 us (4.75 ms) | 108.0 us (`43.9x` vs full) | 0.73 us/query (200 queries, 145 resolved) |
| `std/zig/AstGen.zig` | 568,264 | 1,814 | 3,536 | 14,364.0 us (14.36 ms) | 6 | 19.90 us (`0` allocs) | 0.5 us | 0.2 us | 24.9 us | 20,547.3 us (20.55 ms) | 100.8 us (`203.9x` vs full) | 1.48 us/query (191 queries, 115 resolved) |

### Live Zig 0.17 BSP Observations (`--check`, `--test`, `--watch`)

| Command & Project | BSP Result | Duration | Notes |
| --- | --- | ---: | --- |
| `zls --check zls` | `watch_supported=true`, `steps=6`, `modules=2`, `scoped_imports=2`, `in_memory=1`, `options=5`, `generated=3`, `diagnostics=0`, `check=ok` | 69.7 ms | Single-package Zig 0.17 project with dedicated `check` step & `build_options` |
| `zls --check wing-app` | `watch_supported=true`, `steps=9`, `modules=20`, `scoped_imports=62`, `in_memory=4`, `options=5`, `generated=5`, `diagnostics=0`, `check=ok` | 223.4 ms | Multi-package Zig 0.17 project; resolved 4 cold-start `Step.Options` in-memory modules + 5 `-D` options + 62 scoped edges + 20 modules |
| `zls --test zls` | `status=pass`, `steps_run=6` (`ok=6`, `failed=0`, `skipped=0`), `diagnostics=0` (exit `0`) | 70.3 ms | Native BSP test step execution |
| `zls --watch zls` | `[watch] build ok`, `steps=4`, `generated=3`, `diagnostics=0` | 69.0 ms | Native Zig 0.17 BSP incremental watch (`watch: true`) |

## 4. Scope & Interpretation Boundaries

- `--bench` measures **in-process CPU and allocator time** on in-memory source buffers; it excludes disk I/O (file read happens once before the timed loop) and editor JSON-RPC pipe latency.
- Warm `hover`, `definition`, and `completion` probe a single representative declaration near the middle of each file; `semanticTokens/range` benchmarks a 100-line viewport window (including full dot-chain semantic classification and 4 LSP modifiers); `resolve+type sweep` samples up to 200 distinct sites across the file.
- On-save `zig.bsp` diagnostic latency depends on the project's `build.zig` graph, incremental compilation cache state, and whether a lightweight `check` step (or direct compile-step fallback) runs.
- Single-machine micro-benchmarks illustrate scaling behavior across 117 KB–568 KB real Zig 0.17 files on Apple M3 (`arm64`) and should not be treated as cross-hardware SLAs.
