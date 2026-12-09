# LSP Capabilities & Reference

> **Document type**: Reference (exact protocol contract, triggers, configuration knobs, diagnostic sources, semantic coverage, and explicit limits — verified against `src/Server.zig`, `src/Features.zig`, `src/Workspace.zig`, and `src/BuildHost.zig`).
> **Position encoding**: `utf-16` (with ASCII fast-path in `LineIndex`).
> **Document sync**: Incremental (`textDocumentSync.change = 2`), `openClose = true`, `save = { includeText = false }`.

## 1. Diagnostic Sources (Push & Pull)

`zls` supports both push diagnostics (`textDocument/publishDiagnostics`) and LSP 3.17 pull diagnostics (`textDocument/diagnostic` with `resultId = "{doc.revision}:{bsp_gen}"` returning `kind: "full"` or `"unchanged"`). Diagnostics come from three distinct stages, tagged by `Diagnostic.source`:

| `source` | Stage & Trigger | Engine | Subprocess? | What It Catches |
| --- | --- | --- | --- | --- |
| `zls.ast` | Real-time on `didOpen` / `didChange` / pull `textDocument/diagnostic` | `std.zig.Ast.parse` | No (in-process) | Syntax and grammar errors (`.zig` and `.zon`) |
| `zls.zir` | Real-time on `didOpen` / `didChange` / pull `textDocument/diagnostic` when AST is syntax-clean | `std.zig.AstGen.generate` | No (in-process) | Zig 0.17 ZIR lowering errors (e.g., unused locals/params/captures, unmutated `var`, shadowing, invalid control flow) |
| `zig.bsp` | On `didSave` (when `enable_bsp_on_save = true`), `workspace/executeCommand` (`zls.runCheck` / `zls.runTest`), `zls --check`, `zls --test`, and `zls --watch` | `zig build --listen=-` (`BuildHost.PersistentSession` + `std.zig.ErrorBundle`) | Persistent BSP child (reused across saves) | Ground-truth Zig 0.17 `Sema` type errors, `comptime` failures, test failures, and build errors — published with exact token spans and `relatedInformation` compiler notes across all open documents |

## 2. LSP Lifecycle, Guards & Notifications (12 Methods)

| Method | Kind | Behavior |
| --- | --- | --- |
| `initialize` | Request | Records `rootUri` / `rootPath`, parses client `snippetSupport` capability and `initializationOptions` (`Server.Config`), returns `serverInfo` (`zls 0.1.0-zig0.17`) and full server capabilities |
| `initialized` | Notification | Marks session initialized, loads `@import("builtin")` via `BuildHost.fetchBuiltinSource`, runs `workspace.indexWorkspaceDir(root, 512)` (pruning `.zig-cache`, `zig-pkg`, `zig-out`, `.git`, `.hg`, `node_modules`), discovers initial Zig 0.17 BSP per-module scoped import graph + `build.zig` dependency mappings + cold-start `Step.Options.contents` (`in_memory_modules`) with zero build execution, and warms targeted `.translate_c`/`.write_file` steps when needed |
| `shutdown` | Request | Sets shutdown flag and responds `null` |
| `exit` | Notification | Terminates the server loop; process exits with code `0` if `shutdown` was received, `1` otherwise |
| `$/cancelRequest` | Notification | Tracks cancelled request IDs; matching requests return `-32800` (`request_cancelled`) |
| `$/setTrace` | Notification | Accepted without error |
| `workspace/didChangeConfiguration` | Notification | Updates the lean 8-knob `Server.Config` at runtime (accepts top-level keys or nested `"zls"` object); restarts persistent BSP if build step/args changed |
| `workspace/didChangeWatchedFiles` | Notification | Delegates external file changes (`created`/`changed`/`deleted`) to `Workspace.handleWatchedFileChange` (reloading closed docs without clobbering open buffers) and restarts BSP when `build.zig` or `build.zig.zon` changes |
| `textDocument/didOpen` | Notification | Opens document in `Workspace` and publishes `zls.ast` + `zls.zir` + cached `zig.bsp` diagnostics |
| `textDocument/didChange` | Notification | Applies incremental UTF-16 range edits (or full-text replacement) via `LineIndex.applyEdit`, skips re-indexing if `Wyhash` is unchanged, publishes updated diagnostics |
| `textDocument/didSave` | Notification | Runs incremental BSP check via `PersistentSession` (auto-restarting on `build.zig` / `build.zig.zon` save or pipe error), reloads scoped import edges & `.generated` / `in_memory` module paths if updated, increments `bsp_gen`, and republishes diagnostics across all open documents |
| `textDocument/didClose` | Notification | Marks document closed in `Workspace` |

