//! Quick fixes for textDocument/codeAction. Fixes of AstGen diagnostics are proposed from the code
//! at the diagnostic's position and confirmed by AstGen (see `removes`), never chosen by message:
//! - Unused local names: insert `_ = name;` (`_ = &name;` for a `var`, an error set, or an error
//!   union)
//! - Unused function parameters: alternatively, remove the parameter and the argument at each
//!   call site (across files; see `remove_param.zig`)
//! - Unused captures: alternatively, remove the capture or rename it to `_` (see
//!   `unused_capture.zig`)
//! - Pointless discards: delete `_ = name;`
//! - Local variables that are never mutated: change `var` to `const`
//! - Method calls whose receiver must be modifiable on a value that cannot be modified: change a
//!   local `const` to `var`, or remove `const` from the pointer annotation the value is reached
//!   through
//! - Enum / union prongs missing from a switch: add `.name => {},` (and `_ => {},` for a
//!   non-exhaustive enum), with `@panic("TODO")` instead of `{}` where the switch value is used
//! - Fields missing from a struct initializer (those without a default value): add
//!   `.name = undefined`
//!
//! Refactors: extract the selected expression into a local constant, and convert losslessly
//! between ordinary and multiline string literals. Source actions: organize imports (see
//! `ide_db/organize_imports.zig`) and fix all (see `fixAll`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const database = @import("../database.zig");
const resolve = @import("../names/resolve.zig");
const Resolver = resolve.Resolver;
const Def = resolve.Def;
const Body = @import("../hir/Body.zig");
const ast = @import("../syntax/ast.zig");
const Parse = @import("../syntax/Parse.zig");
const queries = @import("../sema/queries.zig");
const InternPool = @import("../sema/InternPool.zig");
const Index = InternPool.Index;
const FileId = @import("../base/Vfs.zig").FileId;
const definition = @import("definition.zig");
const render = @import("../sema/render.zig");
const organize_imports = @import("../ide_db/organize_imports.zig");
const format = @import("format.zig");
const unused_capture = @import("unused_capture.zig");
const rename = @import("rename.zig");
const context = @import("context.zig");
const completion = @import("completion.zig");
const infer = @import("../sema/infer.zig");

pub const Edit = struct { start: u32, end: u32, text: []const u8 };

pub const Action = struct {
    title: []const u8,
    kind: Kind = .quickfix,
    edits: []const Edit,
    /// The diagnostic being fixed (position and message from `live.AstCheck`); null when there
    /// is no corresponding diagnostic
    diagnostic: ?struct { start: u32, end: u32, message: []const u8 } = null,
    /// Whether this is the preferred fix for the diagnostic (LSP's `isPreferred`); when a
    /// diagnostic has several fixes, only one of them is preferred
    preferred: bool = true,

    pub const Kind = enum { quickfix, refactor_extract, refactor_rewrite, source_organize_imports, source_fix_all };
};

/// Quick fixes available in the range `[start, end]`
pub fn codeActions(r: *Resolver, file: FileId, start: u32, end: u32) resolve.Error![]const Action {
    var out: std.ArrayList(Action) = .empty;
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    const check = try r.ctx.get(database.live.AstCheck, file);
    for (check.items) |d| {
        if (d.end < start or d.start > end) continue;
        const diagnostic: @FieldType(Action, "diagnostic") = .{ .start = d.start, .end = d.end, .message = d.message };
        const name = ast.identName(text[d.start..d.end]);
        if (try discardedAt(r, file, d.start)) {
            const e = removeDiscard(text, d.start) orelse continue;
            const edits = try r.arena.dupe(Edit, &.{e});
            if (!try removes(r, file, d, edits)) continue;
            try out.append(r.arena, .{ .title = try std.fmt.allocPrint(r.arena, "remove discard of `{s}`", .{name}), .edits = edits, .diagnostic = diagnostic });
            continue;
        }
        const local = try localAt(r, file, d.start) orelse continue;
        if (local.binding.kind == .local_var) if (try useConst(r, file, text, d.start)) |edits| if (try removes(r, file, d, edits)) {
            try out.append(r.arena, .{ .title = "use 'const'", .edits = edits, .diagnostic = diagnostic });
            continue;
        };
        const discarded = try unusedDiscard(r, file, text, d);
        if (discarded) |e| try out.append(r.arena, .{
            .title = try std.fmt.allocPrint(r.arena, "discard `{s}`", .{name}),
            .edits = try r.arena.dupe(Edit, &.{e}),
            .diagnostic = diagnostic,
        });
        if (local.binding.kind != .capture) continue;
        const f = try unused_capture.fix(r, file, d.start) orelse continue;
        if (!try removes(r, file, d, f.edits)) continue;
        try out.append(r.arena, .{
            .title = if (f.removed)
                try std.fmt.allocPrint(r.arena, "remove capture `{s}`", .{name})
            else
                try std.fmt.allocPrint(r.arena, "rename `{s}` to `_`", .{name}),
            .edits = f.edits,
            .diagnostic = diagnostic,
            // A discard, when offered, is preferred: it leaves the capture intact, and using
            // the name later only takes deleting the discard. Renaming the payload of a prong
            // is not preferred when its tag capture is unused too: the preferred fix of the
            // tag removes it, and applying both would leave `|_|`, which is an error
            .preferred = discarded == null and !(if (f.tag) |tag| try unusedTag(r, file, check.items, tag) else false),
        });
    }
    if (try missingProngs(r, file, text, start)) |a| try out.append(r.arena, a);
    if (try missingFields(r, file, text, start)) |a| try out.append(r.arena, a);
    if (try modifiableReceiver(r, file, text, start)) |a| try out.append(r.arena, a);
    if (try extractVariable(r, file, text, start, end)) |a| try out.append(r.arena, a);
    if (try convertString(r, file, text, start, end)) |a| try out.append(r.arena, a);
    return out.items;
}

/// Organizes all import blocks in the file (`source.organizeImports`). Always offered when the
/// client explicitly requests this kind (`requested`); otherwise offered only when `[start, end]`
/// intersects a block. Not offered when the imports are already organized.
pub fn organizeImports(r: *Resolver, file: FileId, start: u32, end: u32, opts: organize_imports.Options, requested: bool) resolve.Error!?Action {
    const parse = try r.ctx.get(database.syntax.ParseFile, file);
    const result = try organize_imports.organize(r.arena, parse, opts);
    if (result.edits.len == 0) return null;
    if (!requested) {
        const inside = for (result.blocks) |b| {
            if (start <= b.end and end >= b.start) break true;
        } else false;
        if (!inside) return null;
    }
    const edits = try r.arena.alloc(Edit, result.edits.len);
    for (result.edits, edits) |e, *out| out.* = .{ .start = e.start, .end = e.end, .text = e.text };
    return .{ .title = "Organize imports", .kind = .source_organize_imports, .edits = edits };
}

