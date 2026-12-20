//! Host-target ABI size, alignment, and padding layout computation.
//!
//! Strict acyclic module: imports ONLY `std`, `store.zig`, and `sema.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Store = @import("store.zig");
const sema = @import("sema.zig");

const DocId = Store.DocId;
const ScopeIndex = Store.ScopeIndex;
const TypeEnvId = Store.TypeEnvId;
const ContainerTarget = Store.ContainerTarget;
const ResolvedType = Store.ResolvedType;
const TypeLayout = Store.TypeLayout;

const LayoutVisited = struct {
    items: [16]ContainerTarget = undefined,
    len: usize = 0,

    fn contains(self: *const LayoutVisited, ct: ContainerTarget) bool {
        for (self.items[0..self.len]) |v| {
            if (v.doc_id == ct.doc_id and v.scope == ct.scope and v.env_id == ct.env_id) return true;
        }
        return false;
    }

    fn push(self: *LayoutVisited, ct: ContainerTarget) bool {
        if (self.len >= self.items.len or self.contains(ct)) return false;
        self.items[self.len] = ct;
        self.len += 1;
        return true;
    }

    fn pop(self: *LayoutVisited) void {
        if (self.len > 0) self.len -= 1;
    }
};

/// Computes host-target ABI size, alignment, and padding for `ty` (depth-capped, cycle-safe).
/// `extern struct` and `packed struct` produce exact sizes; `auto` structs produce alignment-sorted
/// estimates with `is_exact = false`.
pub fn computeTypeLayout(ws: *Store, ty: ResolvedType) Allocator.Error!?TypeLayout {
    var visited: LayoutVisited = .{};
    return try computeResolvedTypeLayout(ws, ty, &visited, 0);
}

fn alignForwardU64(offset: u64, alignment: u64) ?u64 {
    if (alignment <= 1) return offset;
    const rem = offset % alignment;
    return if (rem == 0) offset else std.math.add(u64, offset, alignment - rem) catch null;
}

fn intBitWidthLayout(bits: u32) ?TypeLayout {
    if (bits == 0) return .{ .size = 0, .alignment = 1, .padding = 0, .is_exact = true };
    const raw_bytes: u64 = (@as(u64, bits) + 7) / 8;
    const max_int_align: u64 = @alignOf(u128);
    if (raw_bytes <= 1) return .{ .size = 1, .alignment = 1, .padding = 0, .is_exact = true };
    if (raw_bytes <= 2) return .{ .size = 2, .alignment = 2, .padding = 0, .is_exact = true };
    if (raw_bytes <= 4) return .{ .size = 4, .alignment = 4, .padding = 0, .is_exact = true };
    if (raw_bytes <= 8) return .{ .size = 8, .alignment = 8, .padding = 0, .is_exact = true };
    if (raw_bytes <= 16) return .{ .size = 16, .alignment = max_int_align, .padding = 0, .is_exact = true };
    const aligned_size = alignForwardU64(raw_bytes, max_int_align) orelse return null;
    return .{ .size = aligned_size, .alignment = max_int_align, .padding = 0, .is_exact = true };
}

