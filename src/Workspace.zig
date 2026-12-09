//! Deep module: Incremental Document Store, DOD Symbol/Scope Index, Lazy ZIR,
//! Cross-File Module Graph, and Query-Driven Type/Symbol Resolution Engine.
//!
//! Design invariants:
//! - Every document is content-hashed; unchanged edits skip re-parsing and re-indexing.
//! - Line/UTF-16 mapping uses a flat `[]u32` line-start table with O(log L) binary search
//!   and an ASCII fast-path.
//! - Scopes and declarations live in flat index-addressed arrays (DOD), never pointer graphs.
//! - `std.zig.AstGen.generate` runs lazily on syntax-clean files to provide instant
//!   compiler-identical AstGen diagnostics without spawning `zig`.
//! - All semantic queries carry a recursion depth guard and revision-scoped memoization.

const std = @import("std");
const Ast = std.zig.Ast;
const Zir = std.zig.Zir;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Transport = @import("Transport.zig");
const layout_mod = @import("workspace/layout.zig");
const error_sets_mod = @import("workspace/error_sets.zig");
const comptime_eval_mod = @import("workspace/comptime_eval.zig");

const Workspace = @This();

pub const TypeLayout = layout_mod.TypeLayout;
pub const ErrorSetResult = error_sets_mod.ErrorSetResult;
pub const ComptimeValue = comptime_eval_mod.ComptimeValue;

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
    node: Ast.Node.Index,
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
        while (std.mem.indexOfScalarPos(u8, source, i, '\n')) |nl| {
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
            while (std.mem.indexOfScalarPos(u8, inserted_text, pos, '\n')) |nl| {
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
        while (std.mem.indexOfScalarPos(u8, inserted_text, scan, '\n')) |nl| {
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

    pub fn byteOffsetToPosition(self: LineIndex, source: []const u8, raw_offset: u32) Transport.Position {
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
        const line_slice = source[line_start..offset];
        return .{
            .line = @intCast(lo),
            .character = utf8ToUtf16Len(line_slice),
        };
    }

    pub fn positionToByteOffset(self: LineIndex, source: []const u8, pos: Transport.Position) u32 {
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
            const len = std.unicode.utf8ByteSequenceLength(slice[idx]) catch 1;
            const step = @min(len, slice.len - idx);
            const cp = std.unicode.utf8Decode(slice[idx..][0..step]) catch 0xFFFD;
            utf16_col += if (cp > 0xFFFF) 2 else 1;
            idx += step;
        }
        return start + @as(u32, @intCast(idx));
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
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        const step = @min(len, bytes.len - i);
        const cp = std.unicode.utf8Decode(bytes[i..][0..step]) catch 0xFFFD;
        units += if (cp > 0xFFFF) 2 else 1;
        i += step;
    }
    return units;
}

pub const TextChange = struct {
    range: ?Transport.Range = null,
    text: []const u8,
};

pub const Document = struct {
    id: DocId,
    uri: []u8,
    path: []u8,
    source: [:0]u8,
    version: ?i64 = null,
    is_open: bool = false,
    content_hash: u64 = 0,
    revision: u64 = 1,

    line_index: LineIndex = .{},
    tree: ?Ast = null,
    index: ?DocumentIndex = null,
    zir: ?Zir = null,
    zir_computed: bool = false,

    pub fn deinit(self: *Document, gpa: Allocator) void {
        self.invalidateDerived(gpa);
        self.line_index.deinit(gpa);
        gpa.free(self.uri);
        gpa.free(self.path);
        gpa.free(self.source);
    }

    pub fn invalidateDerived(self: *Document, gpa: Allocator) void {
        if (self.zir) |*z| {
            z.deinit(gpa);
            self.zir = null;
        }
        self.zir_computed = false;
        if (self.index) |*idx| {
            idx.deinit(gpa);
            self.index = null;
        }
        if (self.tree) |*t| {
            t.deinit(gpa);
            self.tree = null;
        }
    }

    pub fn tokenRange(self: *const Document, token: Ast.TokenIndex) Transport.Range {
        const tree = &self.tree.?;
        const start = tree.tokenStart(token);
        const slice = tree.tokenSlice(token);
        const end = start + @as(u32, @intCast(slice.len));
        return .{
            .start = self.line_index.byteOffsetToPosition(self.source, start),
            .end = self.line_index.byteOffsetToPosition(self.source, end),
        };
    }

    pub fn nodeRange(self: *const Document, node: Ast.Node.Index) Transport.Range {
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

    pub fn byteRange(self: *const Document, start: u32, end: u32) Transport.Range {
        return .{
            .start = self.line_index.byteOffsetToPosition(self.source, start),
            .end = self.line_index.byteOffsetToPosition(self.source, end),
        };
    }
};

/// Interned handle into `Workspace.type_envs` (revision-scoped, zero per-query heap churn).
pub const TypeEnvId = enum(u32) {
    none = std.math.maxInt(u32),
    _,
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

pub const ResolvedType = union(enum) {
    unknown,
    primitive: []const u8,
    /// A container type (struct / enum / union / opaque / file root) identified by its scope.
    container: struct {
        doc_id: DocId,
        scope: ScopeIndex,
        name: ?[]const u8 = null,
        env_id: TypeEnvId = .none,
    },
    /// A function declaration reference.
    function: SymbolRef,
    /// Pointer or slice to a resolved container (one level flattened to avoid heap trees).
    pointer_to_container: struct {
        doc_id: DocId,
        scope: ScopeIndex,
        name: ?[]const u8 = null,
        is_slice: bool = false,
        is_const: bool = false,
        elem_optional: bool = false,
        env_id: TypeEnvId = .none,
    },
    optional_of_container: struct {
        doc_id: DocId,
        scope: ScopeIndex,
        name: ?[]const u8 = null,
        env_id: TypeEnvId = .none,
    },
    error_union_of_container: struct {
        doc_id: DocId,
        scope: ScopeIndex,
        name: ?[]const u8 = null,
        env_id: TypeEnvId = .none,
    },
    /// Synthetic `std.meta.FieldEnum(T)` referencing container `T`'s fields.
    field_enum_of: struct {
        doc_id: DocId,
        scope: ScopeIndex,
        name: ?[]const u8 = null,
        env_id: TypeEnvId = .none,
    },
    /// Synthetic `std.meta.DeclEnum(T)` referencing container `T`'s non-field declarations.
    decl_enum_of: struct {
        doc_id: DocId,
        scope: ScopeIndex,
        name: ?[]const u8 = null,
        env_id: TypeEnvId = .none,
    },

    pub fn containerTarget(self: ResolvedType) ?ContainerTarget {
        return switch (self) {
            .container => |c| .{ .doc_id = c.doc_id, .scope = c.scope, .env_id = c.env_id },
            .pointer_to_container => |p| if (!p.is_slice) .{ .doc_id = p.doc_id, .scope = p.scope, .env_id = p.env_id } else null,
            else => null,
        };
    }

    pub fn unwrapOptional(self: ResolvedType) ResolvedType {
        return switch (self) {
            .optional_of_container => |c| .{ .container = .{
                .doc_id = c.doc_id,
                .scope = c.scope,
                .name = c.name,
                .env_id = c.env_id,
            } },
            .primitive => |p| if (p.len > 1 and p[0] == '?')
                .{ .primitive = std.mem.trimStart(u8, p[1..], " ") }
            else
                self,
            else => self,
        };
    }

    pub fn unwrapErrorUnion(self: ResolvedType) ResolvedType {
        return switch (self) {
            .error_union_of_container => |c| .{ .container = .{
                .doc_id = c.doc_id,
                .scope = c.scope,
                .name = c.name,
                .env_id = c.env_id,
            } },
            .primitive => |p| blk: {
                if (std.mem.indexOfScalar(u8, p, '!')) |bang| {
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
            .optional_of_container => self.unwrapOptional(),
            .error_union_of_container => self.unwrapErrorUnion(),
            .primitive => |p| blk: {
                if (p.len > 1 and p[0] == '?') break :blk self.unwrapOptional();
                if (std.mem.indexOfScalar(u8, p, '!') != null) break :blk self.unwrapErrorUnion();
                break :blk self;
            },
            else => self,
        };
    }

    pub fn deref(self: ResolvedType) ResolvedType {
        return switch (self) {
            .pointer_to_container => |p| .{ .container = .{
                .doc_id = p.doc_id,
                .scope = p.scope,
                .name = p.name,
                .env_id = p.env_id,
            } },
            .primitive => |p| blk: {
                if (p.len > 1 and p[0] == '*') {
                    const elem = stripTypeQualifiers(p[1..]);
                    if (elem.len > 0) break :blk .{ .primitive = elem };
                }
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    /// Element type of a slice (`[]T`), many-pointer (`[*]T`), or array (`[N]T`).
    pub fn elemType(self: ResolvedType) ResolvedType {
        return switch (self) {
            .pointer_to_container => |p| if (p.is_slice)
                (if (p.elem_optional)
                    .{ .optional_of_container = .{
                        .doc_id = p.doc_id,
                        .scope = p.scope,
                        .name = p.name,
                        .env_id = p.env_id,
                    } }
                else
                    .{ .container = .{
                        .doc_id = p.doc_id,
                        .scope = p.scope,
                        .name = p.name,
                        .env_id = p.env_id,
                    } })
            else
                .unknown,
            .primitive => |p| blk: {
                if (p.len >= 3 and p[0] == '[') {
                    if (std.mem.indexOfScalar(u8, p, ']')) |rb| {
                        const elem = stripTypeQualifiers(p[rb + 1 ..]);
                        if (elem.len > 0) break :blk .{ .primitive = elem };
                    }
                }
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    /// Slice type produced by slicing an array or slice (`xs[a..b]`).
    pub fn sliceType(self: ResolvedType) ResolvedType {
        return switch (self) {
            .pointer_to_container => |p| .{ .pointer_to_container = .{
                .doc_id = p.doc_id,
                .scope = p.scope,
                .name = p.name,
                .is_slice = true,
                .is_const = p.is_const,
                .env_id = p.env_id,
            } },
            .primitive => |p| blk: {
                if (std.mem.startsWith(u8, p, "[]")) break :blk self;
                if (p.len >= 3 and p[0] == '[') {
                    if (std.mem.indexOfScalar(u8, p, ']')) |rb| {
                        const elem = stripTypeQualifiers(p[rb + 1 ..]);
                        if (std.mem.eql(u8, elem, "u8")) break :blk .{ .primitive = "[]const u8" };
                    }
                }
                break :blk self;
            },
            else => .unknown,
        };
    }

    /// Wraps a container type in a single-item pointer (`*T` / `*const T`).
    pub fn pointerTo(self: ResolvedType, is_const: bool) ResolvedType {
        return switch (self) {
            .container => |c| .{ .pointer_to_container = .{
                .doc_id = c.doc_id,
                .scope = c.scope,
                .name = c.name,
                .is_slice = false,
                .is_const = is_const,
                .env_id = c.env_id,
            } },
            else => self,
        };
    }

    pub fn eql(a: ResolvedType, b: ResolvedType) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .unknown => true,
            .primitive => |ap| std.mem.eql(u8, ap, b.primitive),
            .container => |ac| ac.doc_id == b.container.doc_id and
                ac.scope == b.container.scope and
                ac.env_id == b.container.env_id,
            .function => |af| af.doc_id == b.function.doc_id and
                af.decl_index == b.function.decl_index and
                af.env_id == b.function.env_id,
            .pointer_to_container => |ap| ap.doc_id == b.pointer_to_container.doc_id and
                ap.scope == b.pointer_to_container.scope and
                ap.is_slice == b.pointer_to_container.is_slice and
                ap.is_const == b.pointer_to_container.is_const and
                ap.elem_optional == b.pointer_to_container.elem_optional and
                ap.env_id == b.pointer_to_container.env_id,
            .optional_of_container => |ao| ao.doc_id == b.optional_of_container.doc_id and
                ao.scope == b.optional_of_container.scope and
                ao.env_id == b.optional_of_container.env_id,
            .error_union_of_container => |ae| ae.doc_id == b.error_union_of_container.doc_id and
                ae.scope == b.error_union_of_container.scope and
                ae.env_id == b.error_union_of_container.env_id,
            .field_enum_of => |af| af.doc_id == b.field_enum_of.doc_id and
                af.scope == b.field_enum_of.scope and
                af.env_id == b.field_enum_of.env_id,
            .decl_enum_of => |ad| ad.doc_id == b.decl_enum_of.doc_id and
                ad.scope == b.decl_enum_of.scope and
                ad.env_id == b.decl_enum_of.env_id,
        };
    }

    /// Formats a concise human-readable type string for hover or inlay hints.
    pub fn formatBrief(self: ResolvedType, arena: Allocator) ?[]const u8 {
        return switch (self) {
            .unknown => null,
            .primitive => |p| p,
            .container => |c| if (c.name) |n| cleanContainerDisplayName(n) else "container",
            .pointer_to_container => |p| arena.print("{s}{s}{s}{s}", .{
                if (p.is_slice) "[]" else "*",
                if (p.is_const) "const " else "",
                if (p.elem_optional) "?" else "",
                if (p.name) |n| cleanContainerDisplayName(n) else "container",
            }) catch null,
            .optional_of_container => |c| arena.print("?{s}", .{
                if (c.name) |n| cleanContainerDisplayName(n) else "container",
            }) catch null,
            .error_union_of_container => |c| arena.print("!{s}", .{
                if (c.name) |n| cleanContainerDisplayName(n) else "container",
            }) catch null,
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
        std.mem.indexOfAny(u8, raw, "/\\") != null)
    {
        const base = std.fs.path.basename(raw);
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

/// Per-module scoped import edge (prevents collisions when two packages import different
/// modules under the same alias, and isolates `build.zig` dependency imports).
pub const ScopedImportEdge = struct {
    owner_scope: []u8,
    import_name: []u8,
    target_root_path: []u8,
    is_file_scope: bool,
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
            if (std.mem.indexOfScalar(u8, s, ')')) |rp| {
                s = std.mem.trimStart(u8, s[rp + 1 ..], " \t");
            } else break;
        } else break;
    }
    return s;
}

const ExprCacheKey = struct {
    doc_id: DocId,
    scope: ScopeIndex,
    node: Ast.Node.Index,
    env_id: TypeEnvId = .none,
};

const AnytypeCacheKey = struct {
    doc_id: DocId,
    decl_index: DeclIndex,
};

gpa: Allocator,
io: ?Io,
root_path: ?[]u8 = null,
std_dir: ?[]u8 = null,
/// Incremented on any document mutation or module-graph update.
revision: u64 = 1,

docs: std.ArrayList(*Document) = .empty,
uri_to_id: std.StringHashMapUnmanaged(DocId) = .empty,
path_to_id: std.StringHashMapUnmanaged(DocId) = .empty,
/// Named module -> absolute root source file path (global fallback populated from Zig 0.17 BSP).
module_roots: std.StringHashMapUnmanaged([]u8) = .empty,
/// Per-module scoped import edges (exact-file and longest-dir-prefix isolation).
scoped_imports: std.ArrayList(ScopedImportEdge) = .empty,

/// Revision-scoped memoization tables for expression types, interned generic `TypeEnv`s,
/// and call-site `anytype` parameter inference.
expr_cache_rev: u64 = 0,
expr_cache: std.AutoHashMapUnmanaged(ExprCacheKey, ResolvedType) = .empty,
type_envs: std.ArrayList(TypeEnv) = .empty,
anytype_cache: std.AutoHashMapUnmanaged(AnytypeCacheKey, ResolvedType) = .empty,

pub fn init(gpa: Allocator, io: ?Io) Workspace {
    return .{
        .gpa = gpa,
        .io = io,
    };
}

pub fn deinit(self: *Workspace) void {
    self.expr_cache.deinit(self.gpa);
    self.type_envs.deinit(self.gpa);
    self.anytype_cache.deinit(self.gpa);
    for (self.scoped_imports.items) |edge| {
        self.gpa.free(edge.owner_scope);
        self.gpa.free(edge.import_name);
        self.gpa.free(edge.target_root_path);
    }
    self.scoped_imports.deinit(self.gpa);
    self.uri_to_id.deinit(self.gpa);
    self.path_to_id.deinit(self.gpa);
    var mod_it = self.module_roots.iterator();
    while (mod_it.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        self.gpa.free(entry.value_ptr.*);
    }
    self.module_roots.deinit(self.gpa);
    for (self.docs.items) |doc| {
        doc.deinit(self.gpa);
        self.gpa.destroy(doc);
    }
    self.docs.deinit(self.gpa);
    if (self.root_path) |p| self.gpa.free(p);
    if (self.std_dir) |p| self.gpa.free(p);
}

fn ensureRevisionCaches(self: *Workspace) void {
    if (self.expr_cache_rev != self.revision) {
        self.expr_cache.clearRetainingCapacity();
        self.type_envs.clearRetainingCapacity();
        self.anytype_cache.clearRetainingCapacity();
        self.expr_cache_rev = self.revision;
    }
}

fn internTypeEnv(self: *Workspace, env: TypeEnv) Allocator.Error!TypeEnvId {
    if (env.len == 0) return .none;
    self.ensureRevisionCaches();
    for (self.type_envs.items, 0..) |*existing, idx| {
        if (existing.eql(&env)) return @fromBackingInt(@as(u32, @intCast(idx)));
    }
    // Strict per-revision cap to keep memory bounded on pathological generic code.
    if (self.type_envs.items.len >= 512) return .none;
    const id: TypeEnvId = @fromBackingInt(@as(u32, @intCast(self.type_envs.items.len)));
    try self.type_envs.append(self.gpa, env);
    return id;
}

/// Public read-only lookup for expanding bound generic type parameters in hover signatures.
pub fn lookupTypeEnvBinding(self: *const Workspace, env_id: TypeEnvId, name: []const u8) ?ResolvedType {
    const bval = self.lookupTypeEnv(env_id, name) orelse return null;
    return switch (bval) {
        .type_val => |t| t,
        else => null,
    };
}

pub fn lookupTypeEnvInternal(self: *const Workspace, env_id: TypeEnvId, name: []const u8) ?BindingValue {
    return self.lookupTypeEnv(env_id, name);
}

fn lookupTypeEnv(self: *const Workspace, env_id: TypeEnvId, name: []const u8) ?BindingValue {
    if (env_id == .none) return null;
    const idx = @backingInt(env_id);
    if (idx >= self.type_envs.items.len) return null;
    return self.type_envs.items[idx].get(name);
}

fn getTypeEnvCopy(self: *const Workspace, env_id: TypeEnvId) TypeEnv {
    if (env_id == .none) return .{};
    const idx = @backingInt(env_id);
    if (idx >= self.type_envs.items.len) return .{};
    return self.type_envs.items[idx];
}

pub fn setRootPath(self: *Workspace, path: []const u8) !void {
    const dup = try self.gpa.dupe(u8, path);
    if (self.root_path) |old| self.gpa.free(old);
    self.root_path = dup;
    self.bumpRevision();
}

pub fn setStdDir(self: *Workspace, path: []const u8) !void {
    const dup = try self.gpa.dupe(u8, path);
    if (self.std_dir) |old| self.gpa.free(old);
    self.std_dir = dup;
    self.bumpRevision();
}

/// Replaces or registers a named module root (including generated `.zig` files
/// discovered via Zig 0.17 BSP `BuildHost`). Normalizes relative paths against `root_path`
/// and refreshes closed on-disk generated files if their content changed.
pub fn setModuleRoot(self: *Workspace, name: []const u8, root_file_path: []const u8) !void {
    var changed = false;
    const stored_path: []const u8 = blk: {
        const normalized = if (!std.fs.path.isAbsolute(root_file_path) and self.root_path != null)
            try std.fs.path.resolve(self.gpa, &.{ self.root_path.?, root_file_path })
        else
            try std.fs.path.resolve(self.gpa, &.{root_file_path});
        errdefer self.gpa.free(normalized);

        if (self.module_roots.getPtr(name)) |val_ptr| {
            if (std.mem.eql(u8, val_ptr.*, normalized)) {
                self.gpa.free(normalized);
            } else {
                self.gpa.free(val_ptr.*);
                val_ptr.* = normalized;
                changed = true;
            }
            break :blk val_ptr.*;
        } else {
            const key_dup = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(key_dup);
            try self.module_roots.put(self.gpa, key_dup, normalized);
            changed = true;
            break :blk normalized;
        }
    };

    // If this module points to a closed on-disk generated file that changed, refresh it.
    if (self.path_to_id.get(stored_path)) |existing_id| {
        const doc = self.getDoc(existing_id);
        if (!doc.is_open) {
            if (self.io) |io| {
                if (Io.Dir.cwd().readFileAlloc(io, stored_path, self.gpa, .limited(16 * 1024 * 1024))) |bytes| {
                    defer self.gpa.free(bytes);
                    const prev_rev = doc.revision;
                    try self.replaceDocumentSource(doc, bytes);
                    if (doc.revision != prev_rev) changed = true;
                } else |_| {}
            }
        }
    }

    if (changed) self.bumpRevision();
}

/// Registers an in-memory or generated module source directly (without requiring a file on disk).
pub fn setModuleSource(self: *Workspace, name: []const u8, virtual_path: []const u8, source: []const u8) !DocId {
    const normalized = try self.normalizeWorkspacePath(virtual_path);
    defer self.gpa.free(normalized);

    const uri = try Transport.pathToUri(self.gpa, normalized);
    defer self.gpa.free(uri);

    const doc_id = try self.openDocument(uri, null, source);
    self.getDoc(doc_id).is_open = false;
    try self.setModuleRoot(name, normalized);
    return doc_id;
}

/// Registers a per-module scoped import edge: files under `owner_dir_or_root` (exact file
/// when ending in `.zig`/`.zon`, or any file under the directory prefix) resolve
/// `@import(import_name)` to `target_root_path` without colliding with other packages.
pub fn setModuleImportEdge(
    self: *Workspace,
    owner_dir_or_root: []const u8,
    import_name: []const u8,
    target_root_path: []const u8,
) !void {
    const owner_norm = try self.normalizeWorkspacePath(owner_dir_or_root);
    errdefer self.gpa.free(owner_norm);
    const target_norm = try self.normalizeWorkspacePath(target_root_path);
    errdefer self.gpa.free(target_norm);

    const is_file = std.mem.endsWith(u8, owner_norm, ".zig") or std.mem.endsWith(u8, owner_norm, ".zon");

    for (self.scoped_imports.items) |*edge| {
        if (std.mem.eql(u8, edge.owner_scope, owner_norm) and std.mem.eql(u8, edge.import_name, import_name)) {
            self.gpa.free(owner_norm);
            if (std.mem.eql(u8, edge.target_root_path, target_norm)) {
                self.gpa.free(target_norm);
                return;
            }
            self.gpa.free(edge.target_root_path);
            edge.target_root_path = target_norm;
            edge.is_file_scope = is_file;
            self.bumpRevision();
            return;
        }
    }

    const name_dup = try self.gpa.dupe(u8, import_name);
    errdefer self.gpa.free(name_dup);

    try self.scoped_imports.append(self.gpa, .{
        .owner_scope = owner_norm,
        .import_name = name_dup,
        .target_root_path = target_norm,
        .is_file_scope = is_file,
    });
    self.bumpRevision();
}

/// Clears all registered per-module scoped import edges (useful before reloading a BSP graph).
pub fn clearModuleImportEdges(self: *Workspace) void {
    if (self.scoped_imports.items.len == 0) return;
    for (self.scoped_imports.items) |edge| {
        self.gpa.free(edge.owner_scope);
        self.gpa.free(edge.import_name);
        self.gpa.free(edge.target_root_path);
    }
    self.scoped_imports.clearRetainingCapacity();
    self.bumpRevision();
}

/// Walks `root_dir` via Zig 0.17 `std.Io.Dir.walkSelectively`, pruning build/VCS caches
/// (`.zig-cache`, `zig-pkg`, `zig-out`, `.git`, `.hg`, `node_modules`) without descending into
/// them, and loads up to `max_files` `.zig` files into the workspace without overwriting open docs.
/// Returns the number of newly loaded `.zig` files.
pub fn indexWorkspaceDir(self: *Workspace, root_dir: []const u8, max_files: usize) !usize {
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
                const abs_path = try std.fs.path.resolve(self.gpa, &.{ abs_root, entry.path });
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
pub fn handleWatchedFileChange(self: *Workspace, abs_path: []const u8, kind: WatchedFileKind) !void {
    const normalized = try self.normalizeWorkspacePath(abs_path);
    defer self.gpa.free(normalized);

    switch (kind) {
        .created => {
            if (self.path_to_id.get(normalized)) |doc_id| {
                const doc = self.getDoc(doc_id);
                if (!doc.is_open) {
                    if (self.io) |io| {
                        if (Io.Dir.cwd().readFileAlloc(io, normalized, self.gpa, .limited(16 * 1024 * 1024))) |bytes| {
                            defer self.gpa.free(bytes);
                            try self.replaceDocumentSource(doc, bytes);
                        } else |_| {}
                    }
                }
            } else if (std.mem.endsWith(u8, normalized, ".zig") and !self.isIgnoredWatchedPath(normalized)) {
                if ((try self.loadFileFromDisk(normalized)) != null) {
                    self.bumpRevision();
                }
            }
        },
        .changed => {
            if (self.path_to_id.get(normalized)) |doc_id| {
                const doc = self.getDoc(doc_id);
                if (doc.is_open) return;
                if (self.io) |io| {
                    if (Io.Dir.cwd().readFileAlloc(io, normalized, self.gpa, .limited(16 * 1024 * 1024))) |bytes| {
                        defer self.gpa.free(bytes);
                        try self.replaceDocumentSource(doc, bytes);
                    } else |_| {}
                }
            }
        },
        .deleted => {
            if (self.path_to_id.get(normalized)) |doc_id| {
                const doc = self.getDoc(doc_id);
                if (doc.is_open) return;
                _ = self.path_to_id.remove(doc.path);
                _ = self.uri_to_id.remove(doc.uri);
                try self.replaceDocumentSource(doc, "");
                // Ensure revision bumps even if the deleted file was already empty.
                self.bumpRevision();
            }
        },
    }
}

fn isIgnoredWatchedPath(self: *const Workspace, abs_path: []const u8) bool {
    if (self.root_path) |root| {
        if (isPathUnderDir(abs_path, root)) {
            var it = std.mem.splitScalar(u8, abs_path[root.len..], std.fs.path.sep);
            while (it.next()) |comp| {
                if (isIgnoredWorkspaceDir(comp)) return true;
            }
            return false;
        }
    }
    var it = std.mem.splitScalar(u8, abs_path, std.fs.path.sep);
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

fn normalizeWorkspacePath(self: *const Workspace, raw_path: []const u8) ![]u8 {
    return if (!std.fs.path.isAbsolute(raw_path) and self.root_path != null)
        try std.fs.path.resolve(self.gpa, &.{ self.root_path.?, raw_path })
    else
        try std.fs.path.resolve(self.gpa, &.{raw_path});
}

fn isPathUnderDir(file_path: []const u8, dir_path: []const u8) bool {
    if (dir_path.len == 0 or file_path.len < dir_path.len) return false;
    if (!std.mem.startsWith(u8, file_path, dir_path)) return false;
    if (file_path.len == dir_path.len) return true;
    if (dir_path[dir_path.len - 1] == std.fs.path.sep) return true;
    return file_path[dir_path.len] == std.fs.path.sep;
}

fn bumpRevision(self: *Workspace) void {
    self.revision += 1;
}

pub fn getDoc(self: *const Workspace, id: DocId) *Document {
    return self.docs.items[@backingInt(id)];
}

pub fn findByUri(self: *const Workspace, uri: []const u8) ?DocId {
    return self.uri_to_id.get(uri);
}

pub fn findByPath(self: *const Workspace, path: []const u8) ?DocId {
    return self.path_to_id.get(path);
}

/// Opens (or updates) a document in the workspace with explicit UTF-8 text.
pub fn openDocument(self: *Workspace, uri: []const u8, version: ?i64, text: []const u8) !DocId {
    if (self.uri_to_id.get(uri)) |existing_id| {
        const doc = self.getDoc(existing_id);
        doc.is_open = true;
        doc.version = version;
        try self.replaceDocumentSource(doc, text);
        return existing_id;
    }

    const path = try Transport.uriToPath(self.gpa, uri);

    if (self.path_to_id.get(path)) |existing_id| {
        self.gpa.free(path);
        const doc = self.getDoc(existing_id);
        doc.is_open = true;
        doc.version = version;
        try self.replaceDocumentSource(doc, text);
        return existing_id;
    }

    return try self.insertUntrackedDocument(uri, path, version, text, true, true);
}

fn insertUntrackedDocument(
    self: *Workspace,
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
    const source_z = try self.gpa.dupeSentinel(u8, text, 0);
    errdefer self.gpa.free(source_z);
    const line_index = try LineIndex.build(self.gpa, source_z);
    errdefer {
        var li = line_index;
        li.deinit(self.gpa);
    }

    doc.* = .{
        .id = id,
        .uri = uri_owned,
        .path = owned_path,
        .source = source_z,
        .version = version,
        .is_open = is_open,
        .content_hash = std.hash.Wyhash.hash(0, source_z),
        .revision = 1,
        .line_index = line_index,
    };

    try self.docs.append(self.gpa, doc);
    try self.uri_to_id.put(self.gpa, doc.uri, id);
    try self.path_to_id.put(self.gpa, doc.path, id);
    if (bump_rev) self.bumpRevision();
    return id;
}

/// Applies one or more incremental or full-document edits from `textDocument/didChange`.
/// Uses incremental `LineIndex.applyEdit` and single-buffer patching to minimize churn.
pub fn applyChanges(self: *Workspace, uri: []const u8, version: ?i64, changes: []const TextChange) !?DocId {
    const id = self.uri_to_id.get(uri) orelse return null;
    const doc = self.getDoc(id);
    doc.version = version;

    if (changes.len == 0) return id;
    if (changes.len == 1 and changes[0].range == null) {
        try self.replaceDocumentSource(doc, changes[0].text);
        return id;
    }

    // If a batch contains full-document replacements, skip everything prior to the last one.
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

            try buf.replaceRange(self.gpa, safe_start, safe_end - safe_start, chg.text);
            try cur_li.applyEdit(self.gpa, safe_start, safe_end, chg.text);
            any_applied = true;
        } else {
            buf.clearRetainingCapacity();
            try buf.appendSlice(self.gpa, chg.text);
            cur_li.deinit(self.gpa);
            cur_li = try LineIndex.build(self.gpa, buf.items);
            any_applied = true;
        }
    }

    if (any_applied) {
        const new_hash = std.hash.Wyhash.hash(0, buf.items);
        if (new_hash != doc.content_hash) {
            const next_source = try buf.toOwnedSliceSentinel(self.gpa, 0);
            doc.invalidateDerived(self.gpa);
            self.gpa.free(doc.source);
            doc.line_index.deinit(self.gpa);
            doc.source = next_source;
            doc.line_index = cur_li;
            doc.content_hash = new_hash;
            doc.revision += 1;
            owned_li = false;
            self.bumpRevision();
        }
    }
    return id;
}

pub fn closeDocument(self: *Workspace, uri: []const u8) void {
    if (self.uri_to_id.get(uri)) |id| {
        self.getDoc(id).is_open = false;
    }
}

fn replaceDocumentSource(self: *Workspace, doc: *Document, text: []const u8) !void {
    const new_hash = std.hash.Wyhash.hash(0, text);
    if (new_hash == doc.content_hash) return;

    const source_z = try self.gpa.dupeSentinel(u8, text, 0);
    errdefer self.gpa.free(source_z);
    const line_index = try LineIndex.build(self.gpa, source_z);

    doc.invalidateDerived(self.gpa);
    self.gpa.free(doc.source);
    doc.line_index.deinit(self.gpa);
    doc.source = source_z;
    doc.line_index = line_index;
    doc.content_hash = new_hash;
    doc.revision += 1;
    self.bumpRevision();
}

/// Lazily loads a file from disk if not already tracked in memory.
/// Read-only disk loads intentionally do NOT bump `self.revision`, preserving
/// active `TypeEnvId` handles and revision caches during cross-file type resolution.
pub fn loadFileFromDisk(self: *Workspace, abs_path: []const u8) !?DocId {
    if (self.path_to_id.get(abs_path)) |id| return id;
    const io = self.io orelse return null;

    const bytes = Io.Dir.cwd().readFileAlloc(io, abs_path, self.gpa, .limited(16 * 1024 * 1024)) catch return null;
    defer self.gpa.free(bytes);

    const uri = try Transport.pathToUri(self.gpa, abs_path);
    defer self.gpa.free(uri);

    if (self.uri_to_id.get(uri)) |existing_id| return existing_id;

    const path_owned = try Transport.uriToPath(self.gpa, uri);
    if (self.path_to_id.get(path_owned)) |existing_id| {
        self.gpa.free(path_owned);
        return existing_id;
    }
    return try self.insertUntrackedDocument(uri, path_owned, null, bytes, false, false);
}

// -----------------------------------------------------------------------------
// Lazy AST, DOD Symbol Index, and On-Demand ZIR
// -----------------------------------------------------------------------------

pub fn ensureAst(self: *Workspace, id: DocId) !*const Ast {
    const doc = self.getDoc(id);
    if (doc.tree == null) {
        const mode: Ast.Mode = if (std.mem.endsWith(u8, doc.path, ".zon")) .zon else .zig;
        doc.tree = try Ast.parse(self.gpa, doc.source, .{ .mode = mode });
    }
    return &doc.tree.?;
}

pub fn ensureIndex(self: *Workspace, id: DocId) !*const DocumentIndex {
    const doc = self.getDoc(id);
    if (doc.index == null) {
        const tree = try self.ensureAst(id);
        doc.index = try buildDocumentIndex(self.gpa, tree);
    }
    return &doc.index.?;
}

/// Generates Zig 0.17 ZIR lazily on syntax-clean `.zig` documents.
pub fn ensureZir(self: *Workspace, id: DocId) !?*const Zir {
    const doc = self.getDoc(id);
    if (doc.zir_computed) return if (doc.zir) |*z| z else null;

    const tree = try self.ensureAst(id);
    doc.zir_computed = true;
    if (tree.mode != .zig or tree.errors.len != 0) return null;

    doc.zir = try std.zig.AstGen.generate(self.gpa, tree.*);
    return &doc.zir.?;
}

// -----------------------------------------------------------------------------
// Single-Pass DOD Index Builder
// -----------------------------------------------------------------------------

const IndexBuilder = struct {
    gpa: Allocator,
    tree: *const Ast,
    scopes: std.ArrayList(Scope) = .empty,
    /// Temporarily buckets declarations per scope so final `decls` is contiguous per scope!
    scope_decls: std.ArrayList(std.ArrayList(Decl)) = .empty,
    imports: std.ArrayList(ImportRef) = .empty,

    fn deinit(self: *IndexBuilder) void {
        for (self.scope_decls.items) |*bucket| bucket.deinit(self.gpa);
        self.scope_decls.deinit(self.gpa);
        self.scopes.deinit(self.gpa);
        self.imports.deinit(self.gpa);
    }

    fn pushScope(self: *IndexBuilder, scope: Scope) !ScopeIndex {
        const idx: ScopeIndex = @fromBackingInt(@as(u32, @intCast(self.scopes.items.len)));
        try self.scopes.append(self.gpa, scope);
        try self.scope_decls.append(self.gpa, .empty);
        return idx;
    }

    fn addDecl(self: *IndexBuilder, scope: ScopeIndex, decl: Decl) !void {
        try self.scope_decls.items[@backingInt(scope)].append(self.gpa, decl);
    }

    fn finish(self: *IndexBuilder) !DocumentIndex {
        var total_decls: usize = 0;
        for (self.scope_decls.items) |b| total_decls += b.items.len;

        const flat_decls = try self.gpa.alloc(Decl, total_decls);
        errdefer self.gpa.free(flat_decls);

        var cursor: u32 = 0;
        var total_hash_slots: usize = 0;
        for (self.scope_decls.items, 0..) |b, si| {
            const len: u32 = @intCast(b.items.len);
            self.scopes.items[si].decls_start = cursor;
            self.scopes.items[si].decls_len = len;
            @memcpy(flat_decls[cursor..][0..len], b.items);
            cursor += len;
            if (len > DocumentIndex.hash_threshold) {
                total_hash_slots += std.math.ceilPowerOfTwoAssert(u32, len * 2);
            }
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
                    if (ci > 0 and prev_end >= cs.start_byte) {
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
        const first_tok = self.tree.firstToken(node);
        const last_tok = self.tree.lastToken(node);
        const start = self.tree.tokenStart(first_tok);
        const last_start = self.tree.tokenStart(last_tok);
        const last_len: u32 = @intCast(self.tree.tokenSlice(last_tok).len);
        return .{ .start = start, .end = last_start + last_len };
    }

    fn indexContainerMembers(self: *IndexBuilder, scope: ScopeIndex, members: []const Ast.Node.Index) Allocator.Error!void {
        for (members) |member| {
            try self.indexNode(scope, member);
        }
    }

    fn indexNode(self: *IndexBuilder, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!void {
        const tree = self.tree;
        const tag = tree.nodeTag(node);
        switch (tag) {
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                if (tree.fullVarDecl(node)) |vd| {
                    const name_tok = vd.ast.mut_token + 1;
                    if (tree.tokenTag(name_tok) == .identifier) {
                        const name = tree.tokenSlice(name_tok);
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
                                if (extractImportSpecifier(tree, init_n)) |imp| {
                                    kind = .import_alias;
                                    try self.imports.append(self.gpa, .{
                                        .specifier = imp.specifier,
                                        .node = init_n,
                                        .token = imp.token,
                                    });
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

            .container_field_init, .container_field_align, .container_field => {
                if (tree.fullContainerField(node)) |raw_cf| {
                    var cf = raw_cf;
                    const parent_kind = self.scopes.items[@backingInt(scope)].kind;
                    if (parent_kind == .container_enum or parent_kind == .container_union) {
                        cf.convertToNonTupleLike(tree);
                    }
                    const name_tok = cf.ast.main_token;
                    if (!cf.ast.tuple_like and tree.tokenTag(name_tok) == .identifier) {
                        const kind: DeclKind = if (parent_kind == .container_enum) .enum_field else .container_field;
                        try self.addDecl(scope, .{
                            .name = tree.tokenSlice(name_tok),
                            .kind = kind,
                            .is_pub = true,
                            .scope = scope,
                            .node = node,
                            .name_token = name_tok,
                            .type_node = cf.ast.type_expr,
                            .init_node = cf.ast.value_expr,
                        });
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
        const tree = self.tree;
        var param_buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&param_buf, proto_node) orelse return;

        var span = self.nodeSpanBytes(decl_node);
        // Recovery for incomplete function bodies while typing: if syntax errors caused
        // `Ast.parse` to emit a bare `fn_proto*` followed by `{ ... }`, extend `fn_scope`
        // across the braced body so parameters remain visible inside the function!
        if (body_node == null or tree.errors.len > 0) {
            const after_proto = tree.lastToken(proto_node) + 1;
            if (after_proto < tree.tokens.len and tree.tokenTag(after_proto) == .l_brace) {
                var depth: i32 = 0;
                var scan = after_proto;
                var last_tok = after_proto;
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
                        .name = tree.tokenSlice(ntok),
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
                    .name = tree.tokenSlice(ntok),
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
        const span = self.nodeSpanBytes(node);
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

    fn indexExpr(self: *IndexBuilder, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!void {
        const tree = self.tree;
        const tag = tree.nodeTag(node);
        switch (tag) {
            .block_two, .block_two_semicolon => {
                const pair = tree.nodeData(node).opt_node_and_opt_node;
                const span = self.nodeSpanBytes(node);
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
                const span = self.nodeSpanBytes(node);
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
                    const then_scope = try self.maybeCaptureScope(scope, fi.payload_token, fi.ast.then_expr, fi.ast.cond_expr, .none, .payload);
                    try self.indexExpr(then_scope, fi.ast.then_expr);
                    if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = try self.maybeCaptureScope(scope, fi.error_token, else_n, fi.ast.cond_expr, .none, .err_capture);
                        try self.indexExpr(else_scope, else_n);
                    }
                }
            },
            .while_simple, .while_cont, .@"while" => {
                if (tree.fullWhile(node)) |fw| {
                    try self.indexExpr(scope, fw.ast.cond_expr);
                    const body_scope = try self.maybeWhileCaptureScope(scope, fw.payload_token, fw.ast.cont_expr.unwrap(), fw.ast.then_expr, fw.ast.cond_expr);
                    if (fw.ast.cont_expr.unwrap()) |ce| try self.indexExpr(body_scope, ce);
                    try self.indexExpr(body_scope, fw.ast.then_expr);
                    if (fw.ast.else_expr.unwrap()) |ee| {
                        const else_scope = try self.maybeCaptureScope(scope, fw.error_token, ee, fw.ast.cond_expr, .none, .err_capture);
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
                        const cscope = try self.maybeCaptureScope(scope, sc.payload_token, sc.ast.target_expr, sw.ast.condition, case_node.toOptional(), .switch_payload);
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
                const rscope = try self.maybeCaptureScope(scope, cap_tok, pair[1], pair[0], .none, .err_capture);
                try self.indexExpr(rscope, pair[1]);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (extractImportSpecifier(tree, node)) |imp| {
                    try self.imports.append(self.gpa, .{
                        .specifier = imp.specifier,
                        .node = node,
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
            .unwrap_optional => {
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
        while (tok < pair[1] and tok < tree.tokens.len) : (tok += 1) {
            if (tree.tokenTag(tok) == .identifier) {
                try self.addDecl(es_scope, .{
                    .name = tree.tokenSlice(tok),
                    .kind = .enum_field,
                    .is_pub = true,
                    .scope = es_scope,
                    .node = node,
                    .name_token = tok,
                });
            }
        }
        return es_scope;
    }

    fn indexZonNode(self: *IndexBuilder, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!void {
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

            const raw_name = tree.tokenSlice(name_tok);
            const clean_name = if (raw_name.len >= 3 and std.mem.startsWith(u8, raw_name, "@\"") and raw_name[raw_name.len - 1] == '"')
                raw_name[2 .. raw_name.len - 1]
            else
                raw_name;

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
        const name = tree.tokenSlice(tok);
        if (std.mem.eql(u8, name, "_")) return parent;

        const ckind: CaptureKind = switch (mode) {
            .payload => if (is_ptr) .payload_unwrap_ptr else .payload_unwrap,
            .switch_payload => if (is_ptr) .switch_payload_ptr else .switch_payload,
            .err_capture => .error_capture,
        };

        const span = self.nodeSpanBytes(target_expr);
        const cap_scope = try self.pushScope(.{
            .parent = parent.toOptional(),
            .kind = .block,
            .start_byte = span.start,
            .end_byte = span.end,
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

    fn maybeWhileCaptureScope(
        self: *IndexBuilder,
        parent: ScopeIndex,
        payload_token: ?Ast.TokenIndex,
        cont_expr: ?Ast.Node.Index,
        then_expr: Ast.Node.Index,
        cond_expr: Ast.Node.Index,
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
        const name = tree.tokenSlice(tok);
        if (std.mem.eql(u8, name, "_")) return parent;

        const then_span = self.nodeSpanBytes(then_expr);
        const start_byte = if (cont_expr) |ce|
            @min(self.nodeSpanBytes(ce).start, then_span.start)
        else
            then_span.start;
        const end_byte = if (cont_expr) |ce|
            @max(self.nodeSpanBytes(ce).end, then_span.end)
        else
            then_span.end;

        const cap_scope = try self.pushScope(.{
            .parent = parent.toOptional(),
            .kind = .block,
            .start_byte = start_byte,
            .end_byte = end_byte,
            .node = then_expr.toOptional(),
        });
        try self.addDecl(cap_scope, .{
            .name = name,
            .kind = .capture,
            .is_pub = false,
            .capture_kind = if (is_ptr) .payload_unwrap_ptr else .payload_unwrap,
            .scope = cap_scope,
            .node = then_expr,
            .name_token = tok,
            .init_node = cond_expr.toOptional(),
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
                const name = tree.tokenSlice(tok);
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
};

fn buildDocumentIndex(gpa: Allocator, tree: *const Ast) !DocumentIndex {
    var builder: IndexBuilder = .{
        .gpa = gpa,
        .tree = tree,
    };
    defer builder.deinit();

    const root_scope = try builder.pushScope(.{
        .parent = .none,
        .kind = .file_root,
        .start_byte = 0,
        .end_byte = @intCast(tree.source.len),
        .node = .root,
    });

    if (tree.mode == .zig) {
        try builder.indexContainerMembers(root_scope, tree.rootDecls());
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

pub fn resolveImport(self: *Workspace, from_doc_id: DocId, specifier: []const u8) !?DocId {
    const from_doc = self.getDoc(from_doc_id);

    // 1. Per-module scoped import edges:
    //    (a) Exact file match (highest priority — e.g. `build.zig` dependency imports).
    //    (b) Longest matching directory prefix (true per-package isolation).
    //    (c) Fallback: sibling files under a non-`build.zig` module root file's directory.
    if (self.scoped_imports.items.len > 0) {
        var best_dir_target: ?[]const u8 = null;
        var best_dir_len: usize = 0;
        var best_file_dir_target: ?[]const u8 = null;
        var best_file_dir_len: usize = 0;

        for (self.scoped_imports.items) |edge| {
            if (!std.mem.eql(u8, edge.import_name, specifier)) continue;
            if (edge.is_file_scope) {
                if (std.mem.eql(u8, edge.owner_scope, from_doc.path)) {
                    return try self.loadFileFromDisk(edge.target_root_path);
                }
                const base = std.fs.path.basename(edge.owner_scope);
                if (!std.mem.eql(u8, base, "build.zig")) {
                    if (std.fs.path.dirname(edge.owner_scope)) |owner_dir| {
                        if (isPathUnderDir(from_doc.path, owner_dir) and owner_dir.len > best_file_dir_len) {
                            best_file_dir_len = owner_dir.len;
                            best_file_dir_target = edge.target_root_path;
                        }
                    }
                }
            } else {
                if (isPathUnderDir(from_doc.path, edge.owner_scope) and edge.owner_scope.len > best_dir_len) {
                    best_dir_len = edge.owner_scope.len;
                    best_dir_target = edge.target_root_path;
                }
            }
        }
        if (best_dir_target) |target| return try self.loadFileFromDisk(target);
        if (best_file_dir_target) |target| return try self.loadFileFromDisk(target);
    }

    // 2. Global named module fallback (including generated files) via `setModuleRoot` / `setModuleSource`.
    if (self.module_roots.get(specifier)) |mod_path| {
        return try self.loadFileFromDisk(mod_path);
    }

    // 3. Standard library `@import("std")`.
    if (std.mem.eql(u8, specifier, "std")) {
        const std_dir = self.std_dir orelse return null;
        const std_root = try std.fs.path.join(self.gpa, &.{ std_dir, "std.zig" });
        defer self.gpa.free(std_root);
        return try self.loadFileFromDisk(std_root);
    }

    // 4. Relative file import (`./foo.zig`, `foo.zig`, `../bar.zig`).
    if (std.mem.endsWith(u8, specifier, ".zig") or std.mem.endsWith(u8, specifier, ".zon")) {
        const dir = std.fs.path.dirname(from_doc.path) orelse ".";
        const resolved = try std.fs.path.resolve(self.gpa, &.{ dir, specifier });
        defer self.gpa.free(resolved);
        return try self.loadFileFromDisk(resolved);
    }

    return null;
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

pub const max_resolve_depth: u8 = 24;

/// Memoized, bounded-depth expression type resolver (public backwards-compatible entry).
pub fn resolveExprType(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    expr_node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!ResolvedType {
    return try self.resolveExprTypeWithEnv(doc_id, scope, expr_node, .none, depth);
}

pub fn resolveExprTypeWithEnvInternal(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    expr_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    return try self.resolveExprTypeWithEnv(doc_id, scope, expr_node, env_id, depth);
}

fn resolveExprTypeWithEnv(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    expr_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;

    self.ensureRevisionCaches();

    const cache_key: ExprCacheKey = .{
        .doc_id = doc_id,
        .scope = scope,
        .node = expr_node,
        .env_id = env_id,
    };
    if (self.expr_cache.get(cache_key)) |cached| return cached;

    const result = try self.resolveExprTypeUncached(doc_id, scope, expr_node, env_id, depth);
    // P0.3: Never poison `expr_cache` with a depth-truncated `.unknown` computed at `depth > 0`.
    if (result != .unknown or depth == 0) {
        try self.expr_cache.put(self.gpa, cache_key, result);
    }
    return result;
}

fn resolveExprTypeUncached(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    expr_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const tag = tree.nodeTag(expr_node);

    switch (tag) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(expr_node));
            if (env_id != .none) {
                if (self.lookupTypeEnv(env_id, name)) |bval| {
                    switch (bval) {
                        .type_val => |t| return t,
                        .bool_val => return .{ .primitive = "bool" },
                        .int_val => return .{ .primitive = "comptime_int" },
                        .null_val, .struct_lit => return .unknown,
                    }
                }
            }
            if (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false")) {
                return .{ .primitive = "bool" };
            }
            if (std.zig.primitives.isPrimitive(name)) {
                return .{ .primitive = name };
            }
            if (lookupInScopeChain(index, scope, name)) |decl_idx| {
                return try self.resolveDeclTypeWithEnv(doc_id, decl_idx, env_id, depth + 1);
            }
            return .unknown;
        },

        .field_access => {
            const pair = tree.nodeData(expr_node).node_and_token;
            const raw_field = tree.tokenSlice(pair[1]);
            // Fixed-pattern Zig 0.17 `@typeInfo(T).<variant>.<prop>` unwrapping (incl. `.@"fn".return_type`).
            if (try comptime_eval_mod.resolveTypeInfoFieldAccess(self, doc_id, scope, env_id, pair[0], raw_field, depth + 1)) |ti_ty| {
                return ti_ty;
            }
            // Payload field access inside `switch (@typeInfo(T))` (e.g. `.error_union => |eu| eu.payload`).
            if (try comptime_eval_mod.resolveTypeInfoSwitchCaptureField(self, doc_id, scope, env_id, pair[0], raw_field, depth + 1)) |cap_ty| {
                return cap_ty;
            }
            // Anonymous comptime struct literal field projection (e.g. `spec.as` in `CompiledQuery`).
            const field_name = stripQuotedIdent(raw_field);
            if (try comptime_eval_mod.resolveStructLitRef(self, doc_id, scope, env_id, pair[0], depth + 1)) |sl| {
                if (try comptime_eval_mod.lookupStructLitField(self, sl, field_name)) |val_node| {
                    return try self.resolveExprTypeWithEnv(sl.doc_id, sl.scope, val_node, sl.env_id, depth + 1);
                }
            }
            const lhs_ty = try self.resolveExprTypeWithEnv(doc_id, scope, pair[0], env_id, depth + 1);
            const target = lhs_ty.containerTarget() orelse return .unknown;
            const target_idx = try self.ensureIndex(target.doc_id);
            const member_decl = lookupMember(target_idx, target.scope, field_name) orelse return .unknown;
            return try self.resolveDeclTypeWithEnv(target.doc_id, member_decl, target.env_id, depth + 1);
        },

        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, expr_node) orelse return .unknown;
            const callee_ty = try self.resolveExprTypeWithEnv(doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
            switch (callee_ty) {
                .function => |sym| {
                    var is_method_call = false;
                    if (tree.nodeTag(call.ast.fn_expr) == .field_access and !(try self.isGenericTypeConstructor(sym))) {
                        const recv_node = tree.nodeData(call.ast.fn_expr).node_and_token[0];
                        is_method_call = !(try self.isNodeTypeOrNamespace(doc_id, scope, env_id, recv_node, 0));
                    }
                    // `std.MultiArrayList(T).items(.field)` & `.slice().items(.field)` inference (guarded).
                    if (call.ast.params.len == 1 and tree.nodeTag(call.ast.params[0]) == .enum_literal) {
                        const field_name = stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(call.ast.params[0])));
                        if (try comptime_eval_mod.resolveMultiArrayListItems(self, sym, field_name, depth + 1)) |slice_ty| {
                            return slice_ty;
                        }
                    }
                    // `std.meta.FieldEnum(T)` & `std.meta.DeclEnum(T)` return `@Enum(...)` in stdlib,
                    // so intercept them before generic body evaluation returns `.primitive = "type"`.
                    if (call.ast.params.len == 1 and try comptime_eval_mod.isStdMetaSpecialHelper(self, sym)) {
                        const special = try comptime_eval_mod.resolveStdMetaCall(self, doc_id, scope, env_id, sym, call.ast.params[0], depth + 1);
                        if (special != .unknown) return special;
                    }
                    const call_env = try self.bindGenericCallFromAst(doc_id, scope, env_id, sym, call.ast.params, is_method_call, depth + 1);
                    const ret = try self.resolveFnCallReturnTypeWithEnv(sym.doc_id, sym.decl_index, call_env, depth + 1);
                    if (ret != .unknown and !(ret == .primitive and std.mem.eql(u8, ret.primitive, "type"))) {
                        return ret;
                    }
                    // Zig 0.17 `std.meta` reflection intrinsics (`Child`, `Elem`, `Tag`, `BackingInt`, `FieldEnum`, `DeclEnum`).
                    if (call.ast.params.len == 1) {
                        const meta_ty = try comptime_eval_mod.resolveStdMetaCall(self, doc_id, scope, env_id, sym, call.ast.params[0], depth + 1);
                        if (meta_ty != .unknown) return meta_ty;
                    }
                    return ret;
                },
                else => return .unknown,
            }
        },

        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const bname = tree.tokenSlice(tree.nodeMainToken(expr_node));
            if (std.mem.eql(u8, bname, "@This")) {
                const cscope = enclosingContainerScope(index, scope);
                const cname: ?[]const u8 = if (cscope == .root)
                    cleanContainerDisplayName(self.getDoc(doc_id).path)
                else
                    self.containerName(doc_id, cscope);
                return .{ .container = .{
                    .doc_id = doc_id,
                    .scope = cscope,
                    .name = cname,
                    .env_id = if (isInsideFunctionScope(index, cscope)) env_id else .none,
                } };
            }
            if (extractImportSpecifier(tree, expr_node)) |imp| {
                if (try self.resolveImport(doc_id, imp.specifier)) |target_doc| {
                    _ = try self.ensureIndex(target_doc);
                    return .{ .container = .{
                        .doc_id = target_doc,
                        .scope = .root,
                        .name = cleanContainerDisplayName(imp.specifier),
                    } };
                }
            }
            var bbuf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&bbuf, expr_node) orelse return .unknown;
            if (std.mem.eql(u8, bname, "@as") and params.len >= 1) {
                return try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@TypeOf") and params.len >= 1) {
                for (params) |p| {
                    const ty = try self.resolveExprTypeWithEnv(doc_id, scope, p, env_id, depth + 1);
                    if (ty != .unknown) return ty;
                }
                return .unknown;
            }
            if (std.mem.eql(u8, bname, "@FieldType") and params.len >= 2) {
                const owner_ty = try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
                const field_name = extractStringLiteral(tree, params[1]) orelse return .unknown;
                const ct = owner_ty.containerTarget() orelse return .unknown;
                const tidx = try self.ensureIndex(ct.doc_id);
                const member = lookupMember(tidx, ct.scope, field_name) orelse return .unknown;
                return try self.resolveDeclTypeWithEnv(ct.doc_id, member, ct.env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@backingInt") and params.len >= 1) {
                const arg_ty = try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
                if (arg_ty.containerTarget()) |ct| {
                    return try self.resolveContainerBackingInt(ct, depth + 1);
                }
                return .unknown;
            }
            if (std.mem.eql(u8, bname, "@splat") and params.len >= 1) {
                const elem_ty = try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
                return switch (elem_ty) {
                    .container => |c| .{ .pointer_to_container = .{
                        .doc_id = c.doc_id,
                        .scope = c.scope,
                        .name = c.name,
                        .is_slice = true,
                        .env_id = c.env_id,
                    } },
                    else => elem_ty,
                };
            }
            if (std.mem.eql(u8, bname, "@divCeil") and params.len >= 1) {
                return try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@hasDecl") or std.mem.eql(u8, bname, "@hasField")) {
                return .{ .primitive = "bool" };
            }
            if (std.mem.eql(u8, bname, "@Struct") or std.mem.eql(u8, bname, "@Enum") or std.mem.eql(u8, bname, "@Union")) {
                return .{ .primitive = "type" };
            }
            if (std.mem.eql(u8, bname, "@constCast") and params.len >= 1) {
                var ty = try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
                if (ty == .pointer_to_container) ty.pointer_to_container.is_const = false;
                return ty;
            }
            if ((std.mem.eql(u8, bname, "@alignCast") or
                std.mem.eql(u8, bname, "@volatileCast") or
                std.mem.eql(u8, bname, "@ptrCast")) and params.len >= 1)
            {
                return try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@fieldParentPtr")) {
                if (params.len == 3) {
                    const parent_ty = try self.resolveExprTypeWithEnv(doc_id, scope, params[0], env_id, depth + 1);
                    return parent_ty.pointerTo(false);
                }
            }
            return .unknown;
        },

        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const pt = tree.fullPtrType(expr_node) orelse return .unknown;
            const child = try self.resolveExprTypeWithEnv(doc_id, scope, pt.ast.child_type, env_id, depth + 1);
            const is_seq = pt.size != .one;
            return switch (child) {
                .container => |c| .{ .pointer_to_container = .{
                    .doc_id = c.doc_id,
                    .scope = c.scope,
                    .name = c.name,
                    .is_slice = is_seq,
                    .is_const = pt.const_token != null,
                    .env_id = c.env_id,
                } },
                .primitive => |p| blk: {
                    if (env_id == .none) {
                        if (compactNodeSource(tree, expr_node)) |src| break :blk .{ .primitive = src };
                    }
                    // When instantiated via `TypeEnv`, wrap concrete primitive slice/ptr cleanly.
                    if (is_seq) {
                        if (wrapPrimitiveSlice(p, pt.const_token != null)) |wrapped| break :blk .{ .primitive = wrapped };
                    } else {
                        if (wrapPrimitivePtr(p, pt.const_token != null)) |wrapped| break :blk .{ .primitive = wrapped };
                    }
                    break :blk if (compactNodeSource(tree, expr_node)) |src| .{ .primitive = src } else .unknown;
                },
                else => .unknown,
            };
        },

        .array_type, .array_type_sentinel => {
            const at = tree.fullArrayType(expr_node) orelse return .unknown;
            const elem = try self.resolveExprTypeWithEnv(doc_id, scope, at.ast.elem_type, env_id, depth + 1);
            return switch (elem) {
                .container => |c| .{ .pointer_to_container = .{
                    .doc_id = c.doc_id,
                    .scope = c.scope,
                    .name = c.name,
                    .is_slice = true,
                    .is_const = false,
                    .env_id = c.env_id,
                } },
                .primitive => if (compactNodeSource(tree, expr_node)) |src|
                    .{ .primitive = src }
                else
                    .unknown,
                else => .unknown,
            };
        },

        .optional_type => {
            const child = try self.resolveExprTypeWithEnv(doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return switch (child) {
                .container => |c| .{ .optional_of_container = .{
                    .doc_id = c.doc_id,
                    .scope = c.scope,
                    .name = c.name,
                    .env_id = c.env_id,
                } },
                .primitive => if (env_id == .none) (if (compactNodeSource(tree, expr_node)) |src|
                    .{ .primitive = src }
                else
                    child) else child,
                else => child,
            };
        },

        .error_union => {
            const rhs = tree.nodeData(expr_node).node_and_node[1];
            const child = try self.resolveExprTypeWithEnv(doc_id, scope, rhs, env_id, depth + 1);
            return switch (child) {
                .container => |c| .{ .error_union_of_container = .{
                    .doc_id = c.doc_id,
                    .scope = c.scope,
                    .name = c.name,
                    .env_id = c.env_id,
                } },
                .primitive => if (env_id == .none) (if (compactNodeSource(tree, expr_node)) |src|
                    .{ .primitive = src }
                else
                    child) else child,
                else => child,
            };
        },

        .@"try" => {
            const inner = try self.resolveExprTypeWithEnv(doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return inner.unwrapErrorUnion();
        },

        .unwrap_optional => {
            const inner = try self.resolveExprTypeWithEnv(doc_id, scope, tree.nodeData(expr_node).node_and_token[0], env_id, depth + 1);
            return inner.unwrapOptional();
        },

        .@"orelse" => {
            const pair = tree.nodeData(expr_node).node_and_node;
            const lhs = try self.resolveExprTypeWithEnv(doc_id, scope, pair[0], env_id, depth + 1);
            const unwrapped = lhs.unwrapOptional();
            if (unwrapped != .unknown) return unwrapped;
            return try self.resolveExprTypeWithEnv(doc_id, scope, pair[1], env_id, depth + 1);
        },

        .@"catch" => {
            const pair = tree.nodeData(expr_node).node_and_node;
            const lhs = try self.resolveExprTypeWithEnv(doc_id, scope, pair[0], env_id, depth + 1);
            const unwrapped = lhs.unwrapErrorUnion();
            if (unwrapped != .unknown) return unwrapped;
            const rhs_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(pair[1])));
            return try self.resolveExprTypeWithEnv(doc_id, rhs_scope, pair[1], env_id, depth + 1);
        },

        .address_of => {
            const inner = try self.resolveExprTypeWithEnv(doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return inner.pointerTo(false);
        },

        .deref => {
            const inner = try self.resolveExprTypeWithEnv(doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return inner.deref();
        },

        .array_access => {
            const pair = tree.nodeData(expr_node).node_and_node;
            // Fixed-pattern Zig 0.17 SoA `@typeInfo(T).@"struct".field_types[i]` unwrapping.
            if (try comptime_eval_mod.resolveTypeInfoFieldTypesIndex(self, doc_id, scope, env_id, pair[0], pair[1], depth + 1)) |ft_ty| {
                return ft_ty;
            }
            const lhs_ty = try self.resolveExprTypeWithEnv(doc_id, scope, pair[0], env_id, depth + 1);
            return lhs_ty.elemType();
        },

        .slice_open, .slice, .slice_sentinel => {
            const sl = tree.fullSlice(expr_node) orelse return .unknown;
            const lhs_ty = try self.resolveExprTypeWithEnv(doc_id, scope, sl.ast.sliced, env_id, depth + 1);
            return lhs_ty.sliceType();
        },

        .if_simple, .@"if" => {
            const fi = tree.fullIf(expr_node) orelse return .unknown;
            var budget: u32 = 32;
            const cond_val = try comptime_eval_mod.evalComptimeValue(self, doc_id, scope, env_id, fi.ast.cond_expr, depth + 1, &budget);
            switch (cond_val) {
                .bool_val => |b| {
                    if (b) {
                        const then_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(fi.ast.then_expr)));
                        return try self.resolveExprTypeWithEnv(doc_id, then_scope, fi.ast.then_expr, env_id, depth + 1);
                    } else if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                        return try self.resolveExprTypeWithEnv(doc_id, else_scope, else_n, env_id, depth + 1);
                    }
                    return .unknown;
                },
                .null_val => {
                    if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                        return try self.resolveExprTypeWithEnv(doc_id, else_scope, else_n, env_id, depth + 1);
                    }
                    return .unknown;
                },
                else => {},
            }
            const then_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(fi.ast.then_expr)));
            const then_ty = try self.resolveExprTypeWithEnv(doc_id, then_scope, fi.ast.then_expr, env_id, depth + 1);
            if (then_ty != .unknown) return then_ty;
            if (fi.ast.else_expr.unwrap()) |else_n| {
                const else_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                return try self.resolveExprTypeWithEnv(doc_id, else_scope, else_n, env_id, depth + 1);
            }
            return .unknown;
        },

        .@"switch", .switch_comma => {
            const sw = tree.fullSwitch(expr_node) orelse return .unknown;
            // Container/type-tag `switch (@typeInfo(T))` branching (e.g. `TxPayload`, `wing.Context`).
            if (try comptime_eval_mod.matchTypeInfoSwitchCase(self, doc_id, scope, env_id, sw, depth + 1)) |matched_case| {
                const cscope = findScopeAt(index, tree.tokenStart(tree.firstToken(matched_case.ast.target_expr)));
                return try self.resolveExprTypeWithEnv(doc_id, cscope, matched_case.ast.target_expr, env_id, depth + 1);
            }
            var budget: u32 = 32;
            const cond_val = try comptime_eval_mod.evalComptimeValue(self, doc_id, scope, env_id, sw.ast.condition, depth + 1, &budget);
            if (cond_val != .unknown) {
                var else_case: ?Ast.Node.Index = null;
                for (sw.ast.cases) |case_node| {
                    const sc = tree.fullSwitchCase(case_node) orelse continue;
                    if (sc.ast.values.len == 0) {
                        else_case = sc.ast.target_expr;
                        continue;
                    }
                    for (sc.ast.values) |v| {
                        const cv = try comptime_eval_mod.evalComptimeValue(self, doc_id, scope, env_id, v, depth + 1, &budget);
                        if (comptime_eval_mod.comptimeValuesEqual(cond_val, cv)) {
                            const cscope = findScopeAt(index, tree.tokenStart(tree.firstToken(sc.ast.target_expr)));
                            return try self.resolveExprTypeWithEnv(doc_id, cscope, sc.ast.target_expr, env_id, depth + 1);
                        }
                    }
                }
                if (else_case) |ec| {
                    const escope = findScopeAt(index, tree.tokenStart(tree.firstToken(ec)));
                    return try self.resolveExprTypeWithEnv(doc_id, escope, ec, env_id, depth + 1);
                }
            }
            for (sw.ast.cases) |case_node| {
                const sc = tree.fullSwitchCase(case_node) orelse continue;
                const cscope = findScopeAt(index, tree.tokenStart(tree.firstToken(sc.ast.target_expr)));
                const target_ty = try self.resolveExprTypeWithEnv(doc_id, cscope, sc.ast.target_expr, env_id, depth + 1);
                if (target_ty != .unknown) return target_ty;
            }
            return .unknown;
        },

        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            return try self.resolveBlockBreakType(doc_id, expr_node, env_id, depth + 1);
        },

        .grouped_expression => {
            return try self.resolveExprTypeWithEnv(doc_id, scope, tree.nodeData(expr_node).node_and_token[0], env_id, depth + 1);
        },

        .@"comptime" => {
            return try self.resolveExprTypeWithEnv(doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
        },

        .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
            var sbuf: [2]Ast.Node.Index = undefined;
            const si = tree.fullStructInit(&sbuf, expr_node) orelse return .unknown;
            if (si.ast.type_expr.unwrap()) |ty_node| {
                return try self.resolveExprTypeWithEnv(doc_id, scope, ty_node, env_id, depth + 1);
            }
            return .unknown;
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
            const ai = tree.fullArrayInit(&abuf, expr_node) orelse return .unknown;
            if (ai.ast.type_expr.unwrap()) |ty_node| {
                return try self.resolveExprTypeWithEnv(doc_id, scope, ty_node, env_id, depth + 1);
            }
            if (ai.ast.elements.len > 0) {
                const first_ty = try self.resolveExprTypeWithEnv(doc_id, scope, ai.ast.elements[0], env_id, depth + 1);
                return switch (first_ty) {
                    .container => |c| .{ .pointer_to_container = .{
                        .doc_id = c.doc_id,
                        .scope = c.scope,
                        .name = c.name,
                        .is_slice = true,
                        .env_id = c.env_id,
                    } },
                    else => .unknown,
                };
            }
            return .unknown;
        },

        .enum_literal => {
            const main_tok = tree.nodeMainToken(expr_node);
            if (main_tok > 0) {
                if (try self.resolveExpectedEnumTargetDepth(doc_id, tree.tokenStart(main_tok - 1), depth + 1)) |et| {
                    const cname = self.containerName(et.doc_id, et.scope);
                    switch (et.kind) {
                        .enum_or_union, .container_decl => {
                            const tidx = try self.ensureIndex(et.doc_id);
                            const name = tree.tokenSlice(main_tok);
                            if (lookupMemberForEnumTarget(tidx, et, name)) |mdecl| {
                                const d = tidx.decls[@backingInt(mdecl)];
                                if (d.kind == .function or d.kind == .constant or d.kind == .variable) {
                                    const mty = try self.resolveDeclTypeWithEnv(et.doc_id, mdecl, et.env_id, depth + 1);
                                    if (mty != .unknown) return mty;
                                }
                            }
                            return .{ .container = .{
                                .doc_id = et.doc_id,
                                .scope = et.scope,
                                .name = cname,
                                .env_id = et.env_id,
                            } };
                        },
                        .field_enum => return .{ .field_enum_of = .{
                            .doc_id = et.doc_id,
                            .scope = et.scope,
                            .name = cname,
                            .env_id = et.env_id,
                        } },
                        .decl_enum => return .{ .decl_enum_of = .{
                            .doc_id = et.doc_id,
                            .scope = et.scope,
                            .name = cname,
                            .env_id = et.env_id,
                        } },
                    }
                }
            }
            return .unknown;
        },

        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .bool_and,
        .bool_or,
        .bool_not,
        => return .{ .primitive = "bool" },

        .number_literal => {
            const raw = tree.tokenSlice(tree.nodeMainToken(expr_node));
            const is_float = if (std.mem.startsWith(u8, raw, "0x") or std.mem.startsWith(u8, raw, "0X"))
                std.mem.indexOfAny(u8, raw, ".pP") != null
            else
                std.mem.indexOfAny(u8, raw, ".eE") != null;
            return .{ .primitive = if (is_float) "comptime_float" else "comptime_int" };
        },
        .string_literal, .multiline_string_literal => return .{ .primitive = "[]const u8" },
        .char_literal => return .{ .primitive = "u8" },

        .error_set_decl => {
            if (findScopeByNode(tree, index, expr_node)) |sidx| {
                return .{ .container = .{
                    .doc_id = doc_id,
                    .scope = sidx,
                    .env_id = env_id,
                } };
            }
            return .unknown;
        },

        else => {
            if (isContainerDeclTag(tag)) {
                if (findScopeByNode(tree, index, expr_node)) |sidx| {
                    return .{ .container = .{
                        .doc_id = doc_id,
                        .scope = sidx,
                        .env_id = env_id,
                    } };
                }
            }
            return .unknown;
        },
    }
}

pub fn extractStringLiteral(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    if (tree.nodeTag(node) != .string_literal) return null;
    const raw = tree.tokenSlice(tree.nodeMainToken(node));
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

fn isInsideFunctionScope(index: *const DocumentIndex, start_scope: ScopeIndex) bool {
    var cur: ?ScopeIndex = start_scope;
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.kind == .function) return true;
        cur = sc.parent.unwrap();
    }
    return false;
}

/// Resolves the explicit backing integer of an `enum(T)` or `packed struct(T)` / `packed union(T)` container.
pub fn resolveContainerBackingIntInternal(self: *Workspace, ct: ContainerTarget, depth: u8) Allocator.Error!ResolvedType {
    return try self.resolveContainerBackingInt(ct, depth);
}

fn resolveContainerBackingInt(self: *Workspace, ct: ContainerTarget, depth: u8) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(ct.doc_id);
    const index = try self.ensureIndex(ct.doc_id);
    const sc = index.scopes[@backingInt(ct.scope)];
    const cnode = sc.node.unwrap() orelse return .unknown;
    var buf: [2]Ast.Node.Index = undefined;
    const cd = tree.fullContainerDecl(&buf, cnode) orelse return .unknown;
    if (cd.ast.arg.unwrap()) |arg_node| {
        const parent_scope = sc.parent.unwrap() orelse .root;
        const ty = try self.resolveExprTypeWithEnv(ct.doc_id, parent_scope, arg_node, ct.env_id, depth + 1);
        if (ty != .unknown) return ty;
    }
    return if (sc.kind == .container_enum) .{ .primitive = "usize" } else .unknown;
}

pub fn stripQuotedIdent(raw: []const u8) []const u8 {
    if (raw.len >= 3 and raw[0] == '@' and raw[1] == '"' and raw[raw.len - 1] == '"') {
        return raw[2 .. raw.len - 1];
    }
    return raw;
}

pub fn wrapPrimitiveSliceInternal(prim: []const u8, is_const: bool) ?[]const u8 {
    return wrapPrimitiveSlice(prim, is_const);
}

fn wrapPrimitiveSlice(prim: []const u8, is_const: bool) ?[]const u8 {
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

fn wrapPrimitivePtr(prim: []const u8, is_const: bool) ?[]const u8 {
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

/// Returns true if AST `node` denotes a type/module namespace (e.g. `std.mem`, `Point`, `ArrayList(u8)`)
/// rather than a value receiver (`allocator`, `list`, `mal.slice()`).
fn isNodeTypeOrNamespace(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!bool {
    if (depth >= 8) return false;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    switch (tree.nodeTag(node)) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (env_id != .none) {
                if (self.lookupTypeEnv(env_id, name)) |bv| {
                    if (bv == .type_val) return true;
                }
            }
            if (std.zig.primitives.isPrimitive(name)) return true;
            if (lookupInScopeChain(index, scope, name)) |didx| {
                return try self.isDeclTypeOrNamespace(doc_id, index.decls[@backingInt(didx)], depth + 1);
            }
            return false;
        },
        .field_access => {
            const pair = tree.nodeData(node).node_and_token;
            const lhs_ty = try self.resolveExprTypeWithEnv(doc_id, scope, pair[0], env_id, depth + 1);
            const ct = lhs_ty.containerTarget() orelse return false;
            const tidx = try self.ensureIndex(ct.doc_id);
            const mdecl = lookupMember(tidx, ct.scope, stripQuotedIdent(tree.tokenSlice(pair[1]))) orelse return false;
            return try self.isDeclTypeOrNamespace(ct.doc_id, tidx.decls[@backingInt(mdecl)], depth + 1);
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const bname = tree.tokenSlice(tree.nodeMainToken(node));
            return std.mem.eql(u8, bname, "@This") or std.mem.eql(u8, bname, "@import") or
                std.mem.eql(u8, bname, "@TypeOf") or std.mem.eql(u8, bname, "@FieldType");
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, node) orelse return false;
            const callee = try self.resolveExprTypeWithEnv(doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
            if (callee == .function) return try self.isGenericTypeConstructor(callee.function);
            return false;
        },
        .grouped_expression => return try self.isNodeTypeOrNamespace(doc_id, scope, env_id, tree.nodeData(node).node_and_token[0], depth + 1),
        else => return isContainerDeclTag(tree.nodeTag(node)),
    }
}

fn isFnParamAnytype(self: *Workspace, sym: SymbolRef, param_index: u32) Allocator.Error!bool {
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    if (decl.kind != .function) return false;
    const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
        tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, proto_node) orelse return false;
    var it = proto.iterate(tree);
    var i: u32 = 0;
    while (it.next()) |param| : (i += 1) {
        if (i == param_index) {
            return param.type_expr == null and param.anytype_ellipsis3 != null;
        }
    }
    return false;
}

pub fn firstBoundContainerInEnvInternal(self: *const Workspace, env_id: TypeEnvId) ?ResolvedType {
    return self.firstBoundContainerInEnv(env_id);
}

fn firstBoundContainerInEnv(self: *const Workspace, env_id: TypeEnvId) ?ResolvedType {
    if (env_id == .none) return null;
    const idx = @backingInt(env_id);
    if (idx >= self.type_envs.items.len) return null;
    const env = &self.type_envs.items[idx];
    for (env.bindings[0..env.len]) |e| {
        if (e.value == .type_val) {
            if (e.value.type_val.containerTarget() != null) return e.value.type_val;
        }
    }
    return null;
}

pub fn evalComptimeValueInternal(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    depth: u8,
    budget: *u32,
) Allocator.Error!ComptimeValue {
    return try comptime_eval_mod.evalComptimeValue(self, doc_id, scope, env_id, node, depth, budget);
}

fn compactNodeSource(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    const raw = std.mem.trim(u8, tree.getNodeSource(node), " \t\r\n");
    if (raw.len == 0 or raw.len > 64) return null;
    if (std.mem.indexOfScalar(u8, raw, '\n') != null) return null;
    return raw;
}

/// Locates the `ScopeIndex` created for `node` in O(depth) via `findScopeAt` + parent walk,
/// with a linear fallback if needed.
pub fn findScopeByNodeInternal(tree: *const Ast, index: *const DocumentIndex, node: Ast.Node.Index) ?ScopeIndex {
    return findScopeByNode(tree, index, node);
}

fn findScopeByNode(tree: *const Ast, index: *const DocumentIndex, node: Ast.Node.Index) ?ScopeIndex {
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

/// Finds the result type of a labeled block expression `blk: { ... break :blk expr; }`.
fn resolveBlockBreakType(
    self: *Workspace,
    doc_id: DocId,
    block_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    var buf: [2]Ast.Node.Index = undefined;
    const stmts = tree.blockStatements(&buf, block_node) orelse return .unknown;
    for (stmts) |stmt| {
        if (tree.nodeTag(stmt) == .@"break") {
            if (tree.nodeData(stmt).opt_token_and_opt_node[1].unwrap()) |val_node| {
                const vscope = findScopeAt(index, tree.tokenStart(tree.firstToken(val_node)));
                const ty = try self.resolveExprTypeWithEnv(doc_id, vscope, val_node, env_id, depth + 1);
                if (ty != .unknown) return ty;
            }
        }
    }
    return .unknown;
}

pub fn resolveDeclType(self: *Workspace, doc_id: DocId, decl_idx: DeclIndex, depth: u8) Allocator.Error!ResolvedType {
    return try self.resolveDeclTypeWithEnv(doc_id, decl_idx, .none, depth);
}

pub fn resolveDeclTypeWithEnv(
    self: *Workspace,
    doc_id: DocId,
    decl_idx: DeclIndex,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];

    switch (decl.kind) {
        .type_struct, .type_enum, .type_union, .type_opaque => {
            if (decl.body_scope.unwrap()) |bs| {
                return .{ .container = .{
                    .doc_id = doc_id,
                    .scope = bs,
                    .name = decl.name,
                    .env_id = if (isInsideFunctionScope(index, bs)) env_id else .none,
                } };
            }
        },
        .container_field, .constant => {
            if (decl.body_scope.unwrap()) |bs| {
                return .{ .container = .{
                    .doc_id = doc_id,
                    .scope = bs,
                    .name = decl.name,
                    .env_id = if (isInsideFunctionScope(index, bs)) env_id else .none,
                } };
            }
        },
        .function => return .{ .function = .{ .doc_id = doc_id, .decl_index = decl_idx, .env_id = env_id } },
        .capture => return try self.resolveCaptureType(doc_id, index, decl, env_id, depth + 1),
        .parameter => {
            if (env_id != .none) {
                if (self.lookupTypeEnv(env_id, decl.name)) |bval| {
                    if (bval == .type_val) return bval.type_val;
                }
            }
            if (decl.type_node == .none) {
                return try self.resolveAnytypeParam(doc_id, decl.scope, decl_idx, depth + 1);
            }
        },
        else => {},
    }

    if (decl.type_node.unwrap()) |ty_node| {
        const ty = try self.resolveExprTypeWithEnv(doc_id, decl.scope, ty_node, env_id, depth + 1);
        // For `const RowT: type = <type_expr>;`, evaluate the initializer so `RowT` resolves to the
        // concrete type (`User`) rather than stopping at `.primitive = "type"`.
        const is_type_alias_const = decl.kind == .constant and
            decl.init_node != .none and
            ty == .primitive and std.mem.eql(u8, ty.primitive, "type");
        if (ty != .unknown and !is_type_alias_const) return ty;
        if (is_type_alias_const) {
            const init_ty = try self.resolveExprTypeWithEnv(doc_id, decl.scope, decl.init_node.unwrap().?, env_id, depth + 1);
            if (init_ty != .unknown) return init_ty;
            return ty;
        }
    }

    if (decl.init_node.unwrap()) |init_node| {
        return try self.resolveExprTypeWithEnv(doc_id, decl.scope, init_node, env_id, depth + 1);
    }

    return .unknown;
}

/// Infers an `anytype` parameter's concrete type from call sites in the defining file
/// and loaded workspace documents (bounded scan, revision-cached, cycle-safe).
fn resolveAnytypeParam(
    self: *Workspace,
    doc_id: DocId,
    fn_scope: ScopeIndex,
    param_decl_idx: DeclIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    self.ensureRevisionCaches();

    const key: AnytypeCacheKey = .{ .doc_id = doc_id, .decl_index = param_decl_idx };
    if (self.anytype_cache.get(key)) |cached| return cached;

    // Insert `.unknown` immediately to break any recursive self-calls.
    try self.anytype_cache.put(self.gpa, key, .unknown);

    const index = try self.ensureIndex(doc_id);
    const fn_decl_idx = findDeclOwningScope(index, fn_scope) orelse return .unknown;
    const fn_decl = index.decls[@backingInt(fn_decl_idx)];
    if (fn_decl.kind != .function) return .unknown;

    // Determine 0-based parameter index of `param_decl_idx` in `fn_scope`.
    const fsc = index.scopes[@backingInt(fn_scope)];
    var param_idx: u32 = 0;
    var found_param = false;
    for (index.decls[fsc.decls_start..][0..fsc.decls_len], 0..) |d, off| {
        if (d.kind != .parameter) continue;
        const didx: DeclIndex = @fromBackingInt(fsc.decls_start + @as(u32, @intCast(off)));
        if (didx == param_decl_idx) {
            found_param = true;
            break;
        }
        param_idx += 1;
    }
    if (!found_param) return .unknown;

    // 1. Scan the defining document first.
    if (try self.scanDocForAnytypeCallArg(doc_id, fn_decl.name, param_idx, depth + 1)) |inferred| {
        try self.anytype_cache.put(self.gpa, key, inferred);
        return inferred;
    }

    // 2. If `pub`, scan up to 32 other loaded workspace documents.
    if (fn_decl.is_pub) {
        var scanned: usize = 0;
        for (self.docs.items) |other_doc| {
            if (other_doc.id == doc_id) continue;
            if (scanned >= 32) break;
            scanned += 1;
            if (try self.scanDocForAnytypeCallArg(other_doc.id, fn_decl.name, param_idx, depth + 1)) |inferred| {
                try self.anytype_cache.put(self.gpa, key, inferred);
                return inferred;
            }
        }
    }

    return .unknown;
}

fn scanDocForAnytypeCallArg(
    self: *Workspace,
    scan_doc_id: DocId,
    fn_name: []const u8,
    param_idx: u32,
    depth: u8,
) Allocator.Error!?ResolvedType {
    const tree = try self.ensureAst(scan_doc_id);
    const idx = try self.ensureIndex(scan_doc_id);
    const starts = tree.tokens.items(.start);
    const limit = @min(tree.tokens.len, 16384);

    var ti: usize = 0;
    while (ti + 1 < limit) : (ti += 1) {
        const tok: Ast.TokenIndex = @intCast(ti);
        if (tree.tokenTag(tok) != .identifier) continue;
        if (tree.tokenTag(tok + 1) != .l_paren) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tok), fn_name)) continue;
        // Skip function declarations (`fn process(...)`).
        if (tok > 0 and tree.tokenTag(tok - 1) == .keyword_fn) continue;

        const call_scope = findScopeAt(idx, starts[ti]);
        var arg_idx = param_idx;
        if (tok >= 2 and tree.tokenTag(tok - 1) == .period) {
            const recv = try self.resolveExprTypeBeforeToken(scan_doc_id, call_scope, tok - 1, depth + 1);
            if (!recv.is_namespace_or_type and recv.ty != .unknown) {
                if (param_idx == 0) return recv.ty;
                arg_idx = param_idx - 1;
            }
        }

        const rparen = skipBalancedParensForward(tree, tok + 1, @intCast(tree.tokens.len)) - 1;
        if (rparen <= tok + 1 or tree.tokenTag(rparen) != .r_paren) continue;

        if (findNthCallArgTokenRange(tree, tok + 1, rparen, arg_idx)) |arg_range| {
            const ty = try self.resolveArgTokenRange(scan_doc_id, call_scope, .none, arg_range.start, arg_range.end, depth + 1);
            if (ty != .unknown) return ty;
        }
    }
    return null;
}

pub const TokenRange = struct {
    start: Ast.TokenIndex,
    end: Ast.TokenIndex,
};

fn findNthCallArgTokenRange(
    tree: *const Ast,
    lparen_tok: Ast.TokenIndex,
    rparen_tok: Ast.TokenIndex,
    target_arg: u32,
) ?TokenRange {
    var cur = lparen_tok + 1;
    var arg_start = cur;
    var arg_i: u32 = 0;
    var pdepth: i32 = 0;
    var bdepth: i32 = 0;
    var cdepth: i32 = 0;

    while (cur < rparen_tok) : (cur += 1) {
        switch (tree.tokenTag(cur)) {
            .l_paren => pdepth += 1,
            .r_paren => pdepth -= 1,
            .l_bracket => bdepth += 1,
            .r_bracket => bdepth -= 1,
            .l_brace => cdepth += 1,
            .r_brace => cdepth -= 1,
            .comma => if (pdepth == 0 and bdepth == 0 and cdepth == 0) {
                if (arg_i == target_arg) {
                    return if (arg_start < cur) .{ .start = arg_start, .end = cur } else null;
                }
                arg_i += 1;
                arg_start = cur + 1;
            },
            else => {},
        }
    }
    if (arg_i == target_arg and arg_start < rparen_tok) {
        return .{ .start = arg_start, .end = rparen_tok };
    }
    return null;
}

pub fn resolveArgTokenRangeInternal(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    return try self.resolveArgTokenRange(doc_id, scope, env_id, start_tok, end_tok, depth);
}

fn resolveArgTokenRange(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth or start_tok >= end_tok) return .unknown;
    const tree = try self.ensureAst(doc_id);
    if (tree.tokenTag(start_tok) == .ampersand and start_tok + 1 < end_tok) {
        const inner = try self.resolveArgTokenRange(doc_id, scope, env_id, start_tok + 1, end_tok, depth + 1);
        return inner.pointerTo(false);
    }
    // Try type-token resolution first (handles `[]const u8`, `?User`, `Box(Point)`, `User`).
    const type_try = try self.resolveTypeTokensWithEnv(doc_id, scope, env_id, start_tok, end_tok, depth + 1);
    if (type_try != .unknown) return type_try;
    // Fall back to backward postfix-chain expression resolution (handles `xs[0]`, `getObj()`, `p.*`).
    const expr_res = try self.resolveExprTypeBeforeTokenWithEnv(doc_id, scope, env_id, end_tok, depth + 1);
    return expr_res.ty;
}

fn resolveCaptureType(
    self: *Workspace,
    doc_id: DocId,
    index: *const DocumentIndex,
    decl: Decl,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const parent_scope = index.scopes[@backingInt(decl.scope)].parent.unwrap() orelse decl.scope;

    switch (decl.capture_kind) {
        .none => return .unknown,
        .error_capture => return .{ .primitive = "anyerror" },
        .payload_unwrap, .payload_unwrap_ptr => {
            const cond_node = decl.init_node.unwrap() orelse return .unknown;
            const tree = try self.ensureAst(doc_id);
            const cond_ty = try self.resolveExprTypeWithEnv(doc_id, parent_scope, cond_node, env_id, depth + 1);
            // `if (@typeInfo(Fn).@"fn".return_type) |ret|` unwraps `?type` without stripping `!` from error-union returns.
            const unwrapped = if (comptime_eval_mod.isTypeInfoFnReturnTypeNode(tree, cond_node))
                cond_ty
            else
                cond_ty.unwrapPayload();
            return if (decl.capture_kind == .payload_unwrap_ptr) unwrapped.pointerTo(false) else unwrapped;
        },
        .for_elem, .for_elem_ptr => {
            const inp_node = decl.init_node.unwrap() orelse return .unknown;
            const tree = try self.ensureAst(doc_id);
            if (tree.nodeTag(inp_node) == .for_range) {
                return .{ .primitive = "usize" };
            }
            const inp_ty = try self.resolveExprTypeWithEnv(doc_id, parent_scope, inp_node, env_id, depth + 1);
            const elem_ty = inp_ty.elemType();
            const is_const = switch (inp_ty) {
                .pointer_to_container => |p| p.is_const,
                else => false,
            };
            return if (decl.capture_kind == .for_elem_ptr) elem_ty.pointerTo(is_const) else elem_ty;
        },
        .switch_payload, .switch_payload_ptr => {
            const cond_node = decl.init_node.unwrap() orelse return .unknown;
            const cond_ty = try self.resolveExprTypeWithEnv(doc_id, parent_scope, cond_node, env_id, depth + 1);
            const resolved = try self.resolveSwitchPayloadType(doc_id, cond_ty, decl.type_node, depth + 1);
            return if (decl.capture_kind == .switch_payload_ptr) resolved.pointerTo(false) else resolved;
        },
    }
}

fn resolveSwitchPayloadType(
    self: *Workspace,
    doc_id: DocId,
    cond_ty: ResolvedType,
    case_opt: Ast.Node.OptionalIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const case_node = case_opt.unwrap() orelse return cond_ty;
    const tree = try self.ensureAst(doc_id);
    const sc = tree.fullSwitchCase(case_node) orelse return cond_ty;

    if (cond_ty.containerTarget()) |ct| {
        const target_idx = try self.ensureIndex(ct.doc_id);
        if (target_idx.scopes[@backingInt(ct.scope)].kind == .container_union) {
            if (sc.ast.values.len == 1) {
                const val = sc.ast.values[0];
                const maybe_tag_name: ?[]const u8 = switch (tree.nodeTag(val)) {
                    .enum_literal => tree.tokenSlice(tree.nodeMainToken(val)),
                    .field_access => tree.tokenSlice(tree.nodeData(val).node_and_token[1]),
                    else => null,
                };
                if (maybe_tag_name) |tag_name| {
                    if (lookupMember(target_idx, ct.scope, tag_name)) |field_decl| {
                        return try self.resolveDeclTypeWithEnv(ct.doc_id, field_decl, ct.env_id, depth + 1);
                    }
                }
            } else if (sc.ast.values.len == 0) {
                return cond_ty;
            }
        }
    }
    return cond_ty;
}

pub fn bindGenericCallFromAstInternal(
    self: *Workspace,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    callee: SymbolRef,
    arg_nodes: []const Ast.Node.Index,
    is_method_call: bool,
    depth: u8,
) Allocator.Error!TypeEnvId {
    return try self.bindGenericCallFromAst(caller_doc, caller_scope, caller_env, callee, arg_nodes, is_method_call, depth);
}

/// Binds formal generic / comptime parameters of `callee` from AST call arguments into
/// a fixed-size stack `TypeEnv`, interned on the workspace for zero per-query heap churn.
fn bindGenericCallFromAst(
    self: *Workspace,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    callee: SymbolRef,
    arg_nodes: []const Ast.Node.Index,
    is_method_call: bool,
    depth: u8,
) Allocator.Error!TypeEnvId {
    if (depth >= max_resolve_depth) return callee.env_id;
    const is_type_ctor = try self.isGenericTypeConstructor(callee);
    if (arg_nodes.len == 0 and !is_type_ctor) return callee.env_id;

    const callee_tree = try self.ensureAst(callee.doc_id);
    const callee_idx = try self.ensureIndex(callee.doc_id);
    const decl = callee_idx.decls[@backingInt(callee.decl_index)];
    if (decl.kind != .function) return callee.env_id;

    const proto_node = if (callee_tree.nodeTag(decl.node) == .fn_decl)
        callee_tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = callee_tree.fullFnProto(&pbuf, proto_node) orelse return callee.env_id;

    var env: TypeEnv = if (is_type_ctor) .{} else self.getTypeEnvCopy(callee.env_id);
    var any_bound = false;

    const param_offset: usize = if (is_method_call and !is_type_ctor) 1 else 0;
    var it = proto.iterate(callee_tree);
    var pi: usize = 0;
    while (it.next()) |param| : (pi += 1) {
        if (pi < param_offset) continue;
        const ai = pi - param_offset;
        if (ai >= arg_nodes.len) break;
        const pname_tok = param.name_token orelse continue;
        const is_comptime = if (param.comptime_noalias) |t| callee_tree.tokenTag(t) == .keyword_comptime else false;
        const is_type_param = if (param.type_expr) |te|
            (callee_tree.nodeTag(te) == .identifier and std.mem.eql(u8, callee_tree.tokenSlice(callee_tree.nodeMainToken(te)), "type"))
        else
            false;
        const is_anytype_param = param.type_expr == null and param.anytype_ellipsis3 != null;
        if (!is_type_ctor and !is_comptime and !is_type_param and !is_anytype_param) continue;

        const pname = callee_tree.tokenSlice(pname_tok);
        const arg_node = arg_nodes[ai];
        var budget: u32 = 32;
        const cval = try comptime_eval_mod.evalComptimeValue(self, caller_doc, caller_scope, caller_env, arg_node, depth + 1, &budget);
        switch (cval) {
            .bool_val => |b| {
                env.put(pname, .{ .bool_val = b });
                any_bound = true;
            },
            .int_val => |iv| {
                env.put(pname, .{ .int_val = iv });
                any_bound = true;
            },
            .null_val => {
                env.put(pname, .null_val);
                any_bound = true;
            },
            .type_val => |tv| {
                env.put(pname, .{ .type_val = tv });
                any_bound = true;
            },
            .struct_lit => |sl| {
                env.put(pname, .{ .struct_lit = sl });
                any_bound = true;
            },
            .unknown => {
                const ty = try self.resolveExprTypeWithEnv(caller_doc, caller_scope, arg_node, caller_env, depth + 1);
                if (ty != .unknown) {
                    env.put(pname, .{ .type_val = ty });
                    any_bound = true;
                }
            },
        }
    }

    if (!any_bound) return if (is_type_ctor) .none else callee.env_id;
    return try self.internTypeEnv(env);
}

/// Token-based counterpart of `bindGenericCallFromAst` for dot-chain queries like
/// `Box(Point).unwrap().` or `std.ArrayList(User).initCapacity(...)`.
fn bindGenericCallFromTokens(
    self: *Workspace,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    callee: SymbolRef,
    lparen_tok: Ast.TokenIndex,
    rparen_tok: Ast.TokenIndex,
    is_method_call: bool,
    depth: u8,
) Allocator.Error!TypeEnvId {
    if (depth >= max_resolve_depth or lparen_tok + 1 >= rparen_tok) return callee.env_id;
    const is_type_ctor = try self.isGenericTypeConstructor(callee);
    const callee_tree = try self.ensureAst(callee.doc_id);
    const callee_idx = try self.ensureIndex(callee.doc_id);
    const decl = callee_idx.decls[@backingInt(callee.decl_index)];
    if (decl.kind != .function) return callee.env_id;

    const proto_node = if (callee_tree.nodeTag(decl.node) == .fn_decl)
        callee_tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = callee_tree.fullFnProto(&pbuf, proto_node) orelse return callee.env_id;

    const caller_tree = try self.ensureAst(caller_doc);
    var env: TypeEnv = if (is_type_ctor) .{} else self.getTypeEnvCopy(callee.env_id);
    var any_bound = false;

    const param_offset: u32 = if (is_method_call and !is_type_ctor) 1 else 0;
    var it = proto.iterate(callee_tree);
    var pi: u32 = 0;
    while (it.next()) |param| : (pi += 1) {
        if (pi < param_offset) continue;
        const ai = pi - param_offset;
        const pname_tok = param.name_token orelse continue;
        const is_comptime = if (param.comptime_noalias) |t| callee_tree.tokenTag(t) == .keyword_comptime else false;
        const is_type_param = if (param.type_expr) |te|
            (callee_tree.nodeTag(te) == .identifier and std.mem.eql(u8, callee_tree.tokenSlice(callee_tree.nodeMainToken(te)), "type"))
        else
            false;
        const is_anytype_param = param.type_expr == null and param.anytype_ellipsis3 != null;
        if (!is_type_ctor and !is_comptime and !is_type_param and !is_anytype_param) continue;

        const arg_range = findNthCallArgTokenRange(caller_tree, lparen_tok, rparen_tok, ai) orelse break;
        const pname = callee_tree.tokenSlice(pname_tok);
        // Bind anonymous struct literal `.{ .as = User, ... }` for dot-chain comptime spec inspection.
        if (arg_range.start + 1 < arg_range.end and
            caller_tree.tokenTag(arg_range.start) == .period and
            caller_tree.tokenTag(arg_range.start + 1) == .l_brace)
        {
            if (findStructInitNodeAtToken(caller_tree, arg_range.start + 1)) |si_node| {
                env.put(pname, .{ .struct_lit = .{
                    .doc_id = caller_doc,
                    .scope = caller_scope,
                    .node = si_node,
                    .env_id = caller_env,
                } });
                any_bound = true;
                continue;
            }
        }
        const first_slice = caller_tree.tokenSlice(arg_range.start);
        if (arg_range.start + 1 == arg_range.end) {
            if (std.mem.eql(u8, first_slice, "null")) {
                env.put(pname, .null_val);
                any_bound = true;
                continue;
            }
            if (std.mem.eql(u8, first_slice, "true")) {
                env.put(pname, .{ .bool_val = true });
                any_bound = true;
                continue;
            }
            if (std.mem.eql(u8, first_slice, "false")) {
                env.put(pname, .{ .bool_val = false });
                any_bound = true;
                continue;
            }
            if (caller_tree.tokenTag(arg_range.start) == .number_literal) {
                if (std.fmt.parseInt(i64, first_slice, 0)) |iv| {
                    env.put(pname, .{ .int_val = iv });
                    any_bound = true;
                    continue;
                } else |_| {}
            }
        }
        const ty = try self.resolveArgTokenRange(caller_doc, caller_scope, caller_env, arg_range.start, arg_range.end, depth + 1);
        if (ty != .unknown) {
            env.put(pname, .{ .type_val = ty });
            any_bound = true;
        }
    }

    if (!any_bound) return if (is_type_ctor) .none else callee.env_id;
    return try self.internTypeEnv(env);
}

fn findStructInitNodeAtToken(tree: *const Ast, lbrace_tok: Ast.TokenIndex) ?Ast.Node.Index {
    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        switch (tree.nodeTag(node)) {
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            => {
                if (tree.nodeMainToken(node) == lbrace_tok) return node;
            },
            else => {},
        }
    }
    return null;
}

/// Resolves the return type of a function call — including Zig generic type constructors
/// like `fn Vec(comptime T: type) type { return struct { ... }; }` and delegating wrappers
/// like `std.ArrayList(T) -> array_list.Aligned(T, null)`!
fn resolveFnCallReturnType(self: *Workspace, doc_id: DocId, fn_decl_idx: DeclIndex, depth: u8) Allocator.Error!ResolvedType {
    return try self.resolveFnCallReturnTypeWithEnv(doc_id, fn_decl_idx, .none, depth);
}

fn resolveFnCallReturnTypeWithEnv(
    self: *Workspace,
    doc_id: DocId,
    fn_decl_idx: DeclIndex,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(fn_decl_idx)];
    const ret_node = decl.type_node.unwrap() orelse return .unknown;
    const eval_scope = decl.body_scope.unwrap() orelse decl.scope;

    // Generic type constructor: `fn Foo(...) type { ... return ...; }`
    if (tree.nodeTag(ret_node) == .identifier and
        std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(ret_node)), "type"))
    {
        if (decl.init_node.unwrap()) |body_node| {
            if (try self.evalReturnedTypeInBody(doc_id, eval_scope, body_node, env_id, decl.name, depth + 1)) |ty| {
                return ty;
            }
        }
        return .unknown;
    }

    return try self.resolveExprTypeWithEnv(doc_id, eval_scope, ret_node, env_id, depth + 1);
}

fn isGenericTypeConstructor(self: *Workspace, sym: SymbolRef) !bool {
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    const ret_node = decl.type_node.unwrap() orelse return false;
    return tree.nodeTag(ret_node) == .identifier and
        std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(ret_node)), "type");
}

/// Evaluates the returned type expression of a generic type constructor body, supporting:
/// - direct `return struct { ... };` (attaching `env_id`)
/// - delegating calls `return array_list.Aligned(T, null);` / `return HashMapUnmanaged(...);`
/// - comptime `if (cond) return ...;` guards (skipping untaken branches like `if (alignment)`)
fn evalReturnedTypeInBody(
    self: *Workspace,
    doc_id: DocId,
    eval_scope: ScopeIndex,
    body_node: Ast.Node.Index,
    env_id: TypeEnvId,
    ctor_name: []const u8,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const tag = tree.nodeTag(body_node);

    switch (tag) {
        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = tree.blockStatements(&buf, body_node) orelse return null;
            // Pass 1: check direct unconditional `return` or comptime-known `if` branches.
            // Prefer an unconditional `return` over an unknown-condition early guard (e.g. `if (alignment) ... return struct {}`).
            var deferred_unknown_if: ?Ast.Node.Index = null;
            for (stmts) |s| {
                const stag = tree.nodeTag(s);
                if (stag == .@"return") {
                    if (try self.evalReturnedTypeInBody(doc_id, eval_scope, s, env_id, ctor_name, depth + 1)) |ty| {
                        return ty;
                    }
                } else if (stag == .if_simple or stag == .@"if") {
                    const fi = tree.fullIf(s) orelse continue;
                    var budget: u32 = 32;
                    const cv = try comptime_eval_mod.evalComptimeValue(self, doc_id, eval_scope, env_id, fi.ast.cond_expr, depth + 1, &budget);
                    switch (cv) {
                        .bool_val => |b| {
                            if (b) {
                                if (try self.evalReturnedTypeInBody(doc_id, eval_scope, fi.ast.then_expr, env_id, ctor_name, depth + 1)) |ty| {
                                    return ty;
                                }
                            } else if (fi.ast.else_expr.unwrap()) |en| {
                                if (try self.evalReturnedTypeInBody(doc_id, eval_scope, en, env_id, ctor_name, depth + 1)) |ty| {
                                    return ty;
                                }
                            }
                        },
                        .null_val => {
                            if (fi.ast.else_expr.unwrap()) |en| {
                                if (try self.evalReturnedTypeInBody(doc_id, eval_scope, en, env_id, ctor_name, depth + 1)) |ty| {
                                    return ty;
                                }
                            }
                        },
                        else => {
                            if (deferred_unknown_if == null) deferred_unknown_if = s;
                        },
                    }
                }
            }
            if (deferred_unknown_if) |if_stmt| {
                const fi = tree.fullIf(if_stmt) orelse return null;
                if (try self.evalReturnedTypeInBody(doc_id, eval_scope, fi.ast.then_expr, env_id, ctor_name, depth + 1)) |ty| {
                    return ty;
                }
                if (fi.ast.else_expr.unwrap()) |en| {
                    if (try self.evalReturnedTypeInBody(doc_id, eval_scope, en, env_id, ctor_name, depth + 1)) |ty| {
                        return ty;
                    }
                }
            }
            return null;
        },
        .@"return" => {
            const rv = tree.nodeData(body_node).opt_node.unwrap() orelse return null;
            if (isContainerDeclTag(tree.nodeTag(rv))) {
                if (findScopeByNode(tree, index, rv)) |cscope| {
                    return .{ .container = .{
                        .doc_id = doc_id,
                        .scope = cscope,
                        .name = ctor_name,
                        .env_id = env_id,
                    } };
                }
            }
            const rscope = findScopeAt(index, tree.tokenStart(tree.firstToken(rv)));
            const ty = try self.resolveExprTypeWithEnv(doc_id, rscope, rv, env_id, depth + 1);
            return if (ty != .unknown) ty else null;
        },
        else => return null,
    }
}

pub fn containerNameInternal(self: *const Workspace, doc_id: DocId, scope: ScopeIndex) ?[]const u8 {
    return self.containerName(doc_id, scope);
}

/// Finds the owning declaration name of a container scope (if any).
fn containerName(self: *const Workspace, doc_id: DocId, scope: ScopeIndex) ?[]const u8 {
    const doc = self.getDoc(doc_id);
    const index = &(doc.index orelse return null);
    if (findDeclOwningScope(index, scope)) |didx| {
        return index.decls[@backingInt(didx)].name;
    }
    return null;
}

pub fn findDeclOwningScopeInternal(index: *const DocumentIndex, target_scope: ScopeIndex) ?DeclIndex {
    return findDeclOwningScope(index, target_scope);
}

fn findDeclOwningScope(index: *const DocumentIndex, target_scope: ScopeIndex) ?DeclIndex {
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

/// Resolves the symbol (local, member, contextual enum tag, or imported module root) under `byte_offset`.
pub const CursorTarget = union(enum) {
    decl: SymbolRef,
    file_root: DocId,
};

pub fn resolveSymbolAt(self: *Workspace, doc_id: DocId, byte_offset: u32) !?CursorTarget {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    // Check if cursor sits on an `@import("...")` string literal.
    for (index.imports) |imp| {
        const start = tree.tokenStart(imp.token);
        const end = start + @as(u32, @intCast(tree.tokenSlice(imp.token).len));
        if (byte_offset >= start and byte_offset <= end) {
            if (try self.resolveImport(doc_id, imp.specifier)) |target_doc| {
                return .{ .file_root = target_doc };
            }
        }
    }

    const tok = findTokenAtOffset(tree, byte_offset) orelse return null;
    if (tree.tokenTag(tok) != .identifier) return null;

    const ident = tree.tokenSlice(tok);
    const scope = findScopeAt(index, byte_offset);

    // Check if this identifier is preceded by `.` (member chain, `error.Name`, struct field init, or contextual enum tag).
    if (tok > 0 and tree.tokenTag(tok - 1) == .period) {
        // Error literal `error.<Name>`: resolve to the declaring `error{ Name }` member in
        // enclosing switch scrutinee or enclosing function's return error set.
        if (tok >= 2 and tree.tokenTag(tok - 2) == .keyword_error) {
            if (try error_sets_mod.resolveErrorDeclAt(self, doc_id, scope, byte_offset, ident)) |err_sym| {
                return .{ .decl = err_sym };
            }
            return null;
        }
        if (try self.resolveDotChainBeforeToken(doc_id, scope, tok - 1)) |target| {
            const target_idx = try self.ensureIndex(target.doc_id);
            if (lookupMember(target_idx, target.scope, ident)) |member_idx| {
                return .{ .decl = .{ .doc_id = target.doc_id, .decl_index = member_idx, .env_id = target.env_id } };
            }
        }
        // Struct field initializer `.field = value`
        if (tok + 1 < tree.tokens.len and tree.tokenTag(tok + 1) == .equal) {
            if (try self.resolveEnclosingStructInitContainer(doc_id, scope, tok - 1, 0)) |st| {
                const st_idx = try self.ensureIndex(st.doc_id);
                if (lookupMember(st_idx, st.scope, ident)) |member_idx| {
                    return .{ .decl = .{ .doc_id = st.doc_id, .decl_index = member_idx, .env_id = st.env_id } };
                }
            }
        }
        // Contextual enum / tagged-union / `FieldEnum` / `DeclEnum` literal `.tag`
        if (try self.resolveExpectedEnumTarget(doc_id, tree.tokenStart(tok - 1))) |enum_target| {
            const target_idx = try self.ensureIndex(enum_target.doc_id);
            if (lookupMemberForEnumTarget(target_idx, enum_target, ident)) |member_idx| {
                return .{ .decl = .{ .doc_id = enum_target.doc_id, .decl_index = member_idx, .env_id = enum_target.env_id } };
            }
        }
        // Never fall through to lexical scope for `.ident` (prevents `.id` jumping to local params!).
        return null;
    }

    if (lookupInScopeChain(index, scope, ident)) |decl_idx| {
        return .{ .decl = .{ .doc_id = doc_id, .decl_index = decl_idx } };
    }
    return null;
}

fn lookupMemberForEnumTarget(index: *const DocumentIndex, target: ExpectedEnumTarget, name: []const u8) ?DeclIndex {
    const sc = index.scopes[@backingInt(target.scope)];
    const decls = index.decls[sc.decls_start..][0..sc.decls_len];
    for (decls, 0..) |d, off| {
        if (!std.mem.eql(u8, d.name, name)) continue;
        const ok = switch (target.kind) {
            .enum_or_union => d.kind != .test_block,
            .container_decl => d.kind != .container_field and d.kind != .enum_field and d.kind != .test_block,
            .field_enum => d.kind == .container_field,
            .decl_enum => d.kind != .container_field and d.kind != .enum_field and d.kind != .test_block,
        };
        if (ok) return @fromBackingInt(sc.decls_start + @as(u32, @intCast(off)));
    }
    return null;
}

/// Maps an already-resolved `ResolvedType` directly to its declaring `CursorTarget`
/// (reused by `resolveTypeDefinitionAt` and clickable inlay hints without double resolution).
pub fn resolveTypeTarget(self: *Workspace, ty: ResolvedType) Allocator.Error!?CursorTarget {
    const maybe_ct: ?ContainerTarget = switch (ty) {
        .container => |c| .{ .doc_id = c.doc_id, .scope = c.scope },
        .pointer_to_container => |p| .{ .doc_id = p.doc_id, .scope = p.scope },
        .optional_of_container => |c| .{ .doc_id = c.doc_id, .scope = c.scope },
        .error_union_of_container => |c| .{ .doc_id = c.doc_id, .scope = c.scope },
        .field_enum_of => |c| .{ .doc_id = c.doc_id, .scope = c.scope },
        .decl_enum_of => |c| .{ .doc_id = c.doc_id, .scope = c.scope },
        else => null,
    };
    const ct = maybe_ct orelse return null;
    if (ct.scope == .root) return .{ .file_root = ct.doc_id };

    const c_idx = try self.ensureIndex(ct.doc_id);
    if (findDeclOwningScope(c_idx, ct.scope)) |owner_decl| {
        return .{ .decl = .{ .doc_id = ct.doc_id, .decl_index = owner_decl } };
    }
    // Anonymous struct returned by a generic type constructor `fn Box(...) type`:
    // walk up to the enclosing `.function` scope and jump to that constructor decl.
    var cur: ?ScopeIndex = c_idx.scopes[@backingInt(ct.scope)].parent.unwrap();
    while (cur) |sidx| {
        if (c_idx.scopes[@backingInt(sidx)].kind == .function) {
            if (findDeclOwningScope(c_idx, sidx)) |fn_decl| {
                return .{ .decl = .{ .doc_id = ct.doc_id, .decl_index = fn_decl } };
            }
            break;
        }
        cur = c_idx.scopes[@backingInt(sidx)].parent.unwrap();
    }
    return .{ .file_root = ct.doc_id };
}

/// Resolves the type declaration target for `textDocument/typeDefinition`.
pub fn resolveTypeDefinitionAt(self: *Workspace, doc_id: DocId, byte_offset: u32) !?CursorTarget {
    const sym_target = (try self.resolveSymbolAt(doc_id, byte_offset)) orelse return null;
    switch (sym_target) {
        .file_root => |fdoc| return .{ .file_root = fdoc },
        .decl => |sym| {
            const tidx = try self.ensureIndex(sym.doc_id);
            const decl = tidx.decls[@backingInt(sym.decl_index)];
            switch (decl.kind) {
                .type_struct, .type_enum, .type_union, .type_opaque => return .{ .decl = sym },
                else => {},
            }

            var ty = try self.resolveDeclTypeWithEnv(sym.doc_id, sym.decl_index, sym.env_id, 0);
            if (ty == .function) {
                const fsym = ty.function;
                ty = try self.resolveFnCallReturnTypeWithEnv(fsym.doc_id, fsym.decl_index, fsym.env_id, 1);
            }
            return try self.resolveTypeTarget(ty);
        },
    }
}

// -----------------------------------------------------------------------------
// Wave 3 Introspection APIs: Struct Init, Switch Context, Comptime Value,
// Method Classification, Container Summary, and Postfix Receiver Span
// -----------------------------------------------------------------------------

pub const ByteSpan = struct {
    start: u32,
    end: u32,
};

pub const StructInitContext = struct {
    container: ContainerTarget,
    /// Byte span of the enclosing `{ ... }` struct initializer (`start` = `{`, `end` = byte after `}` or EOF).
    brace_span: ByteSpan,
    /// Byte offset immediately before the closing `}` (ideal insertion point for missing fields).
    insert_offset: u32,
    /// Fixed-size inline list of already-assigned field names at depth 0 (zero heap allocations).
    assigned_buf: [64][]const u8 = undefined,
    assigned_len: u8 = 0,
    has_trailing_comma: bool = false,
    is_empty: bool = true,
    /// True when cursor sits in field-name position (after `{`, `,`, or leading `.`), false after `=`.
    in_field_name_pos: bool = false,

    pub fn assignedFields(self: *const StructInitContext) []const []const u8 {
        return self.assigned_buf[0..self.assigned_len];
    }

    pub fn isFieldAssigned(self: *const StructInitContext, field_name: []const u8) bool {
        for (self.assigned_buf[0..self.assigned_len]) |f| {
            if (std.mem.eql(u8, f, field_name)) return true;
        }
        return false;
    }

    fn recordAssigned(self: *StructInitContext, field_name: []const u8) void {
        if (self.isFieldAssigned(field_name)) return;
        if (self.assigned_len < self.assigned_buf.len) {
            self.assigned_buf[self.assigned_len] = field_name;
            self.assigned_len += 1;
        }
    }
};

pub const SwitchContext = struct {
    container: ContainerTarget,
    /// True if the scrutinee is a tagged union (arms may carry `|payload|`), false for plain enum.
    is_tagged_union: bool = false,
    /// True if the scrutinee is an error set (`switch (err) { error.OutOfMemory => ... }`).
    is_error_set: bool = false,
    /// Resolved error names when `is_error_set == true`.
    error_set: ErrorSetResult = .{},
    /// Byte span of the `switch (...) { ... }` braces (`start` = `{`, `end` = byte after `}` or EOF).
    brace_span: ByteSpan,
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

    pub fn coveredTags(self: *const SwitchContext) []const []const u8 {
        return self.covered_buf[0..self.covered_len];
    }

    pub fn isTagCovered(self: *const SwitchContext, tag_name: []const u8) bool {
        for (self.covered_buf[0..self.covered_len]) |t| {
            if (std.mem.eql(u8, t, tag_name)) return true;
        }
        return false;
    }

    fn recordCovered(self: *SwitchContext, tag_name: []const u8) void {
        if (self.isTagCovered(tag_name)) return;
        if (self.covered_len < self.covered_buf.len) {
            self.covered_buf[self.covered_len] = tag_name;
            self.covered_len += 1;
        }
    }
};

/// Resolves the enclosing struct literal (`MyStruct{ ... }` or anonymous `.{ ... }`)
/// at `byte_offset`, returning its target container, `{ ... }` byte span, insertion offset,
/// already-assigned field names, and whether the cursor is in field-name position.
pub fn resolveExpectedStructInit(self: *Workspace, doc_id: DocId, byte_offset: u32) !?StructInitContext {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return null;

    // Locate the token at or right after `byte_offset` so scanning backward finds the enclosing `{`.
    const cursor_tok = findTokenIndexAtOrBefore(tree, byte_offset);
    const lbrace_tok = findEnclosingStructInitLBrace(tree, cursor_tok, byte_offset) orelse return null;
    if (lbrace_tok == 0) return null;

    const scope = findScopeAt(index, starts[lbrace_tok]);
    const container: ContainerTarget = blk: {
        if (tree.tokenTag(lbrace_tok - 1) == .period) {
            const expected_ty = (try self.resolveExpectedTypeAtDot(doc_id, scope, lbrace_tok - 1, 0)) orelse return null;
            break :blk expected_ty.unwrapPayload().containerTarget() orelse return null;
        }
        // Reject function bodies (`fn foo() Point {`), control flow, and container defs.
        if (isNonStructInitBrace(tree, lbrace_tok)) return null;
        const res = try self.resolveExprTypeBeforeToken(doc_id, scope, lbrace_tok, 0);
        if (!res.is_namespace_or_type) return null;
        break :blk res.ty.unwrapPayload().containerTarget() orelse return null;
    };

    const tidx = try self.ensureIndex(container.doc_id);
    const ckind = tidx.scopes[@backingInt(container.scope)].kind;
    if (ckind != .container_struct and ckind != .container_union and ckind != .file_root) return null;

    var ctx: StructInitContext = .{
        .container = container,
        .brace_span = .{ .start = starts[lbrace_tok], .end = @intCast(tree.source.len) },
        .insert_offset = @intCast(tree.source.len),
    };

    // Scan forward across `{ ... }` to collect depth-0 `.field = ...` assignments and closing `}`.
    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var rbrace_tok: ?Ast.TokenIndex = null;
    var last_content_tok: ?Ast.TokenIndex = null;

    var scan: Ast.TokenIndex = lbrace_tok + 1;
    while (scan < tree.tokens.len) : (scan += 1) {
        const tag = tree.tokenTag(scan);
        if (tag == .eof) break;
        if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
            if (tag == .r_brace) {
                rbrace_tok = scan;
                break;
            }
            if (tag != .doc_comment and tag != .container_doc_comment) {
                last_content_tok = scan;
            }
            if (tag == .period and scan + 2 < tree.tokens.len and
                tree.tokenTag(scan + 1) == .identifier and
                tree.tokenTag(scan + 2) == .equal)
            {
                ctx.recordAssigned(tree.tokenSlice(scan + 1));
            }
        }
        switch (tag) {
            .l_brace => brace_depth += 1,
            .r_brace => if (brace_depth > 0) {
                brace_depth -= 1;
            },
            .l_paren => paren_depth += 1,
            .r_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .l_bracket => bracket_depth += 1,
            .r_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            else => {},
        }
    }

    if (rbrace_tok) |rb| {
        ctx.brace_span.end = starts[rb] + @as(u32, @intCast(tree.tokenSlice(rb).len));
        ctx.insert_offset = starts[rb];
    } else if (last_content_tok) |lc| {
        const lc_end = starts[lc] + @as(u32, @intCast(tree.tokenSlice(lc).len));
        ctx.brace_span.end = lc_end;
        ctx.insert_offset = lc_end;
    } else {
        ctx.insert_offset = starts[lbrace_tok] + 1;
    }

    ctx.is_empty = (last_content_tok == null);
    ctx.has_trailing_comma = if (last_content_tok) |lc| tree.tokenTag(lc) == .comma else true;
    ctx.in_field_name_pos = isCursorInStructFieldNamePos(tree, lbrace_tok, byte_offset);
    return ctx;
}

fn findTokenIndexAtOrBefore(tree: *const Ast, byte_offset: u32) Ast.TokenIndex {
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

fn findEnclosingStructInitLBrace(tree: *const Ast, cursor_tok: Ast.TokenIndex, byte_offset: u32) ?Ast.TokenIndex {
    const starts = tree.tokens.items(.start);
    // If cursor is directly on `{` of `.{ ... }` or `T{ ... }`, or on `.` right before `{`.
    if (tree.tokenTag(cursor_tok) == .l_brace and byte_offset >= starts[cursor_tok]) {
        return cursor_tok;
    }
    if (tree.tokenTag(cursor_tok) == .period and cursor_tok + 1 < tree.tokens.len and
        tree.tokenTag(cursor_tok + 1) == .l_brace and byte_offset <= starts[cursor_tok + 1])
    {
        return cursor_tok + 1;
    }

    // Start scanning from the token strictly before `byte_offset` when cursor sits on `}`.
    var scan: Ast.TokenIndex = cursor_tok;
    if (tree.tokenTag(scan) == .r_brace and byte_offset <= starts[scan]) {
        // Cursor right before `}` — treat as inside this `{ ... }` by starting one token earlier.
        if (scan == 0) return null;
        scan -= 1;
    }

    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    while (true) {
        const tag = tree.tokenTag(scan);
        switch (tag) {
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
                    return scan;
                }
                if (brace_depth > 0) brace_depth -= 1;
            },
            .r_paren => paren_depth += 1,
            .l_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            .semicolon => if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) return null,
            else => {},
        }
        if (scan == 0) break;
        scan -= 1;
    }
    return null;
}

fn isNonStructInitBrace(tree: *const Ast, lbrace_tok: Ast.TokenIndex) bool {
    if (lbrace_tok == 0) return true;
    const prev = lbrace_tok - 1;
    switch (tree.tokenTag(prev)) {
        .keyword_struct,
        .keyword_enum,
        .keyword_union,
        .keyword_opaque,
        .keyword_else,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_comptime,
        .keyword_catch,
        .keyword_test,
        .keyword_try,
        .keyword_orelse,
        .pipe,
        .colon,
        .equal_angle_bracket_right,
        .string_literal,
        => return true,
        .r_paren => {
            if (findMatchingLParen(tree, prev)) |lp| {
                if (lp > 0) {
                    switch (tree.tokenTag(lp - 1)) {
                        .keyword_if, .keyword_while, .keyword_for, .keyword_switch, .keyword_struct, .keyword_enum, .keyword_union => return true,
                        else => {},
                    }
                }
            }
        },
        else => {},
    }
    // Check if this `{` is a function body (`fn name(...) RetType {`).
    var pdepth: i32 = 0;
    var scan = prev;
    var steps: usize = 0;
    while (steps < 64) : (steps += 1) {
        const tag = tree.tokenTag(scan);
        switch (tag) {
            .r_paren => pdepth += 1,
            .l_paren => {
                if (pdepth == 0) return false;
                pdepth -= 1;
            },
            .keyword_fn => if (pdepth == 0) return true,
            .semicolon, .equal, .comma, .l_brace, .r_brace, .keyword_return, .keyword_const, .keyword_var => if (pdepth == 0) return false,
            else => {},
        }
        if (scan == 0) break;
        scan -= 1;
    }
    return false;
}

fn isCursorInStructFieldNamePos(tree: *const Ast, lbrace_tok: Ast.TokenIndex, byte_offset: u32) bool {
    const starts = tree.tokens.items(.start);
    if (byte_offset <= starts[lbrace_tok]) return false;

    // Walk forward from `lbrace_tok + 1` to the last token strictly before `byte_offset`,
    // ensuring we are at depth 0 inside `{ ... }`.
    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var last_tok: Ast.TokenIndex = lbrace_tok;

    var scan: Ast.TokenIndex = lbrace_tok + 1;
    while (scan < tree.tokens.len) : (scan += 1) {
        const tag = tree.tokenTag(scan);
        if (tag == .eof) break;
        if (starts[scan] >= byte_offset) break;
        if (tag == .doc_comment or tag == .container_doc_comment) continue;
        // If cursor is inside an identifier token (`starts[scan] < byte_offset <= end`), stop before it.
        const tok_end = starts[scan] + @as(u32, @intCast(tree.tokenSlice(scan).len));
        if (tag == .identifier and byte_offset <= tok_end) break;

        last_tok = scan;
        switch (tag) {
            .l_brace => brace_depth += 1,
            .r_brace => if (brace_depth > 0) {
                brace_depth -= 1;
            } else return false,
            .l_paren => paren_depth += 1,
            .r_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .l_bracket => bracket_depth += 1,
            .r_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            else => {},
        }
    }

    if (brace_depth != 0 or paren_depth != 0 or bracket_depth != 0) return false;
    return switch (tree.tokenTag(last_tok)) {
        .l_brace, .comma => true,
        .period => last_tok > 0 and (tree.tokenTag(last_tok - 1) == .l_brace or tree.tokenTag(last_tok - 1) == .comma),
        else => false,
    };
}

/// Resolves the enclosing `switch (expr) { ... }` context at `byte_offset`, returning its
/// enum / tagged-union container target, already-covered tags, `has_else`, `insert_offset`,
/// and whether the cursor sits on a case pattern LHS.
pub fn resolveSwitchContext(self: *Workspace, doc_id: DocId, byte_offset: u32) !?SwitchContext {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return null;

    const sw_tokens = findEnclosingSwitchTokens(tree, byte_offset) orelse return null;
    const cond_scope = findScopeAt(index, starts[sw_tokens.lparen]);
    const cond_res = try self.resolveExprTypeBeforeToken(doc_id, cond_scope, sw_tokens.rparen, 0);

    var ctx: SwitchContext = .{
        .container = .{ .doc_id = doc_id, .scope = .root },
        .brace_span = .{ .start = starts[sw_tokens.lbrace], .end = @intCast(tree.source.len) },
        .insert_offset = @intCast(tree.source.len),
    };

    var resolved_kind = false;
    if (cond_res.ty.unwrapPayload().containerTarget()) |ct| {
        const tidx = try self.ensureIndex(ct.doc_id);
        const ckind = tidx.scopes[@backingInt(ct.scope)].kind;
        if (ckind == .container_enum or ckind == .container_union) {
            ctx.container = ct;
            ctx.is_tagged_union = (ckind == .container_union);
            resolved_kind = true;
        } else if (ckind == .error_set) {
            var eset: ErrorSetResult = .{ .container = ct };
            error_sets_mod.collectErrorSetFromScope(tidx, ct.scope, &eset);
            ctx.container = ct;
            ctx.is_error_set = true;
            ctx.error_set = eset;
            resolved_kind = true;
        }
    }
    if (!resolved_kind) {
        if (try error_sets_mod.resolveErrorSetFromTokenRange(self, doc_id, cond_scope, sw_tokens.lparen + 1, sw_tokens.rparen, 0)) |eset| {
            ctx.is_error_set = true;
            ctx.error_set = eset;
            ctx.container = eset.container orelse .{ .doc_id = doc_id, .scope = .root };
            resolved_kind = true;
        }
    }
    if (!resolved_kind) return null;

    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var in_pattern = true;
    var cursor_in_pattern = false;
    var cursor_checked = false;
    var rbrace_tok: ?Ast.TokenIndex = null;
    var last_content_tok: ?Ast.TokenIndex = null;

    var scan: Ast.TokenIndex = sw_tokens.lbrace + 1;
    while (scan < tree.tokens.len) : (scan += 1) {
        const tag = tree.tokenTag(scan);
        if (tag == .eof) break;

        if (!cursor_checked and byte_offset > starts[sw_tokens.lbrace] and starts[scan] >= byte_offset) {
            cursor_in_pattern = in_pattern and brace_depth == 0 and paren_depth == 0 and bracket_depth == 0;
            cursor_checked = true;
        }

        if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
            if (tag == .r_brace) {
                rbrace_tok = scan;
                break;
            }
            if (tag != .doc_comment and tag != .container_doc_comment) {
                last_content_tok = scan;
            }
            if (in_pattern) {
                if (tag == .keyword_else) {
                    ctx.has_else = true;
                } else if (tag == .period and scan + 1 < tree.tokens.len and tree.tokenTag(scan + 1) == .identifier) {
                    ctx.recordCovered(tree.tokenSlice(scan + 1));
                } else if (tag == .equal_angle_bracket_right) {
                    in_pattern = false;
                }
            } else {
                if (tag == .comma) {
                    in_pattern = true;
                }
            }
        }

        switch (tag) {
            .l_brace => brace_depth += 1,
            .r_brace => if (brace_depth > 0) {
                brace_depth -= 1;
                // In Zig, a switch prong ending with a `{ ... }` block omits the trailing comma.
                if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0 and !in_pattern) {
                    const next_tag: std.zig.Token.Tag = if (scan + 1 < tree.tokens.len) tree.tokenTag(scan + 1) else .eof;
                    if (next_tag != .period and next_tag != .keyword_catch and next_tag != .keyword_orelse) {
                        in_pattern = true;
                    }
                }
            },
            .l_paren => paren_depth += 1,
            .r_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .l_bracket => bracket_depth += 1,
            .r_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            else => {},
        }
    }

    if (!cursor_checked and byte_offset > starts[sw_tokens.lbrace]) {
        cursor_in_pattern = in_pattern and brace_depth == 0 and paren_depth == 0 and bracket_depth == 0;
    }

    if (rbrace_tok) |rb| {
        ctx.brace_span.end = starts[rb] + @as(u32, @intCast(tree.tokenSlice(rb).len));
        ctx.insert_offset = starts[rb];
    } else if (last_content_tok) |lc| {
        const lc_end = starts[lc] + @as(u32, @intCast(tree.tokenSlice(lc).len));
        ctx.brace_span.end = lc_end;
        ctx.insert_offset = lc_end;
    } else {
        ctx.insert_offset = starts[sw_tokens.lbrace] + 1;
    }

    ctx.is_empty = (last_content_tok == null);
    ctx.has_trailing_comma = if (last_content_tok) |lc|
        (tree.tokenTag(lc) == .comma or tree.tokenTag(lc) == .r_brace)
    else
        true;
    ctx.in_case_pattern = cursor_in_pattern;
    return ctx;
}

pub const SwitchTokens = struct {
    switch_tok: Ast.TokenIndex,
    lparen: Ast.TokenIndex,
    rparen: Ast.TokenIndex,
    lbrace: Ast.TokenIndex,
};

pub fn findEnclosingSwitchTokensInternal(tree: *const Ast, byte_offset: u32) ?SwitchTokens {
    return findEnclosingSwitchTokens(tree, byte_offset);
}

fn findEnclosingSwitchTokens(tree: *const Ast, byte_offset: u32) ?SwitchTokens {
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
                                .switch_tok = lp - 1,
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
        .switch_tok = sw_tok,
        .lparen = lp,
        .rparen = rp,
        .lbrace = after_rp,
    };
}

/// Evaluates a `constant` or explicit-value `enum_field` declaration's compile-time value
/// using the bounded comptime evaluator (returns `.bool_val`, `.int_val`, or `.null_val`,
/// or `null` when non-constant / non-scalar).
pub fn evalDeclComptimeValue(self: *Workspace, doc_id: DocId, decl_idx: DeclIndex) !?BindingValue {
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];
    if (decl.kind != .constant and decl.kind != .enum_field) return null;
    const init_node = decl.init_node.unwrap() orelse return null;

    var budget: u32 = 64;
    const cv = try comptime_eval_mod.evalComptimeValue(self, doc_id, decl.scope, .none, init_node, 0, &budget);
    return switch (cv) {
        .bool_val => |b| .{ .bool_val = b },
        .int_val => |i| .{ .int_val = i },
        .null_val => .null_val,
        .type_val, .struct_lit, .unknown => null,
    };
}

/// Returns direct member declarations owned by container `scope` (for hover summaries & completion).
pub fn containerSummaryDecls(self: *Workspace, doc_id: DocId, scope: ScopeIndex) ![]const Decl {
    const idx = try self.ensureIndex(doc_id);
    const sc = idx.scopes[@backingInt(scope)];
    return idx.decls[sc.decls_start..][0..sc.decls_len];
}

// -----------------------------------------------------------------------------
// Wave 4 APIs: Error-Set Resolution (`#2499`/`#2624`/`#3292`) & Type Layout (`#1677`)
// -----------------------------------------------------------------------------

/// Resolves the error set of the enclosing function's return type at `byte_offset`
/// (supports explicit `MyErr!T`, merged `A || B`, `error{ ... }!T`, and inferred `!T` body scan).
pub fn resolveErrorSetForReturn(self: *Workspace, doc_id: DocId, byte_offset: u32) !?ErrorSetResult {
    return try error_sets_mod.resolveErrorSetForReturn(self, doc_id, byte_offset);
}

/// Computes host-target ABI size, alignment, and padding for `ty` (depth-capped, cycle-safe).
/// `extern struct` and `packed struct` produce exact sizes; `auto` structs produce alignment-sorted
/// estimates with `is_exact = false`. Pure 0-field namespace structs return `null`.
pub fn computeTypeLayout(self: *Workspace, doc_id: DocId, ty: ResolvedType) !?TypeLayout {
    return try layout_mod.computeTypeLayout(self, doc_id, ty);
}

/// Returns true if `decl` is a method whose first parameter is a receiver (`self`, `Self`, or `@This()`).
pub fn isMethodDecl(tree: *const Ast, decl: Decl) bool {
    if (decl.kind != .function) return false;
    const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
        tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, proto_node) orelse return false;
    var it = proto.iterate(tree);
    const first = it.next() orelse return false;
    if (first.name_token) |nt| {
        if (std.mem.eql(u8, tree.tokenSlice(nt), "self")) return true;
    }
    if (first.type_expr) |te| {
        const raw = std.mem.trim(u8, tree.getNodeSource(te), " \t\r\n");
        if (std.mem.eql(u8, raw, "Self") or
            std.mem.eql(u8, raw, "*Self") or
            std.mem.eql(u8, raw, "*const Self") or
            std.mem.eql(u8, raw, "@This()") or
            std.mem.eql(u8, raw, "*@This()") or
            std.mem.eql(u8, raw, "*const @This()"))
        {
            return true;
        }
    }
    return false;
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

fn findMatchingLBrace(tree: *const Ast, rbrace_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var depth: i32 = 1;
    var scan = rbrace_tok;
    while (scan > 0 and depth > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_brace => depth += 1,
            .l_brace => depth -= 1,
            else => {},
        }
    }
    return if (depth == 0) scan else null;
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

/// Resolves the expected enum or tagged-union container for a contextual `.tag` literal
/// at `byte_offset` (works on complete code for hover/definition and incomplete `.` while typing).
///
/// Supported contexts:
/// - `var x: MyEnum = .foo` / `const x: ?MyEnum = .foo` / `x = .foo`
/// - `switch (x) { .foo => ... }` / `switch (x) { .a, .b => ... }`
/// - `x == .foo` / `x != .foo` / `.foo == x`
/// - Struct field initializer `MyStruct{ .f = .tag }` and nested `.{ .f = .tag }`
/// - `return .foo`, `fnCall(.foo)`, and `if (c) .a else .b`
pub fn resolveExpectedEnumContainer(self: *Workspace, doc_id: DocId, byte_offset: u32) !?ContainerTarget {
    const target = (try self.resolveExpectedEnumTargetDepth(doc_id, byte_offset, 0)) orelse return null;
    return .{ .doc_id = target.doc_id, .scope = target.scope, .env_id = target.env_id };
}

pub fn resolveExpectedEnumTarget(self: *Workspace, doc_id: DocId, byte_offset: u32) !?ExpectedEnumTarget {
    return try self.resolveExpectedEnumTargetDepth(doc_id, byte_offset, 0);
}

fn resolveExpectedEnumTargetDepth(self: *Workspace, doc_id: DocId, byte_offset: u32, depth: u8) !?ExpectedEnumTarget {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    const dot_tok = locateLeadingDotToken(tree, byte_offset) orelse return null;
    const scope = findScopeAt(index, tree.tokenStart(dot_tok));

    const expected_ty = (try self.resolveExpectedTypeAtDot(doc_id, scope, dot_tok, depth + 1)) orelse return null;
    const unwrapped = expected_ty.unwrapPayload();
    return switch (unwrapped) {
        .field_enum_of => |c| .{
            .doc_id = c.doc_id,
            .scope = c.scope,
            .env_id = c.env_id,
            .kind = .field_enum,
        },
        .decl_enum_of => |c| .{
            .doc_id = c.doc_id,
            .scope = c.scope,
            .env_id = c.env_id,
            .kind = .decl_enum,
        },
        else => blk: {
            const ct = unwrapped.containerTarget() orelse break :blk null;
            const tidx = try self.ensureIndex(ct.doc_id);
            const kind = tidx.scopes[@backingInt(ct.scope)].kind;
            if (kind == .container_enum or kind == .container_union) {
                break :blk .{
                    .doc_id = ct.doc_id,
                    .scope = ct.scope,
                    .env_id = ct.env_id,
                    .kind = .enum_or_union,
                };
            }
            if (kind == .container_struct or kind == .container_opaque or kind == .file_root) {
                break :blk .{
                    .doc_id = ct.doc_id,
                    .scope = ct.scope,
                    .env_id = ct.env_id,
                    .kind = .container_decl,
                };
            }
            break :blk null;
        },
    };
}

fn locateLeadingDotToken(tree: *const Ast, byte_offset: u32) ?Ast.TokenIndex {
    if (tree.tokens.len == 0) return null;
    const tok = findTokenAtOffset(tree, byte_offset) orelse blk: {
        if (byte_offset > 0) {
            break :blk findTokenAtOffset(tree, byte_offset - 1) orelse return null;
        }
        return null;
    };

    const dot_tok: Ast.TokenIndex = switch (tree.tokenTag(tok)) {
        .period => tok,
        .identifier => if (tok > 0 and tree.tokenTag(tok - 1) == .period) tok - 1 else return null,
        else => if (tok > 0 and tree.tokenTag(tok - 1) == .period and tree.tokenStart(tok) == byte_offset)
            tok - 1
        else
            return null,
    };

    if (dot_tok == 0) return null;
    const prev_tag = tree.tokenTag(dot_tok - 1);
    switch (prev_tag) {
        .identifier, .r_bracket, .r_brace, .question_mark, .asterisk, .period_asterisk => return null,
        .r_paren => {
            // Only allow `)` before `.tag` if it closes `if (...)` / `while (...)` rather than a call `f().x`.
            const lp = findMatchingLParen(tree, dot_tok - 1) orelse return null;
            if (lp == 0) return null;
            const before_lp = tree.tokenTag(lp - 1);
            if (before_lp != .keyword_if and before_lp != .keyword_while) return null;
        },
        else => {},
    }
    return dot_tok;
}

pub fn findMatchingLParenInternal(tree: *const Ast, rparen_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    return findMatchingLParen(tree, rparen_tok);
}

fn findMatchingLParen(tree: *const Ast, rparen_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var depth: i32 = 1;
    var scan = rparen_tok;
    while (scan > 0 and depth > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_paren => depth += 1,
            .l_paren => depth -= 1,
            else => {},
        }
    }
    return if (depth == 0) scan else null;
}

fn findMatchingLBracket(tree: *const Ast, rbracket_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var depth: i32 = 1;
    var scan = rbracket_tok;
    while (scan > 0 and depth > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_bracket => depth += 1,
            .l_bracket => depth -= 1,
            else => {},
        }
    }
    return if (depth == 0) scan else null;
}

fn resolveExpectedTypeAtDot(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    dot_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth or dot_tok == 0) return null;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    // Handle `.tag == expr` / `.tag != expr` when enum literal sits on LHS of comparison.
    if (tree.tokenTag(dot_tok) == .period) {
        const after_dot: Ast.TokenIndex = if (dot_tok + 1 < tree.tokens.len and tree.tokenTag(dot_tok + 1) == .identifier)
            dot_tok + 2
        else
            dot_tok + 1;
        if (after_dot < tree.tokens.len and
            (tree.tokenTag(after_dot) == .equal_equal or tree.tokenTag(after_dot) == .bang_equal))
        {
            if (after_dot + 1 < tree.tokens.len) {
                const rhs_ty = try self.resolveExprTokensForward(doc_id, scope, after_dot + 1, depth + 1);
                if (rhs_ty != .unknown) return rhs_ty;
            }
        }
    }

    const prev = dot_tok - 1;
    const prev_tag = tree.tokenTag(prev);

    switch (prev_tag) {
        .equal => {
            // Subcase 1: Struct field initializer `.field = .tag` or `.field = .{ ... }`.
            // Require `{` or `,` before `.` so qualified types (`const x: std.Options = .{}`)
            // and member assignments (`a.b = .tag`) fall through to Subcase 2/3.
            if (prev >= 3 and
                tree.tokenTag(prev - 1) == .identifier and
                tree.tokenTag(prev - 2) == .period and
                (tree.tokenTag(prev - 3) == .l_brace or tree.tokenTag(prev - 3) == .comma))
            {
                const field_name = tree.tokenSlice(prev - 1);
                if (try self.resolveEnclosingStructInitContainer(doc_id, scope, prev - 2, depth + 1)) |st| {
                    const st_idx = try self.ensureIndex(st.doc_id);
                    if (lookupMember(st_idx, st.scope, field_name)) |field_decl| {
                        const fty = try self.resolveDeclTypeWithEnv(st.doc_id, field_decl, st.env_id, depth + 2);
                        if (fty != .unknown) return fty;
                    }
                }
                return null;
            }

            // Subcase 2: `const x: Type = .tag` / `var x: Type = .tag`
            if (findTypeAnnotationColonBeforeEqual(tree, prev)) |colon_tok| {
                const ty = try self.resolveTypeTokens(doc_id, scope, colon_tok + 1, prev, depth + 1);
                if (ty != .unknown) return ty;
                return null;
            }

            // Subcase 3: Plain assignment `x = .tag` / `a.b = .tag`
            // Never fall through on unannotated `const x = ...` / `var x = ...` (would cycle back to RHS).
            if (isVarDeclEqual(tree, prev)) return null;
            const lhs_res = try self.resolveExprTypeBeforeToken(doc_id, scope, prev, depth + 1);
            if (lhs_res.ty != .unknown) return lhs_res.ty;
            return null;
        },

        .equal_equal, .bang_equal => {
            const lhs_res = try self.resolveExprTypeBeforeToken(doc_id, scope, prev, depth + 1);
            if (lhs_res.ty != .unknown) return lhs_res.ty;
            return null;
        },

        .keyword_return => {
            return try self.resolveEnclosingFnReturnType(doc_id, scope, depth + 1);
        },

        .keyword_else => {
            // `const x: E = if (cond) .a else .b` — find matching `if` and recurse on token before it.
            if (findEnclosingIfToken(tree, prev)) |if_tok| {
                return try self.resolveExpectedTypeAtDot(doc_id, scope, if_tok, depth + 1);
            }
            return null;
        },

        .r_paren => {
            // `const x: E = if (cond) .a` — jump before `if` and recurse.
            const lp = findMatchingLParen(tree, prev) orelse return null;
            if (lp > 0 and tree.tokenTag(lp - 1) == .keyword_if) {
                return try self.resolveExpectedTypeAtDot(doc_id, scope, lp - 1, depth + 1);
            }
            return null;
        },

        .equal_angle_bracket_right => {
            // `const c: Color = switch (n) { 0 => .red, else => .blue };`
            if (findEnclosingSwitchToken(tree, prev)) |sw_tok| {
                return try self.resolveExpectedTypeAtDot(doc_id, scope, sw_tok, depth + 1);
            }
            return null;
        },

        .keyword_try => {
            // `const x: T = try .init(...)` -> inherit expected type from before `try`.
            return try self.resolveExpectedTypeAtDot(doc_id, scope, prev, depth + 1);
        },

        .ampersand => {
            // `&.{ ... }` -> inherit expected pointer/slice type from before `&`.
            // Keep `is_slice` intact so `[]const T` feeds `elemType()` for inner elements
            // without matching `containerTarget()`, while `*const T` still unwraps via `containerTarget()`.
            return try self.resolveExpectedTypeAtDot(doc_id, scope, prev, depth + 1);
        },

        .l_brace, .comma, .l_paren, .ellipsis3 => {
            // Find the nearest unmatched `{` (switch) or `(` (call or grouped expr).
            return try self.resolveExpectedTypeFromEnclosure(doc_id, index, scope, dot_tok, depth + 1);
        },

        else => return null,
    }
}

fn isVarDeclEqual(tree: *const Ast, eq_tok: Ast.TokenIndex) bool {
    var scan = eq_tok;
    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .keyword_const, .keyword_var => return true,
            .semicolon, .l_brace, .r_brace, .l_paren, .r_paren, .comma => return false,
            else => {},
        }
    }
    return false;
}

fn findTypeAnnotationColonBeforeEqual(tree: *const Ast, eq_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var scan = eq_tok;
    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_paren => paren_depth += 1,
            .l_paren => {
                if (paren_depth == 0) return null;
                paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => {
                if (bracket_depth == 0) return null;
                bracket_depth -= 1;
            },
            .colon => if (paren_depth == 0 and bracket_depth == 0) return scan,
            .keyword_const => {
                // Pointer/slice qualifier (`*const T`, `[]const T`, `*align(4) const T`, `*volatile const T`)
                // is part of the type annotation, not the declaration keyword.
                if (scan > 0) {
                    switch (tree.tokenTag(scan - 1)) {
                        .asterisk, .r_bracket, .r_paren, .keyword_volatile, .keyword_allowzero => continue,
                        else => {},
                    }
                }
                return null;
            },
            .semicolon, .l_brace, .r_brace, .keyword_var => return null,
            else => {},
        }
    }
    return null;
}

pub fn findEnclosingIfTokenInternal(tree: *const Ast, else_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    return findEnclosingIfToken(tree, else_tok);
}

fn findEnclosingIfToken(tree: *const Ast, else_tok: Ast.TokenIndex) ?Ast.TokenIndex {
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

fn findEnclosingSwitchToken(tree: *const Ast, arrow_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var brace_depth: i32 = 0;
    var scan = arrow_tok;
    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0) {
                    if (scan > 0 and tree.tokenTag(scan - 1) == .r_paren) {
                        if (findMatchingLParen(tree, scan - 1)) |lp| {
                            if (lp > 0 and tree.tokenTag(lp - 1) == .keyword_switch) {
                                return lp - 1;
                            }
                        }
                    }
                    return null;
                }
                brace_depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

fn resolveEnclosingFnReturnType(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    depth: u8,
) Allocator.Error!?ResolvedType {
    const index = try self.ensureIndex(doc_id);
    var cur: ?ScopeIndex = scope;
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.kind == .function) {
            if (findDeclOwningScope(index, sidx)) |fn_decl_idx| {
                const ty = try self.resolveFnCallReturnType(doc_id, fn_decl_idx, depth + 1);
                if (ty != .unknown) return ty;
            }
            return null;
        }
        cur = sc.parent.unwrap();
    }
    return null;
}

fn resolveEnclosingStructInitContainer(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    field_dot_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ContainerTarget {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);
    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var scan = field_dot_tok;
    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0 and paren_depth == 0) {
                    if (scan == 0) return null;
                    if (tree.tokenTag(scan - 1) == .period) {
                        // Anonymous struct literal `.{ ... }`
                        const ty = (try self.resolveExpectedTypeAtDot(doc_id, scope, scan - 1, depth + 1)) orelse return null;
                        return ty.unwrapPayload().containerTarget();
                    }
                    // Explicitly typed struct literal `MyStruct{ ... }` or `mod.MyStruct{ ... }`
                    const res = try self.resolveExprTypeBeforeToken(doc_id, scope, scan, depth + 1);
                    return res.ty.unwrapPayload().containerTarget();
                }
                if (brace_depth > 0) brace_depth -= 1;
            },
            .r_paren => paren_depth += 1,
            .l_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .semicolon => if (brace_depth == 0) return null,
            else => {},
        }
    }
    return null;
}