Protocol guards: requests received before `initialize` fail with `-32002` (`server_not_initialized`); requests received after `shutdown` fail with `-32600` (`invalid_request`).

## 3. Supported LSP Feature Matrix (27 Feature Request Methods)

All 27 feature request methods below (39 total LSP methods including the 12 lifecycle/notification methods above) are advertised in `Server.handleInitialize` and dispatched in `Server.dispatch`:

| LSP Method | Capability / Trigger | Semantic Depth & Behavior |
| --- | --- | --- |
| `textDocument/hover` | `hoverProvider: true` | Displays formatted Zig declaration signature, compact field/variant preview (up to 8 entries + `// ... +N more`) for `struct`/`enum`/`union`, resolved type summary (incl. instantiated generics & `anytype`), evaluated comptime `*Value*` (`evalDeclComptimeValue`), preceding `///` doc comments, or Zig 0.17 `std.zig.BuiltinFn.list` parameter info; supports identifiers, dot chains, `.enum_tag` literals, and `@import("...")` |
| `textDocument/definition` | `definitionProvider: true` | Jumps to declaration token across local scopes, instantiated generic container members, `.enum_tag` literals, relative `.zig`/`.zon` imports, `std`, `builtin`, `build.zig` dependencies, and BSP-discovered scoped, `in_memory`, & `.generated` modules |
| `textDocument/declaration` | `declarationProvider: true` | Resolves declaration location (aliases `definition`, supporting editor `gD` bindings) |
| `textDocument/typeDefinition` | `typeDefinitionProvider: true` | Resolves the underlying type declaration of the symbol under cursor (`Workspace.resolveTypeDefinitionAt`), including instantiated generic constructors |
| `textDocument/diagnostic` | `diagnosticProvider` (`interFileDependencies: true`, `workspaceDiagnostics: false`) | Pull diagnostics returning `DocumentDiagnosticReport` (`kind: "full"` or `"unchanged"` based on `resultId = "{doc.revision}:{bsp_gen}"`) |
| `textDocument/completion` | `completionProvider` (`triggerCharacters: [".", "@", "\""]`, `resolveProvider: true`) | Context-aware with `sortText` ranking (`0_`..`4_`): (1) `@import("...")` prioritizing per-module scoped BSP edges + `build.zig` deps, `std`, `builtin`, and sibling `.zig`/`.zon` files; (2) Zig 0.17 `@builtin` names (`@name($1)$0` snippets); (3) struct literal `.field = ` completion (required fields `0_`, defaulted `1_`, already-assigned filtered); (4) dot-chain container members with snippet placeholders (`fn(${1:arg})$0` skipping `self`) + 9 postfix snippets (`.try`, `.orelse`, `.catch`, `.if`, `.while`, `.switch`, `.&`, `.*`, `.?`, ranked `2_`, gated on `snippetSupport` + `findDotReceiverSpan`); (5) pruned `switch` & contextual `.enum_tag` literals; (6) lexical scope symbols before primitives & keywords. Lists `> 16` items defer doc-comment loading to `completionItem/resolve` |
| `completionItem/resolve` | `completionProvider.resolveProvider: true` | Lazily loads `extractDocComment` documentation for selected completion items via `(doc_id, decl_index)` `data` |
| `textDocument/signatureHelp` | `signatureHelpProvider` (`triggerCharacters: ["(", ","]`) | Shows function/method signature, doc comment, parameter list, and `activeParameter` index (accounting for method `self` offset via `resolveCallSiteAt` + `getFnSignatureInfo`), plus `@builtin` fallback |
| `textDocument/inlayHint` | `inlayHintProvider: true` | Displays inferred local `const`/`var` types (suppressing redundant hints on explicit struct inits, `@as(...)`, `@import(...)`, and obvious literals), capture variable types (`|v: T|`), and concise call-site parameter hints — controlled by `Server.Config` toggles |
| `textDocument/documentHighlight` | `documentHighlightProvider: true` | Highlights all scope-verified occurrences of the symbol under cursor within the current document with `read` / `write` kinds |
| `textDocument/foldingRange` | `foldingRangeProvider: true` | Folds containers, functions, `test` blocks, code blocks, `switch` expressions, multi-line initializers, and contiguous `//`/`///`/`//!` comment blocks |
| `textDocument/selectionRange` | `selectionRangeProvider: true` | AST-guided smart expand/shrink selection hierarchy (`token -> expr/stmt -> block -> fn -> container -> file root`) |
| `textDocument/documentLink` | `documentLinkProvider` (`resolveProvider: false`) | Emits clickable `file://` target links on every `@import("...")` and `@embedFile("...")` string literal, honoring per-module scoped imports and `build.zig` dependencies |
| `textDocument/codeLens` | `codeLensProvider` (`resolveProvider: false`) | Emits runnable `▶ Run Test (BSP)` CodeLens items on `test "..."` declarations wired to `zls.runTest` |
| `workspace/executeCommand` | `executeCommandProvider` (`commands: ["zls.runTest", "zls.runCheck"]`) | Executes `zls.runTest` or `zls.runCheck` via persistent Zig 0.17 BSP `PersistentSession` and republishes fresh diagnostics across all open documents |
| `textDocument/codeAction` | `codeActionProvider` (`codeActionKinds: ["quickfix", "refactor.rewrite", "source.fixAll", "source.organizeImports"]`) | Actionable fixes & refactors: (1) ZIR unused local/param/capture → `_ = <name>;`, unmutated `var` → `const`, and BSP `"pointless discard"` removal; (2) Fill missing `switch` cases (enum & tagged-union `|payload|`); (3) Fill missing required struct literal fields; (4) `source.organizeImports` (comment-safe `std` → `builtin` → named → relative `.zig`); (5) `source.fixAll` combining non-overlapping safe quickfixes |
| `textDocument/prepareRename` | `renameProvider: { prepareProvider: true }` | Validates the identifier under cursor and returns its exact editable range (or `null` if non-renameable) |
| `textDocument/rename` | `renameProvider: { prepareProvider: true }` | Validates Zig identifier syntax (`isValidZigIdent`) and returns a multi-file `WorkspaceEdit` from scope-verified `references` across the indexed workspace |
| `textDocument/references` | `referencesProvider: true` | Scope-verified token scan across indexed workspace documents (`includeDeclaration` honored); restricts non-`pub` declarations to their defining file |
| `textDocument/prepareCallHierarchy` | `callHierarchyProvider: true` | Resolves the function declaration under cursor into a `CallHierarchyItem` |
| `callHierarchy/incomingCalls` | `callHierarchyProvider: true` | Finds all workspace-wide callers referencing the target function |
| `callHierarchy/outgoingCalls` | `callHierarchyProvider: true` | Lists all functions invoked within the target function's body across the workspace |
| `textDocument/documentSymbol` | `documentSymbolProvider: true` | Hierarchical `DocumentSymbol` outline for containers (`struct`/`enum`/`union`/`opaque`), functions, fields, variables, constants, and `test` blocks |
| `workspace/symbol` | `workspaceSymbolProvider: true` | Case- and underscore-insensitive fuzzy search across indexed workspace documents (capped at 200 results) |
| `textDocument/formatting` | `documentFormattingProvider: true` | In-process `std.zig.Ast.renderAlloc` (identical to `zig fmt`); returns `null` when AST has syntax errors, empty list if already formatted |
| `textDocument/semanticTokens/full` | `semanticTokensProvider` (`full: true`) | Single-pass UTF-16 delta-encoded tokens across the entire document with dot-chain semantic resolution (`method` vs `function` vs `namespace` vs `struct`/`enum`/`type` vs `property` vs `enumMember`) and 4 standard LSP modifiers |
| `textDocument/semanticTokens/range` | `semanticTokensProvider` (`range: true`) | Binary-searched `O(viewport)` semantic highlighting emitting only tokens intersecting the requested `[start, end]` range with full dot-chain resolution and modifiers |