/// Applies every fix in the file that leaves nothing to decide (`source.fixAll`): `var` to `const`
/// and deleting pointless discards. LSP excludes fixes that suppress errors or are unsafe, so fixes
/// of unused names (each one hides that a name is not used) and placeholders for missing prongs and
/// fields are left out. Not offered when there is nothing to fix. The fixes are confirmed by AstGen
/// together (see `removes`); when that fails, each one alone.
pub fn fixAll(r: *Resolver, file: FileId) resolve.Error!?Action {
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    const check = try r.ctx.get(database.live.AstCheck, file);
    var fixed: std.ArrayList(database.live.Diagnostic) = .empty;
    var fixes: std.ArrayList([]const Edit) = .empty;
    for (check.items) |d| {
        const edits: []const Edit = if (try discardedAt(r, file, d.start))
            try r.arena.dupe(Edit, &.{removeDiscard(text, d.start) orelse continue})
        else if (try localAt(r, file, d.start)) |local|
            if (local.binding.kind == .local_var) try useConst(r, file, text, d.start) orelse continue else continue
        else
            continue;
        try fixed.append(r.arena, d);
        try fixes.append(r.arena, edits);
    }
    if (fixed.items.len == 0) return null;
    var edits: std.ArrayList(Edit) = .empty;
    for (fixes.items) |e| try edits.appendSlice(r.arena, e);
    std.mem.sort(Edit, edits.items, {}, editBefore);
    if (!try removesAll(r, file, fixed.items, edits.items)) {
        edits.clearRetainingCapacity();
        for (fixed.items, fixes.items) |d, e| if (try removes(r, file, d, e)) try edits.appendSlice(r.arena, e);
        if (edits.items.len == 0) return null;
        std.mem.sort(Edit, edits.items, {}, editBefore);
    }
    return .{ .title = "Fix all auto-fixable problems", .kind = .source_fix_all, .edits = edits.items };
}

fn editBefore(_: void, a: Edit, b: Edit) bool {
    return a.start < b.start;
}

/// Whether applying `edits` removes the AstGen diagnostic `d` without adding another AstGen error.
/// AstGen diagnostics carry no codes and their text is not an interface, so a fix is never chosen
/// by reading the message: it is proposed from the code at the diagnostic's position and kept
/// when AstGen itself no longer reports the diagnostic after the edit. A check that cannot run
/// confirms nothing.
pub fn removes(r: *Resolver, file: FileId, d: database.live.Diagnostic, edits: []const Edit) resolve.Error!bool {
    return removesAll(r, file, &.{d}, edits);
}

/// `removes` for several diagnostics and their edits together (sorted, non-overlapping)
fn removesAll(r: *Resolver, file: FileId, ds: []const database.live.Diagnostic, edits: []const Edit) resolve.Error!bool {
    const checked = try r.arena.alloc(rename.Edit, edits.len);
    for (edits, checked) |e, *c| c.* = .{ .start = e.start, .end = e.end, .text = e.text };
    const errors = try rename.astGenErrors(r, file, checked) orelse return false;
    for (errors.after) |a| for (ds) |d| {
        if (a.start == d.start and std.mem.eql(u8, a.message, d.message)) return false;
    };
    return (try rename.newAstGenErrors(r.arena, errors.before, errors.after)).len == 0;
}

/// A local binding (parameter, local constant or variable, capture) and where it is
const Local = struct { item: u32, binding: Body.Binding };

/// The local binding whose name starts at `offset`
fn localAt(r: *Resolver, file: FileId, offset: u32) resolve.Error!?Local {
    const item = try r.ownerAt(file, offset, false) orelse return null;
    const node = try r.itemNode(file, item) orelse return null;
    if (offset < node.offset) return null;
    const b = try r.body(file, item);
    const id = b.bindingAt(offset - node.offset) orelse return null;
    return .{ .item = item, .binding = b.binding(id) };
}

/// Whether `offset` is the start of the operand of a discard (`_ = name;`), where AstGen reports a
/// pointless discard
fn discardedAt(r: *Resolver, file: FileId, offset: u32) resolve.Error!bool {
    const item = try r.ownerAt(file, offset, false) orelse return false;
    const node = try r.itemNode(file, item) orelse return false;
    if (offset < node.offset) return false;
    const b = try r.body(file, item);
    const rel = offset - node.offset;
    for (b.exprs) |e| switch (e) {
        .assign => |a| if (a.op == .equal and b.isUnderscore(a.lhs) and b.expr(a.rhs) == .name_ref and b.range(a.rhs).start == rel) return true,
        else => {},
    };
    return false;
}

/// The discard (`_ = name;`, see `discard`) of the local binding at the AstGen diagnostic `d`, when
/// it removes `d`: the diagnostic then reports the binding as unused
pub fn unusedDiscard(r: *Resolver, file: FileId, text: []const u8, d: database.live.Diagnostic) resolve.Error!?Edit {
    const e = try discard(r, file, text, d.start) orelse return null;
    return if (try removes(r, file, d, &.{e})) e else null;
}

/// Replaces only complete string literals; the multiline form is decoded token by token, so that
/// source indentation and CRLF are not counted in the string value. The layout matches `zig fmt`
/// (see `zigFmtEdit`). A multiline string literal is not offered where Zig requires an ordinary
/// one: the operand of `@import` and the strings of a `build.zig.zon` manifest.
fn convertString(r: *Resolver, file: FileId, text: []const u8, sel_start: u32, sel_end: u32) resolve.Error!?Action {
    var start = sel_start;
    var end = @min(sel_end, @as(u32, @intCast(text.len)));
    if (start > end) return null;
    while (start < end and std.ascii.isWhitespace(text[start])) start += 1;
    while (end > start and std.ascii.isWhitespace(text[end - 1])) end -= 1;
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const path = try root.coveringPath(r.arena, start);
    var literal: ?usize = null;
    for (path, 0..) |n, i| if (n.kind() == .literal) {
        literal = i;
    };
    const node = path[literal orelse return null];
    const first = node.firstToken() orelse return null;
    const multiline = first.kind == .multiline_string_literal_line;
    if (!multiline and first.kind != .string_literal) return null;
    if (!multiline) {
        if (std.mem.eql(u8, std.fs.path.basename(r.ctx.db.env.vfs.path(file)), "build.zig.zon")) return null;
        if (literal.? >= 2 and path[literal.? - 1].kind() == .arg_list and path[literal.? - 2].kind() == .builtin_call) {
            const name = path[literal.? - 2].childToken(.builtin) orelse return null;
            if (std.mem.eql(u8, name.text, "@import")) return null;
        }
    }
    var last = first;
    var bytes: std.ArrayList(u8) = .empty;
    var children = node.children();
    var count: usize = 0;
    while (children.next()) |child| {
        if (child != .token) return null;
        const t = child.token;
        if (t.kind == .whitespace) continue;
        if (t.kind != first.kind) return null;
        last = t;
        if (multiline) {
            if (count != 0) try bytes.append(r.arena, '\n');
            const line = std.mem.trimEnd(u8, t.text[2..], "\r\n");
            try bytes.appendSlice(r.arena, line);
        }
        count += 1;
    }
    const literal_end = last.range().end;
    if (start < first.offset or start >= literal_end or end > literal_end) return null;
    var edit_start = first.offset;
    const replacement = if (multiline)
        try std.fmt.allocPrint(r.arena, "\"{f}\"", .{std.zig.fmtString(bytes.items)})
    else blk: {
        const value = try Body.stringLiteralValue(r.arena, first.text) orelse return null;
        // Multiline string literals do not support escapes; control bytes (including TAB and CR)
        // and invalid UTF-8 cannot be written into the source verbatim.
        if (!std.unicode.utf8ValidateSlice(value)) return null;
        for (value) |c| if (c != '\n' and std.ascii.isControl(c)) return null;
        const indent = lineIndent(text, first.offset);
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..first.offset], '\n')) |i| i + 1 else 0;
        const own_line = line_start + indent.len == first.offset;
        const newline: []const u8 = if (std.mem.indexOf(u8, text, "\r\n") != null) "\r\n" else "\n";
        var out: std.ArrayList(u8) = .empty;
        if (!own_line) {
            // The literal moves to the next line: leave no trailing whitespace
            while (edit_start > line_start and (text[edit_start - 1] == ' ' or text[edit_start - 1] == '\t')) edit_start -= 1;
            try out.appendSlice(r.arena, newline);
            try out.appendSlice(r.arena, indent);
            try out.appendSlice(r.arena, "    ");
        }
        var lines = std.mem.splitScalar(u8, value, '\n');
        var first_line = true;
        while (lines.next()) |line| {
            if (!first_line) {
                try out.appendSlice(r.arena, newline);
                try out.appendSlice(r.arena, indent);
                if (!own_line) try out.appendSlice(r.arena, "    ");
            }
            first_line = false;
            try out.appendSlice(r.arena, "\\\\");
            try out.appendSlice(r.arena, line);
        }
        // A following semicolon, comma, or expression must be on a new line; otherwise it would
        // become part of the string content.
        try out.appendSlice(r.arena, newline);
        try out.appendSlice(r.arena, indent);
        break :blk out.items;
    };
    const raw: Edit = .{ .start = edit_start, .end = literal_end, .text = replacement };
    return .{
        .title = if (multiline) "convert to a string literal" else "convert to a multiline string literal",
        .kind = .refactor_rewrite,
        .edits = try r.arena.dupe(Edit, &.{try zigFmtEdit(r, file, text, raw)}),
    };
}

