//! Builds the website, zig-analyzer.dev, from `website/` in every language.
//!
//! Usage: zig build website (writes zig-out/website, the directory wrangler.jsonc serves)
//!        website <website directory> <output directory>
//!
//! - `pages/<name>.html` are page templates. Each is written once per language: the default
//!   language at `<name>.html`, the others at `<path>/<name>.html`. Cloudflare serves them without
//!   the extension, and `index` as the directory (`/`, `/zh-cn/configuration`). A page named
//!   `<name>.en.html` is written only in the default language, for content that has no
//!   translation: it has no alternates, and its language menu links to each language's home page.
//!   A file whose name starts with `_` is a layout, not a page.
//! - With a docs directory argument, `editors.md` and every `features/*.md` of it become
//!   English-only pages under `docs/`, rendered from the layout `pages/_docs.html`.
//! - `i18n/languages.zon` lists the languages, the default first; `i18n/<code>.zon` holds the
//!   strings of each, a struct of string fields. Every language has exactly the keys of the default
//!   language, and every key is used by a template, so a missing, renamed, or leftover translation
//!   fails the build. A translation also has the HTML tags and `<code>` texts of the default
//!   language's string, in any order, so that it keeps every link and name.
//! - `sitemap.xml` is generated: every page in every language, with its alternates.
//! - Every other file is copied as is.
//!
//! Template placeholders:
//! - `{{key}}`: the string `key` of the page's language, an HTML fragment.
//! - `{{key|attr}}`: the same string as plain text in an attribute value or a JSON string, where it
//!   may not contain `"`, `\`, `<`, `>`, or a line break.
//! - `{{=lang}}`: the language code; `{{=locale}}`: its Open Graph locale; `{{=root}}`: the path of
//!   the language's home page (`/`, `/zh-cn/`); `{{=url}}`: the page's absolute URL.
//! - `{{=alternates}}`: the `<head>` links to the page in every language (`hreflang`) and the
//!   `og:locale:alternate` of the other languages.
//! - `{{=languages}}`: the items of the language menu, each linking to the page in its language.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const markdown = @import("markdown.zig");

const site_url = "https://zig-analyzer.dev";

pub const Language = struct {
    /// BCP 47 code, as in `lang` and `hreflang`, and the name of the strings file
    code: []const u8,
    /// Directory of the language's pages; empty for the default language
    path: []const u8,
    /// Name of the language in itself, for the language menu
    name: []const u8,
    /// Open Graph locale (`en_US`)
    locale: []const u8,
};

pub const Strings = std.StringArrayHashMapUnmanaged([]const u8);

pub const Page = struct {
    /// File name without `.html`
    name: []const u8,
    template: []const u8,
    /// Written only in the default language, with no translated copies
    default_only: bool = false,
    /// Values of the `{{=key}}` variables that are not built in, such as a documentation page's
    /// title and rendered content
    vars: ?*const std.StringHashMapUnmanaged([]const u8) = null,
};

pub const Site = struct {
    languages: []const Language,
    /// Strings of each language, in the order of `languages`
    strings: []const Strings,
    pages: []const Page,
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) {
        std.debug.print("usage: {s} <website directory> <output directory> [docs directory]\n", .{args[0]});
        return 2;
    }
    var diag_buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writer(io, &diag_buf);
    const diag = &stderr.interface;
    defer diag.flush() catch {};
    const cwd = Io.Dir.cwd();
    var src = try cwd.openDir(io, args[1], .{ .iterate = true });
    defer src.close(io);
    const docs: ?Io.Dir = if (args.len == 4) try cwd.openDir(io, args[3], .{ .iterate = true }) else null;
    defer if (docs) |dir| dir.close(io);

    const site = load(io, arena, diag, src, docs) catch |err| switch (err) {
        error.Invalid => return 1,
        else => |e| return e,
    };
    if (!try checkKeys(arena, diag, site)) return 1;

    try cwd.deleteTree(io, args[2]);
    var out = try cwd.createDirPathOpen(io, args[2], .{});
    defer out.close(io);

    for (site.languages, 0..) |lang, l| {
        for (site.pages) |page| {
            if (page.default_only and l != 0) continue;
            var w: Io.Writer.Allocating = .init(arena);
            expand(&w.writer, diag, site, page, l) catch |err| switch (err) {
                error.BadTemplate => return 1,
                else => |e| return e,
            };
            const file = if (lang.path.len == 0)
                try std.fmt.allocPrint(arena, "{s}.html", .{page.name})
            else
                try std.fmt.allocPrint(arena, "{s}/{s}.html", .{ lang.path, page.name });
            if (std.fs.path.dirname(file)) |dir| try out.createDirPath(io, dir);
            try out.writeFile(io, .{ .sub_path = file, .data = w.written() });
        }
    }

    var sitemap_w: Io.Writer.Allocating = .init(arena);
    try sitemap(&sitemap_w.writer, site);
    try out.writeFile(io, .{ .sub_path = "sitemap.xml", .data = sitemap_w.written() });

    var walker = try src.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.depth() == 1 and entry.kind == .directory and
            (std.mem.eql(u8, entry.basename, "pages") or std.mem.eql(u8, entry.basename, "i18n")))
        {
            walker.leave(io);
            continue;
        }
        switch (entry.kind) {
            .directory => try out.createDirPath(io, entry.path),
            .file => try src.copyFile(entry.path, out, entry.path, io, .{}),
            else => {},
        }
    }
    return 0;
}

