# LSP Capabilities & Reference

> **Document type**: Reference (exact protocol contract, triggers, configuration knobs, diagnostic sources, semantic coverage, and explicit limits — verified against `src/Server.zig`, `src/Features.zig`, `src/Workspace.zig`, and `src/BuildHost.zig`).
> **Position encoding**: `utf-16` (with ASCII fast-path in `LineIndex`).
> **Document sync**: Incremental (`textDocumentSync.change = 2`), `openClose = true`, `save = { includeText = false }`.

## 1. Diagnostic Sources (Push & Pull)

`zls` negotiates push (`textDocument/publishDiagnostics`) vs LSP 3.17 pull diagnostics (`textDocument/diagnostic` with `resultId = "{doc.revision}:{bsp_gen}"` returning `kind: "full"` or `"unchanged"`): clients advertising `capabilities.textDocument.diagnostic` use pull mode (suppressing redundant push notifications), while push clients receive live updates and clear-on-`didClose`. Diagnostics come from three distinct stages, tagged by `Diagnostic.source`, with UTF-8 byte columns from `zig.bsp` converted to LSP UTF-16 columns and deduplicated against overlapping `zls.zir` diagnostics:

| `source` | Stage & Trigger | Engine | Subprocess? | What It Catches |
| --- | --- | --- | --- | --- |
| `zls.ast` | Real-time on `didOpen` / `didChange` / pull `textDocument/diagnostic` | `std.zig.Ast.parse` | No (in-process) | Syntax and grammar errors (`.zig` and `.zon`) |
| `zls.zir` | Real-time on `didOpen` / `didChange` / pull `textDocument/diagnostic` when AST is syntax-clean | `std.zig.AstGen.generate` | No (in-process) | Zig 0.17 ZIR lowering errors (e.g., unused locals/params/captures/pointless discards tagged with `DiagnosticTag.unnecessary`, unmutated `var`, shadowing, invalid control flow) |
| `zig.bsp` | On `didSave` (when `enable_bsp_on_save = true`), `workspace/executeCommand` (`zls.runCheck` / `zls.runTest`), `zls --check`, `zls --test`, and `zls --watch` | `zig build --listen=-` (4-slot LRU per-subproject `BuildHost.PersistentSession` pool + `std.zig.ErrorBundle`) | Persistent BSP child(ren) (reused per `build.zig` root) | Ground-truth Zig 0.17 `Sema` type errors, `comptime` failures, test failures, and build errors — deduplicated across compile steps (`deduplicateDiagnostics`), smartly falling back to reachable `.compile` steps when no `check` step exists, and published with exact token spans and `relatedInformation` compiler notes across all open documents |

## 2. LSP Lifecycle, Guards & Notifications (12 Methods)

