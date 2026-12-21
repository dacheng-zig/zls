//! Internal leaf module: Document Store, Incremental `LineIndex`, DOD `DocumentIndex`,
//! Cross-File Module Graph, Revision-Scoped Caches, and Pure AST/Token Utilities.
//!
//! Strict acyclic leaf: imports ONLY `std` and `../uri.zig` (zero JSON-RPC / Transport deps).

const std = @import("std");
const Ast = std.zig.Ast;
const Zir = std.zig.Zir;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const uri_mod = @import("../uri.zig");

const Store = @This();

pub const max_resolve_depth: u8 = 24;

/// Host-target ABI size / alignment / padding summary for hover tooltips (`#1677`).
pub const TypeLayout = struct {
    size: u64,
    alignment: u64,
    padding: u64,
    is_exact: bool,
};

pub const ComptimeValue = union(enum) {
    unknown,
    bool_val: bool,
    int_val: i64,
    null_val,
    type_val: ResolvedType,
    struct_lit: StructLiteralRef,
};

pub const ErrorSetEntry = struct {
    name: []const u8,
    symbol: ?SymbolRef = null,
};

pub const ErrorSetResult = struct {
    /// Fixed-size inline list of distinct error names (and declaring symbols) in the resolved set.
    entries_buf: [128]ErrorSetEntry = undefined,
    names_len: u8 = 0,
    /// True when backed by an explicit `error{ ... }` scope (including empty `error{}`).
    has_set: bool = false,

    pub fn entries(self: *const ErrorSetResult) []const ErrorSetEntry {
        return self.entries_buf[0..self.names_len];
    }

    pub fn contains(self: *const ErrorSetResult, name: []const u8) bool {
        for (self.entries_buf[0..self.names_len]) |e| {
            if (std.mem.eql(u8, e.name, name)) return true;
        }
        return false;
    }

    pub fn findSymbol(self: *const ErrorSetResult, name: []const u8) ?SymbolRef {
        for (self.entries_buf[0..self.names_len]) |e| {
            if (std.mem.eql(u8, e.name, name)) return e.symbol;
        }
        return null;
    }

    pub fn addEntry(self: *ErrorSetResult, name: []const u8, symbol: ?SymbolRef) void {
        for (self.entries_buf[0..self.names_len]) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                if (e.symbol == null and symbol != null) e.symbol = symbol;
                return;
            }
        }
        if (self.names_len < self.entries_buf.len) {
            self.entries_buf[self.names_len] = .{ .name = name, .symbol = symbol };
            self.names_len += 1;
        }
    }

    pub fn addName(self: *ErrorSetResult, name: []const u8) void {
        self.addEntry(name, null);
    }
};

pub const TokenRange = struct {
    start: Ast.TokenIndex,
    end: Ast.TokenIndex,
};

pub const CursorTarget = union(enum) {
    decl: SymbolRef,
    file_root: DocId,
};

pub const ByteSpan = struct {
    start: u32,
    end: u32,
};

pub const StructInitContext = struct {
    container: ContainerTarget,
    /// Byte offset of the opening `{` of the struct initializer.
    lbrace_offset: u32,
    /// Byte offset immediately before the closing `}` (ideal insertion point for missing fields).
    insert_offset: u32,
    /// Fixed-size inline list of already-assigned field names at depth 0 (zero heap allocations).
    assigned_buf: [64][]const u8 = undefined,
    assigned_len: u8 = 0,
    has_trailing_comma: bool = false,
    is_empty: bool = true,
    /// True when cursor sits in field-name position (after `{`, `,`, or leading `.`), false after `=`.
    in_field_name_pos: bool = false,

    pub fn isFieldAssigned(self: *const StructInitContext, field_name: []const u8) bool {
        for (self.assigned_buf[0..self.assigned_len]) |f| {
            if (std.mem.eql(u8, f, field_name)) return true;
        }
        return false;
    }

    pub fn recordAssigned(self: *StructInitContext, field_name: []const u8) void {
        if (self.isFieldAssigned(field_name)) return;
        if (self.assigned_len < self.assigned_buf.len) {
            self.assigned_buf[self.assigned_len] = field_name;
            self.assigned_len += 1;
        }
    }
};

pub const SwitchTarget = union(enum) {
    @"enum": ContainerTarget,
    tagged_union: ContainerTarget,
    error_set: ErrorSetResult,
};

pub const SwitchContext = struct {
    target: SwitchTarget,
    /// Byte offset of the opening `{` of the `switch (...) { ... }` block.
    lbrace_offset: u32,
    /// Byte offset immediately before the closing `}` (insertion point for missing arms).
    insert_offset: u32,
    /// Fixed-size inline list of already-covered `.tag` names at depth 0 (zero heap allocations).
    covered_buf: [128][]const u8 = undefined,
    covered_len: u8 = 0,
    has_else: bool = false,
    has_trailing_comma: bool = false,
    is_empty: bool = true,
    /// True when cursor sits at depth 0 on the LHS pattern side of a switch arm (for pruned `.tag` completion).
    in_case_pattern: bool = false,

    pub fn isTagCovered(self: *const SwitchContext, tag_name: []const u8) bool {
        for (self.covered_buf[0..self.covered_len]) |t| {
            if (std.mem.eql(u8, t, tag_name)) return true;
        }
        return false;
    }

    pub fn recordCovered(self: *SwitchContext, tag_name: []const u8) void {
        if (self.isTagCovered(tag_name)) return;
        if (self.covered_len < self.covered_buf.len) {
            self.covered_buf[self.covered_len] = tag_name;
            self.covered_len += 1;
        }
    }
};

pub const SwitchTokens = struct {
    lparen: Ast.TokenIndex,
    rparen: Ast.TokenIndex,
    lbrace: Ast.TokenIndex,
};

pub const ParamInfo = struct {
    name: ?[]const u8,
    type_text: []const u8,
    is_comptime: bool = false,
};

pub const FnSignatureInfo = struct {
    doc_id: DocId,
    decl_index: DeclIndex,
    /// Single-line normalized function prototype (e.g. `pub fn add(a: i32, b: i32) i32`).
    label: []const u8,
    params: []ParamInfo,
    /// True if invoked as a method (`obj.method(...)`) where param 0 is the receiver.
    is_method_call: bool = false,
};

pub const CallSiteInfo = struct {
    callee: SymbolRef,
    /// 0-based argument index at the cursor (before method-receiver offset).
    active_arg: u32,
    /// True when invoked on a value instance (`obj.method(...)`), false for free/namespace calls.
    is_method_call: bool,
    /// Byte offset of the opening `(` token.
    lparen_offset: u32,
};

pub const BuiltinCallSite = struct {
    name: []const u8,
    active_arg: u32,
};

pub const DotReceiverKind = enum {
    none,
    value,
    namespace_or_type,
};

pub const DotReceiverInfo = struct {
    kind: DotReceiverKind = .none,
    target: ?ContainerTarget = null,
};

pub const ResolvedCallee = struct {
    sym: SymbolRef,
    is_method_call: bool,
};

pub const WarmQueryBenchStats = struct {
    queries_run: usize,
    resolved_count: usize,
    cache_entries: usize,
};

pub const ZirDiagnostic = struct {
    range: uri_mod.Range,
    message: []const u8,
};

pub const ImportCandidateKind = enum(u8) {
    scoped_module,
    named_module,
    stdlib,
    sibling_file,
    sibling_dir,
};

pub const ImportCandidate = struct {
    label: []const u8,
    detail: []const u8,
    kind: ImportCandidateKind,
};

pub const DocId = enum(u32) {
    _,
};

pub const ScopeIndex = enum(u32) {
    root = 0,
    _,

    pub fn toOptional(s: ScopeIndex) OptionalScope {
        return @fromBackingInt(@backingInt(s));
    }
};

pub const OptionalScope = enum(u32) {
    root = 0,
    none = std.math.maxInt(u32),
    _,

    pub fn unwrap(s: OptionalScope) ?ScopeIndex {
        return if (s == .none) null else @fromBackingInt(@backingInt(s));
    }
};

pub const DeclIndex = enum(u32) {
    _,
};

pub const ScopeKind = enum(u8) {
    file_root,
    container_struct,
    container_enum,
    container_union,
    container_opaque,
    error_set,
    function,
    block,
    test_decl,
};

pub const Scope = struct {
    parent: OptionalScope,
    kind: ScopeKind,
    start_byte: u32,
    end_byte: u32,
    node: Ast.Node.OptionalIndex,
    /// Range into `DocumentIndex.decls` owned directly by this scope.
    decls_start: u32 = 0,
    decls_len: u32 = 0,
    /// Range into `DocumentIndex.scope_children` sorted by `start_byte`.
    children_start: u32 = 0,
    children_len: u32 = 0,
    /// Offset into `DocumentIndex.decl_hash_table` (used only when `hash_mask != 0`).
    hash_start: u32 = 0,
    /// Power-of-two bucket count minus 1 (`cap - 1`), or `0` for small scopes using linear scan.
    hash_mask: u32 = 0,
};

pub const DeclKind = enum(u8) {
    variable,
    constant,
    function,
    parameter,
    container_field,
    enum_field,
    capture,
    type_struct,
    type_enum,
    type_union,
    type_opaque,
    import_alias,
    test_block,
    comptime_block,

    /// Whether declarations of this kind participate in Zig lexical/container name lookup.
    /// `test` / decltest (`test Foo {}`) and `comptime { ... }` blocks exist in the AST for
    /// outline, codeLens, and call hierarchy, but are never addressable members or identifiers.
    pub fn isLookupable(self: DeclKind) bool {
        return self != .test_block and self != .comptime_block;
    }
};

pub const CaptureKind = enum(u8) {
    none = 0,
    /// `if (cond) |v|` or `while (cond) |v|`
    payload_unwrap,
    /// `if (cond) |*v|` or `while (cond) |*v|`
    payload_unwrap_ptr,
    /// `for (input) |item|`
    for_elem,
    /// `for (input) |*item|`
    for_elem_ptr,
    /// `switch (cond) { .tag => |payload| }`
    switch_payload,
    /// `switch (cond) { .tag => |*payload| }`
    switch_payload_ptr,
    /// `catch |err|`, `if (eu) |_| ... else |err|`, `while (eu) |_| ... else |err|`
    error_capture,
};

pub const Decl = struct {
    name: []const u8,
    kind: DeclKind,
    is_pub: bool,
    capture_kind: CaptureKind = .none,
    scope: ScopeIndex,
    /// Scope introduced by this decl (e.g. struct/enum/union/fn body).
    body_scope: OptionalScope = .none,
    node: Ast.Node.Index,
    name_token: Ast.TokenIndex,
    type_node: Ast.Node.OptionalIndex = .none,
    init_node: Ast.Node.OptionalIndex = .none,
};

pub const ImportRef = struct {
    specifier: []const u8,
    token: Ast.TokenIndex,
};

pub const DocumentIndex = struct {
    scopes: []Scope = &.{},
    decls: []Decl = &.{},
    imports: []ImportRef = &.{},
    /// Flat child-scope index list ordered by `start_byte` per parent scope.
    scope_children: []ScopeIndex = &.{},
    /// Open-addressed name -> DeclIndex hash buckets for large scopes (`decls_len > hash_threshold`).
    decl_hash_table: []u32 = &.{},
    /// True when every scope's children are disjoint and contained within their parent.
    scopes_strictly_nested: bool = true,

    pub const hash_threshold: u32 = 16;
    const empty_hash_slot: u32 = std.math.maxInt(u32);

    pub fn deinit(self: *DocumentIndex, gpa: Allocator) void {
        gpa.free(self.scopes);
        gpa.free(self.decls);
        gpa.free(self.imports);
        gpa.free(self.scope_children);
        gpa.free(self.decl_hash_table);
        self.* = .{};
    }

    pub fn scopeDecls(self: *const DocumentIndex, idx: ScopeIndex) []const Decl {
        const s = self.scopes[@backingInt(idx)];
        return self.decls[s.decls_start..][0..s.decls_len];
    }
};

pub const LineIndex = struct {
    /// Byte offset of the start of each line (`line_starts[0] == 0`).
    line_starts: []u32 = &.{},
    /// Allocated backing capacity for `line_starts.ptr` to support low-churn incremental edits.
    capacity: usize = 0,

    pub fn build(gpa: Allocator, source: []const u8) !LineIndex {
        var starts: std.ArrayList(u32) = .empty;
        errdefer starts.deinit(gpa);
        try starts.append(gpa, 0);
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, source, i, '\n')) |nl| {
            try starts.append(gpa, @intCast(nl + 1));
            i = nl + 1;
        }
        return .{
            .line_starts = starts.items,
            .capacity = starts.capacity,
        };
    }

    pub fn clone(self: LineIndex, gpa: Allocator) !LineIndex {
        if (self.line_starts.len == 0) return .{};
        const dup = try gpa.dupe(u32, self.line_starts);
        return .{
            .line_starts = dup,
            .capacity = dup.len,
        };
    }

    pub fn deinit(self: *LineIndex, gpa: Allocator) void {
        if (self.capacity > 0) {
            gpa.free(self.line_starts.ptr[0..self.capacity]);
        } else if (self.line_starts.len > 0) {
            gpa.free(self.line_starts);
        }
        self.* = .{};
    }

    /// Incrementally updates `line_starts` for replacing `[edit_start, edit_end)` with `inserted_text`.
    /// Single-line edits perform zero allocations and only shift trailing line offsets.
    pub fn applyEdit(
        self: *LineIndex,
        gpa: Allocator,
        edit_start: u32,
        raw_edit_end: u32,
        inserted_text: []const u8,
    ) !void {
        const edit_end = @max(edit_start, raw_edit_end);
        if (self.line_starts.len == 0) {
            self.deinit(gpa);
            var list: std.ArrayList(u32) = .empty;
            errdefer list.deinit(gpa);
            try list.append(gpa, 0);
            var pos: usize = 0;
            while (std.mem.findScalarPos(u8, inserted_text, pos, '\n')) |nl| {
                try list.append(gpa, edit_start + @as(u32, @intCast(nl + 1)));
                pos = nl + 1;
            }
            self.line_starts = list.items;
            self.capacity = list.capacity;
            return;
        }

        var list: std.ArrayList(u32) = .empty;
        list.items = self.line_starts;
        list.capacity = if (self.capacity > 0) self.capacity else self.line_starts.len;
        defer {
            self.line_starts = list.items;
            self.capacity = list.capacity;
        }

        const first_removed = upperBoundU32(list.items, 1, edit_start);
        const first_kept_after = upperBoundU32(list.items, first_removed, edit_end);
        const removed_count = first_kept_after - first_removed;

        var stack_new: [32]u32 = undefined;
        var heap_new: std.ArrayList(u32) = .empty;
        defer heap_new.deinit(gpa);
        var stack_len: usize = 0;
        var use_heap = false;

        var scan: usize = 0;
        while (std.mem.findScalarPos(u8, inserted_text, scan, '\n')) |nl| {
            const new_start = edit_start + @as(u32, @intCast(nl + 1));
            if (!use_heap and stack_len < stack_new.len) {
                stack_new[stack_len] = new_start;
                stack_len += 1;
            } else {
                if (!use_heap) {
                    try heap_new.appendSlice(gpa, stack_new[0..stack_len]);
                    use_heap = true;
                }
                try heap_new.append(gpa, new_start);
            }
            scan = nl + 1;
        }
        const inserted_starts: []const u32 = if (use_heap) heap_new.items else stack_new[0..stack_len];

        const delta: i64 = @as(i64, @intCast(inserted_text.len)) - @as(i64, @intCast(edit_end - edit_start));
        const tail_len = list.items.len - first_kept_after;
        const new_len = list.items.len - removed_count + inserted_starts.len;

        if (new_len > list.items.len) {
            try list.ensureTotalCapacity(gpa, new_len);
            list.items.len = new_len;
        }

        const new_tail_start = first_removed + inserted_starts.len;
        if (tail_len > 0) {
            if (new_tail_start < first_kept_after) {
                std.mem.copyForwards(u32, list.items[new_tail_start..][0..tail_len], list.items[first_kept_after..][0..tail_len]);
            } else if (new_tail_start > first_kept_after) {
                std.mem.copyBackwards(u32, list.items[new_tail_start..][0..tail_len], list.items[first_kept_after..][0..tail_len]);
            }
            if (delta != 0) {
                for (list.items[new_tail_start..][0..tail_len]) |*entry| {
                    entry.* = @intCast(@as(i64, entry.*) + delta);
                }
            }
        }

        if (inserted_starts.len > 0) {
            @memcpy(list.items[first_removed..][0..inserted_starts.len], inserted_starts);
        }
        list.items.len = new_len;
    }

    pub fn lineCount(self: LineIndex) u32 {
        return @intCast(self.line_starts.len);
    }

    pub fn byteOffsetToPosition(self: LineIndex, source: []const u8, raw_offset: u32) uri_mod.Position {
        if (self.line_starts.len == 0) return .{ .line = 0, .character = 0 };
        const offset: u32 = @min(raw_offset, @as(u32, @intCast(source.len)));

        // Binary search for largest line_start <= offset.
        var lo: usize = 0;
        var hi: usize = self.line_starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.line_starts[mid] <= offset) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        const line_start = self.line_starts[lo];
        var effective_end = offset;
        // Keep CRLF round-tripping consistent with `positionToByteOffset` (which strips `\r` before `\n`).
        if (effective_end > line_start and source[effective_end - 1] == '\r' and
            effective_end < source.len and source[effective_end] == '\n')
        {
            effective_end -= 1;
        }
        const line_slice = source[line_start..effective_end];
        return .{
            .line = @intCast(lo),
            .character = utf8ToUtf16Len(line_slice),
        };
    }

    pub fn positionToByteOffset(self: LineIndex, source: []const u8, pos: uri_mod.Position) u32 {
        if (self.line_starts.len == 0) return 0;
        if (pos.line >= self.line_starts.len) return @intCast(source.len);
        const start = self.line_starts[pos.line];
        const end: u32 = if (pos.line + 1 < self.line_starts.len)
            self.line_starts[pos.line + 1]
        else
            @intCast(source.len);

        var line_end = end;
        if (line_end > start and source[line_end - 1] == '\n') line_end -= 1;
        if (line_end > start and source[line_end - 1] == '\r') line_end -= 1;

        const slice = source[start..line_end];
        // ASCII fast-path: if prefix up to `pos.character` is pure ASCII, byte offset == UTF-16 column.
        const ascii_limit = @min(@as(usize, pos.character), slice.len);
        var idx: usize = 0;
        while (idx < ascii_limit and slice[idx] < 0x80) : (idx += 1) {}
        if (idx == ascii_limit) {
            return start + @as(u32, @intCast(idx));
        }

        var utf16_col: u32 = @intCast(idx);
        while (idx < slice.len and utf16_col < pos.character) {
            if (slice[idx] < 0x80) {
                utf16_col += 1;
                idx += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(slice[idx]) catch {
                // Malformed UTF-8 lead byte: advance by 1 byte so subsequent valid bytes are not eaten.
                utf16_col += 1;
                idx += 1;
                continue;
            };
            if (idx + len > slice.len) {
                utf16_col += 1;
                idx += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(slice[idx..][0..len]) catch {
                utf16_col += 1;
                idx += 1;
                continue;
            };
            const units: u32 = if (cp > 0xFFFF) 2 else 1;
            // Clamp mid-surrogate cursor to the codepoint start boundary instead of overshooting.
            if (utf16_col + units > pos.character) break;
            utf16_col += units;
            idx += len;
        }
        return start + @as(u32, @intCast(idx));
    }

    /// Converts a 0-based UTF-8 byte column on `line` (as emitted by Zig's `ErrorBundle`)
    /// into an LSP 0-based UTF-16 code-unit column, clamping safely to the line end.
    pub fn utf8ColToUtf16(self: LineIndex, source: []const u8, line: u32, byte_col: u32) u32 {
        if (self.line_starts.len == 0 or line >= self.line_starts.len) return byte_col;
        const start = self.line_starts[line];
        const end: u32 = if (line + 1 < self.line_starts.len)
            self.line_starts[line + 1]
        else
            @intCast(source.len);
        var line_end = end;
        if (line_end > start and source[line_end - 1] == '\n') line_end -= 1;
        if (line_end > start and source[line_end - 1] == '\r') line_end -= 1;
        const clamped_len = @min(@as(usize, byte_col), @as(usize, line_end - start));
        return utf8ToUtf16Len(source[start .. start + clamped_len]);
    }
};

fn upperBoundU32(slice: []const u32, start_idx: usize, target: u32) usize {
    var lo: usize = start_idx;
    var hi: usize = slice.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (slice[mid] <= target) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

pub fn utf8ToUtf16Len(bytes: []const u8) u32 {
    // Fast path for ASCII (99%+ of Zig source lines).
    var all_ascii = true;
    for (bytes) |b| {
        if (b >= 0x80) {
            all_ascii = false;
            break;
        }
    }
    if (all_ascii) return @intCast(bytes.len);

    var units: u32 = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] < 0x80) {
            units += 1;
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            units += 1;
            i += 1;
            continue;
        };
        if (i + len > bytes.len) {
            units += 1;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch {
            units += 1;
            i += 1;
            continue;
        };
        units += if (cp > 0xFFFF) 2 else 1;
        i += len;
    }
    return units;
}

pub const TextChange = struct {
    range: ?uri_mod.Range = null,
    text: []const u8,
};

pub const ZirState = union(enum) {
    uncomputed,
    skipped,
    ready: Zir,
};

pub const max_document_bytes: usize = 64 * 1024 * 1024;

pub const Document = struct {
    id: DocId,
    uri: []u8,
    path: []u8,
    source: [:0]u8,
    source_cap: usize = 0,
    version: ?i64 = null,
    is_open: bool = false,
    is_deleted: bool = false,
    content_hash: u64 = 0,
    revision: u64 = 1,

    line_index: LineIndex = .{},
    tree: ?Ast = null,
    index: ?DocumentIndex = null,
    zir: ZirState = .uncomputed,

    pub fn deinit(self: *Document, gpa: Allocator) void {
        self.invalidateDerived(gpa);
        self.line_index.deinit(gpa);
        gpa.free(self.uri);
        gpa.free(self.path);
        freeDocSource(gpa, self);
    }

    pub fn invalidateDerived(self: *Document, gpa: Allocator) void {
        switch (self.zir) {
            .ready => |*z| z.deinit(gpa),
            .uncomputed, .skipped => {},
        }
        self.zir = .uncomputed;
        if (self.index) |*idx| {
            idx.deinit(gpa);
            self.index = null;
        }
        if (self.tree) |*t| {
            t.deinit(gpa);
            self.tree = null;
        }
    }

    pub fn tokenRange(self: *const Document, token: Ast.TokenIndex) uri_mod.Range {
        const tree = &self.tree.?;
        const start = tree.tokenStart(token);
        const slice = tree.tokenSlice(token);
        const end = start + @as(u32, @intCast(slice.len));
        return .{
            .start = self.line_index.byteOffsetToPosition(self.source, start),
            .end = self.line_index.byteOffsetToPosition(self.source, end),
        };
    }

    pub fn nodeRange(self: *const Document, node: Ast.Node.Index) uri_mod.Range {
        const tree = &self.tree.?;
        const first_tok = tree.firstToken(node);
        const last_tok = tree.lastToken(node);
        const start = tree.tokenStart(first_tok);
        const last_start = tree.tokenStart(last_tok);
        const last_slice = tree.tokenSlice(last_tok);
        const end = last_start + @as(u32, @intCast(last_slice.len));
        return .{
            .start = self.line_index.byteOffsetToPosition(self.source, start),
            .end = self.line_index.byteOffsetToPosition(self.source, end),
        };
    }

    pub fn byteRange(self: *const Document, start: u32, end: u32) uri_mod.Range {
        return .{
            .start = self.line_index.byteOffsetToPosition(self.source, start),
            .end = self.line_index.byteOffsetToPosition(self.source, end),
        };
    }

    pub fn lineByteRange(self: *const Document, line: u32) ByteSpan {
        const count = self.line_index.lineCount();
        if (line >= count) {
            const eof: u32 = @intCast(self.source.len);
            return .{ .start = eof, .end = eof };
        }
        const start = self.line_index.line_starts[line];
        const end: u32 = if (line + 1 < count)
            self.line_index.line_starts[line + 1]
        else
            @intCast(self.source.len);
        return .{ .start = start, .end = end };
    }

    pub fn lineSlice(self: *const Document, line: u32) []const u8 {
        const span = self.lineByteRange(line);
        return self.source[span.start..span.end];
    }
};

