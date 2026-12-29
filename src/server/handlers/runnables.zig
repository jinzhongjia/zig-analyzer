//! Runnables: the `pub fn main` and `test` declarations of a file, each with the zig command that
//! runs it and, when it can be debugged, the command that builds the executable to debug
//! (`zig-analyzer/runnables`), and the code lenses that offer them (`textDocument/codeLens`).
//!
//! The server only computes the commands; the client runs them (in a terminal, a task, or a
//! debugger), since the server has no terminal and no debugger. In a build.zig project the
//! commands come from the build graph: a `pub fn main` in the root file of an executable is run
//! by the top-level steps that run that executable (`b.addRunArtifact`) and debugged through the
//! step that installs it; the tests of a file are run by the top-level steps that run a test
//! compilation whose root module contains the file. `zig build` cannot run a single test unless
//! build.zig declares a `test-filter` option, so a single test is otherwise run with `zig test`
//! on the file, which is right only when the file needs nothing from build.zig: it imports only
//! the standard library, `builtin`, `root`, and files by relative path that do the same.

const std = @import("std");
const Allocator = std.mem.Allocator;
const za = @import("../../zig_analyzer.zig");
const types = za.lsp.types;
const database = @import("../../database.zig");
const Db = database.Db;
const syntax_q = database.syntax;
const FileIndex = za.syntax.FileIndex;
const ItemTree = za.syntax.ItemTree;
const ast = za.syntax.ast;
const ProjectModel = za.base.ProjectModel;
const FileId = za.base.Vfs.FileId;
const offsets = za.util.offsets;

const Server = @import("../Server.zig");
const project_set = @import("../project_set.zig");
const Workspace = @import("../Workspace.zig");
const CompileSet = za.diagnostics.compile_set;
const HandlerError = Server.HandlerError;

/// Client-side commands of the code lenses: their argument is a `Runnable`
pub const run_command = "zig-analyzer.run";
pub const debug_command = "zig-analyzer.debug";

/// A program with its arguments, run in `cwd`
pub const Command = struct {
    program: []const u8,
    args: []const []const u8,
    cwd: []const u8,
    /// Environment variables to set on top of the client's own: the zig environment the server
    /// applies (`ZIG_LIB_DIR` and `ZIG_GLOBAL_CACHE_DIR` of `zig.lib_path` / `zig.global_cache_path`)
    env: []const EnvVar = &.{},
};

pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// The variables a configured lib directory or global cache directory put in the environment zig
/// runs in
fn envVars(arena: Allocator, env: ?*const za.project.ZigEnv) Allocator.Error![]const EnvVar {
    const map = (env orelse return &.{}).childEnviron() orelse return &.{};
    var out: std.ArrayList(EnvVar) = .empty;
    for ([_][]const u8{ "ZIG_LIB_DIR", "ZIG_GLOBAL_CACHE_DIR" }) |name| {
        if (map.get(name)) |value| try out.append(arena, .{ .name = name, .value = try arena.dupe(u8, value) });
    }
    return out.items;
}

/// `args` without a `-Dtest-filter=` option
fn withoutTestFilter(arena: Allocator, args: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args) |a| if (!std.mem.startsWith(u8, a, "-Dtest-filter=")) try out.append(arena, a);
    return out.items;
}

pub const Runnable = struct {
    /// What it runs, for the user: `zig build run`, `test "adds"`
    label: []const u8,
    kind: Kind,
    /// The declaration it runs (the first test of the file for a step that runs all of them)
    range: types.Range,
    command: Command,
    /// How to debug it: run `build`, then start `program` in a debugger in `build.cwd`. The
    /// directory of `program` must exist before `build` runs. Null when it cannot be debugged
    debug: ?Debug = null,

    pub const Kind = enum { run, @"test" };
};

pub const Debug = struct {
    build: Command,
    program: []const u8,
};

pub const DocumentParams = struct { textDocument: types.TextDocumentIdentifier };

/// A `pub fn main` or a `test` declaration, by byte range
const Entry = struct {
    kind: Runnable.Kind,
    /// The `--test-filter` that selects the test (`test.<name>`, `decltest.<name>`); null for
    /// `main` and for a test without a name
    filter: ?[]const u8,
    /// `filter` starts at the root of the file: the names of all containers around the test are in
    /// it, so a file prefix makes it a full name
    chain_complete: bool = false,
    /// The test's name as written (`"adds"`, `foo`)
    name: ?[]const u8,
    start: u32,
    end: u32,
};

