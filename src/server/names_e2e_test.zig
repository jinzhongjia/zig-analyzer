//! End-to-end: goto definition and completion (across modules, into the standard library, and
//! loading the standard library on demand in single-file mode).

const std = @import("std");
const testing = std.testing;
const za = @import("../zig_analyzer.zig");
const fixture = za.project.fixture;
const Harness = @import("test_harness.zig").Harness;

const Empty = struct {};

const main_text =
    \\const std = @import("std");
    \\const lib = @import("lib");
    \\pub fn main() void {
    \\    lib.hello();
    \\    const A = std.mem.Allocator;
    \\    _ = A;
    \\    std.mem.
    \\}
    \\
;

const project_files = [_]fixture.File{
    .{ .path = "build.zig", .text = fixture.basic[0].text },
    .{ .path = "src/main.zig", .text = main_text },
    .{ .path = "src/lib.zig", .text = "pub fn hello() void {}\n" },
};

fn position(text: []const u8, needle: []const u8) struct { line: u32, character: u32 } {
    const offset = std.mem.indexOf(u8, text, needle).?;
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..offset], '\n')) |i| i + 1 else 0;
    return .{ .line = @intCast(std.mem.count(u8, text[0..offset], "\n")), .character = @intCast(offset - line_start) };
}

/// Result of definition: "file:line"
fn gotoAt(h: *Harness, uri: []const u8, text: []const u8, needle: []const u8) ![]const u8 {
    return gotoWith(h, "textDocument/definition", uri, text, needle);
}

/// Goto result: a single Location is "file:line"; an array of Locations is
/// "[file:line file:line ...]", so a one-element array can be told apart from a single Location
fn gotoWith(h: *Harness, comptime method: []const u8, uri: []const u8, text: []const u8, needle: []const u8) ![]const u8 {
    const resp = try h.request(method, .{ .textDocument = .{ .uri = uri }, .position = position(text, needle) });
    const result = resp.object.get("result").?;
    const targets, const is_array = switch (result) {
        .null => return "null",
        .array => |arr| .{ arr.items, true },
        else => .{ &.{result}, false },
    };
    var labels: std.ArrayList([]const u8) = .empty;
    for (targets) |target| {
        const target_uri = target.object.get("uri").?.string;
        const line = target.object.get("range").?.object.get("start").?.object.get("line").?.integer;
        try labels.append(h.arena.allocator(), try std.fmt.allocPrint(h.arena.allocator(), "{s}:{d}", .{ target_uri[std.mem.lastIndexOfScalar(u8, target_uri, '/').? + 1 ..], line }));
    }
    const joined = try std.mem.join(h.arena.allocator(), " ", labels.items);
    return if (is_array) std.fmt.allocPrint(h.arena.allocator(), "[{s}]", .{joined}) else joined;
}