fn resolveExpectedTypeFromEnclosure(
    self: *Workspace,
    doc_id: DocId,
    index: *const DocumentIndex,
    scope: ScopeIndex,
    dot_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);

    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var comma_count: u32 = 0;
    var scan = dot_tok;
    while (scan > 0) {
        scan -= 1;
        const tag = tree.tokenTag(scan);
        switch (tag) {
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
                    // Check for `switch (cond) { ... }`
                    if (scan > 0 and tree.tokenTag(scan - 1) == .r_paren) {
                        if (findMatchingLParen(tree, scan - 1)) |lp| {
                            if (lp > 0 and tree.tokenTag(lp - 1) == .keyword_switch) {
                                const cond_scope = findScopeAt(index, tree.tokenStart(lp));
                                const cond_res = try self.resolveExprTypeBeforeToken(doc_id, cond_scope, scan - 1, depth + 1);
                                if (cond_res.ty != .unknown) return cond_res.ty;
                            }
                        }
                    }
                    // Anonymous array/slice literal `.{ elem, ... }` or `&.{ elem, ... }`
                    if (scan > 0 and tree.tokenTag(scan - 1) == .period) {
                        if (try self.resolveExpectedTypeAtDot(doc_id, scope, scan - 1, depth + 1)) |outer_ty| {
                            const elem = outer_ty.unwrapPayload().elemType();
                            if (elem != .unknown) return elem;
                        }
                    } else if (scan > 0 and !isNonStructInitBrace(tree, scan)) {
                        // Explicitly typed array literal `[_]T{ elem, ... }` or `[N]T{ elem, ... }`
                        if (findArrayTypeStartBeforeBrace(tree, scan)) |arr_start| {
                            const arr_ty = try self.resolveTypeTokens(doc_id, scope, arr_start, scan, depth + 1);
                            const elem = arr_ty.unwrapPayload().elemType();
                            if (elem != .unknown) return elem;
                        }
                    }
                    return null;
                }
                if (brace_depth > 0) brace_depth -= 1;
            },
            .r_paren => paren_depth += 1,
            .l_paren => {
                if (paren_depth == 0 and brace_depth == 0 and bracket_depth == 0) {
                    // Could be a function call `foo(a, .tag)` / `std.mem.zeroInit(T, .{ .| })` or grouped `(.tag)`.
                    if (scan > 0) {
                        const before_lp = tree.tokenTag(scan - 1);
                        if (before_lp == .identifier or before_lp == .r_paren or before_lp == .r_bracket) {
                            const call_scope = findScopeAt(index, tree.tokenStart(scan));
                            const callee = try self.resolveCalleeBeforeLParen(doc_id, call_scope, scan, depth + 1);
                            if (callee) |c| {
                                // Bind generic/comptime args up to `dot_tok` (or closing `)`) so
                                // `std.mem.zeroInit(MyStruct, .{ .| })` & `fn f(comptime T: type, v: T)` resolve `T`.
                                const after_rp = skipBalancedParensForward(tree, scan, @intCast(tree.tokens.len));
                                const arg_end_tok: Ast.TokenIndex = if (after_rp > scan + 1 and tree.tokenTag(after_rp - 1) == .r_paren)
                                    after_rp - 1
                                else
                                    dot_tok;
                                const call_env = try self.bindGenericCallFromTokens(
                                    doc_id,
                                    call_scope,
                                    .none,
                                    c.sym,
                                    scan,
                                    arg_end_tok,
                                    c.is_method_call,
                                    depth + 1,
                                );
                                var bound_sym = c.sym;
                                bound_sym.env_id = call_env;
                                const param_idx = comma_count + @as(u32, if (c.is_method_call) 1 else 0);
                                if (try self.resolveFnParamType(bound_sym, param_idx, depth + 1)) |pty| {
                                    return pty;
                                }
                                // Fallback strictly scoped to `std.mem.zeroInit(MyStruct, .{ .| })`
                                // (never fire on `Db.compiled(UserRecord, .{ .| })` or `db.Schema(UserRecord, .{ .| })`!).
                                if (call_env != .none and try self.isFnParamAnytype(bound_sym, param_idx)) {
                                    const cidx = try self.ensureIndex(bound_sym.doc_id);
                                    if (std.mem.eql(u8, cidx.decls[@backingInt(bound_sym.decl_index)].name, "zeroInit")) {
                                        if (self.firstBoundContainerInEnv(call_env)) |bound_ty| {
                                            return bound_ty;
                                        }
                                    }
                                }
                            }
                            return null;
                        }
                    }
                    // Grouped expression `(.tag)` -> check context before `(`.
                    return try self.resolveExpectedTypeAtDot(doc_id, scope, scan, depth + 1);
                }
                if (paren_depth > 0) paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            .comma => if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
                comma_count += 1;
            },
            .semicolon => if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) return null,
            else => {},
        }
    }
    return null;
}

