//! End-to-end: `workspace/willRenameFiles`, the path edits for renamed and moved files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const za = @import("../zig_analyzer.zig");
const fixture = za.project.fixture;
const Harness = @import("test_harness.zig").Harness;

const Empty = struct {};

const supported = .{ .workspace = .{ .fileOperations = .{ .willRename = true } } };

fn start(h: *Harness, project: *fixture.Project) !void {
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = supported });
    try h.notify("initialized", Empty{});
    _ = try h.request("zig-analyzer/waitIdle", {});
}

fn stop(h: *Harness) !void {
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

/// Renames files of the project (old and new sub-path) and lists the edits, one per line and
/// sorted, as `file:line:column old -> new`; empty for a null result
fn moved(h: *Harness, project: *fixture.Project, files: []const fixture.File, renames: []const [2][]const u8) ![]const u8 {
    const a = h.arena.allocator();
    const FileRename = struct { oldUri: []const u8, newUri: []const u8 };
    const list = try a.alloc(FileRename, renames.len);
    for (renames, list) |r, *o| o.* = .{
        .oldUri = try za.base.uri.fromPath(a, try project.path(a, r[0])),
        .newUri = try za.base.uri.fromPath(a, try project.path(a, r[1])),
    };
    const resp = try h.request("workspace/willRenameFiles", .{ .files = list });
    const result = resp.object.get("result") orelse return resp.object.get("error").?.object.get("message").?.string;
    if (result == .null) return "";
    var out: std.ArrayList([]const u8) = .empty;
    const changes = result.object.get("changes").?.object;
    try testing.expect(changes.count() != 0);
    for (changes.keys(), changes.values()) |uri, edits| {
        try testing.expect(edits.array.items.len != 0);
        const file = for (files) |f| {
            if (std.mem.eql(u8, uri, try za.base.uri.fromPath(a, try project.path(a, f.path)))) break f;
        } else return error.UnexpectedFile;
        for (edits.array.items) |e| {
            const range = e.object.get("range").?.object;
            const from = range.get("start").?.object;
            const to = range.get("end").?.object;
            const line: usize = @intCast(from.get("line").?.integer);
            const column: usize = @intCast(from.get("character").?.integer);
            try testing.expectEqual(from.get("line").?.integer, to.get("line").?.integer);
            var lines = std.mem.splitScalar(u8, file.text, '\n');
            for (0..line) |_| _ = lines.next();
            const old = lines.next().?[column..@intCast(to.get("character").?.integer)];
            try out.append(a, try std.fmt.allocPrint(a, "{s}:{d}:{d} {s} -> {s}", .{ file.path, line, column, old, e.object.get("newText").?.string }));
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return std.mem.join(a, "\n", out.items);
}

test "willRenameFiles: imports, embeds and the paths of the moved file" {
    const files = [_]fixture.File{
        .{ .path = "main.zig", .text =
        \\const std = @import("std");
        \\const util = @import("src/util.zig");
        \\const same = @import("./src/../src/ut\x69l.zig");
        \\const text = @embedFile("src/util.zig");
        \\const other = @import("src/other.zig");
        \\const computed = @embedFile("src/" ++ "util.zig");
        \\const string = "src/util.zig";
        \\// @import("src/util.zig")
        \\fn f() void {
        \\    _ = @import("src/util.zig").x;
        \\}
        \\
        },
        .{ .path = "src/util.zig", .text =
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\const root = @import("root");
        \\const other = @import("other.zig");
        \\const main = @import("../main.zig");
        \\const self = @import("util.zig");
        \\const data = @embedFile("data.txt");
        \\const name = @embedFile("a_module");
        \\const settings = @import("settings.zon");
        \\pub const x = 1;
        \\
        },
        .{ .path = "src/other.zig", .text = "const util = @import(\"util.zig\");\n" },
        .{ .path = "src/settings.zon", .text = ".{}\n" },
        .{ .path = "src/data.txt", .text = "data" },
        // Another file of the same name
        .{ .path = "lib/util.zig", .text = "" },
        .{ .path = "lib/user.zig", .text = "const util = @import(\"util.zig\");\n" },
        // Not user code
        .{ .path = ".zig-cache/stale.zig", .text = "const util = @import(\"../src/util.zig\");\n" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);

    // Same directory: only the references to the file change, its own paths stay valid
    try testing.expectEqualStrings(
        \\main.zig:1:21 "src/util.zig" -> "src/tools.zig"
        \\main.zig:2:21 "./src/../src/ut\x69l.zig" -> "src/tools.zig"
        \\main.zig:3:24 "src/util.zig" -> "src/tools.zig"
        \\main.zig:9:16 "src/util.zig" -> "src/tools.zig"
        \\src/other.zig:0:21 "util.zig" -> "tools.zig"
        \\src/util.zig:5:21 "util.zig" -> "tools.zig"
    , try moved(&h, &project, &files, &.{.{ "src/util.zig", "src/tools.zig" }}));

    // Another directory: its own paths too, except names of modules
    try testing.expectEqualStrings(
        \\main.zig:1:21 "src/util.zig" -> "src/deep/er/util.zig"
        \\main.zig:2:21 "./src/../src/ut\x69l.zig" -> "src/deep/er/util.zig"
        \\main.zig:3:24 "src/util.zig" -> "src/deep/er/util.zig"
        \\main.zig:9:16 "src/util.zig" -> "src/deep/er/util.zig"
        \\src/other.zig:0:21 "util.zig" -> "deep/er/util.zig"
        \\src/util.zig:3:22 "other.zig" -> "../../other.zig"
        \\src/util.zig:4:21 "../main.zig" -> "../../../main.zig"
        \\src/util.zig:6:24 "data.txt" -> "../../data.txt"
        \\src/util.zig:8:25 "settings.zon" -> "../../settings.zon"
    , try moved(&h, &project, &files, &.{.{ "src/util.zig", "src/deep/er/util.zig" }}));

    // Files moved together keep the paths between them
    try testing.expectEqualStrings(
        \\main.zig:1:21 "src/util.zig" -> "new/util.zig"
        \\main.zig:2:21 "./src/../src/ut\x69l.zig" -> "new/util.zig"
        \\main.zig:3:24 "src/util.zig" -> "new/util.zig"
        \\main.zig:4:22 "src/other.zig" -> "new/other.zig"
        \\main.zig:9:16 "src/util.zig" -> "new/util.zig"
        \\src/util.zig:6:24 "data.txt" -> "../src/data.txt"
        \\src/util.zig:8:25 "settings.zon" -> "../src/settings.zon"
    , try moved(&h, &project, &files, &.{ .{ "src/util.zig", "new/util.zig" }, .{ "src/other.zig", "new/other.zig" } }));

    // Swapped names: each path follows its file
    try testing.expectEqualStrings(
        \\main.zig:1:21 "src/util.zig" -> "src/other.zig"
        \\main.zig:2:21 "./src/../src/ut\x69l.zig" -> "src/other.zig"
        \\main.zig:3:24 "src/util.zig" -> "src/other.zig"
        \\main.zig:4:22 "src/other.zig" -> "src/util.zig"
        \\main.zig:9:16 "src/util.zig" -> "src/other.zig"
        \\src/other.zig:0:21 "util.zig" -> "other.zig"
        \\src/util.zig:3:22 "other.zig" -> "util.zig"
        \\src/util.zig:5:21 "util.zig" -> "other.zig"
    , try moved(&h, &project, &files, &.{ .{ "src/util.zig", "src/other.zig" }, .{ "src/other.zig", "src/util.zig" } }));

    try testing.expectEqualStrings("src/util.zig:8:25 \"settings.zon\" -> \"a \\\"b\\\".zon\"", try moved(&h, &project, &files, &.{.{ "src/settings.zon", "src/a \"b\".zon" }}));
    // Nothing refers to the file
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "lib/user.zig", "lib/client.zig" }}));
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "src/util.zig", "src/util.zig" }}));
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{}));
    try stop(&h);
}

