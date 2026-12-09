//! signature help: the function signature and current parameter of the call at the cursor.

const std = @import("std");
const resolve = @import("../names/resolve.zig");
const Resolver = resolve.Resolver;
const context = @import("context.zig");
const FileId = @import("../base/Vfs.zig").FileId;
const ast = @import("../syntax/ast.zig");
const builtins = @import("builtins.zig");
const database = @import("../database.zig");

pub const Signature = struct {
    label: []const u8,
    /// Display text of the parameters (substrings of label)
    params: []const []const u8,
    /// Byte range of each parameter in label: a parameter's text may also occur earlier in the
    /// label (`fn f(_: u8, _: u8)`)
    ranges: []const [2]u32,
    active: u32,
    doc: ?[]const u8,
};

pub fn signatureHelp(r: *Resolver, file: FileId, offset: u32) resolve.Error!?Signature {
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    if (offset > text.len) return null;
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const selected = enclosingCall(root, offset, text) orelse return null;
    const active = argumentIndex(selected, offset);
    if (ast.cast(ast.BuiltinCall, selected)) |call| {
        const name = call.name() orelse return null;
        const entry = builtins.get(name.text) orelse return null;
        const label = entry.signature orelse return null;
        const ranges = try builtinRanges(r.arena, label, entry.parameters) orelse return null;
        return .{
            .label = label,
            .params = entry.parameters,
            .ranges = ranges,
            .active = if (entry.parameters.len == 0) 0 else @min(active, @as(u32, @intCast(entry.parameters.len - 1))),
            .doc = builtins.documentation(entry, try r.ctx.get(database.syntax.SyntaxDialect, {})),
        };
    }

    // Only ordinary calls need the callee inferred; inside a generic function body, a call-site
    // instance is used.
    const a = try context.atSeeded(r, file, offset, true) orelse return null;
    const b = a.body;
    const call = for (b.exprs, b.expr_ranges) |e, range| {
        // Chained calls share a start offset but end at different argument lists.
        if (e == .call and a.node.offset + range.start == selected.offset and
            a.node.offset + range.end == selected.range().end) break e.call;
    } else return null;
    const target = try context.callProto(r, a, call.callee) orelse return null;
    const params = try target.params(r.arena);
    var label: std.Io.Writer.Allocating = .init(r.arena);
    target.proto.writeSignature(&label.writer) catch return error.OutOfMemory;
    // Same as the parameters in label (see `ast.FnProto.writeParams`)
    const texts = try r.arena.alloc([]const u8, params.len);
    for (params, texts) |p, *t| t.* = try ast.collapsedAlloc(r.arena, p.syntax);
    const ranges = try target.proto.signatureParamRanges(r.arena);
    const doc = if (target.def) |d| try context.doc(r, d) else null;
    var current = active + @as(u32, @intFromBool(target.bound));
    // Every argument from the C-variadic `...` on is one of its arguments; without `...` an extra
    // argument has no parameter and is left past the end
    if (params.len > 0 and params[params.len - 1].isVarargs()) current = @min(current, @as(u32, @intCast(params.len - 1)));
    return .{ .label = label.written(), .params = texts, .ranges = ranges, .active = current, .doc = doc };
}

/// Byte ranges of the parameters of a builtin in its signature: they follow one another in the
/// parameter list, separated by commas and whitespace. Null when the signature does not contain
/// them in order.
fn builtinRanges(a: std.mem.Allocator, label: []const u8, params: []const []const u8) error{OutOfMemory}!?[]const [2]u32 {
    const ranges = try a.alloc([2]u32, params.len);
    var at = (std.mem.indexOfScalar(u8, label, '(') orelse return null) + 1;
    for (params, ranges) |p, *range| {
        const start = std.mem.indexOfPos(u8, label, at, p) orelse return null;
        if (std.mem.trim(u8, label[at..start], ", \n").len != 0) return null;
        at = start + p.len;
        range.* = .{ @intCast(start), @intCast(at) };
    }
    return ranges;
}

test "builtin signatures contain their parameters in order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (builtins.entries) |entry| {
        const label = entry.signature orelse continue;
        const ranges = (try builtinRanges(arena.allocator(), label, entry.parameters)).?;
        for (entry.parameters, ranges) |p, range| try std.testing.expectEqualStrings(p, label[range[0]..range[1]]);
    }
}

/// The CST argument list directly contains the separating commas; commas in nested expressions,
/// comments, and strings are not counted.
fn argumentIndex(call: ast.SyntaxNode, offset: u32) u32 {
    const list = call.childNode(.arg_list) orelse return 0;
    var active: u32 = 0;
    var it = list.children();
    while (it.next()) |element| if (element == .token) {
        const token = element.token;
        if (token.kind == .comma and token.offset < offset) active += 1;
    };
    return active;
}

/// Selects the innermost call on the path covering the cursor; an unfinished list at the end
/// of the file is still valid.
fn enclosingCall(node: ast.SyntaxNode, offset: u32, text: []const u8) ?ast.SyntaxNode {
    if (offset < node.offset) return null;
    if (offset > node.range().end and !onlyTrivia(text[node.range().end..offset])) return null;
    var best: ?ast.SyntaxNode = null;
    if (node.kind() == .builtin_call or node.kind() == .call_expr) {
        if (node.childNode(.arg_list)) |list| {
            const open = list.childToken(.l_paren);
            const close = list.childToken(.r_paren);
            const inside = offset <= list.range().end or
                (close == null and onlyTrivia(text[list.range().end..offset]));
            if (open != null and offset > open.?.offset and inside and
                (close == null or offset <= close.?.offset)) best = node;
        }
    }
    var children = node.children();
    while (children.nextNode()) |child| {
        if (enclosingCall(child, offset, text)) |inner| best = inner;
    }
    return best;
}

/// Whitespace and line comments at the end of an unclosed call may lie outside the call node but
/// still belong to the argument position being edited.
fn onlyTrivia(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (std.ascii.isWhitespace(text[i])) {
            i += 1;
        } else if (std.mem.startsWith(u8, text[i..], "//")) {
            i = if (std.mem.indexOfScalarPos(u8, text, i, '\n')) |end| end + 1 else text.len;
        } else return false;
    }
    return true;
}