/// Reads the languages, their strings, and the page templates of the website directory `dir`;
/// with `docs`, also the documentation pages rendered from the Markdown files of that directory
fn load(io: Io, arena: Allocator, diag: *Io.Writer, dir: Io.Dir, docs: ?Io.Dir) !Site {
    const languages_path = "i18n/languages.zon";
    const languages_src = try dir.readFileAllocOptions(io, languages_path, arena, .unlimited, .of(u8), 0);
    var zon_diag: std.zon.parse.Diagnostics = undefined;
    const languages = std.zon.parse.fromSlice([]const Language, .{
        .gpa = arena,
        .arena = arena,
        .source = languages_src,
        .diagnostics = &zon_diag,
    }) catch |err| switch (err) {
        error.ParseZon => {
            try diag.print("{f}\n", .{zon_diag.fmt(languages_path)});
            return error.Invalid;
        },
        else => |e| return e,
    };
    if (languages.len == 0 or languages[0].path.len != 0) {
        try diag.print("{s}: the first language is the default and needs an empty path\n", .{languages_path});
        return error.Invalid;
    }
    for (languages[1..]) |lang| if (lang.path.len == 0) {
        try diag.print("{s}: {s} needs a path\n", .{ languages_path, lang.code });
        return error.Invalid;
    };

    const strings = try arena.alloc(Strings, languages.len);
    for (languages, strings) |lang, *s| {
        const path = try std.fmt.allocPrint(arena, "i18n/{s}.zon", .{lang.code});
        const source = try dir.readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0);
        s.* = try parseStrings(arena, diag, path, source);
    }

    var pages: std.ArrayList(Page) = .empty;
    var pages_dir = try dir.openDir(io, "pages", .{ .iterate = true });
    defer pages_dir.close(io);
    var it = pages_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (entry.name.len > 0 and entry.name[0] == '_') continue;
        const stem = std.mem.cutSuffix(u8, entry.name, ".html") orelse continue;
        const default_only = std.mem.endsWith(u8, stem, ".en");
        const name = if (default_only) stem[0 .. stem.len - ".en".len] else stem;
        try pages.append(arena, .{
            .name = try arena.dupe(u8, name),
            .template = try pages_dir.readFileAlloc(io, entry.name, arena, .unlimited),
            .default_only = default_only,
        });
    }
    if (docs) |docs_dir| try loadDocs(io, arena, dir, docs_dir, &pages);
    // `index` first, then by name, so that the sitemap starts with the home page
    std.mem.sort(Page, pages.items, {}, struct {
        fn lessThan(_: void, a: Page, b: Page) bool {
            const a_index = std.mem.eql(u8, a.name, "index");
            const b_index = std.mem.eql(u8, b.name, "index");
            if (a_index != b_index) return a_index;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    // `x.html` and `x.en.html` would both write `x.html`
    for (pages.items[1..], 1..) |page, i| if (std.mem.eql(u8, page.name, pages.items[i - 1].name)) {
        try diag.print("pages: {s}.html appears twice, once as a translated page and once as an English-only page\n", .{page.name});
        return error.Invalid;
    };

    return .{ .languages = languages, .strings = strings, .pages = pages.items };
}

/// Adds an English-only page for `editors.md` and every `features/*.md` of `docs_dir`, rendered
/// from the layout `pages/_docs.html` of the website directory, and the index page `docs`
fn loadDocs(io: Io, arena: Allocator, site_dir: Io.Dir, docs_dir: Io.Dir, pages: *std.ArrayList(Page)) !void {
    const layout = try site_dir.readFileAlloc(io, "pages/_docs.html", arena, .unlimited);
    const Entry = struct { name: []const u8, title: []const u8 };
    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    try entries.append(arena, .{
        .name = "docs/editors",
        .title = try addDoc(io, arena, docs_dir, layout, "editors.md", "docs/editors", pages),
    });
    var features = try docs_dir.openDir(io, "features", .{ .iterate = true });
    defer features.close(io);
    var it = features.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const name = std.mem.cutSuffix(u8, entry.name, ".md") orelse continue;
        const page_name = try std.fmt.allocPrint(arena, "docs/features/{s}", .{name});
        try entries.append(arena, .{
            .name = page_name,
            .title = try addDoc(
                io,
                arena,
                docs_dir,
                layout,
                try std.fmt.allocPrint(arena, "features/{s}.md", .{name}),
                page_name,
                pages,
            ),
        });
    }
    var content: Io.Writer.Allocating = .init(arena);
    try content.writer.writeAll("<ul>\n");
    // `editors.md` stays first; the feature pages follow in title order
    std.mem.sort(Entry, entries.items[1..], {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.title, b.title);
        }
    }.lessThan);
    for (entries.items) |entry| {
        try content.writer.print("<li><a href=\"/{s}\">{s}</a></li>\n", .{ entry.name, entry.title });
    }
    try content.writer.writeAll("</ul>\n");
    var vars: std.StringHashMapUnmanaged([]const u8) = .empty;
    try vars.put(arena, "title", "Documentation");
    try vars.put(arena, "description", "The zig-analyzer documentation: editor setup and every language feature.");
    try vars.put(arena, "content", content.written());
    const vars_ptr = try arena.create(std.StringHashMapUnmanaged([]const u8));
    vars_ptr.* = vars;
    try pages.append(arena, .{ .name = "docs", .template = layout, .default_only = true, .vars = vars_ptr });
}