test "willRenameFiles: edits apply to the text of open documents" {
    const files = [_]fixture.File{
        .{ .path = "main.zig", .text = "const a = @import(\"a.zig\");\n" },
        .{ .path = "a.zig", .text = "" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);
    const a = h.arena.allocator();
    const text = "\n\nconst a = @import(\"a.zig\");\n";
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = try za.base.uri.fromPath(a, try project.path(a, "main.zig")), .languageId = "zig", .version = 1, .text = text } });
    const open = [_]fixture.File{.{ .path = "main.zig", .text = text }};
    try testing.expectEqualStrings("main.zig:2:18 \"a.zig\" -> \"b.zig\"", try moved(&h, &project, &open, &.{.{ "a.zig", "b.zig" }}));
    try stop(&h);
}

test "willRenameFiles: paths in build scripts" {
    const files = [_]fixture.File{
        .{ .path = "build.zig", .text =
        \\const std = @import("std");
        \\const helper = @import("build/helper.zig");
        \\pub fn build(b: *std.Build) void {
        \\    const mod = b.addModule("main", .{ .root_source_file = b.path("src/main.zig"), .target = b.graph.host });
        \\    mod.addAnonymousImport("named.zig", .{ .root_source_file = b.path("src/other.zig") });
        \\    const unbound = std.Build.path(b, "src/main.zig");
        \\    const fmt = b.addFmt(.{ .paths = b.pathList(&.{ "src/other.zig", "src/main.zig" }) });
        \\    b.installFile("src/main.zig", "src/main.zig");
        \\    const name = "src/main.zig";
        \\    const computed = b.path(name);
        \\    const generated = b.addWriteFiles().add("src/main.zig", "");
        \\    const step = b.step("src/main.zig", "src/main.zig");
        \\    _ = .{ unbound, fmt, computed, generated, step };
        \\    helper.add(b);
        \\    b.installArtifact(b.addExecutable(.{ .name = "app", .root_module = mod }));
        \\}
        \\fn dependency(d: *std.Build.Dependency) std.Build.LazyPath {
        \\    return d.path("src/main.zig");
        \\}
        \\const Old = struct { root_source_file: []const u8 };
        \\const old: Old = .{ .root_source_file = "src/main.zig" };
        \\
        },
        .{ .path = "build/helper.zig", .text =
        \\const std = @import("std");
        \\pub fn add(b: *std.Build) void {
        \\    _ = b.path("src/main.zig");
        \\    _ = b.path("build/helper.zig");
        \\}
        \\
        },
        .{ .path = "src/main.zig", .text =
        \\const other = @import("other.zig");
        \\const named = @import("named.zig");
        \\const missing = @import("missing.zig");
        \\const path = .{ .root_source_file = "src/main.zig" };
        \\
        },
        .{ .path = "src/other.zig", .text = "" },
        // `@import("named.zig")` is the module, not this file
        .{ .path = "src/named.zig", .text = "" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "src/named.zig", "src/renamed.zig" }}));
    try testing.expectEqualStrings(
        \\build.zig:3:66 "src/main.zig" -> "app/start.zig"
        \\build.zig:5:38 "src/main.zig" -> "app/start.zig"
        \\build.zig:6:69 "src/main.zig" -> "app/start.zig"
        \\build.zig:7:18 "src/main.zig" -> "app/start.zig"
        \\build/helper.zig:2:15 "src/main.zig" -> "app/start.zig"
        \\src/main.zig:0:22 "other.zig" -> "../src/other.zig"
    , try moved(&h, &project, &files, &.{.{ "src/main.zig", "app/start.zig" }}));
    // The new name is also the name of a module, which comes before a file: `./` keeps it a path
    try testing.expectEqualStrings(
        \\build.zig:4:70 "src/other.zig" -> "src/named.zig"
        \\build.zig:6:52 "src/other.zig" -> "src/named.zig"
        \\src/main.zig:0:22 "other.zig" -> "./named.zig"
    , try moved(&h, &project, &files, &.{.{ "src/other.zig", "src/named.zig" }}));
    // The build root moves with `build.zig`, also for the scripts it imports
    try testing.expectEqualStrings(
        \\build.zig:1:23 "build/helper.zig" -> "../build/helper.zig"
        \\build.zig:3:66 "src/main.zig" -> "../src/main.zig"
        \\build.zig:4:70 "src/other.zig" -> "../src/other.zig"
        \\build.zig:5:38 "src/main.zig" -> "../src/main.zig"
        \\build.zig:6:52 "src/other.zig" -> "../src/other.zig"
        \\build.zig:6:69 "src/main.zig" -> "../src/main.zig"
        \\build.zig:7:18 "src/main.zig" -> "../src/main.zig"
        \\build/helper.zig:2:15 "src/main.zig" -> "../src/main.zig"
        \\build/helper.zig:3:15 "build/helper.zig" -> "../build/helper.zig"
    , try moved(&h, &project, &files, &.{.{ "build.zig", "sub/build.zig" }}));
    // `build.zig` and the files it names move together: the paths stay valid
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{ .{ "build.zig", "sub/build.zig" }, .{ "build/helper.zig", "sub/build/helper.zig" }, .{ "src/main.zig", "sub/src/main.zig" }, .{ "src/other.zig", "sub/src/other.zig" } }));
    // A helper moves: its paths stay relative to the build root
    try testing.expectEqualStrings(
        \\build.zig:1:23 "build/helper.zig" -> "tools/helper.zig"
        \\build/helper.zig:3:15 "build/helper.zig" -> "tools/helper.zig"
    , try moved(&h, &project, &files, &.{.{ "build/helper.zig", "tools/helper.zig" }}));
    try stop(&h);
}

