//! End-to-end: the runnables of a file (`zig-analyzer/runnables`) and their code lenses, computed
//! from the build graph. Runs only with a real zig (`zig build test-all`).

const std = @import("std");
const testing = std.testing;
const za = @import("../zig_analyzer.zig");
const fixture = za.project.fixture;
const Harness = @import("test_harness.zig").Harness;

const Empty = struct {};

const Session = struct {
    project: fixture.Project,
    h: Harness,

    /// `commands`: the client commands it declares in `experimental.commands.commands`
    fn start(s: *Session, files: []const fixture.File, commands: []const []const u8) !std.json.Value {
        s.project = try fixture.Project.create(files);
        errdefer s.project.deinit();
        try s.h.start();
        const a = s.h.arena.allocator();
        const resp = try s.h.request("initialize", .{
            .rootUri = try za.base.uri.fromPath(a, s.project.root),
            .capabilities = .{ .experimental = .{ .commands = .{ .commands = commands } } },
            .initializationOptions = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"diagnostics\": {\"compiler\": false}}", .{}),
        });
        try s.h.notify("initialized", Empty{});
        return resp.object.get("result").?.object.get("capabilities").?;
    }

    fn finish(s: *Session) void {
        _ = s.h.request("shutdown", {}) catch {};
        s.h.notify("exit", {}) catch {};
        s.h.finish();
        s.project.deinit();
    }

    fn open(s: *Session, path: []const u8, text: []const u8) ![]const u8 {
        const a = s.h.arena.allocator();
        const u = try za.base.uri.fromPath(a, try s.project.path(a, path));
        try s.h.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = u, .languageId = "zig", .version = 1, .text = text } });
        _ = try s.h.request("zig-analyzer/waitIdle", {});
        return u;
    }

    /// The runnables of `u`, one per line: "line kind label: program args (in cwd) [debug: build
    /// args -> program]", with the project root shown as `<root>` and the zig executable as `zig`
    fn runnables(s: *Session, u: []const u8) ![]const u8 {
        const resp = try s.h.request("zig-analyzer/runnables", .{ .textDocument = .{ .uri = u } });
        return s.describe(resp.object.get("result").?.array.items);
    }

    fn describe(s: *Session, list: []const std.json.Value) ![]const u8 {
        const a = s.h.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (list) |r| {
            const o = r.object;
            try out.print(a, "{d} {s} {s}: ", .{ o.get("range").?.object.get("start").?.object.get("line").?.integer, o.get("kind").?.string, o.get("label").?.string });
            try s.command(&out, o.get("command").?);
            if (o.get("debug")) |d| if (d != .null) {
                try out.appendSlice(a, " [debug: ");
                try s.command(&out, d.object.get("build").?);
                try out.print(a, " -> {s}]", .{try s.shown(d.object.get("program").?.string)});
            };
            try out.append(a, '\n');
        }
        return out.items;
    }

    fn command(s: *Session, out: *std.ArrayList(u8), c: std.json.Value) !void {
        const a = s.h.arena.allocator();
        try out.appendSlice(a, if (std.mem.eql(u8, std.fs.path.stem(c.object.get("program").?.string), "zig")) "zig" else "?");
        for (c.object.get("args").?.array.items) |arg| try out.print(a, " {s}", .{try s.shown(arg.string)});
        try out.print(a, " (in {s})", .{try s.shown(c.object.get("cwd").?.string)});
    }

    /// `text` with the project root replaced by `<root>` and the separators made `/`; a path in
    /// the global cache is shown as `<cache>/<its last two components>`
    fn shown(s: *Session, text: []const u8) ![]const u8 {
        const a = s.h.arena.allocator();
        const replaced = try std.mem.replaceOwned(u8, a, text, s.project.root, "<root>");
        std.mem.replaceScalar(u8, replaced, '\\', '/');
        // An executable is `name.exe` on Windows
        const bare = try std.mem.replaceOwned(u8, a, replaced, ".exe", "");
        return s.cache(bare);
    }

    fn cache(s: *Session, replaced: []const u8) ![]const u8 {
        const a = s.h.arena.allocator();
        if (std.mem.indexOf(u8, replaced, "zig-analyzer-debug/") != null and std.mem.indexOf(u8, replaced, "<root>") == null) {
            const eq = if (std.mem.indexOfScalar(u8, replaced, '=')) |i| i + 1 else 0;
            const name = std.fs.path.basename(replaced);
            return std.fmt.allocPrint(a, "{s}<cache>/{s}", .{ replaced[0..eq], name });
        }
        return replaced;
    }
};