| Method | Kind | Behavior |
| --- | --- | --- |
| `initialize` | Request | Records `rootUri` (falling back cleanly to `rootPath` and `workspaceFolders[0].uri` when `rootUri` is `null`), negotiates `snippetSupport` & `textDocument.diagnostic` (pull mode), applies `initializationOptions` (`Server.Config`), returns `serverInfo` (`zls 0.1.0-zig0.17`) and full server capabilities |
| `initialized` | Notification | Transitions `Lifecycle` to `.running` (ignoring duplicate `initialized`), loads `@import("builtin")` and discovers the initial Zig 0.17 BSP module graph (offloaded to the background BSP worker in stdio mode), and runs `workspace.indexWorkspaceDir(root, 512)` (pruning `.zig-cache`, `zig-pkg`, `zig-out`, `.git`, `.hg`, `node_modules`) |
| `shutdown` | Request | Transitions `Lifecycle` to `.shutting_down` and responds `null` (rejects duplicate `shutdown` with `-32600`) |
| `exit` | Notification | Terminates the server loop; process exits with code `0` if `shutdown` was received, `1` otherwise |
| `$/cancelRequest` | Notification | Accepted cleanly without error |
| `$/setTrace` | Notification | Accepted without error |
| `workspace/didChangeConfiguration` | Notification | Updates the lean 8-knob `Server.Config` at runtime (top-level or nested `"zls"`, supporting `null`/`""` reset); restarts BSP only when build parameters genuinely changed, refreshes toolchain env on `zig_exe_path` change, and clears stale compiler diagnostics when BSP-on-save is disabled |
| `workspace/didChangeWatchedFiles` | Notification | Delegates external file changes (`created`/`changed`/`deleted`) to `Workspace.handleWatchedFileChange`, refreshes all unique modified `build.zig`/`build.zig.zon` roots in a batch, and removes deleted `build.zig` roots/diagnostics cleanly |
| `textDocument/didOpen` | Notification | Opens document in `Workspace`, ensures its subproject build graph is warmed, and publishes diagnostics (in push mode) |
| `textDocument/didChange` | Notification | Rejects malformed incremental `range`, applies single-edit UTF-16 range changes in-place (zero allocations when capacity suffices) via `LineIndex.applyEdit`, skips re-indexing if length+`Wyhash` is unchanged, publishes updated diagnostics (in push mode) |
| `textDocument/didSave` | Notification | Runs incremental BSP check against the nearest subproject `build.zig` session (non-blocking coalesced background worker in stdio mode; auto-restarting on `build.zig`/`build.zig.zon` save or pipe error), deduplicates diagnostics, updates per-`build_root` module graphs atomically, increments `bsp_gen`, and republishes diagnostics across open documents |
| `textDocument/didClose` | Notification | Marks document closed in `Workspace`, reverts unsaved edits by reloading from disk (or evicts nonexistent files), and clears push diagnostics |

Protocol guards (`Server.Lifecycle` state machine): requests before `initialize` or between `initialize` and `initialized` fail with `-32002` (`server_not_initialized`); duplicate `initialize`, duplicate `shutdown`, and requests after `shutdown` fail with `-32600` (`invalid_request`).

## 3. Supported LSP Feature Matrix (27 Feature Request Methods)

All 27 feature request methods below (39 total LSP methods including the 12 lifecycle/notification methods above) are advertised in `Server.handleInitialize` and dispatched in `Server.dispatch`:

| LSP Method | Capability / Trigger | Semantic Depth & Behavior |
| --- | --- | --- |
| `textDocument/hover` | `hoverProvider: true` | Displays formatted Zig declaration signature, compact field/variant preview (up to 8 entries + `// ... +N more`) for `struct`/`enum`/`union`, resolved type summary (incl. instantiated generics, `std.MultiArrayList(T)`, `@typeInfo` unwrapping, & `anytype`), host-target memory layout `*Layout*: size = N, align = A[, padding = P]` (`Workspace.computeTypeLayout` — exact ABI for `extern struct`/`packed struct` & NPO optionals, `(auto estimate)` for `auto` structs), evaluated comptime `*Value*` (`evalDeclComptimeValue`), preceding `///` doc comments, or Zig 0.17 `std.zig.BuiltinFn.list` parameter info; supports identifiers, dot chains, `.enum_tag` / `error.<Name>` literals, `.zon` fields, and `@import("...")` |
| `textDocument/definition` | `definitionProvider: true` | Jumps to declaration token across local scopes, instantiated generic container members, `std.MultiArrayList(T)` fields/slices, `.enum_tag` and `error.<Name>` literals (incl. merged error sets), `.zon` fields (`@import("build.zig.zon").version`), relative `.zig`/`.zon` imports, `std`, `builtin`, `build.zig` dependencies, and BSP-discovered scoped, `in_memory`, & `.generated` modules |
| `textDocument/declaration` | `declarationProvider: true` | Resolves declaration location (aliases `definition`, supporting editor `gD` bindings) |
| `textDocument/typeDefinition` | `typeDefinitionProvider: true` | Resolves the underlying type declaration of the symbol under cursor (`Workspace.resolveTypeDefinitionAt`), including instantiated generic constructors |
| `textDocument/diagnostic` | `diagnosticProvider` (`interFileDependencies: true`, `workspaceDiagnostics: false`) | Pull diagnostics returning `DocumentDiagnosticReport` (`kind: "full"` or `"unchanged"` based on `resultId = "{doc.revision}:{bsp_gen}"`), tagging unused ZIR diagnostics with `DiagnosticTag.unnecessary` |
| `textDocument/completion` | `completionProvider` (`triggerCharacters: [".", "@", "\""]`, `resolveProvider: true`) | Context-aware with `sortText` ranking (`0_`..`4_`): (1) `@import("...")` prioritizing per-module scoped BSP edges + `build.zig` deps, `std`, `builtin`, and sibling `.zig`/`.zon` files; (2) Zig 0.17 `@builtin` names (`@name($1)$0` snippets); (3) struct literal `.field = ` completion across typed/anonymous/function-param (`foo(.{ .| })`) and generic type-arg (`std.mem.zeroInit(T, .{ .| })`) contexts (required fields `0_`, defaulted `1_`, already-assigned filtered); (4) `error.<Name>` completion in `return error.|` and pruned `switch (err) { error.| }` (with incomplete-AST `catch |err|` / `else |err|` fallback); (5) dot-chain container members with snippet placeholders (`fn(${1:arg})$0` skipping `self`, never auto-inserting `($1)` on function-pointer values) + 9 postfix snippets (`.try`, `.orelse`, `.catch`, `.if`, `.while`, `.switch`, `.&`, `.*`, `.?`, ranked `2_`, gated on `snippetSupport` + `findDotReceiverSpan`); (6) pruned `switch` & contextual `.enum_tag` literals; (7) lexical scope symbols before primitives & keywords. Lists `> 16` items defer doc-comment loading to `completionItem/resolve` |
| `completionItem/resolve` | `completionProvider.resolveProvider: true` | Lazily loads `extractDocComment` documentation for selected completion items via `(docId, declIndex, docRevision)` `data`, rejecting stale items if the document was edited |
| `textDocument/signatureHelp` | `signatureHelpProvider` (`triggerCharacters: ["(", ","]`) | Shows function/method signature, doc comment, parameter list, and `activeParameter` index (accounting for method `self` offset via `resolveCallSiteAt` + `getFnSignatureInfo`), plus `@builtin` fallback |
| `textDocument/inlayHint` | `inlayHintProvider: true` | Displays clickable LSP 3.17 `InlayHintLabelPart` type hints (with `location` jump-to-type and UTF-8-safe `> 48`-byte truncation with `…`) for unannotated local `const`/`var` declarations (suppressing redundant hints on explicit struct inits, `@as(...)`, `@import(...)`, and obvious literals), capture variable types (`|v: T|`), and concise call-site parameter hints — skipping `// zig fmt: off` … `// zig fmt: on` regions and honoring `Server.Config` toggles |
| `textDocument/documentHighlight` | `documentHighlightProvider: true` | Highlights all scope-verified occurrences of the symbol under cursor within the current document with `read` / `write` kinds |
| `textDocument/foldingRange` | `foldingRangeProvider: true` | Folds containers, functions, `test` blocks, code blocks, `switch` expressions, multi-line initializers, and contiguous `//`/`///`/`//!` comment blocks |
| `textDocument/selectionRange` | `selectionRangeProvider: true` | AST-guided smart expand/shrink selection hierarchy (`token -> expr/stmt -> block -> fn -> container -> file root`) |
| `textDocument/documentLink` | `documentLinkProvider` (`resolveProvider: false`) | Emits clickable `file://` target links on `@embedFile("...")` string literals and `.zon` `.path = "..."` entries (`@import("...")` navigation is handled by `textDocument/definition`) |
| `textDocument/codeLens` | `codeLensProvider` (`resolveProvider: false`) | Emits runnable `▶ Run Test (BSP)` CodeLens items on `test "..."` declarations wired to `zls.runTest` |
| `workspace/executeCommand` | `executeCommandProvider` (`commands: ["zls.runTest", "zls.runCheck"]`) | Executes `zls.runTest` or `zls.runCheck` via persistent Zig 0.17 BSP `PersistentSession` and republishes fresh diagnostics across all open documents |
| `textDocument/codeAction` | `codeActionProvider` (`codeActionKinds: ["quickfix", "refactor.rewrite", "source.fixAll", "source.organizeImports"]`) | Actionable fixes & refactors (`codeAction` with `CodeActionContext`, strictly enforcing `.`-boundary `only_kinds` filtering and skipping unrequested work): (1) ZIR unused local/param/capture → `_ = <name>;`, unmutated `var` → `const`, and BSP `"pointless discard"` removal (statement-scoped when sharing a line); (2) Fill missing `switch` cases for `enum`, tagged `union` (`\|payload\|`), and `error` sets (`error.<Name> => {},`); (3) Fill missing required struct literal fields; (4) `Create method '<name>' on <Container>` stub generation (deduplicating parameter names); (5) `Import '<Name>' from '<specifier>'` auto-import; (6) `Unnest '<Name>'` extracting multi-segment chains with local-shadowing protection (`refactor.rewrite`); (7) comment- & `//!`-safe deduplicating `source.organizeImports`; (8) `source.fixAll` combining non-overlapping safe quickfixes |
| `textDocument/prepareRename` | `renameProvider: { prepareProvider: true }` | Validates the identifier under cursor (rejecting primitives, `_`, and stdlib declarations) and returns its exact editable range (or `null` if non-renameable) |
| `textDocument/rename` | `renameProvider: { prepareProvider: true }` | Validates Zig identifier syntax (`isValidZigIdent`, rejecting keywords, `_`, and stdlib declarations) and returns a multi-file `WorkspaceEdit` from scope-verified `references` across the indexed workspace |
| `textDocument/references` | `referencesProvider: true` | Scope-verified token scan across indexed workspace documents (`includeDeclaration` honored); restricts non-`pub` declarations to their defining file |
| `textDocument/prepareCallHierarchy` | `callHierarchyProvider: true` | Resolves the function declaration under cursor into a `CallHierarchyItem` |
| `callHierarchy/incomingCalls` | `callHierarchyProvider: true` | Finds all workspace-wide callers referencing the target function |
| `callHierarchy/outgoingCalls` | `callHierarchyProvider: true` | Lists all functions invoked within the target function's body across the workspace |
| `textDocument/documentSymbol` | `documentSymbolProvider: true` | Hierarchical `DocumentSymbol` outline for `.zig` containers (`struct`/`enum`/`union`/`opaque`), functions, fields, variables, constants, and `test` blocks, plus nested `.zon` struct-init fields |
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
- **Generic type-parameter instantiation (`TypeEnv`) & `std.MultiArrayList(T)`**: Stack-allocated `[8]Binding` environments interned per workspace revision (`TypeEnvId`) bind formal `comptime T: type` and comptime values across AST and dot-chain calls (incl. method-call `self` offset), handling delegating generic constructors and generic type-arg functions (verified against live Zig 0.17.1 stdlib: `std.ArrayList(User)` → `list.items[0].name`, `list.last().?.age`, `list.lastPtr().?.name`; `std.StringHashMapUnmanaged(Config)` → `map.get("k").?.port`, `map.getEntry("k").?.value_ptr.*.port`; `std.MultiArrayList(User)` → `.items(.name)`, `.slice().items(.name)`, `.get(i)`, `.pop()`; `std.mem.zeroInit(User, .{...})`, `std.mem.zeroes(User)`, `allocator.create(User)` / `alloc(User, n)`).
- **Type layout calculator (`computeTypeLayout`)**: Computes host-target (`@sizeOf(usize)` / `@alignOf(usize)`) size, alignment, and internal+trailing padding for primitives, pointers, slices, `[N]T` arrays, optionals (incl. null-pointer optimization `?*T`), enums, exact `extern struct` ABI layout, bit-packed `packed struct`, alignment-sorted `auto` struct estimates (`is_exact = false`), and unions with cycle/depth safety.
- **Bounded comptime evaluator & Zig 0.17 SoA `@typeInfo` reflection**: Step- and depth-capped `evalComptimeValue` / `evalDeclComptimeValue` evaluates `bool`/`int`/`null`/type equality, arithmetic, `@divCeil`, `@hasDecl` (Zig 0.17 `pub`-only semantics), `@hasField`, and `comptime if`/`switch` branch selection; resolves `@FieldType(T, "field")`, `@backingInt`, `@fromBackingInt`, `@splat`, `@TypeOf` chains, `@Struct`/`@Enum`/`@Union`, `std.meta.Child(T)` / `Elem(T)` / `Tag(T)` / `BackingInt(T)`, and fixed-pattern Zig 0.17 SoA `@typeInfo` unwrapping (`.pointer.child`, `.array.child`, `.optional.child`, `.error_union.payload`, `.@"enum".tag_type`, `.@"union".tag_type`, `.@"struct".field_types[i]`, `.@"union".field_types[i]`).
- **Error sets & `.zon` indexing**: Indexes `error_set_decl` (`ScopeKind.error_set`) and merged `A || B` error sets (`resolveErrorSetForReturn`, error-set `SwitchContext`, incomplete-AST `catch |err|`/`else |err|` fallback, `error.<Name>` go-to-definition), plus `.zon` top-level and nested struct-init fields for `@import("build.zig.zon").version` resolution and `.zon` `documentSymbols`.
- **Call-site `anytype` heuristic inference**: Revision-cached, cycle-safe (`anytype_cache`) bounded call-site scanner infers unannotated `anytype` parameters from intra-file and `pub` cross-file call sites (value, `&ptr`, and method receiver calls).
- **Containers, captures, struct inits & `switch` introspection**: `struct`, `enum` (incl. bare tags), `union` (incl. payload-less tags & tagged unions), `opaque`, `@This()`, chained member accesses (`a.b.c`), postfix dot chains (`xs[i].`, `p.*.`, `opt.?.`, `@constCast(p).`), capture types (`if`/`while`/`for`/`switch`/`catch` including `|*v|`), contextual `.enum_tag` resolution (`resolveExpectedEnumContainer`), stack-allocated `StructInitContext` (`resolveExpectedStructInit` incl. function-param and generic `comptime T` + `anytype` call sites), and `SwitchContext` (`resolveSwitchContext`).
- **Safety & scaling bounds**: Open-addressed `decl_hash_table` for large scopes (`decls_len > 16`), sorted `scope_children` descent (`O(depth * log(branch))`), revision-scoped memoization (`expr_cache`, `anytype_cache`, `TypeEnv` intern pool), and strict recursion/step caps (`depth < 16`).

## 6. Explicit Current Limits

- **Bounded comptime subset**: `evalComptimeValue` intentionally supports a bounded, pure subset of `comptime` (boolean/int/type comparisons, `@hasDecl`/`@hasField`, `comptime if`/`switch`, and standard reflection builtins) rather than executing arbitrary loops or heap-mutating `comptime` code. Ground-truth type checking comes from `zig.bsp`.
- **Workspace scan cap**: Automatic startup indexing (`indexWorkspaceDir(root, 512)`) caps initial background scanning at 512 `.zig` files (skipping cache/VCS/build directories); additional files outside that initial scan are loaded lazily on open or `@import`.
- **No partial/range formatting**: `textDocument/rangeFormatting` is not implemented; use full-document `textDocument/formatting`.
- **Single-line semantic tokens**: Multi-line tokens (such as multi-line string literals spanning `\n`) are skipped during semantic token encoding to conform to LSP's single-line token requirement.
- **No semantic token delta or workspace pull diagnostics**: `textDocument/semanticTokens/full`, `textDocument/semanticTokens/range`, and document-level `textDocument/diagnostic` are implemented; `textDocument/semanticTokens/full/delta` and `workspace/diagnostic` are not.