fn findArrayTypeStartBeforeBrace(tree: *const Ast, lbrace_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var cur = lbrace_tok;
    while (cur > 0) {
        switch (tree.tokenTag(cur - 1)) {
            .identifier => {
                cur -= 1;
                if (cur > 0 and tree.tokenTag(cur - 1) == .period) {
                    cur -= 1;
                    continue;
                }
                break;
            },
            .r_paren => {
                cur = findMatchingLParen(tree, cur - 1) orelse return null;
            },
            else => break,
        }
    }
    if (cur < lbrace_tok and cur > 0 and tree.tokenTag(cur - 1) == .r_bracket) {
        return findMatchingLBracket(tree, cur - 1);
    }
    return null;
}

fn resolveFnParamType(self: *Workspace, sym: SymbolRef, param_index: u32, depth: u8) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    if (decl.kind != .function) return null;

    const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
        tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;

    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, proto_node) orelse return null;
    var it = proto.iterate(tree);
    var i: u32 = 0;
    while (it.next()) |param| : (i += 1) {
        if (i == param_index) {
            const type_expr = param.type_expr orelse return null;
            const eval_scope = decl.body_scope.unwrap() orelse decl.scope;
            const ty = try self.resolveExprTypeWithEnv(sym.doc_id, eval_scope, type_expr, sym.env_id, depth + 1);
            return if (ty != .unknown) ty else null;
        }
    }
    return null;
}