/// Lays out the result of the `raw` replacement as `zig fmt` does: when the file was already
/// formatted with `zig fmt`, returns instead the difference between the formatted full text after
/// the replacement and the original (in whole lines, covering only the lines near the replacement,
/// such as a `;` after a multiline string literal moved to the start of a line, an initializer list
/// changed to one element per line, or lines merged after converting back to an ordinary string
/// literal). Keeps `raw` when the file is not formatted (formatting would change unrelated code),
/// has syntax errors, or is nested too deeply.
fn zigFmtEdit(r: *Resolver, file: FileId, text: []const u8, raw: Edit) resolve.Error!Edit {
    const a = r.arena;
    const mode = Parse.modeOf(r.ctx.db.env.vfs.path(file));
    const renderer = try r.ctx.get(format.ZigFmtRenderer, {});
    const before = try format.renderText(a, text, mode, renderer) orelse return raw;
    if (!std.mem.eql(u8, before, text)) return raw;
    const edited = try std.mem.concat(a, u8, &.{ text[0..raw.start], raw.text, text[raw.end..] });
    const after = try format.renderText(a, edited, mode, renderer) orelse return raw;
    const d = format.lineDiff(text, after);
    return .{ .start = @intCast(d.start), .end = @intCast(d.old_end), .text = after[d.start..d.new_end] };
}

/// Extracts the selected expression (ignoring surrounding whitespace) into a local constant before
/// the statement containing it, and replaces the original with its name.
/// Expressions whose storage is used rather than their value (see `addressUsed`) and control flow
/// expressions are not extracted (extracting them would change the semantics or be invalid).
fn extractVariable(r: *Resolver, file: FileId, text: []const u8, sel_start: u32, sel_end: u32) resolve.Error!?Action {
    var start = sel_start;
    var end = @min(sel_end, @as(u32, @intCast(text.len)));
    while (start < end and std.ascii.isWhitespace(text[start])) start += 1;
    while (end > start and std.ascii.isWhitespace(text[end - 1])) end -= 1;
    if (start == end) return null;

    const item = try r.ownerAt(file, start, false) orelse return null;
    const base = try r.itemOffset(file, item) orelse return null;
    const b = try r.body(file, item);
    if (start < base) return null;
    const rel_start = start - base;
    const rel_end = end - base;
    var expr: ?Body.ExprId = null;
    for (b.expr_ranges, 0..) |range, i| if (range.start == rel_start and range.end == rel_end) {
        expr = @fromBackingInt(@as(u32, @intCast(i)));
    };
    const e = expr orelse return null;
    switch (b.expr(e)) {
        .missing, .@"return", .@"break", .@"continue", .@"unreachable", .assign, .block, .loop, .container => return null,
        else => {},
    }

    // The enclosing statement: a direct child of a block
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const path = try root.coveringPath(r.arena, start);
    var stmt: ?ast.SyntaxNode = null;
    for (path[1..], 1..) |n, i| {
        if (path[i - 1].kind() == .block and n.range().end >= end) stmt = n;
    }
    const s = stmt orelse return null;
    // Expressions in statements such as defer are not evaluated at the statement (or are
    // evaluated at comptime)
    switch (s.kind()) {
        .defer_stmt, .errdefer_stmt, .comptime_stmt, .suspend_stmt, .nosuspend_stmt => return null,
        else => {},
    }
    const res = try r.ctx.get(queries.Infer, .{ .owner = try r.ownerKey(file, item), .mode = .full });
    if (res.exprs.len != b.exprs.len) return null;
    if (addressUsed(r.ctx.db.env.ip, b, res, e)) return null;
    const purity: Purity = .{ .r = r, .file = file, .item = item, .body = b, .res = res };
    if (s.offset < base or !try hoistable(purity, e, s.offset - base, s.range().end - base)) return null;
    // Expressions whose type depends on the result location (such as `@intCast(x)`): the extracted
    // constant is annotated explicitly with the type at the original position; when the type cannot
    // be written out, nothing is extracted
    const annotation: []const u8 = if (needsResultType(b, res, e)) blk: {
        const ty = res.exprs[@backingInt(e)].ty;
        if (!isPlainType(r.ctx.db.env.ip, ty)) return null;
        break :blk try std.fmt.allocPrint(r.arena, ": {s}", .{try render.typeAlloc(r, ty)});
    } else "";

    // Name: Zig does not allow shadowing, so pick a name that is not visible here and not bound
    // anywhere in this member
    var buf: [16]u8 = undefined;
    const name = for (0..100) |n| {
        const candidate = if (n == 0) "value" else std.fmt.bufPrint(&buf, "value{d}", .{n}) catch unreachable;
        if (try r.resolveName(file, item, b, b.expr_scopes[@backingInt(e)], candidate) != null) continue;
        for (b.bindings) |binding| {
            if (std.mem.eql(u8, binding.name, candidate)) break;
        } else break try r.arena.dupe(u8, candidate);
    } else return null;

    const indent = lineIndent(text, s.offset);
    const new_text = try std.fmt.allocPrint(r.arena, "const {s}{s} = {s};\n{s}{s}{s}", .{ name, annotation, text[start..end], indent, text[s.offset..start], name });
    return .{
        .title = "extract to local constant",
        .kind = .refactor_extract,
        .edits = try r.arena.dupe(Edit, &.{.{ .start = s.offset, .end = end, .text = new_text }}),
    };
}