test "willRenameFiles: a build script shared by two build roots" {
    const build_text = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    @import(\"shared.zig\").add(b);\n}\n";
    const files = [_]fixture.File{
        .{ .path = "build.zig", .text = build_text },
        .{ .path = "sub/build.zig", .text = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    @import(\"../shared.zig\").add(b);\n}\n" },
        .{ .path = "shared.zig", .text =
        \\const std = @import("std");
        \\pub fn add(b: *std.Build) void {
        \\    _ = b.path("only.zig");
        \\    _ = b.path("both.zig");
        \\}
        \\
        },
        .{ .path = "only.zig", .text = "" },
        .{ .path = "both.zig", .text = "" },
        .{ .path = "sub/both.zig", .text = "" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);
    try testing.expectEqualStrings("shared.zig:2:15 \"only.zig\" -> \"one.zig\"", try moved(&h, &project, &files, &.{.{ "only.zig", "one.zig" }}));
    // The file moves to where the path names it under the other root
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "only.zig", "sub/only.zig" }}));
    // The path names a file under each root: changing it for one would break the other
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "both.zig", "two.zig" }}));
    try testing.expectEqualStrings("shared.zig:3:15 \"both.zig\" -> \"two.zig\"", try moved(&h, &project, &files, &.{ .{ "both.zig", "two.zig" }, .{ "sub/both.zig", "sub/two.zig" } }));
    try stop(&h);
}