/// Generation-tagged interned handle into `Store.type_envs` (eliminates ABA stale lookups across revisions).
pub const TypeEnvId = enum(u64) {
    none = std.math.maxInt(u64),
    _,

    pub fn pack(idx: u32, gen: u32) TypeEnvId {
        return @fromBackingInt((@as(u64, gen) << 32) | @as(u64, idx));
    }

    pub fn index(self: TypeEnvId) u32 {
        return @truncate(@backingInt(self));
    }

    pub fn generation(self: TypeEnvId) u32 {
        return @truncate(@backingInt(self) >> 32);
    }
};

pub const ContainerRef = struct {
    doc_id: DocId,
    scope: ScopeIndex,
    name: ?[]const u8 = null,
    env_id: TypeEnvId = .none,

    pub fn eql(a: ContainerRef, b: ContainerRef) bool {
        return a.doc_id == b.doc_id and a.scope == b.scope and a.env_id == b.env_id;
    }
};

pub const SymbolRef = struct {
    doc_id: DocId,
    decl_index: DeclIndex,
    /// Optional generic type environment carried from an instantiated container receiver.
    env_id: TypeEnvId = .none,
};

pub const ContainerTarget = struct {
    doc_id: DocId,
    scope: ScopeIndex,
    /// Optional generic type environment bound on this container instance (e.g. `ArrayList(User)`).
    env_id: TypeEnvId = .none,
};

pub const ExpectedEnumKind = enum(u8) {
    enum_or_union,
    container_decl,
    field_enum,
    decl_enum,
};

pub const ExpectedEnumTarget = struct {
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId = .none,
    kind: ExpectedEnumKind = .enum_or_union,
};

/// Reference to an anonymous struct literal `.{ .as = User, ... }` passed as a comptime argument.
pub const StructLiteralRef = struct {
    doc_id: DocId,
    scope: ScopeIndex,
    node: Ast.Node.Index,
    env_id: TypeEnvId = .none,

    pub fn eql(a: StructLiteralRef, b: StructLiteralRef) bool {
        return a.doc_id == b.doc_id and a.scope == b.scope and a.node == b.node and a.env_id == b.env_id;
    }
};

pub const PtrKind = enum(u2) {
    single, // *T
    slice, // []T
    many, // [*]T
    c, // [*c]T
};

pub const TypeMod = union(enum) {
    ptr: struct {
        kind: PtrKind,
        is_const: bool = false,
    },
    /// `[N]T` with optional comptime-known element count (`null` = unknown/inferred length).
    array: ?u32,
    optional,
    error_union,

    pub fn eql(a: TypeMod, b: TypeMod) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .ptr => |ap| ap.kind == b.ptr.kind and ap.is_const == b.ptr.is_const,
            .array => |al| al == b.array,
            .optional, .error_union => true,
        };
    }
};

pub const ModifiedBase = union(enum) {
    primitive: []const u8,
    container: ContainerRef,

    pub fn eql(a: ModifiedBase, b: ModifiedBase) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .primitive => |ap| std.mem.eql(u8, ap, b.primitive),
            .container => |ac| ac.eql(b.container),
        };
    }
};

pub const ModifiedType = struct {
    base: ModifiedBase,
    /// Innermost-to-outermost type modifiers (`mods[mods_len - 1]` is the outermost wrapper).
    mods: [4]TypeMod = undefined,
    mods_len: u8 = 0,

    pub fn top(self: ModifiedType) TypeMod {
        return self.mods[self.mods_len - 1];
    }

    pub fn pop(self: ModifiedType) ResolvedType {
        if (self.mods_len <= 1) {
            return switch (self.base) {
                .primitive => |p| .{ .primitive = p },
                .container => |c| .{ .container = c },
            };
        }
        var copy = self;
        copy.mods_len -= 1;
        return .{ .modified = copy };
    }
};

pub const ResolvedType = union(enum) {
    unknown,
    primitive: []const u8,
    /// A container type (struct / enum / union / opaque / file root) identified by its scope.
    container: ContainerRef,
    /// A function declaration reference.
    function: SymbolRef,
    /// Zero-alloc 4-deep modifier stack over a primitive or container (`?*T`, `!*const [4]?User`, `[*c]Foo`, `?u32`).
    modified: ModifiedType,
    /// Synthetic `std.meta.FieldEnum(T)` referencing container `T`'s fields.
    field_enum_of: ContainerRef,
    /// Synthetic `std.meta.DeclEnum(T)` referencing container `T`'s non-field declarations.
    decl_enum_of: ContainerRef,

    pub fn pushMod(self: ResolvedType, mod: TypeMod) ResolvedType {
        return switch (self) {
            .container => |c| blk: {
                var m: ModifiedType = .{ .base = .{ .container = c }, .mods_len = 1 };
                m.mods[0] = mod;
                break :blk .{ .modified = m };
            },
            .primitive => |p| blk: {
                var m: ModifiedType = .{ .base = .{ .primitive = p }, .mods_len = 1 };
                m.mods[0] = mod;
                break :blk .{ .modified = m };
            },
            .modified => |prev| blk: {
                if (prev.mods_len >= prev.mods.len) break :blk .unknown;
                var m = prev;
                m.mods[m.mods_len] = mod;
                m.mods_len += 1;
                break :blk .{ .modified = m };
            },
            else => .unknown,
        };
    }

    pub fn wrapPtr(self: ResolvedType, kind: PtrKind, is_const: bool) ResolvedType {
        return self.pushMod(.{ .ptr = .{ .kind = kind, .is_const = is_const } });
    }

    pub fn wrapSlice(self: ResolvedType, is_const: bool) ResolvedType {
        return self.wrapPtr(.slice, is_const);
    }

    pub fn wrapArray(self: ResolvedType, maybe_len: ?u32) ResolvedType {
        return self.pushMod(.{ .array = maybe_len });
    }

    pub fn wrapOptional(self: ResolvedType) ResolvedType {
        return self.pushMod(.optional);
    }

    pub fn wrapErrorUnion(self: ResolvedType) ResolvedType {
        return self.pushMod(.error_union);
    }

    pub fn setTopPtrConst(self: ResolvedType, is_const: bool) ResolvedType {
        return switch (self) {
            .modified => |m| blk: {
                if (m.mods_len > 0 and m.mods[m.mods_len - 1] == .ptr) {
                    var copy = m;
                    copy.mods[copy.mods_len - 1].ptr.is_const = is_const;
                    break :blk .{ .modified = copy };
                }
                break :blk self;
            },
            .primitive => |p| if (!is_const and std.mem.startsWith(u8, p, "*const "))
                (if (wrapPrimitivePtr(std.mem.trimStart(u8, p["*const ".len..], " "), false)) |mut_p| .{ .primitive = mut_p } else self)
            else
                self,
            else => self,
        };
    }

    pub fn isTopConstPtr(self: ResolvedType) bool {
        return switch (self) {
            .modified => |m| m.mods_len > 0 and m.mods[m.mods_len - 1] == .ptr and m.mods[m.mods_len - 1].ptr.is_const,
            .primitive => |p| std.mem.startsWith(u8, p, "*const ") or std.mem.startsWith(u8, p, "[]const ") or std.mem.startsWith(u8, p, "[*]const ") or std.mem.startsWith(u8, p, "[*c]const "),
            else => false,
        };
    }

    pub fn baseContainer(self: ResolvedType) ?ContainerRef {
        return switch (self) {
            .container, .field_enum_of, .decl_enum_of => |c| c,
            .modified => |m| switch (m.base) {
                .container => |c| c,
                .primitive => null,
            },
            else => null,
        };
    }

    pub fn hasTypeEnv(self: ResolvedType) bool {
        return switch (self) {
            .container, .field_enum_of, .decl_enum_of => |c| c.env_id != .none,
            .function => |f| f.env_id != .none,
            .modified => |m| switch (m.base) {
                .container => |c| c.env_id != .none,
                .primitive => false,
            },
            .unknown, .primitive => false,
        };
    }

    pub fn containerTarget(self: ResolvedType) ?ContainerTarget {
        return switch (self) {
            .container => |c| .{ .doc_id = c.doc_id, .scope = c.scope, .env_id = c.env_id },
            .modified => |m| switch (m.base) {
                .container => |c| if (m.mods_len == 1 and m.mods[0] == .ptr and
                    (m.mods[0].ptr.kind == .single or m.mods[0].ptr.kind == .c))
                    .{ .doc_id = c.doc_id, .scope = c.scope, .env_id = c.env_id }
                else
                    null,
                .primitive => null,
            },
            else => null,
        };
    }

    pub fn unwrapOptional(self: ResolvedType) ResolvedType {
        return switch (self) {
            .modified => |m| if (m.mods_len > 0 and m.top() == .optional) m.pop() else self,
            .primitive => |p| if (p.len > 1 and p[0] == '?')
                .{ .primitive = std.mem.trimStart(u8, p[1..], " ") }
            else
                self,
            else => self,
        };
    }

    pub fn unwrapErrorUnion(self: ResolvedType) ResolvedType {
        return switch (self) {
            .modified => |m| if (m.mods_len > 0 and m.top() == .error_union) m.pop() else self,
            .primitive => |p| blk: {
                if (std.mem.findScalar(u8, p, '!')) |bang| {
                    const rhs = std.mem.trimStart(u8, p[bang + 1 ..], " ");
                    if (rhs.len > 0) break :blk .{ .primitive = rhs };
                }
                break :blk self;
            },
            else => self,
        };
    }

    /// Unwraps either an optional (`?T`) or error union (`E!T`) payload.
    pub fn unwrapPayload(self: ResolvedType) ResolvedType {
        return switch (self) {
            .modified => |m| if (m.mods_len > 0 and (m.top() == .optional or m.top() == .error_union)) m.pop() else self,
            .primitive => |p| blk: {
                if (p.len > 1 and p[0] == '?') break :blk self.unwrapOptional();
                if (std.mem.findScalar(u8, p, '!') != null) break :blk self.unwrapErrorUnion();
                break :blk self;
            },
            else => self,
        };
    }

    pub fn deref(self: ResolvedType) ResolvedType {
        return switch (self) {
            .modified => |m| if (m.mods_len > 0 and m.top() == .ptr and
                (m.top().ptr.kind == .single or m.top().ptr.kind == .c))
                m.pop()
            else
                .unknown,
            .primitive => |p| blk: {
                if (p.len > 1 and p[0] == '*') {
                    const elem = stripTypeQualifiers(p[1..]);
                    if (elem.len > 0) break :blk .{ .primitive = elem };
                } else if (std.mem.startsWith(u8, p, "[*c]")) {
                    const elem = stripTypeQualifiers(p["[*c]".len..]);
                    if (elem.len > 0) break :blk .{ .primitive = elem };
                }
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    /// Element type of a slice (`[]T`), many/C-pointer (`[*]T` / `[*c]T`), array (`[N]T`), or pointer-to-array (`*[N]T`).
    pub fn elemType(self: ResolvedType) ResolvedType {
        return switch (self) {
            .modified => |m| blk: {
                if (m.mods_len == 0) break :blk .unknown;
                switch (m.top()) {
                    .array => break :blk m.pop(),
                    .ptr => |p| switch (p.kind) {
                        .slice, .many, .c => break :blk m.pop(),
                        .single => if (m.mods_len >= 2 and m.mods[m.mods_len - 2] == .array) {
                            break :blk m.pop().elemType();
                        } else break :blk .unknown,
                    },
                    else => break :blk .unknown,
                }
            },
            .primitive => |p| blk: {
                var s = p;
                if (std.mem.startsWith(u8, s, "*const ")) s = s["*const ".len..] else if (s.len > 1 and s[0] == '*') s = s[1..];
                if (s.len >= 3 and s[0] == '[') {
                    if (std.mem.findScalar(u8, s, ']')) |rb| {
                        const elem = stripTypeQualifiers(s[rb + 1 ..]);
                        if (elem.len > 0) break :blk .{ .primitive = elem };
                    }
                }
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    /// Slice type produced by slicing an array, pointer-to-array, many/C-pointer, or slice (`xs[a..b]`).
    pub fn sliceType(self: ResolvedType) ResolvedType {
        return switch (self) {
            .modified => |m| blk: {
                if (m.mods_len == 0) break :blk .unknown;
                switch (m.top()) {
                    .array => {
                        var copy = m;
                        copy.mods[copy.mods_len - 1] = .{ .ptr = .{ .kind = .slice, .is_const = false } };
                        break :blk .{ .modified = copy };
                    },
                    .ptr => |p| switch (p.kind) {
                        .slice => break :blk self,
                        .many, .c => {
                            var copy = m;
                            copy.mods[copy.mods_len - 1] = .{ .ptr = .{ .kind = .slice, .is_const = p.is_const } };
                            break :blk .{ .modified = copy };
                        },
                        .single => if (m.mods_len >= 2 and m.mods[m.mods_len - 2] == .array) {
                            const popped2 = m.pop().unwrapArrayOrSelf();
                            break :blk popped2.wrapSlice(p.is_const);
                        } else break :blk .unknown,
                    },
                    else => break :blk .unknown,
                }
            },
            .primitive => |p| blk: {
                if (std.mem.startsWith(u8, p, "[]")) break :blk self;
                var s = p;
                var outer_const = false;
                if (std.mem.startsWith(u8, s, "*const ")) {
                    s = s["*const ".len..];
                    outer_const = true;
                } else if (s.len > 1 and s[0] == '*') {
                    s = s[1..];
                }
                if (s.len >= 3 and s[0] == '[') {
                    if (std.mem.findScalar(u8, s, ']')) |rb| {
                        const tail = std.mem.trimStart(u8, s[rb + 1 ..], " \t");
                        const is_const = outer_const or std.mem.startsWith(u8, tail, "const ");
                        const elem = stripTypeQualifiers(tail);
                        if (wrapPrimitiveSlice(elem, is_const)) |wrapped| {
                            break :blk .{ .primitive = wrapped };
                        }
                        break :blk (ResolvedType{ .primitive = elem }).wrapSlice(is_const);
                    }
                }
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    fn unwrapArrayOrSelf(self: ResolvedType) ResolvedType {
        return switch (self) {
            .modified => |m| if (m.mods_len > 0 and m.top() == .array) m.pop() else self,
            else => self,
        };
    }

    /// Wraps a type in a single-item pointer (`*T` / `*const T`).
    pub fn pointerTo(self: ResolvedType, is_const: bool) ResolvedType {
        return switch (self) {
            .container, .primitive, .modified => self.wrapPtr(.single, is_const),
            else => self,
        };
    }

    pub fn eql(a: ResolvedType, b: ResolvedType) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .unknown => true,
            .primitive => |ap| std.mem.eql(u8, ap, b.primitive),
            .container => |ac| ac.eql(b.container),
            .function => |af| af.doc_id == b.function.doc_id and
                af.decl_index == b.function.decl_index and
                af.env_id == b.function.env_id,
            .modified => |am| blk: {
                const bm = b.modified;
                if (am.mods_len != bm.mods_len or !am.base.eql(bm.base)) break :blk false;
                for (am.mods[0..am.mods_len], bm.mods[0..bm.mods_len]) |m1, m2| {
                    if (!m1.eql(m2)) break :blk false;
                }
                break :blk true;
            },
            .field_enum_of => |af| af.eql(b.field_enum_of),
            .decl_enum_of => |ad| ad.eql(b.decl_enum_of),
        };
    }

    /// Formats a concise human-readable type string for hover or inlay hints.
    pub fn formatBrief(self: ResolvedType, arena: Allocator) ?[]const u8 {
        return switch (self) {
            .unknown => null,
            .primitive => |p| p,
            .container => |c| if (c.name) |n| cleanContainerDisplayName(n) else "container",
            .modified => |m| blk: {
                var out: std.ArrayList(u8) = .empty;
                var i: usize = m.mods_len;
                while (i > 0) {
                    i -= 1;
                    switch (m.mods[i]) {
                        .optional => out.append(arena, '?') catch return null,
                        .error_union => out.append(arena, '!') catch return null,
                        .array => |maybe_len| {
                            if (maybe_len) |n| {
                                const s = arena.print("[{d}]", .{n}) catch return null;
                                out.appendSlice(arena, s) catch return null;
                            } else {
                                out.appendSlice(arena, "[_]") catch return null;
                            }
                        },
                        .ptr => |p| {
                            const prefix = switch (p.kind) {
                                .single => "*",
                                .slice => "[]",
                                .many => "[*]",
                                .c => "[*c]",
                            };
                            out.appendSlice(arena, prefix) catch return null;
                            if (p.is_const) out.appendSlice(arena, "const ") catch return null;
                        },
                    }
                }
                const base_str = switch (m.base) {
                    .primitive => |p| p,
                    .container => |c| if (c.name) |n| cleanContainerDisplayName(n) else "container",
                };
                out.appendSlice(arena, base_str) catch return null;
                break :blk out.items;
            },
            .field_enum_of => |c| if (c.name) |n|
                arena.print("FieldEnum({s})", .{cleanContainerDisplayName(n)}) catch null
            else
                "FieldEnum",
            .decl_enum_of => |c| if (c.name) |n|
                arena.print("DeclEnum({s})", .{cleanContainerDisplayName(n)}) catch null
            else
                "DeclEnum",
            .function => "fn",
        };
    }
};

/// Normalizes file-path container names (`mem/Allocator.zig` -> `Allocator`, `Io.zig` -> `Io`)
/// for clean hover, inlay hint, and signature display.
pub fn cleanContainerDisplayName(raw: []const u8) []const u8 {
    if (raw.len == 0) return raw;
    if (std.mem.endsWith(u8, raw, ".zig") or std.mem.endsWith(u8, raw, ".zon") or
        std.mem.findAny(u8, raw, "/\\") != null)
    {
        const base = std.Io.Dir.path.basename(raw);
        if (std.mem.endsWith(u8, base, ".zig") and base.len > 4) {
            return base[0 .. base.len - 4];
        }
        if (std.mem.endsWith(u8, base, ".zon") and base.len > 4) {
            return base[0 .. base.len - 4];
        }
        return base;
    }
    return raw;
}

/// Bound compile-time argument value stored in a fixed-size `TypeEnv`.
pub const BindingValue = union(enum) {
    type_val: ResolvedType,
    bool_val: bool,
    int_val: i64,
    null_val,
    struct_lit: StructLiteralRef,

    pub fn eql(a: BindingValue, b: BindingValue) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .type_val => |at| at.eql(b.type_val),
            .bool_val => |ab| ab == b.bool_val,
            .int_val => |ai| ai == b.int_val,
            .null_val => true,
            .struct_lit => |as| as.eql(b.struct_lit),
        };
    }
};

pub const Binding = struct {
    name: []const u8,
    value: BindingValue,
};

/// Fixed-size stack-allocated generic type/comptime parameter environment (zero heap churn).
pub const TypeEnv = struct {
    bindings: [8]Binding = undefined,
    len: u8 = 0,

    pub fn get(self: *const TypeEnv, name: []const u8) ?BindingValue {
        for (self.bindings[0..self.len]) |b| {
            if (std.mem.eql(u8, b.name, name)) return b.value;
        }
        return null;
    }

    pub fn put(self: *TypeEnv, name: []const u8, value: BindingValue) void {
        for (self.bindings[0..self.len]) |*b| {
            if (std.mem.eql(u8, b.name, name)) {
                b.value = value;
                return;
            }
        }
        if (self.len < self.bindings.len) {
            self.bindings[self.len] = .{ .name = name, .value = value };
            self.len += 1;
        }
    }

    pub fn eql(a: *const TypeEnv, b: *const TypeEnv) bool {
        if (a.len != b.len) return false;
        for (a.bindings[0..a.len], b.bindings[0..b.len]) |ba, bb| {
            if (!std.mem.eql(u8, ba.name, bb.name)) return false;
            if (!ba.value.eql(bb.value)) return false;
        }
        return true;
    }
};

pub const TypeEnvHashContext = struct {
    pub fn hash(_: TypeEnvHashContext, env: TypeEnv) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&env.len));
        for (env.bindings[0..env.len]) |b| {
            h.update(b.name);
            const tag: u8 = @backingInt(b.value);
            h.update(&.{tag});
            switch (b.value) {
                .bool_val => |v| h.update(&.{@intFromBool(v)}),
                .int_val => |v| h.update(std.mem.asBytes(&v)),
                .null_val => {},
                .struct_lit => |sl| {
                    h.update(std.mem.asBytes(&sl.doc_id));
                    h.update(std.mem.asBytes(&sl.scope));
                    h.update(std.mem.asBytes(&sl.node));
                    h.update(std.mem.asBytes(&sl.env_id));
                },
                .type_val => |ty| {
                    const ttag: u8 = @backingInt(ty);
                    h.update(&.{ttag});
                    switch (ty) {
                        .unknown => {},
                        .primitive => |p| h.update(p),
                        .container, .field_enum_of, .decl_enum_of => |c| {
                            h.update(std.mem.asBytes(&c.doc_id));
                            h.update(std.mem.asBytes(&c.scope));
                            h.update(std.mem.asBytes(&c.env_id));
                        },
                        .modified => |m| {
                            h.update(&.{m.mods_len});
                            switch (m.base) {
                                .primitive => |p| h.update(p),
                                .container => |c| {
                                    h.update(std.mem.asBytes(&c.doc_id));
                                    h.update(std.mem.asBytes(&c.scope));
                                    h.update(std.mem.asBytes(&c.env_id));
                                },
                            }
                            for (m.mods[0..m.mods_len]) |mod| {
                                const mtag: u8 = @backingInt(mod);
                                h.update(&.{mtag});
                                switch (mod) {
                                    .ptr => |p| h.update(&.{ @backingInt(p.kind), @intFromBool(p.is_const) }),
                                    .array => |al| {
                                        const len_v: u32 = al orelse std.math.maxInt(u32);
                                        h.update(std.mem.asBytes(&len_v));
                                    },
                                    .optional, .error_union => {},
                                }
                            }
                        },
                        .function => |f| {
                            h.update(std.mem.asBytes(&f.doc_id));
                            h.update(std.mem.asBytes(&f.decl_index));
                            h.update(std.mem.asBytes(&f.env_id));
                        },
                    }
                },
            }
        }
        return h.final();
    }

    pub fn eql(_: TypeEnvHashContext, a: TypeEnv, b: TypeEnv) bool {
        return a.eql(&b);
    }
};

pub const invalid_edge_idx: u32 = std.math.maxInt(u32);
pub const max_expr_cache_entries: usize = 16_384;
pub const max_anytype_cache_entries: usize = 2_048;

/// Per-module scoped import edge (prevents collisions when two packages import different
/// modules under the same alias, and isolates `build.zig` dependency imports).
pub const ScopedImportEdge = struct {
    owner_scope: []u8,
    import_name: []u8,
    target_root_path: []u8,
    is_file_scope: bool,
    next_same_name: u32 = invalid_edge_idx,
};

pub const ModuleRootInput = struct {
    name: []const u8,
    root_source_path: []const u8,
};

pub const InMemoryModuleInput = struct {
    name: []const u8,
    virtual_path: []const u8,
    source: []const u8,
};

pub const ScopedImportInput = struct {
    owner_root_path: []const u8,
    import_name: []const u8,
    target_root_path: []const u8,
};

const OwnedModuleRoot = struct {
    name: []u8,
    root_source_path: []u8,
};

const OwnedInMemoryModule = struct {
    name: []u8,
    virtual_path: []u8,
    source: []u8,
};

const BuildRootGraph = struct {
    root_dir: []u8,
    in_memory: []OwnedInMemoryModule,
    modules: []OwnedModuleRoot,
    scoped_imports: []ScopedImportEdge,

    fn deinit(self: *BuildRootGraph, gpa: Allocator) void {
        gpa.free(self.root_dir);
        for (self.in_memory) |im| {
            gpa.free(im.name);
            gpa.free(im.virtual_path);
            gpa.free(im.source);
        }
        gpa.free(self.in_memory);
        for (self.modules) |m| {
            gpa.free(m.name);
            gpa.free(m.root_source_path);
        }
        gpa.free(self.modules);
        for (self.scoped_imports) |e| {
            gpa.free(e.owner_scope);
            gpa.free(e.import_name);
            gpa.free(e.target_root_path);
        }
        gpa.free(self.scoped_imports);
    }

    fn eqlInputs(
        self: *const BuildRootGraph,
        in_memory: []const OwnedInMemoryModule,
        modules: []const OwnedModuleRoot,
        scoped_imports: []const ScopedImportEdge,
    ) bool {
        if (self.in_memory.len != in_memory.len or
            self.modules.len != modules.len or
            self.scoped_imports.len != scoped_imports.len) return false;
        for (self.in_memory, in_memory) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or
                !std.mem.eql(u8, a.virtual_path, b.virtual_path) or
                !std.mem.eql(u8, a.source, b.source)) return false;
        }
        for (self.modules, modules) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or
                !std.mem.eql(u8, a.root_source_path, b.root_source_path)) return false;
        }
        for (self.scoped_imports, scoped_imports) |a, b| {
            if (a.is_file_scope != b.is_file_scope or
                !std.mem.eql(u8, a.owner_scope, b.owner_scope) or
                !std.mem.eql(u8, a.import_name, b.import_name) or
                !std.mem.eql(u8, a.target_root_path, b.target_root_path)) return false;
        }
        return true;
    }
};