/// The `pub fn main` of the file (a member of the file itself) and its tests (in any container)
fn entries(arena: Allocator, items: *const ItemTree, map: *const ItemTree.AstIdMap) Allocator.Error![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (items.items) |item| {
        const is_main = item.kind == .@"fn" and item.container == 0 and item.flags.is_pub and
            item.name != null and std.mem.eql(u8, item.name.?, "main");
        if (!is_main and item.kind != .@"test") continue;
        const node = map.get(item.ast_id) orelse continue;
        var entry: Entry = .{ .kind = if (is_main) .run else .@"test", .filter = null, .name = item.name, .start = declStart(node), .end = node.range().end };
        if (!is_main) if (item.name) |name| {
            // The containers around the test, outermost first: the compiler names a test
            // `<file>.<containers>.test.<name>` and a filter matches by substring
            var chain: std.ArrayList([]const u8) = .empty;
            var complete = true;
            var cont = item.container;
            while (cont != 0) {
                const cn = items.containers[cont];
                if (cn.name) |n| try chain.append(arena, n) else {
                    complete = false;
                    break;
                }
                cont = if (cn.parent_item) |pi| items.items[pi].container else break;
            }
            std.mem.reverse([]const u8, chain.items);
            const prefix = if (chain.items.len == 0) "" else try std.mem.concat(arena, u8, &.{ try std.mem.join(arena, ".", chain.items), "." });
            entry.chain_complete = complete;
            entry.filter = if (name.len >= 2 and name[0] == '"')
                // The name of a test is the value of its string literal
                if (std.zig.string_literal.parseAlloc(arena, name)) |value| try std.fmt.allocPrint(arena, "{s}test.{s}", .{ prefix, value }) else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                }
            else
                try std.fmt.allocPrint(arena, "{s}decltest.{s}", .{ prefix, name });
        };
        try out.append(arena, entry);
    }
    std.sort.pdq(Entry, out.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return a.start < b.start;
        }
    }.lessThan);
    return out.items;
}

/// The filter of `e` with the namespace of its file (`util.x` for `util/x.zig` in a module rooted
/// in the same directory): the compiler's full name, which other files and containers do not match
fn qualified(arena: Allocator, file_prefix: ?[]const u8, e: Entry) Allocator.Error!?[]const u8 {
    const filter = e.filter orelse return null;
    const fp = file_prefix orelse return filter;
    if (!e.chain_complete) return filter;
    return try std.fmt.allocPrint(arena, "{s}.{s}", .{ fp, filter });
}

/// The namespace of `path` in the module rooted in `root_file`; null when it is not below it
fn fileNamespace(arena: Allocator, root_file: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, root_file, path)) return try arena.dupe(u8, std.fs.path.stem(path));
    const dir = std.fs.path.dirname(root_file) orelse return null;
    if (path.len <= dir.len + 1 or !std.mem.startsWith(u8, path, dir) or (path[dir.len] != '/' and path[dir.len] != '\\')) return null;
    const rel = path[dir.len + 1 ..];
    if (!std.mem.endsWith(u8, rel, ".zig")) return null;
    const out = try arena.dupe(u8, rel[0 .. rel.len - 4]);
    for (out) |*ch| if (ch.* == '/' or ch.* == '\\') {
        ch.* = '.';
    };
    return out;
}

/// Where a declaration starts after its doc comments
fn declStart(node: ast.SyntaxNode) u32 {
    var it = node.children();
    while (it.next()) |e| {
        if (e == .token and (e.token.kind == .doc_comment or e.token.kind == .whitespace or e.token.kind == .line_comment)) continue;
        return e.range().start;
    }
    return node.range().start;
}

