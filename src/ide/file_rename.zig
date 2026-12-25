//! Edits that keep the paths in the source valid when files are renamed or moved: `@import` and
//! `@embedFile` strings, and the paths of build scripts that are relative to the build root
//! (`b.path("src/main.zig")`) and the files listed in `.paths` of `build.zig.zon`.
//!
//! A path is compared by the file it resolves to, not by its text, and the new text is relative
//! to the new directory of the file it is written in. Only string literals are edited: a path
//! that is computed (`"src/" ++ name`, a constant, a loop over names) is left alone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../syntax/ast.zig");
const SyntaxNode = ast.SyntaxNode;
const syntax = @import("../syntax/queries.zig");
const FileIndex = @import("../syntax/FileIndex.zig");
const StringLiterals = @import("../syntax/StringLiterals.zig");
const ModuleGraph = @import("../names/ModuleGraph.zig");
const resolve = @import("../names/resolve.zig");
const Resolver = resolve.Resolver;
const Vfs = @import("../base/Vfs.zig");
const FileId = Vfs.FileId;
const search = @import("../ide_db/search.zig");
const context = @import("context.zig");
const manifest = @import("manifest.zig");
const rename = @import("rename.zig");

/// New path (absolute, normalized) of each renamed or moved file
pub const Moves = std.AutoArrayHashMapUnmanaged(FileId, []const u8);

/// The functions of `std.Build` whose first argument after the builder is a path, or a list of
/// paths, relative to the build root
const build_functions = [_][]const u8{ "path", "pathList", "installFile", "installBinFile", "installLibFile" };

pub const Edits = struct {
    /// Sorted by path; a file without edits is left out
    files: []const rename.FileEdits,
    /// The files among them with an edited `@import` or `@embedFile` string: such a string is a
    /// path only when the file's module imports no module under that name, which is not known
    /// while the file's project is not loaded
    imports: []const FileId,
    /// Set when a renamed or moved file requires changing a literal that resolves as a named
    /// module in one of the file's modules and as a relative file in another (no single string
    /// can preserve both targets)
    conflict: ?rename.Problem = null,
};

/// The edits in `files` (files that may be edited) for `moves`. They apply to the files before
/// they are moved.
pub fn edits(r: *Resolver, files: []const FileId, moves: *const Moves) resolve.Error!Edits {
    const roots = try buildRoots(r, files, moves);
    var out: std.ArrayList(rename.FileEdits) = .empty;
    var imports: std.ArrayList(FileId) = .empty;
    for (try search.byPath(r, files)) |file| {
        const path = r.ctx.db.env.vfs.path(file);
        const is_manifest = std.mem.eql(u8, std.fs.path.basename(path), "build.zig.zon");
        if (is_manifest) {
            // Its paths cannot leave the directory it moves to, which no edit here can ensure
            if (moves.get(file)) |new| if (!std.mem.eql(u8, new, path)) continue;
        } else if (std.mem.endsWith(u8, path, ".zon")) continue;
        const dir = std.fs.path.dirname(path) orelse continue;
        const new_dir = std.fs.path.dirname(moves.get(file) orelse path) orelse continue;
        const relocated = !std.mem.eql(u8, dir, new_dir);
        const build_roots: []const BuildRoot = if (roots.get(file)) |list| list.items else &.{};
        const root_moved = for (build_roots) |b| {
            if (!std.mem.eql(u8, b.old, b.new)) break true;
        } else false;
        if (!relocated and !root_moved and !try mentions(r, file, moves)) continue;
        var scan: Scan = .{
            .r = r,
            .moves = moves,
            .file = file,
            .dir = dir,
            .new_dir = new_dir,
            .build_roots = build_roots,
        };
        const root = (try r.ctx.get(syntax.ParseFile, file)).rootNode();
        if (is_manifest) try scan.walkManifest(root) else try scan.walk(root);
        if (scan.conflict) |conflict| return .{ .files = &.{}, .imports = &.{}, .conflict = conflict };
        if (scan.out.items.len != 0) try out.append(r.arena, .{ .file = file, .edits = scan.out.items });
        if (scan.edits_import) try imports.append(r.arena, file);
    }
    return .{ .files = out.items, .imports = imports.items };
}