/// Resolves a token range representing a Zig type expression (e.g. `?MyEnum`, `!mod.Color`, `Box(Point)`, `[]const u8`).
/// Works even when the surrounding statement has syntax errors while the user is typing.
fn resolveTypeTokens(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    return try self.resolveTypeTokensWithEnv(doc_id, scope, .none, start_tok, end_tok, depth);
}

fn resolveTypeTokensWithEnv(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth or start_tok >= end_tok) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    var cur = start_tok;
    var is_opt = false;
    var is_eu = false;
    var is_ptr = false;
    var is_slice = false;
    var is_const_ptr = false;

    while (cur < end_tok and tree.tokenTag(cur) == .question_mark) {
        is_opt = true;
        cur += 1;
    }

    // Skip `ErrorSet!` or `!` at paren depth 0 within the type expression itself.
    {
        var pdepth: i32 = 0;
        var scan = cur;
        while (scan < end_tok) : (scan += 1) {
            switch (tree.tokenTag(scan)) {
                .l_paren => pdepth += 1,
                .r_paren => {
                    if (pdepth == 0) break;
                    pdepth -= 1;
                },
                .bang => if (pdepth == 0) {
                    is_eu = true;
                    cur = scan + 1;
                    break;
                },
                .identifier, .period, .question_mark, .builtin => {},
                else => if (pdepth == 0) break,
            }
        }
    }

    while (cur < end_tok and tree.tokenTag(cur) == .question_mark) {
        is_opt = true;
        cur += 1;
    }

    // Handle leading pointer / slice / array prefixes (`*const T`, `[]const T`, `[N]T`).
    if (cur < end_tok and tree.tokenTag(cur) == .asterisk) {
        is_ptr = true;
        cur += 1;
        while (cur < end_tok and (tree.tokenTag(cur) == .keyword_const or tree.tokenTag(cur) == .keyword_volatile or tree.tokenTag(cur) == .keyword_allowzero)) {
            if (tree.tokenTag(cur) == .keyword_const) is_const_ptr = true;
            cur += 1;
        }
    } else if (cur < end_tok and tree.tokenTag(cur) == .l_bracket) {
        is_slice = true;
        var bdepth: i32 = 0;
        while (cur < end_tok) : (cur += 1) {
            if (tree.tokenTag(cur) == .l_bracket) bdepth += 1 else if (tree.tokenTag(cur) == .r_bracket) {
                bdepth -= 1;
                if (bdepth == 0) {
                    cur += 1;
                    break;
                }
            }
        }
        while (cur < end_tok and (tree.tokenTag(cur) == .keyword_const or tree.tokenTag(cur) == .keyword_volatile or tree.tokenTag(cur) == .keyword_allowzero)) {
            if (tree.tokenTag(cur) == .keyword_const) is_const_ptr = true;
            cur += 1;
        }
    }

    if (cur >= end_tok) return .unknown;

    var ty: ResolvedType = .unknown;
    const first_tag = tree.tokenTag(cur);
    if (first_tag == .identifier) {
        const name = tree.tokenSlice(cur);
        if (env_id != .none) {
            if (self.lookupTypeEnv(env_id, name)) |bval| {
                if (bval == .type_val) ty = bval.type_val;
            }
        }
        if (ty == .unknown) {
            if (std.zig.primitives.isPrimitive(name)) {
                ty = .{ .primitive = name };
            } else if (lookupInScopeChain(index, scope, name)) |didx| {
                ty = try self.resolveDeclTypeWithEnv(doc_id, didx, env_id, depth + 1);
            }
        }
        cur += 1;
    } else if (first_tag == .builtin) {
        const bname = tree.tokenSlice(cur);
        if (cur + 2 < end_tok and tree.tokenTag(cur + 1) == .l_paren) {
            if (std.mem.eql(u8, bname, "@This")) {
                const cscope = enclosingContainerScope(index, scope);
                const cname: ?[]const u8 = if (cscope == .root)
                    cleanContainerDisplayName(self.getDoc(doc_id).path)
                else
                    self.containerName(doc_id, cscope);
                ty = .{ .container = .{
                    .doc_id = doc_id,
                    .scope = cscope,
                    .name = cname,
                    .env_id = if (isInsideFunctionScope(index, cscope)) env_id else .none,
                } };
                cur = skipBalancedParensForward(tree, cur + 1, end_tok);
            } else if (std.mem.eql(u8, bname, "@import") and tree.tokenTag(cur + 2) == .string_literal) {
                const raw = tree.tokenSlice(cur + 2);
                if (raw.len >= 2) {
                    if (try self.resolveImport(doc_id, raw[1 .. raw.len - 1])) |imp_doc| {
                        _ = try self.ensureIndex(imp_doc);
                        ty = .{ .container = .{
                            .doc_id = imp_doc,
                            .scope = .root,
                            .name = cleanContainerDisplayName(raw[1 .. raw.len - 1]),
                        } };
                    }
                }
                cur = skipBalancedParensForward(tree, cur + 1, end_tok);
            }
        }
    }

    while (cur < end_tok) {
        const tag = tree.tokenTag(cur);
        if (tag == .l_paren) {
            const lp = cur;
            const after_rp = skipBalancedParensForward(tree, cur, end_tok);
            const rp = if (after_rp > lp) after_rp - 1 else lp;
            cur = after_rp;
            if (ty == .function) {
                const sym = ty.function;
                var resolved_special = false;
                if (try comptime_eval_mod.isStdMetaSpecialHelper(self, sym)) {
                    if (findNthCallArgTokenRange(tree, lp, rp, 0)) |arg0| {
                        if (findNthCallArgTokenRange(tree, lp, rp, 1) == null) {
                            const special = try comptime_eval_mod.resolveStdMetaCallTokens(self, doc_id, scope, env_id, sym, arg0, depth + 1);
                            if (special != .unknown) {
                                ty = special;
                                resolved_special = true;
                            }
                        }
                    }
                }
                if (!resolved_special) {
                    const call_env = try self.bindGenericCallFromTokens(doc_id, scope, env_id, sym, lp, rp, false, depth + 1);
                    ty = try self.resolveFnCallReturnTypeWithEnv(sym.doc_id, sym.decl_index, call_env, depth + 1);
                    if (ty == .unknown or (ty == .primitive and std.mem.eql(u8, ty.primitive, "type"))) {
                        if (findNthCallArgTokenRange(tree, lp, rp, 0)) |arg0| {
                            if (findNthCallArgTokenRange(tree, lp, rp, 1) == null) {
                                const meta_ty = try comptime_eval_mod.resolveStdMetaCallTokens(self, doc_id, scope, env_id, sym, arg0, depth + 1);
                                if (meta_ty != .unknown) ty = meta_ty;
                            }
                        }
                    }
                }
            }
        } else if (tag == .period and cur + 1 < end_tok and tree.tokenTag(cur + 1) == .identifier) {
            const target = ty.containerTarget() orelse return .unknown;
            const tidx = try self.ensureIndex(target.doc_id);
            const member_name = tree.tokenSlice(cur + 1);
            const mdecl = lookupMember(tidx, target.scope, member_name) orelse return .unknown;
            ty = try self.resolveDeclTypeWithEnv(target.doc_id, mdecl, target.env_id, depth + 1);
            cur += 2;
        } else {
            break;
        }
    }

    if (is_slice or is_ptr) {
        switch (ty) {
            .container => |c| {
                ty = .{ .pointer_to_container = .{
                    .doc_id = c.doc_id,
                    .scope = c.scope,
                    .name = c.name,
                    .is_slice = is_slice,
                    .is_const = is_const_ptr,
                    .env_id = c.env_id,
                } };
            },
            .primitive => {
                // Preserve exact source slice when available (e.g. `[]const u8`).
                const start_byte = tree.tokenStart(start_tok);
                const last_tok = end_tok - 1;
                const end_byte = tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len));
                if (end_byte > start_byte and end_byte <= tree.source.len and end_byte - start_byte <= 64) {
                    const raw = std.mem.trim(u8, tree.source[start_byte..end_byte], " \t\r\n");
                    if (std.mem.indexOfScalar(u8, raw, '\n') == null) {
                        ty = .{ .primitive = raw };
                    }
                }
            },
            else => {},
        }
    }

    if (is_opt) {
        if (ty == .container) {
            const c = ty.container;
            ty = .{ .optional_of_container = .{ .doc_id = c.doc_id, .scope = c.scope, .name = c.name, .env_id = c.env_id } };
        }
    } else if (is_eu) {
        if (ty == .container) {
            const c = ty.container;
            ty = .{ .error_union_of_container = .{ .doc_id = c.doc_id, .scope = c.scope, .name = c.name, .env_id = c.env_id } };
        }
    }
    return ty;
}