fn computePrimitiveTextLayout(raw_in: []const u8, depth: u8) ?TypeLayout {
    if (depth >= 16) return null;
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len == 0) return null;

    // Optional primitive/pointer/slice (`?*T`, `?[*]T`, `?[]T`, `?u32`, `?void`).
    if (raw[0] == '?') {
        const inner = std.mem.trimStart(u8, raw[1..], " ");
        if (inner.len == 0) return null;
        if (isNonAllowzeroPointerText(inner)) {
            return .{ .size = @sizeOf(usize), .alignment = @alignOf(usize), .padding = 0, .is_exact = true };
        }
        if (isNonAllowzeroSliceText(inner)) {
            return .{ .size = 2 * @sizeOf(usize), .alignment = @alignOf(usize), .padding = 0, .is_exact = true };
        }
        const child = computePrimitiveTextLayout(inner, depth + 1) orelse return null;
        return optionalLayoutFromChild(child, false);
    }

    // Slice (`[]T`, `[:0]T`) vs array (`[N]T`) vs many/C pointer (`[*]T`, `[*c]T`).
    if (raw[0] == '[') {
        const rb = std.mem.findScalar(u8, raw, ']') orelse return null;
        const inside = raw[1..rb];
        if (inside.len == 0 or inside[0] == ':') {
            return .{ .size = 2 * @sizeOf(usize), .alignment = @alignOf(usize), .padding = 0, .is_exact = true };
        }
        if (inside[0] == '*') {
            return .{ .size = @sizeOf(usize), .alignment = @alignOf(usize), .padding = 0, .is_exact = true };
        }
        const count_slice = if (std.mem.findScalar(u8, inside, ':')) |c| inside[0..c] else inside;
        const has_sentinel = std.mem.findScalar(u8, inside, ':') != null;
        const base_count = std.fmt.parseInt(u64, std.mem.trim(u8, count_slice, " "), 0) catch return null;
        const count = std.math.add(u64, base_count, if (has_sentinel) @as(u64, 1) else 0) catch return null;
        const elem_str = Store.stripTypeQualifiers(raw[rb + 1 ..]);
        const elem = computePrimitiveTextLayout(elem_str, depth + 1) orelse return null;
        return .{
            .size = std.math.mul(u64, count, elem.size) catch return null,
            .alignment = elem.alignment,
            .padding = std.math.mul(u64, count, elem.padding) catch return null,
            .is_exact = elem.is_exact,
        };
    }

    // Single-item pointer (`*T`, `*const T`).
    if (raw[0] == '*') {
        return .{ .size = @sizeOf(usize), .alignment = @alignOf(usize), .padding = 0, .is_exact = true };
    }

    // Named primitives.
    if (std.mem.eql(u8, raw, "void") or std.mem.eql(u8, raw, "noreturn")) {
        return .{ .size = 0, .alignment = 1, .padding = 0, .is_exact = true };
    }
    if (std.mem.eql(u8, raw, "bool")) {
        return .{ .size = 1, .alignment = 1, .padding = 0, .is_exact = true };
    }
    if (std.mem.eql(u8, raw, "usize") or std.mem.eql(u8, raw, "isize")) {
        return .{ .size = @sizeOf(usize), .alignment = @alignOf(usize), .padding = 0, .is_exact = true };
    }
    if (std.mem.eql(u8, raw, "anyerror")) {
        return .{ .size = @sizeOf(anyerror), .alignment = @alignOf(anyerror), .padding = 0, .is_exact = true };
    }
    if (std.mem.eql(u8, raw, "f16")) return .{ .size = @sizeOf(f16), .alignment = @alignOf(f16), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "f32")) return .{ .size = @sizeOf(f32), .alignment = @alignOf(f32), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "f64")) return .{ .size = @sizeOf(f64), .alignment = @alignOf(f64), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "f80")) return .{ .size = @sizeOf(f80), .alignment = @alignOf(f80), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "f128")) return .{ .size = @sizeOf(f128), .alignment = @alignOf(f128), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "c_char")) return .{ .size = @sizeOf(c_char), .alignment = @alignOf(c_char), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "c_short") or std.mem.eql(u8, raw, "c_ushort")) return .{ .size = @sizeOf(c_short), .alignment = @alignOf(c_short), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "c_int") or std.mem.eql(u8, raw, "c_uint")) return .{ .size = @sizeOf(c_int), .alignment = @alignOf(c_int), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "c_long") or std.mem.eql(u8, raw, "c_ulong")) return .{ .size = @sizeOf(c_long), .alignment = @alignOf(c_long), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "c_longlong") or std.mem.eql(u8, raw, "c_ulonglong")) return .{ .size = @sizeOf(c_longlong), .alignment = @alignOf(c_longlong), .padding = 0, .is_exact = true };
    if (std.mem.eql(u8, raw, "c_longdouble")) return .{ .size = @sizeOf(c_longdouble), .alignment = @alignOf(c_longdouble), .padding = 0, .is_exact = true };

    // Arbitrary bit-width integers `u0..u65535`, `i1..i65535` (Zig 0.17 removed `i0`).
    if (raw.len >= 2 and (raw[0] == 'u' or raw[0] == 'i')) {
        const bits = std.fmt.parseInt(u32, raw[1..], 10) catch return null;
        if (raw[0] == 'i' and bits == 0) return null;
        if (bits <= 65535) return intBitWidthLayout(bits);
    }
    return null;
}

fn isNonAllowzeroPointerText(raw: []const u8) bool {
    if (std.mem.find(u8, raw, "allowzero") != null) return false;
    if (raw.len >= 2 and raw[0] == '*') return true;
    if (std.mem.startsWith(u8, raw, "[*]") or std.mem.startsWith(u8, raw, "[*:")) return true;
    return false;
}

fn isNonAllowzeroSliceText(raw: []const u8) bool {
    if (std.mem.find(u8, raw, "allowzero") != null) return false;
    return std.mem.startsWith(u8, raw, "[]") or std.mem.startsWith(u8, raw, "[:");
}

fn optionalLayoutFromChild(child: TypeLayout, is_npo: bool) ?TypeLayout {
    if (is_npo) {
        return .{ .size = child.size, .alignment = child.alignment, .padding = 0, .is_exact = true };
    }
    if (child.size == 0) {
        return .{ .size = 1, .alignment = 1, .padding = 0, .is_exact = child.is_exact };
    }
    const unaligned = std.math.add(u64, child.size, 1) catch return null;
    const size = alignForwardU64(unaligned, child.alignment) orelse return null;
    const padding = std.math.add(u64, child.padding, size - unaligned) catch return null;
    return .{
        .size = size,
        .alignment = child.alignment,
        .padding = padding,
        .is_exact = child.is_exact,
    };
}