/// Whether a string literal of `file` ends with the name of a moved file: a path to one does
fn mentions(r: *Resolver, file: FileId, moves: *const Moves) resolve.Error!bool {
    const list = try r.ctx.get(StringLiterals.Query, file);
    for (list.literals) |l| for (moves.keys()) |m| {
        if (std.ascii.endsWithIgnoreCase(l.value, std.fs.path.basename(r.ctx.db.env.vfs.path(m)))) return true;
    };
    return false;
}

/// A build root before and after the moves
const BuildRoot = struct { old: []const u8, new: []const u8 };

const BuildRoots = std.AutoHashMapUnmanaged(FileId, std.ArrayList(BuildRoot));

/// The build roots each build script may run with: the directory of every `build.zig` that is the
/// file itself or imports it through relative paths. It moves with the `build.zig`.
fn buildRoots(r: *Resolver, files: []const FileId, moves: *const Moves) resolve.Error!BuildRoots {
    var known: std.AutoHashMapUnmanaged(FileId, void) = .empty;
    for (files) |f| try known.put(r.arena, f, {});
    var out: BuildRoots = .empty;
    for (files) |build_file| {
        const path = r.ctx.db.env.vfs.path(build_file);
        if (!std.mem.eql(u8, std.fs.path.basename(path), "build.zig")) continue;
        const root: BuildRoot = .{
            .old = std.fs.path.dirname(path) orelse continue,
            .new = std.fs.path.dirname(moves.get(build_file) orelse path) orelse continue,
        };
        var seen: std.AutoArrayHashMapUnmanaged(FileId, void) = .empty;
        try seen.put(r.arena, build_file, {});
        var i: usize = 0;
        while (i < seen.count()) : (i += 1) {
            const f = seen.keys()[i];
            const gop = try out.getOrPut(r.arena, f);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(r.arena, root);
            const dir = std.fs.path.dirname(r.ctx.db.env.vfs.path(f)) orelse continue;
            for ((try r.ctx.get(FileIndex.ImportStrings, f)).imports) |name| {
                if (!std.mem.endsWith(u8, name, ".zig")) continue;
                const target = try Vfs.resolve(.native, r.arena, dir, name) orelse continue;
                const id = try r.ctx.db.env.vfs.lookup(target) orelse continue;
                if (known.contains(id)) try seen.put(r.arena, id, {});
            }
        }
    }
    return out;
}

