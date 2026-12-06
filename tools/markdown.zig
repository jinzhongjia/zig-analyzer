//! Renders the Markdown subset used by the documentation pages of the website:
//! headings, paragraphs, unordered and ordered lists, fenced code blocks, tables, links,
//! bold text, and code spans.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The error set of the mutually recursive block renderers
const Error = Allocator.Error || Io.Writer.Error;

pub const Options = struct {
    /// Path of the document, passed to `resolve` for relative links
    path: []const u8 = "",
    /// Maps a link target written in the document to the URL to write; null keeps it as written
    resolve: ?*const fn (arena: Allocator, path: []const u8, target: []const u8) Allocator.Error!?[]const u8 = null,
};

/// Renders `source` as HTML
pub fn render(arena: Allocator, w: *Io.Writer, source: []const u8, options: Options) !void {
    try blocks(arena, w, try splitLines(arena, source), options);
}

fn splitLines(arena: Allocator, source: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));
    return lines.items;
}

fn blocks(arena: Allocator, w: *Io.Writer, lines: []const []const u8, options: Options) Error!void {
    var i: usize = 0;
    while (i < lines.len) {
        const line = lines[i];
        if (isBlank(line)) {
            i += 1;
        } else if (fenceLanguage(line) != null) {
            i = try codeBlock(w, lines, i);
        } else if (heading(line)) |h| {
            try w.print("<h{d}>", .{h.level});
            try inlineText(arena, w, h.text, options);
            try w.print("</h{d}>\n", .{h.level});
            i += 1;
        } else if (i + 1 < lines.len and isTableRow(line) and isSeparatorRow(lines[i + 1])) {
            i = try table(arena, w, lines, i, options);
        } else if (listMarker(line) != null) {
            i = try list(arena, w, lines, i, options);
        } else {
            i = try paragraph(arena, w, lines, i, options);
        }
    }
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

fn indent(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

/// The language of an opening code fence, or null when the line does not open one
fn fenceLanguage(line: []const u8) ?[]const u8 {
    const text = std.mem.trimStart(u8, line, " \t");
    const n = runLength(text, 0, '`');
    if (n < 3) return null;
    return std.mem.trim(u8, text[n..], " \t");
}

fn isFenceEnd(line: []const u8) bool {
    const text = std.mem.trimStart(u8, line, " \t");
    const n = runLength(text, 0, '`');
    return n >= 3 and std.mem.trim(u8, text[n..], " \t").len == 0;
}

fn codeBlock(w: *Io.Writer, lines: []const []const u8, start: usize) !usize {
    const lang = fenceLanguage(lines[start]) orelse "";
    try w.writeAll("<pre><code");
    if (lang.len > 0) {
        try w.writeAll(" class=\"language-");
        try attr(w, lang);
        try w.writeByte('"');
    }
    try w.writeByte('>');
    var i = start + 1;
    while (i < lines.len and !isFenceEnd(lines[i])) : (i += 1) {
        try escape(w, lines[i]);
        try w.writeByte('\n');
    }
    try w.writeAll("</code></pre>\n");
    return if (i < lines.len) i + 1 else i;
}

const Heading = struct { level: u8, text: []const u8 };

fn heading(line: []const u8) ?Heading {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    if (n == 0 or n > 6 or n == line.len or line[n] != ' ') return null;
    return .{ .level = @intCast(n), .text = std.mem.trim(u8, line[n + 1 ..], " ") };
}

const Marker = struct { ordered: bool, rest: []const u8 };

fn listMarker(line: []const u8) ?Marker {
    const ind = indent(line);
    if (ind > 3 or ind == line.len) return null;
    const text = line[ind..];
    if ((text[0] == '-' or text[0] == '*') and text.len > 1 and text[1] == ' ')
        return .{ .ordered = false, .rest = text[2..] };
    var j: usize = 0;
    while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
    if (j > 0 and j + 1 < text.len and text[j] == '.' and text[j + 1] == ' ')
        return .{ .ordered = true, .rest = text[j + 2 ..] };
    return null;
}

fn isTableRow(line: []const u8) bool {
    const text = std.mem.trimStart(u8, line, " ");
    return text.len > 0 and text[0] == '|';
}

fn isSeparatorRow(line: []const u8) bool {
    if (!isTableRow(line)) return false;
    var cells: usize = 0;
    var it = std.mem.splitScalar(u8, line, '|');
    while (it.next()) |cell| {
        const text = std.mem.trim(u8, cell, " ");
        if (text.len == 0) continue;
        var dashes: usize = 0;
        for (text) |c| switch (c) {
            '-' => dashes += 1,
            ':' => {},
            else => return false,
        };
        if (dashes == 0) return false;
        cells += 1;
    }
    return cells > 0;
}

fn tableCells(arena: Allocator, line: []const u8) Allocator.Error![]const []const u8 {
    var cells: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, line, '|');
    while (it.next()) |cell| try cells.append(arena, std.mem.trim(u8, cell, " "));
    var start: usize = 0;
    var end: usize = cells.items.len;
    if (start < end and cells.items[start].len == 0) start += 1;
    if (end > start and cells.items[end - 1].len == 0) end -= 1;
    return cells.items[start..end];
}

fn table(arena: Allocator, w: *Io.Writer, lines: []const []const u8, start: usize, options: Options) !usize {
    try w.writeAll("<div class=\"table-wrap\">\n<table>\n<thead><tr>");
    for (try tableCells(arena, lines[start])) |cell| {
        try w.writeAll("<th>");
        try inlineText(arena, w, cell, options);
        try w.writeAll("</th>");
    }
    try w.writeAll("</tr></thead>\n<tbody>\n");
    var i = start + 2;
    while (i < lines.len and isTableRow(lines[i])) : (i += 1) {
        try w.writeAll("<tr>");
        for (try tableCells(arena, lines[i])) |cell| {
            try w.writeAll("<td>");
            try inlineText(arena, w, cell, options);
            try w.writeAll("</td>");
        }
        try w.writeAll("</tr>\n");
    }
    try w.writeAll("</tbody>\n</table>\n</div>\n");
    return i;
}

fn isBlockStart(lines: []const []const u8, i: usize) bool {
    const line = lines[i];
    if (fenceLanguage(line) != null or heading(line) != null or listMarker(line) != null) return true;
    return isTableRow(line) and i + 1 < lines.len and isSeparatorRow(lines[i + 1]);
}

fn paragraph(arena: Allocator, w: *Io.Writer, lines: []const []const u8, start: usize, options: Options) !usize {
    try w.writeAll("<p>");
    var i = start;
    var first = true;
    while (i < lines.len and !isBlank(lines[i]) and !isBlockStart(lines, i)) : (i += 1) {
        if (!first) try w.writeByte(' ');
        try inlineText(arena, w, lines[i], options);
        first = false;
    }
    try w.writeAll("</p>\n");
    return i;
}

fn list(arena: Allocator, w: *Io.Writer, lines: []const []const u8, start: usize, options: Options) Error!usize {
    const first = listMarker(lines[start]).?;
    const tag = if (first.ordered) "ol" else "ul";
    try w.print("<{s}>\n", .{tag});
    var i = start;
    while (i < lines.len) {
        const marker = listMarker(lines[i]) orelse break;
        if (marker.ordered != first.ordered) break;
        var item: std.ArrayListUnmanaged(u8) = .empty;
        try item.appendSlice(arena, marker.rest);
        i += 1;
        while (i < lines.len) {
            const line = lines[i];
            if (isBlank(line)) {
                // Blank lines continue the item only when indented content follows
                var j = i;
                while (j < lines.len and isBlank(lines[j])) j += 1;
                if (j < lines.len and indent(lines[j]) >= 2) {
                    try item.appendSlice(arena, "\n\n");
                    i = j;
                    continue;
                }
                break;
            }
            const ind = indent(line);
            if (ind < 2) break;
            try item.append(arena, '\n');
            try item.appendSlice(arena, line[@min(ind, 2)..]);
            i += 1;
        }
        try w.writeAll("<li>");
        const content = std.mem.trim(u8, item.items, " \n");
        if (singleParagraph(content)) {
            try inlineText(arena, w, content, options);
        } else {
            try blocks(arena, w, try splitLines(arena, content), options);
        }
        try w.writeAll("</li>\n");
    }
    try w.print("</{s}>\n", .{tag});
    return i;
}

fn singleParagraph(text: []const u8) bool {
    if (std.mem.find(u8, text, "\n\n") != null) return false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (first) {
            first = false;
            continue;
        }
        if (fenceLanguage(line) != null or heading(line) != null or listMarker(line) != null) return false;
    }
    return true;
}