/// Forward-resolves a simple identifier / dot-chain expression starting at `start_tok`
/// (used for `.tag == x` / `.tag == a.b`).
fn resolveExprTokensForward(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    start_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    if (start_tok >= tree.tokens.len) return .unknown;
    const end_tok: Ast.TokenIndex = @intCast(@min(tree.tokens.len, @as(usize, start_tok) + 16));
    return try self.resolveTypeTokens(doc_id, scope, start_tok, end_tok, depth + 1);
}

pub fn skipBalancedParensForwardInternal(tree: *const Ast, lparen_tok: Ast.TokenIndex, limit: Ast.TokenIndex) Ast.TokenIndex {
    return skipBalancedParensForward(tree, lparen_tok, limit);
}

fn skipBalancedParensForward(tree: *const Ast, lparen_tok: Ast.TokenIndex, limit: Ast.TokenIndex) Ast.TokenIndex {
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

const PostfixOp = union(enum) {
    call: struct {
        lparen: Ast.TokenIndex,
        rparen: Ast.TokenIndex,
    },
    index,
    deref,
    unwrap,
};

const ChainSegment = struct {
    name: []const u8,
    /// Postfix ops collected right-to-left (applied in reverse order).
    ops: [4]PostfixOp = undefined,
    ops_len: u8 = 0,
};

const ExprBeforeResult = struct {
    ty: ResolvedType = .unknown,
    /// True when the resolved expression denotes a type/module namespace (e.g. `Point`, `std.mem`, `@This()`, `Box(i32)`).
    is_namespace_or_type: bool = false,
};

/// Resolves the container type immediately preceding a `.` token at `dot_tok`
/// (works on incomplete code while typing `foo.bar.`, `xs[0].`, `ptr.*.`, `opt.?.`, `Box(Point).unwrap().`).
pub fn resolveDotChainBeforeToken(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    dot_tok: Ast.TokenIndex,
) !?ContainerTarget {
    const res = try self.resolveExprTypeBeforeToken(doc_id, scope, dot_tok, 0);
    return res.ty.containerTarget();
}

/// Resolves the type of a postfix/member chain ending immediately before `end_tok`.
fn resolveExprTypeBeforeToken(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ExprBeforeResult {
    return try self.resolveExprTypeBeforeTokenWithEnv(doc_id, scope, .none, end_tok, depth);
}

fn resolveExprTypeBeforeTokenWithEnv(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ExprBeforeResult {
    if (depth >= max_resolve_depth or end_tok == 0) return .{};
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    var segments: [16]ChainSegment = undefined;
    var seg_len: usize = 0;
    var pending_ops: [4]PostfixOp = undefined;
    var pending_len: u8 = 0;
    var cur_tok: Ast.TokenIndex = end_tok;

    // Optional builtin root found at the start of the chain (`@This()`, `@import(...)`, `@as(T, e)`, `@FieldType(...)`).
    var builtin_base: ?ExprBeforeResult = null;

    while (cur_tok > 0 and seg_len < segments.len) {
        const prev = cur_tok - 1;
        const ptag = tree.tokenTag(prev);
        if (ptag == .identifier) {
            var seg: ChainSegment = .{ .name = tree.tokenSlice(prev) };
            seg.ops_len = pending_len;
            @memcpy(seg.ops[0..pending_len], pending_ops[0..pending_len]);
            pending_len = 0;
            segments[seg_len] = seg;
            seg_len += 1;

            if (prev >= 2 and tree.tokenTag(prev - 1) == .period) {
                cur_tok = prev - 1;
                continue;
            }
            break;
        } else if (ptag == .r_paren) {
            const lp = findMatchingLParen(tree, prev) orelse break;
            if (lp > 0 and tree.tokenTag(lp - 1) == .builtin) {
                const bname = tree.tokenSlice(lp - 1);
                if (std.mem.eql(u8, bname, "@This")) {
                    const cscope = enclosingContainerScope(index, scope);
                    builtin_base = .{
                        .ty = .{ .container = .{
                            .doc_id = doc_id,
                            .scope = cscope,
                            .env_id = if (isInsideFunctionScope(index, cscope)) env_id else .none,
                        } },
                        .is_namespace_or_type = true,
                    };
                    break;
                }
                if (std.mem.eql(u8, bname, "@import") and lp + 1 < prev and tree.tokenTag(lp + 1) == .string_literal) {
                    const raw = tree.tokenSlice(lp + 1);
                    if (raw.len >= 2) {
                        if (try self.resolveImport(doc_id, raw[1 .. raw.len - 1])) |imp_doc| {
                            _ = try self.ensureIndex(imp_doc);
                            builtin_base = .{
                                .ty = .{ .container = .{
                                    .doc_id = imp_doc,
                                    .scope = .root,
                                    .name = raw[1 .. raw.len - 1],
                                } },
                                .is_namespace_or_type = true,
                            };
                        }
                    }
                    break;
                }
                if (std.mem.eql(u8, bname, "@as")) {
                    if (findNthCallArgTokenRange(tree, lp, prev, 0)) |arg0| {
                        const cast_ty = try self.resolveTypeTokensWithEnv(doc_id, scope, env_id, arg0.start, arg0.end, depth + 1);
                        builtin_base = .{ .ty = cast_ty, .is_namespace_or_type = false };
                    }
                    break;
                }
                if (std.mem.eql(u8, bname, "@FieldType")) {
                    if (findNthCallArgTokenRange(tree, lp, prev, 0)) |arg0| {
                        if (findNthCallArgTokenRange(tree, lp, prev, 1)) |arg1| {
                            if (tree.tokenTag(arg1.start) == .string_literal) {
                                const raw = tree.tokenSlice(arg1.start);
                                if (raw.len >= 2) {
                                    const owner_ty = try self.resolveTypeTokensWithEnv(doc_id, scope, env_id, arg0.start, arg0.end, depth + 1);
                                    if (owner_ty.containerTarget()) |ct| {
                                        const tidx = try self.ensureIndex(ct.doc_id);
                                        if (lookupMember(tidx, ct.scope, raw[1 .. raw.len - 1])) |mdecl| {
                                            const fty = try self.resolveDeclTypeWithEnv(ct.doc_id, mdecl, ct.env_id, depth + 1);
                                            builtin_base = .{ .ty = fty, .is_namespace_or_type = true };
                                        }
                                    }
                                }
                            }
                        }
                    }
                    break;
                }
                if (std.mem.eql(u8, bname, "@TypeOf")) {
                    const inner = try self.resolveExprTypeBeforeTokenWithEnv(doc_id, scope, env_id, prev, depth + 1);
                    builtin_base = .{ .ty = inner.ty, .is_namespace_or_type = true };
                    break;
                }
                if (std.mem.eql(u8, bname, "@constCast") or
                    std.mem.eql(u8, bname, "@alignCast") or
                    std.mem.eql(u8, bname, "@volatileCast") or
                    std.mem.eql(u8, bname, "@ptrCast"))
                {
                    var inner = try self.resolveExprTypeBeforeTokenWithEnv(doc_id, scope, env_id, prev, depth + 1);
                    if (std.mem.eql(u8, bname, "@constCast") and inner.ty == .pointer_to_container) {
                        inner.ty.pointer_to_container.is_const = false;
                    }
                    builtin_base = inner;
                    break;
                }
                break;
            }
            // Grouped expression `(expr)` vs call `callee(...)`.
            const is_call = lp > 0 and switch (tree.tokenTag(lp - 1)) {
                .identifier, .r_paren, .r_bracket, .question_mark, .asterisk, .period_asterisk => true,
                else => false,
            };
            if (!is_call) {
                if (seg_len == 0 and pending_len == 0) {
                    return try self.resolveExprTypeBeforeTokenWithEnv(doc_id, scope, env_id, prev, depth + 1);
                }
                break;
            }
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = .{ .call = .{ .lparen = lp, .rparen = prev } };
                pending_len += 1;
            }
            cur_tok = lp;
            continue;
        } else if (ptag == .r_bracket) {
            const lb = findMatchingLBracket(tree, prev) orelse break;
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = .index;
                pending_len += 1;
            }
            cur_tok = lb;
            continue;
        } else if (ptag == .period_asterisk) {
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = .deref;
                pending_len += 1;
            }
            cur_tok = prev;
            continue;
        } else if (ptag == .question_mark and prev > 0 and tree.tokenTag(prev - 1) == .period) {
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = .unwrap;
                pending_len += 1;
            }
            cur_tok = prev - 1;
            continue;
        } else {
            break;
        }
    }

    var cur_res: ExprBeforeResult = .{};
    var next_seg_rev: usize = seg_len;

    if (builtin_base) |base| {
        cur_res = try self.applyPostfixOps(doc_id, scope, env_id, base, false, pending_ops[0..pending_len], depth + 1);
    } else {
        if (seg_len == 0) return .{};
        next_seg_rev = seg_len - 1;
        const root_seg = segments[next_seg_rev];
        var root_ty: ResolvedType = .unknown;
        var root_is_ns = false;
        if (env_id != .none) {
            if (self.lookupTypeEnv(env_id, root_seg.name)) |bval| {
                if (bval == .type_val) {
                    root_ty = bval.type_val;
                    root_is_ns = true;
                }
            }
        }
        if (root_ty == .unknown) {
            const root_decl = lookupInScopeChain(index, scope, root_seg.name) orelse return .{};
            const d = index.decls[@backingInt(root_decl)];
            root_ty = try self.resolveDeclTypeWithEnv(doc_id, root_decl, env_id, depth + 1);
            root_is_ns = try self.isDeclTypeOrNamespace(doc_id, d, depth + 1);
        }
        cur_res = try self.applyPostfixOps(doc_id, scope, env_id, .{ .ty = root_ty, .is_namespace_or_type = root_is_ns }, false, root_seg.ops[0..root_seg.ops_len], depth + 1);
    }

    var i: usize = next_seg_rev;
    while (i > 0) {
        i -= 1;
        const seg = segments[i];
        const prev_is_value_recv = !cur_res.is_namespace_or_type and cur_res.ty != .unknown;
        const target = cur_res.ty.containerTarget() orelse return .{};
        const tidx = try self.ensureIndex(target.doc_id);
        const m_decl = lookupMember(tidx, target.scope, seg.name) orelse return .{};
        const md = tidx.decls[@backingInt(m_decl)];
        const m_ty = try self.resolveDeclTypeWithEnv(target.doc_id, m_decl, target.env_id, depth + 1);
        const m_is_ns = try self.isDeclTypeOrNamespace(target.doc_id, md, depth + 1);
        cur_res = try self.applyPostfixOps(doc_id, scope, env_id, .{ .ty = m_ty, .is_namespace_or_type = m_is_ns }, prev_is_value_recv, seg.ops[0..seg.ops_len], depth + 1);
    }

    return cur_res;
}

fn applyPostfixOps(
    self: *Workspace,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    start: ExprBeforeResult,
    first_call_is_method: bool,
    reversed_ops: []const PostfixOp,
    depth: u8,
) Allocator.Error!ExprBeforeResult {
    var res = start;
    var is_first_call = true;
    var i: usize = reversed_ops.len;
    while (i > 0) {
        i -= 1;
        switch (reversed_ops[i]) {
            .call => |call_span| {
                const is_method_call = is_first_call and first_call_is_method;
                is_first_call = false;
                if (res.ty == .function) {
                    const sym = res.ty.function;
                    const is_type_ctor = try self.isGenericTypeConstructor(sym);
                    const caller_tree = try self.ensureAst(caller_doc);
                    // `std.MultiArrayList(T).items(.field)` & `.slice().items(.field)` in dot chains (guarded).
                    if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 0)) |arg0| {
                        if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 1) == null and
                            arg0.start + 1 < arg0.end and
                            caller_tree.tokenTag(arg0.start) == .period and
                            caller_tree.tokenTag(arg0.start + 1) == .identifier)
                        {
                            const fname = stripQuotedIdent(caller_tree.tokenSlice(arg0.start + 1));
                            if (try comptime_eval_mod.resolveMultiArrayListItems(self, sym, fname, depth + 1)) |slice_ty| {
                                res.ty = slice_ty;
                                res.is_namespace_or_type = false;
                                continue;
                            }
                        }
                    }
                    if (try comptime_eval_mod.isStdMetaSpecialHelper(self, sym)) {
                        if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 0)) |arg0| {
                            if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 1) == null) {
                                const special = try comptime_eval_mod.resolveStdMetaCallTokens(self, caller_doc, caller_scope, caller_env, sym, arg0, depth + 1);
                                if (special != .unknown) {
                                    res.ty = special;
                                    res.is_namespace_or_type = true;
                                    continue;
                                }
                            }
                        }
                    }
                    const call_env = try self.bindGenericCallFromTokens(
                        caller_doc,
                        caller_scope,
                        caller_env,
                        sym,
                        call_span.lparen,
                        call_span.rparen,
                        is_method_call,
                        depth + 1,
                    );
                    var ret = try self.resolveFnCallReturnTypeWithEnv(sym.doc_id, sym.decl_index, call_env, depth + 1);
                    if (ret == .unknown or (ret == .primitive and std.mem.eql(u8, ret.primitive, "type"))) {
                        if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 0)) |arg0| {
                            if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 1) == null) {
                                const meta_ty = try comptime_eval_mod.resolveStdMetaCallTokens(self, caller_doc, caller_scope, caller_env, sym, arg0, depth + 1);
                                if (meta_ty != .unknown) ret = meta_ty;
                            }
                        }
                    }
                    res.ty = ret;
                    res.is_namespace_or_type = is_type_ctor;
                } else {
                    res = .{};
                }
            },
            .index => {
                res.ty = res.ty.elemType();
                res.is_namespace_or_type = false;
            },
            .deref => {
                res.ty = res.ty.deref();
                res.is_namespace_or_type = false;
            },
            .unwrap => {
                res.ty = res.ty.unwrapOptional();
                res.is_namespace_or_type = false;
            },
        }
    }
    return res;
}

fn isDeclTypeOrNamespace(self: *Workspace, doc_id: DocId, decl: Decl, depth: u8) Allocator.Error!bool {
    if (depth >= max_resolve_depth) return false;
    switch (decl.kind) {
        .type_struct, .type_enum, .type_union, .type_opaque, .import_alias => return true,
        .constant => {
            if (decl.body_scope != .none) return true;
            // Type aliases like `const MyPoint = Point;`, `const A = std.mem.Allocator;`, or `const BoxI32 = Box(i32);`
            // have no explicit type annotation (or `: type`) and an init that denotes a type.
            const tree = try self.ensureAst(doc_id);
            if (decl.type_node.unwrap()) |tn| {
                return tree.nodeTag(tn) == .identifier and
                    std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(tn)), "type");
            }
            const init_n = decl.init_node.unwrap() orelse return false;
            switch (tree.nodeTag(init_n)) {
                .identifier => {
                    const index = try self.ensureIndex(doc_id);
                    const name = tree.tokenSlice(tree.nodeMainToken(init_n));
                    if (lookupInScopeChain(index, decl.scope, name)) |target_idx| {
                        return try self.isDeclTypeOrNamespace(doc_id, index.decls[@backingInt(target_idx)], depth + 1);
                    }
                    return false;
                },
                .field_access => {
                    const pair = tree.nodeData(init_n).node_and_token;
                    const lhs_ty = try self.resolveExprType(doc_id, decl.scope, pair[0], depth + 1);
                    const ct = lhs_ty.containerTarget() orelse return false;
                    const tidx = try self.ensureIndex(ct.doc_id);
                    const mdecl = lookupMember(tidx, ct.scope, stripQuotedIdent(tree.tokenSlice(pair[1]))) orelse return false;
                    return try self.isDeclTypeOrNamespace(ct.doc_id, tidx.decls[@backingInt(mdecl)], depth + 1);
                },
                .builtin_call_two, .builtin_call_two_comma => {
                    const bname = tree.tokenSlice(tree.nodeMainToken(init_n));
                    return std.mem.eql(u8, bname, "@This") or std.mem.eql(u8, bname, "@import");
                },
                .call_one, .call_one_comma, .call, .call_comma => {
                    var cbuf: [1]Ast.Node.Index = undefined;
                    const call = tree.fullCall(&cbuf, init_n) orelse return false;
                    const callee = try self.resolveExprType(doc_id, decl.scope, call.ast.fn_expr, depth + 1);
                    if (callee == .function) {
                        return try self.isGenericTypeConstructor(callee.function);
                    }
                    return false;
                },
                else => return false,
            }
        },
        else => return false,
    }
}

// -----------------------------------------------------------------------------
// Function Signature & Call-Site Helpers (for SignatureHelp & InlayHints)
// -----------------------------------------------------------------------------

pub const ParamInfo = struct {
    name: ?[]const u8,
    type_text: []const u8,
    is_comptime: bool = false,
    is_anytype: bool = false,
};