const Scan = struct {
    r: *Resolver,
    moves: *const Moves,
    file: FileId,
    /// Directory of `file` before and after the move
    dir: []const u8,
    new_dir: []const u8,
    build_roots: []const BuildRoot,
    out: std.ArrayList(rename.Edit) = .empty,
    /// An `@import` or `@embedFile` string is edited (see `Edits.imports`)
    edits_import: bool = false,
    conflict: ?rename.Problem = null,

    fn walk(s: *Scan, node: SyntaxNode) resolve.Error!void {
        if (s.conflict != null) return;
        if (ast.cast(ast.BuiltinCall, node)) |call| {
            try s.builtinCall(call);
            if (s.conflict != null) return;
        } else if (s.build_roots.len != 0) {
            if (ast.cast(ast.CallExpr, node)) |call| try s.buildCall(call);
        }
        var it = node.children();
        while (it.nextNode()) |c| {
            try s.walk(c);
            if (s.conflict != null) return;
        }
    }

    /// Edits the elements of `.paths` that name a moved file. An element that names a directory
    /// stays, and so does one whose file leaves the build root, which no package can include
    fn walkManifest(s: *Scan, node: SyntaxNode) resolve.Error!void {
        if (try literal(s.r.arena, node)) |lit| {
            const t = try s.target(s.dir, lit.value) orelse return;
            if (!t.moved or !s.r.ctx.db.env.vfs.isUnder(t.new, s.dir)) return;
            if (try manifest.pathKindAt(s.r, s.file, node.firstToken().?) != .included) return;
            if (try s.replacement(lit, s.dir, t)) |edit| try s.out.append(s.r.arena, edit);
            return;
        }
        var it = node.children();
        while (it.nextNode()) |c| try s.walkManifest(c);
    }

    fn builtinCall(s: *Scan, call: ast.BuiltinCall) resolve.Error!void {
        const name = (call.name() orelse return).text;
        const is_import = std.mem.eql(u8, name, "@import");
        if (!is_import and !std.mem.eql(u8, name, "@embedFile")) return;
        var args = call.args();
        const lit = try literal(s.r.arena, args.next() orelse return) orelse return;
        if (is_import and !isSource(lit.value)) return;
        const graph = try s.r.ctx.get(ModuleGraph.Input, {});
        const match: ModuleMatch = if (graph) |g| moduleMatch(g, s.file, lit.value) else .none;
        // Exclusively a named module in every module the file belongs to: leave alone
        if (match == .all) return;
        const t = try s.target(s.dir, lit.value) orelse return;
        // The compiler accepts only these extensions in a path to import
        if (is_import and !isSource(t.new)) return;
        // A string that names no file may name a module of a project that is not loaded
        if (!t.moved and !s.exists(t.old)) return;
        var edit = try s.replacement(lit, s.new_dir, t) orelse return;
        if (match == .some) {
            // At least one module resolves this literal as a named module and at least one as the
            // relative file being moved: no single string literal can preserve both targets
            s.conflict = .{
                .file = s.file,
                .offset = lit.start,
                .message = try std.fmt.allocPrint(
                    s.r.arena,
                    "`{s}` names a module in one compilation and a relative file in another, so no single path preserves both",
                    .{lit.value},
                ),
            };
            return;
        }
        // The new path must not be the name of a module in any module the file belongs to either
        if (graph) |g| {
            const path = std.zig.string_literal.parseAlloc(s.r.arena, edit.text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidLiteral => unreachable,
            };
            // The compiler matches a name against the module's imports by exact string, so a module
            // literally named `./x.zig` shadows the path too: add another `./` until it is a path
            if (moduleMatch(g, s.file, path) != .none) {
                var prefix: []const u8 = "./";
                var candidate = try std.fmt.allocPrint(s.r.arena, "./{s}", .{path});
                while (moduleMatch(g, s.file, candidate) != .none) {
                    prefix = try std.fmt.allocPrint(s.r.arena, "./{s}", .{prefix});
                    candidate = try std.fmt.allocPrint(s.r.arena, "./{s}", .{candidate});
                }
                edit.text = try std.fmt.allocPrint(s.r.arena, "\"{s}{s}", .{ prefix, edit.text[1..] });
            }
        }
        try s.out.append(s.r.arena, edit);
        s.edits_import = true;
    }

    const ModuleMatch = enum { none, some, all };

    /// How `name` is classified across the modules `file` belongs to: `.all` when every module
    /// resolves it as a named module (including an entry whose root file is unknown, such as a
    /// generated file, or a context name `std` / `builtin` / `root` whose target resolves),
    /// `.some` when some modules resolve it as a named module and others treat it as a relative
    /// path, and `.none` when no module defines it as a named module.
    fn moduleMatch(graph: *const ModuleGraph, file: FileId, name: []const u8) ModuleMatch {
        if (ModuleGraph.isContextName(name)) {
            return if (graph.importTarget(file, name) != null) .all else .none;
        }
        const e = graph.entry(file) orelse return .none;
        var has_named = false;
        var has_relative = false;
        for ([_][]const u32{ &.{e.module}, e.others }) |modules| for (modules) |m| {
            if (graph.moduleImport(m, name) != null) {
                has_named = true;
            } else {
                has_relative = true;
            }
        };
        if (has_named and has_relative) return .some;
        return if (has_named) .all else .none;
    }

    fn buildCall(s: *Scan, call: ast.CallExpr) resolve.Error!void {
        const access = ast.cast(ast.FieldAccess, call.callee() orelse return) orelse return;
        const name = ast.identName((access.name() orelse return).text);
        for (build_functions) |f| {
            if (std.mem.eql(u8, f, name)) break;
        } else return;
        // `b.path(p)`, or `std.Build.path(b, p)`
        var found: [2]std.ArrayList(rename.Edit) = .{ .empty, .empty };
        var args = call.args();
        for (&found) |*list| {
            const arg = args.next() orelse break;
            if (ast.cast(ast.PrefixExpr, arg)) |list_ptr| {
                const init = ast.cast(ast.InitExpr, list_ptr.operand() orelse continue) orelse continue;
                var items = init.items();
                while (items.next()) |item| if (try s.buildPath(item)) |edit| try list.append(s.r.arena, edit);
            } else if (try s.buildPath(arg)) |edit| try list.append(s.r.arena, edit);
        }
        if (found[0].items.len == 0 and found[1].items.len == 0) return;
        const bound = try s.buildMethod(call.syntax) orelse return;
        try s.out.appendSlice(s.r.arena, found[@intFromBool(!bound)].items);
    }

    /// Whether the call is a method call (the builder is not among the arguments), when it calls a
    /// function declared at the top level of `std/Build.zig`; null for other functions, such as
    /// `std.Build.Dependency.path`, whose path is relative to the dependency
    fn buildMethod(s: *Scan, node: SyntaxNode) resolve.Error!?bool {
        const r = s.r;
        const a = try context.atSeeded(r, s.file, node.offset, false) orelse return null;
        const call = for (a.body.exprs, a.body.expr_ranges) |e, range| {
            if (e == .call and a.node.offset + range.start == node.offset and a.node.offset + range.end == node.range().end) break e.call;
        } else return null;
        const callee = try context.callee(r, a, call.callee) orelse return null;
        const it = switch (callee.def) {
            .item => |it| it,
            else => return null,
        };
        if ((try r.itemTree(it.file)).items[it.item].container != 0) return null;
        const std_root = try r.resolveImport(s.file, "std") orelse return null;
        const std_dir = std.fs.path.dirname(r.ctx.db.env.vfs.path(std_root)) orelse return null;
        const build_file = try std.fs.path.join(r.arena, &.{ std_dir, "Build.zig" });
        return if (r.ctx.db.env.vfs.samePath(r.ctx.db.env.vfs.path(it.file), build_file)) callee.bound else null;
    }

    /// The edit of a path relative to the build root, when the file or directory it names or the
    /// build root moves. A script that may run with several build roots is edited only when the
    /// same text is right for all of them: those under which the path names something, and those
    /// under which it names something only after the moves.
    fn buildPath(s: *Scan, arg: SyntaxNode) resolve.Error!?rename.Edit {
        const lit = try literal(s.r.arena, arg) orelse return null;
        var found: ?rename.Edit = null;
        var unchanged = false;
        for (s.build_roots) |root| {
            const t = try s.target(root.old, lit.value) orelse return null;
            if (!t.moved and !s.exists(t.old)) {
                if (try s.filled(root.new, lit.value)) unchanged = true;
                continue;
            }
            const edit = try s.replacement(lit, root.new, t) orelse {
                unchanged = true;
                continue;
            };
            if (found) |f| if (!std.mem.eql(u8, f.text, edit.text)) return null;
            found = edit;
        }
        return if (unchanged) null else found;
    }

    /// Whether `path`, relative to directory `dir`, names something after the moves
    fn filled(s: *Scan, dir: []const u8, path: []const u8) resolve.Error!bool {
        const place = try Vfs.resolve(.native, s.r.arena, dir, path) orelse return false;
        const vfs = s.r.ctx.db.env.vfs;
        for (s.moves.values()) |new| if (vfs.samePath(new, place)) return true;
        if (try vfs.lookup(place)) |id| if (s.moves.contains(id)) return false;
        return s.exists(place);
    }

    /// The file a path names: its path before and after the moves
    const Target = struct { old: []const u8, new: []const u8, moved: bool };

    /// The file that `path`, relative to directory `dir`, names; null for absolute paths
    fn target(s: *Scan, dir: []const u8, path: []const u8) resolve.Error!?Target {
        if (path.len == 0 or std.fs.path.isAbsolute(path)) return null;
        const old = try Vfs.resolve(.native, s.r.arena, dir, path) orelse return null;
        if (try s.r.ctx.db.env.vfs.lookup(old)) |id| if (s.moves.get(id)) |new| return .{ .old = old, .new = new, .moved = true };
        return .{ .old = old, .new = old, .moved = false };
    }

    /// The edit that makes `lit`, relative to `dir` after the moves, name `t.new`; null when it
    /// does already, or when no relative path leads there (another drive on Windows)
    fn replacement(s: *Scan, lit: Literal, dir: []const u8, t: Target) resolve.Error!?rename.Edit {
        const a = s.r.arena;
        if (try Vfs.resolve(.native, a, dir, lit.value)) |now| if (std.mem.eql(u8, now, t.new)) return null;
        const path = try std.fs.path.relativeAlloc(a, dir, null, dir, t.new);
        if (path.len == 0 or std.fs.path.isAbsolute(path)) return null;
        if (std.fs.path.sep == '\\') std.mem.replaceScalar(u8, path, '\\', '/');
        if (std.mem.eql(u8, path, lit.value)) return null;
        return .{ .start = lit.start, .end = lit.end, .text = try std.fmt.allocPrint(a, "\"{f}\"", .{std.zig.fmtString(path)}) };
    }

    fn exists(s: *Scan, path: []const u8) bool {
        const io = s.r.ctx.db.env.vfs.io;
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }
};