fn twoFieldAlignedLayout(size_a: u64, align_a: u64, pad_a: u64, size_b: u64, align_b: u64) ?TypeLayout {
    const alignment = @max(align_a, align_b);
    const first_size = if (align_a >= align_b) size_a else size_b;
    const second_size = if (align_a >= align_b) size_b else size_a;
    const second_align = @min(align_a, align_b);
    const second_off = alignForwardU64(first_size, second_align) orelse return null;
    const unaligned_total = std.math.add(u64, second_off, second_size) catch return null;
    const total = alignForwardU64(unaligned_total, alignment) orelse return null;
    const payload_sum = std.math.add(u64, first_size, second_size) catch return null;
    const padding = std.math.add(u64, pad_a, total - payload_sum) catch return null;
    return .{
        .size = total,
        .alignment = alignment,
        .padding = padding,
        .is_exact = false,
    };
}

fn errorUnionLayoutFromChild(child: TypeLayout) ?TypeLayout {
    const err_size: u64 = @sizeOf(anyerror);
    const err_align: u64 = @alignOf(anyerror);
    if (child.size == 0) {
        return .{ .size = err_size, .alignment = err_align, .padding = 0, .is_exact = child.is_exact };
    }
    return twoFieldAlignedLayout(child.size, child.alignment, child.padding, err_size, err_align);
}

fn isNpoEligibleType(ty: ResolvedType) bool {
    return switch (ty) {
        .modified => |m| m.mods_len > 0 and m.top() == .ptr and
            (m.top().ptr.kind == .single or m.top().ptr.kind == .many),
        .primitive => |p| (p.len > 1 and p[0] == '*' and !std.mem.startsWith(u8, p, "*allowzero")) or
            (std.mem.startsWith(u8, p, "[*]") and !std.mem.startsWith(u8, p, "[*]allowzero")),
        else => false,
    };
}

fn computeResolvedTypeLayout(
    ws: *Store,
    ty: ResolvedType,
    visited: *LayoutVisited,
    depth: u8,
) Allocator.Error!?TypeLayout {
    if (depth >= 16) return null;
    switch (ty) {
        .unknown, .function, .field_enum_of, .decl_enum_of => return null,
        .primitive => |p| return computePrimitiveTextLayout(p, depth),
        .modified => |m| {
            if (m.mods_len == 0) return null;
            switch (m.top()) {
                .ptr => |p| {
                    const is_slice = (p.kind == .slice);
                    return .{
                        .size = if (is_slice) 2 * @sizeOf(usize) else @sizeOf(usize),
                        .alignment = @alignOf(usize),
                        .padding = 0,
                        .is_exact = true,
                    };
                },
                .array => |maybe_len| {
                    const len: u64 = maybe_len orelse return null;
                    const inner = m.pop();
                    const child = (try computeResolvedTypeLayout(ws, inner, visited, depth + 1)) orelse return null;
                    if (len == 0 or child.size == 0) {
                        return .{
                            .size = 0,
                            .alignment = child.alignment,
                            .padding = 0,
                            .is_exact = child.is_exact,
                        };
                    }
                    const stride = alignForwardU64(child.size, child.alignment) orelse return null;
                    const total_size = std.math.mul(u64, stride, len) catch return null;
                    const elem_pad = std.math.add(u64, stride - child.size, child.padding) catch return null;
                    const total_pad = std.math.mul(u64, elem_pad, len) catch return null;
                    return .{
                        .size = total_size,
                        .alignment = child.alignment,
                        .padding = total_pad,
                        .is_exact = child.is_exact,
                    };
                },
                .optional => {
                    const inner = m.pop();
                    const child = (try computeResolvedTypeLayout(ws, inner, visited, depth + 1)) orelse return null;
                    return optionalLayoutFromChild(child, isNpoEligibleType(inner));
                },
                .error_union => {
                    const inner = m.pop();
                    const child = (try computeResolvedTypeLayout(ws, inner, visited, depth + 1)) orelse return null;
                    return errorUnionLayoutFromChild(child);
                },
            }
        },
        .container => |c| {
            return try computeContainerLayout(ws, .{
                .doc_id = c.doc_id,
                .scope = c.scope,
                .env_id = c.env_id,
            }, visited, depth + 1);
        },
    }
}