const app_build =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const filter = b.option([]const u8, "test-filter", "Run only the tests whose names contain this");
    \\    const exe = b.addExecutable(.{ .name = "app", .root_module = b.createModule(.{
    \\        .root_source_file = b.path("src/main.zig"),
    \\        .target = b.graph.host,
    \\    }) });
    \\    b.installArtifact(exe);
    \\    const run = b.addRunArtifact(exe);
    \\    run.step.dependOn(b.getInstallStep());
    \\    b.step("run", "Run the app").dependOn(&run.step);
    \\    const tests = b.addTest(.{ .root_module = exe.root_module, .filters = if (filter) |f| &.{f} else &.{} });
    \\    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
    \\}
    \\
;

const app_main =
    \\const std = @import("std");
    \\const util = @import("util.zig");
    \\
    \\/// Entry point
    \\pub fn main() void {
    \\    std.debug.print("{d}\n", .{util.add(1, 2)});
    \\}
    \\
    \\test "adds \"two\"" {
    \\    try std.testing.expectEqual(3, util.add(1, 2));
    \\}
    \\
    \\test main {}
    \\
    \\test {}
    \\
;

const app_util =
    \\pub fn add(a: u32, b: u32) u32 {
    \\    return a + b;
    \\}
    \\
;

test "runnables: a build.zig project with a test-filter option runs each test through the build" {
    var s: Session = undefined;
    _ = try s.start(&.{
        .{ .path = "build.zig", .text = app_build },
        .{ .path = "src/main.zig", .text = app_main },
        .{ .path = "src/util.zig", .text = app_util },
    }, &.{});
    defer s.finish();
    const u = try s.open("src/main.zig", app_main);
    try testing.expectEqualStrings(
        \\4 run zig build run: zig build run (in <root>) [debug: zig build install --prefix <root>/.zig-cache/zig-analyzer-debug (in <root>) -> <root>/.zig-cache/zig-analyzer-debug/bin/app]
        \\8 test zig build test: zig build test (in <root>)
        \\8 test test "adds \"two\"" (test): zig build test -Dtest-filter=main.test.adds "two" (in <root>)
        \\12 test test main (test): zig build test -Dtest-filter=main.decltest.main (in <root>)
        \\
    , try s.runnables(u));
}

test "runnables: without a test-filter option, a file of a compilation is not run with zig test" {
    var s: Session = undefined;
    const build = try std.mem.replaceOwned(u8, testing.allocator, app_build,
        \\    const filter = b.option([]const u8, "test-filter", "Run only the tests whose names contain this");
        \\
    , "    const filter: ?[]const u8 = null;\n");
    defer testing.allocator.free(build);
    _ = try s.start(&.{
        .{ .path = "build.zig", .text = build },
        .{ .path = "src/main.zig", .text = app_main },
        .{ .path = "src/util.zig", .text = app_util },
        .{ .path = "src/uses_module.zig", .text = "const dep = @import(\"dep\");\ntest \"x\" {}\n" },
        .{ .path = "src/sub/up.zig", .text = "const util = @import(\"../util.zig\");\ntest \"y\" {}\n" },
    }, &.{});
    defer s.finish();
    const u = try s.open("src/main.zig", app_main);
    try testing.expectEqualStrings(
        \\4 run zig build run: zig build run (in <root>) [debug: zig build install --prefix <root>/.zig-cache/zig-analyzer-debug (in <root>) -> <root>/.zig-cache/zig-analyzer-debug/bin/app]
        \\8 test zig build test: zig build test (in <root>)
        \\
    , try s.runnables(u));
    // A file that needs a module from build.zig cannot run on its own
    const other = try s.open("src/uses_module.zig", "const dep = @import(\"dep\");\ntest \"x\" {}\n");
    try testing.expectEqualStrings("", try s.runnables(other));
    // Nor a file that imports one outside its own directory: that is outside the module root of `zig test`
    const up = try s.open("src/sub/up.zig", "const util = @import(\"../util.zig\");\ntest \"y\" {}\n");
    try testing.expectEqualStrings("", try s.runnables(up));
}

