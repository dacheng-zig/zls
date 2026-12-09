# Architecture & Deep-Module Design

> **Document type**: Explanation / Design Record (status: reflects current `src/` implementation for `zls` 0.1.0-zig0.17).
> **Audience**: Contributors, Zig systems programmers, and reviewers evaluating design boundaries and tradeoffs.

## 1. Design Philosophy

`zls` is built for Zig 0.17+ with three architectural constraints:

1. **Zero external dependencies**: Every parser, ZIR lowering pass, formatter, builtin table, binary build-system protocol decoder, and I/O primitive comes directly from Zig 0.17's `std`.
2. **Deep modules (Ousterhout) & information hiding (Parnas)**: Complexity is concentrated into **five** cohesive modules with narrow, stable interfaces and strict acyclic dependencies. There are no shallow pass-through wrappers, generic middleware stacks, or framework layers.
3. **Data-Oriented Design (DOD) & explicit memory lifetimes**: Hot structures (`LineIndex`, `DocumentIndex`, `Scope`, `Decl`) use flat, index-addressed slices rather than pointer graphs; long-lived state lives in `gpa`, while every LSP request allocates its response payload into a request-scoped `ArenaAllocator` that is freed in one call when the response finishes.

### Information-Hiding Secret Table

Each module owns one concrete design secret so changes inside that secret do not ripple across the codebase:

| Module | File | Lines | Public Surface (Narrow Interface) | Hidden Design Secret (Parnas) |
| --- | --- | ---: | --- | --- |
| **Transport** | `src/Transport.zig` | 782 | `readRawMessage`, `writeResponse`, `writeError`, `writeNotification`, LSP wire structs (incl. `DocumentDiagnosticReport`, `DiagnosticTag`, `InlayHintLabelPart`, `CompletionResolveData`, `semantic_token_modifiers`), `uriToPath`/`pathToUri` | HTTP-style `Content-Length` framing, 64 MiB frame cap, reusable serialization scratch buffer (`std.Io.Writer.Allocating`), JSON-RPC 2.0 encoding, percent-encoding rules |
| **BuildHost** | `src/BuildHost.zig` | 4,114 | `discoverZigEnv`, `fetchBuiltinSource`, `findNearestBuildRoot`, `deduplicateDiagnostics`, `PersistentSession` (`start`/`runCheck`/`runTest`/`runNamedStep`/`startWatchCheck`/`nextWatchEvent`/`warmGeneratedSteps`/`fallbackCompileSteps`/`checkTargetSteps`/`restart`/`deinit`), `inspectAndCheck`, `inspectAndTest`, `Snapshot`, `ScopedModuleImport`, `InMemoryModule`, `AvailableOptionInfo`, `WatchEvent`, `CompilerDiagnostic`, `DiagnosticNote`, `BuildSummary` | `zig env` ZON parsing, `zig build-exe --show-builtin`, monorepo upward `build.zig` discovery, persistent `zig build --listen=-` process & native `watch: true` event streaming, Zig 0.17 binary BSP framing (`std.zig.Client`/`Server`, `build_system_version = 1`), `std.Build.Configuration` per-module isolated `import_table` + `build.zig` deps (`Configuration.Package` + `.zon` AST) + cold-start `Step.Options.contents` + `cfg.available_options` + `.translate_c`/`.write_file` producer tracking + BFS `.compile` fallback skipping `install`, `BasePaths`/`PathPrefix` + trailing `GeneratedFile` resolution, `std.zig.ErrorBundle` spans/notes & cross-step dedup |
| **Workspace** | `src/Workspace.zig` | 9,648 | Document CRUD (`openDocument`, `applyChanges`, `closeDocument`, `handleWatchedFileChange`, `setModuleRoot`, `setModuleImportEdge`, `clearModuleImportEdges`, `setModuleSource`, `indexWorkspaceDir`), lazy builders (`ensureAst`, `ensureIndex`, `ensureZir`), semantic queries (`resolveSymbolAt`, `resolveTypeDefinitionAt`, `resolveExpectedEnumContainer`, `resolveExpectedStructInit`, `resolveSwitchContext`, `resolveErrorSetForReturn`, `computeTypeLayout`, `evalDeclComptimeValue`, `containerSummaryDecls`, `isMethodDecl`, `findDotReceiverSpan`, `resolveCallSiteAt`, `getFnSignatureInfo`, `resolveExprType`, `resolveDotChainBeforeToken`) | Content-hash short-circuiting (`Wyhash`), incremental UTF-8↔UTF-16 `LineIndex` (`applyEdit` with ASCII fast-path), flat DOD `Scope`/`Decl` layout (incl. `.error_set` & `.zon` scopes), open-addressed `decl_hash_table` (`decls_len > 16`), sorted `scope_children` tree descent, stack-allocated `[8]Binding` generic `TypeEnv` interning (`TypeEnvId`, `std.MultiArrayList(T)`, `zeroInit`/`create`/`alloc`), stack-inline `StructInitContext`/`SwitchContext`/`ErrorSetResult`, host-target ABI `TypeLayout` calculator, bounded `evalComptimeValue` & Zig 0.17 SoA `@typeInfo` unwrapping, revision-cached call-site `anytype` inference (`anytype_cache`), per-module scoped import resolution, and `std.Io.Dir.walkSelectively` workspace scanning |
| **Features** | `src/Features.zig` | 5,153 | 28 pure query functions (`diagnostics`, `hover`, `definition`, `typeDefinition`, `completion`, `completionItemResolve`, `completionWithOptions`, `signatureHelp`, `inlayHint`, `inlayHintWithOptions`, `documentSymbols`, `workspaceSymbols`, `references`, `prepareRename`, `rename`, `documentHighlight`, `foldingRange`, `codeAction`, `codeActionWithContext`, `formatting`, `semanticTokens`, `semanticTokensRange`, `selectionRange`, `documentLink`, `codeLens`, `prepareCallHierarchy`, `incomingCalls`, `outgoingCalls`) | How semantic facts from `Workspace` and `BuildHost` map onto 27 LSP feature requests, dot-chain semantic token resolution + 4 modifiers + `O(viewport)` range slicing, 3-tier scoped import matching, struct/error-set/switch/snippet/postfix completions + lazy doc resolve, `quickfix`/`refactor.rewrite`/`source.fixAll`/`source.organizeImports` (auto-import, create missing method, unnest alias, error-set switch fill), rich hover previews + `*Layout*`, clickable truncated inlay hints (`// zig fmt: off` aware), `DiagnosticTag.unnecessary`, `.zon` symbols, and request-arena response assembly |
| **Server** | `src/Server.zig` | 2,026 | `init`, `deinit`, `run`, `exitCode`, `Options`, `Config` (8 zero-config knobs) | LSP lifecycle state machine (`initialize` → `initialized` → `shutdown` → `exit`), pre-init/post-shutdown guards, `$/cancelRequest` tracking, `snippetSupport` negotiation, `initializationOptions` / `didChangeConfiguration` / `didChangeWatchedFiles`, startup `builtin` + `Step.Options` + `indexWorkspaceDir(root, 512)`, pull `textDocument/diagnostic` (`resultId = "{doc_rev}:{bsp_gen}"`), per-request `ArenaAllocator` lifecycle, 4-slot LRU per-subproject `BuildHost.PersistentSession` pool, and multi-doc diagnostic publishing |

`src/main.zig` (467 lines) and `src/root.zig` (20 lines) complete the 22,210-line codebase: `main.zig` is a thin Zig 0.17 *Juicy Main* (`std.process.Init`) CLI wrapper that wires `std.Io.File.stdin()` / `stdout()` into `Server`, or executes diagnostic, test, watch, and benchmark subcommands (`--version`, `--check`, `--test`, `--watch`, `--bench`).

## 2. Acyclic Dependency DAG

All module edges point strictly downward. Neither `Workspace` nor `BuildHost` knows anything about LSP JSON-RPC sessions, and `Server` is completely decoupled from OS stdio so full end-to-end LSP sessions run in memory under `std.testing.allocator`.