fn computeNodeLayout(
    ws: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    visited: *LayoutVisited,
    depth: u8,
) Allocator.Error!?TypeLayout {
    if (depth >= 16) return null;
    const tree = try ws.ensureAst(doc_id);
    const tag = tree.nodeTag(node);

    switch (tag) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const pt = tree.fullPtrType(node) orelse return null;
            const is_slice = pt.size == .slice;
            if (pt.size == .one) {
                if (try computeNodeLayout(ws, doc_id, scope, env_id, pt.ast.child_type, visited, depth + 1)) |cl| {
                    if (cl.size == 0) {
                        return .{ .size = 0, .alignment = 1, .padding = 0, .is_exact = cl.is_exact };
                    }
                }
            }
            return .{
                .size = if (is_slice) 2 * @sizeOf(usize) else @sizeOf(usize),
                .alignment = @alignOf(usize),
                .padding = 0,
                .is_exact = true,
            };
        },
        .array_type, .array_type_sentinel => {
            const at = tree.fullArrayType(node) orelse return null;
            var budget: u32 = 32;
            const count_val = try sema.evalComptimeValue(ws, doc_id, scope, env_id, at.ast.elem_count, depth + 1, &budget);
            if (count_val != .int_val or count_val.int_val < 0) return null;
            const count: u64 = @as(u64, @intCast(count_val.int_val)) + @as(u64, if (at.ast.sentinel != .none) 1 else 0);
            const elem = (try computeNodeLayout(ws, doc_id, scope, env_id, at.ast.elem_type, visited, depth + 1)) orelse return null;
            return .{
                .size = std.math.mul(u64, count, elem.size) catch return null,
                .alignment = elem.alignment,
                .padding = std.math.mul(u64, count, elem.padding) catch return null,
                .is_exact = elem.is_exact,
            };
        },
        .optional_type => {
            const child_node = tree.nodeData(node).node;
            if (tree.fullPtrType(child_node)) |pt| {
                const is_npo = pt.allowzero_token == null and pt.size != .c;
                const child_layout: TypeLayout = .{
                    .size = if (pt.size == .slice) 2 * @sizeOf(usize) else @sizeOf(usize),
                    .alignment = @alignOf(usize),
                    .padding = 0,
                    .is_exact = true,
                };
                return optionalLayoutFromChild(child_layout, is_npo);
            }
            const child = (try computeNodeLayout(ws, doc_id, scope, env_id, child_node, visited, depth + 1)) orelse return null;
            return optionalLayoutFromChild(child, false);
        },
        .grouped_expression => {
            return try computeNodeLayout(ws, doc_id, scope, env_id, tree.nodeData(node).node_and_token[0], visited, depth + 1);
        },
        else => {},
    }

    const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, node, env_id, depth + 1);
    return try computeResolvedTypeLayout(ws, ty, visited, depth + 1);
}

fn primitivePackedBitWidth(name: []const u8) ?u32 {
    if (std.mem.eql(u8, name, "bool")) return 1;
    if (std.mem.eql(u8, name, "void")) return 0;
    if (std.mem.eql(u8, name, "usize") or std.mem.eql(u8, name, "isize")) return @bitSizeOf(usize);
    if (std.mem.eql(u8, name, "f16")) return 16;
    if (std.mem.eql(u8, name, "f32")) return 32;
    if (std.mem.eql(u8, name, "f64")) return 64;
    if (std.mem.eql(u8, name, "f128")) return 128;
    if (name.len >= 2 and (name[0] == 'u' or name[0] == 'i')) {
        const bits = std.fmt.parseInt(u32, name[1..], 10) catch return null;
        if (name[0] == 'i' and bits == 0) return null;
        if (bits <= 65535) return bits;
    }
    return null;
}

fn computePackedBitWidth(
    ws: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    visited: *LayoutVisited,
    depth: u8,
) Allocator.Error!?u32 {
    if (depth >= 16) return null;
    const tree = try ws.ensureAst(doc_id);
    switch (tree.nodeTag(node)) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const pt = tree.fullPtrType(node) orelse return null;
            return if (pt.size == .slice) null else @bitSizeOf(usize);
        },
        .identifier => {
            if (primitivePackedBitWidth(tree.tokenSlice(tree.nodeMainToken(node)))) |bw| return bw;
        },
        else => {},
    }
    const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, node, env_id, depth + 1);
    switch (ty) {
        .primitive => |p| return primitivePackedBitWidth(p),
        .container => |c| {
            const ct: ContainerTarget = .{ .doc_id = c.doc_id, .scope = c.scope, .env_id = c.env_id };
            if (!visited.push(ct)) return null;
            defer visited.pop();
            const tidx = try ws.ensureIndex(ct.doc_id);
            const ttree = try ws.ensureAst(ct.doc_id);
            const sc = tidx.scopes[@backingInt(ct.scope)];
            const cnode = sc.node.unwrap() orelse return null;
            var cbuf: [2]Ast.Node.Index = undefined;
            const cd = ttree.fullContainerDecl(&cbuf, cnode) orelse return null;
            if (sc.kind == .container_enum) {
                if (cd.ast.arg.unwrap()) |arg_n| {
                    const pscope = sc.parent.unwrap() orelse .root;
                    return try computePackedBitWidth(ws, ct.doc_id, pscope, ct.env_id, arg_n, visited, depth + 1);
                }
                return null;
            }
            if (sc.kind == .container_struct) {
                const is_packed = if (cd.layout_token) |lt| ttree.tokenTag(lt) == .keyword_packed else false;
                if (!is_packed) return null;
                if (cd.ast.arg.unwrap()) |arg_n| {
                    const pscope = sc.parent.unwrap() orelse .root;
                    return try computePackedBitWidth(ws, ct.doc_id, pscope, ct.env_id, arg_n, visited, depth + 1);
                }
                var sum: u32 = 0;
                for (tidx.decls[sc.decls_start..][0..sc.decls_len]) |d| {
                    if (d.kind != .container_field) continue;
                    const tn = d.type_node.unwrap() orelse return null;
                    const fw = (try computePackedBitWidth(ws, ct.doc_id, ct.scope, ct.env_id, tn, visited, depth + 1)) orelse return null;
                    sum = std.math.add(u32, sum, fw) catch return null;
                }
                return sum;
            }
            return null;
        },
        else => return null,
    }
}