const Literal = struct { value: []const u8, start: u32, end: u32 };

/// `node` as a single `"..."` literal; null for any other expression
fn literal(a: Allocator, node: SyntaxNode) Allocator.Error!?Literal {
    if (node.kind() != .literal) return null;
    const t = node.firstToken() orelse return null;
    if (t.kind != .string_literal) return null;
    const value = std.zig.string_literal.parseAlloc(a, t.text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return null,
    };
    return .{ .value = value, .start = t.range().start, .end = t.range().end };
}

pub fn isSource(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon");
}

/// The new path of a file known as `known`, which the client calls `old` and renames to `new`
/// (all normalized). The client may spell the directories differently from the path the file is
/// known by (through a symbolic link); the new path then follows the known spelling, so that
/// relative paths between the two can be computed.
pub fn newPath(a: Allocator, known: []const u8, old: []const u8, new: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, known, old)) return new;
    // The directory that contains both, including its separator
    var common: usize = 0;
    const len = @min(old.len, new.len);
    for (old[0..len], new[0..len], 0..) |x, y, i| {
        if (x != y) break;
        if (std.fs.path.isSep(x)) common = i + 1;
    }
    const rest = old[common..];
    if (common == 0 or !std.ascii.endsWithIgnoreCase(known, rest)) return new;
    // `rest` starts at a directory or file name: it must not match the end of a longer name
    const kept = known.len - rest.len;
    if (kept == 0 or !std.fs.path.isSep(known[kept - 1])) return new;
    return std.mem.concat(a, u8, &.{ known[0..kept], new[common..] });
}