pub fn stripTypeQualifiers(raw: []const u8) []const u8 {
    var s = std.mem.trimStart(u8, raw, " \t");
    while (true) {
        if (std.mem.startsWith(u8, s, "const ")) {
            s = std.mem.trimStart(u8, s["const ".len..], " \t");
        } else if (std.mem.startsWith(u8, s, "volatile ")) {
            s = std.mem.trimStart(u8, s["volatile ".len..], " \t");
        } else if (std.mem.startsWith(u8, s, "allowzero ")) {
            s = std.mem.trimStart(u8, s["allowzero ".len..], " \t");
        } else if (std.mem.startsWith(u8, s, "align(")) {
            if (std.mem.findScalar(u8, s, ')')) |rp| {
                s = std.mem.trimStart(u8, s[rp + 1 ..], " \t");
            } else break;
        } else break;
    }
    return s;
}

pub const ExprCacheKey = struct {
    doc_id: DocId,
    scope: ScopeIndex,
    node: Ast.Node.Index,
    env_id: TypeEnvId = .none,
};

pub const AnytypeCacheKey = struct {
    doc_id: DocId,
    decl_index: DeclIndex,
};

gpa: Allocator,
io: ?Io,
root_path: ?[]u8 = null,
std_dir: ?[]u8 = null,
/// Incremented on any document mutation or module-graph update.
revision: u64 = 1,
/// When `false`, cross-file import resolution only hits already-loaded in-memory documents
/// and never performs synchronous disk I/O (used on latency-sensitive outline/symbol paths).
allow_disk_load: bool = true,

docs: std.ArrayList(*Document) = .empty,
uri_to_id: std.StringHashMapUnmanaged(DocId) = .empty,
path_to_id: std.StringHashMapUnmanaged(DocId) = .empty,
/// Extra alias URI strings registered when an editor opens an existing disk file under a differently-encoded URI.
alias_uris: std.ArrayList([]u8) = .empty,
/// Named module -> absolute root source file path (global fallback populated from Zig 0.17 BSP).
module_roots: std.StringHashMapUnmanaged([]u8) = .empty,
/// Manually registered module roots (e.g. `builtin` or direct API calls) preserved across BSP graph rebuilds.
manual_module_roots: std.StringHashMapUnmanaged([]u8) = .empty,
/// Per-module scoped import edges (exact-file and longest-dir-prefix isolation).
scoped_imports: std.ArrayList(ScopedImportEdge) = .empty,
/// O(1) intrusive hash index mapping `import_name` -> head index in `scoped_imports`.
scoped_import_head: std.StringHashMapUnmanaged(u32) = .empty,
/// Per-`build_root` BSP module graphs (persisted independently of BSP process LRU eviction).
build_graphs: std.ArrayList(BuildRootGraph) = .empty,

/// Two-tier memoization tables: `std_expr_cache` persists across user edits (cleared only on
/// `setStdDir`), while `expr_cache`/`type_envs`/`anytype_cache` are user-revision-scoped and capped.
env_generation: u32 = 1,
expr_cache: std.AutoHashMapUnmanaged(ExprCacheKey, ResolvedType) = .empty,
std_expr_cache: std.AutoHashMapUnmanaged(ExprCacheKey, ResolvedType) = .empty,
type_envs: std.ArrayList(TypeEnv) = .empty,
type_env_map: std.HashMapUnmanaged(TypeEnv, u32, TypeEnvHashContext, 80) = .empty,
anytype_cache: std.AutoHashMapUnmanaged(AnytypeCacheKey, ResolvedType) = .empty,
/// Shared per-top-level-query step budget defeating exponential blowup and cross-module recursion resets.
resolve_active_depth: u16 = 0,
resolve_steps: u32 = 0,
resolve_exhausted: bool = false,

pub const max_resolve_steps: u32 = 4096;

pub const ResolveGuard = struct {
    store: *Store,
    hit_limit: bool,

    pub fn exhausted(self: ResolveGuard) bool {
        return self.hit_limit;
    }

    pub fn exit(self: ResolveGuard) void {
        self.store.resolve_active_depth -= 1;
        if (self.store.resolve_active_depth == 0) {
            self.store.resolve_steps = 0;
            self.store.resolve_exhausted = false;
        }
    }
};

pub fn enterResolve(self: *Store) ResolveGuard {
    if (self.resolve_active_depth == 0) {
        self.resolve_steps = 0;
        self.resolve_exhausted = false;
    }
    self.resolve_active_depth += 1;
    self.resolve_steps += 1;
    const hit_limit = self.resolve_steps > max_resolve_steps;
    if (hit_limit) self.resolve_exhausted = true;
    return .{
        .store = self,
        .hit_limit = hit_limit,
    };
}

pub fn invalidateStdCache(self: *Store) void {
    self.std_expr_cache.clearRetainingCapacity();
}

pub fn init(gpa: Allocator, io: ?Io) Store {
    return .{
        .gpa = gpa,
        .io = io,
    };
}

pub fn deinit(self: *Store) void {
    self.expr_cache.deinit(self.gpa);
    self.std_expr_cache.deinit(self.gpa);
    self.type_envs.deinit(self.gpa);
    self.type_env_map.deinit(self.gpa);
    self.anytype_cache.deinit(self.gpa);
    self.scoped_import_head.deinit(self.gpa);
    for (self.scoped_imports.items) |edge| {
        self.gpa.free(edge.owner_scope);
        self.gpa.free(edge.import_name);
        self.gpa.free(edge.target_root_path);
    }
    self.scoped_imports.deinit(self.gpa);
    for (self.build_graphs.items) |*bg| bg.deinit(self.gpa);
    self.build_graphs.deinit(self.gpa);
    self.uri_to_id.deinit(self.gpa);
    for (self.alias_uris.items) |u| self.gpa.free(u);
    self.alias_uris.deinit(self.gpa);
    self.path_to_id.deinit(self.gpa);
    var mod_it = self.module_roots.iterator();
    while (mod_it.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.*);
    }
    self.module_roots.deinit(self.gpa);
    var mmod_it = self.manual_module_roots.iterator();
    while (mmod_it.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.*);
    }
    self.manual_module_roots.deinit(self.gpa);
    for (self.docs.items) |doc| {
        doc.deinit(self.gpa);
        self.gpa.destroy(doc);
    }
    self.docs.deinit(self.gpa);
    if (self.root_path) |p| self.gpa.free(p);
    if (self.std_dir) |p| self.gpa.free(p);
}

pub fn internTypeEnv(self: *Store, env: TypeEnv) Allocator.Error!TypeEnvId {
    if (env.len == 0) return .none;
    if (self.type_env_map.get(env)) |idx| {
        return TypeEnvId.pack(idx, self.env_generation);
    }
    // Strict per-revision cap to keep memory bounded on pathological generic code.
    if (self.type_envs.items.len >= 512) return .none;
    const idx: u32 = @intCast(self.type_envs.items.len);
    try self.type_envs.append(self.gpa, env);
    errdefer _ = self.type_envs.pop();
    try self.type_env_map.put(self.gpa, env, idx);
    return TypeEnvId.pack(idx, self.env_generation);
}

/// Public read-only lookup for expanding bound generic type parameters in hover signatures.
pub fn lookupTypeEnvBinding(self: *const Store, env_id: TypeEnvId, name: []const u8) ?ResolvedType {
    const bval = self.lookupTypeEnv(env_id, name) orelse return null;
    return switch (bval) {
        .type_val => |t| t,
        else => null,
    };
}

pub fn lookupTypeEnv(self: *const Store, env_id: TypeEnvId, name: []const u8) ?BindingValue {
    if (env_id == .none or env_id.generation() != self.env_generation) return null;
    const idx = env_id.index();
    if (idx >= self.type_envs.items.len) return null;
    return self.type_envs.items[idx].get(name);
}

pub fn getTypeEnvCopy(self: *const Store, env_id: TypeEnvId) TypeEnv {
    if (env_id == .none or env_id.generation() != self.env_generation) return .{};
    const idx = env_id.index();
    if (idx >= self.type_envs.items.len) return .{};
    return self.type_envs.items[idx];
}

pub fn setRootPath(self: *Store, path: []const u8) !void {
    const dup = try self.gpa.dupe(u8, path);
    if (self.root_path) |old| self.gpa.free(old);
    self.root_path = dup;
    self.bumpRevision();
}

pub fn setStdDir(self: *Store, path: []const u8) !void {
    const dup = try self.gpa.dupe(u8, path);
    if (self.std_dir) |old| self.gpa.free(old);
    self.std_dir = dup;
    self.invalidateStdCache();
    self.bumpRevision();
}

fn putOwnedStringMap(gpa: Allocator, map: *std.StringHashMapUnmanaged([]u8), key: []const u8, val: []const u8) !bool {
    if (map.getPtr(key)) |val_ptr| {
        if (std.mem.eql(u8, val_ptr.*, val)) return false;
        const next_val = try gpa.dupe(u8, val);
        gpa.free(val_ptr.*);
        val_ptr.* = next_val;
        return true;
    } else {
        const key_dup = try gpa.dupe(u8, key);
        errdefer gpa.free(key_dup);
        const val_dup = try gpa.dupe(u8, val);
        errdefer gpa.free(val_dup);
        try map.put(gpa, key_dup, val_dup);
        return true;
    }
}

/// Registers an in-memory or generated module source directly (without requiring a file on disk).
pub fn setModuleSource(self: *Store, name: []const u8, virtual_path: []const u8, source: []const u8) !DocId {
    const normalized = try self.normalizeWorkspacePath(virtual_path);
    defer self.gpa.free(normalized);

    const uri = try uri_mod.pathToUri(self.gpa, normalized);
    defer self.gpa.free(uri);

    const doc_id = try self.openDocument(uri, null, source);
    self.getDoc(doc_id).is_open = false;
    _ = try putOwnedStringMap(self.gpa, &self.manual_module_roots, name, normalized);
    if (try putOwnedStringMap(self.gpa, &self.module_roots, name, normalized)) {
        self.bumpRevision();
    }
    if (std.mem.eql(u8, name, "builtin") or std.mem.eql(u8, name, "root")) {
        self.invalidateStdCache();
    }
    return doc_id;
}

fn rebuildScopedImportIndexInto(
    gpa: Allocator,
    edges: []ScopedImportEdge,
    head_map: *std.StringHashMapUnmanaged(u32),
) !void {
    head_map.clearRetainingCapacity();
    try head_map.ensureTotalCapacity(gpa, @intCast(edges.len));
    // Build intrusive singly-linked lists per `import_name` in reverse so traversal preserves order.
    var i: usize = edges.len;
    while (i > 0) {
        i -= 1;
        const edge = &edges[i];
        const gop = head_map.getOrPutAssumeCapacity(edge.import_name);
        if (gop.found_existing) {
            edge.next_same_name = gop.value_ptr.*;
            gop.value_ptr.* = @intCast(i);
        } else {
            edge.next_same_name = invalid_edge_idx;
            gop.value_ptr.* = @intCast(i);
        }
    }
}

fn upsertScopedEdge(
    gpa: Allocator,
    list: *std.ArrayList(ScopedImportEdge),
    owner_norm: []const u8,
    import_name: []const u8,
    target_norm: []const u8,
    is_file: bool,
) !bool {
    for (list.items) |*edge| {
        if (std.mem.eql(u8, edge.owner_scope, owner_norm) and std.mem.eql(u8, edge.import_name, import_name)) {
            if (std.mem.eql(u8, edge.target_root_path, target_norm) and edge.is_file_scope == is_file) {
                return false;
            }
            const next_target = try gpa.dupe(u8, target_norm);
            gpa.free(edge.target_root_path);
            edge.target_root_path = next_target;
            edge.is_file_scope = is_file;
            return true;
        }
    }

    const owner_dup = try gpa.dupe(u8, owner_norm);
    errdefer gpa.free(owner_dup);
    const name_dup = try gpa.dupe(u8, import_name);
    errdefer gpa.free(name_dup);
    const target_dup = try gpa.dupe(u8, target_norm);
    errdefer gpa.free(target_dup);

    try list.append(gpa, .{
        .owner_scope = owner_dup,
        .import_name = name_dup,
        .target_root_path = target_dup,
        .is_file_scope = is_file,
    });
    return true;
}

/// Atomically updates the BSP module graph for `build_root` (decoupled from BSP process LRU eviction).
/// Returns `true` if the graph changed; no-op refreshes do NOT bump `Workspace.revision`.
/// Strong OOM safety: builds the candidate graph and projection completely before committing.
pub fn setBuildRootModuleGraph(
    self: *Store,
    build_root: []const u8,
    in_memory_in: []const InMemoryModuleInput,
    modules_in: []const ModuleRootInput,
    scoped_in: []const ScopedImportInput,
) !bool {
    var new_graph: BuildRootGraph = blk: {
        const norm_root = try self.normalizeWorkspacePath(build_root);
        errdefer self.gpa.free(norm_root);

        var in_mem: std.ArrayList(OwnedInMemoryModule) = .empty;
        errdefer {
            for (in_mem.items) |im| {
                self.gpa.free(im.name);
                self.gpa.free(im.virtual_path);
                self.gpa.free(im.source);
            }
            in_mem.deinit(self.gpa);
        }
        for (in_memory_in) |im| {
            const name_d = try self.gpa.dupe(u8, im.name);
            errdefer self.gpa.free(name_d);
            const vp_d = try self.normalizeWorkspacePath(im.virtual_path);
            errdefer self.gpa.free(vp_d);
            const src_d = try self.gpa.dupe(u8, im.source);
            errdefer self.gpa.free(src_d);
            try in_mem.append(self.gpa, .{ .name = name_d, .virtual_path = vp_d, .source = src_d });
        }

        var mods: std.ArrayList(OwnedModuleRoot) = .empty;
        errdefer {
            for (mods.items) |m| {
                self.gpa.free(m.name);
                self.gpa.free(m.root_source_path);
            }
            mods.deinit(self.gpa);
        }
        for (modules_in) |m| {
            const name_d = try self.gpa.dupe(u8, m.name);
            errdefer self.gpa.free(name_d);
            const rp_d = try self.normalizeWorkspacePath(m.root_source_path);
            errdefer self.gpa.free(rp_d);
            try mods.append(self.gpa, .{ .name = name_d, .root_source_path = rp_d });
        }

        var edges: std.ArrayList(ScopedImportEdge) = .empty;
        errdefer {
            for (edges.items) |e| {
                self.gpa.free(e.owner_scope);
                self.gpa.free(e.import_name);
                self.gpa.free(e.target_root_path);
            }
            edges.deinit(self.gpa);
        }
        for (scoped_in) |e| {
            const owner_d = try self.normalizeWorkspacePath(e.owner_root_path);
            errdefer self.gpa.free(owner_d);
            const name_d = try self.gpa.dupe(u8, e.import_name);
            errdefer self.gpa.free(name_d);
            const target_d = try self.normalizeWorkspacePath(e.target_root_path);
            errdefer self.gpa.free(target_d);
            const is_file = std.mem.endsWith(u8, owner_d, ".zig") or std.mem.endsWith(u8, owner_d, ".zon");
            try edges.append(self.gpa, .{
                .owner_scope = owner_d,
                .import_name = name_d,
                .target_root_path = target_d,
                .is_file_scope = is_file,
            });
        }

        const owned_in_mem = try in_mem.toOwnedSlice(self.gpa);
        errdefer {
            for (owned_in_mem) |im| {
                self.gpa.free(im.name);
                self.gpa.free(im.virtual_path);
                self.gpa.free(im.source);
            }
            if (owned_in_mem.len > 0) self.gpa.free(owned_in_mem);
        }
        const owned_mods = try mods.toOwnedSlice(self.gpa);
        errdefer {
            for (owned_mods) |m| {
                self.gpa.free(m.name);
                self.gpa.free(m.root_source_path);
            }
            if (owned_mods.len > 0) self.gpa.free(owned_mods);
        }
        const owned_edges = try edges.toOwnedSlice(self.gpa);

        break :blk .{
            .root_dir = norm_root,
            .in_memory = owned_in_mem,
            .modules = owned_mods,
            .scoped_imports = owned_edges,
        };
    };

    // Check if an identical graph is already stored for `norm_root` (no-op refresh!).
    var existing_idx: ?usize = null;
    for (self.build_graphs.items, 0..) |*bg, i| {
        if (std.mem.eql(u8, bg.root_dir, new_graph.root_dir)) {
            if (bg.eqlInputs(new_graph.in_memory, new_graph.modules, new_graph.scoped_imports)) {
                defer new_graph.deinit(self.gpa);
                var disk_changed = false;
                for (bg.modules) |m| {
                    if (try self.reloadClosedDocFromDisk(m.root_source_path)) disk_changed = true;
                }
                return disk_changed;
            }
            existing_idx = i;
            break;
        }
    }

    // Reserve capacity BEFORE mutating `self.build_graphs`, and roll back if projection fails on OOM.
    if (existing_idx == null) {
        self.build_graphs.ensureUnusedCapacity(self.gpa, 1) catch |err| {
            new_graph.deinit(self.gpa);
            return err;
        };
    }

    var saved_old: ?BuildRootGraph = null;
    var inserted_at: usize = 0;
    if (existing_idx) |idx| {
        saved_old = self.build_graphs.items[idx];
        self.build_graphs.items[idx] = new_graph;
    } else {
        var insert_at: usize = self.build_graphs.items.len;
        for (self.build_graphs.items, 0..) |bg, i| {
            if (std.mem.order(u8, new_graph.root_dir, bg.root_dir) == .lt) {
                insert_at = i;
                break;
            }
        }
        inserted_at = insert_at;
        self.build_graphs.insertAssumeCapacity(insert_at, new_graph);
    }

    self.rebuildModuleGraphProjection() catch |err| {
        if (existing_idx) |idx| {
            self.build_graphs.items[idx].deinit(self.gpa);
            self.build_graphs.items[idx] = saved_old.?;
        } else {
            var removed = self.build_graphs.orderedRemove(inserted_at);
            removed.deinit(self.gpa);
        }
        return err;
    };

    if (saved_old) |*old| old.deinit(self.gpa);
    self.bumpRevision();
    return true;
}

/// Removes a `build_root`'s BSP module graph (e.g. when its `build.zig` is deleted)
/// and rebuilds the active projection cleanly (transactional under OOM).
pub fn removeBuildRootModuleGraph(self: *Store, build_root: []const u8) !bool {
    const norm_root = try self.normalizeWorkspacePath(build_root);
    defer self.gpa.free(norm_root);

    for (self.build_graphs.items, 0..) |bg, i| {
        if (std.mem.eql(u8, bg.root_dir, norm_root)) {
            var removed = self.build_graphs.orderedRemove(i);
            self.rebuildModuleGraphProjection() catch |err| {
                self.build_graphs.insertAssumeCapacity(i, removed);
                return err;
            };
            removed.deinit(self.gpa);
            self.bumpRevision();
            return true;
        }
    }
    return false;
}

/// Clears all per-root BSP module graphs while preserving manual registrations (e.g. `builtin`).
pub fn clearAllBuildRootModuleGraphs(self: *Store) !void {
    if (self.build_graphs.items.len == 0) return;
    var old_graphs = self.build_graphs;
    self.build_graphs = .empty;
    self.rebuildModuleGraphProjection() catch |err| {
        self.build_graphs = old_graphs;
        return err;
    };
    for (old_graphs.items) |*bg| bg.deinit(self.gpa);
    old_graphs.deinit(self.gpa);
    self.bumpRevision();
}