/// Adds the page of one Markdown document and returns its title
fn addDoc(io: Io, arena: Allocator, docs_dir: Io.Dir, layout: []const u8, path: []const u8, name: []const u8, pages: *std.ArrayList(Page)) ![]const u8 {
    const source = try docs_dir.readFileAlloc(io, path, arena, .unlimited);
    var content: Io.Writer.Allocating = .init(arena);
    try markdown.render(arena, &content.writer, body(source), .{
        .path = try std.fmt.allocPrint(arena, "docs/{s}", .{path}),
        .resolve = resolveDocLink,
    });
    const title = docTitle(source) orelse path;
    var vars: std.StringHashMapUnmanaged([]const u8) = .empty;
    try vars.put(arena, "title", try attributeSafe(arena, title));
    try vars.put(arena, "description", try attributeSafe(arena, try docDescription(arena, source)));
    try vars.put(arena, "content", content.written());
    const vars_ptr = try arena.create(std.StringHashMapUnmanaged([]const u8));
    vars_ptr.* = vars;
    try pages.append(arena, .{ .name = name, .template = layout, .default_only = true, .vars = vars_ptr });
    return title;
}

/// The document without its first level-one heading, which becomes the page heading
fn body(source: []const u8) []const u8 {
    const line = std.mem.indexOfScalar(u8, source, '\n') orelse return source;
    if (!std.mem.startsWith(u8, source, "# ")) return source;
    return std.mem.trimStart(u8, source[line + 1 ..], "\n");
}

/// The text of the first level-one heading
fn docTitle(source: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "# ")) return std.mem.trim(u8, line[2..], " ");
    }
    return null;
}

/// The first paragraph after the title, as plain text, for the meta description
fn docDescription(arena: Allocator, source: []const u8) Allocator.Error![]const u8 {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    var after_title = false;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| {
        if (!after_title) {
            after_title = std.mem.startsWith(u8, line, "# ");
            continue;
        }
        const trimmed = std.mem.trim(u8, line, " ");
        if (trimmed.len == 0) {
            if (text.items.len > 0) break;
            continue;
        }
        if (text.items.len == 0 and !std.ascii.isAlphanumeric(trimmed[0])) break;
        if (text.items.len > 0) try text.append(arena, ' ');
        try plainText(arena, &text, trimmed);
    }
    const max: usize = 155;
    if (text.items.len > max) {
        var end: usize = max;
        while (end > 0 and text.items[end - 1] != ' ') end -= 1;
        return std.mem.trimEnd(u8, text.items[0..if (end == 0) max else end], " ");
    }
    return text.items;
}