test newPath {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const native = @import("../util/test_path.zig").native;
    try std.testing.expectEqualStrings(native("/w/b.zig"), try newPath(a, native("/w/a.zig"), native("/w/a.zig"), native("/w/b.zig")));
    // `/link` is a symbolic link to `/real`
    try std.testing.expectEqualStrings(native("/real/y/b.zig"), try newPath(a, native("/real/x/a.zig"), native("/link/x/a.zig"), native("/link/y/b.zig")));
    // `/link/d` is a symbolic link to `/real/real_d`, whose name ends with the name of the link
    try std.testing.expectEqualStrings(native("/link/e/b.zig"), try newPath(a, native("/real/real_d/a.zig"), native("/link/d/a.zig"), native("/link/e/b.zig")));
    try std.testing.expectEqualStrings(native("/other/b.zig"), try newPath(a, native("/real/x/a.zig"), native("/link/x/a.zig"), native("/other/b.zig")));
}

test "named module guards protect known and unresolved roots for @import and @embedFile" {
    // Prevents an unresolved named module root (such as a generated `WriteFiles` module) from
    // falling back to a sibling file on rename for either `@import` or `@embedFile`
    const testing = std.testing;
    const World = @import("../names/resolve_test.zig").World;
    const native = @import("../util/test_path.zig").native;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const src =
        \\const imp_named = @import("named.zig");
        \\const emb_named = @embedFile("named.zig");
        \\const imp_pending = @import("pending.zig");
        \\const emb_pending = @embedFile("pending.zig");
        \\const imp_other = @import("other.zig");
        \\const emb_other = @embedFile("other.zig");
        \\
    ;
    const main = (try w.add("/p/src/main.zig", src)).file;
    const named_sibling = (try w.add("/p/src/named.zig", "")).file;
    const pending_sibling = (try w.add("/p/src/pending.zig", "")).file;
    const other_sibling = (try w.add("/p/src/other.zig", "")).file;
    const mod_named = (try w.add("/p/other/named.zig", "")).file;
    try w.setGraph(
        null,
        &.{
            .{ .root = main, .imports = &.{
                .{ .name = "named.zig", .module = 1 },
                .{ .name = "pending.zig", .module = 2 },
            } },
            .{ .root = mod_named, .imports = &.{} },
            .{ .root = null, .imports = &.{} },
        },
        &.{.{ .file = main, .module = 0, .compile = 0 }},
    );
    var ctx = w.db.beginRead(w.arena.allocator());
    defer ctx.end();
    var r: Resolver = .{ .ctx = &ctx, .arena = w.arena.allocator() };
    const a = w.arena.allocator();

    // Known named module: neither `@import` nor `@embedFile` is rewritten for a sibling rename
    {
        var moves: Moves = .empty;
        try moves.put(a, named_sibling, native("/p/src/renamed.zig"));
        const res = try edits(&r, &.{main}, &moves);
        try testing.expectEqual(0, res.files.len);
    }
    // Unresolved named module root: neither `@import` nor `@embedFile` is rewritten for a sibling
    {
        var moves: Moves = .empty;
        try moves.put(a, pending_sibling, native("/p/src/renamed.zig"));
        const res = try edits(&r, &.{main}, &moves);
        try testing.expectEqual(0, res.files.len);
    }
    // Renaming onto a known module name prefixes `./` for both `@import` and `@embedFile`
    {
        var moves: Moves = .empty;
        try moves.put(a, other_sibling, native("/p/src/named.zig"));
        const res = try edits(&r, &.{main}, &moves);
        try testing.expectEqual(1, res.files.len);
        try testing.expectEqual(2, res.files[0].edits.len);
        try testing.expectEqualStrings("\"./named.zig\"", res.files[0].edits[0].text);
        try testing.expectEqualStrings("\"./named.zig\"", res.files[0].edits[1].text);
    }
    // Renaming onto an unresolved module name also prefixes `./` for both `@import` and `@embedFile`
    {
        var moves: Moves = .empty;
        try moves.put(a, other_sibling, native("/p/src/pending.zig"));
        const res = try edits(&r, &.{main}, &moves);
        try testing.expectEqual(1, res.files.len);
        try testing.expectEqual(2, res.files[0].edits.len);
        try testing.expectEqualStrings("\"./pending.zig\"", res.files[0].edits[0].text);
        try testing.expectEqualStrings("\"./pending.zig\"", res.files[0].edits[1].text);
    }
}