/// Builds the complete module-graph projection into temporary maps/lists first and swaps
/// atomically into `self` on success, guaranteeing zero half-destroyed state under OOM.
fn rebuildModuleGraphProjection(self: *Store) !void {
    var next_module_roots: std.StringHashMapUnmanaged([]u8) = .empty;
    errdefer {
        var it = next_module_roots.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        next_module_roots.deinit(self.gpa);
    }

    var next_scoped_imports: std.ArrayList(ScopedImportEdge) = .empty;
    errdefer {
        for (next_scoped_imports.items) |edge| {
            self.gpa.free(edge.owner_scope);
            self.gpa.free(edge.import_name);
            self.gpa.free(edge.target_root_path);
        }
        next_scoped_imports.deinit(self.gpa);
    }

    var next_scoped_head: std.StringHashMapUnmanaged(u32) = .empty;
    errdefer next_scoped_head.deinit(self.gpa);

    // 1. Re-apply manual roots (e.g. `builtin`).
    var m_it = self.manual_module_roots.iterator();
    while (m_it.next()) |entry| {
        _ = try putOwnedStringMap(self.gpa, &next_module_roots, entry.key_ptr.*, entry.value_ptr.*);
    }

    // 2. Apply all persisted per-`build_root` BSP graphs in deterministic sorted order.
    for (self.build_graphs.items) |bg| {
        for (bg.in_memory) |im| {
            const uri = try uri_mod.pathToUri(self.gpa, im.virtual_path);
            defer self.gpa.free(uri);
            const already_open = if (self.uri_to_id.get(uri) orelse self.path_to_id.get(im.virtual_path)) |did|
                self.getDoc(did).is_open
            else
                false;
            if (!already_open) {
                const doc_id = try self.openDocument(uri, null, im.source);
                self.getDoc(doc_id).is_open = false;
            }
            _ = try putOwnedStringMap(self.gpa, &next_module_roots, im.name, im.virtual_path);
        }
        for (bg.modules) |m| {
            _ = try putOwnedStringMap(self.gpa, &next_module_roots, m.name, m.root_source_path);
            _ = try self.reloadClosedDocFromDisk(m.root_source_path);
        }
        for (bg.scoped_imports) |edge| {
            _ = try upsertScopedEdge(
                self.gpa,
                &next_scoped_imports,
                edge.owner_scope,
                edge.import_name,
                edge.target_root_path,
                edge.is_file_scope,
            );
        }
    }

    try rebuildScopedImportIndexInto(self.gpa, next_scoped_imports.items, &next_scoped_head);

    // Commit atomically (infallible swap + free old projection).
    var old_mod_it = self.module_roots.iterator();
    while (old_mod_it.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.*);
    }
    self.module_roots.deinit(self.gpa);
    self.module_roots = next_module_roots;

    self.scoped_import_head.deinit(self.gpa);
    self.scoped_import_head = next_scoped_head;

    for (self.scoped_imports.items) |edge| {
        self.gpa.free(edge.owner_scope);
        self.gpa.free(edge.import_name);
        self.gpa.free(edge.target_root_path);
    }
    self.scoped_imports.deinit(self.gpa);
    self.scoped_imports = next_scoped_imports;
}

/// Walks `root_dir` via Zig 0.17 `std.Io.Dir.walkSelectively`, pruning build/VCS caches
/// (`.zig-cache`, `zig-pkg`, `zig-out`, `.git`, `.hg`, `node_modules`) without descending into
/// them, and loads up to `max_files` `.zig` files into the workspace without overwriting open docs.
/// Returns the number of newly loaded `.zig` files.
pub fn indexWorkspaceDir(self: *Store, root_dir: []const u8, max_files: usize) !usize {
    const io = self.io orelse return 0;
    if (max_files == 0) return 0;

    const abs_root = try self.normalizeWorkspacePath(root_dir);
    defer self.gpa.free(abs_root);

    var dir = Io.Dir.cwd().openDir(io, abs_root, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var walker = try dir.walkSelectively(self.gpa);
    defer {
        while (walker.stack.items.len > 1) walker.leave(io);
        walker.deinit();
    }

    var loaded: usize = 0;
    while (loaded < max_files) {
        const maybe_entry = walker.next(io) catch continue;
        const entry = maybe_entry orelse break;

        switch (entry.kind) {
            .directory => {
                if (isIgnoredWorkspaceDir(entry.basename)) continue;
                walker.enter(io, entry) catch {};
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;
                const abs_path = try std.Io.Dir.path.resolve(self.gpa, &.{ abs_root, entry.path });
                defer self.gpa.free(abs_path);
                if (self.path_to_id.contains(abs_path)) continue;
                if (try self.loadFileFromDisk(abs_path)) |_| {
                    loaded += 1;
                }
            },
            else => {},
        }
    }
    return loaded;
}

pub const WatchedFileKind = enum(u8) {
    created = 1,
    changed = 2,
    deleted = 3,
};

/// Handles `workspace/didChangeWatchedFiles` notifications for on-disk file mutations.
/// Never overwrites currently open editor buffers; reloads closed docs on disk change,
/// evicts closed deleted docs from lookup tables (preserving `DocId` stability), and bumps revision.
pub fn handleWatchedFileChange(self: *Store, abs_path: []const u8, kind: WatchedFileKind) !void {
    const normalized = try self.normalizeWorkspacePath(abs_path);
    defer self.gpa.free(normalized);

    switch (kind) {
        .created => {
            if (self.path_to_id.contains(normalized)) {
                _ = try self.reloadClosedDocFromDisk(normalized);
            } else if (std.mem.endsWith(u8, normalized, ".zig") and !self.isIgnoredWatchedPath(normalized)) {
                if ((try self.loadFileFromDisk(normalized)) != null) {
                    self.bumpRevision();
                }
            }
        },
        .changed => {
            _ = try self.reloadClosedDocFromDisk(normalized);
        },
        .deleted => {
            if (self.path_to_id.get(normalized)) |doc_id| {
                const doc = self.getDoc(doc_id);
                if (doc.is_open) return;
                self.evictDocument(doc);
                self.bumpRevision();
            }
        },
    }
}

fn reloadClosedDocFromDisk(self: *Store, path: []const u8) !bool {
    const doc_id = self.path_to_id.get(path) orelse return false;
    const doc = self.getDoc(doc_id);
    if (doc.is_open) return false;
    const io = self.io orelse return false;
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(16 * 1024 * 1024)) catch return false;
    defer self.gpa.free(bytes);
    const prev_rev = doc.revision;
    try self.replaceDocumentSource(doc, bytes);
    return doc.revision != prev_rev;
}

fn isIgnoredWatchedPath(self: *const Store, abs_path: []const u8) bool {
    if (self.root_path) |root| {
        if (isPathUnderDir(abs_path, root)) {
            var it = std.mem.splitScalar(u8, abs_path[root.len..], std.Io.Dir.path.sep);
            while (it.next()) |comp| {
                if (isIgnoredWorkspaceDir(comp)) return true;
            }
            return false;
        }
    }
    var it = std.mem.splitScalar(u8, abs_path, std.Io.Dir.path.sep);
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".git") or std.mem.eql(u8, comp, ".hg") or std.mem.eql(u8, comp, "node_modules")) {
            return true;
        }
    }
    return false;
}

fn isIgnoredWorkspaceDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-pkg") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".hg") or
        std.mem.eql(u8, name, "node_modules");
}

fn normalizeWorkspacePath(self: *const Store, raw_path: []const u8) ![]u8 {
    return if (!std.Io.Dir.path.isAbsolute(raw_path) and self.root_path != null)
        try std.Io.Dir.path.resolve(self.gpa, &.{ self.root_path.?, raw_path })
    else
        try std.Io.Dir.path.resolve(self.gpa, &.{raw_path});
}

pub const isPathUnderDir = uri_mod.isPathUnderDir;

pub fn bumpRevision(self: *Store) void {
    self.revision += 1;
    // Eagerly clear user-revision caches and advance `env_generation` so borrowed slices
    // and stale `TypeEnvId` handles can never dangle or ABA-collide across edits.
    // `std_expr_cache` is retained across user edits (and invalidated on stdlib/builtin edits).
    self.expr_cache.clearRetainingCapacity();
    self.type_envs.clearRetainingCapacity();
    self.type_env_map.clearRetainingCapacity();
    self.anytype_cache.clearRetainingCapacity();
    self.env_generation +%= 1;
    if (self.env_generation == 0) self.env_generation = 1;
}

pub fn getDoc(self: *const Store, id: DocId) *Document {
    return self.docs.items[@backingInt(id)];
}

pub fn findByUri(self: *const Store, uri: []const u8) ?DocId {
    return self.uri_to_id.get(uri);
}

pub fn findByPath(self: *const Store, path: []const u8) ?DocId {
    return self.path_to_id.get(path);
}

/// Opens (or updates) a document in the workspace with explicit UTF-8 text.
pub fn openDocument(self: *Store, uri: []const u8, version: ?i64, text: []const u8) !DocId {
    if (text.len > max_document_bytes) return error.DocumentTooLarge;
    if (self.uri_to_id.get(uri)) |existing_id| {
        const doc = self.getDoc(existing_id);
        try self.replaceDocumentSource(doc, text);
        doc.is_deleted = false;
        doc.is_open = true;
        doc.version = version;
        return existing_id;
    }

    const path = uri_mod.uriToPath(self.gpa, uri) catch |err| switch (err) {
        error.UnsupportedUriScheme => try self.gpa.print("/<zls-virtual>/{s}", .{uri}),
        error.OutOfMemory => return error.OutOfMemory,
    };

    if (self.path_to_id.get(path)) |existing_id| {
        self.gpa.free(path);
        const doc = self.getDoc(existing_id);
        // Register differently-encoded alias URI so subsequent `applyChanges(uri)`/`closeDocument(uri)` hit.
        if (!self.uri_to_id.contains(uri)) {
            const alias_dup = try self.gpa.dupe(u8, uri);
            errdefer self.gpa.free(alias_dup);
            try self.alias_uris.ensureUnusedCapacity(self.gpa, 1);
            try self.uri_to_id.put(self.gpa, alias_dup, existing_id);
            self.alias_uris.appendAssumeCapacity(alias_dup);
        }
        try self.replaceDocumentSource(doc, text);
        doc.is_deleted = false;
        doc.is_open = true;
        doc.version = version;
        return existing_id;
    }

    return try self.insertUntrackedDocument(uri, path, version, text, true, true);
}

fn allocSourceWithHeadroom(gpa: Allocator, text: []const u8, extra_headroom: bool) Allocator.Error!struct { slice: [:0]u8, cap: usize } {
    const headroom: usize = if (extra_headroom) @min(text.len / 4 + 64, 64 * 1024) else 0;
    const cap = text.len + 1 + headroom;
    const raw = try gpa.alloc(u8, cap);
    @memcpy(raw[0..text.len], text);
    raw[text.len] = 0;
    return .{
        .slice = raw[0..text.len :0],
        .cap = cap,
    };
}

fn freeDocSource(gpa: Allocator, doc: *Document) void {
    if (doc.source_cap > 0) {
        gpa.free(doc.source.ptr[0..doc.source_cap]);
        doc.source_cap = 0;
    } else if (doc.source.len > 0) {
        gpa.free(doc.source);
    }
}

/// Evicts a deleted/closed-nonexistent document from lookup tables, marks it as a tombstone,
/// and releases its backing source buffer so multi-MB buffers are never pinned forever.
fn evictDocument(self: *Store, doc: *Document) void {
    if (self.isStdLibDoc(doc.id)) self.invalidateStdCache();
    _ = self.path_to_id.remove(doc.path);
    _ = self.uri_to_id.remove(doc.uri);
    var ai: usize = 0;
    while (ai < self.alias_uris.items.len) {
        const a_uri = self.alias_uris.items[ai];
        if (self.uri_to_id.get(a_uri) == doc.id) {
            _ = self.uri_to_id.remove(a_uri);
            _ = self.alias_uris.swapRemove(ai);
            self.gpa.free(a_uri);
        } else {
            ai += 1;
        }
    }
    doc.invalidateDerived(self.gpa);
    freeDocSource(self.gpa, doc);
    doc.source = @constCast("");
    doc.source_cap = 0;
    doc.line_index.deinit(self.gpa);
    doc.line_index = .{};
    doc.content_hash = std.hash.Wyhash.hash(0, "");
    doc.is_open = false;
    doc.is_deleted = true;
    doc.version = null;
    doc.revision += 1;
}

fn insertUntrackedDocument(
    self: *Store,
    uri: []const u8,
    owned_path: []u8,
    version: ?i64,
    text: []const u8,
    is_open: bool,
    bump_rev: bool,
) !DocId {
    errdefer self.gpa.free(owned_path);

    const id: DocId = @fromBackingInt(@as(u32, @intCast(self.docs.items.len)));
    const doc = try self.gpa.create(Document);
    errdefer self.gpa.destroy(doc);

    const uri_owned = try self.gpa.dupe(u8, uri);
    errdefer self.gpa.free(uri_owned);
    const src_buf = try allocSourceWithHeadroom(self.gpa, text, is_open);
    errdefer self.gpa.free(src_buf.slice.ptr[0..src_buf.cap]);
    const line_index = try LineIndex.build(self.gpa, src_buf.slice);
    errdefer {
        var li = line_index;
        li.deinit(self.gpa);
    }

    doc.* = .{
        .id = id,
        .uri = uri_owned,
        .path = owned_path,
        .source = src_buf.slice,
        .source_cap = src_buf.cap,
        .version = version,
        .is_open = is_open,
        .content_hash = std.hash.Wyhash.hash(0, src_buf.slice),
        .revision = 1,
        .line_index = line_index,
    };

    try self.docs.ensureUnusedCapacity(self.gpa, 1);
    try self.uri_to_id.ensureUnusedCapacity(self.gpa, 1);
    try self.path_to_id.ensureUnusedCapacity(self.gpa, 1);

    self.docs.appendAssumeCapacity(doc);
    self.uri_to_id.putAssumeCapacity(doc.uri, id);
    self.path_to_id.putAssumeCapacity(doc.path, id);
    if (bump_rev) self.bumpRevision();
    return id;
}

/// Applies one or more incremental or full-document edits from `textDocument/didChange`.
/// Fast path: single incremental edits patch `doc.source` and `doc.line_index` IN PLACE
/// with ZERO heap allocations whenever existing buffer capacity suffices.
pub fn applyChanges(self: *Store, uri: []const u8, version: ?i64, changes: []const TextChange) !?DocId {
    const id = self.uri_to_id.get(uri) orelse return null;
    const doc = self.getDoc(id);

    if (changes.len == 0) {
        doc.version = version;
        return id;
    }
    if (changes.len == 1 and changes[0].range == null) {
        try self.replaceDocumentSource(doc, changes[0].text);
        doc.version = version;
        return id;
    }

    // Zero-alloc in-place fast path for single incremental edit (the 99% typing case).
    if (changes.len == 1 and changes[0].range != null) {
        const range = changes[0].range.?;
        const text = changes[0].text;
        const start = doc.line_index.positionToByteOffset(doc.source, range.start);
        const end = doc.line_index.positionToByteOffset(doc.source, range.end);
        const safe_start = @min(start, @as(u32, @intCast(doc.source.len)));
        const safe_end = @max(safe_start, @min(end, @as(u32, @intCast(doc.source.len))));
        if (std.mem.eql(u8, doc.source[safe_start..safe_end], text)) {
            doc.version = version;
            return id;
        }

        const old_len = doc.source.len;
        const removed_len: usize = safe_end - safe_start;
        const new_len = old_len - removed_len + text.len;
        if (new_len > max_document_bytes) return error.DocumentTooLarge;
        const tail_len = old_len - safe_end;

        if (new_len + 1 <= doc.source_cap) {
            try doc.line_index.applyEdit(self.gpa, safe_start, safe_end, text);
            if (self.isStdLibDoc(id)) self.invalidateStdCache();
            doc.invalidateDerived(self.gpa);
            const raw = doc.source.ptr[0..doc.source_cap];
            const dst_tail = safe_start + text.len;
            if (tail_len > 0) {
                if (dst_tail < safe_end) {
                    std.mem.copyForwards(u8, raw[dst_tail..][0..tail_len], raw[safe_end..][0..tail_len]);
                } else if (dst_tail > safe_end) {
                    std.mem.copyBackwards(u8, raw[dst_tail..][0..tail_len], raw[safe_end..][0..tail_len]);
                }
            }
            if (text.len > 0) {
                @memcpy(raw[safe_start..][0..text.len], text);
            }
            raw[new_len] = 0;
            doc.source = raw[0..new_len :0];
            doc.content_hash = std.hash.Wyhash.hash(0, doc.source);
            doc.version = version;
            doc.revision += 1;
            self.bumpRevision();
            return id;
        } else {
            const new_cap = new_len + 1 + @min(new_len / 2 + 64, 64 * 1024);
            const new_raw = try self.gpa.alloc(u8, new_cap);
            errdefer self.gpa.free(new_raw);
            if (safe_start > 0) @memcpy(new_raw[0..safe_start], doc.source[0..safe_start]);
            if (text.len > 0) @memcpy(new_raw[safe_start..][0..text.len], text);
            if (tail_len > 0) @memcpy(new_raw[safe_start + text.len ..][0..tail_len], doc.source[safe_end..][0..tail_len]);
            new_raw[new_len] = 0;

            try doc.line_index.applyEdit(self.gpa, safe_start, safe_end, text);
            if (self.isStdLibDoc(id)) self.invalidateStdCache();
            doc.invalidateDerived(self.gpa);
            freeDocSource(self.gpa, doc);
            doc.source = new_raw[0..new_len :0];
            doc.source_cap = new_cap;
            doc.content_hash = std.hash.Wyhash.hash(0, doc.source);
            doc.version = version;
            doc.revision += 1;
            self.bumpRevision();
            return id;
        }
    }

    // Multi-change batch path.
    var start_idx: usize = 0;
    for (changes, 0..) |chg, i| {
        if (chg.range == null) start_idx = i;
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.gpa);

    var cur_li: LineIndex = .{};
    var owned_li = false;
    defer if (owned_li) cur_li.deinit(self.gpa);

    if (changes[start_idx].range == null) {
        const text = changes[start_idx].text;
        if (text.len > max_document_bytes) return error.DocumentTooLarge;
        try buf.ensureTotalCapacity(self.gpa, text.len + 1);
        buf.appendSliceAssumeCapacity(text);
        cur_li = try LineIndex.build(self.gpa, buf.items);
        owned_li = true;
        start_idx += 1;
    } else {
        try buf.ensureTotalCapacity(self.gpa, doc.source.len + 1);
        buf.appendSliceAssumeCapacity(doc.source);
        cur_li = try doc.line_index.clone(self.gpa);
        owned_li = true;
    }

    var any_applied = (start_idx > 0);
    for (changes[start_idx..]) |chg| {
        if (chg.range) |range| {
            const start = cur_li.positionToByteOffset(buf.items, range.start);
            const end = cur_li.positionToByteOffset(buf.items, range.end);
            const safe_start = @min(start, @as(u32, @intCast(buf.items.len)));
            const safe_end = @max(safe_start, @min(end, @as(u32, @intCast(buf.items.len))));

            if (std.mem.eql(u8, buf.items[safe_start..safe_end], chg.text)) continue;
            if (buf.items.len - (safe_end - safe_start) + chg.text.len > max_document_bytes) {
                return error.DocumentTooLarge;
            }

            try buf.replaceRange(self.gpa, safe_start, safe_end - safe_start, chg.text);
            try cur_li.applyEdit(self.gpa, safe_start, safe_end, chg.text);
            any_applied = true;
        } else {
            if (chg.text.len > max_document_bytes) return error.DocumentTooLarge;
            buf.clearRetainingCapacity();
            try buf.appendSlice(self.gpa, chg.text);
            cur_li.deinit(self.gpa);
            cur_li = try LineIndex.build(self.gpa, buf.items);
            any_applied = true;
        }
    }

    if (any_applied) {
        const new_hash = std.hash.Wyhash.hash(0, buf.items);
        if (new_hash != doc.content_hash or buf.items.len != doc.source.len or !std.mem.eql(u8, buf.items, doc.source)) {
            const next_buf = try allocSourceWithHeadroom(self.gpa, buf.items, doc.is_open);
            if (self.isStdLibDoc(id)) self.invalidateStdCache();
            doc.invalidateDerived(self.gpa);
            freeDocSource(self.gpa, doc);
            doc.line_index.deinit(self.gpa);
            doc.source = next_buf.slice;
            doc.source_cap = next_buf.cap;
            doc.line_index = cur_li;
            doc.content_hash = new_hash;
            doc.revision += 1;
            owned_li = false;
            self.bumpRevision();
        }
    }
    doc.version = version;
    return id;
}

pub fn closeDocument(self: *Store, uri: []const u8) void {
    const id = self.uri_to_id.get(uri) orelse return;
    const doc = self.getDoc(id);
    doc.is_open = false;
    doc.version = null;

    const io = self.io orelse return;
    if (std.mem.startsWith(u8, doc.path, "/<zls-virtual>/")) return;

    if (Io.Dir.cwd().readFileAlloc(io, doc.path, self.gpa, .limited(16 * 1024 * 1024))) |bytes| {
        defer self.gpa.free(bytes);
        self.replaceDocumentSource(doc, bytes) catch {};
    } else |_| {
        // File does not exist on disk (untitled or deleted): evict & release backing buffer.
        self.evictDocument(doc);
        self.bumpRevision();
    }
}

fn replaceDocumentSource(self: *Store, doc: *Document, text: []const u8) !void {
    if (text.len > max_document_bytes) return error.DocumentTooLarge;
    const new_hash = std.hash.Wyhash.hash(0, text);
    if (text.len == doc.source.len and new_hash == doc.content_hash and std.mem.eql(u8, text, doc.source)) return;

    const line_index = try LineIndex.build(self.gpa, text);
    errdefer {
        var li = line_index;
        li.deinit(self.gpa);
    }

    if (text.len + 1 <= doc.source_cap) {
        if (self.isStdLibDoc(doc.id)) self.invalidateStdCache();
        doc.invalidateDerived(self.gpa);
        const raw = doc.source.ptr[0..doc.source_cap];
        if (text.len > 0) @memcpy(raw[0..text.len], text);
        raw[text.len] = 0;
        doc.source = raw[0..text.len :0];
    } else {
        const next_buf = try allocSourceWithHeadroom(self.gpa, text, doc.is_open);
        if (self.isStdLibDoc(doc.id)) self.invalidateStdCache();
        doc.invalidateDerived(self.gpa);
        freeDocSource(self.gpa, doc);
        doc.source = next_buf.slice;
        doc.source_cap = next_buf.cap;
    }

    doc.line_index.deinit(self.gpa);
    doc.line_index = line_index;
    doc.content_hash = new_hash;
    doc.revision += 1;
    self.bumpRevision();
}

/// Lazily loads a file from disk if not already tracked in memory.
/// Read-only disk loads intentionally do NOT bump `self.revision`, preserving
/// active `TypeEnvId` handles and revision caches during cross-file type resolution.
pub fn loadFileFromDisk(self: *Store, abs_path: []const u8) Allocator.Error!?DocId {
    if (self.path_to_id.get(abs_path)) |id| return id;
    if (!self.allow_disk_load) return null;
    const io = self.io orelse return null;

    const bytes = Io.Dir.cwd().readFileAlloc(io, abs_path, self.gpa, .limited(16 * 1024 * 1024)) catch return null;
    defer self.gpa.free(bytes);

    const uri = try uri_mod.pathToUri(self.gpa, abs_path);
    defer self.gpa.free(uri);

    if (self.uri_to_id.get(uri)) |existing_id| return existing_id;

    const path_owned = uri_mod.uriToPath(self.gpa, uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedUriScheme => unreachable,
    };
    if (self.path_to_id.get(path_owned)) |existing_id| {
        self.gpa.free(path_owned);
        return existing_id;
    }
    return try self.insertUntrackedDocument(uri, path_owned, null, bytes, false, false);
}

// -----------------------------------------------------------------------------
// Lazy AST, DOD Symbol Index, and On-Demand ZIR
// -----------------------------------------------------------------------------

pub fn ensureAst(self: *Store, id: DocId) !*const Ast {
    const doc = self.getDoc(id);
    if (doc.tree == null) {
        const mode: Ast.Mode = if (std.mem.endsWith(u8, doc.path, ".zon")) .zon else .zig;
        doc.tree = try Ast.parse(self.gpa, doc.source, .{ .mode = mode });
    }
    return &doc.tree.?;
}

pub fn ensureIndex(self: *Store, id: DocId) !*const DocumentIndex {
    const doc = self.getDoc(id);
    if (doc.index == null) {
        const tree = try self.ensureAst(id);
        doc.index = try buildDocumentIndex(self.gpa, tree);
    }
    return &doc.index.?;
}