fn completionLabels(h: *Harness, uri: []const u8, line: u32, character: u32) ![]const []const u8 {
    const resp = try h.request("textDocument/completion", .{ .textDocument = .{ .uri = uri }, .position = .{ .line = line, .character = character } });
    var labels: std.ArrayList([]const u8) = .empty;
    for (resp.object.get("result").?.array.items) |item| try labels.append(h.arena.allocator(), item.object.get("label").?.string);
    return labels.items;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

test "goto definition and completion across modules and into std" {
    var project = try fixture.Project.create(&project_files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = main_text } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    try testing.expectEqualStrings("lib.zig:0", try gotoAt(&h, uri, main_text, "hello"));
    try testing.expectEqualStrings("lib.zig:0", try gotoAt(&h, uri, main_text, "\"lib\""));
    // `pub const Allocator = @import("mem/Allocator.zig")`: definition goes to the file
    try testing.expectEqualStrings("Allocator.zig:0", try gotoAt(&h, uri, main_text, "Allocator;"));
    try testing.expectEqualStrings("main.zig:4", try gotoAt(&h, uri, main_text, "A;"));

    // After `std.mem.`: the pub declarations of the standard library's mem
    const p = position(main_text, "std.mem.\n");
    const labels = try completionLabels(&h, uri, p.line, p.character + @as(u32, "std.mem.".len));
    try testing.expect(contains(labels, "Allocator"));
    try testing.expect(contains(labels, "eql"));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "single-file mode: std is loaded on demand for name resolution" {
    const text =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    _ = std.mem.Allocator;
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{.{ .path = "one.zig", .text = text }});
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "one.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    try testing.expectEqualStrings("Allocator.zig:0", try gotoAt(&h, uri, text, "Allocator"));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "types through the real std: hover, member completion and inlay hints" {
    const text =
        \\const std = @import("std");
        \\fn use(gpa: std.mem.Allocator, list: []const u8) void {
        \\    const n = list.len;
        \\    _ = n;
        \\    gpa.
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{.{ .path = "one.zig", .text = text }});
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "one.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    const hover_resp = try h.request("textDocument/hover", .{ .textDocument = .{ .uri = uri }, .position = position(text, "gpa:") });
    const value = hover_resp.object.get("result").?.object.get("contents").?.object.get("value").?.string;
    try testing.expectEqualStrings("```zig\ngpa: Allocator\n```", value);

    const p = position(text, "gpa.\n");
    const labels = try completionLabels(&h, uri, p.line, p.character + 4);
    for ([_][]const u8{ "ptr", "vtable", "alloc", "free" }) |l| {
        testing.expect(contains(labels, l)) catch |err| {
            std.debug.print("missing completion `{s}`\n", .{l});
            return err;
        };
    }

    const hints = try h.request("textDocument/inlayHint", .{ .textDocument = .{ .uri = uri }, .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 6, .character = 0 } } });
    const first = hints.object.get("result").?.array.items[0].object;
    try testing.expectEqualStrings(": usize", first.get("label").?.string);
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "generic std containers through LSP: hover, completion and inlay hints" {
    const text =
        \\const std = @import("std");
        \\fn use(gpa: std.mem.Allocator) !void {
        \\    var list: std.ArrayList(u32) = .empty;
        \\    try list.append(gpa, 1);
        \\    const last = list.getLast();
        \\    _ = last;
        \\    list.
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{.{ .path = "one.zig", .text = text }});
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "one.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    const hover_resp = try h.request("textDocument/hover", .{ .textDocument = .{ .uri = uri }, .position = position(text, "list:") });
    const value = hover_resp.object.get("result").?.object.get("contents").?.object.get("value").?.string;
    try testing.expectEqualStrings("```zig\nvar list: Aligned(u32, null)\n```", value);

    const p = position(text, "list.\n");
    const labels = try completionLabels(&h, uri, p.line, p.character + 5);
    for ([_][]const u8{ "items", "capacity", "append", "getLast", "deinit" }) |l| {
        testing.expect(contains(labels, l)) catch |err| {
            std.debug.print("missing completion `{s}`\n", .{l});
            return err;
        };
    }

    const hints = try h.request("textDocument/inlayHint", .{ .textDocument = .{ .uri = uri }, .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 8, .character = 0 } } });
    var found = false;
    for (hints.object.get("result").?.array.items) |hint| {
        if (std.mem.eql(u8, hint.object.get("label").?.string, ": u32")) found = true;
    }
    try testing.expect(found);
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

const builtin_main =
    \\const builtin = @import("builtin");
    \\pub fn main() void {
    \\    const os = builtin.os.tag;
    \\    const m = builtin.mode;
    \\    _ = .{ os, m };
    \\}
    \\
;

fn hoverText(h: *Harness, uri: []const u8, text: []const u8, needle: []const u8) ![]const u8 {
    const resp = try h.request("textDocument/hover", .{ .textDocument = .{ .uri = uri }, .position = position(text, needle) });
    const result = resp.object.get("result").?;
    if (result == .null) return "null";
    return result.object.get("contents").?.object.get("value").?.string;
}

test "@import(\"builtin\") follows the module's target and optimize mode" {
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = fixture.basic[0].text },
        .{ .path = "src/main.zig", .text = builtin_main },
        .{ .path = "src/lib.zig", .text = "pub fn hello() void {}\n" },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    const options = try std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(),
        \\{"build": {"args": ["-Dtarget=x86_64-linux", "-Doptimize=ReleaseFast"]}}
    , .{});
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{}, .initializationOptions = options });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = builtin_main } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    try testing.expectEqualStrings("```zig\nconst os: Tag = .linux\n```", try hoverText(&h, uri, builtin_main, "os ="));
    try testing.expectEqualStrings("```zig\nconst m: Optimize = .fast\n```", try hoverText(&h, uri, builtin_main, "m ="));
    const target = try gotoAt(&h, uri, builtin_main, "\"builtin\"");
    try testing.expect(std.mem.startsWith(u8, target, "builtin.zig:"));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

const test_build =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    \\    const exe = b.addExecutable(.{ .name = "demo", .root_module = mod });
    \\    b.installArtifact(exe);
    \\    const tests = b.addTest(.{ .root_module = mod });
    \\    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
    \\}
    \\
;