pub const FnSignatureInfo = struct {
    doc_id: DocId,
    decl_index: DeclIndex,
    name: []const u8,
    /// Single-line normalized function prototype (e.g. `pub fn add(a: i32, b: i32) i32`).
    label: []const u8,
    params: []ParamInfo,
    return_type: []const u8,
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

/// Extracts structured parameter and prototype info for a function `SymbolRef` into `arena`.
pub fn getFnSignatureInfo(
    self: *Workspace,
    arena: Allocator,
    sym: SymbolRef,
    is_method_call: bool,
) !?FnSignatureInfo {
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    if (decl.kind != .function) return null;

    const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
        tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;

    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, proto_node) orelse return null;

    var params: std.ArrayList(ParamInfo) = .empty;
    var it = proto.iterate(tree);
    while (it.next()) |p| {
        const pname: ?[]const u8 = if (p.name_token) |nt| try arena.dupe(u8, tree.tokenSlice(nt)) else null;
        const is_comptime = if (p.comptime_noalias) |t| tree.tokenTag(t) == .keyword_comptime else false;
        const is_anytype = if (p.anytype_ellipsis3) |t| tree.tokenTag(t) == .keyword_anytype else false;
        const raw_ty: []const u8 = if (p.type_expr) |te|
            std.mem.trim(u8, tree.getNodeSource(te), " \t\r\n")
        else if (p.anytype_ellipsis3) |ae|
            tree.tokenSlice(ae)
        else
            "";
        try params.append(arena, .{
            .name = pname,
            .type_text = try collapseWhitespace(arena, raw_ty),
            .is_comptime = is_comptime,
            .is_anytype = is_anytype,
        });
    }

    const label = try collapseWhitespace(arena, tree.getNodeSource(proto_node));
    const ret_text = if (proto.ast.return_type.unwrap()) |rt|
        try collapseWhitespace(arena, tree.getNodeSource(rt))
    else
        "";

    return .{
        .doc_id = sym.doc_id,
        .decl_index = sym.decl_index,
        .name = try arena.dupe(u8, decl.name),
        .label = label,
        .params = params.items,
        .return_type = ret_text,
        .is_method_call = is_method_call and params.items.len > 0,
    };
}

fn collapseWhitespace(arena: Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (trimmed) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (!prev_space) {
                try out.append(arena, ' ');
                prev_space = true;
            }
        } else {
            try out.append(arena, c);
            prev_space = false;
        }
    }
    return out.items;
}

pub const ResolvedCallee = struct {
    sym: SymbolRef,
    is_method_call: bool,
};

pub fn resolveCalleeBeforeLParenInternal(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    lparen_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ResolvedCallee {
    return try self.resolveCalleeBeforeLParen(doc_id, scope, lparen_tok, depth);
}

fn resolveCalleeBeforeLParen(
    self: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    lparen_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ResolvedCallee {
    if (depth >= 16 or lparen_tok == 0) return null;
    const tree = try self.ensureAst(doc_id);
    const callee_res = try self.resolveExprTypeBeforeToken(doc_id, scope, lparen_tok, depth + 1);
    const sym = switch (callee_res.ty) {
        .function => |s| s,
        else => {
            // Decl literal call `.fn_name(args...)` resolved from enclosing expected result type
            // (e.g. `falcon.defaultRuntimeOptions(.exact(2))`, `const d: Duration = .fromSeconds(5)`).
            if (lparen_tok >= 2 and tree.tokenTag(lparen_tok - 1) == .identifier and tree.tokenTag(lparen_tok - 2) == .period) {
                const dot_off = tree.tokenStart(lparen_tok - 2);
                if (try self.resolveExpectedEnumTargetDepth(doc_id, dot_off, depth + 1)) |et| {
                    const tidx = try self.ensureIndex(et.doc_id);
                    const fname = tree.tokenSlice(lparen_tok - 1);
                    if (lookupMemberForEnumTarget(tidx, et, fname)) |mdecl| {
                        const mty = try self.resolveDeclTypeWithEnv(et.doc_id, mdecl, et.env_id, depth + 1);
                        if (mty == .function) {
                            return .{
                                .sym = mty.function,
                                .is_method_call = false,
                            };
                        }
                    }
                }
            }
            return null;
        },
    };

    // Determine whether this is a method call `value.method(...)` vs namespace/free call.
    var is_method = false;
    if (lparen_tok >= 2 and tree.tokenTag(lparen_tok - 1) == .identifier and tree.tokenTag(lparen_tok - 2) == .period) {
        const recv_res = try self.resolveExprTypeBeforeToken(doc_id, scope, lparen_tok - 2, depth + 1);
        is_method = !recv_res.is_namespace_or_type and recv_res.ty != .unknown;
    }

    return .{
        .sym = sym,
        .is_method_call = is_method,
    };
}

/// Resolves the enclosing function call site and active argument index at `byte_offset`
/// (works on incomplete code while typing `foo(a, `).
pub fn resolveCallSiteAt(self: *Workspace, doc_id: DocId, byte_offset: u32) !?CallSiteInfo {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return null;

    // Find the rightmost token starting strictly before `byte_offset`.
    var lo: usize = 0;
    var hi: usize = starts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (starts[mid] < byte_offset) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo == 0) return null;

    var scan: Ast.TokenIndex = @intCast(lo);
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var brace_depth: i32 = 0;
    var active_arg: u32 = 0;

    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_paren => paren_depth += 1,
            .l_paren => {
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    const call_scope = findScopeAt(index, starts[scan]);
                    if (try self.resolveCalleeBeforeLParen(doc_id, call_scope, scan, 0)) |callee| {
                        return .{
                            .callee = callee.sym,
                            .active_arg = active_arg,
                            .is_method_call = callee.is_method_call,
                            .lparen_offset = starts[scan],
                        };
                    }
                    // Not a function call (e.g. `if (cond)` or grouped `(expr)`), keep scanning outer calls.
                    active_arg = 0;
                    continue;
                }
                if (paren_depth > 0) paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) return null;
                if (brace_depth > 0) brace_depth -= 1;
            },
            .comma => if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                active_arg += 1;
            },
            .semicolon => if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) return null,
            else => {},
        }
    }
    return null;
}

// -----------------------------------------------------------------------------
// Warm-Cache Query Benchmark Helper
// -----------------------------------------------------------------------------

pub const WarmQueryBenchStats = struct {
    queries_run: usize,
    resolved_count: usize,
    cache_entries: usize,
};

/// Exercises warm-cache semantic queries (`findScopeAt`, `lookupInScopeChain`,
/// `resolveSymbolAt`, `resolveDeclType`) across up to `max_samples` identifier
/// tokens in `doc_id`. Assumes AST + Index are already warmed (or warms them first).
pub fn runWarmQueryPass(self: *Workspace, doc_id: DocId, max_samples: usize) !WarmQueryBenchStats {
    const tree = try self.ensureAst(doc_id);
    _ = try self.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    const step = @max(@as(usize, 1), tree.tokens.len / @max(@as(usize, 1), max_samples * 3));

    var queries_run: usize = 0;
    var resolved_count: usize = 0;
    var ti: usize = 0;
    while (ti < tree.tokens.len and queries_run < max_samples) : (ti += step) {
        const tok: Ast.TokenIndex = @intCast(ti);
        if (tree.tokenTag(tok) != .identifier) continue;
        queries_run += 1;
        if (try self.resolveSymbolAt(doc_id, starts[ti])) |target| {
            resolved_count += 1;
            if (target == .decl) {
                _ = try self.resolveDeclType(target.decl.doc_id, target.decl.decl_index, 0);
            }
        }
    }
    return .{
        .queries_run = queries_run,
        .resolved_count = resolved_count,
        .cache_entries = self.expr_cache.count(),
    };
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

/// Extracts contiguous `///` doc comments immediately preceding `first_token`.
pub fn extractDocComment(gpa: Allocator, tree: *const Ast, first_token: Ast.TokenIndex) !?[]u8 {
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

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "LineIndex UTF-16 conversion and incremental edits" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const uri = "file:///tmp/test_inc.zig";
    const id = try ws.openDocument(uri, 1, "const a = 1;\n// 你好🚀\nconst b = 2;\n");
    const doc = ws.getDoc(id);

    // Line 1: "// 你好🚀" -> '/' '/' ' ' (3) + 你(1) + 好(1) + 🚀(2 UTF-16 units) = 7
    const pos = doc.line_index.byteOffsetToPosition(doc.source, @intCast(doc.source.len - "const b = 2;\n".len - 1));
    try std.testing.expectEqual(@as(u32, 1), pos.line);
    try std.testing.expectEqual(@as(u32, 7), pos.character);

    // Apply incremental edit replacing `1` with `42`
    _ = try ws.applyChanges(uri, 2, &.{.{
        .range = .{
            .start = .{ .line = 0, .character = 10 },
            .end = .{ .line = 0, .character = 11 },
        },
        .text = "42",
    }});
    try std.testing.expectEqualStrings("const a = 42;\n// 你好🚀\nconst b = 2;\n", ws.getDoc(id).source);
}

test "Workspace resolves structs, generic type constructors, dot chains, and ZIR" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\/// A 2D point.
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\
        \\    pub fn origin() Point {
        \\        return .{ .x = 0, .y = 0 };
        \\    }
        \\};
        \\
        \\pub fn Box(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\        pub fn unwrap(self: @This()) T {
        \\            return self.value;
        \\        }
        \\    };
        \\}
        \\
        \\pub fn demo() i32 {
        \\    const p: *const Point = &Point.origin();
        \\    const b: Box(i32) = .{ .value = 1 };
        \\    _ = b.unwrap();
        \\    return p.x;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/demo.zig", 1, src);
    const zir = (try ws.ensureZir(id)).?;
    try std.testing.expect(!zir.hasCompileErrors());

    // Cursor on `x` in `return p.x;`
    const px_offset: u32 = @intCast(std.mem.indexOf(u8, src, "p.x").? + 2);
    const target = (try ws.resolveSymbolAt(id, px_offset)).?;
    const idx = try ws.ensureIndex(id);
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(target.decl.decl_index)].name);

    // Cursor on `unwrap` in `b.unwrap()` (generic type constructor resolution!)
    const bu_offset: u32 = @intCast(std.mem.indexOf(u8, src, "b.unwrap").? + 2);
    const u_target = (try ws.resolveSymbolAt(id, bu_offset)).?;
    try std.testing.expectEqualStrings("unwrap", idx.decls[@backingInt(u_target.decl.decl_index)].name);
}

test "LineIndex.applyEdit matches full rebuild across multi-line, single-line, and UTF-16 edits" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const uri = "file:///tmp/line_inc.zig";
    const id = try ws.openDocument(uri, 1, "line0\nline1\nline2\nline3\n");
    const initial_rev = ws.revision;

    // No-op edit does not bump revision.
    _ = try ws.applyChanges(uri, 2, &.{.{
        .range = .{
            .start = .{ .line = 1, .character = 0 },
            .end = .{ .line = 1, .character = 5 },
        },
        .text = "line1",
    }});
    try std.testing.expectEqual(initial_rev, ws.revision);

    // Batch of incremental edits: insert multi-line block, then delete across newline, then add UTF-16 emoji.
    _ = try ws.applyChanges(uri, 3, &.{
        .{
            .range = .{
                .start = .{ .line = 1, .character = 2 },
                .end = .{ .line = 1, .character = 4 },
            },
            .text = "A\nB\nC",
        },
        .{
            .range = .{
                .start = .{ .line = 3, .character = 1 },
                .end = .{ .line = 4, .character = 4 },
            },
            .text = "_",
        },
        .{
            .range = .{
                .start = .{ .line = 0, .character = 5 },
                .end = .{ .line = 0, .character = 5 },
            },
            .text = "🚀",
        },
    });

    const doc = ws.getDoc(id);
    var expected_li = try LineIndex.build(gpa, doc.source);
    defer expected_li.deinit(gpa);
    try std.testing.expectEqualSlices(u32, expected_li.line_starts, doc.line_index.line_starts);

    // Verify UTF-16 round-trip on emoji line ("line0🚀" -> 5 + 2 = 7 UTF-16 units).
    const off_after_emoji = doc.line_index.positionToByteOffset(doc.source, .{ .line = 0, .character = 7 });
    try std.testing.expectEqual(@as(u32, 9), off_after_emoji);
    const roundtrip = doc.line_index.byteOffsetToPosition(doc.source, off_after_emoji);
    try std.testing.expectEqual(@as(u32, 0), roundtrip.line);
    try std.testing.expectEqual(@as(u32, 7), roundtrip.character);
}

test "Large scope hash index, O(depth*log k) findScopeAt, and warm query pass" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(gpa);

    try src_buf.appendSlice(gpa, "pub const BigStruct = struct {\n");
    for (0..64) |i| {
        const line = try gpa.print("    field_{d}: i32,\n", .{i});
        defer gpa.free(line);
        try src_buf.appendSlice(gpa, line);
    }
    try src_buf.appendSlice(gpa, "};\n");

    for (0..128) |i| {
        const line = try gpa.print("pub const k_{d}: i32 = {d};\n", .{ i, i });
        defer gpa.free(line);
        try src_buf.appendSlice(gpa, line);
    }
    try src_buf.appendSlice(gpa, "pub fn probe(s: BigStruct) i32 {\n    return s.field_63 + k_127;\n}\n");

    const id = try ws.openDocument("file:///tmp/large_scope.zig", 1, src_buf.items);
    const idx = try ws.ensureIndex(id);
    try std.testing.expect(idx.scopes_strictly_nested);
    try std.testing.expect(idx.scopes[0].hash_mask > 0);
    try std.testing.expect(idx.decl_hash_table.len > 0);

    // Verify hash lookups match every generated declaration.
    try std.testing.expect(lookupInScopeChain(idx, .root, "k_0") != null);
    try std.testing.expect(lookupInScopeChain(idx, .root, "k_127") != null);
    try std.testing.expect(lookupInScopeChain(idx, .root, "nonexistent_decl") == null);

    const big_decl = lookupInScopeChain(idx, .root, "BigStruct").?;
    const big_scope = idx.decls[@backingInt(big_decl)].body_scope.unwrap().?;
    try std.testing.expect(idx.scopes[@backingInt(big_scope)].hash_mask > 0);
    try std.testing.expect(lookupMember(idx, big_scope, "field_0") != null);
    try std.testing.expect(lookupMember(idx, big_scope, "field_63") != null);
    try std.testing.expect(lookupMember(idx, big_scope, "field_64") == null);

    // Verify tree-descent `findScopeAt` matches linear scan at sampled byte offsets.
    var off: u32 = 0;
    while (off < src_buf.items.len) : (off += 37) {
        try std.testing.expectEqual(findScopeAtLinear(idx, off), findScopeAt(idx, off));
    }

    // Verify warm-cache query helper resolves symbols and warms cache.
    const stats = try ws.runWarmQueryPass(id, 40);
    try std.testing.expect(stats.queries_run > 0);
    try std.testing.expect(stats.resolved_count > 0);
}

test "Capture type resolution: if, while, for, switch tagged union, and catch" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\    pub fn next(self: Point) ?Point {
        \\        return self;
        \\    }
        \\};
        \\pub const Value = union(enum) {
        \\    pt: Point,
        \\    num: i64,
        \\    empty,
        \\};
        \\pub fn captures(
        \\    opt_p: ?Point,
        \\    eu_p: anyerror!Point,
        \\    pts: []const Point,
        \\    val: Value,
        \\) i32 {
        \\    if (opt_p) |p| {
        \\        _ = p.x;
        \\    }
        \\    var cur = opt_p;
        \\    while (cur) |w| : (cur = w.next()) {
        \\        _ = w.y;
        \\    }
        \\    for (pts, 0..) |item, idx| {
        \\        _ = item.x;
        \\        _ = idx;
        \\    }
        \\    for (pts) |*ptr_item| {
        \\        _ = ptr_item.y;
        \\    }
        \\    const sw = switch (val) {
        \\        .pt => |up| up.x,
        \\        .num => |n| @as(i32, @intCast(n)),
        \\        .empty => 0,
        \\    };
        \\    _ = sw;
        \\    const ok = eu_p catch |err| {
        \\        _ = err;
        \\        return 0;
        \\    };
        \\    return ok.x;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/captures.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // `if (opt_p) |p| { _ = p.x; }`
    const if_px: u32 = @intCast(std.mem.indexOf(u8, src, "p.x").? + 2);
    const if_res = (try ws.resolveSymbolAt(id, if_px)).?;
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(if_res.decl.decl_index)].name);

    // `while (cur) |w| : (cur = w.next()) { _ = w.y; }`
    const wh_next: u32 = @intCast(std.mem.indexOf(u8, src, "w.next").? + 2);
    const wh_next_res = (try ws.resolveSymbolAt(id, wh_next)).?;
    try std.testing.expectEqualStrings("next", idx.decls[@backingInt(wh_next_res.decl.decl_index)].name);

    const wh_wy: u32 = @intCast(std.mem.indexOf(u8, src, "w.y").? + 2);
    const wh_res = (try ws.resolveSymbolAt(id, wh_wy)).?;
    try std.testing.expectEqualStrings("y", idx.decls[@backingInt(wh_res.decl.decl_index)].name);

    // `for (pts, 0..) |item, idx|`: `item.x` -> `Point.x`, `idx` -> `usize`
    const for_ix: u32 = @intCast(std.mem.indexOf(u8, src, "item.x").? + 5);
    const for_res = (try ws.resolveSymbolAt(id, for_ix)).?;
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(for_res.decl.decl_index)].name);

    const for_idx_off: u32 = @intCast(std.mem.indexOf(u8, src, "_ = idx;").? + 4);
    const for_idx_sym = (try ws.resolveSymbolAt(id, for_idx_off)).?;
    const idx_ty = try ws.resolveDeclType(for_idx_sym.decl.doc_id, for_idx_sym.decl.decl_index, 0);
    try std.testing.expectEqualStrings("usize", idx_ty.primitive);

    // `for (pts) |*ptr_item|`: `ptr_item.y` -> `Point.y`
    const for_ptr_y: u32 = @intCast(std.mem.indexOf(u8, src, "ptr_item.y").? + 9);
    const for_ptr_res = (try ws.resolveSymbolAt(id, for_ptr_y)).?;
    try std.testing.expectEqualStrings("y", idx.decls[@backingInt(for_ptr_res.decl.decl_index)].name);

    // `switch (val) { .pt => |up| up.x, .num => |n| ... }`
    const sw_upx: u32 = @intCast(std.mem.indexOf(u8, src, "up.x").? + 3);
    const sw_res = (try ws.resolveSymbolAt(id, sw_upx)).?;
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(sw_res.decl.decl_index)].name);

    const sw_n_off: u32 = @intCast(std.mem.indexOf(u8, src, "@intCast(n)").? + 9);
    const sw_n_sym = (try ws.resolveSymbolAt(id, sw_n_off)).?;
    const sw_n_ty = try ws.resolveDeclType(sw_n_sym.decl.doc_id, sw_n_sym.decl.decl_index, 0);
    try std.testing.expectEqualStrings("i64", sw_n_ty.primitive);

    // `catch |err|`: `err` -> `anyerror`
    const err_off: u32 = @intCast(std.mem.indexOf(u8, src, "_ = err;").? + 4);
    const err_sym = (try ws.resolveSymbolAt(id, err_off)).?;
    const err_ty = try ws.resolveDeclType(err_sym.decl.doc_id, err_sym.decl.decl_index, 0);
    try std.testing.expectEqualStrings("anyerror", err_ty.primitive);
}