/// Appends `markdown` with its formatting removed
fn plainText(arena: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '`' or (text[i] == '*' and i + 1 < text.len and text[i + 1] == '*')) {
            i += 1;
            continue;
        }
        if (text[i] == '[') {
            if (std.mem.findScalarPos(u8, text, i + 1, ']')) |mid| if (mid + 1 < text.len and text[mid + 1] == '(') {
                if (std.mem.findScalarPos(u8, text, mid + 2, ')')) |end| {
                    try plainText(arena, out, text[i + 1 .. mid]);
                    i = end + 1;
                    continue;
                }
            };
        }
        try out.append(arena, text[i]);
        i += 1;
    }
}

/// `text` with the characters that may not appear in an HTML attribute replaced
fn attributeSafe(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const safe = try arena.dupe(u8, text);
    for (safe) |*c| switch (c.*) {
        '"' => c.* = '\'',
        '\\' => c.* = '/',
        '<', '>' => c.* = ' ',
        else => {},
    };
    return safe;
}

/// Maps a link target of a documentation page to the URL of the site, or null to keep it:
/// other pages of the docs become site pages, repository files become GitHub links
fn resolveDocLink(arena: Allocator, path: []const u8, target: []const u8) Allocator.Error!?[]const u8 {
    if (target.len == 0 or target[0] == '#') return null;
    if (std.mem.startsWith(u8, target, "https://") or std.mem.startsWith(u8, target, "http://")) return null;
    const hash = std.mem.findScalar(u8, target, '#');
    const file = if (hash) |h| target[0..h] else target;
    const fragment = if (hash) |h| target[h..] else "";
    if (file.len == 0) return null;
    const resolved = try resolvePath(arena, std.fs.path.dirname(path) orelse ".", file);
    if (std.mem.eql(u8, resolved, "README.md")) {
        if (std.mem.eql(u8, fragment, "#installation")) return "/#install";
        return "/";
    }
    if (std.mem.cutSuffix(u8, resolved, ".md")) |stem| {
        if (std.mem.cutPrefix(u8, stem, "docs/features/")) |name| {
            return try std.fmt.allocPrint(arena, "/docs/features/{s}{s}", .{ name, fragment });
        }
        if (std.mem.eql(u8, stem, "docs/editors")) {
            return try std.fmt.allocPrint(arena, "/docs/editors{s}", .{fragment});
        }
        if (std.mem.cutSuffix(u8, stem, "/README")) |dir| {
            return try std.fmt.allocPrint(arena, "https://github.com/jinzhongjia/zig-analyzer/tree/main/{s}", .{dir});
        }
    }
    return try std.fmt.allocPrint(arena, "https://github.com/jinzhongjia/zig-analyzer/blob/main/{s}{s}", .{ resolved, fragment });
}

/// `file` resolved against `base`, without `std.fs.path.resolve`, which makes the result absolute
fn resolvePath(arena: Allocator, base: []const u8, file: []const u8) Allocator.Error![]const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, base, '/');
    while (it.next()) |part| try parts.append(arena, part);
    it = std.mem.tokenizeScalar(u8, file, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    return std.mem.join(arena, "/", parts.items);
}