/// Generates Zig 0.17 ZIR lazily on syntax-clean `.zig` documents.
pub fn ensureZir(self: *Store, id: DocId) !?*const Zir {
    const doc = self.getDoc(id);
    switch (doc.zir) {
        .ready => |*z| return z,
        .skipped => return null,
        .uncomputed => {},
    }

    const tree = try self.ensureAst(id);
    if (tree.mode != .zig or tree.errors.len != 0) {
        doc.zir = .skipped;
        return null;
    }

    doc.zir = .{ .ready = try std.zig.AstGen.generate(self.gpa, tree.*) };
    return &doc.zir.ready;
}

// -----------------------------------------------------------------------------
// Single-Pass DOD Index Builder
// -----------------------------------------------------------------------------

const IndexBuilder = struct {
    const max_ast_depth: u16 = 64;

    gpa: Allocator,
    tree: *const Ast,
    depth: u16 = 0,
    scopes: std.ArrayList(Scope) = .empty,
    /// Single flat staging buffer sorted into per-scope contiguous slices via 2-pass counting sort
    /// (replaces O(N_scopes) heap `ArrayList` allocations with 1 flat staging allocation!).
    staged_decls: std.ArrayList(Decl) = .empty,
    imports: std.ArrayList(ImportRef) = .empty,
    /// Optional visited-node bitset allocated ONLY when `tree.errors.len > 0` to recover orphan AST nodes.
    visited_nodes: ?std.bit_set.Dynamic = null,

    const tuple_field_names = [_][]const u8{
        "0",  "1",  "2",  "3",  "4",  "5",  "6",  "7",
        "8",  "9",  "10", "11", "12", "13", "14", "15",
        "16", "17", "18", "19", "20", "21", "22", "23",
        "24", "25", "26", "27", "28", "29", "30", "31",
    };

    fn deinit(self: *IndexBuilder) void {
        if (self.visited_nodes) |*vn| vn.deinit(self.gpa);
        self.staged_decls.deinit(self.gpa);
        self.scopes.deinit(self.gpa);
        self.imports.deinit(self.gpa);
    }

    fn markVisited(self: *IndexBuilder, node: Ast.Node.Index) void {
        if (self.visited_nodes) |*vn| {
            const idx: usize = @backingInt(node);
            if (idx < vn.bit_length) vn.set(idx);
        }
    }

    fn isInsideTestScope(self: *const IndexBuilder, scope: ScopeIndex) bool {
        var cur: ?ScopeIndex = scope;
        while (cur) |sidx| {
            const sc = self.scopes.items[@backingInt(sidx)];
            if (sc.kind == .test_decl) return true;
            cur = sc.parent.unwrap();
        }
        return false;
    }

    fn pushScope(self: *IndexBuilder, scope: Scope) !ScopeIndex {
        const idx: ScopeIndex = @fromBackingInt(@as(u32, @intCast(self.scopes.items.len)));
        try self.scopes.append(self.gpa, scope);
        return idx;
    }

    fn addDecl(self: *IndexBuilder, scope: ScopeIndex, decl: Decl) !void {
        var d = decl;
        d.scope = scope;
        try self.staged_decls.append(self.gpa, d);
    }

    fn finish(self: *IndexBuilder) !DocumentIndex {
        const total_decls = self.staged_decls.items.len;
        const flat_decls = try self.gpa.alloc(Decl, total_decls);
        errdefer self.gpa.free(flat_decls);

        // Pass 1: count declarations per scope.
        for (self.staged_decls.items) |d| {
            self.scopes.items[@backingInt(d.scope)].decls_len += 1;
        }

        // Prefix sum to compute contiguous `decls_start` slices and hash table sizing.
        var cursor: u32 = 0;
        var total_hash_slots: usize = 0;
        for (self.scopes.items) |*sc| {
            const len = sc.decls_len;
            sc.decls_start = cursor;
            cursor += len;
            sc.decls_len = 0;
            if (len > DocumentIndex.hash_threshold) {
                total_hash_slots += std.math.ceilPowerOfTwoAssert(u32, len * 2);
            }
        }

        // Pass 2: scatter declarations into their scope's contiguous slice (preserving exact order).
        for (self.staged_decls.items) |d| {
            const sc = &self.scopes.items[@backingInt(d.scope)];
            flat_decls[sc.decls_start + sc.decls_len] = d;
            sc.decls_len += 1;
        }

        const decl_hash_table: []u32 = if (total_hash_slots > 0)
            try self.gpa.alloc(u32, total_hash_slots)
        else
            &.{};
        errdefer self.gpa.free(decl_hash_table);
        if (decl_hash_table.len > 0) {
            @memset(decl_hash_table, DocumentIndex.empty_hash_slot);
            var h_cursor: u32 = 0;
            for (self.scopes.items) |*sc| {
                if (sc.decls_len <= DocumentIndex.hash_threshold) continue;
                const cap = std.math.ceilPowerOfTwoAssert(u32, sc.decls_len * 2);
                const mask = cap - 1;
                sc.hash_start = h_cursor;
                sc.hash_mask = mask;
                const table = decl_hash_table[h_cursor..][0..cap];

                var off: u32 = 0;
                while (off < sc.decls_len) : (off += 1) {
                    const d_idx = sc.decls_start + off;
                    if (!flat_decls[d_idx].kind.isLookupable()) continue;
                    const name = flat_decls[d_idx].name;
                    var slot: u32 = @as(u32, @truncate(std.hash.Wyhash.hash(0, name))) & mask;
                    while (true) {
                        const existing = table[slot];
                        if (existing == DocumentIndex.empty_hash_slot) {
                            table[slot] = d_idx;
                            break;
                        }
                        if (std.mem.eql(u8, flat_decls[existing].name, name)) {
                            // Preserve first-declaration precedence identical to linear scan.
                            break;
                        }
                        slot = (slot + 1) & mask;
                    }
                }
                h_cursor += cap;
            }
        }

        // Build flat child-scope arrays sorted by `start_byte` for O(depth * log(k)) `findScopeAt`.
        const num_scopes = self.scopes.items.len;
        const total_children: usize = if (num_scopes > 1) num_scopes - 1 else 0;
        const scope_children: []ScopeIndex = if (total_children > 0)
            try self.gpa.alloc(ScopeIndex, total_children)
        else
            &.{};
        errdefer self.gpa.free(scope_children);

        var strictly_nested = true;
        if (total_children > 0) {
            for (self.scopes.items[1..]) |sc| {
                if (sc.parent.unwrap()) |p| {
                    self.scopes.items[@backingInt(p)].children_len += 1;
                } else {
                    strictly_nested = false;
                }
            }
            var c_cursor: u32 = 0;
            for (self.scopes.items) |*sc| {
                sc.children_start = c_cursor;
                c_cursor += sc.children_len;
                sc.children_len = 0;
            }
            for (self.scopes.items[1..], 1..) |sc, si| {
                if (sc.parent.unwrap()) |p| {
                    const parent = &self.scopes.items[@backingInt(p)];
                    scope_children[parent.children_start + parent.children_len] = @fromBackingInt(@as(u32, @intCast(si)));
                    parent.children_len += 1;
                }
            }

            // Insertion-sort each parent's direct children by `start_byte` (already nearly sorted)
            // and verify strict disjoint nesting so binary-search descent is 100% exact.
            for (self.scopes.items) |parent| {
                if (parent.children_len == 0) continue;
                const children = scope_children[parent.children_start..][0..parent.children_len];
                var i: usize = 1;
                while (i < children.len) : (i += 1) {
                    const key = children[i];
                    const key_start = self.scopes.items[@backingInt(key)].start_byte;
                    var j: usize = i;
                    while (j > 0 and self.scopes.items[@backingInt(children[j - 1])].start_byte > key_start) : (j -= 1) {
                        children[j] = children[j - 1];
                    }
                    children[j] = key;
                }

                var prev_end: u32 = 0;
                for (children, 0..) |ch, ci| {
                    const cs = self.scopes.items[@backingInt(ch)];
                    if (cs.start_byte < parent.start_byte or cs.end_byte > parent.end_byte or cs.start_byte > cs.end_byte) {
                        strictly_nested = false;
                        break;
                    }
                    if (ci > 0 and prev_end > cs.start_byte) {
                        strictly_nested = false;
                        break;
                    }
                    prev_end = cs.end_byte;
                }
            }
        }

        const scopes = try self.scopes.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(scopes);
        const imports = try self.imports.toOwnedSlice(self.gpa);

        return .{
            .scopes = scopes,
            .decls = flat_decls,
            .imports = imports,
            .scope_children = scope_children,
            .decl_hash_table = decl_hash_table,
            .scopes_strictly_nested = strictly_nested,
        };
    }

    fn nodeSpanBytes(self: *const IndexBuilder, node: Ast.Node.Index) struct { start: u32, end: u32 } {
        const tree = self.tree;
        switch (tree.nodeTag(node)) {
            .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                var pbuf: [1]Ast.Node.Index = undefined;
                if (tree.fullFnProto(&pbuf, node)) |fp| {
                    if (fp.ast.return_type == .none) {
                        const mt = tree.nodeMainToken(node);
                        const s = tree.tokenStart(mt);
                        const l: u32 = @intCast(tree.tokenSlice(mt).len);
                        return .{ .start = s, .end = s + l };
                    }
                }
            },
            else => {},
        }
        const first_tok = tree.firstToken(node);
        const last_tok = tree.lastToken(node);
        const start = tree.tokenStart(first_tok);
        const last_start = tree.tokenStart(last_tok);
        const last_len: u32 = @intCast(tree.tokenSlice(last_tok).len);
        return .{ .start = start, .end = last_start + last_len };
    }

    fn indexContainerMembers(self: *IndexBuilder, scope: ScopeIndex, members: []const Ast.Node.Index) Allocator.Error!void {
        var tuple_idx: usize = 0;
        for (members) |member| {
            const tag = self.tree.nodeTag(member);
            if (tag == .container_field_init or tag == .container_field_align or tag == .container_field) {
                if (self.tree.fullContainerField(member)) |raw_cf| {
                    var cf = raw_cf;
                    const parent_kind = self.scopes.items[@backingInt(scope)].kind;
                    if (parent_kind == .container_enum or parent_kind == .container_union) {
                        cf.convertToNonTupleLike(self.tree);
                    }
                    if (cf.ast.tuple_like and parent_kind == .container_struct) {
                        self.markVisited(member);
                        var body_scope: OptionalScope = .none;
                        var indexed_type = false;
                        if (cf.ast.type_expr.unwrap()) |te| {
                            const te_tag = self.tree.nodeTag(te);
                            if (isContainerDeclTag(te_tag)) {
                                body_scope = (try self.indexContainerNode(scope, te)).toOptional();
                                indexed_type = true;
                            } else if (te_tag == .error_set_decl) {
                                body_scope = (try self.indexErrorSetNode(scope, te)).toOptional();
                                indexed_type = true;
                            }
                        }
                        if (tuple_idx < tuple_field_names.len) {
                            try self.addDecl(scope, .{
                                .name = tuple_field_names[tuple_idx],
                                .kind = .container_field,
                                .is_pub = !self.isInsideTestScope(scope),
                                .scope = scope,
                                .body_scope = body_scope,
                                .node = member,
                                .name_token = cf.ast.main_token,
                                .type_node = cf.ast.type_expr,
                                .init_node = cf.ast.value_expr,
                            });
                        }
                        tuple_idx += 1;
                        if (!indexed_type) {
                            if (cf.ast.type_expr.unwrap()) |te| try self.indexExpr(scope, te);
                        }
                        if (cf.ast.value_expr.unwrap()) |ve| try self.indexExpr(scope, ve);
                        continue;
                    }
                }
            }
            if (tag == .@"comptime") {
                self.markVisited(member);
                const body = self.tree.nodeData(member).node;
                const before_scopes = self.scopes.items.len;
                try self.indexExpr(scope, body);
                const bscope: OptionalScope = if (self.scopes.items.len > before_scopes)
                    @fromBackingInt(@as(u32, @intCast(before_scopes)))
                else
                    .none;
                try self.addDecl(scope, .{
                    .name = "comptime",
                    .kind = .comptime_block,
                    .is_pub = false,
                    .scope = scope,
                    .body_scope = bscope,
                    .node = member,
                    .name_token = self.tree.nodeMainToken(member),
                    .init_node = body.toOptional(),
                });
                continue;
            }
            try self.indexNode(scope, member);
        }
    }

    fn indexAssignDestructure(self: *IndexBuilder, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!void {
        const tree = self.tree;
        self.markVisited(node);
        const ad = tree.assignDestructure(node);
        try self.indexExpr(scope, ad.ast.value_expr);
        for (ad.ast.variables) |var_node| {
            self.markVisited(var_node);
            if (tree.fullVarDecl(var_node)) |vd| {
                const name_tok = vd.ast.mut_token + 1;
                if (name_tok < tree.tokens.len and tree.tokenTag(name_tok) == .identifier) {
                    const name = stripQuotedIdent(tree.tokenSlice(name_tok));
                    const is_const = tree.tokenTag(vd.ast.mut_token) == .keyword_const;
                    if (vd.ast.type_node.unwrap()) |tn| try self.indexExpr(scope, tn);
                    try self.addDecl(scope, .{
                        .name = name,
                        .kind = if (is_const) .constant else .variable,
                        .is_pub = false,
                        .scope = scope,
                        .node = var_node,
                        .name_token = name_tok,
                        .type_node = vd.ast.type_node,
                        .init_node = node.toOptional(),
                    });
                }
            } else {
                try self.indexExpr(scope, var_node);
            }
        }
    }

    fn indexNode(self: *IndexBuilder, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!void {
        if (self.depth >= max_ast_depth) return;
        self.depth += 1;
        defer self.depth -= 1;

        self.markVisited(node);
        const tree = self.tree;
        const tag = tree.nodeTag(node);
        switch (tag) {
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                if (tree.fullVarDecl(node)) |vd| {
                    const name_tok = vd.ast.mut_token + 1;
                    if (name_tok < tree.tokens.len and tree.tokenTag(name_tok) == .identifier) {
                        const name = stripQuotedIdent(tree.tokenSlice(name_tok));
                        const is_const = tree.tokenTag(vd.ast.mut_token) == .keyword_const;
                        const is_pub = vd.visib_token != null;
                        var kind: DeclKind = if (is_const) .constant else .variable;
                        var body_scope: OptionalScope = .none;

                        if (vd.ast.init_node.unwrap()) |init_n| {
                            const init_tag = tree.nodeTag(init_n);
                            if (isContainerDeclTag(init_tag)) {
                                const ckind = containerKindFromToken(tree, init_n);
                                kind = switch (ckind) {
                                    .container_struct => .type_struct,
                                    .container_enum => .type_enum,
                                    .container_union => .type_union,
                                    .container_opaque => .type_opaque,
                                    else => kind,
                                };
                                body_scope = (try self.indexContainerNode(scope, init_n)).toOptional();
                            } else if (init_tag == .error_set_decl) {
                                body_scope = (try self.indexErrorSetNode(scope, init_n)).toOptional();
                            } else {
                                if (extractImportSpecifier(tree, init_n) != null) {
                                    kind = .import_alias;
                                }
                                try self.indexExpr(scope, init_n);
                            }
                        }

                        try self.addDecl(scope, .{
                            .name = name,
                            .kind = kind,
                            .is_pub = is_pub,
                            .scope = scope,
                            .body_scope = body_scope,
                            .node = node,
                            .name_token = name_tok,
                            .type_node = vd.ast.type_node,
                            .init_node = vd.ast.init_node,
                        });
                    }
                }
            },

            .assign_destructure => {
                try self.indexAssignDestructure(scope, node);
            },

            .container_field_init, .container_field_align, .container_field => {
                if (tree.fullContainerField(node)) |raw_cf| {
                    var cf = raw_cf;
                    const parent_kind = self.scopes.items[@backingInt(scope)].kind;
                    if (parent_kind == .container_enum or parent_kind == .container_union) {
                        cf.convertToNonTupleLike(tree);
                    }
                    const name_tok = cf.ast.main_token;
                    var indexed_type = false;
                    if (!cf.ast.tuple_like and tree.tokenTag(name_tok) == .identifier) {
                        const kind: DeclKind = if (parent_kind == .container_enum) .enum_field else .container_field;
                        var body_scope: OptionalScope = .none;
                        if (kind == .container_field) {
                            if (cf.ast.type_expr.unwrap()) |t| {
                                const t_tag = tree.nodeTag(t);
                                if (isContainerDeclTag(t_tag)) {
                                    body_scope = (try self.indexContainerNode(scope, t)).toOptional();
                                    indexed_type = true;
                                } else if (t_tag == .error_set_decl) {
                                    body_scope = (try self.indexErrorSetNode(scope, t)).toOptional();
                                    indexed_type = true;
                                }
                            }
                        }
                        try self.addDecl(scope, .{
                            .name = stripQuotedIdent(tree.tokenSlice(name_tok)),
                            .kind = kind,
                            .is_pub = !self.isInsideTestScope(scope),
                            .scope = scope,
                            .body_scope = body_scope,
                            .node = node,
                            .name_token = name_tok,
                            .type_node = cf.ast.type_expr,
                            .init_node = cf.ast.value_expr,
                        });
                    }
                    if (!indexed_type) {
                        if (cf.ast.type_expr.unwrap()) |t| try self.indexExpr(scope, t);
                    }
                    if (cf.ast.value_expr.unwrap()) |v| try self.indexExpr(scope, v);
                }
            },

            .fn_decl => {
                const pair = tree.nodeData(node).node_and_node;
                const proto_node = pair[0];
                const body_node = pair[1];
                try self.indexFn(scope, node, proto_node, body_node);
            },

            .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                try self.indexFn(scope, node, node, null);
            },

            .test_decl => {
                const opt_name = tree.nodeData(node).opt_token_and_node[0].unwrap();
                const body = tree.nodeData(node).opt_token_and_node[1];
                const span = self.nodeSpanBytes(node);
                const test_scope = try self.pushScope(.{
                    .parent = scope.toOptional(),
                    .kind = .test_decl,
                    .start_byte = span.start,
                    .end_byte = span.end,
                    .node = node.toOptional(),
                });
                const name_tok = opt_name orelse tree.nodeMainToken(node);
                const name = if (opt_name) |t| std.mem.trim(u8, tree.tokenSlice(t), "\"") else "test";
                try self.addDecl(scope, .{
                    .name = name,
                    .kind = .test_block,
                    .is_pub = false,
                    .scope = scope,
                    .body_scope = test_scope.toOptional(),
                    .node = node,
                    .name_token = name_tok,
                });
                try self.indexExpr(test_scope, body);
            },

            .@"comptime", .@"defer", .@"errdefer" => {
                try self.indexExpr(scope, tree.nodeData(node).node);
            },

            else => try self.indexExpr(scope, node),
        }
    }

    fn indexFn(
        self: *IndexBuilder,
        parent_scope: ScopeIndex,
        decl_node: Ast.Node.Index,
        proto_node: Ast.Node.Index,
        body_node: ?Ast.Node.Index,
    ) Allocator.Error!void {
        self.markVisited(decl_node);
        self.markVisited(proto_node);
        const tree = self.tree;
        var param_buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&param_buf, proto_node) orelse return;

        var span = self.nodeSpanBytes(decl_node);
        // Recovery for incomplete function bodies while typing: if syntax errors caused
        // `Ast.parse` to emit a bare `fn_proto*` followed by `{ ... }`, extend `fn_scope`
        // across the braced body so parameters remain visible inside the function!
        if (body_node == null or tree.errors.len > 0) {
            const after_proto: ?Ast.TokenIndex = if (proto.ast.return_type != .none)
                tree.lastToken(proto_node) + 1
            else
                findFnBodyLBraceToken(tree, tree.nodeMainToken(proto_node));
            if (after_proto) |lb_tok| {
                if (lb_tok < tree.tokens.len and tree.tokenTag(lb_tok) == .l_brace) {
                    var depth: i32 = 0;
                    var scan = lb_tok;
                    var last_tok = lb_tok;
                    while (scan < tree.tokens.len) : (scan += 1) {
                        const tt = tree.tokenTag(scan);
                        if (tt == .eof) break;
                        last_tok = scan;
                        if (tt == .l_brace) {
                            depth += 1;
                        } else if (tt == .r_brace) {
                            depth -= 1;
                            if (depth == 0) break;
                        }
                    }
                    const recovered_end = tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len));
                    if (recovered_end > span.end) span.end = recovered_end;
                }
            }
        }
        const fn_scope = try self.pushScope(.{
            .parent = parent_scope.toOptional(),
            .kind = .function,
            .start_byte = span.start,
            .end_byte = span.end,
            .node = decl_node.toOptional(),
        });

        // Index function parameters into `fn_scope`.
        var it = proto.iterate(tree);
        while (it.next()) |param| {
            if (param.name_token) |ntok| {
                if (tree.tokenTag(ntok) == .identifier) {
                    try self.addDecl(fn_scope, .{
                        .name = stripQuotedIdent(tree.tokenSlice(ntok)),
                        .kind = .parameter,
                        .is_pub = false,
                        .scope = fn_scope,
                        .node = param.type_expr orelse proto_node,
                        .name_token = ntok,
                        .type_node = Ast.Node.OptionalIndex.fromOptional(param.type_expr),
                    });
                }
            }
        }

        if (proto.name_token) |ntok| {
            if (tree.tokenTag(ntok) == .identifier) {
                try self.addDecl(parent_scope, .{
                    .name = stripQuotedIdent(tree.tokenSlice(ntok)),
                    .kind = .function,
                    .is_pub = proto.visib_token != null,
                    .scope = parent_scope,
                    .body_scope = fn_scope.toOptional(),
                    .node = decl_node,
                    .name_token = ntok,
                    .type_node = proto.ast.return_type,
                    .init_node = Ast.Node.OptionalIndex.fromOptional(body_node),
                });
            }
        }

        if (body_node) |body| {
            try self.indexExpr(fn_scope, body);
        }
    }

    fn indexContainerNode(self: *IndexBuilder, parent_scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!ScopeIndex {
        const tree = self.tree;
        var span = self.nodeSpanBytes(node);
        if (tree.errors.len > 0) {
            const first_tok = tree.firstToken(node);
            var lb_tok: ?Ast.TokenIndex = null;
            var scan_lb = first_tok;
            var steps: usize = 0;
            while (scan_lb < tree.tokens.len and steps < 24) : ({
                scan_lb += 1;
                steps += 1;
            }) {
                if (tree.tokenTag(scan_lb) == .l_brace) {
                    lb_tok = scan_lb;
                    break;
                }
            }
            if (lb_tok) |lbrace| {
                var depth: i32 = 0;
                var scan = lbrace;
                var last_tok = lbrace;
                while (scan < tree.tokens.len) : (scan += 1) {
                    const tt = tree.tokenTag(scan);
                    if (tt == .eof) break;
                    last_tok = scan;
                    if (tt == .l_brace) {
                        depth += 1;
                    } else if (tt == .r_brace) {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                }
                const parent_end = self.scopes.items[@backingInt(parent_scope)].end_byte;
                const recovered_end = @min(
                    tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len)),
                    parent_end,
                );
                if (recovered_end > span.end) span.end = recovered_end;
            }
        }
        const cscope = try self.pushScope(.{
            .parent = parent_scope.toOptional(),
            .kind = containerKindFromToken(tree, node),
            .start_byte = span.start,
            .end_byte = span.end,
            .node = node.toOptional(),
        });
        var buf: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buf, node)) |cd| {
            try self.indexContainerMembers(cscope, cd.ast.members);
        }
        return cscope;
    }

    fn blockSpanBytes(self: *const IndexBuilder, parent_scope: ScopeIndex, node: Ast.Node.Index) struct { start: u32, end: u32 } {
        const tree = self.tree;
        var span = self.nodeSpanBytes(node);
        // Recovery while typing inside a block with syntax errors: `tree.lastToken(node)` can stop
        // at the last complete statement rather than the closing `}`, hiding locals from mid-typed lines.
        if (tree.errors.len > 0) {
            const lbrace = tree.nodeMainToken(node);
            if (lbrace < tree.tokens.len and tree.tokenTag(lbrace) == .l_brace) {
                var depth: i32 = 0;
                var scan = lbrace;
                var last_tok = lbrace;
                while (scan < tree.tokens.len) : (scan += 1) {
                    const tt = tree.tokenTag(scan);
                    if (tt == .eof) break;
                    last_tok = scan;
                    if (tt == .l_brace) {
                        depth += 1;
                    } else if (tt == .r_brace) {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                }
                const parent_end = self.scopes.items[@backingInt(parent_scope)].end_byte;
                const recovered_end = @min(
                    tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len)),
                    parent_end,
                );
                if (recovered_end > span.end) span.end = recovered_end;
            }
        }
        return .{ .start = span.start, .end = span.end };
    }

    fn indexExpr(self: *IndexBuilder, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!void {
        if (self.depth >= max_ast_depth) return;
        self.depth += 1;
        defer self.depth -= 1;

        self.markVisited(node);
        const tree = self.tree;
        const tag = tree.nodeTag(node);
        switch (tag) {
            .assign_destructure => {
                try self.indexAssignDestructure(scope, node);
            },
            .block_two, .block_two_semicolon => {
                const pair = tree.nodeData(node).opt_node_and_opt_node;
                const span = self.blockSpanBytes(scope, node);
                const bscope = try self.pushScope(.{
                    .parent = scope.toOptional(),
                    .kind = .block,
                    .start_byte = span.start,
                    .end_byte = span.end,
                    .node = node.toOptional(),
                });
                if (pair[0].unwrap()) |s0| try self.indexNode(bscope, s0);
                if (pair[1].unwrap()) |s1| try self.indexNode(bscope, s1);
            },
            .block, .block_semicolon => {
                const range = tree.nodeData(node).extra_range;
                const stmts = tree.extraDataSlice(range, Ast.Node.Index);
                const span = self.blockSpanBytes(scope, node);
                const bscope = try self.pushScope(.{
                    .parent = scope.toOptional(),
                    .kind = .block,
                    .start_byte = span.start,
                    .end_byte = span.end,
                    .node = node.toOptional(),
                });
                for (stmts) |stmt| try self.indexNode(bscope, stmt);
            },
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => {
                _ = try self.indexContainerNode(scope, node);
            },
            .if_simple, .@"if" => {
                if (tree.fullIf(node)) |fi| {
                    try self.indexExpr(scope, fi.ast.cond_expr);
                    const then_scope = try self.maybeCaptureScope(scope, fi.payload_token, null, fi.ast.then_expr, fi.ast.cond_expr, .none, .payload);
                    try self.indexExpr(then_scope, fi.ast.then_expr);
                    if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = try self.maybeCaptureScope(scope, fi.error_token, null, else_n, fi.ast.cond_expr, .none, .err_capture);
                        try self.indexExpr(else_scope, else_n);
                    }
                }
            },
            .while_simple, .while_cont, .@"while" => {
                if (tree.fullWhile(node)) |fw| {
                    try self.indexExpr(scope, fw.ast.cond_expr);
                    const body_scope = try self.maybeCaptureScope(scope, fw.payload_token, fw.ast.cont_expr.unwrap(), fw.ast.then_expr, fw.ast.cond_expr, .none, .payload);
                    if (fw.ast.cont_expr.unwrap()) |ce| try self.indexExpr(body_scope, ce);
                    try self.indexExpr(body_scope, fw.ast.then_expr);
                    if (fw.ast.else_expr.unwrap()) |ee| {
                        const else_scope = try self.maybeCaptureScope(scope, fw.error_token, null, ee, fw.ast.cond_expr, .none, .err_capture);
                        try self.indexExpr(else_scope, ee);
                    }
                }
            },
            .for_simple, .@"for" => {
                if (tree.fullFor(node)) |ff| {
                    for (ff.ast.inputs) |inp| try self.indexExpr(scope, inp);
                    const body_scope = try self.forCaptureScope(scope, ff.payload_token, ff.ast.inputs, ff.ast.then_expr);
                    try self.indexExpr(body_scope, ff.ast.then_expr);
                    if (ff.ast.else_expr.unwrap()) |ee| try self.indexExpr(scope, ee);
                }
            },
            .@"switch", .switch_comma => {
                const sw = tree.fullSwitch(node) orelse return;
                try self.indexExpr(scope, sw.ast.condition);
                for (sw.ast.cases) |case_node| {
                    if (tree.fullSwitchCase(case_node)) |sc| {
                        for (sc.ast.values) |v| try self.indexExpr(scope, v);
                        const cscope = try self.maybeCaptureScope(scope, sc.payload_token, null, sc.ast.target_expr, sw.ast.condition, case_node.toOptional(), .switch_payload);
                        try self.indexExpr(cscope, sc.ast.target_expr);
                    }
                }
            },
            .@"return" => {
                if (tree.nodeData(node).opt_node.unwrap()) |rv| try self.indexExpr(scope, rv);
            },
            .@"break" => {
                if (tree.nodeData(node).opt_token_and_opt_node[1].unwrap()) |bv| try self.indexExpr(scope, bv);
            },
            .@"catch" => {
                const pair = tree.nodeData(node).node_and_node;
                try self.indexExpr(scope, pair[0]);
                // Check for `catch |err|`
                const after_catch = tree.nodeMainToken(node) + 1;
                var cap_tok: ?Ast.TokenIndex = null;
                if (after_catch < tree.tokens.len and tree.tokenTag(after_catch) == .pipe) {
                    const id_tok = after_catch + 1;
                    if (id_tok < tree.tokens.len and tree.tokenTag(id_tok) == .identifier) {
                        cap_tok = id_tok;
                    }
                }
                const rscope = try self.maybeCaptureScope(scope, cap_tok, null, pair[1], pair[0], .none, .err_capture);
                try self.indexExpr(rscope, pair[1]);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (extractImportSpecifier(tree, node)) |imp| {
                    try self.imports.append(self.gpa, .{
                        .specifier = imp.specifier,
                        .token = imp.token,
                    });
                }
                var bbuf: [2]Ast.Node.Index = undefined;
                if (tree.builtinCallParams(&bbuf, node)) |params| {
                    for (params) |p| try self.indexExpr(scope, p);
                }
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var cbuf: [1]Ast.Node.Index = undefined;
                if (tree.fullCall(&cbuf, node)) |c| {
                    try self.indexExpr(scope, c.ast.fn_expr);
                    for (c.ast.params) |p| try self.indexExpr(scope, p);
                }
            },
            .@"try", .@"comptime", .address_of, .deref, .bool_not, .negation, .bit_not, .negation_wrap => {
                try self.indexExpr(scope, tree.nodeData(node).node);
            },
            .unwrap_optional, .field_access => {
                try self.indexExpr(scope, tree.nodeData(node).node_and_token[0]);
            },
            .grouped_expression => {
                try self.indexExpr(scope, tree.nodeData(node).node_and_token[0]);
            },
            .array_access,
            .switch_range,
            .assign,
            .assign_mul,
            .assign_div,
            .assign_mod,
            .assign_add,
            .assign_sub,
            .assign_shl,
            .assign_shr,
            .assign_bit_and,
            .assign_bit_xor,
            .assign_bit_or,
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .bit_and,
            .bit_or,
            .bit_xor,
            .shl,
            .shr,
            .@"orelse",
            .bool_and,
            .bool_or,
            .equal_equal,
            .bang_equal,
            .less_than,
            .greater_than,
            .less_or_equal,
            .greater_or_equal,
            => {
                const pair = tree.nodeData(node).node_and_node;
                try self.indexExpr(scope, pair[0]);
                try self.indexExpr(scope, pair[1]);
            },
            .slice_open, .slice, .slice_sentinel => {
                if (tree.fullSlice(node)) |sl| {
                    try self.indexExpr(scope, sl.ast.sliced);
                    try self.indexExpr(scope, sl.ast.start);
                    if (sl.ast.end.unwrap()) |e| try self.indexExpr(scope, e);
                    if (sl.ast.sentinel.unwrap()) |s| try self.indexExpr(scope, s);
                }
            },
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => {
                var sbuf: [2]Ast.Node.Index = undefined;
                if (tree.fullStructInit(&sbuf, node)) |si| {
                    for (si.ast.fields) |f| try self.indexExpr(scope, f);
                }
            },
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init,
            .array_init_comma,
            => {
                var abuf: [2]Ast.Node.Index = undefined;
                if (tree.fullArrayInit(&abuf, node)) |ai| {
                    for (ai.ast.elements) |el| try self.indexExpr(scope, el);
                }
            },
            .error_set_decl => {
                _ = try self.indexErrorSetNode(scope, node);
            },
            .merge_error_sets, .error_union => {
                const pair = tree.nodeData(node).node_and_node;
                try self.indexExpr(scope, pair[0]);
                try self.indexExpr(scope, pair[1]);
            },
            else => {},
        }
    }

    fn indexErrorSetNode(self: *IndexBuilder, parent_scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!ScopeIndex {
        const tree = self.tree;
        const span = self.nodeSpanBytes(node);
        const es_scope = try self.pushScope(.{
            .parent = parent_scope.toOptional(),
            .kind = .error_set,
            .start_byte = span.start,
            .end_byte = span.end,
            .node = node.toOptional(),
        });
        const pair = tree.nodeData(node).token_and_token;
        var tok = pair[0] + 1;
        const field_is_pub = !self.isInsideTestScope(parent_scope);
        while (tok < pair[1] and tok < tree.tokens.len) : (tok += 1) {
            if (tree.tokenTag(tok) == .identifier) {
                try self.addDecl(es_scope, .{
                    .name = stripQuotedIdent(tree.tokenSlice(tok)),
                    .kind = .enum_field,
                    .is_pub = field_is_pub,
                    .scope = es_scope,
                    .node = node,
                    .name_token = tok,
                });
            }
        }
        return es_scope;
    }

    fn indexZonNode(self: *IndexBuilder, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!void {
        if (self.depth >= max_ast_depth) return;
        self.depth += 1;
        defer self.depth -= 1;

        const tree = self.tree;
        var sbuf: [2]Ast.Node.Index = undefined;
        const si = tree.fullStructInit(&sbuf, node) orelse return;
        for (si.ast.fields) |val_node| {
            const val_first = tree.firstToken(val_node);
            if (val_first < 2) continue;
            if (tree.tokenTag(val_first - 1) != .equal) continue;
            const name_tok = val_first - 2;
            const ntag = tree.tokenTag(name_tok);
            if (ntag != .identifier) continue;

            const clean_name = stripQuotedIdent(tree.tokenSlice(name_tok));

            var child_scope: OptionalScope = .none;
            var nested_buf: [2]Ast.Node.Index = undefined;
            if (tree.fullStructInit(&nested_buf, val_node) != null) {
                const span = self.nodeSpanBytes(val_node);
                const sub = try self.pushScope(.{
                    .parent = scope.toOptional(),
                    .kind = .container_struct,
                    .start_byte = span.start,
                    .end_byte = span.end,
                    .node = val_node.toOptional(),
                });
                try self.indexZonNode(sub, val_node);
                child_scope = sub.toOptional();
            }

            try self.addDecl(scope, .{
                .name = clean_name,
                .kind = .container_field,
                .is_pub = true,
                .scope = scope,
                .body_scope = child_scope,
                .node = val_node,
                .name_token = name_tok,
                .init_node = val_node.toOptional(),
            });
        }
    }

    const CaptureMode = enum { payload, switch_payload, err_capture };

    fn maybeCaptureScope(
        self: *IndexBuilder,
        parent: ScopeIndex,
        payload_token: ?Ast.TokenIndex,
        cont_expr: ?Ast.Node.Index,
        target_expr: Ast.Node.Index,
        source_expr: Ast.Node.Index,
        extra_node: Ast.Node.OptionalIndex,
        mode: CaptureMode,
    ) Allocator.Error!ScopeIndex {
        const raw_tok = payload_token orelse return parent;
        const tree = self.tree;
        var tok = raw_tok;
        var is_ptr = false;
        if (tok < tree.tokens.len and tree.tokenTag(tok) == .asterisk) {
            is_ptr = true;
            tok += 1;
        }
        if (tok >= tree.tokens.len or tree.tokenTag(tok) != .identifier) return parent;
        const name = stripQuotedIdent(tree.tokenSlice(tok));
        if (std.mem.eql(u8, name, "_")) return parent;

        const ckind: CaptureKind = switch (mode) {
            .payload => if (is_ptr) .payload_unwrap_ptr else .payload_unwrap,
            .switch_payload => if (is_ptr) .switch_payload_ptr else .switch_payload,
            .err_capture => .error_capture,
        };

        const span = self.nodeSpanBytes(target_expr);
        const start_byte = if (cont_expr) |ce| @min(self.nodeSpanBytes(ce).start, span.start) else span.start;
        const end_byte = if (cont_expr) |ce| @max(self.nodeSpanBytes(ce).end, span.end) else span.end;
        const cap_scope = try self.pushScope(.{
            .parent = parent.toOptional(),
            .kind = .block,
            .start_byte = start_byte,
            .end_byte = end_byte,
            .node = target_expr.toOptional(),
        });
        try self.addDecl(cap_scope, .{
            .name = name,
            .kind = .capture,
            .is_pub = false,
            .capture_kind = ckind,
            .scope = cap_scope,
            .node = target_expr,
            .name_token = tok,
            .type_node = extra_node,
            .init_node = source_expr.toOptional(),
        });
        return cap_scope;
    }

    fn forCaptureScope(
        self: *IndexBuilder,
        parent: ScopeIndex,
        payload_token: Ast.TokenIndex,
        inputs: []const Ast.Node.Index,
        target_expr: Ast.Node.Index,
    ) Allocator.Error!ScopeIndex {
        const tree = self.tree;
        const span = self.nodeSpanBytes(target_expr);
        const cap_scope = try self.pushScope(.{
            .parent = parent.toOptional(),
            .kind = .block,
            .start_byte = span.start,
            .end_byte = span.end,
            .node = target_expr.toOptional(),
        });

        var tok = payload_token;
        var input_idx: usize = 0;
        var is_ptr = false;
        while (tok < tree.tokens.len) : (tok += 1) {
            const tt = tree.tokenTag(tok);
            if (tt == .pipe) break;
            if (tt == .asterisk) {
                is_ptr = true;
                continue;
            }
            if (tt == .comma) {
                input_idx += 1;
                is_ptr = false;
                continue;
            }
            if (tt == .identifier) {
                const name = stripQuotedIdent(tree.tokenSlice(tok));
                if (!std.mem.eql(u8, name, "_")) {
                    const src_input: Ast.Node.OptionalIndex = if (input_idx < inputs.len)
                        inputs[input_idx].toOptional()
                    else
                        .none;
                    try self.addDecl(cap_scope, .{
                        .name = name,
                        .kind = .capture,
                        .is_pub = false,
                        .capture_kind = if (is_ptr) .for_elem_ptr else .for_elem,
                        .scope = cap_scope,
                        .node = target_expr,
                        .name_token = tok,
                        .init_node = src_input,
                    });
                }
                is_ptr = false;
            }
        }
        return cap_scope;
    }
    fn findDeepestBuilderScopeAt(self: *const IndexBuilder, byte_offset: u32, container_only: bool) ScopeIndex {
        var best: ScopeIndex = .root;
        var best_len: u32 = std.math.maxInt(u32);
        for (self.scopes.items, 0..) |sc, si| {
            if (container_only) {
                switch (sc.kind) {
                    .file_root, .container_struct, .container_enum, .container_union, .container_opaque => {},
                    else => continue,
                }
            }
            if (byte_offset >= sc.start_byte and byte_offset <= sc.end_byte) {
                const len = sc.end_byte - sc.start_byte;
                if (len <= best_len) {
                    best_len = len;
                    best = @fromBackingInt(@as(u32, @intCast(si)));
                }
            }
        }
        return best;
    }

    fn hasDeclAtToken(self: *const IndexBuilder, name_tok: Ast.TokenIndex) bool {
        for (self.staged_decls.items) |d| {
            if (d.name_token == name_tok) return true;
        }
        return false;
    }

    /// Recovers orphan function prototypes and local declarations left unattached in `tree.nodes`
    /// when `Ast.parse` aborts an enclosing block due to unclosed `(` or `{` while the user is typing.
    fn recoverOrphanNodes(self: *IndexBuilder) Allocator.Error!void {
        const vn = &(self.visited_nodes orelse return);
        const tree = self.tree;

        // Pass 1: recover unattached function prototypes so their braced `{ ... }` body scopes exist.
        var ni: usize = 1;
        while (ni < tree.nodes.len) : (ni += 1) {
            if (vn.isSet(ni)) continue;
            const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni)));
            switch (tree.nodeTag(node)) {
                .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
                    var pbuf: [1]Ast.Node.Index = undefined;
                    const proto = tree.fullFnProto(&pbuf, node) orelse continue;
                    const ntok = proto.name_token orelse continue;
                    if (self.hasDeclAtToken(ntok)) continue;
                    const fn_tok = tree.nodeMainToken(node);
                    const lb_tok = (if (proto.ast.return_type != .none) blk: {
                        const cand = tree.lastToken(node) + 1;
                        break :blk if (cand < tree.tokens.len and tree.tokenTag(cand) == .l_brace) cand else null;
                    } else findFnBodyLBraceToken(tree, fn_tok)) orelse continue;
                    _ = lb_tok;
                    const start_off = tree.tokenStart(fn_tok);
                    const parent = self.findDeepestBuilderScopeAt(start_off, true);
                    try self.indexFn(parent, node, node, null);
                },
                else => {},
            }
        }

        // Pass 2: recover unattached declarations and control-flow capture scopes inside recovered bodies.
        ni = 1;
        while (ni < tree.nodes.len) : (ni += 1) {
            if (self.visited_nodes.?.isSet(ni)) continue;
            const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni)));
            const main_tok = tree.nodeMainToken(node);
            if (main_tok >= tree.tokens.len) continue;
            const start_off = tree.tokenStart(main_tok);
            switch (tree.nodeTag(node)) {
                .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                    const vd = tree.fullVarDecl(node) orelse continue;
                    const ntok = vd.ast.mut_token + 1;
                    if (self.hasDeclAtToken(ntok)) continue;
                    const target_scope = self.findDeepestBuilderScopeAt(start_off, false);
                    try self.indexNode(target_scope, node);
                },
                .assign_destructure,
                .block_two,
                .block_two_semicolon,
                .block,
                .block_semicolon,
                .if_simple,
                .@"if",
                .while_simple,
                .while_cont,
                .@"while",
                .for_simple,
                .@"for",
                .@"switch",
                .switch_comma,
                .@"catch",
                => {
                    const target_scope = self.findDeepestBuilderScopeAt(start_off, false);
                    if (target_scope != .root) {
                        try self.indexNode(target_scope, node);
                    }
                },
                else => {},
            }
        }
    }
};