/// Whether `zig test` / `zig run` on the file compiles the same code as the build: the file and
/// the files it imports by relative path import nothing but `std`, `builtin`, `root`, and relative
/// paths
fn standalone(server: *Server, ctx: *Db.Ctx, arena: Allocator, file: FileId, path_imports: *std.ArrayList([]const u8)) !bool {
    // `zig run` / `zig test` on the file make its directory the module root: an import outside it
    // is rejected by the compiler
    const root_dir = std.fs.path.dirname(server.vfs.path(file)) orelse return false;
    var seen: std.AutoHashMapUnmanaged(FileId, void) = .empty;
    var stack: std.ArrayList(FileId) = .empty;
    try stack.append(arena, file);
    try seen.put(arena, file, {});
    while (stack.pop()) |f| {
        const path = server.vfs.path(f);
        if (std.mem.endsWith(u8, path, ".zon")) continue;
        const dir = std.fs.path.dirname(path) orelse continue;
        for ((try ctx.get(FileIndex.ImportStrings, f)).imports) |imp| {
            if (std.mem.eql(u8, imp, "std") or std.mem.eql(u8, imp, "builtin") or std.mem.eql(u8, imp, "root")) continue;
            if (!std.mem.endsWith(u8, imp, ".zig") and !std.mem.endsWith(u8, imp, ".zon")) return false;
            const resolved = try za.base.Vfs.resolve(.native, arena, dir, imp) orelse return false;
            if (!isInside(root_dir, resolved)) return false;
            try path_imports.append(arena, imp);
            const target = try server.vfs.intern(resolved);
            if ((try seen.getOrPut(arena, target)).found_existing) continue;
            try stack.append(arena, target);
        }
    }
    return true;
}

/// Whether `path` is below directory `dir`, by path components
fn isInside(dir: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return false;
    if (std.fs.path.isSep(dir[dir.len - 1])) return true;
    return std.fs.path.isSep(path[dir.len]);
}

/// Whether a module of the project is imported under one of `names`: an import of that name in a
/// file run on its own is then not the file the name looks like
fn namesModule(model: *const ProjectModel, names: []const []const u8) bool {
    for (model.modules) |m| for (m.imports) |imp| for (names) |n| if (std.mem.eql(u8, imp.name, n)) return true;
    return false;
}

/// Collects the runnables, dropping one that repeats a command (instances of a restarting
/// project share their build graph)
const Collector = struct {
    arena: Allocator,
    lines: offsets.LineIndex,
    enc: offsets.Encoding,
    list: std.ArrayList(Runnable) = .empty,

    fn add(c: *Collector, label: []const u8, kind: Runnable.Kind, entry: Entry, command: Command, debug: ?Debug) Allocator.Error!void {
        for (c.list.items) |r| if (std.mem.eql(u8, r.command.cwd, command.cwd) and eqlArgs(r.command.args, command.args) and r.range.start.line == c.lines.range(entry.start, entry.start, c.enc).start.line) return;
        try c.list.append(c.arena, .{
            .label = label,
            .kind = kind,
            .range = c.lines.range(entry.start, entry.end, c.enc),
            .command = command,
            .debug = debug,
        });
    }
};