```mermaid
flowchart TD
    Main["main.zig (Zig 0.17 Juicy Main CLI & stdio wiring)"]
    Server["Server.zig (LSP Lifecycle, Dispatch & Arena-per-Request)"]
    Transport["Transport.zig (Content-Length Framing & JSON-RPC Wire Types)"]
    Features["Features.zig (Pure LSP Feature Queries)"]
    BuildHost["BuildHost.zig (Zig 0.17 Binary BSP & ErrorBundle)"]
    Workspace["Workspace.zig (Document Store, DOD Index, Lazy ZIR & Type Engine)"]
    StdZig["Zig 0.17 std (std.zig, std.Build.Configuration, std.Io)"]

    Main --> Server
    Main --> BuildHost
    Main --> Workspace
    Server --> Transport
    Server --> Features
    Server --> BuildHost
    Server --> Workspace
    Features --> Transport
    Features --> Workspace
    Features --> BuildHost
    BuildHost --> Transport
    Workspace --> Transport
    Transport --> StdZig
    BuildHost --> StdZig
    Workspace --> StdZig
```

## 3. Request & Dataflow Sequences

### 3.1 Interactive Edit & Query Path (Zero Subprocess)

Every edit updates the in-memory document, hashes the content (`Wyhash`), and invalidates derived caches only when bytes actually changed. Parsing, DOD indexing, and ZIR lowering are lazy and stay entirely in-process.

```mermaid
sequenceDiagram
    participant Editor
    participant Transport
    participant Server
    participant Workspace
    participant Features

    Editor->>Transport: textDocument/didChange (incremental UTF-16 ranges)
    Transport->>Server: framed JSON payload
    Server->>Workspace: applyChanges(uri, version, changes)
    Note over Workspace: Apply UTF-16 edits, update LineIndex incrementally (applyEdit),<br/>Wyhash check -> invalidate AST/Index/ZIR if changed,<br/>bump Workspace.revision
    Server->>Features: diagnostics(req_arena, workspace, doc_id, compiler_diags)
    Features->>Workspace: ensureAst(doc_id)
    alt AST syntax-clean (.zig)
        Features->>Workspace: ensureZir(doc_id) via std.zig.AstGen.generate
    end
    Features-->>Server: merged [zls.ast | zls.zir | zig.bsp] diagnostics
    Server->>Transport: textDocument/publishDiagnostics
    Transport-->>Editor: framed notification
    Note over Server: Free req_arena in O(1)
```

### 3.2 Build Graph Discovery & Persistent On-Save Diagnostics (Zig 0.17 BSP)

Instead of injecting a custom `build_runner.zig` into the user's build system, `BuildHost.PersistentSession` keeps `zig build --listen=-` alive across repeated saves so incremental rebuilds avoid cold configurer startup, automatically restarting only when `build.zig` / `build.zig.zon` changes or the pipe drops.

```mermaid
sequenceDiagram
    participant Editor
    participant Server
    participant BuildHost as "BuildHost.PersistentSession"
    participant ZigBuild as "zig build --listen=-"
    participant Workspace

    Editor->>Server: initialized
    Server->>BuildHost: start(zig_exe, root, SessionOptions)
    BuildHost->>ZigBuild: spawn binary BSP pipes
    ZigBuild-->>BuildHost: bsp_handshake (build_system_version = 1)
    ZigBuild-->>BuildHost: bsp_configuration (path to serialized Configuration)
    BuildHost->>BuildHost: std.Build.Configuration.loadFile
    BuildHost-->>Server: StepInfo[] + ModuleInfo[] (import_table graph)
    Server->>Workspace: setModuleRoot(name, abs_path)

    Editor->>Server: textDocument/didSave
    opt build.zig or build.zig.zon saved
        Server->>BuildHost: restart()
    end
    Server->>BuildHost: runCheck()
    BuildHost->>ZigBuild: serveBuildSteps([check_step or default_step])
    ZigBuild-->>BuildHost: bsp_step_completed (ErrorBundle spans/notes + GeneratedFiles)
    ZigBuild-->>BuildHost: bsp_build_completed (BuildSummary + timing)
    BuildHost-->>Server: RunResult (diagnostics + updated .generated modules)
    Server->>Editor: textDocument/publishDiagnostics (all open docs, source = "zig.bsp")
```

## 4. Data-Oriented Memory Layouts & Lifetime Model

### 4.1 `LineIndex` (Incremental UTF-8 ↔ UTF-16 Position Mapping)

LSP positions use UTF-16 code units, while Zig source and `std.zig.Ast` use UTF-8 byte offsets.