/// The strings of a language file: a struct literal whose fields are all strings
pub fn parseStrings(arena: Allocator, diag: *Io.Writer, path: []const u8, source: [:0]const u8) !Strings {
    const tree = try std.zig.Ast.parse(arena, source, .{ .mode = .zon });
    if (tree.errors.len > 0) {
        var buf: [256]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        tree.renderError(tree.errors[0], &w) catch {};
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        try diag.print("{s}:{d}:{d}: {s}\n", .{ path, loc.line + 1, loc.column + 1, w.buffered() });
        return error.Invalid;
    }
    const zoir = try std.zig.ZonGen.generate(arena, tree, .{});
    if (zoir.hasCompileErrors()) {
        const err = zoir.compile_errors[0];
        const loc = if (err.token.unwrap()) |token| tree.tokenLocation(0, token) else tree.tokenLocation(0, tree.firstToken(@fromBackingInt(@intCast(err.node_or_offset))));
        try diag.print("{s}:{d}:{d}: {s}\n", .{ path, loc.line + 1, loc.column + 1, err.msg.get(&zoir) });
        return error.Invalid;
    }
    const root = std.zig.Zoir.Node.Index.root.get(&zoir);
    var strings: Strings = .empty;
    switch (root) {
        .empty_literal => {},
        .struct_literal => |s| for (s.names, 0..) |name, i| {
            const val = s.vals.at(@intCast(i));
            switch (val.get(&zoir)) {
                .string_literal => |text| try strings.put(arena, try arena.dupe(u8, name.get(&zoir)), try arena.dupe(u8, text)),
                else => {
                    const loc = tree.tokenLocation(0, tree.firstToken(val.getAstNode(&zoir)));
                    try diag.print("{s}:{d}:{d}: {s} is not a string\n", .{ path, loc.line + 1, loc.column + 1, name.get(&zoir) });
                    return error.Invalid;
                },
            }
        },
        else => {
            try diag.print("{s}: expected a struct of strings\n", .{path});
            return error.Invalid;
        },
    }
    return strings;
}

/// Checks that every language has exactly the keys of the default language, with the same markup,
/// and that the templates use every key; prints each problem
pub fn checkKeys(arena: Allocator, diag: *Io.Writer, site: Site) (Io.Writer.Error || Allocator.Error)!bool {
    var ok = true;
    const default = site.strings[0];
    for (site.languages[1..], site.strings[1..]) |lang, strings| {
        for (default.keys()) |key| if (!strings.contains(key)) {
            try diag.print("i18n/{s}.zon: missing the key {s} of i18n/{s}.zon\n", .{ lang.code, key, site.languages[0].code });
            ok = false;
        };
        for (strings.keys(), strings.values()) |key, text| {
            const source = default.get(key) orelse {
                try diag.print("i18n/{s}.zon: the key {s} is not in i18n/{s}.zon\n", .{ lang.code, key, site.languages[0].code });
                ok = false;
                continue;
            };
            const expected = try markup(arena, source);
            const actual = try markup(arena, text);
            const same = expected.len == actual.len and for (expected, actual) |e, a| {
                if (!std.mem.eql(u8, e, a)) break false;
            } else true;
            if (!same) {
                try diag.print("i18n/{s}.zon: {s} needs the tags and <code> texts of i18n/{s}.zon:", .{ lang.code, key, site.languages[0].code });
                for (expected) |m| try diag.print(" {s}", .{m});
                try diag.writeByte('\n');
                ok = false;
            }
        }
    }
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (site.pages) |page| {
        var rest = page.template;
        while (std.mem.cut(u8, rest, "{{")) |cut| {
            const name, rest = std.mem.cut(u8, cut[1], "}}") orelse break;
            if (name.len > 0 and name[0] == '=') continue;
            const key = if (std.mem.cut(u8, name, "|")) |parts| parts[0] else name;
            try used.put(arena, key, {});
        }
    }
    for (default.keys()) |key| if (!used.contains(key)) {
        try diag.print("i18n/{s}.zon: no page uses the key {s}\n", .{ site.languages[0].code, key });
        ok = false;
    };
    return ok;
}