fn enumTagLayoutFromCount(field_count: usize, is_exact: bool) TypeLayout {
    if (field_count <= 1) return .{ .size = 0, .alignment = 1, .padding = 0, .is_exact = is_exact };
    if (field_count <= 256) return .{ .size = 1, .alignment = 1, .padding = 0, .is_exact = is_exact };
    if (field_count <= 65536) return .{ .size = 2, .alignment = 2, .padding = 0, .is_exact = is_exact };
    return .{ .size = 4, .alignment = 4, .padding = 0, .is_exact = is_exact };
}

fn computeContainerLayout(
    ws: *Store,
    ct: ContainerTarget,
    visited: *LayoutVisited,
    depth: u8,
) Allocator.Error!?TypeLayout {
    if (depth >= 16) return null;
    if (!visited.push(ct)) return null;
    defer visited.pop();

    const tree = try ws.ensureAst(ct.doc_id);
    const index = try ws.ensureIndex(ct.doc_id);
    const sc = index.scopes[@backingInt(ct.scope)];
    const decls = index.decls[sc.decls_start..][0..sc.decls_len];

    switch (sc.kind) {
        .container_opaque, .function, .block, .test_decl => return null,
        .error_set => return .{
            .size = @sizeOf(anyerror),
            .alignment = @alignOf(anyerror),
            .padding = 0,
            .is_exact = true,
        },
        .container_enum => {
            const cnode = sc.node.unwrap() orelse return null;
            var cbuf: [2]Ast.Node.Index = undefined;
            const cd = tree.fullContainerDecl(&cbuf, cnode) orelse return null;
            if (cd.ast.arg.unwrap()) |arg_node| {
                const pscope = sc.parent.unwrap() orelse .root;
                return try computeNodeLayout(ws, ct.doc_id, pscope, ct.env_id, arg_node, visited, depth + 1);
            }
            var field_count: usize = 0;
            for (decls) |d| {
                if (d.kind == .enum_field) field_count += 1;
            }
            return enumTagLayoutFromCount(field_count, true);
        },
        .container_struct, .file_root => {
            var is_extern = false;
            var is_packed = false;
            var explicit_backing: ?Ast.Node.Index = null;
            if (sc.kind == .container_struct) {
                if (sc.node.unwrap()) |cnode| {
                    var cbuf: [2]Ast.Node.Index = undefined;
                    if (tree.fullContainerDecl(&cbuf, cnode)) |cd| {
                        if (cd.layout_token) |lt| {
                            is_extern = tree.tokenTag(lt) == .keyword_extern;
                            is_packed = tree.tokenTag(lt) == .keyword_packed;
                        }
                        explicit_backing = cd.ast.arg.unwrap();
                    }
                }
            }

            if (is_packed) {
                if (explicit_backing) |arg_n| {
                    const pscope = sc.parent.unwrap() orelse .root;
                    return try computeNodeLayout(ws, ct.doc_id, pscope, ct.env_id, arg_n, visited, depth + 1);
                }
                var total_bits: u32 = 0;
                for (decls) |d| {
                    if (d.kind != .container_field) continue;
                    const tn = d.type_node.unwrap() orelse return null;
                    const bw = (try computePackedBitWidth(ws, ct.doc_id, ct.scope, ct.env_id, tn, visited, depth + 1)) orelse return null;
                    total_bits = std.math.add(u32, total_bits, bw) catch return null;
                }
                return intBitWidthLayout(total_bits);
            }

            const FieldMetric = struct {
                size: u64,
                alignment: u64,
                padding: u64,
            };
            var fields_buf: [128]FieldMetric = undefined;
            var fields_len: usize = 0;
            var non_field_decls: usize = 0;
            var all_exact = true;

            for (decls) |d| {
                if (d.kind != .container_field) {
                    if (d.kind != .test_block) non_field_decls += 1;
                    continue;
                }
                var explicit_align: u64 = 1;
                if (tree.fullContainerField(d.node)) |cf| {
                    if (cf.comptime_token != null) continue;
                    if (cf.ast.align_expr.unwrap()) |ae| {
                        var budget: u32 = 32;
                        const av = try sema.evalComptimeValue(ws, ct.doc_id, ct.scope, ct.env_id, ae, depth + 1, &budget);
                        if (av == .int_val and av.int_val > 0) {
                            const ualign: u64 = @intCast(av.int_val);
                            if (!std.math.isPowerOfTwo(ualign)) return null;
                            explicit_align = ualign;
                        }
                    }
                }
                const tn = d.type_node.unwrap() orelse return null;
                const fl = (try computeNodeLayout(ws, ct.doc_id, ct.scope, ct.env_id, tn, visited, depth + 1)) orelse return null;
                if (!fl.is_exact) all_exact = false;
                if (fields_len >= fields_buf.len) return null;
                fields_buf[fields_len] = .{
                    .size = fl.size,
                    .alignment = @max(fl.alignment, explicit_align),
                    .padding = fl.padding,
                };
                fields_len += 1;
            }

            if (fields_len == 0) {
                // Pure namespace containers (0 fields + >0 decls like `Db`, `Users`, or file module roots)
                // should not emit noisy `*Layout*: size = 0, align = 1` tooltips.
                if (non_field_decls > 0 or sc.kind == .file_root) return null;
                return .{
                    .size = 0,
                    .alignment = 1,
                    .padding = 0,
                    .is_exact = true,
                };
            }

            // For `auto` structs, sort descending by alignment (ties by descending size)
            // matching Zig's compiler auto-layout heuristic (`is_exact = false`).
            if (!is_extern) {
                const slice = fields_buf[0..fields_len];
                var i: usize = 1;
                while (i < slice.len) : (i += 1) {
                    const key = slice[i];
                    var j: usize = i;
                    while (j > 0 and (slice[j - 1].alignment < key.alignment or
                        (slice[j - 1].alignment == key.alignment and slice[j - 1].size < key.size))) : (j -= 1)
                    {
                        slice[j] = slice[j - 1];
                    }
                    slice[j] = key;
                }
            }

            var offset: u64 = 0;
            var max_align: u64 = 1;
            var total_padding: u64 = 0;
            for (fields_buf[0..fields_len]) |f| {
                const aligned_off = alignForwardU64(offset, f.alignment) orelse return null;
                const field_pad = std.math.add(u64, aligned_off - offset, f.padding) catch return null;
                total_padding = std.math.add(u64, total_padding, field_pad) catch return null;
                offset = std.math.add(u64, aligned_off, f.size) catch return null;
                if (f.alignment > max_align) max_align = f.alignment;
            }
            const final_size = alignForwardU64(offset, max_align) orelse return null;
            total_padding = std.math.add(u64, total_padding, final_size - offset) catch return null;

            return .{
                .size = final_size,
                .alignment = max_align,
                .padding = total_padding,
                .is_exact = is_extern and all_exact,
            };
        },
        .container_union => {
            const cnode = sc.node.unwrap() orelse return null;
            var cbuf: [2]Ast.Node.Index = undefined;
            const cd = tree.fullContainerDecl(&cbuf, cnode) orelse return null;
            const is_extern = if (cd.layout_token) |lt| tree.tokenTag(lt) == .keyword_extern else false;
            const is_packed = if (cd.layout_token) |lt| tree.tokenTag(lt) == .keyword_packed else false;
            if (is_packed) {
                if (cd.ast.arg.unwrap()) |backing_node| {
                    const pscope = sc.parent.unwrap() orelse .root;
                    if (try computeNodeLayout(ws, ct.doc_id, pscope, ct.env_id, backing_node, visited, depth + 1)) |bl| {
                        return bl;
                    }
                }
                var max_bits: u32 = 0;
                for (decls) |d| {
                    if (d.kind != .container_field) continue;
                    const tn = d.type_node.unwrap() orelse return null;
                    const bw = (try computePackedBitWidth(ws, ct.doc_id, ct.scope, ct.env_id, tn, visited, depth + 1)) orelse return null;
                    if (bw > max_bits) max_bits = bw;
                }
                return intBitWidthLayout(max_bits);
            }

            const ctag = tree.nodeTag(cnode);
            const is_tagged = cd.ast.arg != .none or switch (ctag) {
                .tagged_union,
                .tagged_union_trailing,
                .tagged_union_two,
                .tagged_union_two_trailing,
                .tagged_union_enum_tag,
                .tagged_union_enum_tag_trailing,
                => true,
                else => false,
            };

            var max_payload_size: u64 = 0;
            var max_payload_align: u64 = 1;
            var field_count: usize = 0;
            var all_exact = true;

            for (decls) |d| {
                if (d.kind != .container_field and d.kind != .enum_field) continue;
                field_count += 1;
                if (d.type_node.unwrap()) |tn| {
                    const fl = (try computeNodeLayout(ws, ct.doc_id, ct.scope, ct.env_id, tn, visited, depth + 1)) orelse return null;
                    if (!fl.is_exact) all_exact = false;
                    if (fl.size > max_payload_size) max_payload_size = fl.size;
                    if (fl.alignment > max_payload_align) max_payload_align = fl.alignment;
                }
            }

            if (!is_tagged) {
                const size = alignForwardU64(max_payload_size, max_payload_align) orelse return null;
                return .{
                    .size = size,
                    .alignment = max_payload_align,
                    .padding = size - max_payload_size,
                    .is_exact = is_extern and all_exact,
                };
            }

            const tag_layout: TypeLayout = if (cd.ast.arg.unwrap()) |tag_node| blk: {
                const pscope = sc.parent.unwrap() orelse .root;
                break :blk (try computeNodeLayout(ws, ct.doc_id, pscope, ct.env_id, tag_node, visited, depth + 1)) orelse
                    enumTagLayoutFromCount(field_count, false);
            } else enumTagLayoutFromCount(field_count, false);

            return twoFieldAlignedLayout(max_payload_size, max_payload_align, 0, tag_layout.size, tag_layout.alignment);
        },
    }
}