- **Layout**: `LineIndex` stores a single contiguous `line_starts: []u32` array (`line_starts[0] == 0`) with retained `capacity: usize` to avoid reallocations on edits.
- **Incremental edits (`LineIndex.applyEdit`)**: Single-line edits perform zero allocations, updating only trailing line offsets by the signed byte delta; multi-line edits use a 32-entry stack buffer before spilling to heap.
- **Byte offset → LSP Position**: Binary search (`O(log L)`) locates the line, then `utf8ToUtf16Len` converts the line prefix. An ASCII scan fast-path returns `slice.len` directly for the 99%+ of Zig lines containing only bytes `< 0x80`; non-ASCII lines decode UTF-8 codepoints and count surrogate pairs (`cp > 0xFFFF` → 2 UTF-16 units).
- **LSP Position → Byte offset**: Direct `O(1)` line lookup via `line_starts[pos.line]` with an ASCII prefix fast-path (`byte offset == UTF-16 column` while bytes `< 0x80`), falling back to UTF-8 codepoint decoding only from the first non-ASCII byte.

### 4.2 `DocumentIndex` (Flat Scope, Declaration & Hash Tables)

During indexing (`buildDocumentIndex`), declarations are temporarily bucketed per scope and flattened on completion into five contiguous arrays with typed `u32` indices (`ScopeIndex`, `DeclIndex`, `DocId`):

- `scopes: []Scope` — Each `Scope` stores its `parent: OptionalScope`, `kind: ScopeKind`, byte span `[start_byte, end_byte]`, AST `node`, declaration slice `(decls_start, decls_len)`, sorted child-scope slice `(children_start, children_len)`, and optional hash-table range `(hash_start, hash_mask)`.
- `decls: []Decl` — Declarations owned directly by a scope are stored **contiguously** (including `capture_kind: CaptureKind` for `if`/`while`/`for`/`switch`/`catch` payloads), so iterating a scope's members (`index.decls[s.decls_start..][0..s.decls_len]`) is a single cache-friendly linear slice with zero pointer chasing.
- `scope_children: []ScopeIndex` — Flat per-parent child scope indices sorted by `start_byte`, allowing `findScopeAt` to descend in `O(depth * log(branch))` (with automatic linear fallback if `scopes_strictly_nested` is false).
- `decl_hash_table: []u32` — Open-addressed name → `DeclIndex` buckets built only for large scopes (`decls_len > 16`, `DocumentIndex.hash_threshold`), keeping small scopes on cache-hot linear scan with zero extra memory.
- `imports: []ImportRef` — Flat list of `@import("...")` sites for fast cursor hit-testing and module resolution.

### 4.3 Arena-per-Request & Revision-Scoped Memoization

- **Long-lived state (`gpa`)**: Documents, `LineIndex`, `Ast`, `DocumentIndex`, `Zir`, `module_roots`, and cached compiler diagnostics live on the server's `gpa` and are explicitly freed on invalidation or shutdown (verified leak-free under `std.testing.allocator`).
- **Ephemeral request data (`req_arena`)**: `Server.run()` creates a fresh `std.heap.ArenaAllocator` per incoming JSON-RPC message. JSON parsing, feature query results (hover Markdown, completion lists, semantic token arrays, formatting output), and temporary maps allocate from `arena` and are reclaimed in bulk immediately after writing the response.
- **Transport scratch buffer**: `Transport` retains a single `std.Io.Writer.Allocating` buffer cleared with `clearRetainingCapacity()` between frames, avoiding repeated heap allocations on outbound serialization.
- **Revision-scoped memoization & generic `TypeEnv` interning**: `Workspace.revision` increments on any document mutation or module-graph update. Generic instantiations (`std.ArrayList(User)`, `std.StringHashMapUnmanaged(Config)`, etc.) bind formal `comptime` parameters in fixed-size stack `[8]Binding` structs interned per revision into `TypeEnvId`. `resolveExprType` caches `(DocId, ScopeIndex, Ast.Node.Index, TypeEnvId) -> ResolvedType` in `expr_cache`, and call-site `anytype` inference caches per revision in `anytype_cache`; both clear lazily (`clearRetainingCapacity()`) whenever `revision` advances. All recursive type/comptime evaluators enforce strict depth/step caps (`depth >= 16`) so cyclic definitions or malformed edits cannot cause stack overflow or hangs.