const Link = struct { label: []const u8, target: []const u8, end: usize };

fn link(text: []const u8, start: usize) ?Link {
    const mid = std.mem.findScalarPos(u8, text, start + 1, ']') orelse return null;
    if (mid + 1 >= text.len or text[mid + 1] != '(') return null;
    const close = std.mem.findScalarPos(u8, text, mid + 2, ')') orelse return null;
    return .{ .label = text[start + 1 .. mid], .target = text[mid + 2 .. close], .end = close + 1 };
}

fn runLength(text: []const u8, start: usize, ch: u8) usize {
    var n: usize = 0;
    while (start + n < text.len and text[start + n] == ch) n += 1;
    return n;
}

fn findRun(text: []const u8, from: usize, n: usize) ?usize {
    var i = from;
    while (i < text.len) {
        if (text[i] == '`') {
            const run = runLength(text, i, '`');
            if (run == n) return i;
            i += run;
        } else {
            i += 1;
        }
    }
    return null;
}

fn inlineText(arena: Allocator, w: *Io.Writer, text: []const u8, options: Options) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '`') {
            const open = runLength(text, i, '`');
            if (findRun(text, i + open, open)) |end| {
                try w.writeAll("<code>");
                try escape(w, text[i + open .. end]);
                try w.writeAll("</code>");
                i = end + open;
            } else {
                for (0..open) |_| try w.writeByte('`');
                i += open;
            }
        } else if (c == '*' and i + 1 < text.len and text[i + 1] == '*') {
            if (std.mem.findPos(u8, text, i + 2, "**")) |end| {
                try w.writeAll("<strong>");
                try inlineText(arena, w, text[i + 2 .. end], options);
                try w.writeAll("</strong>");
                i = end + 2;
            } else {
                try w.writeAll("**");
                i += 2;
            }
        } else if (c == '[') {
            if (link(text, i)) |l| {
                const target = if (options.resolve) |resolve|
                    (try resolve(arena, options.path, l.target)) orelse l.target
                else
                    l.target;
                try w.writeAll("<a href=\"");
                try attr(w, target);
                try w.writeAll("\">");
                try inlineText(arena, w, l.label, options);
                try w.writeAll("</a>");
                i = l.end;
            } else {
                try w.writeByte('[');
                i += 1;
            }
        } else {
            if (c == '\n') {
                try w.writeByte(' ');
            } else {
                try escapeChar(w, c);
            }
            i += 1;
        }
    }
}