test "willRenameFiles: `.paths` of build.zig.zon" {
    const manifest =
        \\.{
        \\    .name = .app,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x520c3c90be36badb,
        \\    .minimum_zig_version = "a.zig",
        \\    .dependencies = .{ .dep = .{ .path = "a.zig" } },
        \\    .other = .{ "a.zig" },
        \\    .paths = .{
        \\        "",
        \\        "src",
        \\        "build.zig.zon",
        \\        "a.zig",
        \\        "./src/\x62.zig",
        \\    },
        \\}
        \\
    ;
    const stale = ".{ .paths = .{ \"a.zig\", \"../../a.zig\" } }\n";
    // The second round gives the manifest a result type through an import site
    for ([_][]const u8{ "", "const Manifest = struct { paths: []const []const u8 };\nconst m: Manifest = @import(\"build.zig.zon\");\n" }) |user| {
        const files = [_]fixture.File{
            .{ .path = "build.zig.zon", .text = manifest },
            .{ .path = "a.zig", .text = "" },
            .{ .path = "src/b.zig", .text = "" },
            .{ .path = "src/c.zig", .text = "" },
            .{ .path = "user.zig", .text = user },
            .{ .path = "zig-pkg/dep-hash/build.zig.zon", .text = stale },
            .{ .path = "zig-pkg/dep-hash/a.zig", .text = "" },
        };
        var project = try fixture.Project.create(&files);
        defer project.deinit();
        var h: Harness = undefined;
        try h.start();
        defer h.finish();
        try start(&h, &project);
        // Renamed, and moved to another directory
        try testing.expectEqualStrings("build.zig.zon:11:8 \"a.zig\" -> \"main.zig\"", try moved(&h, &project, &files, &.{.{ "a.zig", "main.zig" }}));
        try testing.expectEqualStrings("build.zig.zon:11:8 \"a.zig\" -> \"lib/a.zig\"", try moved(&h, &project, &files, &.{.{ "a.zig", "lib/a.zig" }}));
        // Written with an escape
        try testing.expectEqualStrings("build.zig.zon:12:8 \"./src/\\x62.zig\" -> \"lib/b.zig\"", try moved(&h, &project, &files, &.{.{ "src/b.zig", "lib/b.zig" }}));
        // Only its directory is listed
        try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "src/c.zig", "lib/c.zig" }}));
        // Out of the build root, which the package cannot include
        try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "a.zig", "../a.zig" }}));
        // The manifest of a fetched package
        try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "zig-pkg/dep-hash/a.zig", "zig-pkg/dep-hash/b.zig" }}));
        // The build root moves with the manifest
        if (user.len == 0) try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{ .{ "build.zig.zon", "sub/build.zig.zon" }, .{ "a.zig", "sub/a.zig" } }));
        try stop(&h);
    }
}