test "runnables: a file outside any project runs with zig run and zig test" {
    var s: Session = undefined;
    const text =
        \\const std = @import("std");
        \\pub fn main() void {}
        \\test "one" {}
        \\
    ;
    _ = try s.start(&.{.{ .path = "script.zig", .text = text }}, &.{});
    defer s.finish();
    const u = try s.open("script.zig", text);
    try testing.expectEqualStrings(
        \\1 run zig run script.zig: zig run <root>/script.zig (in <root>) [debug: zig build-exe <root>/script.zig -femit-bin=<cache>/script (in <root>) -> <cache>/script]
        \\2 test test "one": zig test <root>/script.zig --test-filter script.test.one (in <root>) [debug: zig test <root>/script.zig --test-filter script.test.one --test-no-exec -femit-bin=<cache>/test-script (in <root>) -> <cache>/test-script]
        \\
    , try s.runnables(u));
}

test "runnables: a test declared before main comes first" {
    var s: Session = undefined;
    const text = "test \"one\" {}\npub fn main() void {}\n";
    _ = try s.start(&.{.{ .path = "script.zig", .text = text }}, &.{});
    defer s.finish();
    const u = try s.open("script.zig", text);
    const out = try s.runnables(u);
    try testing.expect(std.mem.startsWith(u8, out, "0 test "));
    try testing.expect(std.mem.indexOf(u8, out, "\n1 run ") != null);
}

test "runnables: code lenses are offered only to a client that runs their commands" {
    {
        var s: Session = undefined;
        const caps = try s.start(&.{.{ .path = "script.zig", .text = "pub fn main() void {}\n" }}, &.{});
        defer s.finish();
        try testing.expect(caps.object.get("codeLensProvider") == null);
    }
    var s: Session = undefined;
    const text = "pub fn main() void {}\ntest \"one\" {}\n";
    const caps = try s.start(&.{.{ .path = "script.zig", .text = text }}, &.{"zig-analyzer.run"});
    defer s.finish();
    try testing.expect(caps.object.get("codeLensProvider") != null);
    const u = try s.open("script.zig", text);
    const resp = try s.h.request("textDocument/codeLens", .{ .textDocument = .{ .uri = u } });
    const lenses = resp.object.get("result").?.array.items;
    // Run lenses only: the client does not run `zig-analyzer.debug`
    try testing.expectEqual(2, lenses.len);
    const first = lenses[0].object.get("command").?.object;
    try testing.expectEqualStrings("▶ Run", first.get("title").?.string);
    try testing.expectEqualStrings("zig-analyzer.run", first.get("command").?.string);
    const arg = first.get("arguments").?.array.items[0];
    try testing.expectEqualStrings("zig run script.zig", arg.object.get("label").?.string);
    try testing.expectEqualStrings("▶ Run test", lenses[1].object.get("command").?.object.get("title").?.string);
}

const std_lib_build =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const t = b.addTest(.{
    \\        .root_module = b.createModule(.{ .root_source_file = b.path("lib/std/std.zig"), .target = b.graph.host }),
    \\        .zig_lib_dir = b.path("lib"),
    \\    });
    \\    b.step("check", "Compile the tests").dependOn(&t.step);
    \\}
    \\
;

const std_lib_mem = "pub fn trimEnd() void {}\ntest \"std test\" {}\n";

test "runnables: a file of the standard library has no code lenses" {
    var s: Session = undefined;
    _ = try s.start(&.{
        .{ .path = "build.zig", .text = std_lib_build },
        .{ .path = "lib/std/std.zig", .text = "pub const mem = @import(\"mem.zig\");\n" },
        .{ .path = "lib/std/mem.zig", .text = std_lib_mem },
    }, &.{"zig-analyzer.run"});
    defer s.finish();
    const u = try s.open("lib/std/mem.zig", std_lib_mem);
    const resp = try s.h.request("textDocument/codeLens", .{ .textDocument = .{ .uri = u } });
    try testing.expectEqual(0, resp.object.get("result").?.array.items.len);
}