fn eqlArgs(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn concat(arena: Allocator, parts: []const []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (parts) |p| try out.appendSlice(arena, p);
    return out.items;
}

/// The runnables of a file, in the order of their declarations
pub fn compute(server: *Server, ctx: *Db.Ctx, arena: Allocator, file: FileId) ![]const Runnable {
    if (std.mem.endsWith(u8, server.vfs.path(file), ".zon")) return &.{};
    if (project_set.fileContext(server, file) == .library) return &.{};
    const found = try entries(arena, try ctx.get(syntax_q.FileItemTree, file), try ctx.get(syntax_q.FileAstIdMap, file));
    if (found.len == 0) return &.{};
    var c: Collector = .{ .arena = arena, .lines = try Server.fileLines(ctx, arena, file), .enc = server.encoding };
    const path = server.vfs.path(file);
    var path_imports: std.ArrayList([]const u8) = .empty;
    const is_standalone = try standalone(server, ctx, arena, file, &path_imports);

    var in_project = false;
    const list = try project_set.workspaceList(server, arena);
    defer project_set.releaseList(server, arena, list);
    for (list) |ws| {
        if (!ws.contains(file)) continue;
        in_project = true;
        try projectRunnables(server, ws, arena, file, path, found, is_standalone, path_imports.items, &c);
    }
    if (!in_project and is_standalone) try fileRunnables(server, arena, path, std.fs.path.dirname(path) orelse ".", found, true, true, &c);
    // In the order of the declarations; the sort is stable, so the runnables of a declaration stay
    // in the order they were added
    std.sort.block(Runnable, c.list.items, {}, struct {
        fn lessThan(_: void, a: Runnable, b: Runnable) bool {
            if (a.range.start.line != b.range.start.line) return a.range.start.line < b.range.start.line;
            return a.range.start.character < b.range.start.character;
        }
    }.lessThan);
    return c.list.items;
}

/// The runnables of the file in project `ws`. The strings of the model and the configuration are
/// copied into `arena`: they may be freed once `ws.mutex` is released
fn projectRunnables(server: *Server, ws: *Workspace, arena: Allocator, file: FileId, path: []const u8, found: []const Entry, standalone_file: bool, path_imports: []const []const u8, c: *Collector) !void {
    ws.mutex.lockUncancelable(server.io);
    defer ws.mutex.unlock(server.io);
    const model = &(ws.model orelse return);
    const zig = try arena.dupe(u8, ws.env.zig_exe);
    const root = try arena.dupe(u8, ws.root);
    const build_args = try dupeAll(arena, ws.config.build_args);
    const env = try envVars(arena, ws.env);
    const is_standalone = standalone_file and !namesModule(model, path_imports);

    // The modules the file belongs to, in any compile step
    var modules: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for ([_]?*const CompileSet.Result{ if (ws.compile_set) |*s| s else null, if (ws.resolve_set) |*s| s else null }) |set| {
        const s = set orelse continue;
        if (s.files.get(file)) |m| {
            // The standard library is not a project module; its sentinel is not an index into
            // `model.modules`.
            if (m.module == CompileSet.std_module) return;
            try modules.put(arena, m.module, {});
        }
        for (s.others.keys()) |o| if (o.file == file) {
            if (o.module == CompileSet.std_module) return;
            try modules.put(arena, o.module, {});
        };
    }

    // The steps each top-level step depends on, directly or not
    var tops: std.ArrayList(Top) = .empty;
    for (model.steps, 0..) |s, i| if (s.kind == .top_level) {
        try tops.append(arena, .{ .name = try arena.dupe(u8, s.name), .closure = try model.dependencyClosure(arena, &.{@intCast(i)}) });
    };

    // The namespace of the file in its modules: the filters are qualified only when they agree
    var file_prefix: ?[]const u8 = null;
    var prefix_ok = true;
    {
        var it = modules.keyIterator();
        while (it.next()) |m| {
            const rf = model.modules[m.*].root_file orelse {
                prefix_ok = false;
                break;
            };
            const ns = try fileNamespace(arena, rf, path);
            if (ns == null or (file_prefix != null and !std.mem.eql(u8, file_prefix.?, ns.?))) {
                prefix_ok = false;
                break;
            }
            file_prefix = ns;
        }
        if (!prefix_ok) file_prefix = null;
    }

    var has_main_root = false;
    var test_steps: std.ArrayList([]const u8) = .empty;
    for (model.steps, 0..) |s, ci| {
        const comp = switch (s.kind) {
            .compile => |comp| comp,
            else => continue,
        };
        switch (comp.kind) {
            .exe => if (model.modules[comp.root_module].root_file) |rf| if (server.vfs.samePath(rf, path)) {
                has_main_root = true;
                for (found) |e| if (e.kind == .run) try mainRunnables(model, arena, zig, root, build_args, tops.items, @intCast(ci), e, env, c);
            },
            .@"test" => if (modules.contains(comp.root_module)) {
                for (tops.items) |t| if (runsArtifactOf(model, t, @intCast(ci))) {
                    for (test_steps.items) |n| {
                        if (std.mem.eql(u8, n, t.name)) break;
                    } else try test_steps.append(arena, t.name);
                };
            },
            else => {},
        }
    }

    const has_filter_option = for (model.options) |o| {
        if (std.mem.eql(u8, o, "test-filter")) break true;
    } else false;
    if (firstTest(found)) |first| for (test_steps.items) |name| {
        const args = try concat(arena, &.{ &.{ "build", name }, build_args });
        try c.add(try std.fmt.allocPrint(arena, "zig build {s}", .{name}), .@"test", first, .{ .program = zig, .args = args, .cwd = root, .env = env }, null);
        if (has_filter_option) for (found) |e| if (try qualified(arena, file_prefix, e)) |filter| {
            // The filter of the test replaces one configured in `build.args`: a repeated option is a list
            const filtered = try concat(arena, &.{ &.{ "build", name }, try withoutTestFilter(arena, build_args), &.{try std.fmt.allocPrint(arena, "-Dtest-filter={s}", .{filter})} });
            try c.add(try std.fmt.allocPrint(arena, "test {s} ({s})", .{ e.name.?, name }), .@"test", e, .{ .program = zig, .args = filtered, .cwd = root, .env = env }, null);
        };
    };
    // A `main` that no executable has as its root, and tests that no step runs one by one, run
    // on the file itself when that compiles the same code
    // A file that a compilation of the project contains is not run on its own: `zig run` and
    // `zig test` would use the default target and optimize mode, not the ones of that compilation
    if (is_standalone and modules.count() == 0) try fileRunnables(server, arena, path, root, found, !has_main_root, !has_filter_option or test_steps.items.len == 0, c);
}

fn firstTest(found: []const Entry) ?Entry {
    for (found) |e| if (e.kind == .@"test") return e;
    return null;
}

fn dupeAll(arena: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, strings.len);
    for (strings, out) |s, *o| o.* = try arena.dupe(u8, s);
    return out;
}