/// Zig evaluates `x` by reference (result location `.ref`) and uses its storage: the left-hand
/// side of an assignment, the operand of address-of, the base of a member, element, or slice in
/// such a position (`p` in `&p.a`, `s.inner` in `s.inner.x = 5`), a sliced array, the receiver
/// of a method taking a pointer, and the operand of `if` / `while` / `switch` with a `|*p|`
/// capture. A constant holding a copy of `x` would give the address of the copy instead (or a
/// `*const` where `*T` is needed). Through a pointer the address comes from the pointer value,
/// which the copy keeps.
fn addressUsed(ip: *InternPool, b: *const Body, res: queries.Infer.Value, x: Body.ExprId) bool {
    const ty = res.exprs[@backingInt(x)].ty;
    const copy_keeps_address = ip.key(ty) == .ptr_type or ty == .type_type;
    for (b.exprs, 0..) |p, i| {
        const parent: Body.ExprId = @fromBackingInt(@as(u32, @intCast(i)));
        switch (p) {
            .prefix => |pre| if (pre.operand == x) return pre.op == .ampersand,
            .assign => |a| if (a.lhs == x) return true,
            .field_access => |fa| if (fa.lhs == x)
                return !copy_keeps_address and (addressUsed(ip, b, res, parent) or receivesPointer(ip, b, res, parent)),
            .index => |ix| if (ix.lhs == x) return !copy_keeps_address and addressUsed(ip, b, res, parent),
            .slice => |s| if (s.lhs == x) return !copy_keeps_address,
            .unwrap_optional => |o| if (o == x) return addressUsed(ip, b, res, parent),
            .builtin_call => |c| if (c.args.len > 0 and c.args[0] == x and std.mem.eql(u8, c.name, "@field"))
                return !copy_keeps_address and addressUsed(ip, b, res, parent),
            .@"if" => |f| if (f.cond == x) return anyPointerCapture(b, f.capture),
            .loop => |l| if (l.kind == .@"while" and std.mem.indexOfScalar(Body.ExprId, l.inputs, x) != null)
                return anyPointerCapture(b, l.capture),
            .@"switch" => |sw| if (sw.operand == x) return for (sw.prongs) |pr| {
                if (anyPointerCapture(b, pr.capture)) break true;
            } else false,
            else => {},
        }
    }
    return false;
}

/// `callee` is called as a method whose first parameter receives the address of the receiver:
/// a single-item or C pointer (also optional), or `anytype` (matching the compiler, which passes
/// the receiver's address to an `anytype` first parameter). A method whose signature cannot be
/// computed counts as yes; calling a function pointer field loads the field.
fn receivesPointer(ip: *InternPool, b: *const Body, res: queries.Infer.Value, callee: Body.ExprId) bool {
    for (b.exprs) |x| switch (x) {
        .call => |c| if (c.callee == callee) break,
        else => {},
    } else return false;
    const ty = res.exprs[@backingInt(callee)].ty;
    const sig = switch (ip.key(ty)) {
        .fn_type => |f| f,
        .unknown => return true,
        else => return false,
    };
    if (sig.params.len == 0) return false;
    const first = switch (ip.key(sig.params[0])) {
        .optional_type => |c| c,
        else => sig.params[0],
    };
    return switch (ip.key(first)) {
        .ptr_type, .unknown => true,
        else => false,
    };
}

fn anyPointerCapture(b: *const Body, captures: []const Body.BindingId) bool {
    for (captures) |c| if (b.binding(c).is_ptr) return true;
    return false;
}

/// After `e` is extracted to before its statement (`[stmt_start, stmt_end)` relative to the
/// owner), the conditions, number, and order of evaluations stay the same:
/// - `e` is not in a position that is evaluated conditionally or repeatedly (the right-hand side of
///   `and` / `or` / `orelse` / `catch`, the branches of `if` / `switch`, loop conditions and loop
///   bodies, etc.)
/// - Swapping `e` with the parts of the statement evaluated before it does not change the result:
///   one of the two is pure (see `Purity`)
fn hoistable(p: Purity, e: Body.ExprId, stmt_start: u32, stmt_end: u32) resolve.Error!bool {
    const b = p.body;
    const target = b.range(e);
    const in = struct {
        fn f(body: *const Body, child: ?Body.ExprId, t: Body.Range) bool {
            const range = body.range(child orelse return false);
            return range.start <= t.start and t.end <= range.end;
        }
    }.f;
    const e_pure = try p.pure(target);
    for (b.exprs, b.expr_ranges, 0..) |x, range, i| {
        if (i == @backingInt(e) or range.start < stmt_start or range.end > stmt_end) continue;
        if (!(range.start <= target.start and target.end <= range.end)) {
            // A part evaluated before `e` has side effects (or reads mutable state, or may exit
            // early), and `e` is not pure either
            if (!e_pure and range.end <= target.start and try p.impure(@intCast(i))) return false;
            continue;
        }
        switch (x) {
            .binary => |bin| switch (bin.op) {
                .keyword_and, .keyword_or, .keyword_orelse => if (in(b, bin.rhs, target)) return false,
                else => {},
            },
            .@"catch" => |c| if (in(b, c.rhs, target)) return false,
            .@"if" => |f| if (in(b, f.then, target) or in(b, f.@"else", target)) return false,
            .@"switch" => |sw| for (sw.prongs) |pr| {
                if (in(b, pr.body, target)) return false;
                for (pr.items) |it| if (in(b, it, target)) return false;
            },
            .loop => |l| {
                if (in(b, l.body, target) or in(b, l.@"else", target) or in(b, l.cont, target)) return false;
                // The condition of a while loop is evaluated on every iteration
                if (l.kind == .@"while") for (l.inputs) |it| if (in(b, it, target)) return false;
            },
            .block, .@"comptime", .container, .other => return false,
            else => {},
        }
    }
    return true;
}

/// Purity of expressions: a pure expression has no side effects, does not exit early, and reads
/// only immutable values (literals, constants, parameters, value captures), so swapping its
/// evaluation order with other expressions does not change the result (except for which runtime
/// check, such as an overflow check, fails first)
const Purity = struct {
    r: *Resolver,
    file: FileId,
    item: u32,
    body: *const Body,
    res: queries.Infer.Value,

    /// None of the expressions in the range `range` is `impure`
    fn pure(p: Purity, range: Body.Range) resolve.Error!bool {
        for (p.body.expr_ranges, 0..) |x, i| {
            if (x.start >= range.start and x.end <= range.end and try p.impure(@intCast(i))) return false;
        }
        return true;
    }

    /// The expression itself (excluding subexpressions) has side effects, may exit early, or reads
    /// mutable state
    fn impure(p: Purity, i: u32) resolve.Error!bool {
        const b = p.body;
        const id: Body.ExprId = @fromBackingInt(i);
        return switch (b.expr(id)) {
            .call, .assign, .deref, .@"return", .@"break", .@"continue", .@"unreachable", .other => true,
            .prefix => |x| x.op == .keyword_try,
            .builtin_call => |c| for (pure_builtins) |n| {
                if (std.mem.eql(u8, c.name, n)) break false;
            } else true,
            .name_ref => |name| try p.mutableName(id, name),
            // Reading via a pointer (including automatic dereference): the pointee may be modified
            .field_access => |fa| p.viaPointer(fa.lhs) or try p.isVar(p.res.members[i]),
            .index => |x| p.viaPointer(x.lhs),
            else => false,
        };
    }

    fn mutableName(p: Purity, e: Body.ExprId, name: []const u8) resolve.Error!bool {
        const def = try p.r.resolveName(p.file, p.item, p.body, p.body.expr_scopes[@backingInt(e)], name) orelse
            return !(std.zig.primitives.isPrimitive(name) or for ([_][]const u8{ "_", "true", "false", "null", "undefined" }) |n| {
                if (std.mem.eql(u8, name, n)) break true;
            } else false);
        return switch (def) {
            .local => |l| (try p.r.body(l.file, l.item)).binding(l.binding).kind == .local_var,
            .item => |it| (try p.r.itemTree(it.file)).items[it.item].kind == .@"var",
            .file => false,
        };
    }

    fn viaPointer(p: Purity, lhs: Body.ExprId) bool {
        return switch (p.r.ctx.db.env.ip.key(p.res.exprs[@backingInt(lhs)].ty)) {
            .ptr_type, .unknown => true,
            else => false,
        };
    }

    fn isVar(p: Purity, member: ?database.hir.OwnerKey) resolve.Error!bool {
        const key = member orelse return false;
        const tree = try p.r.itemTree(key.file);
        const i = tree.itemOf(key.item) orelse return false;
        return tree.items[i].kind == .@"var";
    }
};