fn escape(w: *Io.Writer, text: []const u8) !void {
    for (text) |c| try escapeChar(w, c);
}

fn escapeChar(w: *Io.Writer, c: u8) !void {
    switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(c),
    }
}

fn attr(w: *Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '"' => try w.writeAll("&quot;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(c),
    };
}

fn testRender(arena: Allocator, source: []const u8, options: Options) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try render(arena, &out.writer, source, options);
    return out.written();
}

test "blocks and inline" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        \\<h1>Title</h1>
        \\<p>Some <strong>bold</strong> and <code>code &lt;x&gt;</code> and a <a href="https://example.com">link</a>.</p>
        \\<ul>
        \\<li>one</li>
        \\<li>two</li>
        \\</ul>
        \\<ol>
        \\<li>first</li>
        \\<li>second</li>
        \\</ol>
        \\<pre><code class="language-zig">const a = 1 &lt; 2;
        \\</code></pre>
        \\
    , try testRender(arena,
        \\# Title
        \\
        \\Some **bold** and `code <x>` and a [link](https://example.com).
        \\
        \\- one
        \\- two
        \\
        \\1. first
        \\2. second
        \\
        \\```zig
        \\const a = 1 < 2;
        \\```
    , .{}));
}

test "table" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        \\<div class="table-wrap">
        \\<table>
        \\<thead><tr><th>a</th><th>b</th></tr></thead>
        \\<tbody>
        \\<tr><td>1</td><td><code>x</code></td></tr>
        \\</tbody>
        \\</table>
        \\</div>
        \\
    , try testRender(arena,
        \\| a | b |
        \\| --- | --- |
        \\| 1 | `x` |
    , .{}));
}

test "list items with continuation lines and code" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        \\<ul>
        \\<li><p>item one continues here</p>
        \\<pre><code class="language-zig">const x = 1;
        \\</code></pre>
        \\</li>
        \\<li>item two</li>
        \\</ul>
        \\
    , try testRender(arena,
        \\- item one
        \\  continues here
        \\  ```zig
        \\  const x = 1;
        \\  ```
        \\- item two
    , .{}));
}

fn testResolve(arena: Allocator, path: []const u8, target: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.startsWith(u8, target, "#")) return null;
    return try std.fmt.allocPrint(arena, "/docs/{s}/{s}", .{ path, target });
}

test "link resolution" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        \\<p>See <a href="/docs/features/completion.md/other.md">other</a> and <a href="#here">here</a>.</p>
        \\
    , try testRender(arena, "See [other](other.md) and [here](#here).", .{ .path = "features/completion.md", .resolve = testResolve }));
}