test "rename onto a module name that also exists as ./name adds another ./" {
    const testing = std.testing;
    const World = @import("../names/resolve_test.zig").World;
    const native = @import("../util/test_path.zig").native;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const main = (try w.add("/p/src/main.zig", "const o = @import(\"other.zig\");\nconst e = @embedFile(\"other.zig\");\n")).file;
    const other = (try w.add("/p/src/other.zig", "")).file;
    const mod = (try w.add("/p/mod/m.zig", "")).file;
    try w.setGraph(
        null,
        &.{
            .{ .root = main, .imports = &.{
                .{ .name = "named.zig", .module = 1 },
                .{ .name = "./named.zig", .module = 2 },
            } },
            .{ .root = mod, .imports = &.{} },
            .{ .root = null, .imports = &.{} },
        },
        &.{.{ .file = main, .module = 0, .compile = 0 }},
    );
    var ctx = w.db.beginRead(w.arena.allocator());
    defer ctx.end();
    var r: Resolver = .{ .ctx = &ctx, .arena = w.arena.allocator() };
    const a = w.arena.allocator();
    var moves: Moves = .empty;
    try moves.put(a, other, native("/p/src/named.zig"));
    const res = try edits(&r, &.{main}, &moves);
    try testing.expectEqual(1, res.files.len);
    try testing.expectEqual(2, res.files[0].edits.len);
    try testing.expectEqualStrings("\"././named.zig\"", res.files[0].edits[0].text);
    try testing.expectEqualStrings("\"././named.zig\"", res.files[0].edits[1].text);
}