/// Builtins without side effects
pub const pure_builtins = [_][]const u8{
    "@as",              "@sizeOf",          "@alignOf",   "@bitSizeOf",  "@TypeOf",       "@typeInfo",        "@typeName",
    "@This",            "@min",             "@max",       "@abs",        "@intFromEnum",  "@intFromBool",     "@tagName",
    "@errorName",       "@truncate",        "@intCast",   "@floatCast",  "@floatFromInt", "@intFromFloat",    "@enumFromInt",
    "@bitCast",         "@ptrCast",         "@alignCast", "@constCast",  "@splat",        "@import",          "@hasDecl",
    "@hasField",        "@offsetOf",        "@divTrunc",  "@divFloor",   "@divExact",     "@mod",             "@rem",
    "@shlExact",        "@shrExact",        "@sqrt",      "@floor",      "@ceil",         "@round",           "@clz",
    "@ctz",             "@popCount",        "@byteSwap",  "@bitReverse", "@mulAdd",       "@addWithOverflow", "@subWithOverflow",
    "@mulWithOverflow", "@shlWithOverflow", "@Vector",    "@Type",       "@embedFile",    "@src",
};

/// Builtins whose type is determined by the result location (consistent with `casts` in `Infer`,
/// plus `@fromBackingInt`)
const result_typed_builtins = [_][]const u8{
    "@intCast",       "@truncate",       "@floatCast",      "@floatFromInt", "@intFromFloat",
    "@enumFromInt",   "@fromBackingInt", "@bitCast",        "@ptrCast",      "@alignCast",
    "@addrSpaceCast", "@ptrFromInt",     "@fieldParentPtr", "@errorCast",    "@splat",
};

/// The type (or validity) of the expression depends on its result location: used alone as the
/// initial value of a `const`, it needs a type annotation. This includes decl literal calls
/// (`.init(x)`, looked up in the result type), and `if` / `switch` choosing among number literals
/// by a condition that is not comptime-known (without a result type the literals are comptime_int
/// / comptime_float values, which cannot depend on runtime control flow).
fn needsResultType(b: *const Body, res: queries.Infer.Value, e: Body.ExprId) bool {
    return switch (b.expr(e)) {
        .builtin_call => |c| for (result_typed_builtins) |n| {
            if (std.mem.eql(u8, c.name, n)) break true;
        } else false,
        .call => |c| b.expr(c.callee) == .enum_literal,
        .init => |i| i.ty == null,
        .enum_literal => true,
        .name_ref => |n| std.mem.eql(u8, n, "undefined") or std.mem.eql(u8, n, "null"),
        .@"if" => |f| {
            const other = f.@"else" orelse return needsResultType(b, res, f.then);
            if (needsResultType(b, res, f.then) or needsResultType(b, res, other)) return true;
            return res.exprs[@backingInt(f.cond)].val == null and numberOrExit(b, f.then) and numberOrExit(b, other);
        },
        .@"switch" => |sw| {
            var numbers = res.exprs[@backingInt(sw.operand)].val == null;
            for (sw.prongs) |p| {
                if (needsResultType(b, res, p.body)) return true;
                numbers = numbers and numberOrExit(b, p.body);
            }
            return numbers;
        },
        .@"catch" => |c| needsResultType(b, res, c.lhs) or needsResultType(b, res, c.rhs),
        .binary => |bin| bin.op == .keyword_orelse and (needsResultType(b, res, bin.lhs) or needsResultType(b, res, bin.rhs)),
        .prefix => |p| p.op == .keyword_try and needsResultType(b, res, p.operand),
        else => false,
    };
}

/// A branch value that is a number or character literal (also negated), or a branch that leaves
/// without a value (which does not take part in the peer type)
fn numberOrExit(b: *const Body, e: Body.ExprId) bool {
    return switch (b.expr(e)) {
        .literal => |text| text.len > 0 and (std.ascii.isDigit(text[0]) or text[0] == '\''),
        .prefix => |p| p.op == .minus and b.expr(p.operand) == .literal and numberOrExit(b, p.operand),
        .@"return", .@"break", .@"continue", .@"unreachable" => true,
        else => false,
    };
}

/// A type made up only of built-in types, which can be written out as is in any scope
fn isPlainType(ip: *InternPool, t: Index) bool {
    return switch (ip.key(t)) {
        .int_type => true,
        .simple_type => |st| switch (st) {
            .type, .noreturn, .comptime_int, .comptime_float, .null, .undefined, .enum_literal => false,
            else => true,
        },
        .ptr_type => |p| p.sentinel == null and isPlainType(ip, p.child),
        .array_type => |a| a.sentinel == null and isPlainType(ip, a.child),
        .optional_type => |c| isPlainType(ip, c),
        else => false,
    };
}

/// Inserts `_ = name;` after the local binding whose name is at `offset` (after the statement of a
/// local variable, or at the start of the block that a parameter or capture belongs to), and after
/// the `//` comment that ends that line. A `var`, an error set, and an error union are discarded
/// by address (`_ = &name;`): Sema rejects discarding errors, and a discard does not count as a
/// mutation of a `var`.
fn discard(r: *Resolver, file: FileId, text: []const u8, offset: u32) resolve.Error!?Edit {
    const def = try definition.defAt(r, file, offset) orelse return null;
    const l = switch (def) {
        .local => |l| l,
        else => return null,
    };
    const b = try r.body(file, l.item);
    const base = (try r.itemNode(file, l.item) orelse return null).offset;
    const binding = b.binding(l.binding);
    const by_address = binding.kind == .local_var or try isError(r, file, l.item, b, l.binding);
    const line = try std.fmt.allocPrint(r.arena, "_ = {s}{s};", .{ if (by_address) "&" else "", text[offset .. offset + tokenLen(text, offset)] });
    switch (binding.kind) {
        .local_const, .local_var => {
            const s = localStmt(b, l.binding) orelse return null;
            const at = pastComment(text, base + s.end);
            return .{ .start = at, .end = at, .text = try std.fmt.allocPrint(r.arena, "\n{s}{s}", .{ lineIndent(text, base + binding.range.start), line }) };
        },
        .param => return blockStart(r, text, base, b, b.value orelse return null, line),
        .capture => return blockStart(r, text, base, b, captureBody(b, l.binding) orelse return null, line),
    }
}