const Top = struct { name: []const u8, closure: std.DynamicBitSetUnmanaged };

/// Whether top-level step `t` runs the artifact of compile step `compile`
fn runsArtifactOf(model: *const ProjectModel, t: Top, compile: u32) bool {
    for (model.steps, 0..) |s, i| switch (s.kind) {
        .run => |run| if (run.producer == compile and t.closure.isSet(i)) return true,
        else => {},
    };
    return false;
}

/// `zig build <step>` for each top-level step that runs executable `compile`; debugged through the
/// top-level step that installs it (`install` first) into a prefix of its own in the local cache
fn mainRunnables(model: *const ProjectModel, arena: Allocator, zig: []const u8, root: []const u8, build_args: []const []const u8, tops: []const Top, compile: u32, e: Entry, env: []const EnvVar, c: *Collector) !void {
    var install: ?struct { step: []const u8, bin: []const u8 } = null;
    for (tops) |t| for (model.steps, 0..) |s, i| switch (s.kind) {
        .install_artifact => |ia| if (ia.artifact == compile and t.closure.isSet(i)) if (ia.bin) |bin| {
            if (install == null or std.mem.eql(u8, t.name, "install")) install = .{ .step = t.name, .bin = bin };
        },
        else => {},
    };
    var debug: ?Debug = null;
    if (install) |in| {
        const cache = if (model.local_cache_root.len != 0) model.local_cache_root else try std.fs.path.join(arena, &.{ root, ".zig-cache" });
        const prefix = try std.fs.path.join(arena, &.{ cache, "zig-analyzer-debug" });
        debug = .{
            .build = .{ .program = zig, .args = try concat(arena, &.{ &.{ "build", in.step }, build_args, &.{ "--prefix", prefix } }), .cwd = root, .env = env },
            .program = try std.fs.path.join(arena, &.{ prefix, in.bin }),
        };
    }
    for (tops) |t| if (runsArtifactOf(model, t, compile)) {
        try c.add(try std.fmt.allocPrint(arena, "zig build {s}", .{t.name}), .run, e, .{ .program = zig, .args = try concat(arena, &.{ &.{ "build", t.name }, build_args }), .cwd = root, .env = env }, debug);
    };
}