/// The HTML tags of `text` and the texts of its `<code>` elements, sorted
fn markup(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var rest = text;
    while (std.mem.findScalar(u8, rest, '<')) |start| {
        const end = std.mem.findScalarPos(u8, rest, start, '>') orelse break;
        const tag = rest[start .. end + 1];
        try list.append(arena, tag);
        rest = rest[end + 1 ..];
        if (std.mem.eql(u8, tag, "<code>")) {
            const code_end = std.mem.find(u8, rest, "</code>") orelse rest.len;
            try list.append(arena, rest[0..code_end]);
        }
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return list.items;
}

/// Path of `page` in `lang` on the site, as linked: `/`, `/configuration`, `/zh-cn/`
fn pagePath(w: *Io.Writer, lang: Language, page: []const u8) Io.Writer.Error!void {
    try w.writeByte('/');
    if (lang.path.len != 0) try w.print("{s}/", .{lang.path});
    if (!std.mem.eql(u8, page, "index")) try w.writeAll(page);
}

/// Writes `page` in the language `l`
pub fn expand(w: *Io.Writer, diag: *Io.Writer, site: Site, page: Page, l: usize) (Io.Writer.Error || error{BadTemplate})!void {
    const lang = site.languages[l];
    const strings = site.strings[l];
    var rest = page.template;
    while (std.mem.cut(u8, rest, "{{")) |cut| {
        try w.writeAll(cut[0]);
        const line = 1 + std.mem.countScalar(u8, page.template[0 .. page.template.len - cut[1].len], '\n');
        const name, rest = std.mem.cut(u8, cut[1], "}}") orelse {
            try diag.print("pages/{s}.html:{d}: {{{{ without }}}}\n", .{ page.name, line });
            return error.BadTemplate;
        };
        if (name.len > 0 and name[0] == '=') {
            const v = name[1..];
            if (page.vars) |vars| if (vars.get(v)) |value| {
                try w.writeAll(value);
                continue;
            };
            // Multi-line variables continue each line at the placeholder's indentation
            const line_start = if (std.mem.findScalarLast(u8, cut[0], '\n')) |i| i + 1 else 0;
            const indent = cut[0][line_start..];
            const blank = std.mem.trimStart(u8, indent, " ").len == 0;
            if (std.mem.eql(u8, v, "lang")) {
                try w.writeAll(lang.code);
            } else if (std.mem.eql(u8, v, "locale")) {
                try w.writeAll(lang.locale);
            } else if (std.mem.eql(u8, v, "root")) {
                try pagePath(w, lang, "index");
            } else if (std.mem.eql(u8, v, "url")) {
                try w.writeAll(site_url);
                try pagePath(w, lang, page.name);
            } else if (std.mem.eql(u8, v, "alternates")) {
                if (!page.default_only) {
                    for (site.languages, 0..) |alt, i| {
                        if (i > 0) try newline(w, indent, blank);
                        try w.print("<link rel=\"alternate\" hreflang=\"{s}\" href=\"{s}", .{ alt.code, site_url });
                        try pagePath(w, alt, page.name);
                        try w.writeAll("\">");
                    }
                    try newline(w, indent, blank);
                    try w.print("<link rel=\"alternate\" hreflang=\"x-default\" href=\"{s}", .{site_url});
                    try pagePath(w, site.languages[0], page.name);
                    try w.writeAll("\">");
                    for (site.languages, 0..) |alt, i| if (i != l) {
                        try newline(w, indent, blank);
                        try w.print("<meta property=\"og:locale:alternate\" content=\"{s}\">", .{alt.locale});
                    };
                }
            } else if (std.mem.eql(u8, v, "languages")) {
                for (site.languages, 0..) |alt, i| {
                    if (i > 0) try newline(w, indent, blank);
                    try w.writeAll("<li><a href=\"");
                    try pagePath(w, alt, if (page.default_only) "index" else page.name);
                    try w.print("\" hreflang=\"{s}\" lang=\"{s}\"{s}>{s}</a></li>", .{
                        alt.code,
                        alt.code,
                        if (i == l and !page.default_only) " aria-current=\"true\"" else "",
                        alt.name,
                    });
                }
            } else {
                try diag.print("pages/{s}.html:{d}: unknown variable {{{{{s}}}}}\n", .{ page.name, line, name });
                return error.BadTemplate;
            }
            continue;
        }
        const key, const attr = if (std.mem.cut(u8, name, "|")) |parts| blk: {
            if (!std.mem.eql(u8, parts[1], "attr")) {
                try diag.print("pages/{s}.html:{d}: unknown filter |{s}\n", .{ page.name, line, parts[1] });
                return error.BadTemplate;
            }
            break :blk .{ parts[0], true };
        } else .{ name, false };
        const text = strings.get(key) orelse {
            try diag.print("pages/{s}.html:{d}: i18n/{s}.zon has no key {s}\n", .{ page.name, line, lang.code, key });
            return error.BadTemplate;
        };
        if (attr) if (std.mem.findAny(u8, text, "\"\\<>\n")) |_| {
            try diag.print("i18n/{s}.zon: {s} is used in an attribute and may not contain \", \\, <, >, or a line break\n", .{ lang.code, key });
            return error.BadTemplate;
        };
        try w.writeAll(text);
    }
    try w.writeAll(rest);
}

/// Starts a line of a multi-line variable, indented as the placeholder when only spaces precede it
fn newline(w: *Io.Writer, indent: []const u8, blank: bool) Io.Writer.Error!void {
    try w.writeByte('\n');
    if (blank) try w.writeAll(indent);
}

/// Writes the sitemap: every page in every language, each with the links to its alternates;
/// a page written only in the default language has no alternates
pub fn sitemap(w: *Io.Writer, site: Site) Io.Writer.Error!void {
    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
        \\
    );
    for (site.pages) |page| {
        for (site.languages, 0..) |lang, l| {
            if (page.default_only and l != 0) continue;
            try w.print("  <url>\n    <loc>{s}", .{site_url});
            try pagePath(w, lang, page.name);
            try w.writeAll("</loc>\n");
            if (!page.default_only) {
                for (site.languages) |alt| {
                    try w.print("    <xhtml:link rel=\"alternate\" hreflang=\"{s}\" href=\"{s}", .{ alt.code, site_url });
                    try pagePath(w, alt, page.name);
                    try w.writeAll("\"/>\n");
                }
                try w.print("    <xhtml:link rel=\"alternate\" hreflang=\"x-default\" href=\"{s}", .{site_url});
                try pagePath(w, site.languages[0], page.name);
                try w.writeAll("\"/>\n");
            }
            try w.writeAll("  </url>\n");
        }
    }
    try w.writeAll("</urlset>\n");
}