test "willRenameFiles: a file named through a symbolic link to its directory" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const files = [_]fixture.File{
        .{ .path = "main.zig", .text = "const a = @import(\"real/a.zig\");\n" },
        .{ .path = "real/a.zig", .text = "const b = @import(\"b.zig\");\n" },
        .{ .path = "real/b.zig", .text = "" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    try project.tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true });
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);
    try testing.expectEqualStrings("main.zig:0:18 \"real/a.zig\" -> \"real/c.zig\"", try moved(&h, &project, &files, &.{.{ "link/a.zig", "link/c.zig" }}));
    try testing.expectEqualStrings(
        \\main.zig:0:18 "real/a.zig" -> "real/sub/a.zig"
        \\real/a.zig:0:18 "b.zig" -> "../b.zig"
    , try moved(&h, &project, &files, &.{.{ "link/a.zig", "link/sub/a.zig" }}));
    // Open under the path with the link: edited once, under that path
    const a = h.arena.allocator();
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = try za.base.uri.fromPath(a, try project.path(a, "link/a.zig")), .languageId = "zig", .version = 1, .text = files[1].text } });
    const open = [_]fixture.File{ files[0], .{ .path = "link/a.zig", .text = files[1].text }, files[1] };
    try testing.expectEqualStrings(
        \\link/a.zig:0:18 "b.zig" -> "../b.zig"
        \\main.zig:0:18 "real/a.zig" -> "real/sub/a.zig"
    , try moved(&h, &project, &open, &.{.{ "link/a.zig", "link/sub/a.zig" }}));
    try stop(&h);
}

test "willRenameFiles: renaming a symbolic link to a file leaves the paths to the file alone" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const files = [_]fixture.File{
        .{ .path = "main.zig", .text = "const a = @import(\"real.zig\");\n" },
        .{ .path = "real.zig", .text = "" },
        .{ .path = ".hidden/other.zig", .text = "" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    try project.tmp.dir.symLink(testing.io, "../real.zig", ".hidden/link.zig", .{});
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);
    // Opening the link makes its path an alias of the file
    const a = h.arena.allocator();
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = try za.base.uri.fromPath(a, try project.path(a, ".hidden/link.zig")), .languageId = "zig", .version = 1, .text = "" } });
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ ".hidden/link.zig", ".hidden/renamed.zig" }}));
    // Renamed together with the file: the paths follow the file
    try testing.expectEqualStrings("main.zig:0:18 \"real.zig\" -> \"new.zig\"", try moved(&h, &project, &files, &.{ .{ "real.zig", "new.zig" }, .{ ".hidden/link.zig", ".hidden/renamed.zig" } }));
    try stop(&h);
}