test "Expected-type contextual enum literal resolution (complete & incomplete)" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Color = enum { red, green, blue };
        \\pub const Inner = struct { color: Color };
        \\pub const Outer = struct { inner: Inner };
        \\pub fn paint(c: Color) Color {
        \\    _ = c;
        \\    return .red;
        \\}
        \\pub fn demo(flag: bool) void {
        \\    var c: Color = .red;
        \\    const opt: ?Color = .green;
        \\    _ = opt;
        \\    c = .blue;
        \\    const cfg: Outer = .{ .inner = .{ .color = .green } };
        \\    _ = cfg;
        \\    _ = paint(.blue);
        \\    if (c == .red and .green == c and !flag) {}
        \\    const chosen: Color = if (flag) .red else .blue;
        \\    _ = switch (chosen) {
        \\        .red => 1,
        \\        .green, .blue => 2,
        \\    };
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/enums.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const color_decl = lookupInScopeChain(idx, .root, "Color").?;
    const color_scope = idx.decls[@backingInt(color_decl)].body_scope.unwrap().?;

    // Check every contextual `.tag` resolves both `resolveExpectedEnumContainer` AND `resolveSymbolAt`!
    const checks = [_]struct { needle: []const u8, delta: usize, tag: []const u8 }{
        .{ .needle = "return .red;", .delta = 8, .tag = "red" },
        .{ .needle = "var c: Color = .red;", .delta = 16, .tag = "red" },
        .{ .needle = "const opt: ?Color = .green;", .delta = 21, .tag = "green" },
        .{ .needle = "c = .blue;", .delta = 5, .tag = "blue" },
        .{ .needle = ".color = .green", .delta = 10, .tag = "green" },
        .{ .needle = "paint(.blue)", .delta = 7, .tag = "blue" },
        .{ .needle = "c == .red", .delta = 6, .tag = "red" },
        .{ .needle = ".green == c", .delta = 1, .tag = "green" },
        .{ .needle = "if (flag) .red", .delta = 11, .tag = "red" },
        .{ .needle = "else .blue;", .delta = 6, .tag = "blue" },
        .{ .needle = ".red => 1", .delta = 1, .tag = "red" },
        .{ .needle = ".green, .blue", .delta = 9, .tag = "blue" },
    };

    for (checks) |chk| {
        const off: u32 = @intCast(std.mem.indexOf(u8, src, chk.needle).? + chk.delta);
        const ct = (try ws.resolveExpectedEnumContainer(id, off)).?;
        try std.testing.expectEqual(color_scope, ct.scope);

        const sym = (try ws.resolveSymbolAt(id, off)).?;
        try std.testing.expectEqualStrings(chk.tag, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // Incomplete code while typing `.` after `=`, `switch (c) {`, and `==`!
    const incomplete =
        \\pub const Color = enum { red, green };
        \\pub fn f(c: Color) void {
        \\    var a: Color = .
        \\    if (c == .) {}
        \\    switch (c) { . }
        \\}
    ;
    const inc_id = try ws.openDocument("file:///tmp/enums_inc.zig", 1, incomplete);
    const inc_idx = try ws.ensureIndex(inc_id);
    const inc_color_scope = inc_idx.decls[@backingInt(lookupInScopeChain(inc_idx, .root, "Color").?)].body_scope.unwrap().?;

    const off1: u32 = @intCast(std.mem.indexOf(u8, incomplete, "var a: Color = .").? + "var a: Color = .".len);
    try std.testing.expectEqual(inc_color_scope, (try ws.resolveExpectedEnumContainer(inc_id, off1)).?.scope);

    const off2: u32 = @intCast(std.mem.indexOf(u8, incomplete, "c == .").? + "c == .".len - 1);
    try std.testing.expectEqual(inc_color_scope, (try ws.resolveExpectedEnumContainer(inc_id, off2)).?.scope);

    const off3: u32 = @intCast(std.mem.indexOf(u8, incomplete, "switch (c) { .").? + "switch (c) { .".len - 1);
    try std.testing.expectEqual(inc_color_scope, (try ws.resolveExpectedEnumContainer(inc_id, off3)).?.scope);
}

test "Richer expression types, typeDefinition, fn signature info, and call site resolution" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Vec = struct {
        \\    x: f32,
        \\    y: f32,
        \\
        \\    pub fn zero() Vec {
        \\        return .{ .x = 0.0, .y = 0.0 };
        \\    }
        \\
        \\    pub fn scale(self: *const Vec, factor: f32, comptime label: anytype) Vec {
        \\        _ = factor;
        \\        _ = label;
        \\        return self.*;
        \\    }
        \\};
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\pub fn demo(vs: []const Vec, raw: *const Vec, cond: bool) f32 {
        \\    const first = vs[0];
        \\    const cast_v = @as(Vec, first);
        \\    const mut_v = @constCast(raw);
        \\    const same_v = @TypeOf(first);
        \\    const picked = if (cond) first else Vec.zero();
        \\    const from_blk = blk: {
        \\        break :blk Vec.zero();
        \\    };
        \\    _ = same_v;
        \\    _ = cast_v.x;
        \\    _ = mut_v.y;
        \\    _ = picked.x;
        \\    _ = from_blk.y;
        \\    _ = vs[0].x;
        \\    _ = @constCast(raw).y;
        \\    _ = add(add(1, 2), 3);
        \\    _ = raw.scale(2.0, "hi");
        \\    return first.x;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/rich_expr.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const vec_decl = lookupInScopeChain(idx, .root, "Vec").?;

    // Check member resolution through indexing, @as, @constCast, if-expr, labeled block, and dot chains.
    for ([_][]const u8{ "cast_v.x", "mut_v.y", "picked.x", "from_blk.y", "vs[0].x", "@constCast(raw).y", "first.x" }) |expr| {
        const dot = std.mem.lastIndexOfScalar(u8, expr, '.').?;
        const off: u32 = @intCast(std.mem.indexOf(u8, src, expr).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("FAILED COMPTIME PROBE: {s}\n", .{expr});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(expr[dot + 1 ..], idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // `resolveTypeDefinitionAt` on `first` jumps to `Vec`.
    const first_off: u32 = @intCast(std.mem.indexOf(u8, src, "return first.x").? + "return ".len);
    const tdef = (try ws.resolveTypeDefinitionAt(id, first_off)).?;
    try std.testing.expectEqual(vec_decl, tdef.decl.decl_index);

    // `resolveCallSiteAt` + `getFnSignatureInfo` for nested free call `add(add(1, 2), 3)`.
    const outer_arg2_off: u32 = @intCast(std.mem.indexOf(u8, src, "add(add(1, 2), 3)").? + "add(add(1, 2), ".len);
    const cs_free = (try ws.resolveCallSiteAt(id, outer_arg2_off)).?;
    try std.testing.expectEqual(@as(u32, 1), cs_free.active_arg);
    try std.testing.expect(!cs_free.is_method_call);
    const sig_free = (try ws.getFnSignatureInfo(arena, cs_free.callee, cs_free.is_method_call)).?;
    try std.testing.expectEqualStrings("add", sig_free.name);
    try std.testing.expectEqual(@as(usize, 2), sig_free.params.len);
    try std.testing.expectEqualStrings("b", sig_free.params[1].name.?);
    try std.testing.expectEqualStrings("i32", sig_free.params[1].type_text);

    // `resolveCallSiteAt` + `getFnSignatureInfo` for method call `raw.scale(2.0, "hi")`.
    const method_arg2_off: u32 = @intCast(std.mem.indexOf(u8, src, "raw.scale(2.0, \"hi\")").? + "raw.scale(2.0, ".len);
    const cs_meth = (try ws.resolveCallSiteAt(id, method_arg2_off)).?;
    try std.testing.expectEqual(@as(u32, 1), cs_meth.active_arg);
    try std.testing.expect(cs_meth.is_method_call);
    const sig_meth = (try ws.getFnSignatureInfo(arena, cs_meth.callee, cs_meth.is_method_call)).?;
    try std.testing.expectEqualStrings("scale", sig_meth.name);
    try std.testing.expect(sig_meth.is_method_call);
    try std.testing.expectEqual(@as(usize, 3), sig_meth.params.len);
    try std.testing.expect(sig_meth.params[2].is_comptime);
    try std.testing.expect(sig_meth.params[2].is_anytype);
}

test "Generated & named modules registered via setModuleSource and setModuleRoot" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    try ws.setRootPath("/tmp/proj");
    const gen_doc = try ws.setModuleSource(
        "build_options",
        ".zig-cache/o/abc/options.zig",
        "pub const version = \"0.17.1\";\npub const enable_fast = true;\n",
    );

    const main_src =
        \\const opts = @import("build_options");
        \\pub fn check() bool {
        \\    return opts.enable_fast;
        \\}
    ;
    const main_id = try ws.openDocument("file:///tmp/proj/src/main.zig", 1, main_src);

    // `opts.enable_fast` resolves into the generated module file!
    const off: u32 = @intCast(std.mem.indexOf(u8, main_src, "opts.enable_fast").? + 5);
    const sym = (try ws.resolveSymbolAt(main_id, off)).?;
    try std.testing.expectEqual(gen_doc, sym.decl.doc_id);
    const gen_idx = try ws.ensureIndex(gen_doc);
    try std.testing.expectEqualStrings("enable_fast", gen_idx.decls[@backingInt(sym.decl.decl_index)].name);

    // `resolveTypeDefinitionAt` on `opts` jumps to generated module file root.
    const opts_off: u32 = @intCast(std.mem.indexOf(u8, main_src, "return opts.").? + "return ".len);
    const tdef = (try ws.resolveTypeDefinitionAt(main_id, opts_off)).?;
    try std.testing.expectEqual(gen_doc, tdef.file_root);

    // Updating the generated module refreshes declarations cleanly.
    const rev_before = ws.revision;
    _ = try ws.setModuleSource(
        "build_options",
        ".zig-cache/o/abc/options.zig",
        "pub const version = \"0.17.1\";\npub const enable_fast = true;\npub const max_jobs: u32 = 8;\n",
    );
    try std.testing.expect(ws.revision > rev_before);
    const updated_idx = try ws.ensureIndex(gen_doc);
    try std.testing.expect(lookupMember(updated_idx, .root, "max_jobs") != null);
}

test "Indexing Zig 0.17 errdefer, defer, comptime, and self-indexing Workspace.zig" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub fn cleanup(ok: bool) !void {
        \\    defer {
        \\        const d = 1;
        \\        _ = d;
        \\    }
        \\    errdefer {
        \\        const e = 2;
        \\        _ = e;
        \\    }
        \\    comptime {
        \\        const c = 3;
        \\        _ = c;
        \\    }
        \\    if (!ok) return error.Fail;
        \\}
    ;
    const id = try ws.openDocument("file:///tmp/errdefer_017.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    try std.testing.expect(idx.scopes.len >= 5);
    const stats = try ws.runWarmQueryPass(id, 32);
    try std.testing.expect(stats.queries_run > 0);
}

test "Recursion depth stays bounded on unannotated enum-literal if/switch and cyclic decls" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub fn tricky(cond: bool) void {
        \\    const x = if (cond) .a else .b;
        \\    const y = switch (cond) {
        \\        true => .a,
        \\        false => .b,
        \\    };
        \\    const z = .c;
        \\    const cyc_a = cyc_b;
        \\    const cyc_b = cyc_a;
        \\    _ = .{ x, y, z, cyc_a, cyc_b };
        \\}
    ;
    const id = try ws.openDocument("file:///tmp/bounded_rec.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    for (idx.decls, 0..) |_, di| {
        const ty = try ws.resolveDeclType(id, @fromBackingInt(@as(u32, @intCast(di))), 0);
        _ = ty;
    }
    const stats = try ws.runWarmQueryPass(id, 64);
    try std.testing.expect(stats.queries_run > 0);
}

test "Wave 2: Generic TypeEnv instantiation (ArrayList, Box, StringHashMapUnmanaged, nested)" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const User = struct {
        \\    name: []const u8,
        \\    age: u32,
        \\};
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\};
        \\pub const Config = struct {
        \\    host: []const u8,
        \\    port: u16,
        \\};
        \\pub fn Box(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\        pub fn unwrap(self: @This()) T {
        \\            return self.value;
        \\        }
        \\    };
        \\}
        \\pub fn Aligned(comptime T: type, comptime alignment: ?u32) type {
        \\    if (alignment) |a| {
        \\        _ = a;
        \\        return Aligned(T, null);
        \\    }
        \\    return struct {
        \\        const Self = @This();
        \\        pub const Slice = if (alignment) |_| []const T else []T;
        \\        items: Slice,
        \\        pub fn initCapacity() !Self {
        \\            return .{ .items = &.{} };
        \\        }
        \\        pub fn last(self: Self) ?T {
        \\            return if (self.items.len > 0) self.items[self.items.len - 1] else null;
        \\        }
        \\        pub fn lastPtr(self: Self) ?*T {
        \\            return if (self.items.len > 0) &self.items[self.items.len - 1] else null;
        \\        }
        \\    };
        \\}
        \\pub fn ArrayList(comptime T: type) type {
        \\    return Aligned(T, null);
        \\}
        \\pub const HashMapUnmanaged = CustomMap;
        \\pub fn CustomMap(comptime K: type, comptime V: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        pub const Entry = struct {
        \\            key_ptr: *K,
        \\            value_ptr: *V,
        \\        };
        \\        pub fn get(self: Self, key: K) ?V {
        \\            _ = self;
        \\            _ = key;
        \\            return null;
        \\        }
        \\        pub fn getPtr(self: Self, key: K) ?*V {
        \\            _ = self;
        \\            _ = key;
        \\            return null;
        \\        }
        \\        pub fn getEntry(self: Self, key: K) ?Entry {
        \\            _ = self;
        \\            _ = key;
        \\            return null;
        \\        }
        \\    };
        \\}
        \\pub fn StringHashMapUnmanaged(comptime V: type) type {
        \\    return HashMapUnmanaged([]const u8, V);
        \\}
        \\pub fn demo() !void {
        \\    var list: ArrayList(User) = .{ .items = &.{} };
        \\    _ = list.items[0].name;
        \\    _ = list.last().?.age;
        \\    _ = list.lastPtr().?.name;
        \\    const list2 = try ArrayList(User).initCapacity();
        \\    _ = list2.items[0].age;
        \\    const direct = Box(Point).unwrap().x;
        \\    _ = direct;
        \\    var nested: ArrayList(Box(Point)) = .{ .items = &.{} };
        \\    _ = nested.items[0].unwrap().y;
        \\    var map: StringHashMapUnmanaged(Config) = .{};
        \\    _ = map.get("k").?.port;
        \\    _ = map.getPtr("k").?.host;
        \\    _ = map.getEntry("k").?.value_ptr.*.port;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/generics_w2.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    const probes = [_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "list.items[0].name", .member = "name" },
        .{ .needle = "list.last().?.age", .member = "age" },
        .{ .needle = "list.lastPtr().?.name", .member = "name" },
        .{ .needle = "list2.items[0].age", .member = "age" },
        .{ .needle = "Box(Point).unwrap().x", .member = "x" },
        .{ .needle = "nested.items[0].unwrap().y", .member = "y" },
        .{ .needle = "map.get(\"k\").?.port", .member = "port" },
        .{ .needle = "map.getPtr(\"k\").?.host", .member = "host" },
        .{ .needle = "map.getEntry(\"k\").?.value_ptr.*.port", .member = "port" },
    };

    for (probes) |p| {
        const dot = std.mem.lastIndexOfScalar(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.indexOf(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("FAILED PROBE: {s}\n", .{p.needle});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // Verify interned TypeEnv deduplication stayed compact.
    try std.testing.expect(ws.type_envs.items.len > 0 and ws.type_envs.items.len < 32);
}

test "Wave 2: Bounded comptime evaluator and Zig 0.17 type reflection" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Profile = struct {
        \\    bio: []const u8,
        \\};
        \\pub const User = struct {
        \\    profile: Profile,
        \\    pub fn foo() void {}
        \\    const secret = 42;
        \\};
        \\pub const Plain = struct {
        \\    raw: u32,
        \\};
        \\pub const Status = enum(u16) { ok = 0, err = 1 };
        \\pub const MyTag = enum { alpha, beta };
        \\pub const MyUnion = union(MyTag) { alpha: i32, beta: Profile };
        \\pub const meta = struct {
        \\    pub fn Child(comptime T: type) type {
        \\        return @typeInfo(T).pointer.child;
        \\    }
        \\    pub fn Elem(comptime T: type) type {
        \\        return @typeInfo(T).array.child;
        \\    }
        \\    pub fn BackingInt(comptime T: type) type {
        \\        return @typeInfo(T).@"enum".tag_type;
        \\    }
        \\    pub fn Tag(comptime T: type) type {
        \\        return @typeInfo(T).@"union".tag_type.?;
        \\    }
        \\};
        \\pub fn PickByDecl(comptime T: type) type {
        \\    return if (@hasDecl(T, "foo")) Profile else Plain;
        \\}
        \\pub fn PickSecret(comptime T: type) type {
        \\    return if (@hasDecl(T, "secret")) Profile else Plain;
        \\}
        \\pub fn PickField(comptime T: type) type {
        \\    return if (@hasField(T, "profile")) Profile else Plain;
        \\}
        \\pub fn PickCeil() type {
        \\    return if (@divCeil(5, 3) == 2) Profile else Plain;
        \\}
        \\pub fn demo(u: User, st: Status) void {
        \\    const p1: PickByDecl(User) = .{ .bio = "a" };
        \\    const p2: PickByDecl(Plain) = .{ .raw = 1 };
        \\    const p3: PickSecret(User) = .{ .raw = 2 };
        \\    const p4: PickField(User) = .{ .bio = "b" };
        \\    const p5: PickCeil() = .{ .bio = "c" };
        \\    const ft: @FieldType(User, "profile") = .{ .bio = "d" };
        \\    const bi = @backingInt(st);
        \\    const splatted = @splat(u.profile);
        \\    const mc: meta.Child([]const Profile) = .{ .bio = "e" };
        \\    const me: meta.Elem([4]Profile) = .{ .bio = "f" };
        \\    const mbi: meta.BackingInt(Status) = 0;
        \\    const mt: meta.Tag(MyUnion) = .alpha;
        \\    const T1 = @TypeOf(u.profile);
        \\    const t2: @TypeOf(@as(T1, undefined)) = .{ .bio = "g" };
        \\    _ = .{ p1.bio, p2.raw, p3.raw, p4.bio, p5.bio, ft.bio, bi, splatted[0].bio, mc.bio, me.bio, mbi, mt, t2.bio };
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/comptime_w2.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // `@hasDecl` true -> Profile.bio; false -> Plain.raw; private decl (`secret`) -> Plain.raw (Zig 0.17 rule!).
    for ([_][]const u8{
        "p1.bio",
        "p2.raw",
        "p3.raw",
        "p4.bio",
        "p5.bio",
        "ft.bio",
        "splatted[0].bio",
        "mc.bio",
        "me.bio",
        "t2.bio",
    }) |expr| {
        const dot = std.mem.lastIndexOfScalar(u8, expr, '.').?;
        const off: u32 = @intCast(std.mem.indexOf(u8, src, expr).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("FAILED COMPTIME PROBE: {s}\n", .{expr});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(expr[dot + 1 ..], idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // `@backingInt(st)` and `meta.BackingInt(Status)` -> `u16`
    const bi_off: u32 = @intCast(std.mem.indexOf(u8, src, "const bi =").? + "const ".len);
    const bi_sym = (try ws.resolveSymbolAt(id, bi_off)).?;
    const bi_ty = try ws.resolveDeclType(id, bi_sym.decl.decl_index, 0);
    try std.testing.expectEqualStrings("u16", bi_ty.primitive);

    const mbi_off: u32 = @intCast(std.mem.indexOf(u8, src, "const mbi:").? + "const ".len);
    const mbi_sym = (try ws.resolveSymbolAt(id, mbi_off)).?;
    const mbi_ty = try ws.resolveDeclType(id, mbi_sym.decl.decl_index, 0);
    try std.testing.expectEqualStrings("u16", mbi_ty.primitive);

    // `meta.Tag(MyUnion)` -> `MyTag`, so `.alpha` resolves to `MyTag.alpha`!
    const mt_off: u32 = @intCast(std.mem.indexOf(u8, src, "= .alpha;").? + 3);
    const mt_sym = (try ws.resolveSymbolAt(id, mt_off)).?;
    try std.testing.expectEqualStrings("alpha", idx.decls[@backingInt(mt_sym.decl.decl_index)].name);
}

test "Wave 2: Call-site anytype heuristic binding (intra-file, cross-file, cycle-safe)" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const lib_src =
        \\pub const ServerCtx = struct {
        \\    port: u16,
        \\    pub fn connect(self: *const ServerCtx) void {
        \\        _ = self;
        \\    }
        \\};
        \\fn process(ctx: anytype) u16 {
        \\    ctx.connect();
        \\    return ctx.port;
        \\}
        \\fn recurse(x: anytype) void {
        \\    recurse(x);
        \\}
        \\pub fn handleCrossFile(ctx: anytype) u16 {
        \\    return ctx.port;
        \\}
        \\fn caller() void {
        \\    const s: ServerCtx = .{ .port = 8080 };
        \\    _ = process(&s);
        \\}
    ;
    const caller_src =
        \\const lib = @import("lib.zig");
        \\pub fn run(s: lib.ServerCtx) u16 {
        \\    return lib.handleCrossFile(s);
        \\}
    ;

    const lib_id = try ws.openDocument("file:///tmp/anytype_proj/lib.zig", 1, lib_src);
    _ = try ws.openDocument("file:///tmp/anytype_proj/caller.zig", 1, caller_src);
    const lib_idx = try ws.ensureIndex(lib_id);

    // Intra-file `process(&s)` -> `ctx.connect` and `ctx.port` resolve to `ServerCtx` members!
    const conn_off: u32 = @intCast(std.mem.indexOf(u8, lib_src, "ctx.connect").? + 4);
    const conn_sym = (try ws.resolveSymbolAt(lib_id, conn_off)).?;
    try std.testing.expectEqualStrings("connect", lib_idx.decls[@backingInt(conn_sym.decl.decl_index)].name);

    const port_off: u32 = @intCast(std.mem.indexOf(u8, lib_src, "return ctx.port").? + "return ctx.".len);
    const port_sym = (try ws.resolveSymbolAt(lib_id, port_off)).?;
    try std.testing.expectEqualStrings("port", lib_idx.decls[@backingInt(port_sym.decl.decl_index)].name);

    // Cross-file `lib.handleCrossFile(s)` -> `ctx.port` inside `handleCrossFile` resolves!
    const cross_port_off: u32 = @intCast(std.mem.lastIndexOf(u8, lib_src, "return ctx.port").? + "return ctx.".len);
    const cross_sym = (try ws.resolveSymbolAt(lib_id, cross_port_off)).?;
    try std.testing.expectEqualStrings("port", lib_idx.decls[@backingInt(cross_sym.decl.decl_index)].name);

    // Recursive `fn recurse(x: anytype) { recurse(x); }` must terminate safely.
    const rec_x_off: u32 = @intCast(std.mem.indexOf(u8, lib_src, "recurse(x)").? + "recurse(".len);
    const rec_sym = (try ws.resolveSymbolAt(lib_id, rec_x_off)).?;
    const rec_ty = try ws.resolveDeclType(lib_id, rec_sym.decl.decl_index, 0);
    try std.testing.expect(rec_ty == .unknown);
}

test "Wave 2: Per-module scoped import isolation and build.zig dependency imports" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    try ws.setRootPath("/tmp/monorepo");

    const cfg_a = try ws.openDocument("file:///tmp/monorepo/pkg_a/config.zig", 1, "pub const a_only: i32 = 1;\n");
    const cfg_b = try ws.openDocument("file:///tmp/monorepo/pkg_b/config.zig", 1, "pub const b_only: i32 = 2;\n");
    const dep_build = try ws.openDocument("file:///tmp/monorepo/deps/dep/build.zig", 1, "pub const build_helper: i32 = 3;\n");
    const dep_root = try ws.openDocument("file:///tmp/monorepo/deps/dep/src/root.zig", 1, "pub const runtime_helper: i32 = 4;\n");

    const mod_a = try ws.openDocument(
        "file:///tmp/monorepo/pkg_a/src/a.zig",
        1,
        "const cfg = @import(\"config\");\npub fn f() i32 { return cfg.a_only; }\n",
    );
    const mod_b = try ws.openDocument(
        "file:///tmp/monorepo/pkg_b/src/b.zig",
        1,
        "const cfg = @import(\"config\");\npub fn f() i32 { return cfg.b_only; }\n",
    );
    const root_build = try ws.openDocument(
        "file:///tmp/monorepo/build.zig",
        1,
        "const dep = @import(\"dep\");\npub fn build() i32 { return dep.build_helper; }\n",
    );
    const app_main = try ws.openDocument(
        "file:///tmp/monorepo/src/main.zig",
        1,
        "const dep = @import(\"dep\");\npub fn main() i32 { return dep.runtime_helper; }\n",
    );

    try ws.setModuleImportEdge("/tmp/monorepo/pkg_a", "config", "/tmp/monorepo/pkg_a/config.zig");
    try ws.setModuleImportEdge("/tmp/monorepo/pkg_b", "config", "/tmp/monorepo/pkg_b/config.zig");
    try ws.setModuleImportEdge("/tmp/monorepo/build.zig", "dep", "/tmp/monorepo/deps/dep/build.zig");
    try ws.setModuleImportEdge("/tmp/monorepo/src", "dep", "/tmp/monorepo/deps/dep/src/root.zig");

    try std.testing.expectEqual(cfg_a, (try ws.resolveImport(mod_a, "config")).?);
    try std.testing.expectEqual(cfg_b, (try ws.resolveImport(mod_b, "config")).?);
    try std.testing.expectEqual(dep_build, (try ws.resolveImport(root_build, "dep")).?);
    try std.testing.expectEqual(dep_root, (try ws.resolveImport(app_main, "dep")).?);

    // Verify member resolution across isolated modules.
    const a_src = ws.getDoc(mod_a).source;
    const a_sym = (try ws.resolveSymbolAt(mod_a, @intCast(std.mem.indexOf(u8, a_src, "cfg.a_only").? + 4))).?;
    try std.testing.expectEqual(cfg_a, a_sym.decl.doc_id);

    const b_src = ws.getDoc(mod_b).source;
    const b_sym = (try ws.resolveSymbolAt(mod_b, @intCast(std.mem.indexOf(u8, b_src, "cfg.b_only").? + 4))).?;
    try std.testing.expectEqual(cfg_b, b_sym.decl.doc_id);

    const bld_src = ws.getDoc(root_build).source;
    const bld_sym = (try ws.resolveSymbolAt(root_build, @intCast(std.mem.indexOf(u8, bld_src, "dep.build_helper").? + 4))).?;
    try std.testing.expectEqual(dep_build, bld_sym.decl.doc_id);

    const rev_before = ws.revision;
    ws.clearModuleImportEdges();
    try std.testing.expect(ws.revision > rev_before);
    try std.testing.expectEqual(@as(?DocId, null), try ws.resolveImport(mod_a, "config"));
}

test "Wave 2: indexWorkspaceDir walks .zig files, skips caches, respects max_files, preserves open docs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws = Workspace.init(gpa, io);
    defer ws.deinit();

    // Pre-open build.zig with unsaved content to confirm `indexWorkspaceDir` never clobbers open docs.
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const build_zig_path = try std.fs.path.join(gpa, &.{ cwd, "build.zig" });
    defer gpa.free(build_zig_path);
    const build_uri = try Transport.pathToUri(gpa, build_zig_path);
    defer gpa.free(build_uri);

    const open_id = try ws.openDocument(build_uri, 1, "// unsaved local buffer\n");

    const loaded = try ws.indexWorkspaceDir(cwd, 64);
    try std.testing.expect(loaded > 0);
    // Open doc must stay untouched!
    try std.testing.expectEqualStrings("// unsaved local buffer\n", ws.getDoc(open_id).source);

    var saw_workspace_zig = false;
    for (ws.docs.items) |doc| {
        try std.testing.expect(std.mem.indexOf(u8, doc.path, ".zig-cache") == null);
        try std.testing.expect(std.mem.indexOf(u8, doc.path, "zig-out") == null);
        try std.testing.expect(std.mem.indexOf(u8, doc.path, "/.git/") == null);
        if (std.mem.endsWith(u8, doc.path, "src/Workspace.zig")) saw_workspace_zig = true;
    }
    try std.testing.expect(saw_workspace_zig);

    // Also test early-stop with `max_files = 2` (verifies `SelectiveWalker` drains open dir handles cleanly).
    var ws_small = Workspace.init(gpa, io);
    defer ws_small.deinit();
    const capped = try ws_small.indexWorkspaceDir(cwd, 2);
    try std.testing.expectEqual(@as(usize, 2), capped);
}

test "Wave 2: Live Zig 0.17 std.ArrayList(User) and std.StringHashMapUnmanaged(Config) resolution" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const std_dir = "/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std";
    const std_root = "/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std/std.zig";
    Io.Dir.cwd().access(io, std_root, .{}) catch return;

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    try ws.setStdDir(std_dir);

    const src =
        \\const std = @import("std");
        \\pub const User = struct {
        \\    name: []const u8,
        \\    age: u32,
        \\};
        \\pub const Config = struct {
        \\    port: u16,
        \\};
        \\pub fn liveStd(gpa_alloc: std.mem.Allocator) !void {
        \\    var list: std.ArrayList(User) = .empty;
        \\    defer list.deinit(gpa_alloc);
        \\    _ = list.items[0].name;
        \\    _ = list.last().?.age;
        \\    _ = list.lastPtr().?.name;
        \\    var map: std.StringHashMapUnmanaged(Config) = .empty;
        \\    _ = map.get("k").?.port;
        \\    const u_elem: std.meta.Child([]const User) = .{ .name = "a", .age = 1 };
        \\    _ = u_elem.age;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/live_std_w2.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    for ([_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "list.items[0].name", .member = "name" },
        .{ .needle = "list.last().?.age", .member = "age" },
        .{ .needle = "list.lastPtr().?.name", .member = "name" },
        .{ .needle = "map.get(\"k\").?.port", .member = "port" },
        .{ .needle = "u_elem.age", .member = "age" },
    }) |p| {
        const dot = std.mem.lastIndexOfScalar(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.indexOf(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("LIVE STD FAILED: {s}\n", .{p.needle});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(id, sym.decl.doc_id);
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }
}

test "Wave 3: resolveExpectedStructInit covers typed, anonymous, nested, empty, and rejects fn bodies" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Color = enum { red, blue };
        \\pub const Inner = struct { a: i32, b: i32 = 0, c: Color = .red };
        \\pub const Outer = struct { inner: Inner, tag: u8 };
        \\pub fn make() Inner {
        \\    const typed = Inner{ .a = 1 };
        \\    const anon: Outer = .{ .inner = .{ .a = 2, .c = .red }, .tag = 3 };
        \\    const empty_s: Inner = .{};
        \\    _ = .{ typed, anon, empty_s };
        \\    return .{ .a = 0 };
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/struct_init_w3.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const inner_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Inner").?)].body_scope.unwrap().?;
    const outer_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Outer").?)].body_scope.unwrap().?;

    // Function body `{` must NOT be misclassified as a struct init.
    const fn_brace: u32 = @intCast(std.mem.indexOf(u8, src, "Inner {").? + "Inner ".len);
    try std.testing.expect((try ws.resolveExpectedStructInit(id, fn_brace)) == null);

    // Typed struct init `Inner{ .a = 1 }`
    const typed_off: u32 = @intCast(std.mem.indexOf(u8, src, "Inner{ .a = 1 }").? + "Inner{ ".len);
    const typed_ctx = (try ws.resolveExpectedStructInit(id, typed_off)).?;
    try std.testing.expectEqual(inner_scope, typed_ctx.container.scope);
    try std.testing.expect(!typed_ctx.is_empty);
    try std.testing.expect(!typed_ctx.has_trailing_comma);
    try std.testing.expect(typed_ctx.isFieldAssigned("a"));
    try std.testing.expect(!typed_ctx.isFieldAssigned("b"));
    try std.testing.expect(typed_ctx.in_field_name_pos);

    // Nested inner `.{ .a = 2, .c = .red }`: value position `.red` has `in_field_name_pos == false`.
    const nested_val_off: u32 = @intCast(std.mem.indexOf(u8, src, ".c = .red").? + ".c = .".len);
    const nested_ctx = (try ws.resolveExpectedStructInit(id, nested_val_off)).?;
    try std.testing.expectEqual(inner_scope, nested_ctx.container.scope);
    try std.testing.expect(nested_ctx.isFieldAssigned("a"));
    try std.testing.expect(nested_ctx.isFieldAssigned("c"));
    try std.testing.expect(!nested_ctx.in_field_name_pos);

    // Outer `.{ .inner = ..., .tag = 3 }` at `.tag`: resolves to `Outer`, assigned `inner` & `tag`.
    const outer_off: u32 = @intCast(std.mem.indexOf(u8, src, ", .tag = 3").? + 2);
    const outer_ctx = (try ws.resolveExpectedStructInit(id, outer_off)).?;
    try std.testing.expectEqual(outer_scope, outer_ctx.container.scope);
    try std.testing.expect(outer_ctx.isFieldAssigned("inner"));
    try std.testing.expect(outer_ctx.isFieldAssigned("tag"));
    try std.testing.expect(outer_ctx.in_field_name_pos);

    // Empty `.{}`
    const empty_off: u32 = @intCast(std.mem.indexOf(u8, src, ".{};").? + 2);
    const empty_ctx = (try ws.resolveExpectedStructInit(id, empty_off)).?;
    try std.testing.expectEqual(inner_scope, empty_ctx.container.scope);
    try std.testing.expect(empty_ctx.is_empty);
    try std.testing.expect(empty_ctx.has_trailing_comma);
    try std.testing.expect(empty_ctx.in_field_name_pos);
}

test "Wave 3: resolveSwitchContext handles enums, tagged unions, block arms, else, and incomplete typing" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Color = enum { red, green, blue, alpha };
        \\pub const Value = union(enum) { int: i32, flag: bool, none };
        \\pub fn demo(c: Color, v: Value) i32 {
        \\    const a = switch (c) {
        \\        .red, .green => 1,
        \\        .blue => {
        \\            const x = 2;
        \\            break :blk x;
        \\        }
        \\        else => 0,
        \\    };
        \\    const b = switch (v) {
        \\        .int => |n| n,
        \\    };
        \\    return a + b;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/switch_w3.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const color_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Color").?)].body_scope.unwrap().?;
    const val_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Value").?)].body_scope.unwrap().?;

    // Cursor on `switch (c)` keyword: sees `red`, `green`, `blue`, `has_else == true`.
    const sw_c_off: u32 = @intCast(std.mem.indexOf(u8, src, "switch (c)").?);
    const sw_c = (try ws.resolveSwitchContext(id, sw_c_off)).?;
    try std.testing.expectEqual(color_scope, sw_c.container.scope);
    try std.testing.expect(!sw_c.is_tagged_union);
    try std.testing.expect(sw_c.isTagCovered("red"));
    try std.testing.expect(sw_c.isTagCovered("green"));
    try std.testing.expect(sw_c.isTagCovered("blue"));
    try std.testing.expect(!sw_c.isTagCovered("alpha"));
    try std.testing.expect(sw_c.has_else);
    try std.testing.expect(!sw_c.in_case_pattern);
    try std.testing.expectEqual(@as(u8, '}'), src[sw_c.insert_offset]);

    // Cursor on `.red` pattern LHS: `in_case_pattern == true`.
    const pat_off: u32 = @intCast(std.mem.indexOf(u8, src, ".red, .green").? + 1);
    const sw_pat = (try ws.resolveSwitchContext(id, pat_off)).?;
    try std.testing.expect(sw_pat.in_case_pattern);

    // Tagged union switch: `is_tagged_union == true`, `has_else == false`, `int` covered, `flag`/`none` missing.
    const sw_v_off: u32 = @intCast(std.mem.indexOf(u8, src, "switch (v)").?);
    const sw_v = (try ws.resolveSwitchContext(id, sw_v_off)).?;
    try std.testing.expectEqual(val_scope, sw_v.container.scope);
    try std.testing.expect(sw_v.is_tagged_union);
    try std.testing.expect(sw_v.isTagCovered("int"));
    try std.testing.expect(!sw_v.isTagCovered("flag"));
    try std.testing.expect(!sw_v.isTagCovered("none"));
    try std.testing.expect(!sw_v.has_else);
    try std.testing.expect(sw_v.has_trailing_comma);
}

test "Wave 3: evalDeclComptimeValue, isMethodDecl, and containerSummaryDecls" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const buf_size = 1024 * 64;
        \\pub const is_valid = buf_size > 1000 and @divCeil(5, 3) == 2;
        \\pub const maybe_none = null;
        \\pub const Status = enum(u8) { ok = 0, failed = 7 };
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32 = 0,
        \\    pub fn origin() Point {
        \\        return .{ .x = 0, .y = 0 };
        \\    }
        \\    pub fn scale(self: *const Point, factor: i32) Point {
        \\        return .{ .x = self.x * factor, .y = self.y * factor };
        \\    }
        \\};
    ;

    const id = try ws.openDocument("file:///tmp/comptime_val_w3.zig", 1, src);
    const tree = try ws.ensureAst(id);
    const idx = try ws.ensureIndex(id);

    const bs_val = (try ws.evalDeclComptimeValue(id, lookupInScopeChain(idx, .root, "buf_size").?)).?;
    try std.testing.expectEqual(@as(i64, 65536), bs_val.int_val);

    const iv_val = (try ws.evalDeclComptimeValue(id, lookupInScopeChain(idx, .root, "is_valid").?)).?;
    try std.testing.expect(iv_val.bool_val);

    const mn_val = (try ws.evalDeclComptimeValue(id, lookupInScopeChain(idx, .root, "maybe_none").?)).?;
    try std.testing.expect(mn_val == .null_val);

    const st_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Status").?)].body_scope.unwrap().?;
    const failed_decl = lookupMember(idx, st_scope, "failed").?;
    const failed_val = (try ws.evalDeclComptimeValue(id, failed_decl)).?;
    try std.testing.expectEqual(@as(i64, 7), failed_val.int_val);

    // `containerSummaryDecls` & `isMethodDecl`
    const pt_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Point").?)].body_scope.unwrap().?;
    const summary = try ws.containerSummaryDecls(id, pt_scope);
    try std.testing.expectEqual(@as(usize, 4), summary.len);

    const origin_decl = idx.decls[@backingInt(lookupMember(idx, pt_scope, "origin").?)];
    const scale_decl = idx.decls[@backingInt(lookupMember(idx, pt_scope, "scale").?)];
    try std.testing.expect(!isMethodDecl(tree, origin_decl));
    try std.testing.expect(isMethodDecl(tree, scale_decl));
}

test "Wave 3: findDotReceiverSpan extracts exact postfix receiver spans and rejects leading dots" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub fn f() void {
        \\    _ = foo.try;
        \\    _ = a.b.c.orelse;
        \\    _ = getUser(1, 2).catch;
        \\    _ = items[i + 1].if;
        \\    _ = ptr.*.while;
        \\    _ = opt.?.switch;
        \\    _ = (a + b).&;
        \\    _ = @as(i32, x).*;
        \\    _ = Point{ .x = 1 }.try;
        \\    _ = .{ .x = 1 }.try;
        \\    const leading = .red;
        \\    if (cond) .red else .blue;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/postfix_w3.zig", 1, src);
    const tree = try ws.ensureAst(id);

    const positive = [_]struct { needle: []const u8, dot_delta: usize, expected: []const u8 }{
        .{ .needle = "foo.try", .dot_delta = 3, .expected = "foo" },
        .{ .needle = "a.b.c.orelse", .dot_delta = 5, .expected = "a.b.c" },
        .{ .needle = "getUser(1, 2).catch", .dot_delta = "getUser(1, 2)".len, .expected = "getUser(1, 2)" },
        .{ .needle = "items[i + 1].if", .dot_delta = "items[i + 1]".len, .expected = "items[i + 1]" },
        .{ .needle = "ptr.*.while", .dot_delta = "ptr.*".len, .expected = "ptr.*" },
        .{ .needle = "opt.?.switch", .dot_delta = "opt.?".len, .expected = "opt.?" },
        .{ .needle = "(a + b).&", .dot_delta = "(a + b)".len, .expected = "(a + b)" },
        .{ .needle = "@as(i32, x).*", .dot_delta = "@as(i32, x)".len, .expected = "@as(i32, x)" },
        .{ .needle = "Point{ .x = 1 }.try", .dot_delta = "Point{ .x = 1 }".len, .expected = "Point{ .x = 1 }" },
        .{ .needle = ".{ .x = 1 }.try", .dot_delta = ".{ .x = 1 }".len, .expected = ".{ .x = 1 }" },
    };

    for (positive) |tc| {
        const dot_off: u32 = @intCast(std.mem.indexOf(u8, src, tc.needle).? + tc.dot_delta);
        const dot_tok = findTokenAtOffset(tree, dot_off).?;
        const span = findDotReceiverSpan(tree, dot_tok).?;
        try std.testing.expectEqualStrings(tc.expected, src[span.start..span.end]);
    }

    // Leading dots must return null!
    const lead1: u32 = @intCast(std.mem.indexOf(u8, src, "= .red").? + 2);
    try std.testing.expect(findDotReceiverSpan(tree, findTokenAtOffset(tree, lead1).?) == null);
    const lead2: u32 = @intCast(std.mem.indexOf(u8, src, "if (cond) .red").? + "if (cond) ".len);
    try std.testing.expect(findDotReceiverSpan(tree, findTokenAtOffset(tree, lead2).?) == null);
}

test "Wave 3: handleWatchedFileChange reloads closed docs, protects open buffers, and evicts deleted files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const file_path = try std.fs.path.join(gpa, &.{ tmp_abs, "watched.zig" });
    defer gpa.free(file_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "watched.zig", .data = "pub const v1: u32 = 1;\n" });

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();

    // 1. Created on disk -> loaded into workspace.
    try ws.handleWatchedFileChange(file_path, .created);
    const doc_id = ws.findByPath(file_path).?;
    const idx1 = try ws.ensureIndex(doc_id);
    try std.testing.expect(lookupMember(idx1, .root, "v1") != null);

    // 2. Modified on disk while closed -> reloaded & revision bumped.
    const rev1 = ws.revision;
    try tmp.dir.writeFile(io, .{ .sub_path = "watched.zig", .data = "pub const v2: u32 = 2;\n" });
    try ws.handleWatchedFileChange(file_path, .changed);
    try std.testing.expect(ws.revision > rev1);
    const idx2 = try ws.ensureIndex(doc_id);
    try std.testing.expect(lookupMember(idx2, .root, "v2") != null);
    try std.testing.expect(lookupMember(idx2, .root, "v1") == null);

    // 3. Open in editor with unsaved changes -> watched disk change must NOT clobber open buffer!
    const uri = try Transport.pathToUri(gpa, file_path);
    defer gpa.free(uri);
    _ = try ws.openDocument(uri, 2, "pub const unsaved: u32 = 99;\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "watched.zig", .data = "pub const disk_only: u32 = 3;\n" });
    try ws.handleWatchedFileChange(file_path, .changed);
    try std.testing.expectEqualStrings("pub const unsaved: u32 = 99;\n", ws.getDoc(doc_id).source);

    // 4. Close buffer and delete file -> evicted from lookup maps and revision bumped.
    ws.closeDocument(uri);
    const rev2 = ws.revision;
    try tmp.dir.deleteFile(io, "watched.zig");
    try ws.handleWatchedFileChange(file_path, .deleted);
    try std.testing.expect(ws.revision > rev2);
    try std.testing.expect(ws.findByPath(file_path) == null);
    try std.testing.expect(ws.findByUri(uri) == null);
}

test "Wave 4 (#1677): computeTypeLayout exact extern/packed, NPO optionals, auto estimate, and cycle safety" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const RealExtern = extern struct {
        a: u8,
        b: u32,
        c: u8,
        d: u64,
        e: u8,
    };
    const RealPacked = packed struct {
        a: u3,
        b: u5,
        c: u16,
    };

    const src =
        \\pub const Header = extern struct {
        \\    a: u8,
        \\    b: u32,
        \\    c: u8,
        \\    d: u64,
        \\    e: u8,
        \\};
        \\pub const Flags = packed struct {
        \\    a: u3,
        \\    b: u5,
        \\    c: u16,
        \\};
        \\pub const AutoPair = struct {
        \\    tag: u8,
        \\    val: u64,
        \\    flag: u8,
        \\};
        \\pub const Status = enum(u16) { ok = 0, err = 1 };
        \\pub const SmallEnum = enum { a, b, c };
        \\pub const Node = struct {
        \\    val: u64,
        \\    next: ?*Node,
        \\};
        \\pub const BadCycle = struct {
        \\    self_val: BadCycle,
        \\};
        \\pub const Tagged = union(enum) {
        \\    int: u64,
        \\    flag: bool,
        \\};
        \\pub const ArrWrap = extern struct {
        \\    buf: [4]u32,
        \\    opt_u32: ?u32,
        \\    opt_ptr: ?*u8,
        \\    opt_slice: ?[]const u8,
        \\};
    ;

    const id = try ws.openDocument("file:///tmp/layout_w4.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // 1. Primitives & NPO optionals.
    const l_u24 = (try ws.computeTypeLayout(id, .{ .primitive = "u24" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(u24)), l_u24.size);
    try std.testing.expectEqual(@as(u64, @alignOf(u24)), l_u24.alignment);
    try std.testing.expect(l_u24.is_exact);

    const l_opt_ptr = (try ws.computeTypeLayout(id, .{ .primitive = "?*u8" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?*u8)), l_opt_ptr.size);
    try std.testing.expectEqual(@as(u64, 0), l_opt_ptr.padding);
    try std.testing.expectEqual(TypeLayout.LayoutKind.optional, l_opt_ptr.layout_kind);

    const l_opt_slice = (try ws.computeTypeLayout(id, .{ .primitive = "?[]const u8" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?[]const u8)), l_opt_slice.size);
    try std.testing.expectEqual(@as(u64, 0), l_opt_slice.padding);

    const l_opt_u32 = (try ws.computeTypeLayout(id, .{ .primitive = "?u32" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?u32)), l_opt_u32.size);
    try std.testing.expectEqual(@as(u64, @alignOf(?u32)), l_opt_u32.alignment);
    try std.testing.expectEqual(@as(u64, 3), l_opt_u32.padding);

    // 2. Exact `extern struct` verified against Zig compiler `@sizeOf`/`@alignOf`.
    const header_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Header").?, 0);
    const l_header = (try ws.computeTypeLayout(id, header_ty)).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(RealExtern)), l_header.size);
    try std.testing.expectEqual(@as(u64, @alignOf(RealExtern)), l_header.alignment);
    // Padding: 3 (after a) + 7 (after c: off 9 -> 16) + 7 (trailing: off 25 -> 32) = 17 bytes.
    try std.testing.expectEqual(@as(u64, @sizeOf(RealExtern) - (1 + 4 + 1 + 8 + 1)), l_header.padding);
    try std.testing.expect(l_header.is_exact);
    try std.testing.expectEqual(TypeLayout.LayoutKind.struct_extern, l_header.layout_kind);

    // 3. Exact `packed struct`.
    const flags_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Flags").?, 0);
    const l_flags = (try ws.computeTypeLayout(id, flags_ty)).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(RealPacked)), l_flags.size);
    try std.testing.expectEqual(@as(u64, @alignOf(RealPacked)), l_flags.alignment);
    try std.testing.expectEqual(@as(u64, 0), l_flags.padding);
    try std.testing.expect(l_flags.is_exact);
    try std.testing.expectEqual(TypeLayout.LayoutKind.struct_packed, l_flags.layout_kind);

    // 4. `auto` struct alignment-sorted estimate (`is_exact = false`).
    const auto_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "AutoPair").?, 0);
    const l_auto = (try ws.computeTypeLayout(id, auto_ty)).?;
    try std.testing.expectEqual(@as(u64, 16), l_auto.size);
    try std.testing.expectEqual(@as(u64, 8), l_auto.alignment);
    try std.testing.expectEqual(@as(u64, 6), l_auto.padding);
    try std.testing.expect(!l_auto.is_exact);
    try std.testing.expectEqual(TypeLayout.LayoutKind.struct_auto, l_auto.layout_kind);

    // 5. Enums & tagged union.
    const st_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Status").?, 0);
    const l_st = (try ws.computeTypeLayout(id, st_ty)).?;
    try std.testing.expectEqual(@as(u64, 2), l_st.size);
    try std.testing.expectEqual(TypeLayout.LayoutKind.@"enum", l_st.layout_kind);

    const sm_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "SmallEnum").?, 0);
    const l_sm = (try ws.computeTypeLayout(id, sm_ty)).?;
    try std.testing.expectEqual(@as(u64, 1), l_sm.size);

    const tg_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Tagged").?, 0);
    const l_tg = (try ws.computeTypeLayout(id, tg_ty)).?;
    try std.testing.expectEqual(@as(u64, 16), l_tg.size);
    try std.testing.expectEqual(@as(u64, 8), l_tg.alignment);
    try std.testing.expectEqual(TypeLayout.LayoutKind.@"union", l_tg.layout_kind);

    // 6. Self-referential `?*Node` succeeds (NPO pointer does not recurse), direct cycle returns null.
    const node_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Node").?, 0);
    const l_node = (try ws.computeTypeLayout(id, node_ty)).?;
    try std.testing.expectEqual(@as(u64, 16), l_node.size);
    try std.testing.expectEqual(@as(u64, 8), l_node.alignment);

    const bad_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "BadCycle").?, 0);
    try std.testing.expect((try ws.computeTypeLayout(id, bad_ty)) == null);

    // 7. Nested array + NPO optionals in extern struct.
    const arr_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "ArrWrap").?, 0);
    const l_arr = (try ws.computeTypeLayout(id, arr_ty)).?;
    try std.testing.expectEqual(@as(u64, 16 + 8 + 8 + 16), l_arr.size);
    try std.testing.expectEqual(@as(u64, 8), l_arr.alignment);
    try std.testing.expect(l_arr.is_exact);
}