const test_languages = [_]Language{
    .{ .code = "en", .path = "", .name = "English", .locale = "en_US" },
    .{ .code = "zh-CN", .path = "zh-cn", .name = "简体中文", .locale = "zh_CN" },
};

fn testStrings(arena: Allocator, source: [:0]const u8) !Strings {
    var failing: Io.Writer = .failing;
    return parseStrings(arena, &failing, "test.zon", source);
}

test expand {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var discard_buf: [64]u8 = undefined;
    var discard: Io.Writer.Discarding = .init(&discard_buf);
    const strings = [_]Strings{
        try testStrings(arena, ".{ .title = \"Hi\", .lead = \"A <code>b</code>\" }"),
        try testStrings(arena,
            \\.{
            \\    .title = "你好",
            \\    .lead =
            \\    \\一个 <code>b</code>
            \\    ,
            \\}
        ),
    };
    const page: Page = .{ .name = "configuration", .template =
        \\<html lang="{{=lang}}" title="{{title|attr}}">
        \\  {{=alternates}}
        \\<a href="{{=root}}#x">{{lead}}</a> {{=url}}
        \\<ul>
        \\  {{=languages}}
        \\</ul>
    };
    const site: Site = .{ .languages = &test_languages, .strings = &strings, .pages = &.{page} };
    try std.testing.expect(try checkKeys(arena, &discard.writer, site));

    var out: Io.Writer.Allocating = .init(arena);
    try expand(&out.writer, &discard.writer, site, page, 1);
    try std.testing.expectEqualStrings(
        \\<html lang="zh-CN" title="你好">
        \\  <link rel="alternate" hreflang="en" href="https://zig-analyzer.dev/configuration">
        \\  <link rel="alternate" hreflang="zh-CN" href="https://zig-analyzer.dev/zh-cn/configuration">
        \\  <link rel="alternate" hreflang="x-default" href="https://zig-analyzer.dev/configuration">
        \\  <meta property="og:locale:alternate" content="en_US">
        \\<a href="/zh-cn/#x">一个 <code>b</code></a> https://zig-analyzer.dev/zh-cn/configuration
        \\<ul>
        \\  <li><a href="/configuration" hreflang="en" lang="en">English</a></li>
        \\  <li><a href="/zh-cn/configuration" hreflang="zh-CN" lang="zh-CN" aria-current="true">简体中文</a></li>
        \\</ul>
    , out.written());

    // A string in an attribute may not break out of it
    const bad = [_]Strings{ try testStrings(arena, ".{ .title = \"a \\\"b\\\"\", .lead = \"\" }"), strings[1] };
    out.clearRetainingCapacity();
    try std.testing.expectError(error.BadTemplate, expand(&out.writer, &discard.writer, .{ .languages = &test_languages, .strings = &bad, .pages = &.{page} }, page, 0));
}