test "layout: error_union, allowzero disables NPO, zero-sized types, extern union, sentinel arrays, and overflow guards" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();

    const src =
        \\pub const opt_az_ptr: ?*allowzero u32 = null;
        \\pub const zst_void: void = {};
        \\pub const zst_u0: u0 = 0;
        \\pub const opt_void: ?void = null;
        \\pub const ExtU = extern union { a: u8, b: u64 };
        \\pub const sent_arr: [4:0]u8 = .{ 1, 2, 3, 4 };
        \\pub fn Box(comptime T: type) type {
        \\    return extern struct { inner: T };
        \\}
        \\pub const Nested = Box(Box(u32));
    ;
    const id = try store.openDocument("file:///tmp/layout_edges.zig", 1, src);
    const idx = try store.ensureIndex(id);

    // ModifiedType `.error_union` layout (`!u32` and `!void`).
    const err_u32_l = (try computeTypeLayout(&store, (Store.ResolvedType{ .primitive = "u32" }).wrapErrorUnion())).?;
    try std.testing.expect(err_u32_l.size >= 8);
    try std.testing.expectEqual(@as(u64, 4), err_u32_l.alignment);

    const err_void_l = (try computeTypeLayout(&store, (Store.ResolvedType{ .primitive = "void" }).wrapErrorUnion())).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(anyerror)), err_void_l.size);

    // `?*allowzero u32` disables NPO (size > @sizeOf(usize)).
    const opt_az_l = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "opt_az_ptr").?, 0))).?;
    try std.testing.expect(opt_az_l.size > @sizeOf(usize));

    // Zero-sized types (`void`, `u0`) have size 0, while `?void` needs a 1-byte presence tag.
    const void_l = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "zst_void").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 0), void_l.size);
    const u0_l = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "zst_u0").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 0), u0_l.size);
    const opt_void_l = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "opt_void").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 1), opt_void_l.size);

    // `extern union { a: u8, b: u64 }` has exact size 8, align 8.
    const ext_u_l = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "ExtU").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 8), ext_u_l.size);
    try std.testing.expectEqual(@as(u64, 8), ext_u_l.alignment);

    // Sentinel array `[4:0]u8` occupies 5 bytes, and nested generic `Box(Box(u32))` is not falsely rejected as a cycle.
    const sent_l = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "sent_arr").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 5), sent_l.size);
    const nested_l = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "Nested").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 4), nested_l.size);
    try std.testing.expectEqual(@as(u64, 4), nested_l.alignment);

    // Deeply nested primitive text and u64 sentinel overflow return null safely.
    try std.testing.expectEqual(@as(?TypeLayout, null), try computeTypeLayout(&store, .{ .primitive = "????????????????????????u8" }));
    try std.testing.expectEqual(@as(?TypeLayout, null), try computeTypeLayout(&store, .{ .primitive = "[18446744073709551615:0]u8" }));
}