const test_main =
    \\const std = @import("std");
    \\const builtin = @import("builtin");
    \\pub fn main() void {}
    \\test "uses the testing allocator" {
    \\    const gpa = std.testing.allocator;
    \\    const t = if (builtin.is_test) @as(u8, 1) else @as(u16, 2);
    \\    _ = .{ gpa, t };
    \\}
    \\
;

test "a module that is also the root of a test step is analyzed as the executable that diagnostics build" {
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = test_build },
        .{ .path = "src/main.zig", .text = test_main },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = test_main } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    // The default install step builds the executable: `builtin.is_test` is false, and the testing
    // allocator used in a test block is still inferred
    try testing.expectEqualStrings("```zig\nconst t: u16 = 2\n```", try hoverText(&h, uri, test_main, "t ="));
    try testing.expectEqualStrings("```zig\nconst gpa: Allocator\n```", try hoverText(&h, uri, test_main, "gpa ="));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

const inactive_main =
    \\const debug = false;
    \\pub fn main() void {
    \\    if (debug) {
    \\        @panic("never");
    \\    }
    \\}
    \\
;

/// exe and test each create a module with a shared root file: their dep points to different
/// packages, and the test's module also has helper
const shared_root_build =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const pkg_a = b.createModule(.{ .root_source_file = b.path("pkg_a/a.zig") });
    \\    const pkg_b = b.createModule(.{ .root_source_file = b.path("pkg_b/b.zig") });
    \\    const exe = b.addExecutable(.{ .name = "demo", .root_module = b.createModule(.{
    \\        .root_source_file = b.path("src/main.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .imports = &.{.{ .name = "dep", .module = pkg_a }},
    \\    }) });
    \\    b.installArtifact(exe);
    \\    const tests = b.addTest(.{ .root_module = b.createModule(.{
    \\        .root_source_file = b.path("src/main.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .imports = &.{ .{ .name = "dep", .module = pkg_b }, .{ .name = "helper", .module = pkg_b } },
    \\    }) });
    \\    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
    \\}
    \\
;

const shared_root_main =
    \\const dep = @import("dep");
    \\pub fn main() void {
    \\    _ = dep.fromA();
    \\}
    \\test "uses the helper" {
    \\    const h = @import("helper");
    \\    const w = h.fromB();
    \\    _ = w;
    \\}
    \\
;

test "a root file shared by modules with different imports resolves the imports of each module" {
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = shared_root_build },
        .{ .path = "src/main.zig", .text = shared_root_main },
        .{ .path = "pkg_a/a.zig", .text = "pub fn fromA() u32 {\n    return 1;\n}\n" },
        .{ .path = "pkg_b/b.zig", .text = "pub const Widget = struct { size: u64 };\npub fn fromB() Widget {\n    return .{ .size = 2 };\n}\n" },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = shared_root_main } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    // Names imported only by the test's module
    try testing.expectEqualStrings("b.zig:0", try gotoAt(&h, uri, shared_root_main, "\"helper\""));
    try testing.expectEqualStrings("b.zig:1", try gotoAt(&h, uri, shared_root_main, "fromB"));
    try testing.expectEqualStrings("```zig\nconst w: Widget\n```", try hoverText(&h, uri, shared_root_main, "w ="));
    // A name imported by both modules: members come from the module of the diagnostics step (the
    // default install, i.e. exe), and the import itself lists the targets in both modules
    try testing.expectEqualStrings("a.zig:0", try gotoAt(&h, uri, shared_root_main, "fromA"));
    try testing.expectEqualStrings("[a.zig:0 b.zig:0]", try gotoAt(&h, uri, shared_root_main, "\"dep\""));
    try testing.expectEqualStrings("[a.zig:0 b.zig:0]", try gotoWith(&h, "textDocument/declaration", uri, shared_root_main, "\"dep\""));
    // At a use of the alias, definition goes to the targets in both modules and declaration
    // stops at the alias
    try testing.expectEqualStrings("[a.zig:0 b.zig:0]", try gotoAt(&h, uri, shared_root_main, "dep.fromA"));
    try testing.expectEqualStrings("main.zig:0", try gotoWith(&h, "textDocument/declaration", uri, shared_root_main, "dep.fromA"));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "code excluded by a comptime condition is published as an unnecessary hint" {
    var project = try fixture.Project.create(&.{.{ .path = "one.zig", .text = inactive_main }});
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{}, .initializationOptions = .{ .diagnostics = .{ .inactive_code = true } } });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "one.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = inactive_main } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    const published = try h.notifications("textDocument/publishDiagnostics");
    try testing.expect(published.len > 0);
    const diags = published[published.len - 1].object.get("params").?.object.get("diagnostics").?.array.items;
    var found = false;
    for (diags) |d| {
        if (!std.mem.eql(u8, d.object.get("source").?.string, "zig-analyzer")) continue;
        found = true;
        const range = d.object.get("range").?.object;
        try testing.expectEqual(2, range.get("start").?.object.get("line").?.integer);
        try testing.expectEqual(15, range.get("start").?.object.get("character").?.integer);
        try testing.expectEqual(4, range.get("end").?.object.get("line").?.integer);
        try testing.expectEqual(4, d.object.get("severity").?.integer);
        try testing.expectEqual(1, d.object.get("tags").?.array.items[0].integer);
    }
    try testing.expect(found);
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "@import(\"builtin\") in single-file mode is the host target" {
    var project = try fixture.Project.create(&.{.{ .path = "one.zig", .text = builtin_main }});
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "one.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = builtin_main } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    const expected = try std.fmt.allocPrint(h.arena.allocator(), "```zig\nconst os: Tag = .{t}\n```", .{@import("builtin").os.tag});
    try testing.expectEqualStrings(expected, try hoverText(&h, uri, builtin_main, "os ="));
    try testing.expectEqualStrings("```zig\nconst m: Optimize = .debug\n```", try hoverText(&h, uri, builtin_main, "m ="));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

const sizes_main =
    \\const std = @import("std");
    \\pub fn main() void {
    \\    const size = @sizeOf(usize);
    \\    const max = std.math.maxInt(usize);
    \\    const vec = @sizeOf(@Vector(2, u8));
    \\    _ = .{ size, max, vec };
    \\}
    \\
;

/// Opens main.zig in the project made of `files` and returns the hovers of `size`, `max` and `vec`
fn sizesHover(files: []const fixture.File, build_args: ?[]const u8) !struct { size: []const u8, max: []const u8, vec: []const u8 } {
    var project = try fixture.Project.create(files);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    const options: ?std.json.Value = if (build_args) |args| try std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(), args, .{}) else null;
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{}, .initializationOptions = options });
    try h.notify("initialized", Empty{});
    const main_path = for (files) |f| {
        if (std.mem.endsWith(u8, f.path, "main.zig")) break f.path;
    } else unreachable;
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), main_path));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = sizes_main } });
    _ = try h.request("zig-analyzer/waitIdle", {});
    const size = try testing.allocator.dupe(u8, try hoverText(&h, uri, sizes_main, "size ="));
    errdefer testing.allocator.free(size);
    const max = try testing.allocator.dupe(u8, try hoverText(&h, uri, sizes_main, "max ="));
    errdefer testing.allocator.free(max);
    const vec = try testing.allocator.dupe(u8, try hoverText(&h, uri, sizes_main, "vec ="));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
    return .{ .size = size, .max = max, .vec = vec };
}