fn findFnBodyLBraceToken(tree: *const Ast, fn_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var cur = fn_tok + 1;
    if (cur < tree.tokens.len and tree.tokenTag(cur) == .identifier) cur += 1;
    if (cur >= tree.tokens.len or tree.tokenTag(cur) != .l_paren) return null;
    cur = skipBalancedParensForward(tree, cur, @intCast(tree.tokens.len));
    var steps: u32 = 0;
    while (cur < tree.tokens.len and steps < 32) : ({
        cur += 1;
        steps += 1;
    }) {
        switch (tree.tokenTag(cur)) {
            .l_brace => return cur,
            .semicolon, .eof, .keyword_fn, .keyword_pub, .keyword_test => return null,
            .l_paren => {
                cur = skipBalancedParensForward(tree, cur, @intCast(tree.tokens.len));
                if (cur > 0) cur -= 1;
            },
            else => {},
        }
    }
    return null;
}

fn buildDocumentIndex(gpa: Allocator, tree: *const Ast) !DocumentIndex {
    var builder: IndexBuilder = .{
        .gpa = gpa,
        .tree = tree,
    };
    defer builder.deinit();
    try builder.scopes.ensureTotalCapacity(gpa, @max(@as(usize, 16), tree.nodes.len / 12));
    try builder.staged_decls.ensureTotalCapacity(gpa, @max(@as(usize, 32), tree.nodes.len / 6));
    if (tree.mode == .zig and tree.errors.len > 0 and tree.nodes.len > 0) {
        builder.visited_nodes = try std.bit_set.Dynamic.initEmpty(gpa, tree.nodes.len);
    }

    const root_scope = try builder.pushScope(.{
        .parent = .none,
        .kind = .file_root,
        .start_byte = 0,
        .end_byte = @intCast(tree.source.len),
        .node = .root,
    });

    if (tree.mode == .zig) {
        try builder.indexContainerMembers(root_scope, tree.rootDecls());
        if (tree.errors.len > 0) {
            try builder.recoverOrphanNodes();
        }
    } else if (tree.mode == .zon) {
        const decls = tree.rootDecls();
        if (decls.len > 0) {
            try builder.indexZonNode(root_scope, decls[0]);
        }
    }

    return try builder.finish();
}

pub fn isContainerDeclTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

fn containerKindFromToken(tree: *const Ast, node: Ast.Node.Index) ScopeKind {
    return switch (tree.tokenTag(tree.nodeMainToken(node))) {
        .keyword_enum => .container_enum,
        .keyword_union => .container_union,
        .keyword_opaque => .container_opaque,
        else => .container_struct,
    };
}

pub const ImportSpec = struct {
    specifier: []const u8,
    token: Ast.TokenIndex,
};

pub fn extractImportSpecifier(tree: *const Ast, node: Ast.Node.Index) ?ImportSpec {
    const tag = tree.nodeTag(node);
    switch (tag) {
        .builtin_call_two, .builtin_call_two_comma => {
            const builtin_tok = tree.nodeMainToken(node);
            if (!std.mem.eql(u8, tree.tokenSlice(builtin_tok), "@import")) return null;
            const arg0 = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse return null;
            if (tree.nodeTag(arg0) != .string_literal) return null;
            const str_tok = tree.nodeMainToken(arg0);
            const raw = tree.tokenSlice(str_tok);
            if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
            return .{
                .specifier = raw[1 .. raw.len - 1],
                .token = str_tok,
            };
        },
        else => return null,
    }
}

// -----------------------------------------------------------------------------
// Cross-File Import Resolution & Query-Driven Semantic Engine
// -----------------------------------------------------------------------------

pub fn resolveImport(self: *Store, from_doc_id: DocId, specifier: []const u8) Allocator.Error!?DocId {
    const resolved = (try self.resolveImportPath(self.gpa, from_doc_id, specifier, false)) orelse return null;
    defer self.gpa.free(resolved);
    return try self.loadFileFromDisk(resolved);
}