### Semantic Token Legend (`Transport.semantic_token_types` & `semantic_token_modifiers`)

Token types (15 entries):

```text
0: namespace   1: type        2: struct      3: enum        4: enumMember
5: function    6: method      7: parameter   8: variable    9: property
10: keyword    11: number     12: string     13: operator   14: builtin
```

Token modifiers (4 bitmask flags):

```text
bit 0 (1): declaration   bit 1 (2): readonly   bit 2 (4): static   bit 3 (8): defaultLibrary
```

## 4. Runtime Configuration (`Server.Config`)

All 8 configuration knobs have zero-config defaults and can be passed via `initialize.params.initializationOptions` or updated live via `workspace/didChangeConfiguration` (at top level or nested under `"zls"`):

| Key | Type | Default | Behavior |
| --- | --- | --- | --- |
| `zig_exe_path` | `string?` | auto (`zig env`) | Override Zig executable path |
| `enable_bsp_on_save` (alias: `enable_build_on_save`) | `bool` | `true` | Run persistent Zig 0.17 BSP check on `textDocument/didSave` |
| `build_on_save_step` | `string?` | `"check"` | Named build step executed on save (falls back to `"check"` → `default_step`) |
| `build_on_save_args` | `string[]` | `[]` | Extra arguments (e.g., `["-Doptimize=Debug", "-Dfeature=true"]`) forwarded to `zig build --listen=-` |
| `enable_snippets` | `bool` | `true` | Enable function/builtin/struct/postfix snippet completions (intersected with client `snippetSupport`) |
| `inlay_hints_show_variable_type_hints` | `bool` | `true` | Show inferred types for unannotated local `const`/`var` declarations |
| `inlay_hints_show_parameter_name` | `bool` | `true` | Show unambiguous call-site parameter name hints |
| `inlay_hints_show_capture_types` | `bool` | `true` | Show inferred capture variable types (`|v: T|`, `|item: T|`) |