test "pointer width follows the project's target" {
    const wasm = try sizesHover(&.{
        .{ .path = "build.zig", .text = fixture.basic[0].text },
        .{ .path = "src/main.zig", .text = sizes_main },
        .{ .path = "src/lib.zig", .text = "pub fn hello() void {}\n" },
    },
        \\{"build": {"args": ["-Dtarget=wasm32-freestanding"]}}
    );
    defer testing.allocator.free(wasm.size);
    defer testing.allocator.free(wasm.max);
    defer testing.allocator.free(wasm.vec);
    try testing.expectEqualStrings("```zig\nconst size: comptime_int = 4\n```", wasm.size);
    try testing.expectEqualStrings("```zig\nconst max: comptime_int = 4294967295\n```", wasm.max);
    // wasm32 uses the LLVM backend by default: vectors are aligned to their byte size
    try testing.expectEqualStrings("```zig\nconst vec: comptime_int = 2\n```", wasm.vec);

    // Two targets at once, x86_64 (self-hosted backend) and wasm32 (LLVM), with different pointer
    // widths and vector rules: by itself, the file is analyzed in the first compilation that
    // reaches it, the wasm32 one (as its `builtin` is), with exactly that compilation's layout
    // rather than a mixture of both
    const mixed = try sizesHover(&.{
        .{ .path = "build.zig", .text =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const host = b.addObject(.{ .name = "host", .root_module = b.createModule(.{
        \\        .root_source_file = b.path("main.zig"),
        \\        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux }),
        \\    }), .use_llvm = false });
        \\    const wasm = b.addObject(.{ .name = "wasm", .root_module = b.createModule(.{
        \\        .root_source_file = b.path("main.zig"),
        \\        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        \\    }) });
        \\    const check = b.step("check", "Check");
        \\    check.dependOn(&host.step);
        \\    check.dependOn(&wasm.step);
        \\}
        \\
        },
        .{ .path = "main.zig", .text = sizes_main },
    }, null);
    defer testing.allocator.free(mixed.size);
    defer testing.allocator.free(mixed.max);
    defer testing.allocator.free(mixed.vec);
    try testing.expectEqualStrings("```zig\nconst size: comptime_int = 4\n```", mixed.size);
    try testing.expectEqualStrings("```zig\nconst max: comptime_int = 4294967295\n```", mixed.max);
    try testing.expectEqualStrings("```zig\nconst vec: comptime_int = 2\n```", mixed.vec);

    // Single-file mode: the native target
    const single = try sizesHover(&.{.{ .path = "main.zig", .text = sizes_main }}, null);
    defer testing.allocator.free(single.size);
    defer testing.allocator.free(single.max);
    defer testing.allocator.free(single.vec);
    const expected = try std.fmt.allocPrint(testing.allocator, "```zig\nconst size: comptime_int = {d}\n```", .{@sizeOf(usize)});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, single.size);
}