test "willRenameFiles: a shared build script and a file in the new build root" {
    const files = [_]fixture.File{
        .{ .path = "build.zig", .text = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    @import(\"shared.zig\").add(b);\n}\n" },
        .{ .path = "old/build.zig", .text = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    @import(\"../shared.zig\").add(b);\n}\n" },
        .{ .path = "shared.zig", .text = "const std = @import(\"std\");\npub fn add(b: *std.Build) void {\n    _ = b.path(\"a.zig\");\n}\n" },
        .{ .path = "a.zig", .text = "" },
        .{ .path = "new/a.zig", .text = "" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);
    // The path names `new/a.zig` under the new build root: `b.zig` would be wrong there
    try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{ .{ "a.zig", "b.zig" }, .{ "old/build.zig", "new/build.zig" } }));
    // Without a file there, only the other build root counts
    try testing.expectEqualStrings("shared.zig:2:15 \"a.zig\" -> \"b.zig\"", try moved(&h, &project, &files, &.{ .{ "a.zig", "b.zig" }, .{ "new/a.zig", "new/c.zig" }, .{ "old/build.zig", "new/build.zig" } }));
    try stop(&h);
}

test "willRenameFiles: imports in a sub-project whose project is not loaded" {
    const zon = ".{ .name = .ex, .version = \"0.0.0\", .fingerprint = 0x078d741312340005, .minimum_zig_version = \"0.17.0\", " ++
        ".dependencies = .{ .lib = .{ .path = \"../..\" } }, .paths = .{\"\"} }\n";
    const common = [_]fixture.File{
        .{ .path = "build.zig", .text = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.addModule(\"lib\", .{ .root_source_file = b.path(\"lib.zig\") });\n}\n" },
        .{ .path = "build.zig.zon", .text = ".{ .name = .lib, .version = \"0.0.0\", .fingerprint = 0xa90f3bcc12340005, .minimum_zig_version = \"0.17.0\", .paths = .{\"\"} }\n" },
        .{ .path = "lib.zig", .text = "" },
        .{ .path = "examples/ex/build.zig.zon", .text = zon },
        .{ .path = "examples/ex/main.zig", .text = "const a = @import(\"a.zig\");\nconst b = @import(\"b.zig\");\npub fn main() void {}\n" },
        .{ .path = "examples/ex/a.zig", .text = "" },
        .{ .path = "examples/ex/b.zig", .text = "" },
        .{ .path = "examples/ex/module.zig", .text = "" },
    };
    const files = common ++ [_]fixture.File{.{ .path = "examples/ex/build.zig", .text =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const mod = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = b.graph.host });
        \\    mod.addAnonymousImport("a.zig", .{ .root_source_file = b.path("module.zig") });
        \\    b.installArtifact(b.addExecutable(.{ .name = "ex", .root_module = mod }));
        \\}
        \\
    }};
    {
        var project = try fixture.Project.create(&files);
        defer project.deinit();
        var h: Harness = undefined;
        try h.start();
        defer h.finish();
        try start(&h, &project);
        // `@import("a.zig")` is the module, which is known only once the sub-project has loaded:
        // the request loads it
        try testing.expectEqualStrings("", try moved(&h, &project, &files, &.{.{ "examples/ex/a.zig", "examples/ex/c.zig" }}));
        try testing.expectEqualStrings("examples/ex/main.zig:1:18 \"b.zig\" -> \"c.zig\"", try moved(&h, &project, &files, &.{.{ "examples/ex/b.zig", "examples/ex/c.zig" }}));
        try stop(&h);
    }
    {
        const broken = common ++ [_]fixture.File{.{ .path = "examples/ex/build.zig", .text = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.path(\"module.zig\");\n    missing_name();\n}\n" }};
        var project = try fixture.Project.create(&broken);
        defer project.deinit();
        var h: Harness = undefined;
        try h.start();
        defer h.finish();
        try start(&h, &project);
        const message = try moved(&h, &project, &broken, &.{.{ "examples/ex/a.zig", "examples/ex/c.zig" }});
        try testing.expect(std.mem.startsWith(u8, message, "cannot update the paths to the renamed files: files of the sub-project at "));
        try testing.expect(std.mem.endsWith(u8, message, "its project failed to load, so which of its imports name modules is not known"));
        // Paths of build scripts do not depend on the modules
        try testing.expectEqualStrings("examples/ex/build.zig:2:15 \"module.zig\" -> \"mod.zig\"", try moved(&h, &project, &broken, &.{.{ "examples/ex/module.zig", "examples/ex/mod.zig" }}));
        try stop(&h);
    }
}