## 5. Semantic Engine Coverage (`Workspace.zig`)

- **Per-module isolated imports, `builtin`, & cold-start `Step.Options`**: Exact-file (`build.zig` dependency mappings from `Configuration.Package` + `build.zig.zon`) and longest-directory-prefix scoped module edges (`setModuleImportEdge`) resolve ahead of global `setModuleRoot` fallback — disambiguating packages that import different modules (or different `.generated` `build_options` files) under the same alias. `@import("builtin")` resolves via `zig build-exe --show-builtin`; `b.addOptions()` modules resolve on cold startup directly from `Step.Options.contents` with zero build execution; `.translate_c` / `.write_file` steps warm selectively via `warmGeneratedSteps()`.
- **Generic type-parameter instantiation (`TypeEnv`)**: Stack-allocated `[8]Binding` environments interned per workspace revision (`TypeEnvId`) bind formal `comptime T: type` and comptime values across AST and dot-chain calls, handling delegating generic constructors (verified against live Zig 0.17.1 stdlib: `std.ArrayList(User)` → `list.items[0].name`, `list.last().?.age`, `list.lastPtr().?.name`; `std.StringHashMapUnmanaged(Config)` → `map.get("k").?.port`, `map.getEntry("k").?.value_ptr.*.port`).
- **Bounded comptime evaluator & Zig 0.17 type reflection**: Step- and depth-capped `evalComptimeValue` / `evalDeclComptimeValue` evaluates `bool`/`int`/`null`/type equality, arithmetic, `@divCeil`, `@hasDecl` (Zig 0.17 `pub`-only semantics), `@hasField`, and `comptime if`/`switch` branch selection; resolves `@FieldType(T, "field")`, `@backingInt`, `@fromBackingInt`, `@splat`, `@TypeOf` chains, `@Struct`/`@Enum`/`@Union`, and `std.meta.Child(T)` / `Elem(T)` / `Tag(T)` / `BackingInt(T)`.
- **Call-site `anytype` heuristic inference**: Revision-cached, cycle-safe (`anytype_cache`) bounded call-site scanner infers unannotated `anytype` parameters from intra-file and `pub` cross-file call sites (value, `&ptr`, and method receiver calls).
- **Containers, captures, struct inits & `switch` introspection**: `struct`, `enum` (incl. bare tags), `union` (incl. payload-less tags & tagged unions), `opaque`, `@This()`, chained member accesses (`a.b.c`), postfix dot chains (`xs[i].`, `p.*.`, `opt.?.`, `@constCast(p).`), capture types (`if`/`while`/`for`/`switch`/`catch` including `|*v|`), contextual `.enum_tag` resolution (`resolveExpectedEnumContainer`), stack-allocated `StructInitContext` (`resolveExpectedStructInit`), and `SwitchContext` (`resolveSwitchContext`).
- **Safety & scaling bounds**: Open-addressed `decl_hash_table` for large scopes (`decls_len > 16`), sorted `scope_children` descent (`O(depth * log(branch))`), revision-scoped memoization (`expr_cache`, `anytype_cache`, `TypeEnv` intern pool), and strict recursion/step caps (`depth < 16`).

## 6. Explicit Current Limits

- **Bounded comptime subset**: `evalComptimeValue` intentionally supports a bounded, pure subset of `comptime` (boolean/int/type comparisons, `@hasDecl`/`@hasField`, `comptime if`/`switch`, and standard reflection builtins) rather than executing arbitrary loops or heap-mutating `comptime` code. Ground-truth type checking comes from `zig.bsp`.
- **Workspace scan cap**: Automatic startup indexing (`indexWorkspaceDir(root, 512)`) caps initial background scanning at 512 `.zig` files (skipping cache/VCS/build directories); additional files outside that initial scan are loaded lazily on open or `@import`.
- **No partial/range formatting**: `textDocument/rangeFormatting` is not implemented; use full-document `textDocument/formatting`.
- **Single-line semantic tokens**: Multi-line tokens (such as multi-line string literals spanning `\n`) are skipped during semantic token encoding to conform to LSP's single-line token requirement.
- **No semantic token delta or workspace pull diagnostics**: `textDocument/semanticTokens/full`, `textDocument/semanticTokens/range`, and document-level `textDocument/diagnostic` are implemented; `textDocument/semanticTokens/full/delta` and `workspace/diagnostic` are not.