test "results depending on pointer width are recomputed when the target changes" {
    // Imports no file: the result depends on the target only through TargetAbi (not on the module
    // graph)
    const text =
        \\pub fn main() void {
        \\    const size = @sizeOf(usize);
        \\    _ = size;
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = fixture.basic[0].text },
        .{ .path = "src/main.zig", .text = text },
        .{ .path = "src/lib.zig", .text = "pub fn hello() void {}\n" },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    const wasm = try std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(),
        \\{"build": {"args": ["-Dtarget=wasm32-freestanding"]}}
    , .{});
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{}, .initializationOptions = wasm });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });
    _ = try h.request("zig-analyzer/waitIdle", {});
    try testing.expectEqualStrings("```zig\nconst size: comptime_int = 4\n```", try hoverText(&h, uri, text, "size ="));

    // Drop -Dtarget: the project restarts and the target becomes native
    const host = try std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(), "{}", .{});
    try h.notify("workspace/didChangeConfiguration", .{ .settings = host });
    _ = try h.request("zig-analyzer/waitIdle", {});
    const expected = try std.fmt.allocPrint(h.arena.allocator(), "```zig\nconst size: comptime_int = {d}\n```", .{@sizeOf(usize)});
    try testing.expectEqualStrings(expected, try hoverText(&h, uri, text, "size ="));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "type layouts follow the project's target and are recomputed when it changes" {
    // The expected values are the results of zig 0.17.0. The two targets share the pointer width
    // and vector rules but differ in the maximum integer alignment (4 and 16).
    const text =
        \\pub fn main() void {
        \\    const align_u64 = @alignOf(u64);
        \\    const size_s = @sizeOf(struct { a: u8, b: u64 });
        \\    _ = .{ align_u64, size_s };
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = fixture.basic[0].text },
        .{ .path = "src/main.zig", .text = text },
        .{ .path = "src/lib.zig", .text = "pub fn hello() void {}\n" },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    const x86 = try std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(),
        \\{"build": {"args": ["-Dtarget=x86-linux"]}}
    , .{});
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{}, .initializationOptions = x86 });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });
    _ = try h.request("zig-analyzer/waitIdle", {});
    try testing.expectEqualStrings("```zig\nconst align_u64: comptime_int = 4\n```", try hoverText(&h, uri, text, "align_u64 ="));
    try testing.expectEqualStrings("```zig\nconst size_s: comptime_int = 12\n```", try hoverText(&h, uri, text, "size_s ="));

    const wasm = try std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(),
        \\{"build": {"args": ["-Dtarget=wasm32-freestanding"]}}
    , .{});
    try h.notify("workspace/didChangeConfiguration", .{ .settings = wasm });
    _ = try h.request("zig-analyzer/waitIdle", {});
    try testing.expectEqualStrings("```zig\nconst align_u64: comptime_int = 8\n```", try hoverText(&h, uri, text, "align_u64 ="));
    try testing.expectEqualStrings("```zig\nconst size_s: comptime_int = 16\n```", try hoverText(&h, uri, text, "size_s ="));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "vector layouts follow a 32-bit ARM project target" {
    // Expected values are the results of `zig build-obj -target arm-linux-gnueabihf` of each
    // version: the alignment is capped at the stack alignment of 8, and the size of a vector whose
    // byte size is not a power of 2 differs between versions
    const text =
        \\pub fn main() void {
        \\    const align_v = @alignOf(@Vector(8, f32));
        \\    const size_v = @sizeOf(@Vector(4, f32));
        \\    const size_5u64 = @sizeOf(@Vector(5, u64));
        \\    _ = .{ align_v, size_v, size_5u64 };
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = fixture.basic[0].text },
        .{ .path = "src/main.zig", .text = text },
        .{ .path = "src/lib.zig", .text = "pub fn hello() void {}\n" },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    const arm = try std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(),
        \\{"build": {"args": ["-Dtarget=arm-linux-gnueabihf"]}}
    , .{});
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{}, .initializationOptions = arm });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });
    _ = try h.request("zig-analyzer/waitIdle", {});
    try testing.expectEqualStrings("```zig\nconst align_v: comptime_int = 8\n```", try hoverText(&h, uri, text, "align_v ="));
    try testing.expectEqualStrings("```zig\nconst size_v: comptime_int = 16\n```", try hoverText(&h, uri, text, "size_v ="));
    const size_5u64 = switch (za.syntax.Parse.Dialect.of(project.env.version)) {
        .zig_0_17_0 => "```zig\nconst size_5u64: comptime_int = 40\n```",
        .zig_0_17_1 => "```zig\nconst size_5u64: comptime_int = 64\n```",
    };
    try testing.expectEqualStrings(size_5u64, try hoverText(&h, uri, text, "size_5u64 ="));
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "single-file mode: @import(\"root\") is the file itself for goto, references and rename" {
    // Prevents an empty goto on `root.marker` and a rename that misses it and breaks the build
    const text =
        \\const std = @import("std");
        \\const root = @import("root");
        \\pub const marker = 1;
        \\pub fn main() void {
        \\    std.debug.print("{}\n", .{root.marker});
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{.{ .path = "solo.zig", .text = text }});
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "solo.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    try testing.expectEqualStrings("solo.zig:0", try gotoAt(&h, uri, text, "\"root\""));
    try testing.expectEqualStrings("solo.zig:2", try gotoAt(&h, uri, text, "marker})"));
    const refs = try h.request("textDocument/references", .{ .textDocument = .{ .uri = uri }, .position = position(text, "marker ="), .context = .{ .includeDeclaration = true } });
    var lines: std.ArrayList(i64) = .empty;
    for (refs.object.get("result").?.array.items) |loc| try lines.append(h.arena.allocator(), loc.object.get("range").?.object.get("start").?.object.get("line").?.integer);
    try testing.expectEqualSlices(i64, &.{ 2, 4 }, lines.items);
    const renamed = try h.request("textDocument/rename", .{ .textDocument = .{ .uri = uri }, .position = position(text, "marker ="), .newName = "flag" });
    const changes = renamed.object.get("result").?.object.get("changes").?.object.get(uri).?.array.items;
    try testing.expectEqual(2, changes.len);
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "module imports whose names end in .zig or .zon resolve through build.zig" {
    // Prevents `@import("build.zig.zon")` and `@import("foo.zig")` added via `addAnonymousImport`
    // from resolving as relative files instead of the named modules
    const build_zig =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const mod = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .target = b.standardTargetOptions(.{}),
        \\        .optimize = b.standardOptimizeOption(.{}),
        \\    });
        \\    mod.addAnonymousImport("build.zig.zon", .{ .root_source_file = b.path("build.zig.zon") });
        \\    mod.addAnonymousImport("foo.zig", .{ .root_source_file = b.path("other/foo.zig") });
        \\    const exe = b.addExecutable(.{ .name = "demo", .root_module = mod });
        \\    b.installArtifact(exe);
        \\}
        \\
    ;
    const manifest_zon =
        \\.{
        \\    .name = .demo,
        \\    .version = "1.2.3",
        \\    .fingerprint = 0xd642dfa0858809cc,
        \\    .paths = .{""},
        \\}
        \\
    ;
    const other_foo = "pub const from_module: u32 = 42;\n";
    const src_foo = "pub const from_relative: u32 = 99;\n";
    const main_src =
        \\const manifest = @import("build.zig.zon");
        \\const foo = @import("foo.zig");
        \\const rel = @import("./foo.zig");
        \\pub fn main() void {
        \\    const ver = manifest.version;
        \\    const a = foo.from_module;
        \\    const b = rel.from_relative;
        \\    _ = .{ ver, a, b };
        \\    foo.
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = build_zig },
        .{ .path = "build.zig.zon", .text = manifest_zon },
        .{ .path = "other/foo.zig", .text = other_foo },
        .{ .path = "src/foo.zig", .text = src_foo },
        .{ .path = "src/main.zig", .text = main_src },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/main.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = main_src } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    // Goto on the import strings and accessed members targets the exact module files, not sibling
    // paths in `src/`
    const manifest_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "build.zig.zon"));
    const other_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "other/foo.zig"));
    const src_foo_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/foo.zig"));
    const gotoUri = struct {
        fn at(harness: *Harness, doc_uri: []const u8, text: []const u8, needle: []const u8) ![]const u8 {
            const resp = try harness.request("textDocument/definition", .{ .textDocument = .{ .uri = doc_uri }, .position = position(text, needle) });
            return resp.object.get("result").?.object.get("uri").?.string;
        }
    }.at;
    try testing.expectEqualStrings(manifest_uri, try gotoUri(&h, uri, main_src, "\"build.zig.zon\""));
    try testing.expectEqualStrings(other_uri, try gotoUri(&h, uri, main_src, "\"foo.zig\""));
    try testing.expectEqualStrings(src_foo_uri, try gotoUri(&h, uri, main_src, "\"./foo.zig\""));
    try testing.expectEqualStrings("build.zig.zon:2", try gotoAt(&h, uri, main_src, "version;"));
    try testing.expectEqualStrings("foo.zig:0", try gotoAt(&h, uri, main_src, "from_module;"));
    try testing.expectEqualStrings("foo.zig:0", try gotoAt(&h, uri, main_src, "from_relative;"));
    // Hover shows the ZON field value and the module's constant, not the sibling file's
    try testing.expectEqualStrings("```zig\nconst ver: *const [5:0]u8 = \"1.2.3\"\n```", try hoverText(&h, uri, main_src, "ver ="));
    try testing.expectEqualStrings("```zig\nconst a: u32 = 42\n```", try hoverText(&h, uri, main_src, "a ="));
    try testing.expectEqualStrings("```zig\nconst b: u32 = 99\n```", try hoverText(&h, uri, main_src, "b ="));
    // Member completion after `foo.` lists the module's member, not the sibling file's
    const p = position(main_src, "foo.\n");
    const labels = try completionLabels(&h, uri, p.line, p.character + 4);
    try testing.expect(contains(labels, "from_module"));
    try testing.expect(!contains(labels, "from_relative"));
    // Find references on `other/foo.zig`'s `from_module` finds the reference in `src/main.zig`
    const refs = try h.request("textDocument/references", .{ .textDocument = .{ .uri = other_uri }, .position = position(other_foo, "from_module"), .context = .{ .includeDeclaration = true } });
    try testing.expectEqual(2, refs.object.get("result").?.array.items.len);
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "shared file with a relative import in one module and a named module import in another" {
    // Prevents goto and references from dropping the relative file or inverting priority when a
    // shared file resolves `@import("foo.zig")` relatively in one compile step and via
    // `addAnonymousImport` in another
    const build_zig =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const mod_rel = b.createModule(.{
        \\        .root_source_file = b.path("src/shared.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    const exe_rel = b.addExecutable(.{ .name = "rel", .root_module = mod_rel });
        \\    b.installArtifact(exe_rel);
        \\    const mod_named = b.createModule(.{
        \\        .root_source_file = b.path("src/shared.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    mod_named.addAnonymousImport("foo.zig", .{ .root_source_file = b.path("other/foo.zig") });
        \\    const exe_named = b.addExecutable(.{ .name = "named", .root_module = mod_named });
        \\    const named_step = b.step("named", "build with named module");
        \\    named_step.dependOn(&exe_named.step);
        \\}
        \\
    ;
    const src_foo = "pub const value: u32 = 1;\n";
    const other_foo = "pub const value: u32 = 2;\n";
    const shared_src =
        \\const foo = @import("foo.zig");
        \\pub fn main() void {
        \\    const v = foo.value;
        \\    _ = v;
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = build_zig },
        .{ .path = "src/foo.zig", .text = src_foo },
        .{ .path = "other/foo.zig", .text = other_foo },
        .{ .path = "src/shared.zig", .text = shared_src },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const shared_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/shared.zig"));
    const src_foo_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/foo.zig"));
    const other_foo_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "other/foo.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = shared_uri, .languageId = "zig", .version = 1, .text = shared_src } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    // Goto on `@import("foo.zig")` and `foo.value` lists both targets in module priority order:
    // `exe_rel` (`src/foo.zig`) first, `exe_named` (`other/foo.zig`) second
    const import_def = try h.request("textDocument/definition", .{ .textDocument = .{ .uri = shared_uri }, .position = position(shared_src, "\"foo.zig\"") });
    const import_locs = import_def.object.get("result").?.array.items;
    try testing.expectEqual(2, import_locs.len);
    try testing.expectEqualStrings(src_foo_uri, import_locs[0].object.get("uri").?.string);
    try testing.expectEqualStrings(other_foo_uri, import_locs[1].object.get("uri").?.string);

    const member_def = try h.request("textDocument/definition", .{ .textDocument = .{ .uri = shared_uri }, .position = position(shared_src, "value;") });
    const member_locs = member_def.object.get("result").?.array.items;
    try testing.expectEqual(2, member_locs.len);
    try testing.expectEqualStrings(src_foo_uri, member_locs[0].object.get("uri").?.string);
    try testing.expectEqualStrings(other_foo_uri, member_locs[1].object.get("uri").?.string);

    // Single-target inference (hover) follows the highest-priority module (`exe_rel` -> `1`)
    try testing.expectEqualStrings("```zig\nconst v: u32 = 1\n```", try hoverText(&h, shared_uri, shared_src, "v ="));

    // Find references on both `src/foo.zig` and `other/foo.zig` finds the shared reference
    const rel_refs = try h.request("textDocument/references", .{ .textDocument = .{ .uri = src_foo_uri }, .position = position(src_foo, "value"), .context = .{ .includeDeclaration = true } });
    try testing.expectEqual(2, rel_refs.object.get("result").?.array.items.len);
    const mod_refs = try h.request("textDocument/references", .{ .textDocument = .{ .uri = other_foo_uri }, .position = position(other_foo, "value"), .context = .{ .includeDeclaration = true } });
    try testing.expectEqual(2, mod_refs.object.get("result").?.array.items.len);

    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

test "nested member goto resolves secondary relative file when primary module import root is unresolved" {
    // Prevents `cfg.sub.value` goto and references from failing when the primary module defines
    // `"cfg.zig"` with an unknown generated root while a secondary module resolves sibling
    // `src/cfg.zig`, while keeping inference unresolved for the primary module
    const build_zig =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const mod_gen = b.createModule(.{
        \\        .root_source_file = b.path("src/shared.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    mod_gen.addImport("cfg.zig", b.createModule(.{}));
        \\    b.installArtifact(b.addExecutable(.{ .name = "gen", .root_module = mod_gen }));
        \\    const mod_rel = b.createModule(.{
        \\        .root_source_file = b.path("src/shared.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    const rel_step = b.step("rel", "build relative variant");
        \\    rel_step.dependOn(&b.addExecutable(.{ .name = "rel", .root_module = mod_rel }).step);
        \\}
        \\
    ;
    const src_cfg =
        \\pub const sub = struct {
        \\    pub const value: u32 = 1;
        \\};
        \\
    ;
    const shared_src =
        \\const cfg = @import("cfg.zig");
        \\pub fn main() void {
        \\    const s = cfg.sub;
        \\    const v = cfg.sub.value;
        \\    const w = s.value;
        \\    _ = .{ v, w };
        \\}
        \\
    ;
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = build_zig },
        .{ .path = "src/cfg.zig", .text = src_cfg },
        .{ .path = "src/shared.zig", .text = shared_src },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), project.root);
    _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    try h.notify("initialized", Empty{});
    const shared_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/shared.zig"));
    const cfg_uri = try za.base.uri.fromPath(h.arena.allocator(), try project.path(h.arena.allocator(), "src/cfg.zig"));
    try h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = shared_uri, .languageId = "zig", .version = 1, .text = shared_src } });
    _ = try h.request("zig-analyzer/waitIdle", {});

    // Goto reaches both `cfg.sub` and nested `cfg.sub.value` (and through local alias `s.value`)
    try testing.expectEqualStrings("cfg.zig:0", try gotoAt(&h, shared_uri, shared_src, "sub;"));
    try testing.expectEqualStrings("cfg.zig:1", try gotoAt(&h, shared_uri, shared_src, "value;\n    const w"));
    try testing.expectEqualStrings("cfg.zig:1", try gotoAt(&h, shared_uri, shared_src, "value;\n    _ ="));
    // Inference still treats the primary rootless import as unresolved
    try testing.expectEqualStrings("```zig\nconst v: unknown\n```", try hoverText(&h, shared_uri, shared_src, "v ="));
    // References on `src/cfg.zig`'s `value` find both nested uses in `src/shared.zig`
    const refs = try h.request("textDocument/references", .{ .textDocument = .{ .uri = cfg_uri }, .position = position(src_cfg, "value"), .context = .{ .includeDeclaration = true } });
    try testing.expectEqual(3, refs.object.get("result").?.array.items.len);

    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}