/// `zig run` / `zig test` on the file itself: the `main` when `mains` and each named test when
/// `tests`, run in `cwd`
fn fileRunnables(server: *Server, arena: Allocator, path: []const u8, cwd: []const u8, found: []const Entry, mains: bool, tests: bool, c: *Collector) !void {
    const env = project_set.zigEnv(server);
    const zig = try arena.dupe(u8, if (env) |e| e.zig_exe else server.config.load(.acquire).zig_path orelse "zig");
    const vars = try envVars(arena, env);
    const base = std.fs.path.stem(path);
    var unnamed_done = false;
    for (found) |e| switch (e.kind) {
        .run => if (mains) {
            const program = try debugBinary(arena, env, path, base);
            try c.add(try std.fmt.allocPrint(arena, "zig run {s}", .{std.fs.path.basename(path)}), .run, e, .{ .program = zig, .args = try concat(arena, &.{&.{ "run", path }}), .cwd = cwd, .env = vars }, if (program) |p| .{
                .build = .{ .program = zig, .args = try concat(arena, &.{&.{ "build-exe", path, try std.fmt.allocPrint(arena, "-femit-bin={s}", .{p}) }}), .cwd = cwd, .env = vars },
                .program = p,
            } else null);
        },
        .@"test" => if (tests) {
            const program = try debugBinary(arena, env, path, try std.fmt.allocPrint(arena, "test-{s}", .{base}));
            if (try qualified(arena, base, e)) |filter| {
                try c.add(try std.fmt.allocPrint(arena, "test {s}", .{e.name.?}), .@"test", e, .{ .program = zig, .args = try concat(arena, &.{&.{ "test", path, "--test-filter", filter }}), .cwd = cwd, .env = vars }, if (program) |p| .{
                    .build = .{ .program = zig, .args = try concat(arena, &.{&.{ "test", path, "--test-filter", filter, "--test-no-exec", try std.fmt.allocPrint(arena, "-femit-bin={s}", .{p}) }}), .cwd = cwd, .env = vars },
                    .program = p,
                } else null);
            } else if (e.name == null and !unnamed_done) {
                // A test without a name cannot be selected: the first one runs the tests of the file
                unnamed_done = true;
                try c.add(try std.fmt.allocPrint(arena, "zig test {s}", .{std.fs.path.basename(path)}), .@"test", e, .{ .program = zig, .args = try concat(arena, &.{&.{ "test", path }}), .cwd = cwd, .env = vars }, if (program) |p| .{
                    .build = .{ .program = zig, .args = try concat(arena, &.{&.{ "test", path, "--test-no-exec", try std.fmt.allocPrint(arena, "-femit-bin={s}", .{p}) }}), .cwd = cwd, .env = vars },
                    .program = p,
                } else null);
            }
        },
    };
}

/// Where a debug build of a file goes: a directory per file in the global cache; null when the zig
/// environment is unknown
fn debugBinary(arena: Allocator, env: ?*const za.project.ZigEnv, path: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    const e = env orelse return null;
    const dir = try std.fmt.allocPrint(arena, "{x:0>16}", .{std.hash.Wyhash.hash(0, path)});
    const exe = if (@import("builtin").os.tag == .windows) try std.fmt.allocPrint(arena, "{s}.exe", .{name}) else name;
    return try std.fs.path.join(arena, &.{ e.global_cache_dir, "zig-analyzer-debug", dir, exe });
}

pub fn runnablesRequest(server: *Server, ctx: *Db.Ctx, arena: Allocator, params: DocumentParams) HandlerError![]const Runnable {
    const file = try server.lookupFile(arena, params.textDocument.uri) orelse return &.{};
    return compute(server, ctx, arena, file);
}

/// A Run lens (and a Debug lens when it can be debugged) for each runnable, with the commands the
/// client declared it runs
pub fn codeLens(server: *Server, ctx: *Db.Ctx, arena: Allocator, params: types.CodeLensParams) HandlerError!?[]const types.CodeLens {
    if (!server.caps.run_command and !server.caps.debug_command) return null;
    const file = try server.lookupFile(arena, params.textDocument.uri) orelse return null;
    const runnables = try compute(server, ctx, arena, file);
    // Several runnables on one declaration name what they run
    var per_line: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (runnables) |r| (try per_line.getOrPutValue(arena, r.range.start.line, 0)).value_ptr.* += 1;
    var lenses: std.ArrayList(types.CodeLens) = .empty;
    for (runnables) |r| {
        const arg = try toValue(arena, r);
        const shared = per_line.get(r.range.start.line).? > 1;
        const what = switch (r.kind) {
            .run => "Run",
            .@"test" => if (std.mem.startsWith(u8, r.label, "zig build ")) "Run tests" else "Run test",
        };
        const range: types.Range = .{ .start = r.range.start, .end = r.range.start };
        if (server.caps.run_command) try lenses.append(arena, .{ .range = range, .command = .{
            .title = if (shared) try std.fmt.allocPrint(arena, "▶ {s} ({s})", .{ what, r.label }) else try std.fmt.allocPrint(arena, "▶ {s}", .{what}),
            .command = run_command,
            .arguments = try arena.dupe(std.json.Value, &.{arg}),
        } });
        if (server.caps.debug_command and r.debug != null) try lenses.append(arena, .{ .range = range, .command = .{
            .title = if (shared) try std.fmt.allocPrint(arena, "Debug ({s})", .{r.label}) else "Debug",
            .command = debug_command,
            .arguments = try arena.dupe(std.json.Value, &.{arg}),
        } });
    }
    return lenses.items;
}

fn toValue(arena: Allocator, r: Runnable) Allocator.Error!std.json.Value {
    const text = try std.json.Stringify.valueAlloc(arena, r, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}