test "willRenameFiles is advertised only to clients that send it" {
    var h: Harness = undefined;
    inline for (.{ true, false }) |sends| {
        try h.start();
        defer h.finish();
        const resp = try h.request("initialize", .{ .capabilities = .{ .workspace = .{ .fileOperations = .{ .willRename = sends } } } });
        const workspace = resp.object.get("result").?.object.get("capabilities").?.object.get("workspace").?.object;
        if (sends) {
            const filter = workspace.get("fileOperations").?.object.get("willRename").?.object.get("filters").?.array.items[0].object;
            try testing.expectEqualStrings("file", filter.get("pattern").?.object.get("matches").?.string);
        } else try testing.expectEqual(null, workspace.get("fileOperations"));
        try stop(&h);
    }
}

test "willRenameFiles: mixed relative and generated named module in a shared file reports a conflict" {
    const files = [_]fixture.File{
        .{ .path = "build.zig", .text =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const wf = b.addWriteFiles();
        \\    const gen = wf.add("gen.zig", "pub const from_gen = 1;\n");
        \\    const mod_rel = b.createModule(.{ .root_source_file = b.path("src/shared.zig"), .target = b.graph.host });
        \\    const mod_gen = b.createModule(.{ .root_source_file = b.path("src/shared.zig"), .target = b.graph.host });
        \\    mod_gen.addAnonymousImport("pending.zig", .{ .root_source_file = gen });
        \\    b.installArtifact(b.addExecutable(.{ .name = "rel", .root_module = mod_rel }));
        \\    const gen_step = b.step("gen", "build generated variant");
        \\    gen_step.dependOn(&b.addExecutable(.{ .name = "gen", .root_module = mod_gen }).step);
        \\}
        \\
        },
        .{ .path = "src/shared.zig", .text =
        \\const emb = @embedFile("pending.zig");
        \\const other = @import("other.zig");
        \\pub fn main() void { _ = .{ emb, other }; }
        \\
        },
        .{ .path = "src/pending.zig", .text = "pub const from_rel = 2;\n" },
        .{ .path = "src/other.zig", .text = "pub const x = 3;\n" },
    };
    var project = try fixture.Project.create(&files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try start(&h, &project);
    // Renaming `src/pending.zig` would require updating `"pending.zig"` in `mod_rel` while
    // `mod_gen` treats `"pending.zig"` as a generated named module -> explicit failure with location
    const message = try moved(&h, &project, &files, &.{.{ "src/pending.zig", "src/renamed.zig" }});
    try testing.expect(std.mem.startsWith(u8, message, "cannot update the paths to the renamed files: `pending.zig` names a module in one compilation and a relative file in another"));
    try testing.expect(std.mem.endsWith(u8, message, "shared.zig:1:24)"));
    // Unaffected file rename in the same shared file still succeeds
    try testing.expectEqualStrings("src/shared.zig:1:22 \"other.zig\" -> \"renamed_other.zig\"", try moved(&h, &project, &files, &.{.{ "src/other.zig", "src/renamed_other.zig" }}));
    try stop(&h);
}