test "expand a page written only in the default language" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var discard_buf: [64]u8 = undefined;
    var discard: Io.Writer.Discarding = .init(&discard_buf);
    const strings = [_]Strings{
        try testStrings(arena, ".{ .title = \"Zig LSP\" }"),
        try testStrings(arena, ".{ .title = \"Zig LSP\" }"),
    };
    const page: Page = .{ .name = "zig-lsp", .default_only = true, .template =
        \\<html lang="{{=lang}}" title="{{title|attr}}">
        \\  {{=alternates}}
        \\<ul>
        \\  {{=languages}}
        \\</ul>
    };
    const site: Site = .{ .languages = &test_languages, .strings = &strings, .pages = &.{page} };
    var out: Io.Writer.Allocating = .init(arena);
    try expand(&out.writer, &discard.writer, site, page, 0);
    // No alternates, and the language menu links to the home page of each language
    try std.testing.expectEqualStrings(
        \\<html lang="en" title="Zig LSP">
        \\  
        \\<ul>
        \\  <li><a href="/" hreflang="en" lang="en">English</a></li>
        \\  <li><a href="/zh-cn/" hreflang="zh-CN" lang="zh-CN">简体中文</a></li>
        \\</ul>
    , out.written());
}

test checkKeys {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var discard_buf: [64]u8 = undefined;
    var discard: Io.Writer.Discarding = .init(&discard_buf);
    const page: Page = .{ .name = "index", .template = "{{a}} {{b|attr}}" };
    // A missing translation
    try std.testing.expect(!try checkKeys(arena, &discard.writer, .{ .languages = &test_languages, .pages = &.{page}, .strings = &.{
        try testStrings(arena, ".{ .a = \"\", .b = \"\" }"),
        try testStrings(arena, ".{ .a = \"\" }"),
    } }));
    // A leftover translation
    try std.testing.expect(!try checkKeys(arena, &discard.writer, .{ .languages = &test_languages, .pages = &.{page}, .strings = &.{
        try testStrings(arena, ".{ .a = \"\", .b = \"\" }"),
        try testStrings(arena, ".{ .a = \"\", .b = \"\", .c = \"\" }"),
    } }));
    // A translation that drops a link
    const link_page: Page = .{ .name = "index", .template = "{{a}}" };
    try std.testing.expect(try checkKeys(arena, &discard.writer, .{ .languages = &test_languages, .pages = &.{link_page}, .strings = &.{
        try testStrings(arena, ".{ .a = \"See <a href='/x'>the <code>x</code> page</a>\" }"),
        try testStrings(arena, ".{ .a = \"<code>x</code> <a href='/x'>页面</a>\" }"),
    } }));
    try std.testing.expect(!try checkKeys(arena, &discard.writer, .{ .languages = &test_languages, .pages = &.{link_page}, .strings = &.{
        try testStrings(arena, ".{ .a = \"See <a href='/x'>the <code>x</code> page</a>\" }"),
        try testStrings(arena, ".{ .a = \"<code>x</code> 页面\" }"),
    } }));
    // A key no page uses
    try std.testing.expect(!try checkKeys(arena, &discard.writer, .{ .languages = &test_languages, .pages = &.{page}, .strings = &.{
        try testStrings(arena, ".{ .a = \"\", .b = \"\", .c = \"\" }"),
        try testStrings(arena, ".{ .a = \"\", .b = \"\", .c = \"\" }"),
    } }));
}

test sitemap {
    const strings = [_]Strings{ .empty, .empty };
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try sitemap(&out.writer, .{ .languages = &test_languages, .strings = &strings, .pages = &.{
        .{ .name = "index", .template = "" },
        .{ .name = "zig-lsp", .template = "", .default_only = true },
    } });
    try std.testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
        \\  <url>
        \\    <loc>https://zig-analyzer.dev/</loc>
        \\    <xhtml:link rel="alternate" hreflang="en" href="https://zig-analyzer.dev/"/>
        \\    <xhtml:link rel="alternate" hreflang="zh-CN" href="https://zig-analyzer.dev/zh-cn/"/>
        \\    <xhtml:link rel="alternate" hreflang="x-default" href="https://zig-analyzer.dev/"/>
        \\  </url>
        \\  <url>
        \\    <loc>https://zig-analyzer.dev/zh-cn/</loc>
        \\    <xhtml:link rel="alternate" hreflang="en" href="https://zig-analyzer.dev/"/>
        \\    <xhtml:link rel="alternate" hreflang="zh-CN" href="https://zig-analyzer.dev/zh-cn/"/>
        \\    <xhtml:link rel="alternate" hreflang="x-default" href="https://zig-analyzer.dev/"/>
        \\  </url>
        \\  <url>
        \\    <loc>https://zig-analyzer.dev/zig-lsp</loc>
        \\  </url>
        \\</urlset>
        \\
    , out.written());
}