test "layout: exact extern/packed, NPO optionals, auto estimate, packed union(T), namespace null, and cycle safety" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();

    const RealExtern = extern struct { a: u8, b: u32, c: u8, d: u64, e: u8 };
    const RealPacked = packed struct { a: u3, b: u5, c: u16 };

    const src =
        \\pub const Header = extern struct { a: u8, b: u32, c: u8, d: u64, e: u8 };
        \\pub const Flags = packed struct { a: u3, b: u5, c: u16 };
        \\pub const AutoPair = struct { tag: u8, val: u64, flag: u8 };
        \\pub const Status = enum(u16) { ok = 0, err = 1 };
        \\pub const SmallEnum = enum { a, b, c };
        \\pub const Node = struct { val: u64, next: ?*Node };
        \\pub const BadCycle = struct { self_val: BadCycle };
        \\pub const Tagged = union(enum) { int: u64, flag: bool };
        \\pub const PackedReg = packed union(u16) { raw: u16, bits: packed struct(u16) { lo: u8, hi: u8 } };
        \\pub const NamespaceOnly = struct { pub fn helper() void {} };
        \\pub const ArrWrap = extern struct { buf: [4]u32, opt_u32: ?u32, opt_ptr: ?*u8, opt_slice: ?[]const u8 };
        \\pub const arr4: [4]u64 = undefined;
    ;

    const id = try store.openDocument("file:///tmp/layout_full.zig", 1, src);
    const idx = try store.ensureIndex(id);

    // 1. Primitives & NPO optionals.
    const l_u24 = (try computeTypeLayout(&store, .{ .primitive = "u24" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(u24)), l_u24.size);
    try std.testing.expectEqual(@as(u64, @alignOf(u24)), l_u24.alignment);
    try std.testing.expect(l_u24.is_exact);

    const l_opt_ptr = (try computeTypeLayout(&store, .{ .primitive = "?*u8" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?*u8)), l_opt_ptr.size);
    try std.testing.expectEqual(@as(u64, 0), l_opt_ptr.padding);

    const l_opt_slice = (try computeTypeLayout(&store, .{ .primitive = "?[]const u8" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?[]const u8)), l_opt_slice.size);
    try std.testing.expectEqual(@as(u64, 0), l_opt_slice.padding);

    const l_opt_u32 = (try computeTypeLayout(&store, .{ .primitive = "?u32" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?u32)), l_opt_u32.size);
    try std.testing.expectEqual(@as(u64, @alignOf(?u32)), l_opt_u32.alignment);
    try std.testing.expectEqual(@as(u64, 3), l_opt_u32.padding);

    // 2. Exact `extern struct` & `packed struct` verified against Zig compiler `@sizeOf`/`@alignOf`.
    const l_header = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "Header").?, 0))).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(RealExtern)), l_header.size);
    try std.testing.expectEqual(@as(u64, @alignOf(RealExtern)), l_header.alignment);
    try std.testing.expectEqual(@as(u64, @sizeOf(RealExtern) - (1 + 4 + 1 + 8 + 1)), l_header.padding);
    try std.testing.expect(l_header.is_exact);

    const l_flags = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "Flags").?, 0))).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(RealPacked)), l_flags.size);
    try std.testing.expectEqual(@as(u64, @alignOf(RealPacked)), l_flags.alignment);
    try std.testing.expectEqual(@as(u64, 0), l_flags.padding);
    try std.testing.expect(l_flags.is_exact);

    // 3. `auto` struct alignment-sorted estimate (`is_exact = false`).
    const l_auto = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "AutoPair").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 16), l_auto.size);
    try std.testing.expectEqual(@as(u64, 8), l_auto.alignment);
    try std.testing.expectEqual(@as(u64, 6), l_auto.padding);
    try std.testing.expect(!l_auto.is_exact);

    // 4. Enums, tagged union, packed union(u16), and `[4]u64` array.
    const l_st = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "Status").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 2), l_st.size);

    const l_sm = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "SmallEnum").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 1), l_sm.size);

    const l_tg = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "Tagged").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 16), l_tg.size);
    try std.testing.expectEqual(@as(u64, 8), l_tg.alignment);

    const l_reg = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "PackedReg").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 2), l_reg.size);
    try std.testing.expectEqual(@as(u64, 2), l_reg.alignment);

    const l_arr4 = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "arr4").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 32), l_arr4.size);
    try std.testing.expectEqual(@as(u64, 8), l_arr4.alignment);

    // 5. Self-referential `?*Node` succeeds, direct cycle & 0-field namespace struct return null.
    const l_node = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "Node").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 16), l_node.size);
    try std.testing.expectEqual(@as(u64, 8), l_node.alignment);

    try std.testing.expect((try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "BadCycle").?, 0))) == null);
    try std.testing.expect((try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "NamespaceOnly").?, 0))) == null);

    // 6. Nested array + NPO optionals in extern struct.
    const l_arr = (try computeTypeLayout(&store, try sema.resolveDeclType(&store, id, Store.lookupMember(idx, .root, "ArrWrap").?, 0))).?;
    try std.testing.expectEqual(@as(u64, 16 + 8 + 8 + 16), l_arr.size);
    try std.testing.expectEqual(@as(u64, 8), l_arr.alignment);
    try std.testing.expect(l_arr.is_exact);
}