/// The binding's type is an error set or an error union
fn isError(r: *Resolver, file: FileId, item: u32, b: *const Body, id: Body.BindingId) resolve.Error!bool {
    const res = try r.ctx.get(queries.Infer, .{ .owner = try r.ownerKey(file, item), .mode = .full });
    if (res.bindings.len != b.bindings.len) return false;
    return switch (r.ctx.db.env.ip.key(res.bindings[@backingInt(id)].ty)) {
        .error_set_type, .inferred_error_set, .error_union_type => true,
        .simple_type => |s| s == .anyerror,
        else => false,
    };
}

/// Changes the never-mutated local `var` whose name is at `offset` to `const`, replacing only the
/// keyword. `comptime var` as a whole becomes `const`, and the initializer is wrapped in
/// `comptime`: `comptime const` is invalid, and the initializer must still be evaluated at compile
/// time; it is not wrapped again when it is already a `comptime` expression. Not offered for
/// variables in a destructuring with `comptime` (`comptime` applies to the whole statement).
fn useConst(r: *Resolver, file: FileId, text: []const u8, offset: u32) resolve.Error!?[]const Edit {
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const path = try root.coveringPath(r.arena, offset);
    if (path.len < 2 or path[path.len - 1].kind() != .var_decl) return null;
    const decl: ast.VarDecl = .{ .syntax = path[path.len - 1] };
    const name = decl.name() orelse return null;
    if (name.offset != offset) return null;
    const keyword = decl.syntax.childToken(.keyword_var) orelse return null;
    const parent = path[path.len - 2];
    switch (parent.kind()) {
        .comptime_stmt => {
            const ct = parent.childToken(.keyword_comptime) orelse return null;
            const replace: Edit = .{ .start = ct.offset, .end = keyword.range().end, .text = "const" };
            const init = decl.initExpr() orelse return null;
            if (init.kind() == .comptime_expr) return try r.arena.dupe(Edit, &.{replace});
            var at = init.range().start;
            while (at < text.len and std.ascii.isWhitespace(text[at])) at += 1;
            return try r.arena.dupe(Edit, &.{ replace, .{ .start = at, .end = at, .text = "comptime " } });
        },
        .destructure => if (parent.childToken(.keyword_comptime) != null) return null,
        else => {},
    }
    return try r.arena.dupe(Edit, &.{.{ .start = keyword.offset, .end = keyword.range().end, .text = "const" }});
}

/// Length of the name token (including `@"..."`)
fn tokenLen(text: []const u8, offset: u32) u32 {
    if (std.mem.startsWith(u8, text[offset..], "@\"")) {
        const close = std.mem.indexOfScalarPos(u8, text, offset + 2, '"') orelse return 0;
        return @intCast(close + 1 - offset);
    }
    var i = offset;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
    return i - offset;
}

/// Inserts a line after the `{` of the block expression `e`
fn blockStart(r: *Resolver, text: []const u8, base: u32, b: *const Body, e: Body.ExprId, line: []const u8) resolve.Error!?Edit {
    if (b.expr(e) != .block) return null;
    const range = b.range(e);
    const brace = std.mem.indexOfScalarPos(u8, text[0 .. base + range.end], base + range.start, '{') orelse return null;
    const at = pastComment(text, @intCast(brace + 1));
    return .{ .start = at, .end = at, .text = try std.fmt.allocPrint(r.arena, "\n{s}    {s}", .{ lineIndent(text, at - 1), line }) };
}

/// The end of the line when only whitespace and a `//` comment follow `at` on it, otherwise `at`
fn pastComment(text: []const u8, at: u32) u32 {
    var p = at;
    while (p < text.len and (text[p] == ' ' or text[p] == '\t')) p += 1;
    if (!std.mem.startsWith(u8, text[p..], "//")) return at;
    var line_end: u32 = @intCast(std.mem.indexOfScalarPos(u8, text, p, '\n') orelse text.len);
    if (line_end > p and text[line_end - 1] == '\r') line_end -= 1;
    return line_end;
}

fn localStmt(b: *const Body, id: Body.BindingId) ?Body.Stmt {
    for (b.exprs) |e| switch (e) {
        .block => |blk| for (blk.stmts) |s| switch (s.kind) {
            .local => |x| if (x == id) return s,
            else => {},
        },
        else => {},
    };
    return null;
}

/// The body expression that the capture belongs to
fn captureBody(b: *const Body, id: Body.BindingId) ?Body.ExprId {
    const has = struct {
        fn f(list: []const Body.BindingId, x: Body.BindingId) bool {
            return std.mem.indexOfScalar(Body.BindingId, list, x) != null;
        }
    }.f;
    for (b.exprs) |e| switch (e) {
        .@"if" => |x| {
            if (has(x.capture, id)) return x.then;
            if (has(x.else_capture, id)) return x.@"else";
        },
        .loop => |x| {
            if (has(x.capture, id)) return x.body;
            if (has(x.else_capture, id)) return x.@"else";
        },
        .@"switch" => |x| for (x.prongs) |p| if (has(p.capture, id)) return p.body,
        .@"catch" => |x| if (x.capture == id) return x.rhs,
        else => {},
    };
    return null;
}

/// AstGen reports the tag capture at `offset` as unused: a diagnostic there is removed by the fix
/// of that capture
fn unusedTag(r: *Resolver, file: FileId, items: []const database.live.Diagnostic, offset: u32) resolve.Error!bool {
    for (items) |d| {
        if (d.start != offset) continue;
        const f = try unused_capture.fix(r, file, offset) orelse return false;
        if (try removes(r, file, d, f.edits)) return true;
    }
    return false;
}

/// Deletes the line of the `_ = name;` at `offset` (the whole line, when the line holds only this
/// statement)
fn removeDiscard(text: []const u8, offset: u32) ?Edit {
    const line_start: u32 = @intCast(if (std.mem.lastIndexOfScalar(u8, text[0..offset], '\n')) |i| i + 1 else 0);
    const line_end: u32 = @intCast(std.mem.indexOfScalarPos(u8, text, offset, '\n') orelse text.len);
    const line = std.mem.trim(u8, text[line_start..line_end], " \t\r");
    if (!std.mem.startsWith(u8, line, "_ =") or !std.mem.endsWith(u8, line, ";") or std.mem.count(u8, line, ";") != 1) return null;
    return .{ .start = line_start, .end = @min(line_end + 1, @as(u32, @intCast(text.len))), .text = "" };
}

/// The innermost expression of a given kind that contains `offset`
fn innermost(r: *Resolver, file: FileId, offset: u32, comptime tag: std.meta.Tag(Body.Expr)) resolve.Error!?struct { item: u32, base: u32, body: *const Body, expr: Body.ExprId } {
    const item = try r.ownerAt(file, offset, true) orelse return null;
    const node = try r.itemNode(file, item) orelse return null;
    const b = try r.body(file, item);
    if (offset < node.offset) return null;
    const rel = offset - node.offset;
    var best: ?Body.ExprId = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (b.exprs, b.expr_ranges, 0..) |e, range, i| {
        if (e != tag or rel < range.start or rel > range.end) continue;
        if (range.end - range.start < best_len) {
            best_len = range.end - range.start;
            best = @fromBackingInt(@as(u32, @intCast(i)));
        }
    }
    return .{ .item = item, .base = node.offset, .body = b, .expr = best orelse return null };
}