test "shared file with mixed relative and named contexts reports a conflict only when the relative path would change" {
    // Prevents silently skipping a mixed-context `@embedFile` or `@import` when renaming the
    // relative sibling would break the relative module, while allowing homogeneous and unaffected
    // renames
    const testing = std.testing;
    const World = @import("../names/resolve_test.zig").World;
    const native = @import("../util/test_path.zig").native;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const shared_src = "const e = @embedFile(\"pending.zig\");\nconst o = @import(\"other.zig\");\n";
    const shared = (try w.add("/p/src/shared.zig", shared_src)).file;
    const pending_sibling = (try w.add("/p/src/pending.zig", "")).file;
    const other_sibling = (try w.add("/p/src/other.zig", "")).file;

    // Mixed contexts: module 0 resolves `"pending.zig"` relatively; module 1 defines `"pending.zig"`
    // with an unknown root
    try w.setGraph(
        null,
        &.{
            .{ .root = shared, .imports = &.{} },
            .{ .root = shared, .imports = &.{.{ .name = "pending.zig", .module = 2 }} },
            .{ .root = null, .imports = &.{} },
        },
        &.{.{ .file = shared, .module = 0, .others = &.{1}, .compile = 0 }},
    );
    {
        var ctx = w.db.beginRead(w.arena.allocator());
        defer ctx.end();
        var r: Resolver = .{ .ctx = &ctx, .arena = w.arena.allocator() };
        const a = w.arena.allocator();

        // Renaming the sibling requires changing `"pending.zig"` in module 0 but cannot without
        // breaking module 1 -> explicit conflict pointing at the literal
        var moves: Moves = .empty;
        try moves.put(a, pending_sibling, native("/p/src/renamed.zig"));
        const res = try edits(&r, &.{shared}, &moves);
        try testing.expectEqual(0, res.files.len);
        const conflict = res.conflict orelse return error.ExpectedConflict;
        try testing.expectEqual(shared, conflict.file);
        try testing.expectEqual(@as(u32, @intCast(std.mem.indexOf(u8, shared_src, "\"pending.zig\"").?)), conflict.offset);

        // Renaming an unrelated file does not trigger a conflict
        var unrelated: Moves = .empty;
        try unrelated.put(a, other_sibling, native("/p/src/renamed_other.zig"));
        const ok = try edits(&r, &.{shared}, &unrelated);
        try testing.expectEqual(@as(?rename.Problem, null), ok.conflict);
        try testing.expectEqual(1, ok.files.len);
        try testing.expectEqualStrings("\"renamed_other.zig\"", ok.files[0].edits[0].text);

        // Moving `shared.zig` and `pending.zig` together keeps `"pending.zig"` valid -> no conflict
        var together: Moves = .empty;
        try together.put(a, shared, native("/p/new/shared.zig"));
        try together.put(a, pending_sibling, native("/p/new/pending.zig"));
        try together.put(a, other_sibling, native("/p/new/other.zig"));
        const moved_together = try edits(&r, &.{shared}, &together);
        try testing.expectEqual(@as(?rename.Problem, null), moved_together.conflict);
        try testing.expectEqual(0, moved_together.files.len);
    }

    // Homogeneous all-named control: both modules define `"pending.zig"` (unknown root) -> skip
    // cleanly with no conflict
    try w.setGraph(
        null,
        &.{
            .{ .root = shared, .imports = &.{.{ .name = "pending.zig", .module = 2 }} },
            .{ .root = shared, .imports = &.{.{ .name = "pending.zig", .module = 2 }} },
            .{ .root = null, .imports = &.{} },
        },
        &.{.{ .file = shared, .module = 0, .others = &.{1}, .compile = 0 }},
    );
    {
        var ctx = w.db.beginRead(w.arena.allocator());
        defer ctx.end();
        var r: Resolver = .{ .ctx = &ctx, .arena = w.arena.allocator() };
        var moves: Moves = .empty;
        try moves.put(w.arena.allocator(), pending_sibling, native("/p/src/renamed.zig"));
        const res = try edits(&r, &.{shared}, &moves);
        try testing.expectEqual(@as(?rename.Problem, null), res.conflict);
        try testing.expectEqual(0, res.files.len);
    }

    // Homogeneous all-relative control: neither module defines `"pending.zig"` -> rewrite cleanly
    try w.setGraph(
        null,
        &.{
            .{ .root = shared, .imports = &.{} },
            .{ .root = shared, .imports = &.{} },
        },
        &.{.{ .file = shared, .module = 0, .others = &.{1}, .compile = 0 }},
    );
    {
        var ctx = w.db.beginRead(w.arena.allocator());
        defer ctx.end();
        var r: Resolver = .{ .ctx = &ctx, .arena = w.arena.allocator() };
        var moves: Moves = .empty;
        try moves.put(w.arena.allocator(), pending_sibling, native("/p/src/renamed.zig"));
        const res = try edits(&r, &.{shared}, &moves);
        try testing.expectEqual(@as(?rename.Problem, null), res.conflict);
        try testing.expectEqual(1, res.files.len);
        try testing.expectEqualStrings("\"renamed.zig\"", res.files[0].edits[0].text);
    }
}