/// Finds the innermost lexical scope covering `byte_offset`.
/// Uses O(depth * log(branch)) tree descent when scopes are strictly nested,
/// with an automatic linear fallback for malformed overlapping ranges.
pub fn findScopeAt(index: *const DocumentIndex, byte_offset: u32) ScopeIndex {
    if (index.scopes.len == 0) return .root;
    if (!index.scopes_strictly_nested) return findScopeAtLinear(index, byte_offset);

    var cur: ScopeIndex = .root;
    while (true) {
        const s = index.scopes[@backingInt(cur)];
        if (s.children_len == 0) return cur;
        const children = index.scope_children[s.children_start..][0..s.children_len];
        var lo: usize = 0;
        var hi: usize = children.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (index.scopes[@backingInt(children[mid])].start_byte <= byte_offset) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return cur;
        const cand = children[lo - 1];
        const cs = index.scopes[@backingInt(cand)];
        if (byte_offset <= cs.end_byte) {
            cur = cand;
        } else {
            return cur;
        }
    }
}

fn findScopeAtLinear(index: *const DocumentIndex, byte_offset: u32) ScopeIndex {
    var best: ScopeIndex = .root;
    var best_span: u32 = std.math.maxInt(u32);
    for (index.scopes, 0..) |s, i| {
        if (byte_offset >= s.start_byte and byte_offset <= s.end_byte) {
            const span = s.end_byte - s.start_byte;
            if (span <= best_span) {
                best_span = span;
                best = @fromBackingInt(@as(u32, @intCast(i)));
            }
        }
    }
    return best;
}

/// Looks up `name` in a single scope using O(1) hash probing for large scopes
/// (`decls_len > hash_threshold`) and cache-hot linear scanning for small scopes.
fn lookupInSingleScope(index: *const DocumentIndex, scope_idx: ScopeIndex, name: []const u8) ?DeclIndex {
    const s = index.scopes[@backingInt(scope_idx)];
    if (s.decls_len == 0) return null;
    if (s.hash_mask == 0) {
        const decls = index.decls[s.decls_start..][0..s.decls_len];
        for (decls, 0..) |d, offset| {
            if (!d.kind.isLookupable()) continue;
            if (std.mem.eql(u8, d.name, name)) {
                return @fromBackingInt(s.decls_start + @as(u32, @intCast(offset)));
            }
        }
        return null;
    }

    const table = index.decl_hash_table[s.hash_start..][0 .. s.hash_mask + 1];
    var slot: u32 = @as(u32, @truncate(std.hash.Wyhash.hash(0, name))) & s.hash_mask;
    while (true) {
        const entry = table[slot];
        if (entry == DocumentIndex.empty_hash_slot) return null;
        if (std.mem.eql(u8, index.decls[entry].name, name)) {
            return @fromBackingInt(entry);
        }
        slot = (slot + 1) & s.hash_mask;
    }
}

/// Looks up `name` in `scope` and its lexical ancestors.
pub fn lookupInScopeChain(index: *const DocumentIndex, start_scope: ScopeIndex, name: []const u8) ?DeclIndex {
    var cur: ?ScopeIndex = start_scope;
    while (cur) |sidx| {
        if (lookupInSingleScope(index, sidx, name)) |didx| return didx;
        cur = index.scopes[@backingInt(sidx)].parent.unwrap();
    }
    return null;
}

/// Looks up a direct member `name` inside a container scope.
pub fn lookupMember(index: *const DocumentIndex, container_scope: ScopeIndex, name: []const u8) ?DeclIndex {
    return lookupInSingleScope(index, container_scope, name);
}

/// Finds the nearest enclosing container scope (for `@This()`).
pub fn enclosingContainerScope(index: *const DocumentIndex, start_scope: ScopeIndex) ScopeIndex {
    var cur: ?ScopeIndex = start_scope;
    while (cur) |sidx| {
        const kind = index.scopes[@backingInt(sidx)].kind;
        switch (kind) {
            .file_root, .container_struct, .container_enum, .container_union, .container_opaque => return sidx,
            else => cur = index.scopes[@backingInt(sidx)].parent.unwrap(),
        }
    }
    return .root;
}

pub fn docCount(self: *const Store) usize {
    return self.docs.items.len;
}

pub fn docIdAt(self: *const Store, idx: usize) DocId {
    std.debug.assert(idx < self.docs.items.len);
    return @fromBackingInt(@as(u32, @intCast(idx)));
}

pub fn isStdLibDoc(self: *const Store, doc_id: DocId) bool {
    const std_dir = self.std_dir orelse return false;
    if (std_dir.len == 0) return false;
    const doc_path = self.getDoc(doc_id).path;
    return isPathUnderDir(doc_path, std_dir);
}

/// Decodes Zig 0.17 ZIR (`AstGen`) compile errors for `doc_id` into `arena`-owned diagnostics,
/// hiding `std.zig.Zir` binary `extra` layout from `Features`.
pub fn collectZirDiagnostics(self: *Store, arena: Allocator, doc_id: DocId) ![]ZirDiagnostic {
    const doc = self.getDoc(doc_id);
    const tree = try self.ensureAst(doc_id);
    if (tree.errors.len != 0) return &.{};
    const zir = (try self.ensureZir(doc_id)) orelse return &.{};
    if (!zir.hasCompileErrors()) return &.{};

    var out: std.ArrayList(ZirDiagnostic) = .empty;
    const payload_index = zir.extra[@backingInt(Zir.ExtraIndex.compile_errors)];
    const header = zir.extraData(Zir.Inst.CompileErrors, payload_index);
    var cursor = header.end;
    for (0..header.data.items_len) |_| {
        const item_res = zir.extraData(Zir.Inst.CompileErrors.Item, cursor);
        cursor = item_res.end;
        const item = item_res.data;
        const msg = zir.nullTerminatedString(item.msg);

        const range = if (item.node.unwrap()) |n|
            doc.nodeRange(n)
        else if (item.token.unwrap()) |tok|
            doc.tokenRange(tok)
        else
            doc.byteRange(item.byte_offset, item.byte_offset +| 1);

        try out.append(arena, .{
            .range = range,
            .message = try arena.dupe(u8, msg),
        });
    }
    return out.items;
}

/// Resolves a 3-tier per-module scoped import target path for `from_doc_path` + `import_name`
/// without loading the file from disk.
pub fn findScopedImportTarget(self: *const Store, from_doc_path: []const u8, import_name: []const u8) ?[]const u8 {
    var edge_idx = self.scoped_import_head.get(import_name) orelse return null;
    var best_dir_target: ?[]const u8 = null;
    var best_dir_len: usize = 0;
    var best_file_dir_target: ?[]const u8 = null;
    var best_file_dir_len: usize = 0;

    while (edge_idx != invalid_edge_idx) {
        const edge = self.scoped_imports.items[edge_idx];
        edge_idx = edge.next_same_name;
        if (edge.is_file_scope) {
            if (std.mem.eql(u8, edge.owner_scope, from_doc_path)) {
                return edge.target_root_path;
            }
            const base = std.Io.Dir.path.basename(edge.owner_scope);
            if (!std.mem.eql(u8, base, "build.zig")) {
                if (std.Io.Dir.path.dirname(edge.owner_scope)) |owner_dir| {
                    if (isPathUnderDir(from_doc_path, owner_dir) and owner_dir.len > best_file_dir_len) {
                        best_file_dir_len = owner_dir.len;
                        best_file_dir_target = edge.target_root_path;
                    }
                }
            }
        } else {
            if (isPathUnderDir(from_doc_path, edge.owner_scope) and edge.owner_scope.len > best_dir_len) {
                best_dir_len = edge.owner_scope.len;
                best_dir_target = edge.target_root_path;
            }
        }
    }
    return best_dir_target orelse best_file_dir_target;
}

/// Resolves an `@import(...)` or `@embedFile(...)` specifier to an absolute filesystem path
/// allocated in `arena`, following the exact 4-tier precedence of `resolveImport`.
pub fn resolveImportPath(self: *const Store, arena: Allocator, from_doc_id: DocId, specifier: []const u8, allow_any_relative: bool) Allocator.Error!?[]u8 {
    const from_doc = self.getDoc(from_doc_id);
    if (!allow_any_relative) {
        if (self.findScopedImportTarget(from_doc.path, specifier)) |target| {
            return try arena.dupe(u8, target);
        }
        if (self.module_roots.get(specifier)) |mod_path| {
            return try arena.dupe(u8, mod_path);
        }
        if (std.mem.eql(u8, specifier, "std")) {
            if (self.std_dir) |sd| {
                return try std.Io.Dir.path.join(arena, &.{ sd, "std.zig" });
            }
            return null;
        }
    }
    if (allow_any_relative or std.mem.endsWith(u8, specifier, ".zig") or std.mem.endsWith(u8, specifier, ".zon")) {
        const dir = std.Io.Dir.path.dirname(from_doc.path) orelse ".";
        return try std.Io.Dir.path.resolve(arena, &.{ dir, specifier });
    }
    return null;
}

/// Returns the best `@import("<spec>")` specifier for `from_doc_id` to import `target_doc_id`.
pub fn bestImportSpecifierForTarget(self: *const Store, arena: Allocator, from_doc_id: DocId, target_doc_id: DocId) !?[]const u8 {
    const from_path = self.getDoc(from_doc_id).path;
    const target_path = self.getDoc(target_doc_id).path;

    for (self.scoped_imports.items) |edge| {
        if (!std.mem.eql(u8, edge.target_root_path, target_path)) continue;
        if (self.findScopedImportTarget(from_path, edge.import_name)) |resolved| {
            if (std.mem.eql(u8, resolved, target_path)) return edge.import_name;
        }
    }
    var mit = self.module_roots.iterator();
    while (mit.next()) |entry| {
        if (std.mem.eql(u8, entry.value_ptr.*, target_path)) return entry.key_ptr.*;
    }
    const from_dir = std.Io.Dir.path.dirname(from_path) orelse return null;
    const rel = std.Io.Dir.path.relativeAlloc(arena, from_dir, null, from_dir, target_path) catch target_path;
    return rel;
}

/// Returns true if `name` is resolvable as a named/scoped module import from `from_doc_id`.
pub fn hasNamedImport(self: *const Store, from_doc_id: DocId, name: []const u8) bool {
    const doc = self.getDoc(from_doc_id);
    if (self.findScopedImportTarget(doc.path, name) != null) return true;
    return self.module_roots.contains(name);
}

/// Lists `@import("<prefix>...")` candidates (scoped BSP edges, `std`/`builtin`,
/// global named modules, and sibling `.zig`/`.zon` files & directories via `self.io`).
/// Keeps filesystem I/O strictly inside `Workspace`, keeping `Features` pure.
pub fn listImportCandidates(self: *const Store, arena: Allocator, from_doc_id: DocId, prefix: []const u8) ![]ImportCandidate {
    const from_doc = self.getDoc(from_doc_id);
    var out: std.ArrayList(ImportCandidate) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    if (std.mem.findScalar(u8, prefix, '/') == null) {
        const builtins = [_]struct { name: []const u8, detail: []const u8 }{
            .{ .name = "std", .detail = self.std_dir orelse "Zig standard library" },
            .{ .name = "builtin", .detail = "Zig compiler target & build info" },
        };
        for (builtins) |b| {
            if (!std.ascii.startsWithIgnoreCase(b.name, prefix)) continue;
            if (seen.contains(b.name)) continue;
            try seen.put(arena, b.name, {});
            try out.append(arena, .{
                .label = b.name,
                .detail = b.detail,
                .kind = .stdlib,
            });
        }

        for (self.scoped_imports.items) |edge| {
            if (!std.ascii.startsWithIgnoreCase(edge.import_name, prefix)) continue;
            const resolved = self.findScopedImportTarget(from_doc.path, edge.import_name) orelse continue;
            if (seen.contains(edge.import_name)) continue;
            try seen.put(arena, edge.import_name, {});
            try out.append(arena, .{
                .label = edge.import_name,
                .detail = resolved,
                .kind = .scoped_module,
            });
        }

        var mod_it = self.module_roots.iterator();
        while (mod_it.next()) |entry| {
            const mod_name = entry.key_ptr.*;
            if (!std.ascii.startsWithIgnoreCase(mod_name, prefix)) continue;
            if (seen.contains(mod_name)) continue;
            try seen.put(arena, mod_name, {});
            try out.append(arena, .{
                .label = mod_name,
                .detail = entry.value_ptr.*,
                .kind = .named_module,
            });
        }
    }

    if (self.io) |io| {
        if (std.Io.Dir.path.dirname(from_doc.path)) |dir_path| {
            const slash_pos = std.mem.findScalarLast(u8, prefix, '/');
            const sub_dir_rel = if (slash_pos) |sp| prefix[0..sp] else "";
            const leaf_prefix = if (slash_pos) |sp| prefix[sp + 1 ..] else prefix;
            const label_dir_prefix = if (slash_pos) |sp| prefix[0 .. sp + 1] else "";
            const search_dir = if (sub_dir_rel.len > 0)
                try std.Io.Dir.path.resolve(arena, &.{ dir_path, sub_dir_rel })
            else
                dir_path;

            if (Io.Dir.openDirAbsolute(io, search_dir, .{ .iterate = true })) |dir_val| {
                var dir = dir_val;
                defer dir.close(io);
                const self_base = std.Io.Dir.path.basename(from_doc.path);
                var it = dir.iterate();
                while (it.next(io) catch null) |entry| {
                    if (entry.name.len == 0 or entry.name[0] == '.') continue;
                    if (sub_dir_rel.len == 0 and std.mem.eql(u8, entry.name, self_base)) continue;
                    if (entry.kind == .file) {
                        if (!std.mem.endsWith(u8, entry.name, ".zig") and !std.mem.endsWith(u8, entry.name, ".zon")) continue;
                        if (!std.ascii.startsWithIgnoreCase(entry.name, leaf_prefix)) continue;

                        const label = try arena.print("{s}{s}", .{ label_dir_prefix, entry.name });
                        if (seen.contains(label)) continue;
                        try seen.put(arena, label, {});
                        try out.append(arena, .{
                            .label = label,
                            .detail = "relative Zig file",
                            .kind = .sibling_file,
                        });
                    } else if (entry.kind == .directory) {
                        if (std.mem.eql(u8, entry.name, "zig-out") or std.mem.eql(u8, entry.name, ".zig-cache")) continue;
                        if (!std.ascii.startsWithIgnoreCase(entry.name, leaf_prefix)) continue;

                        const label = try arena.print("{s}{s}/", .{ label_dir_prefix, entry.name });
                        if (seen.contains(label)) continue;
                        try seen.put(arena, label, {});
                        try out.append(arena, .{
                            .label = label,
                            .detail = "directory",
                            .kind = .sibling_dir,
                        });
                    }
                }
            } else |_| {}
        }
    }

    return out.items;
}

pub fn extractStringLiteral(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    if (tree.nodeTag(node) != .string_literal) return null;
    const raw = tree.tokenSlice(tree.nodeMainToken(node));
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

pub fn isInsideFunctionScope(index: *const DocumentIndex, start_scope: ScopeIndex) bool {
    var cur: ?ScopeIndex = start_scope;
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.kind == .function) return true;
        cur = sc.parent.unwrap();
    }
    return false;
}

pub fn stripQuotedIdent(raw: []const u8) []const u8 {
    if (raw.len >= 3 and raw[0] == '@' and raw[1] == '"' and raw[raw.len - 1] == '"') {
        return raw[2 .. raw.len - 1];
    }
    return raw;
}

pub fn wrapPrimitiveSlice(prim: []const u8, is_const: bool) ?[]const u8 {
    const Entry = struct { p: []const u8, mut_s: []const u8, const_s: []const u8 };
    const table = [_]Entry{
        .{ .p = "u8", .mut_s = "[]u8", .const_s = "[]const u8" },
        .{ .p = "u16", .mut_s = "[]u16", .const_s = "[]const u16" },
        .{ .p = "u32", .mut_s = "[]u32", .const_s = "[]const u32" },
        .{ .p = "u64", .mut_s = "[]u64", .const_s = "[]const u64" },
        .{ .p = "u128", .mut_s = "[]u128", .const_s = "[]const u128" },
        .{ .p = "usize", .mut_s = "[]usize", .const_s = "[]const usize" },
        .{ .p = "i8", .mut_s = "[]i8", .const_s = "[]const i8" },
        .{ .p = "i16", .mut_s = "[]i16", .const_s = "[]const i16" },
        .{ .p = "i32", .mut_s = "[]i32", .const_s = "[]const i32" },
        .{ .p = "i64", .mut_s = "[]i64", .const_s = "[]const i64" },
        .{ .p = "i128", .mut_s = "[]i128", .const_s = "[]const i128" },
        .{ .p = "isize", .mut_s = "[]isize", .const_s = "[]const isize" },
        .{ .p = "f16", .mut_s = "[]f16", .const_s = "[]const f16" },
        .{ .p = "f32", .mut_s = "[]f32", .const_s = "[]const f32" },
        .{ .p = "f64", .mut_s = "[]f64", .const_s = "[]const f64" },
        .{ .p = "f128", .mut_s = "[]f128", .const_s = "[]const f128" },
        .{ .p = "bool", .mut_s = "[]bool", .const_s = "[]const bool" },
        .{ .p = "[]const u8", .mut_s = "[][]const u8", .const_s = "[]const []const u8" },
        .{ .p = "[]u8", .mut_s = "[][]u8", .const_s = "[]const []u8" },
    };
    for (table) |e| {
        if (std.mem.eql(u8, prim, e.p)) return if (is_const) e.const_s else e.mut_s;
    }
    return null;
}

pub fn wrapPrimitivePtr(prim: []const u8, is_const: bool) ?[]const u8 {
    const Entry = struct { p: []const u8, mut_p: []const u8, const_p: []const u8 };
    const table = [_]Entry{
        .{ .p = "u8", .mut_p = "*u8", .const_p = "*const u8" },
        .{ .p = "u16", .mut_p = "*u16", .const_p = "*const u16" },
        .{ .p = "u32", .mut_p = "*u32", .const_p = "*const u32" },
        .{ .p = "u64", .mut_p = "*u64", .const_p = "*const u64" },
        .{ .p = "usize", .mut_p = "*usize", .const_p = "*const usize" },
        .{ .p = "i8", .mut_p = "*i8", .const_p = "*const i8" },
        .{ .p = "i16", .mut_p = "*i16", .const_p = "*const i16" },
        .{ .p = "i32", .mut_p = "*i32", .const_p = "*const i32" },
        .{ .p = "i64", .mut_p = "*i64", .const_p = "*const i64" },
        .{ .p = "isize", .mut_p = "*isize", .const_p = "*const isize" },
        .{ .p = "f32", .mut_p = "*f32", .const_p = "*const f32" },
        .{ .p = "f64", .mut_p = "*f64", .const_p = "*const f64" },
        .{ .p = "bool", .mut_p = "*bool", .const_p = "*const bool" },
    };
    for (table) |e| {
        if (std.mem.eql(u8, prim, e.p)) return if (is_const) e.const_p else e.mut_p;
    }
    return null;
}

pub fn firstBoundContainerInEnv(self: *const Store, env_id: TypeEnvId) ?ResolvedType {
    if (env_id == .none or env_id.generation() != self.env_generation) return null;
    const idx = env_id.index();
    if (idx >= self.type_envs.items.len) return null;
    const env = &self.type_envs.items[idx];
    for (env.bindings[0..env.len]) |e| {
        if (e.value == .type_val) {
            if (e.value.type_val.containerTarget() != null) return e.value.type_val;
        }
    }
    return null;
}

pub fn compactNodeSource(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    const raw = std.mem.trim(u8, tree.getNodeSource(node), " \t\r\n");
    if (raw.len == 0 or raw.len > 64) return null;
    if (std.mem.findScalar(u8, raw, '\n') != null) return null;
    return raw;
}

/// Locates the `ScopeIndex` created for `node` in O(depth) via `findScopeAt` + parent walk,
/// with a linear fallback if needed.
pub fn findScopeByNode(tree: *const Ast, index: *const DocumentIndex, node: Ast.Node.Index) ?ScopeIndex {
    const start_byte = tree.tokenStart(tree.firstToken(node));
    var cur: ?ScopeIndex = findScopeAt(index, start_byte);
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.node.unwrap() == node) return sidx;
        cur = sc.parent.unwrap();
    }
    for (index.scopes, 0..) |s, si| {
        if (s.node.unwrap() == node) return @fromBackingInt(@as(u32, @intCast(si)));
    }
    return null;
}

pub fn containerName(self: *const Store, doc_id: DocId, scope: ScopeIndex) ?[]const u8 {
    const doc = self.getDoc(doc_id);
    const index = &(doc.index orelse return null);
    if (findDeclOwningScope(index, scope)) |didx| {
        return index.decls[@backingInt(didx)].name;
    }
    return null;
}

pub fn findDeclOwningScope(index: *const DocumentIndex, target_scope: ScopeIndex) ?DeclIndex {
    const sc = index.scopes[@backingInt(target_scope)];
    if (sc.parent.unwrap()) |parent| {
        const ps = index.scopes[@backingInt(parent)];
        const decls = index.decls[ps.decls_start..][0..ps.decls_len];
        for (decls, 0..) |d, off| {
            if (d.body_scope.unwrap() == target_scope) {
                return @fromBackingInt(ps.decls_start + @as(u32, @intCast(off)));
            }
        }
    }
    return null;
}

pub fn findTokenIndexAtOrBefore(tree: *const Ast, byte_offset: u32) Ast.TokenIndex {
    const starts = tree.tokens.items(.start);
    var lo: usize = 0;
    var hi: usize = starts.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (starts[mid] <= byte_offset) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return @intCast(lo);
}

pub fn findEnclosingSwitchTokens(tree: *const Ast, byte_offset: u32) ?SwitchTokens {
    const starts = tree.tokens.items(.start);
    const cursor_tok = findTokenIndexAtOrBefore(tree, byte_offset);

    // Case 1: Cursor sits on `switch` keyword or inside `switch (expr)` header.
    if (tree.tokenTag(cursor_tok) == .keyword_switch) {
        return switchTokensFromKeyword(tree, cursor_tok);
    }

    // Check if cursor is inside `switch (expr)` parentheses.
    {
        var pdepth: i32 = 0;
        var scan = cursor_tok;
        var steps: usize = 0;
        while (steps < 64) : (steps += 1) {
            const tag = tree.tokenTag(scan);
            if (tag == .r_paren and scan != cursor_tok) {
                pdepth += 1;
            } else if (tag == .l_paren) {
                if (pdepth == 0) {
                    if (scan > 0 and tree.tokenTag(scan - 1) == .keyword_switch) {
                        return switchTokensFromKeyword(tree, scan - 1);
                    }
                    break;
                }
                pdepth -= 1;
            } else if (tag == .l_brace or tag == .r_brace or tag == .semicolon) {
                if (pdepth == 0) break;
            }
            if (scan == 0) break;
            scan -= 1;
        }
    }

    // Case 2: Cursor is on `{` or anywhere inside `switch (expr) { ... }`.
    var scan: Ast.TokenIndex = cursor_tok;
    if (tree.tokenTag(scan) == .r_brace and byte_offset <= starts[scan]) {
        if (scan == 0) return null;
        scan -= 1;
    }

    var brace_depth: i32 = 0;
    while (true) {
        const tag = tree.tokenTag(scan);
        if (tag == .r_brace) {
            brace_depth += 1;
        } else if (tag == .l_brace) {
            if (brace_depth == 0) {
                if (scan > 0 and tree.tokenTag(scan - 1) == .r_paren) {
                    if (findMatchingLParen(tree, scan - 1)) |lp| {
                        if (lp > 0 and tree.tokenTag(lp - 1) == .keyword_switch) {
                            return .{
                                .lparen = lp,
                                .rparen = scan - 1,
                                .lbrace = scan,
                            };
                        }
                    }
                }
            } else {
                brace_depth -= 1;
            }
        }
        if (scan == 0) break;
        scan -= 1;
    }
    return null;
}