/// For a method call `x.m()` whose receiver parameter is a pointer to var (`*T`) on an `x` that
/// cannot be modified (by the rule completion applies, see `completion.receives`), makes `x`
/// modifiable where its constness is written: a local constant becomes a `var`, and a parameter or
/// local whose annotation is a pointer or slice to const (`o: *const T`) loses the `const`.
/// Constness from elsewhere (a by-value parameter, a capture, a declaration, a temporary, a
/// pointer that is not a name with such an annotation) gets no fix. Removing `const` from a
/// parameter changes the function's signature: callers passing a const pointer need changing too.
/// AstGen must report no new error after the edit.
fn modifiableReceiver(r: *Resolver, file: FileId, text: []const u8, offset: u32) resolve.Error!?Action {
    const call = try innermost(r, file, offset, .call) orelse return null;
    const callee = call.body.expr(call.expr).call.callee;
    const fa = switch (call.body.expr(callee)) {
        .field_access => |fa| fa,
        else => return null,
    };
    const a = try context.atSeeded(r, file, offset, true) orelse return null;
    if (a.item != call.item) return null;
    const ip = a.ip;
    const sig = switch (ip.key(a.exprType(callee).ty)) {
        .fn_type => |sig| sig,
        else => return null,
    };
    if (sig.params.len == 0) return null;
    const lhs = a.exprType(fa.lhs);

    if (lhs.isType() or lhs.ty == .unknown) return null;
    // The method receives the value only when it can be modified
    const holder = (completion.Place{ .ty = lhs.ty, .mutable = true }).deref(ip).ty;
    if (!completion.receives(ip, sig.params[0], .{ .ty = holder, .mutable = true })) return null;
    if (completion.receives(ip, sig.params[0], .{ .ty = holder, .mutable = false })) return null;
    const origin: infer.ConstOrigin = if (holder != lhs.ty)
        // `x` is a single-item pointer, dereferenced to receive the value
        if (ip.key(lhs.ty).ptr_type.is_const) .{ .pointer = fa.lhs } else return null
    else
        try infer.constOrigin(r, a.file, a.item, a.body, a, fa.lhs) orelse return null;
    const fix: struct { title: []const u8, edit: Edit } = switch (origin) {
        .local => |l| blk: {
            if (l.file != file) return null;
            const b = try r.body(file, l.item);
            const binding = b.binding(l.binding);
            if (binding.kind != .local_const) return null;
            const base = (try r.itemNode(file, l.item) orelse return null).offset;
            const keyword = try constKeyword(r, file, base + binding.range.start) orelse return null;
            break :blk .{
                .title = try std.fmt.allocPrint(r.arena, "declare `{s}` with `var`", .{binding.name}),
                .edit = .{ .start = keyword.start, .end = keyword.end, .text = "var" },
            };
        },
        .pointer => |p| blk: {
            const name = switch (a.body.expr(p)) {
                .name_ref => |n| n,
                else => return null,
            };
            const def = try r.resolveName(a.file, a.item, a.body, a.body.expr_scopes[@backingInt(p)], name) orelse return null;
            const l = switch (def) {
                .local => |l| l,
                else => return null,
            };
            if (l.file != file) return null;
            const b = try r.body(file, l.item);
            const binding = b.binding(l.binding);
            const ty = binding.ty orelse return null;
            if (b.expr(ty) != .ptr_type or !b.expr(ty).ptr_type.is_const) return null;
            const base = (try r.itemNode(file, l.item) orelse return null).offset;
            const range = b.range(ty);
            const keyword = try ptrConst(r, file, base + range.start, base + range.end) orelse return null;
            const written = try std.mem.concat(r.arena, u8, &.{ text[base + range.start .. keyword.start], text[keyword.end .. base + range.end] });
            break :blk .{
                .title = try std.fmt.allocPrint(r.arena, "change the type of `{s}` to `{s}`", .{ binding.name, written }),
                .edit = .{ .start = keyword.start, .end = keyword.end, .text = "" },
            };
        },
        .other => return null,
    };
    const edits = try r.arena.dupe(Edit, &.{fix.edit});
    const checked = try r.arena.dupe(rename.Edit, &.{.{ .start = fix.edit.start, .end = fix.edit.end, .text = fix.edit.text }});
    const errors = try rename.astGenErrors(r, file, checked) orelse return null;
    if ((try rename.newAstGenErrors(r.arena, errors.before, errors.after)).len != 0) return null;
    return .{ .title = fix.title, .edits = edits, .preferred = false };
}

/// The `const` keyword of the local constant declaration whose name is at `name_offset`
fn constKeyword(r: *Resolver, file: FileId, name_offset: u32) resolve.Error!?struct { start: u32, end: u32 } {
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const path = try root.coveringPath(r.arena, name_offset);
    if (path.len == 0 or path[path.len - 1].kind() != .var_decl) return null;
    const decl: ast.VarDecl = .{ .syntax = path[path.len - 1] };
    if ((decl.name() orelse return null).offset != name_offset) return null;
    const keyword = decl.syntax.childToken(.keyword_const) orelse return null;
    return .{ .start = keyword.offset, .end = keyword.range().end };
}

/// The `const` of the pointer or slice type written at `[start, end)`, with the whitespace after it
fn ptrConst(r: *Resolver, file: FileId, start: u32, end: u32) resolve.Error!?struct { start: u32, end: u32 } {
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const path = try root.coveringPath(r.arena, start);
    const node = for (path) |n| {
        const kind = n.kind();
        if ((kind == .ptr_type or kind == .slice_type) and n.range().start == start and n.range().end == end) break n;
    } else return null;
    const keyword = node.childToken(.keyword_const) orelse return null;
    var after = keyword.range().end;
    while (after < end and std.ascii.isWhitespace(text[after])) after += 1;
    return .{ .start = keyword.offset, .end = after };
}