test "Wave 4 (#2529, #2223, #3196): Live Zig 0.17 MultiArrayList, zeroInit, zeroes, and Allocator generic binding" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const std_dir = "/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std";
    const std_root = "/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std/std.zig";
    Io.Dir.cwd().access(io, std_root, .{}) catch return;

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    try ws.setStdDir(std_dir);

    const src =
        \\const std = @import("std");
        \\pub const Profile = struct {
        \\    bio: []const u8,
        \\    score: u32,
        \\};
        \\pub const User = struct {
        \\    name: []const u8,
        \\    age: u32,
        \\    profile: Profile,
        \\};
        \\pub const Options = struct {
        \\    host: []const u8,
        \\    port: u16,
        \\};
        \\pub fn configure(opts: Options) void {
        \\    _ = opts;
        \\}
        \\pub fn demo(alloc: std.mem.Allocator) !void {
        \\    var mal: std.MultiArrayList(User) = .empty;
        \\    defer mal.deinit(alloc);
        \\    const profiles = mal.items(.profile);
        \\    _ = profiles[0].bio;
        \\    _ = mal.items(.profile)[0].score;
        \\    _ = mal.slice().items(.profile)[0].bio;
        \\    _ = mal.get(0).name;
        \\    _ = mal.pop().?.age;
        \\    const u_zero = std.mem.zeroInit(User, .{ .name = "alice", .age = 30 });
        \\    _ = u_zero.profile.bio;
        \\    const u_z = std.mem.zeroes(User);
        \\    _ = u_z.age;
        \\    const u_ptr = try alloc.create(User);
        \\    _ = u_ptr.name;
        \\    const u_slice = try alloc.alloc(User, 4);
        \\    _ = u_slice[0].age;
        \\    configure(.{ .host = "localhost", });
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/w4_live_std.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const user_scope = idx.decls[@backingInt(lookupMember(idx, .root, "User").?)].body_scope.unwrap().?;
    const opts_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Options").?)].body_scope.unwrap().?;

    for ([_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "profiles[0].bio", .member = "bio" },
        .{ .needle = "mal.items(.profile)[0].score", .member = "score" },
        .{ .needle = "mal.slice().items(.profile)[0].bio", .member = "bio" },
        .{ .needle = "mal.get(0).name", .member = "name" },
        .{ .needle = "mal.pop().?.age", .member = "age" },
        .{ .needle = "u_zero.profile.bio", .member = "bio" },
        .{ .needle = "u_z.age", .member = "age" },
        .{ .needle = "u_ptr.name", .member = "name" },
        .{ .needle = "u_slice[0].age", .member = "age" },
    }) |p| {
        const dot = std.mem.lastIndexOfScalar(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.indexOf(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("WAVE 4 LIVE STD FAILED: {s}\n", .{p.needle});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(id, sym.decl.doc_id);
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // Anonymous struct literal inside `configure(.{ .host = "localhost", })`.
    const cfg_pos: u32 = @intCast(std.mem.indexOf(u8, src, "host = \"localhost\", ").? + "host = \"localhost\", ".len);
    const cfg_ctx = (try ws.resolveExpectedStructInit(id, cfg_pos)).?;
    try std.testing.expectEqual(opts_scope, cfg_ctx.container.scope);
    try std.testing.expect(cfg_ctx.isFieldAssigned("host"));
    try std.testing.expect(!cfg_ctx.isFieldAssigned("port"));
    try std.testing.expect(cfg_ctx.in_field_name_pos);

    // Anonymous struct literal inside `std.mem.zeroInit(User, .{ .name = "alice", .age = 30 })`.
    const zi_pos: u32 = @intCast(std.mem.indexOf(u8, src, ".age = 30").?);
    const zi_ctx = (try ws.resolveExpectedStructInit(id, zi_pos)).?;
    try std.testing.expectEqual(user_scope, zi_ctx.container.scope);
    try std.testing.expect(zi_ctx.isFieldAssigned("name"));
    try std.testing.expect(zi_ctx.isFieldAssigned("age"));

    // Go-to-def on `.age` inside `std.mem.zeroInit(User, .{ ... })` jumps to `User.age`.
    const zi_age_sym = (try ws.resolveSymbolAt(id, zi_pos + 1)).?;
    try std.testing.expectEqualStrings("age", idx.decls[@backingInt(zi_age_sym.decl.decl_index)].name);
}

test "Wave 4 (#2499, #2624, #3292): error-set indexing, return set, switch context, and error.Name go-to-def" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const IoErr = error{
        \\    NotFound,
        \\    AccessDenied,
        \\};
        \\pub const ParseErr = error{
        \\    InvalidSyntax,
        \\    Overflow,
        \\};
        \\pub const AppErr = IoErr || ParseErr;
        \\pub fn run() AppErr!void {
        \\    return error.NotFound;
        \\}
        \\pub fn inferred() !void {
        \\    return error.Boom;
        \\}
        \\pub fn handle() void {
        \\    run() catch |err| switch (err) {
        \\        error.NotFound => {},
        \\        error.Overflow => {},
        \\    };
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/err_sets_w4.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // 1. Named error-set scope indexed with `.error_set` kind and `.enum_field` members.
    const io_err_decl = idx.decls[@backingInt(lookupMember(idx, .root, "IoErr").?)];
    const io_err_scope = io_err_decl.body_scope.unwrap().?;
    try std.testing.expectEqual(ScopeKind.error_set, idx.scopes[@backingInt(io_err_scope)].kind);
    try std.testing.expect(lookupMember(idx, io_err_scope, "NotFound") != null);
    try std.testing.expect(lookupMember(idx, io_err_scope, "AccessDenied") != null);

    // 2. `resolveErrorSetForReturn` inside merged `AppErr!void`.
    const ret_pos: u32 = @intCast(std.mem.indexOf(u8, src, "return error.NotFound").? + "return error.".len);
    const ret_set = (try ws.resolveErrorSetForReturn(id, ret_pos)).?;
    try std.testing.expectEqual(@as(usize, 4), ret_set.names().len);
    try std.testing.expect(ret_set.contains("NotFound"));
    try std.testing.expect(ret_set.contains("AccessDenied"));
    try std.testing.expect(ret_set.contains("InvalidSyntax"));
    try std.testing.expect(ret_set.contains("Overflow"));

    // 3. `resolveErrorSetForReturn` inside inferred `!void`.
    const inf_pos: u32 = @intCast(std.mem.indexOf(u8, src, "return error.Boom").? + "return error.".len);
    const inf_set = (try ws.resolveErrorSetForReturn(id, inf_pos)).?;
    try std.testing.expect(inf_set.contains("Boom"));

    // 4. `resolveSwitchContext` on `run() catch |err| switch (err) { ... }`.
    const sw_pos: u32 = @intCast(std.mem.indexOf(u8, src, "error.Overflow =>").?);
    const sw_ctx = (try ws.resolveSwitchContext(id, sw_pos)).?;
    try std.testing.expect(sw_ctx.is_error_set);
    try std.testing.expect(sw_ctx.isTagCovered("NotFound"));
    try std.testing.expect(sw_ctx.isTagCovered("Overflow"));
    try std.testing.expect(!sw_ctx.isTagCovered("AccessDenied"));
    try std.testing.expect(sw_ctx.error_set.contains("AccessDenied"));
    try std.testing.expect(sw_ctx.error_set.contains("InvalidSyntax"));

    // 5. Go-to-definition on `error.NotFound` in return & switch jumps to `IoErr.NotFound`.
    const ret_sym = (try ws.resolveSymbolAt(id, ret_pos)).?;
    try std.testing.expectEqualStrings("NotFound", idx.decls[@backingInt(ret_sym.decl.decl_index)].name);
    const sw_nf_pos: u32 = @intCast(std.mem.indexOf(u8, src, "error.NotFound =>").? + "error.".len);
    const sw_sym = (try ws.resolveSymbolAt(id, sw_nf_pos)).?;
    try std.testing.expectEqualStrings("NotFound", idx.decls[@backingInt(sw_sym.decl.decl_index)].name);

    // 6. Incomplete-AST mid-typing recovery (`dial() catch |err| switch (err) { error.Timeout => {}, error.| };`).
    const incomplete_src =
        \\pub const NetErr = error{ Timeout, Refused, Reset };
        \\pub fn dial() NetErr!void {
        \\    return error.Timeout;
        \\}
        \\pub fn connect() void {
        \\    dial() catch |err| switch (err) {
        \\        error.Timeout => {},
        \\        error.
        \\    };
        \\}
    ;
    const inc_id = try ws.openDocument("file:///tmp/err_incomplete_w4.zig", 1, incomplete_src);
    const inc_pos: u32 = @intCast(std.mem.indexOf(u8, incomplete_src, "        error.\n").? + "        error.".len);
    const inc_sw = (try ws.resolveSwitchContext(inc_id, inc_pos)).?;
    try std.testing.expect(inc_sw.is_error_set);
    try std.testing.expect(inc_sw.in_case_pattern);
    try std.testing.expect(inc_sw.isTagCovered("Timeout"));
    try std.testing.expect(!inc_sw.isTagCovered("Refused"));
    try std.testing.expect(inc_sw.error_set.contains("Timeout"));
    try std.testing.expect(inc_sw.error_set.contains("Refused"));
    try std.testing.expect(inc_sw.error_set.contains("Reset"));
}

test "Wave 4 (#3212, #3232): .zon indexing and @import(\"build.zig.zon\") field resolution" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const zon_src =
        \\.{
        \\    .name = .demo_pkg,
        \\    .version = "0.2.0",
        \\    .dependencies = .{
        \\        .foo = .{
        \\            .path = "libs/foo",
        \\        },
        \\    },
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = zon_src });
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const main_path = try std.fs.path.join(gpa, &.{ tmp_abs, "main.zig" });
    defer gpa.free(main_path);
    const main_uri = try Transport.pathToUri(gpa, main_path);
    defer gpa.free(main_uri);

    const main_src =
        \\const manifest = @import("build.zig.zon");
        \\pub fn info() []const u8 {
        \\    _ = manifest.version;
        \\    return manifest.dependencies.foo.path;
        \\}
    ;

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    const main_id = try ws.openDocument(main_uri, 1, main_src);

    // Resolve `manifest.version` -> `version` field in `build.zig.zon`.
    const ver_off: u32 = @intCast(std.mem.indexOf(u8, main_src, "manifest.version").? + "manifest.".len);
    const ver_sym = (try ws.resolveSymbolAt(main_id, ver_off)).?;
    const zon_doc_id = ver_sym.decl.doc_id;
    try std.testing.expect(zon_doc_id != main_id);
    const zon_idx = try ws.ensureIndex(zon_doc_id);
    try std.testing.expectEqualStrings("version", zon_idx.decls[@backingInt(ver_sym.decl.decl_index)].name);

    // Resolve nested `manifest.dependencies.foo.path` -> `path` field inside nested `.zon` scope.
    const path_off: u32 = @intCast(std.mem.indexOf(u8, main_src, "manifest.dependencies.foo.path").? + "manifest.dependencies.foo.".len);
    const path_sym = (try ws.resolveSymbolAt(main_id, path_off)).?;
    try std.testing.expectEqual(zon_doc_id, path_sym.decl.doc_id);
    try std.testing.expectEqualStrings("path", zon_idx.decls[@backingInt(path_sym.decl.decl_index)].name);

    // Verify hierarchical `.zon` scopes exist for `documentSymbols`.
    const deps_decl = zon_idx.decls[@backingInt(lookupMember(zon_idx, .root, "dependencies").?)];
    const deps_scope = deps_decl.body_scope.unwrap().?;
    const foo_decl = zon_idx.decls[@backingInt(lookupMember(zon_idx, deps_scope, "foo").?)];
    try std.testing.expect(foo_decl.body_scope != .none);
}

test "Wave 4 (#3329): Fixed-pattern Zig 0.17 SoA @typeInfo unwrapping" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Profile = struct { bio: []const u8 };
        \\pub const User = struct {
        \\    profile: Profile,
        \\    age: u32,
        \\};
        \\pub const Status = enum(u16) { ok = 0, fail = 1 };
        \\pub const MyErr = error{ Failed };
        \\pub const PtrChild = @typeInfo(*User).pointer.child;
        \\pub const OptChild = @typeInfo(?User).optional.child;
        \\pub const EuPayload = @typeInfo(MyErr!User).error_union.payload;
        \\pub const EnumTag = @typeInfo(Status).@"enum".tag_type;
        \\pub const Field0 = @typeInfo(User).@"struct".field_types[0];
        \\pub const Field1 = @typeInfo(User).@"struct".field_types[1];
        \\pub fn use(a: PtrChild, b: OptChild, c: EuPayload, f0: Field0) void {
        \\    _ = a.age;
        \\    _ = b.profile;
        \\    _ = c.age;
        \\    _ = f0.bio;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/typeinfo_w4.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    const tag_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "EnumTag").?, 0);
    try std.testing.expectEqualStrings("u16", tag_ty.primitive);

    const f1_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Field1").?, 0);
    try std.testing.expectEqualStrings("u32", f1_ty.primitive);

    for ([_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "a.age", .member = "age" },
        .{ .needle = "b.profile", .member = "profile" },
        .{ .needle = "c.age", .member = "age" },
        .{ .needle = "f0.bio", .member = "bio" },
    }) |p| {
        const dot = std.mem.lastIndexOfScalar(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.indexOf(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)).?;
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }
}

test {
    _ = layout_mod;
    _ = error_sets_mod;
    _ = comptime_eval_mod;
}

test "DX P0.2/P0.3: read-only loadFileFromDisk preserves TypeEnvId and depth-cap does not poison expr_cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.zig", .data = "pub const Item = struct { x: u32 };\n" });
    const dep_abs = try tmp.dir.realPathFileAlloc(io, "dep.zig", gpa);
    defer gpa.free(dep_abs);

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();

    const main_id = try ws.openDocument("file:///tmp/p02_main.zig", 1,
        \\pub const A = struct { v: u32 };
        \\pub fn use() void {
        \\    const a: A = .{ .v = 1 };
        \\    _ = a;
        \\}
    );
    const rev_before = ws.revision;

    // Intern a TypeEnv, then lazily load an untracked file from disk: revision & TypeEnv MUST remain intact!
    var env: TypeEnv = .{};
    env.put("T", .{ .type_val = .{ .primitive = "u32" } });
    const env_id = try ws.internTypeEnv(env);
    try std.testing.expect(env_id != .none);

    const dep_id = (try ws.loadFileFromDisk(dep_abs)).?;
    try std.testing.expect(!ws.getDoc(dep_id).is_open);
    try std.testing.expectEqual(rev_before, ws.revision);
    try std.testing.expectEqualStrings("u32", ws.lookupTypeEnvBinding(env_id, "T").?.primitive);

    // P0.3: calling resolveExprTypeWithEnv near `max_resolve_depth` must NOT poison `expr_cache` for depth 0!
    const idx = try ws.ensureIndex(main_id);
    const a_decl = lookupInScopeChain(idx, idx.scopes[idx.scopes.len - 1].parent.unwrap() orelse .root, "A") orelse
        lookupMember(idx, .root, "A").?;
    const a_node = idx.decls[@backingInt(a_decl)].init_node.unwrap().?;
    _ = try ws.resolveExprTypeWithEnv(main_id, .root, a_node, .none, max_resolve_depth - 1);
    const full_ty = try ws.resolveExprTypeWithEnv(main_id, .root, a_node, .none, 0);
    try std.testing.expect(full_ty == .container);
}

test "DX P0.5: std.meta.FieldEnum and DeclEnum resolution, completion target, and go-to-def" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const meta = struct {
        \\    pub fn FieldEnum(comptime T: type) type { _ = T; return @Enum(u8, .exhaustive, &.{}, &.{}); }
        \\    pub fn DeclEnum(comptime T: type) type { _ = T; return @Enum(u8, .exhaustive, &.{}, &.{}); }
        \\};
        \\pub const UserRecord = struct {
        \\    id: u64,
        \\    password_hash: []const u8,
        \\    pub fn greet(self: @This()) void { _ = self; }
        \\};
        \\pub const Role = struct {
        \\    role_name: []const u8,
        \\};
        \\pub fn Query(comptime Model: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        pub fn whereEq(self: Self, comptime field: meta.FieldEnum(Model), val: anytype) Self { _ = field; _ = val; return self; }
        \\        pub fn whereJoined(self: Self, comptime Other: type, comptime field: meta.FieldEnum(Other)) Self { _ = field; return self; }
        \\    };
        \\}
        \\pub fn run(q: Query(UserRecord), id: u64) void {
        \\    const f: meta.FieldEnum(UserRecord) = .id;
        \\    const d: meta.DeclEnum(UserRecord) = .greet;
        \\    _ = q.whereEq(.password_hash, "x").whereJoined(Role, .role_name);
        \\    _ = q.whereEq(.id, id);
        \\    _ = q.whereEq(.nonexistent, id);
        \\    _ = f;
        \\    _ = d;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/field_enum_dx.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const user_scope = idx.decls[@backingInt(lookupMember(idx, .root, "UserRecord").?)].body_scope.unwrap().?;
    const role_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Role").?)].body_scope.unwrap().?;

    // 1. Direct `meta.FieldEnum(UserRecord)` & `meta.DeclEnum(UserRecord)` targets.
    const f_dot: u32 = @intCast(std.mem.indexOf(u8, src, "= .id;").? + 2);
    const f_et = (try ws.resolveExpectedEnumTarget(id, f_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.field_enum, f_et.kind);
    try std.testing.expectEqual(user_scope, f_et.scope);

    const d_dot: u32 = @intCast(std.mem.indexOf(u8, src, "= .greet;").? + 2);
    const d_et = (try ws.resolveExpectedEnumTarget(id, d_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.decl_enum, d_et.kind);
    try std.testing.expectEqual(user_scope, d_et.scope);

    // 2. Generic `Query(UserRecord).whereEq(.password_hash, ...)` and `.whereJoined(Role, .role_name)`.
    const pw_dot: u32 = @intCast(std.mem.indexOf(u8, src, ".password_hash").?);
    const pw_et = (try ws.resolveExpectedEnumTarget(id, pw_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.field_enum, pw_et.kind);
    try std.testing.expectEqual(user_scope, pw_et.scope);
    const pw_sym = (try ws.resolveSymbolAt(id, pw_dot + 1)).?;
    try std.testing.expectEqual(lookupMember(idx, user_scope, "password_hash").?, pw_sym.decl.decl_index);

    const role_dot: u32 = @intCast(std.mem.indexOf(u8, src, ".role_name").?);
    const role_et = (try ws.resolveExpectedEnumTarget(id, role_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.field_enum, role_et.kind);
    try std.testing.expectEqual(role_scope, role_et.scope);
    const role_sym = (try ws.resolveSymbolAt(id, role_dot + 1)).?;
    try std.testing.expectEqual(lookupMember(idx, role_scope, "role_name").?, role_sym.decl.decl_index);

    // 3. `.id` jumps to `UserRecord.id` (NOT parameter `id`), and `.nonexistent` returns null (NOT local scope).
    const qid_dot: u32 = @intCast(std.mem.indexOf(u8, src, "whereEq(.id, id)").? + "whereEq(".len);
    const qid_sym = (try ws.resolveSymbolAt(id, qid_dot + 1)).?;
    try std.testing.expectEqual(lookupMember(idx, user_scope, "id").?, qid_sym.decl.decl_index);

    const bad_dot: u32 = @intCast(std.mem.indexOf(u8, src, ".nonexistent").?);
    try std.testing.expect((try ws.resolveSymbolAt(id, bad_dot + 1)) == null);
}

test "DX P1.2/P1.4/P2.1/P2.3: fn.return_type, spec.as, switch(@typeInfo), zeroInit scope, MAL guard, clean names & namespace layout" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const User = struct { id: u64, name: []const u8 };
        \\pub const UserRecord = struct { id: u64, name: []const u8, secret: []const u8 };
        \\pub const RichState = struct {
        \\    pub const Locals = struct { trace_id: u64 = 0 };
        \\    db_name: []const u8,
        \\};
        \\pub const PlainState = struct { db_name: []const u8 };
        \\pub const NamespaceOnly = struct {
        \\    pub fn helper() void {}
        \\};
        \\pub fn JoinHandle(comptime T: type) type {
        \\    return struct {
        \\        pub fn join(self: *@This()) T { _ = self; unreachable; }
        \\    };
        \\}
        \\pub fn ReturnType(func: anytype) type {
        \\    return if (@typeInfo(@TypeOf(func)).@"fn".return_type) |ret| ret else void;
        \\}
        \\pub fn spawnBlocking(func: anytype) !JoinHandle(ReturnType(func)) { _ = func; unreachable; }
        \\pub fn hashPw() ![]const u8 { return "h"; }
        \\pub fn verifyPw() bool { return true; }
        \\pub fn TxPayload(comptime BodyFn: type) type {
        \\    const ret = @typeInfo(BodyFn).@"fn".return_type.?;
        \\    return switch (@typeInfo(ret)) {
        \\        .error_union => |eu| eu.payload,
        \\        else => ret,
        \\    };
        \\}
        \\pub fn transact(comptime body: anytype) !TxPayload(@TypeOf(body)) { _ = body; unreachable; }
        \\pub fn txBody() !User { unreachable; }
        \\pub fn Compiled(comptime Model: type, comptime spec: anytype) type {
        \\    const SpecT = @TypeOf(spec);
        \\    const RowT: type = comptime if (@hasField(SpecT, "as")) spec.as else Model;
        \\    return struct {
        \\        pub fn optional() !?RowT { unreachable; }
        \\    };
        \\}
        \\pub fn ContextImpl(comptime State: type, comptime StateField: type, comptime LocalsT: type) type {
        \\    return struct {
        \\        pub const StateType = State;
        \\        state: StateField,
        \\        locals: LocalsT,
        \\    };
        \\}
        \\pub fn Context(comptime State: type) type {
        \\    if (State == void) return ContextImpl(void, void, void);
        \\    const LocalsT = switch (@typeInfo(State)) {
        \\        .@"struct", .@"union", .@"enum" => if (@hasDecl(State, "Locals")) State.Locals else void,
        \\        else => void,
        \\    };
        \\    return ContextImpl(State, *State, LocalsT);
        \\}
        \\pub fn Bucket(comptime T: type) type {
        \\    return struct {
        \\        pub fn items(self: @This(), comptime k: anytype) u32 { _ = self; _ = k; return 0; }
        \\    };
        \\}
        \\const QAs = Compiled(UserRecord, .{ .as = User });
        \\const QDef = Compiled(UserRecord, .{ .limit = 10 });
        \\pub fn use(ctx_rich: *Context(RichState), ctx_plain: *Context(PlainState), ctx_void: *Context(void), b: Bucket(User)) !void {
        \\    var h_task = try spawnBlocking(hashPw);
        \\    const hashed = try h_task.join();
        \\    var v_task = try spawnBlocking(verifyPw);
        \\    const verified = v_task.join();
        \\    const tx_user = try transact(txBody);
        \\    const u_as = (try QAs.optional()).?;
        \\    const u_def = (try QDef.optional()).?;
        \\    const b_res = b.items(.id);
        \\    _ = ctx_rich.state;
        \\    _ = ctx_rich.locals.trace_id;
        \\    _ = ctx_plain.locals;
        \\    _ = ctx_void.state;
        \\    _ = hashed;
        \\    _ = verified;
        \\    _ = tx_user.name;
        \\    _ = u_as.name;
        \\    _ = u_def.secret;
        \\    _ = b_res;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/dx_p1_p2.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const user_scope = idx.decls[@backingInt(lookupMember(idx, .root, "User").?)].body_scope.unwrap().?;
    const rec_scope = idx.decls[@backingInt(lookupMember(idx, .root, "UserRecord").?)].body_scope.unwrap().?;
    const rich_scope = idx.decls[@backingInt(lookupMember(idx, .root, "RichState").?)].body_scope.unwrap().?;
    const locals_scope = idx.decls[@backingInt(lookupMember(idx, rich_scope, "Locals").?)].body_scope.unwrap().?;

    // P1.2: `zio.spawnBlocking` (`![]const u8` & `bool`) + `Session.transact` (`TxPayload` -> `User`).
    const hashed_sym = (try ws.resolveSymbolAt(id, @intCast(std.mem.indexOf(u8, src, "_ = hashed;").? + 4))).?;
    try std.testing.expectEqualStrings("[]const u8", (try ws.resolveDeclType(id, hashed_sym.decl.decl_index, 0)).primitive);

    const verified_sym = (try ws.resolveSymbolAt(id, @intCast(std.mem.indexOf(u8, src, "_ = verified;").? + 4))).?;
    try std.testing.expectEqualStrings("bool", (try ws.resolveDeclType(id, verified_sym.decl.decl_index, 0)).primitive);

    const tx_name_off: u32 = @intCast(std.mem.indexOf(u8, src, "tx_user.name").? + "tx_user.".len);
    const tx_name_sym = (try ws.resolveSymbolAt(id, tx_name_off)).?;
    try std.testing.expectEqual(lookupMember(idx, user_scope, "name").?, tx_name_sym.decl.decl_index);

    // P2.1a: Anonymous struct `spec.as` projection (`QAs` -> `User`, `QDef` -> `UserRecord`).
    const u_as_off: u32 = @intCast(std.mem.indexOf(u8, src, "u_as.name").? + "u_as.".len);
    try std.testing.expectEqual(lookupMember(idx, user_scope, "name").?, (try ws.resolveSymbolAt(id, u_as_off)).?.decl.decl_index);

    const u_def_off: u32 = @intCast(std.mem.indexOf(u8, src, "u_def.secret").? + "u_def.".len);
    try std.testing.expectEqual(lookupMember(idx, rec_scope, "secret").?, (try ws.resolveSymbolAt(id, u_def_off)).?.decl.decl_index);

    // P2.1b & P0.4: `Context(RichState|PlainState|void)` via `switch (@typeInfo(State))` + env-aware hover type!
    const rich_state_off: u32 = @intCast(std.mem.indexOf(u8, src, "ctx_rich.state").? + "ctx_rich.".len);
    const rich_state_sym = (try ws.resolveSymbolAt(id, rich_state_off)).?;
    const rich_state_ty = try ws.resolveDeclTypeWithEnv(rich_state_sym.decl.doc_id, rich_state_sym.decl.decl_index, rich_state_sym.decl.env_id, 0);
    try std.testing.expectEqualStrings("*RichState", rich_state_ty.formatBrief(arena).?);

    const trace_off: u32 = @intCast(std.mem.indexOf(u8, src, "ctx_rich.locals.trace_id").? + "ctx_rich.locals.".len);
    try std.testing.expectEqual(lookupMember(idx, locals_scope, "trace_id").?, (try ws.resolveSymbolAt(id, trace_off)).?.decl.decl_index);

    const plain_locals_off: u32 = @intCast(std.mem.indexOf(u8, src, "ctx_plain.locals").? + "ctx_plain.".len);
    const plain_locals_sym = (try ws.resolveSymbolAt(id, plain_locals_off)).?;
    try std.testing.expectEqualStrings("void", (try ws.resolveDeclTypeWithEnv(plain_locals_sym.decl.doc_id, plain_locals_sym.decl.decl_index, plain_locals_sym.decl.env_id, 0)).primitive);

    const void_state_off: u32 = @intCast(std.mem.indexOf(u8, src, "ctx_void.state").? + "ctx_void.".len);
    const void_state_sym = (try ws.resolveSymbolAt(id, void_state_off)).?;
    try std.testing.expectEqualStrings("void", (try ws.resolveDeclTypeWithEnv(void_state_sym.decl.doc_id, void_state_sym.decl.decl_index, void_state_sym.decl.env_id, 0)).primitive);

    // P1.4: `zeroInit` fallback must NOT fire on `Compiled(UserRecord, .{ .| })` and `Bucket.items` must NOT be hijacked by MultiArrayList!
    const compiled_dot: u32 = @intCast(std.mem.indexOf(u8, src, ".{ .as = User }").? + 3);
    try std.testing.expect((try ws.resolveExpectedStructInit(id, compiled_dot)) == null);

    const b_res_sym = (try ws.resolveSymbolAt(id, @intCast(std.mem.indexOf(u8, src, "_ = b_res;").? + 4))).?;
    try std.testing.expectEqualStrings("u32", (try ws.resolveDeclType(id, b_res_sym.decl.decl_index, 0)).primitive);

    // P2.3: Clean display names (`mem/Allocator.zig` -> `Allocator`) & `null` layout on 0-field namespace structs.
    try std.testing.expectEqualStrings("Allocator", cleanContainerDisplayName("mem/Allocator.zig"));
    try std.testing.expectEqualStrings("Io", cleanContainerDisplayName("Io.zig"));
    const ns_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "NamespaceOnly").?, 0);
    try std.testing.expect((try ws.computeTypeLayout(id, ns_ty)) == null);

    // P2.3: `resolveTypeTarget` directly maps `ResolvedType` to its container decl.
    const ttarget = (try ws.resolveTypeTarget(rich_state_ty)).?;
    try std.testing.expectEqual(lookupMember(idx, .root, "RichState").?, ttarget.decl.decl_index);
}

test "Expected type: qualified struct annotation, nested &.{ .{ ... } } slice/array literals, enum tags, and member assignment" {
    const alloc = std.testing.allocator;
    var ws = Workspace.init(alloc, null);
    defer ws.deinit();

    const src =
        \\const ns = struct {
        \\    pub const Level = enum { err, warn, info, debug };
        \\    pub const ScopeLevel = struct {
        \\        scope: @EnumLiteral(),
        \\        level: Level,
        \\    };
        \\    pub const Options = struct {
        \\        log_level: Level = .info,
        \\        log_scope_levels: []const ScopeLevel = &.{},
        \\    };
        \\};
        \\pub const std_options: ns.Options = .{
        \\    .log_level = .info,
        \\    .log_scope_levels = &.{
        \\        .{ .scope = .zio, .level = .warn },
        \\        .{ .scope = .wing, .level = .info },
        \\    },
        \\};
        \\const ptr_sl: *const ns.ScopeLevel = &.{ .scope = .db, .level = .err };
        \\const slice_sl: []const ns.ScopeLevel = &.{ .{ .scope = .auth, .level = .info } };
        \\const enum_slice: []const ns.Level = &.{ .warn, .debug };
        \\const typed_arr = [_]ns.ScopeLevel{
        \\    .{ .scope = .jobs, .level = .debug },
        \\};
        \\fn assignMember(sl: *ns.ScopeLevel) void {
        \\    sl.level = .warn;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/expected_nested_slice.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const ns_scope = idx.decls[@backingInt(lookupMember(idx, .root, "ns").?)].body_scope.unwrap().?;
    const options_scope = idx.decls[@backingInt(lookupMember(idx, ns_scope, "Options").?)].body_scope.unwrap().?;
    const scope_level_scope = idx.decls[@backingInt(lookupMember(idx, ns_scope, "ScopeLevel").?)].body_scope.unwrap().?;
    const level_scope = idx.decls[@backingInt(lookupMember(idx, ns_scope, "Level").?)].body_scope.unwrap().?;

    // 1. Outer qualified type annotation `ns.Options = .{ .log_level = ..., .log_scope_levels = ... }`
    const log_level_off: u32 = @intCast(std.mem.indexOf(u8, src, ".log_level = .info").? + 1);
    try std.testing.expectEqual(lookupMember(idx, options_scope, "log_level").?, (try ws.resolveSymbolAt(id, log_level_off)).?.decl.decl_index);
    const log_level_val_off: u32 = @intCast(std.mem.indexOf(u8, src, ".log_level = .info").? + ".log_level = .".len);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "info").?, (try ws.resolveSymbolAt(id, log_level_val_off)).?.decl.decl_index);

    const log_scope_levels_off: u32 = @intCast(std.mem.indexOf(u8, src, ".log_scope_levels = &.{").? + 1);
    try std.testing.expectEqual(lookupMember(idx, options_scope, "log_scope_levels").?, (try ws.resolveSymbolAt(id, log_scope_levels_off)).?.decl.decl_index);
    try std.testing.expectEqual(options_scope, (try ws.resolveExpectedStructInit(id, log_scope_levels_off)).?.container.scope);

    // Slice literal `&.{` itself must NOT be misclassified as a struct init of `ScopeLevel`.
    const slice_lbrace_off: u32 = @intCast(std.mem.indexOf(u8, src, "&.{").? + 3);
    try std.testing.expect((try ws.resolveExpectedStructInit(id, slice_lbrace_off)) == null);

    // 2. Nested slice element struct literals `&.{ .{ .scope = ..., .level = .warn }, .{ .scope = ..., .level = .info } }`
    const first_elem = std.mem.indexOf(u8, src, ".{ .scope = .zio, .level = .warn }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(first_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "level").?, (try ws.resolveSymbolAt(id, @intCast(first_elem + 19))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "warn").?, (try ws.resolveSymbolAt(id, @intCast(first_elem + 28))).?.decl.decl_index);
    try std.testing.expectEqual(scope_level_scope, (try ws.resolveExpectedStructInit(id, @intCast(first_elem + 4))).?.container.scope);

    const second_elem = std.mem.indexOf(u8, src, ".{ .scope = .wing, .level = .info }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(second_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "info").?, (try ws.resolveSymbolAt(id, @intCast(second_elem + 29))).?.decl.decl_index);

    // 3. Pointer-to-struct `&.{ .scope = ..., .level = .err }` and `[]const T` annotation
    const ptr_elem = std.mem.indexOf(u8, src, "&.{ .scope = .db, .level = .err }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(ptr_elem + 5))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "err").?, (try ws.resolveSymbolAt(id, @intCast(ptr_elem + 28))).?.decl.decl_index);

    const slice_elem = std.mem.indexOf(u8, src, ".{ .scope = .auth, .level = .info }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(slice_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "info").?, (try ws.resolveSymbolAt(id, @intCast(slice_elem + 29))).?.decl.decl_index);

    // 4. Slice of enums `&.{ .warn, .debug }` and typed array `[_]ns.ScopeLevel{ .{ ... } }`
    const enum_slice_pos = std.mem.indexOf(u8, src, "&.{ .warn, .debug }").?;
    try std.testing.expectEqual(lookupMember(idx, level_scope, "warn").?, (try ws.resolveSymbolAt(id, @intCast(enum_slice_pos + 5))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "debug").?, (try ws.resolveSymbolAt(id, @intCast(enum_slice_pos + 12))).?.decl.decl_index);

    const typed_arr_elem = std.mem.indexOf(u8, src, ".{ .scope = .jobs, .level = .debug }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(typed_arr_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "debug").?, (try ws.resolveSymbolAt(id, @intCast(typed_arr_elem + 29))).?.decl.decl_index);

    // 5. Member assignment `sl.level = .warn;` (Subcase 3 must not be hijacked by Subcase 1)
    const assign_pos = std.mem.indexOf(u8, src, "sl.level = .warn;").?;
    try std.testing.expectEqual(lookupMember(idx, level_scope, "warn").?, (try ws.resolveSymbolAt(id, @intCast(assign_pos + "sl.level = .".len))).?.decl.decl_index);
}

test "Decl literals: struct/enum/union .decl and .fn(...) resolution, call site, and try .init(...)" {
    const alloc = std.testing.allocator;
    var ws = Workspace.init(alloc, null);
    defer ws.deinit();

    const src =
        \\pub const Executors = struct {
        \\    count: usize,
        \\    pub const auto: Executors = .{ .count = 0 };
        \\    pub fn exact(n: usize) Executors {
        \\        return .{ .count = n };
        \\    }
        \\    pub fn initChecked(limit: usize) !Executors {
        \\        return .{ .count = limit };
        \\    }
        \\    pub fn countValue(self: Executors) usize {
        \\        return self.count;
        \\    }
        \\};
        \\pub const Mode = union(enum) {
        \\    fast,
        \\    custom: usize,
        \\    pub fn customVal(v: usize) Mode {
        \\        return .{ .custom = v };
        \\    }
        \\};
        \\pub const falcon = struct {
        \\    pub fn defaultRuntimeOptions(executors: Executors) void {
        \\        _ = executors;
        \\    }
        \\    pub fn setMode(mode: Mode) void {
        \\        _ = mode;
        \\    }
        \\};
        \\fn run() !void {
        \\    falcon.defaultRuntimeOptions(.exact(2));
        \\    falcon.setMode(.customVal(4));
        \\    const a: Executors = .auto;
        \\    const b: Executors = try .initChecked(8);
        \\    _ = a;
        \\    _ = b;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/decl_literals.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const exec_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Executors").?)].body_scope.unwrap().?;
    const mode_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Mode").?)].body_scope.unwrap().?;

    // 1. `.exact(2)` inside `falcon.defaultRuntimeOptions(.exact(2))`
    const exact_pos = std.mem.indexOf(u8, src, ".exact(2)").?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "exact").?, (try ws.resolveSymbolAt(id, @intCast(exact_pos + 1))).?.decl.decl_index);
    const exact_cs = (try ws.resolveCallSiteAt(id, @intCast(exact_pos + ".exact(".len))).?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "exact").?, exact_cs.callee.decl_index);
    try std.testing.expectEqual(@as(u32, 0), exact_cs.active_arg);
    try std.testing.expect(!exact_cs.is_method_call);

    // 2. `.customVal(4)` on `union(enum)`
    const custom_pos = std.mem.indexOf(u8, src, ".customVal(4)").?;
    try std.testing.expectEqual(lookupMember(idx, mode_scope, "customVal").?, (try ws.resolveSymbolAt(id, @intCast(custom_pos + 1))).?.decl.decl_index);
    const custom_cs = (try ws.resolveCallSiteAt(id, @intCast(custom_pos + ".customVal(".len))).?;
    try std.testing.expectEqual(lookupMember(idx, mode_scope, "customVal").?, custom_cs.callee.decl_index);

    // 3. `.auto` const decl literal & `try .initChecked(8)`
    const auto_pos = std.mem.indexOf(u8, src, "= .auto;").?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "auto").?, (try ws.resolveSymbolAt(id, @intCast(auto_pos + 3))).?.decl.decl_index);

    const try_pos = std.mem.indexOf(u8, src, "try .initChecked(8)").?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "initChecked").?, (try ws.resolveSymbolAt(id, @intCast(try_pos + 5))).?.decl.decl_index);
    const try_cs = (try ws.resolveCallSiteAt(id, @intCast(try_pos + "try .initChecked(".len))).?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "initChecked").?, try_cs.callee.decl_index);
}