fn switchTokensFromKeyword(tree: *const Ast, sw_tok: Ast.TokenIndex) ?SwitchTokens {
    if (sw_tok + 2 >= tree.tokens.len or tree.tokenTag(sw_tok + 1) != .l_paren) return null;
    const lp = sw_tok + 1;
    const after_rp = skipBalancedParensForward(tree, lp, @intCast(tree.tokens.len));
    if (after_rp <= lp + 1) return null;
    const rp = after_rp - 1;
    if (tree.tokenTag(rp) != .r_paren) return null;
    if (after_rp >= tree.tokens.len or tree.tokenTag(after_rp) != .l_brace) return null;
    return .{
        .lparen = lp,
        .rparen = rp,
        .lbrace = after_rp,
    };
}

/// Unwraps a `.function` declaration's `Ast.full.FnProto` regardless of whether
/// `decl.node` is a `.fn_decl` or a bare `.fn_proto*` node.
pub fn declFnProto(tree: *const Ast, decl: Decl, buf: *[1]Ast.Node.Index) ?Ast.full.FnProto {
    if (decl.kind != .function) return null;
    const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
        tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;
    return tree.fullFnProto(buf, proto_node);
}

/// Walks backward from `dot_tok` across balanced `()`, `[]`, `.field`, `.*`, `.?`,
/// struct literals, and identifiers to find the exact byte span of the receiver expression
/// preceding `.` (for safe postfix completion `textEdit`s). Returns `null` for leading `.`
/// (e.g. `var x = .`, `..`, `if (c) .`) or invalid receivers.
pub fn findDotReceiverSpan(tree: *const Ast, dot_tok: Ast.TokenIndex) ?ByteSpan {
    if (dot_tok == 0 or dot_tok >= tree.tokens.len) return null;
    const dot_tag = tree.tokenTag(dot_tok);
    if (dot_tag != .period and dot_tag != .period_asterisk) return null;

    const starts = tree.tokens.items(.start);
    const prev = dot_tok - 1;
    const prev_tag = tree.tokenTag(prev);
    switch (prev_tag) {
        .identifier, .r_bracket, .period_asterisk, .string_literal, .number_literal, .char_literal => {},
        .question_mark => {
            if (prev == 0 or tree.tokenTag(prev - 1) != .period) return null;
        },
        .r_paren => {
            const lp = findMatchingLParen(tree, prev) orelse return null;
            if (lp > 0) {
                switch (tree.tokenTag(lp - 1)) {
                    .keyword_if, .keyword_while, .keyword_for, .keyword_switch => return null,
                    else => {},
                }
            }
        },
        .r_brace => {
            const lb = findMatchingLBrace(tree, prev) orelse return null;
            if (lb == 0) return null;
            switch (tree.tokenTag(lb - 1)) {
                .period, .identifier, .r_paren => {},
                else => return null,
            }
        },
        else => return null,
    }

    const end_byte = starts[prev] + @as(u32, @intCast(tree.tokenSlice(prev).len));
    var first_tok: Ast.TokenIndex = prev;
    var cur_tok: Ast.TokenIndex = dot_tok;

    while (cur_tok > 0) {
        const t = cur_tok - 1;
        const tag = tree.tokenTag(t);
        switch (tag) {
            .identifier => {
                first_tok = t;
                if (t >= 1 and tree.tokenTag(t - 1) == .period) {
                    if (t >= 2 and isValidReceiverPredecessor(tree, t - 2)) {
                        cur_tok = t - 1;
                        continue;
                    }
                    // Leading `.tag` receiver (e.g. `.foo.`).
                    first_tok = t - 1;
                }
                break;
            },
            .r_paren => {
                const lp = findMatchingLParen(tree, t) orelse break;
                first_tok = lp;
                if (lp > 0 and tree.tokenTag(lp - 1) == .builtin) {
                    first_tok = lp - 1;
                    break;
                }
                if (lp > 0 and isCallCalleeEnd(tree, lp - 1)) {
                    cur_tok = lp;
                    continue;
                }
                break;
            },
            .r_bracket => {
                const lb = findMatchingLBracket(tree, t) orelse break;
                first_tok = lb;
                if (lb > 0 and isValidReceiverPredecessor(tree, lb - 1)) {
                    cur_tok = lb;
                    continue;
                }
                break;
            },
            .r_brace => {
                const lb = findMatchingLBrace(tree, t) orelse break;
                first_tok = lb;
                if (lb > 0 and tree.tokenTag(lb - 1) == .period) {
                    first_tok = lb - 1;
                    break;
                }
                if (lb > 0 and (tree.tokenTag(lb - 1) == .identifier or tree.tokenTag(lb - 1) == .r_paren)) {
                    cur_tok = lb;
                    continue;
                }
                break;
            },
            .period_asterisk => {
                first_tok = t;
                if (t > 0 and isValidReceiverPredecessor(tree, t - 1)) {
                    cur_tok = t;
                    continue;
                }
                break;
            },
            .question_mark => {
                if (t > 0 and tree.tokenTag(t - 1) == .period) {
                    first_tok = t - 1;
                    if (t >= 2 and isValidReceiverPredecessor(tree, t - 2)) {
                        cur_tok = t - 1;
                        continue;
                    }
                }
                break;
            },
            .string_literal, .number_literal, .char_literal => {
                first_tok = t;
                break;
            },
            else => break,
        }
    }

    return .{
        .start = starts[first_tok],
        .end = end_byte,
    };
}

fn findMatchingOpenToken(
    tree: *const Ast,
    close_tok: Ast.TokenIndex,
    open_tag: std.zig.Token.Tag,
    close_tag: std.zig.Token.Tag,
) ?Ast.TokenIndex {
    var depth: i32 = 1;
    var scan = close_tok;
    while (scan > 0 and depth > 0) {
        scan -= 1;
        const tag = tree.tokenTag(scan);
        if (tag == close_tag) depth += 1 else if (tag == open_tag) depth -= 1;
    }
    return if (depth == 0) scan else null;
}

pub fn findMatchingLBrace(tree: *const Ast, rbrace_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    return findMatchingOpenToken(tree, rbrace_tok, .l_brace, .r_brace);
}

fn isValidReceiverPredecessor(tree: *const Ast, tok: Ast.TokenIndex) bool {
    return switch (tree.tokenTag(tok)) {
        .identifier, .r_bracket, .period_asterisk, .string_literal, .number_literal, .char_literal => true,
        .question_mark => tok > 0 and tree.tokenTag(tok - 1) == .period,
        .r_paren => blk: {
            const lp = findMatchingLParen(tree, tok) orelse break :blk false;
            if (lp > 0) {
                switch (tree.tokenTag(lp - 1)) {
                    .keyword_if, .keyword_while, .keyword_for, .keyword_switch => break :blk false,
                    else => {},
                }
            }
            break :blk true;
        },
        .r_brace => blk: {
            const lb = findMatchingLBrace(tree, tok) orelse break :blk false;
            break :blk lb > 0 and (tree.tokenTag(lb - 1) == .period or tree.tokenTag(lb - 1) == .identifier or tree.tokenTag(lb - 1) == .r_paren);
        },
        else => false,
    };
}

fn isCallCalleeEnd(tree: *const Ast, tok: Ast.TokenIndex) bool {
    return switch (tree.tokenTag(tok)) {
        .identifier, .r_paren, .r_bracket, .period_asterisk => true,
        .question_mark => tok > 0 and tree.tokenTag(tok - 1) == .period,
        else => false,
    };
}

pub fn findMatchingLParen(tree: *const Ast, rparen_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    return findMatchingOpenToken(tree, rparen_tok, .l_paren, .r_paren);
}

pub fn findMatchingLBracket(tree: *const Ast, rbracket_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    return findMatchingOpenToken(tree, rbracket_tok, .l_bracket, .r_bracket);
}

pub fn findEnclosingIfToken(tree: *const Ast, else_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var paren_depth: i32 = 0;
    var brace_depth: i32 = 0;
    var scan = else_tok;
    var steps: usize = 0;
    while (scan > 0 and steps < 128) : (steps += 1) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_paren => paren_depth += 1,
            .l_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0) return null;
                brace_depth -= 1;
            },
            .semicolon => if (brace_depth == 0 and paren_depth == 0) return null,
            .keyword_if => if (brace_depth == 0 and paren_depth == 0) return scan,
            else => {},
        }
    }
    return null;
}

pub fn findEnclosingSwitchToken(tree: *const Ast, arrow_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    const sw = findEnclosingSwitchTokens(tree, tree.tokenStart(arrow_tok)) orelse return null;
    return if (sw.lparen > 0) sw.lparen - 1 else null;
}

pub fn skipBalancedParensForward(tree: *const Ast, lparen_tok: Ast.TokenIndex, limit: Ast.TokenIndex) Ast.TokenIndex {
    var depth: i32 = 0;
    var cur = lparen_tok;
    while (cur < limit) : (cur += 1) {
        switch (tree.tokenTag(cur)) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return cur + 1;
            },
            else => {},
        }
    }
    return limit;
}

/// Binary-searches the AST token start array to locate the token containing `byte_offset`.
pub fn findTokenAtOffset(tree: *const Ast, byte_offset: u32) ?Ast.TokenIndex {
    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return null;

    var lo: usize = 0;
    var hi: usize = starts.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (starts[mid] <= byte_offset) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    const tok: Ast.TokenIndex = @intCast(lo);
    const start = starts[lo];
    const len: u32 = @intCast(tree.tokenSlice(tok).len);
    if (byte_offset >= start and byte_offset <= start + len) return tok;
    return null;
}

/// Returns `true` when `decl` is an individual error member inside an `error{ ... }` set.
/// Unlike enum fields, Zig's AST stores no per-member node for error sets, so `decl.node`
/// points to the enclosing `.error_set_decl` while `decl.name_token` identifies the member.
pub fn isErrorSetMember(tree: *const Ast, decl: Decl) bool {
    return decl.kind == .enum_field and tree.nodeTag(decl.node) == .error_set_decl;
}

/// Extracts contiguous `///` doc comments for `decl`, handling error-set members whose
/// doc comments attach to `decl.name_token` rather than `firstToken(decl.node)`.
pub fn extractDeclDocComment(gpa: Allocator, tree: *const Ast, decl: Decl) !?[]u8 {
    const tok = if (isErrorSetMember(tree, decl)) decl.name_token else tree.firstToken(decl.node);
    return try extractDocComment(gpa, tree, tok);
}

/// Extracts contiguous `///` doc comments immediately preceding `first_token`.
fn extractDocComment(gpa: Allocator, tree: *const Ast, first_token: Ast.TokenIndex) !?[]u8 {
    if (first_token == 0) return null;
    var start = first_token;
    while (start > 0 and tree.tokenTag(start - 1) == .doc_comment) {
        start -= 1;
    }
    if (start == first_token) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (start..first_token) |ti| {
        const raw = tree.tokenSlice(@intCast(ti));
        const stripped = std.mem.trimStart(u8, raw, "/");
        const clean = if (stripped.len > 0 and stripped[0] == ' ') stripped[1..] else stripped;
        if (out.items.len > 0) try out.append(gpa, '\n');
        try out.appendSlice(gpa, std.mem.trimEnd(u8, clean, "\r\n"));
    }
    return try out.toOwnedSlice(gpa);
}

test "store: extractImportSpecifier, extractDeclDocComment, and deep AST max_ast_depth guard" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();
    const src =
        \\/// Leading doc line 1.
        \\/// Leading doc line 2.
        \\pub const helper = @import("helper.zig");
        \\pub const plain = 42;
    ;
    const id = try store.openDocument("file:///tmp/store_pure.zig", 1, src);
    const tree = try store.ensureAst(id);
    const idx = try store.ensureIndex(id);

    const helper_decl = lookupMember(idx, .root, "helper").?;
    const init_node = idx.decls[@backingInt(helper_decl)].init_node.unwrap().?;
    const spec = extractImportSpecifier(tree, init_node).?;
    try std.testing.expectEqualStrings("helper.zig", spec.specifier);

    const doc_text = (try extractDeclDocComment(gpa, tree, idx.decls[@backingInt(helper_decl)])).?;
    defer gpa.free(doc_text);
    try std.testing.expectEqualStrings("Leading doc line 1.\nLeading doc line 2.", doc_text);

    const plain_decl = lookupMember(idx, .root, "plain").?;
    try std.testing.expectEqual(@as(?[]u8, null), try extractDeclDocComment(gpa, tree, idx.decls[@backingInt(plain_decl)]));

    // Deeply nested AST blocks cap recursion at `max_ast_depth` without stack overflow, and `findScopeAt` matches `findScopeAtLinear`.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendSlice(gpa, "pub fn f() void ");
    for (0..120) |_| try deep.appendSlice(gpa, "{ ");
    try deep.appendSlice(gpa, "_ = 1;");
    for (0..120) |_| try deep.appendSlice(gpa, " }");
    const deep_id = try store.openDocument("file:///tmp/deep.zig", 1, deep.items);
    const deep_idx = try store.ensureIndex(deep_id);
    try std.testing.expect(deep_idx.scopes.len >= 32 and deep_idx.scopes.len <= 80);
    var off: u32 = 0;
    while (off <= deep.items.len) : (off += 19) {
        try std.testing.expectEqual(findScopeAtLinear(deep_idx, off), findScopeAt(deep_idx, off));
    }
}

test "store: applyChanges growth, mixed batch, no-op revision, unknown URI, and evictDocument alias cleanup" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();

    // Unknown URI returns null cleanly.
    try std.testing.expectEqual(@as(?DocId, null), try store.applyChanges("file:///tmp/missing.zig", 1, &.{}));

    const id = try store.openDocument("file:///tmp/edit_batch.zig", 1, "const a = 1;\n");
    const rev1 = store.revision;

    // Mixed batch: full replacement followed by incremental range edit + buffer growth beyond initial cap.
    const big_comment = try gpa.alloc(u8, 4096);
    defer gpa.free(big_comment);
    @memset(big_comment, 'x');
    _ = try store.applyChanges("file:///tmp/edit_batch.zig", 2, &.{
        .{ .range = null, .text = "const a = 10;\n// " },
        .{
            .range = .{ .start = .{ .line = 1, .character = 3 }, .end = .{ .line = 1, .character = 3 } },
            .text = big_comment,
        },
    });
    try std.testing.expect(store.revision > rev1);
    try std.testing.expect(std.mem.startsWith(u8, store.getDoc(id).source, "const a = 10;\n// xxxx"));
    try std.testing.expectEqual(@as(usize, "const a = 10;\n// ".len + 4096), store.getDoc(id).source.len);

    // No-op net edit does NOT bump revision.
    const rev_before_noop = store.revision;
    _ = try store.applyChanges("file:///tmp/edit_batch.zig", 3, &.{.{
        .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 5 } },
        .text = "const",
    }});
    try std.testing.expectEqual(rev_before_noop, store.revision);

    // Alias URI registration + applyChanges + evictDocument removes ALL uri_to_id aliases cleanly (zero tombstones).
    const alias_uri = "file:///tmp/edit_batch%2Ezig";
    const doc_id_alias = try store.openDocument(alias_uri, 4, "const a = 10;\n");
    try std.testing.expectEqual(id, doc_id_alias);
    try std.testing.expectEqual(@as(?DocId, id), try store.applyChanges(alias_uri, 5, &.{.{ .text = "const a = 11;\n" }}));
    try std.testing.expectEqualStrings("const a = 11;\n", store.getDoc(id).source);
    try std.testing.expect(store.uri_to_id.get(alias_uri) != null);
    store.closeDocument("file:///tmp/edit_batch.zig");
    try store.handleWatchedFileChange("/tmp/edit_batch.zig", .deleted);
    try std.testing.expect(store.findByUri("file:///tmp/edit_batch.zig") == null);
    try std.testing.expect(store.findByUri(alias_uri) == null);
    try std.testing.expect(store.findByPath("/tmp/edit_batch.zig") == null);
}

test "store: ModifiedType 4-deep overflow, setTopPtrConst, resolve_exhausted guard, and ZIR diagnostics" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. ModifiedType enforces 4-modifier cap (5th falls back to `.unknown`) and const flag update.
    var ty: ResolvedType = .{ .primitive = "u32" };
    ty = ty.wrapPtr(.single, false); // 1: *u32
    try std.testing.expect(!ty.isTopConstPtr());
    ty = ty.setTopPtrConst(true); // *const u32
    try std.testing.expect(ty.isTopConstPtr());
    ty = ty.wrapOptional(); // 2: ?*const u32
    ty = ty.wrapSlice(false); // 3: []?*const u32
    ty = ty.wrapErrorUnion(); // 4: ![]?*const u32
    try std.testing.expect(ty == .modified);
    try std.testing.expectEqual(@as(u8, 4), ty.modified.mods_len);
    const overflow = ty.wrapOptional(); // 5th modifier exceeds cap
    try std.testing.expect(overflow == .unknown);

    // 2. enterResolve step budget sets `resolve_exhausted` at limit and resets on outer exit.
    var store = Store.init(gpa, null);
    defer store.deinit();
    {
        const g = store.enterResolve();
        defer g.exit();
        try std.testing.expect(!g.exhausted());
        store.resolve_steps = max_resolve_steps;
        const g2 = store.enterResolve();
        defer g2.exit();
        try std.testing.expect(g2.exhausted());
        try std.testing.expect(store.resolve_exhausted);
    }
    try std.testing.expect(!store.resolve_exhausted);
    try std.testing.expectEqual(@as(u32, 0), store.resolve_steps);

    // 3. collectZirDiagnostics extracts ZIR compile errors from invalid semantic code and zero for valid code.
    const bad_id = try store.openDocument("file:///tmp/zir_err.zig", 1, "pub fn f() void { const dup = 1; const dup = 2; _ = dup; }\n");
    const bad_diags = try store.collectZirDiagnostics(arena, bad_id);
    try std.testing.expect(bad_diags.len >= 1);

    const ok_id = try store.openDocument("file:///tmp/zir_ok.zig", 1, "pub fn f(x: u32) u32 { return x + 1; }\n");
    const ok_diags = try store.collectZirDiagnostics(arena, ok_id);
    try std.testing.expectEqual(@as(usize, 0), ok_diags.len);
}

test "store: listImportCandidates and clearAllBuildRootModuleGraphs" {
    const test_util = @import("../test_util.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_abs = try test_util.tmpDirRealPath(gpa, io, &tmp);
    defer gpa.free(root_abs);

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.createDirPath(io, ".zig-cache");
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "pub const m = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Helper.zig", .data = "pub const h = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/nested.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/skip.zig", .data = "pub const s = 1;\n" });

    var store = Store.init(gpa, io);
    defer store.deinit();
    try store.setRootPath(root_abs);
    _ = try store.setBuildRootModuleGraph(
        root_abs,
        &.{.{ .name = "build_opts", .virtual_path = "/tmp/build_opts.zig", .source = "pub const v = 1;\n" }},
        &.{.{ .name = "helper_pkg", .root_source_path = "/tmp/helper_pkg.zig" }},
        &.{},
    );

    const main_abs = try std.Io.Dir.path.join(gpa, &.{ root_abs, "main.zig" });
    defer gpa.free(main_abs);
    const main_uri = try uri_mod.pathToUri(gpa, main_abs);
    defer gpa.free(main_uri);
    const main_id = try store.openDocument(main_uri, 1, "pub const m = 1;\n");

    // Case-insensitive prefix match finds `Helper.zig` and named `helper_pkg`, skips `.zig-cache`.
    const cands = try store.listImportCandidates(arena, main_id, "help");
    var saw_helper_file = false;
    var saw_helper_pkg = false;
    for (cands) |c| {
        if (std.mem.eql(u8, c.label, "Helper.zig")) saw_helper_file = true;
        if (std.mem.eql(u8, c.label, "helper_pkg")) saw_helper_pkg = true;
        try std.testing.expect(std.mem.find(u8, c.label, "skip.zig") == null);
    }
    try std.testing.expect(saw_helper_file);
    try std.testing.expect(saw_helper_pkg);

    // clearAllBuildRootModuleGraphs clears projected module roots and scoped edges.
    try store.clearAllBuildRootModuleGraphs();
    try std.testing.expect(!store.hasNamedImport(main_id, "helper_pkg"));
    try std.testing.expect(!store.hasNamedImport(main_id, "build_opts"));
}

test "store: setBuildRootModuleGraph OOM safety, LineIndex UTF-8/CRLF, URI aliasing, import dedup, and cleanContainerDisplayName" {
    const gpa = std.testing.allocator;

    // 1. OOM safety: setBuildRootModuleGraph + removeBuildRootModuleGraph never double-free or leak.
    const GraphOom = struct {
        fn run(alloc: Allocator) !void {
            var s = Store.init(alloc, null);
            defer s.deinit();
            try s.setRootPath("/proj");
            _ = try s.setBuildRootModuleGraph(
                "/proj",
                &.{.{ .name = "opts", .virtual_path = "/proj/.zig-cache/opts.zig", .source = "pub const x = 1;\n" }},
                &.{.{ .name = "app", .root_source_path = "/proj/src/main.zig" }},
                &.{.{ .owner_root_path = "/proj/src/main.zig", .import_name = "opts", .target_root_path = "/proj/.zig-cache/opts.zig" }},
            );
            _ = try s.setBuildRootModuleGraph(
                "/proj",
                &.{.{ .name = "opts", .virtual_path = "/proj/.zig-cache/opts.zig", .source = "pub const x = 2;\n" }},
                &.{.{ .name = "app", .root_source_path = "/proj/src/main.zig" }},
                &.{},
            );
            _ = try s.removeBuildRootModuleGraph("/proj");
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, GraphOom.run, .{});

    // 2. `LineIndex` malformed UTF-8 does not eat subsequent ASCII bytes, and CRLF round-trips.
    {
        const bad_utf8 = "\xF0abc\r\nline2";
        var li = try LineIndex.build(gpa, bad_utf8);
        defer li.deinit(gpa);
        try std.testing.expectEqual(@as(u32, 4), utf8ToUtf16Len("\xF0abc"));
        try std.testing.expectEqual(@as(u32, 2), li.positionToByteOffset(bad_utf8, .{ .line = 0, .character = 2 }));
        const pos_crlf = li.byteOffsetToPosition(bad_utf8, 5);
        try std.testing.expectEqual(@as(u32, 0), pos_crlf.line);
        try std.testing.expectEqual(@as(u32, 4), pos_crlf.character);
    }

    // 3. `DocumentIndex.imports` deduplication + touching scopes strictly nested.
    {
        var s = Store.init(gpa, null);
        defer s.deinit();
        const idx_id = try s.openDocument("file:///tmp/store_idx.zig", 1,
            \\const std = @import("std");
            \\pub fn f(ok: bool) void {
            \\    if (ok) {} else {}
            \\}
        );
        const idx = try s.ensureIndex(idx_id);
        try std.testing.expectEqual(@as(usize, 1), idx.imports.len);
        try std.testing.expect(idx.scopes_strictly_nested);
    }

    // 4. Clean display names (`mem/Allocator.zig` -> `Allocator`).
    try std.testing.expectEqualStrings("Allocator", cleanContainerDisplayName("mem/Allocator.zig"));
    try std.testing.expectEqualStrings("Io", cleanContainerDisplayName("Io.zig"));
}