/// Adds `.name => {}` for the enum or union tags that no prong covers, and `_ => {}` for a
/// non-exhaustive enum without a `_` prong (Sema requires both even with a `_` prong). An item
/// other than an enum literal or `_` (`E.a`, an alias) covers the tag it evaluates to; not offered
/// when the value of such an item is unknown.
fn missingProngs(r: *Resolver, file: FileId, text: []const u8, offset: u32) resolve.Error!?Action {
    const at = try innermost(r, file, offset, .@"switch") orelse return null;
    const sw = at.body.expr(at.expr).@"switch";
    for (sw.prongs) |p| if (p.is_else) return null;
    const res = try r.ctx.get(queries.Infer, .{ .owner = try r.ownerKey(file, at.item), .mode = .full });
    if (res.exprs.len != at.body.exprs.len) return null;
    const ip = r.ctx.db.env.ip;
    var covered: std.StringHashMapUnmanaged(void) = .empty;
    var has_underscore = false;
    for (sw.prongs) |p| for (p.items) |i| switch (at.body.expr(i)) {
        .enum_literal => |n| try covered.put(r.arena, ast.identName(n), {}),
        else => |e| if (e == .name_ref and std.mem.eql(u8, e.name_ref, "_") and !at.body.nameRefIsEscaped(i)) {
            has_underscore = true;
        } else {
            const val = res.exprs[@backingInt(i)].val orelse return null;
            switch (ip.key(val)) {
                .enum_tag => |t| try covered.put(r.arena, t.name, {}),
                .enum_literal => |n| try covered.put(r.arena, n, {}),
                else => return null,
            }
        },
    };
    var ty = res.exprs[@backingInt(sw.operand)].ty;
    if (ip.key(ty) == .union_tag_type) ty = ip.key(ty).union_tag_type;
    const kind = switch (ip.key(ty)) {
        .container_type => |c| c.kind,
        else => return null,
    };
    if (kind != .@"enum" and kind != .@"union") return null;
    const ns = try queries.namespaceOfType(r, ty) orelse return null;
    const tree = try r.itemTree(ns.file);
    // `{}` is void; where the value of the switch is used, `@panic` coerces to any result type
    const body = if (isStatement(at.body, at.expr) or res.exprs[@backingInt(at.expr)].ty == .void_type) "{}" else "@panic(\"TODO\")";
    var items: std.ArrayList([]const u8) = .empty;
    for (tree.containerMembers(ns.container)) |m| {
        const it = tree.items[m];
        if (it.kind != .field) continue;
        const name = it.name orelse continue;
        if (covered.contains(ast.identName(name))) continue;
        try items.append(r.arena, try std.fmt.allocPrint(r.arena, ".{f} => {s}", .{ std.zig.fmtIdP(ast.identName(name)), body }));
    }
    if (kind == .@"enum" and tree.containers[ns.container].nonexhaustive and !has_underscore) try items.append(r.arena, try std.fmt.allocPrint(r.arena, "_ => {s}", .{body}));
    if (items.items.len == 0) return null;
    const edit = try appendBeforeClose(r.arena, text, at.base + at.body.range(at.expr).start, at.base + at.body.range(at.expr).end, items.items, true) orelse return null;
    return .{ .title = "add missing switch prongs", .edits = try r.arena.dupe(Edit, &.{edit}) };
}

/// The expression is a statement of a block (or the body of a `defer` / `errdefer`), where its
/// value must be void
fn isStatement(b: *const Body, e: Body.ExprId) bool {
    for (b.exprs) |x| switch (x) {
        .block => |blk| for (blk.stmts) |s| switch (s.kind) {
            .expr, .@"defer", .@"errdefer" => |y| if (y == e) return true,
            else => {},
        },
        else => {},
    };
    return false;
}

fn missingFields(r: *Resolver, file: FileId, text: []const u8, offset: u32) resolve.Error!?Action {
    const at = try innermost(r, file, offset, .init) orelse return null;
    const init = at.body.expr(at.expr).init;
    for (init.fields) |f| if (f.name == null) return null;
    const res = try r.ctx.get(queries.Infer, .{ .owner = try r.ownerKey(file, at.item), .mode = .full });
    if (res.exprs.len != at.body.exprs.len) return null;
    // The initializer is of the payload type of an optional or error union result type (as with
    // Sema's `optEuBaseType`)
    const ip = r.ctx.db.env.ip;
    var ty = res.exprs[@backingInt(at.expr)].ty;
    while (true) switch (ip.key(ty)) {
        .optional_type => |child| ty = child,
        .error_union_type => |eu| ty = eu.payload,
        else => break,
    };
    switch (ip.key(ty)) {
        .container_type => |c| if (!c.kind.isStruct()) return null,
        else => return null,
    }
    const ns = try queries.namespaceOfType(r, ty) orelse return null;
    const tree = try r.itemTree(ns.file);
    const map = try r.ctx.get(database.syntax.FileAstIdMap, ns.file);
    var items: std.ArrayList([]const u8) = .empty;
    outer: for (tree.containerMembers(ns.container)) |m| {
        const it = tree.items[m];
        if (it.kind != .field) continue;
        const name = it.name orelse continue;
        for (init.fields) |f| if (std.mem.eql(u8, ast.identName(f.name.?), ast.identName(name))) continue :outer;
        const node = map.get(it.ast_id) orelse continue;
        if (ast.cast(ast.ContainerField, node)) |cf| if (cf.defaultValue() != null) continue;
        try items.append(r.arena, try std.fmt.allocPrint(r.arena, ".{f} = undefined", .{std.zig.fmtIdP(ast.identName(name))}));
    }
    if (items.items.len == 0) return null;
    const start = at.base + at.body.range(at.expr).start;
    const end = at.base + at.body.range(at.expr).end;
    const multiline = std.mem.indexOfScalar(u8, text[start..end], '\n') != null;
    const edit = try appendBeforeClose(r.arena, text, start, end, items.items, multiline) orelse return null;
    return .{ .title = "add missing struct fields", .edits = try r.arena.dupe(Edit, &.{edit}) };
}

/// Appends entries before the `}` of `[start, end)` (which ends with `}`): when multiline, one
/// entry per line with a trailing comma; on a single line, separated by `, ` (without a trailing
/// comma, otherwise zig fmt would expand it into multiple lines). A missing comma goes right after
/// the last element, before the `//` comments that follow it, which stay unchanged.
fn appendBeforeClose(a: Allocator, text: []const u8, start: u32, end: u32, items: []const []const u8, multiline: bool) Allocator.Error!?Edit {
    if (end == 0 or end > text.len or text[end - 1] != '}') return null;
    const close = end - 1;
    const comments_end = trimEnd(text, start, close);
    var p = comments_end;
    while (p > start) {
        const line_start: u32 = if (std.mem.lastIndexOfScalar(u8, text[0 .. p - 1], '\n')) |i| @intCast(i + 1) else 0;
        const comment = commentStart(text[line_start..p]) orelse break;
        if (line_start + comment < start) break;
        p = trimEnd(text, start, line_start + comment);
    }
    const prev = text[p - 1];
    var out: std.ArrayList(u8) = .empty;
    if (prev != ',' and prev != '{') try out.append(a, ',');
    try out.appendSlice(a, text[p..comments_end]);
    if (multiline) {
        const indent = lineIndent(text, start);
        for (items) |it| try out.print(a, "\n{s}    {s},", .{ indent, it });
        try out.print(a, "\n{s}", .{indent});
    } else {
        for (items, 0..) |it, i| try out.print(a, "{s}{s}", .{ if (i == 0) " " else ", ", it });
        try out.append(a, ' ');
    }
    return .{ .start = p, .end = close, .text = out.items };
}

/// The offset before the whitespace that ends `text[start..end]`
fn trimEnd(text: []const u8, start: u32, end: u32) u32 {
    var p = end;
    while (p > start and std.ascii.isWhitespace(text[p - 1])) p -= 1;
    return p;
}

/// Offset of the `//` comment in the source line `line`, outside string and character literals
fn commentStart(line: []const u8) ?u32 {
    const code = std.mem.trimStart(u8, line, " \t");
    // A multiline string literal line
    if (std.mem.startsWith(u8, code, "\\\\")) return null;
    var i: u32 = 0;
    var quote: ?u8 = null;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote) |q| {
            if (c == '\\') i += 1 else if (c == q) quote = null;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return i;
        }
    }
    return null;
}

/// Indentation of the line containing `offset`
fn lineIndent(text: []const u8, offset: u32) []const u8 {
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..offset], '\n')) |i| i + 1 else 0;
    var i = line_start;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    return text[line_start..i];
}

test {
    _ = @import("code_actions_test.zig");
}