## 5. Native Zig 0.17 Integration Points

| Capability | Zig 0.17 Standard Library API | Why Native Integration Matters |
| --- | --- | --- |
| Build system graph & checks | `std.zig.Client`, `std.zig.Server` (`build_system_version = 1`), `std.Build.Configuration.loadFile` | Eliminates fragile injected `build_runner.zig` scripts; decodes exact `import_table` edges, build steps, and generated files directly from the Zig 0.17 build system |
| Compiler error fidelity | `std.zig.ErrorBundle` (`getMessages`, `getErrorMessage`, `getSourceLocation`, notes) | Translates binary compiler diagnostics directly into LSP diagnostics without scraping stderr text |
| Parsing & formatting | `std.zig.Ast.parse` (`.zig` & `.zon`), `std.zig.Ast.renderAlloc` | 100% grammar and `zig fmt` fidelity in-process with zero subprocess startup cost |
| Instant semantic lowering | `std.zig.AstGen.generate` → `std.zig.Zir` | Surfaces ZIR-level semantic errors (e.g., unused locals, shadowing, invalid lowering) on every keystroke in-process |
| Builtin metadata | `std.zig.BuiltinFn.list` | Exact Zig 0.17 builtin names and parameter counts (`@backingInt`, `@fromBackingInt`, etc.) without hardcoded lists |
| Runtime & I/O | `std.process.Init` (*Juicy Main*), `std.Io`, `std.Io.Reader` / `Writer`, `std.Io.Timestamp` | Pure Zig 0.17 I/O model; `Server` and `Transport` accept abstract `std.Io.Reader`/`Writer`, enabling deterministic in-memory LSP integration tests |

## 6. Explicit Engineering Tradeoffs & Non-Goals

### Current Tradeoffs

1. **Bounded AST/comptime type engine vs. full compiler `Sema`**:
   `Workspace` resolves lexical scopes, structs/enums/unions/opaques, pointers/slices/optionals/error unions, `@This()`, scoped per-module `@import(...)` and `build.zig` deps, generic type-parameter instantiation (`std.ArrayList(T)`, `std.StringHashMapUnmanaged(V)`, `Box(T)`), bounded `comptime` reflection (`@FieldType`, `@hasDecl`, `@hasField`, `comptime if`/`switch`, `std.meta.*`), and call-site `anytype` inference in microseconds. It intentionally stops short of executing arbitrary loops or mutating `comptime` interpreters inside the editor process. Ground-truth type checking comes from `zig build --listen=-` (`zig.bsp`) on save, via `workspace/executeCommand`, or via `zls --check` / `--test` / `--watch`.
2. **Whole-document formatting edit**:
   `Features.formatting` emits a single replacement `TextEdit` when `Ast.renderAlloc` differs from the current buffer, and returns `null` when syntax errors exist (never corrupting broken code).
3. **Single-threaded request loop**:
   `Server.run()` processes JSON-RPC messages sequentially on one thread. Because in-process AST/index/query operations complete in microseconds to low milliseconds, this keeps locking complexity at zero. Long-running BSP checks are triggered on `initialized` / `textDocument/didSave` rather than on every keystroke.

### Non-Goals

- Supporting Zig versions older than `0.17.1` (the binary BSP protocol, `std.Build.Configuration`, `std.Io`, and `@backingInt`/`@fromBackingInt` are Zig 0.17 native).
- Injecting custom build runners or re-implementing Zig's package manager.
- Bundling third-party dependencies or external formatter/linter binaries.

### Evolution Triggers (When to Revisit)

- **Bridging compiler incremental Sema**: If Zig exposes a stable in-process or IPC incremental `Sema` query protocol over `--listen=-` (beyond `ErrorBundle` diagnostics), `BuildHost` can expose type/symbol query RPCs behind its existing boundary while keeping `Workspace` as the sub-millisecond interactive front-end for incomplete buffers.
- **Background BSP execution**: If projects with slow `check` steps cause noticeable stalls on `didSave`, `Server` can move `BuildHost` execution onto a dedicated worker thread using a snapshot swap, without changing `Features`, `Workspace`, or `Transport`.
