//! Completion: after `a.`, lists the members of the namespace; after `.`, lists members by the
//! expected type, and in initializers the fields not yet assigned (for a union, only while no
//! field is assigned, since a union initializer takes exactly one); after `.@`, the same names
//! quoted (`.@"name"`); after `error.`, lists error names; after `@`, lists builtins (not in `.zon`
//! files); inside `@import("`, lists modules and files; after `break :` /
//! `continue :`, lists labels; otherwise, where the syntax admits a name reference (see
//! `syntaxAt`), lists the names visible at the cursor (local names and the declarations of
//! enclosing containers). When `build.zig.zon` has no result type, its fields
//! and paths are listed by the built-in schema (see `manifest.zig`).
//! Keywords, primitive types and primitive values are offered where the syntax admits them (see
//! `addKeywords` and `addPrimitives`); after `.` on a pointer, an optional, or an error union,
//! postfix completions follow the members (see `addPostfix`).
//! No completion in comments and strings (other than `@import("` and the paths of `build.zig.zon`).
//! With `call_snippets`, functions and builtins complete as calls (see `addCallSnippets`); with
//! `snippets`, common snippets are offered where a statement or a declaration starts (see
//! `addKeywordSnippets`), along with `.try` and `.catch` postfix snippets (see `addPostfix`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const resolve = @import("../names/resolve.zig");
const Resolver = resolve.Resolver;
const Namespace = resolve.Namespace;
const ItemTree = @import("../syntax/ItemTree.zig");
const Body = @import("../hir/Body.zig");
const FileId = @import("../base/Vfs.zig").FileId;
const context = @import("context.zig");
const infer = @import("../sema/infer.zig");
const symbol_kind = @import("../ide_db/symbol_kind.zig");
const queries = @import("../sema/queries.zig");
const render = @import("../sema/render.zig");
const eval = @import("../sema/eval.zig");
const InternPool = @import("../sema/InternPool.zig");
const TypedValue = InternPool.TypedValue;
const Index = InternPool.Index;
const database = @import("../database.zig");
const ModuleGraph = @import("../names/ModuleGraph.zig");
const builtins = @import("builtins.zig");
const manifest = @import("manifest.zig");
const project_config = @import("project_config.zig");
const imports = @import("../ide_db/imports.zig");
const tree_mod = @import("../syntax/tree.zig");
const SyntaxNode = tree_mod.SyntaxNode;
const SyntaxToken = tree_mod.SyntaxToken;
const ast = @import("../syntax/ast.zig");
const isTrivia = @import("../syntax/kind.zig").isTrivia;
const SyntaxKind = @import("../syntax/kind.zig").SyntaxKind;
const fuzzy = @import("../ide_db/fuzzy.zig");
const value = @import("../sema/value.zig");
const engine = @import("../db/engine.zig");
const mem = @import("../util/mem.zig");
const Parse = @import("../syntax/Parse.zig");

pub const Options = struct {
    auto_import: bool = true,
    /// Even when auto-import is not offered, determine whether the cursor is at a name that can be
    /// auto-imported (`Result.import_position`)
    detect_import_position: bool = false,
    /// Maximum number of candidates besides the names in scope (member paths of local values and
    /// auto-import candidates) offered in total (the highest-scoring ones are kept);
    /// `maxInt(usize)` for no limit
    max_auto_imports: usize = 128,
    /// A new import added by auto-import is placed where it belongs in an organized import block
    /// (configuration `imports.*`)
    imports: @import("../ide_db/organize_imports.zig").Options = .{},
    /// Offer statement, declaration, and postfix (`.try`, `.catch`) snippets (when the client
    /// supports snippets and they are enabled)
    snippets: bool = false,
    /// Functions and builtins complete as calls (when the client supports snippets and they are
    /// enabled); otherwise as their name alone
    call_snippets: bool = false,
    /// Call snippets insert a placeholder for each argument; otherwise only the parentheses
    argument_placeholders: bool = true,
    /// Complete only paths (`@import` strings and the paths of `build.zig.zon`), with no items
    /// elsewhere: completion triggered by `/` or `"`, which outside such a string are a division,
    /// a comment, or the quotes of another string
    paths_only: bool = false,
    /// Complete only labels after `break :` or `continue :`, with no items elsewhere: completion
    /// triggered by `:`, which outside that position is part of a type or another construct
    labels_only: bool = false,
};

pub const Result = struct {
    items: []const Item,
    is_incomplete: bool = false,
    /// The cursor is at a name that can be auto-imported (when auto-import is offered, or when the
    /// check is requested)
    import_position: bool = false,
};

pub const Item = struct {
    label: []const u8,
    kind: Kind,
    /// Doc comment
    doc: ?[]const u8 = null,
    /// Additional detail shown with the item
    detail: ?[]const u8 = null,
    /// Type annotation shown with the label, including a field's default value
    type_annotation: ?[]const u8 = null,
    /// Range to replace (byte offsets in the file; the inserted text is `label`, or `snippet` when
    /// there is one); when null, the client determines it by word. It ends at the end of the word
    /// (for paths, of the string content) after the cursor; inserting instead of replacing ends at
    /// the cursor. Needed for characters that are not part of a word, such as `@` and the `/` in
    /// paths.
    replace: ?Range = null,
    filter: ?[]const u8 = null,
    qualifier: ?[]const u8 = null,
    /// The rank in name completion (see `rank` and `rankExpected`)
    sort: ?[]const u8 = null,
    /// Source weight of a name in scope (see `rank`); 0 when it is not a name in scope
    weight: f32 = 0,
    score: f32 = 0,
    import_edit: ?imports.Edit = null,
    /// Another edit before the replaced range: the `try ` a postfix `.try` inserts before the
    /// left-hand side
    prefix_edit: ?imports.Edit = null,
    /// The definition referred to, from which the signature and documentation are given when the
    /// item is selected (see `describe`): for auto-import candidates and functions (for an alias of
    /// a function, the function it refers to)
    target: ?imports.Target = null,
    /// The value the candidate refers to in name completion, whose type is computed when ranking
    /// by the expected type (see `Expected`)
    origin: Origin = .none,
    /// LSP snippet inserted instead of `label`; `replace` is not null when there is one
    snippet: ?[]const u8 = null,
    /// A function called through a value (a member path of a local value): a call skips the
    /// receiver
    bound: bool = false,

    pub const Origin = union(enum) {
        none,
        /// The type is known: local names and member paths of local values
        value: TypedValue,
        /// A declaration or a file (declarations in scope, auto-import candidates): the type is
        /// computed only when needed
        target: imports.Target,
    };

    pub const Kind = enum { param, type_param, constant, variable, function, method, namespace, @"struct", @"enum", type, field, enum_member, error_name, builtin, module, file, folder, label, keyword, snippet, primitive_type, primitive_value, postfix };
    pub const Range = struct { start: u32, end: u32 };
};

pub fn complete(r: *Resolver, file: FileId, offset: u32, options: Options) resolve.Error!Result {
    var owner: imports.Owner = .unknown;
    const visible = try completeVisible(r, file, offset, &owner, options.paths_only);
    if (options.paths_only and visible.context != .path) return .{ .items = &.{} };
    if (options.labels_only and visible.context != .label) return .{ .items = &.{} };
    const base = visible.items;
    // Auto-import and snippets only in Zig source files: inserting an import declaration or code
    // into a `.zon` or similar file would break it
    if (!imports.isZigSource(r.ctx.db.env.vfs.path(file))) return .{ .items = base };
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    if (offset > text.len) return .{ .items = base };
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const name = if (offset == 0 or visible.context != .scope) null else try importPrefix(r.arena, root, text, offset);
    // With nothing typed, the expected type is found from the syntax at the cursor (see
    // `expectedAtEmpty`)
    const expected = if (name == null and visible.context == .scope) try expectedAtEmpty(r, file, offset, visible.at) else null;
    // Before a name is typed in an expression, the member paths of local values and the
    // auto-import candidates are not listed yet: typing a prefix adds them, so the client must ask
    // again
    const incomplete = name == null and visible.context == .scope and
        (options.auto_import or visible.roots.len != 0) and namePosition(root, text, offset);
    // Keywords and snippets start a statement, a member, or an expression in scope
    const pos: ?Position = visible.pos orelse switch (visible.context) {
        .none => try positionOf(r.arena, root, text, offset),
        else => null,
    };
    var items: std.ArrayList(Item) = .empty;
    try items.appendSlice(r.arena, base);
    if (!visible.quoted) if (pos) |p| {
        try addKeywords(r.arena, text, visible, p, &items);
        try addPrimitives(r, visible, p, &items);
    };
    try addPostfix(r, text, root, visible, options.snippets, &items);
    // Before a number, every item replaces it: a client that finds the word to replace by its own
    // rules would take only the `1` of `1.5`
    if (!visible.quoted) if (pos) |p| {
        if (p.cursor == p.start and p.start < p.end and std.ascii.isDigit(text[p.start])) {
            const number: Item.Range = .{ .start = p.start, .end = p.end };
            for (items.items) |*it| {
                if (it.replace == null) it.replace = number;
            }
        }
    };
    if (name == null and !options.snippets and !options.call_snippets) {
        try rankExpected(items.items, expected);
        return .{ .items = items.items, .is_incomplete = incomplete };
    }
    var result: Result = .{ .items = &.{}, .is_incomplete = incomplete, .import_position = name != null and (options.auto_import or options.detect_import_position) };
    if (name) |n| {
        const limit = options.max_auto_imports;
        const paths = try localMembers(r, file, visible.roots, n, limit);
        var extra: std.ArrayList(Item) = .empty;
        try extra.appendSlice(r.arena, paths.items);
        result.is_incomplete = paths.incomplete;
        if (options.auto_import) {
            const found = try imports.complete(r, file, offset, owner, n.prefix, limit, options.imports);
            result.is_incomplete = result.is_incomplete or found.is_incomplete;
            // The first visible item with each label
            var visible_labels: std.StringHashMapUnmanaged(u32) = .empty;
            if (found.items.len != 0) for (items.items[0..base.len], 0..) |it, i| {
                const gop = try visible_labels.getOrPut(r.arena, it.label);
                if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
            };
            for (found.items) |candidate| {
                // The core (`imports.complete`) has already rendered the path segment by segment;
                // the whole qualified expression must not be escaped as an identifier again.
                const filter = try completionFilter(r.arena, n.escaped_prefix, n.prefix, n.closed, candidate.filter);
                if (visible_labels.get(candidate.label)) |i| {
                    // Only visible bindings are merged; auto-import items with the same name from
                    // different sources must remain separate choices.
                    if (candidate.import_edit == null) {
                        const visible_item = &items.items[i];
                        visible_item.replace = n.range;
                        visible_item.filter = filter;
                        visible_item.qualifier = candidate.qualifier;
                        visible_item.target = candidate.target;
                    }
                    continue;
                }
                try extra.append(r.arena, .{
                    .label = candidate.label,
                    .kind = switch (candidate.kind) {
                        .function => .function,
                        .constant => .constant,
                        .variable => .variable,
                        .namespace => .namespace,
                        .@"struct" => .@"struct",
                        .@"enum" => .@"enum",
                        .type => .type,
                        .module => .module,
                        .file => .file,
                    },
                    .doc = candidate.doc,
                    .replace = n.range,
                    .filter = filter,
                    .qualifier = candidate.qualifier,
                    .score = candidate.score,
                    .import_edit = candidate.import_edit,
                    .target = candidate.target,
                    .origin = .{ .target = candidate.target },
                });
            }
        }
        if (extra.items.len > limit) {
            std.mem.sort(Item, extra.items, {}, higherScore);
            extra.shrinkRetainingCapacity(limit);
            result.is_incomplete = true;
        }
        try items.appendSlice(r.arena, extra.items);
    }
    if (options.call_snippets) try addCallSnippets(r, file, text, root, offset, visible, pos, items.items, options.argument_placeholders);
    if (options.snippets and !visible.quoted) {
        if (pos) |p| try addKeywordSnippets(r, file, text, offset, visible, p, &items);
    }
    if (name) |n| try rank(r.arena, items.items, n.prefix, try expectedAt(r, file, offset, visible.at)) else try rankExpected(items.items, expected);
    result.items = items.items;
    return result;
}

/// Order of name completion (`Item.sort`): the score of a name in scope is its match score (see
/// `fuzzy`) multiplied by its source weight (`Item.weight`), and member paths of local values and
/// auto-import candidates take their own scores (see `localMembers` and `imports.Candidate.score`);
/// candidates whose type fits the expected type at the cursor are further multiplied by
/// `expected_boost` (see `Expected`). From high to low, keeping the collection order among equal
/// scores; among names in scope whose scores are equal, those whose spelling starts with the input
/// in the same case come first. Names in scope that do not match the input score 0, sort last, and
/// are filtered by the client. The expected type only changes the order of the returned
/// candidates, not which ones are kept (the limit applies to the unboosted scores)
fn rank(arena: Allocator, items: []Item, prefix: []const u8, expected: ?Expected) resolve.Error!void {
    var matcher: fuzzy.Matcher = try .init(arena, prefix);
    for (items) |*it| {
        if (it.weight != 0) it.score = ((try matcher.score(it.label)) orelse 0) * it.weight;
        if (expected) |x| if (it.score > 0 and try x.matches(it.origin, it.snippet != null)) {
            it.score *= expected_boost;
        };
    }
    std.mem.sort(Item, items, Rank{ .prefix = prefix }, higherRank);
    for (items, 0..) |*it, i| it.sort = try std.fmt.allocPrint(arena, "{d:0>5}", .{i});
}

const Rank = struct {
    /// The input; a name that starts with it in the same case is preferred among equal scores
    prefix: []const u8,
};

fn higherRank(ctx: Rank, a: Item, b: Item) bool {
    if (a.score != b.score) return a.score > b.score;
    // Only names in scope take the case tie-break: member paths and auto-import candidates keep
    // their own order among equal scores
    if (a.weight == 0 or b.weight == 0) return false;
    return std.mem.startsWith(u8, a.label, ctx.prefix) and !std.mem.startsWith(u8, b.label, ctx.prefix);
}

fn higherScore(_: void, a: Item, b: Item) bool {
    return a.score > b.score;
}

/// Order of name completion when nothing is typed (`Item.sort`): candidates whose type fits the
/// expected type at the cursor sort first, all others after; a client keeps its own order within a
/// tier. Nothing is filtered, and no sort is set when there is no expected type
fn rankExpected(items: []Item, expected: ?Expected) resolve.Error!void {
    const x = expected orelse return;
    for (items) |*it| it.sort = if (try x.matches(it.origin, it.snippet != null)) "0" else "1";
}

pub const Description = struct {
    /// Signature (as in hover); for modules and files, the import expression
    detail: []const u8,
    /// Markdown: doc comment and location of the definition
    doc: []const u8,
};

/// Description shown when a completion item is selected (`completionItem/resolve`): the
/// definition referred to when completing in `from`
pub fn describe(r: *Resolver, from: FileId, target: imports.Target) resolve.Error!Description {
    var out: std.Io.Writer.Allocating = .init(r.arena);
    const w = &out.writer;
    switch (target) {
        .decl => |d| {
            const def: resolve.Def = .{ .item = .{ .file = d.file, .item = d.item } };
            const tv = try r.ctx.get(queries.DeclType, .{ .owner = try r.ownerKey(d.file, d.item) });
            const detail = try context.signature(r, def, tv, .single_line);
            if (try context.docOf(r, def, tv)) |text| w.print("{s}\n\n", .{text}) catch return error.OutOfMemory;
            var offset: usize = 0;
            if (try r.itemNode(d.file, d.item)) |node| {
                offset = if (ast.memberName(node, try r.inEnum(d.file, d.item))) |tok| tok.offset else node.offset;
            }
            const line = try r.lineOf(d.file, offset);
            w.print("Defined in `{s}:{d}`", .{ try imports.displayPath(r, from, d.file), line }) catch return error.OutOfMemory;
            return .{ .detail = detail, .doc = out.written() };
        },
        .file => |f| {
            const path = try imports.displayPath(r, from, f);
            const spec = try imports.importPath(r, from, f) orelse path;
            if (try context.fileDoc(r, f)) |text| w.print("{s}\n\n", .{text}) catch return error.OutOfMemory;
            w.print("File `{s}`", .{path}) catch return error.OutOfMemory;
            return .{ .detail = try std.fmt.allocPrint(r.arena, "@import(\"{f}\")", .{std.zig.fmtString(spec)}), .doc = out.written() };
        },
    }
}

/// The completion items at the cursor and the context of the cursor
const Visible = struct {
    items: []const Item = &.{},
    context: Context = .none,
    /// `.member`: the left-hand side is a value (not a type or namespace), which is the first
    /// argument when a function in it is called
    bound: bool = false,
    /// `.scope`: the member and the scope at the cursor
    item: u32 = 0,
    scope: Body.ScopeId = .root,
    /// Inference result of the member at the cursor (when computed)
    at: ?context.At = null,
    /// `.scope`: the local values that are roots of member paths, from the innermost outward
    roots: []const Root = &.{},
    /// Syntactic position and classification of the word at the cursor (set for `.scope` and
    /// `.keyword_only`, reused by keyword and snippet completion without reparsing the member)
    pos: ?Position = null,
    syntax: SyntaxAt = .{},
    /// Inside a quoted identifier (`@"..."`): suppresses keywords, primitives, and keyword
    /// snippets while preserving `pos` for call-snippet position checks
    quoted: bool = false,
    /// `.member` on a value: the access the postfix completions apply to (see `addPostfix`)
    postfix: ?Postfix = null,

    const Context = enum {
        /// Not in any member
        none,
        /// In a comment or string, inside a number or operator, in a declaration / capture / label
        /// name, or past the end of the text
        ignored,
        /// Inside a member at a position that admits keywords or snippets, but not names in scope
        /// (such as a parameter start in a function declaration, or a container member position)
        keyword_only,
        builtin,
        /// In the string of an `@import` or a string of `build.zig.zon` (paths)
        path,
        label,
        /// After `lhs.`
        member,
        error_name,
        /// After `.` (enum literals, decl literals)
        enum_literal,
        /// Field name in an initializer
        init_field,
        /// Names in scope
        scope,
    };
};

/// `cursor_owner` records the member found at the cursor, which auto-import reuses; with
/// `paths_only`, nothing but paths is completed
fn completeVisible(r: *Resolver, file: FileId, offset: u32, cursor_owner: *imports.Owner, paths_only: bool) resolve.Error!Visible {
    var out: Collector = .{ .arena = r.arena };
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    if (offset > text.len) return .{ .context = .ignored };
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();

    const literal = try commentOrString(r, file, offset);
    if (literal == .comment) return .{ .context = .ignored };
    if (literal == .quoted) return quotedName(r, file, offset, cursor_owner);
    if (literal == .none and !paths_only) if (try project_config.valueCompletions(r, file, text, offset, root)) |values| {
        out.member_mode = true;
        for (values.values) |v| try out.add(.{ .label = v.name, .kind = if (values.tags) .enum_member else .constant, .doc = v.doc });
        return .{ .items = out.items.items, .context = if (values.tags) .enum_literal else .ignored };
    };
    // The following contexts are mostly error nodes in the syntax tree (such as a lone `@` or an
    // unterminated string), so they are recognized directly from the source text
    if (literal == .none and !paths_only) if (builtinStart(text, offset)) |start| {
        // Only a name follows a `.`, so `.@` starts a quoted name (`.@"name"`): the names that
        // complete after the `.`, quoted
        if (afterDot(text, start)) return quotedAfterDot(r, file, start, offset, cursor_owner);
        // `.zon` files have no builtin calls
        if (std.mem.endsWith(u8, r.ctx.db.env.vfs.path(file), ".zon")) return .{ .context = .ignored };
        const range: Item.Range = .{ .start = start, .end = identEnd(text, offset) };
        const dialect = try r.ctx.get(database.syntax.SyntaxDialect, {});
        for (builtins.entries) |*entry| try out.add(.{ .label = entry.name, .kind = .builtin, .replace = range, .detail = entry.signature, .doc = builtins.documentation(entry, dialect) });
        return .{ .items = out.items.items, .context = .builtin };
    };
    if (try importString(r.arena, root, offset)) |start| {
        try importPaths(r, &out, file, text[start..offset], .{ .start = start, .end = stringContentEnd(text, offset) });
        return .{ .items = out.items.items, .context = .path };
    }
    if (literal == .string) {
        try manifestPaths(r, &out, file, text, offset);
        return .{ .items = out.items.items, .context = .path };
    }
    if (paths_only) return .{ .context = .ignored };

    cursor_owner.* = .{ .known = try r.ownerAt(file, offset, true) orelse try trailingOwner(r, file, offset) };
    const item = cursor_owner.known orelse return .{};
    const node = try r.itemNode(file, item) orelse return .{};
    const b = try r.body(file, item);
    const rel = offset - node.offset;

    // `continue` targets only loops and labeled switches, `break` any labeled expression
    if (labelKeyword(text, offset)) |keyword| {
        var s: ?Body.ScopeId = b.scopeAt(rel);
        while (s) |id| : (s = b.scope(id).parent) if (b.scope(id).label) |l| {
            if (keyword == .@"continue" and b.expr(l.expr) == .block) continue;
            try out.add(.{ .label = l.name, .kind = .label });
        };
        return .{ .items = out.items.items, .context = .label };
    }

    // `lhs.` / `lhs.na`: the character before the cursor is inside a field access, and not
    // inside the left-hand expression
    if (rel > 0) if (b.exprAt(rel - 1)) |e| switch (b.expr(e)) {
        .field_access => |fa| if (rel - 1 >= b.range(fa.lhs).end) {
            out.member_mode = true;
            if (try r.evalNamespace(file, item, b, fa.lhs)) |ns| {
                try members(r, &out, ns, ns.file == file);
                return .{ .items = out.items.items, .context = .member };
            }
            // Via the type: fields and methods of the instance (inside the body of a generic
            // function, use the instance from a call site)
            const a = try context.atSeeded(r, file, offset, true) orelse return .{ .context = .member };
            const tv = a.exprType(fa.lhs);
            // Methods receiving `*T` need a value that can be modified (see `receives`)
            const mutable = !tv.isType() and !try infer.placeIsConst(r, a.file, a.item, a.body, a, fa.lhs);
            try typedMembers(r, &out, tv, mutable, file);
            const postfix = if (tv.isType()) null else postfixAt(text, node.offset, b, e, fa.lhs, offset);
            return .{ .items = out.items.items, .context = .member, .bound = !tv.isType(), .at = a, .postfix = postfix };
        },
        else => {},
    };

    if (rel > 0) if (b.exprAt(rel - 1)) |e| if (b.expr(e) == .error_value) {
        out.member_mode = true;
        try errorNames(r, &out, file, offset, item, e);
        return .{ .items = out.items.items, .context = .error_name };
    };

    // `.` / `.na` (enum literals, decl literals): list members by the expected type; in an
    // initializer of a struct or union (`.{ .x = 1, .| }`), list the fields not yet assigned. An
    // element of an array, slice or tuple initializer is a value whose expected type is the element
    // type
    if (rel > 0) if (b.exprAt(rel - 1)) |e| if (b.expr(e) == .enum_literal) {
        out.member_mode = true;
        const a = try context.atSeeded(r, file, offset, true) orelse return .{ .context = .enum_literal };
        if (initOf(b, e)) |init| {
            const x = b.expr(init).init;
            const ty = if (x.ty == null) a.literalExpected(init) orelse {
                for (try manifest.fieldCompletions(r, file, b, init)) |f| try out.add(.{ .label = f.name, .kind = .field, .doc = f.doc });
                for (try project_config.fieldCompletions(r, file, b, init)) |f| try out.add(.{ .label = f.name, .kind = .field, .doc = f.doc });
                return .{ .items = out.items.items, .context = .init_field };
            } else a.exprType(init).ty;
            if (fieldsType(r.ctx.db.env.ip, ty)) |t| {
                try initFields(r, &out, t, x.fields, hasFieldName(x.fields));
                return .{ .items = out.items.items, .context = .init_field };
            }
        }
        const want = a.literalExpected(e) orelse return .{ .context = .enum_literal, .at = a };
        const operand = literalOperand(b, e);
        const mode: DeclLiterals = if (r.isZon(file)) .zon else if (a.literalTagsOnly(e)) .none else if (isTryOperand(b, operand)) .@"try" else .value;
        const covered = try switchCoveredTags(r, a, e);
        try expectedMembers(r, &out, if (mode == .value) try literalResultType(r, a, operand, want) else want, mode, file, covered);
        return .{ .items = out.items.items, .context = .enum_literal, .at = a };
    };

    // The name of a field already written in an initializer (`.{ .al| = 1 }`): the fields that the
    // other names do not assign
    if (rel > 0) if (b.exprAt(rel - 1)) |e| if (b.expr(e) == .init) {
        const x = b.expr(e).init;
        for (x.fields, 0..) |f, i| {
            if (f.name == null or rel - 1 < f.name_range.start or rel - 1 >= f.name_range.end) continue;
            out.member_mode = true;
            const a = try context.atSeeded(r, file, offset, true) orelse return .{ .context = .init_field };
            const ty = if (x.ty == null) a.literalExpected(e) orelse return .{ .context = .init_field } else a.exprType(e).ty;
            const t = fieldsType(r.ctx.db.env.ip, ty) orelse return .{ .context = .init_field };
            try initFields(r, &out, t, try std.mem.concat(r.arena, Body.FieldInit, &.{ x.fields[0..i], x.fields[i + 1 ..] }), hasFieldName(x.fields));
            return .{ .items = out.items.items, .context = .init_field };
        }
    };

    // Names in scope are offered only where the syntax admits a name reference (expression, type,
    // decltest name, or inline-assembly output variable), not in declaration, capture, label, or
    // error-set names, numbers, operators, or non-tuple container member positions
    const pos = try positionOf(r.arena, root, text, offset);
    const syntax = try syntaxAt(r, file, text, root, item, node, pos);
    if (!syntax.scope) {
        return .{
            .context = if (syntax.keywords != .none) .keyword_only else .ignored,
            .item = item,
            .pos = pos,
            .syntax = syntax,
        };
    }

    // Names in scope: when the cursor immediately follows a name, use the scope of that name; at a
    // parameter or return type not written yet, the scope of the parameters before it
    var scope = if (rel > 0) if (b.exprAt(rel - 1)) |e| switch (b.expr(e)) {
        .name_ref => b.expr_scopes[@backingInt(e)],
        else => b.scopeAt(rel),
    } else b.scopeAt(rel) else b.scopeAt(rel);
    if (scope == .root) if (protoScope(b, node, offset)) |s| {
        scope = s;
    };
    // The kinds of local names come from the inference result of the member at the cursor
    // (inside a generic function body, from a call-site instance)
    const at = try context.atSeeded(r, file, offset, true);
    const types: BindingTypes = if (at) |a| .{ .at = a } else .none;
    // Local values that are not shadowed are the roots of member paths
    var roots: std.ArrayList(Root) = .empty;
    try locals(r, &out, b, scope, null, types, .all, &roots);

    const tree = try r.itemTree(file);
    // Inside `@TypeOf`, only the types of the values are used: every binding is accessible
    const in_typeof = inTypeOf(b, rel);
    var container = tree.items[item].container;
    var level: f32 = 0;
    while (true) : (level += 1) {
        // Members of inner containers rank above those of outer ones
        const weight = @max(min_container_weight, container_weight - container_step * level);
        try decls(r, &out, file, tree, container, true, weight);
        const parent = tree.containers[container].parent_item orelse break;
        // A container defined in a body: the local names of the enclosing member that are
        // visible at the position of the container
        const owner = try r.itemNode(file, parent) orelse break;
        const c_node = try r.containerNode(.{ .file = file, .container = container }) orelse break;
        const pb = try r.body(file, parent);
        const parent_res = try r.ctx.get(database.sema.Infer, .{ .owner = try r.ownerKey(file, parent), .mode = .full });
        const access: Access = if (in_typeof or tree.items[parent].kind != .@"fn") .all else if (returnsType(pb, parent_res)) .no_vars else .comptime_known;
        try locals(r, &out, pb, pb.scopeAt(c_node.offset - owner.offset), weight, .{ .res = parent_res }, access, &roots);
        container = tree.items[parent].container;
    }
    return .{ .items = out.items.items, .context = .scope, .item = item, .scope = scope, .at = at, .roots = roots.items, .pos = pos, .syntax = syntax };
}

/// Completion at `.@` (the `@` at `at`): the names that complete right after the `.` (members,
/// enum and decl literals, initializer fields, error names), written as quoted identifiers that
/// replace from the `@`. Nothing when name characters precede the cursor (`.@na` is no name)
fn quotedAfterDot(r: *Resolver, file: FileId, at: u32, offset: u32, cursor_owner: *imports.Owner) resolve.Error!Visible {
    if (offset != at + 1) return .{ .context = .ignored };
    var visible = try completeVisible(r, file, at, cursor_owner, false);
    switch (visible.context) {
        .member, .enum_literal, .init_field, .error_name => {},
        else => return .{ .context = .ignored },
    }
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    const range: Item.Range = .{ .start = at, .end = identEnd(text, offset) };
    const items = try r.arena.dupe(Item, visible.items);
    for (items) |*it| {
        if (!std.mem.startsWith(u8, it.label, "@\"")) it.label = try std.fmt.allocPrint(r.arena, "@\"{s}\"", .{it.label});
        it.replace = range;
    }
    visible.items = items;
    return visible;
}

/// The scope of the parameters before `offset` in the prototype of the function `node` (whose
/// Body is `b`), as the compiler evaluates each parameter type and the return type: the
/// parameters ended by a `,` before it, and all of them after the `)`. Null outside the parameter
/// list and the return type, or when no parameter precedes. Needed where the type is not written
/// yet, which has no expression to carry its scope
fn protoScope(b: *const Body, node: SyntaxNode, offset: u32) ?Body.ScopeId {
    const decl = ast.cast(ast.FnDecl, node) orelse return null;
    if (decl.body()) |body| if (offset > body.syntax.offset) return null;
    const proto = decl.proto() orelse return null;
    const list = proto.syntax.childNode(.param_list) orelse return null;
    if (offset <= list.offset) return null;
    var last: ?SyntaxNode = null;
    var pending: ?SyntaxNode = null;
    var it = list.children();
    while (it.next()) |child| {
        if (child.range().end > offset) break;
        switch (child) {
            .node => |n| if (n.kind() == .param) {
                pending = n;
            },
            .token => |t| switch (t.kind) {
                .comma, .r_paren => if (pending) |p| {
                    last = p;
                    pending = null;
                },
                else => {},
            },
        }
    }
    const param = ast.cast(ast.Param, last orelse return null).?;
    // An unnamed parameter is bound at the start of the parameter (see `lower`)
    const start = (param.name() orelse SyntaxToken{ .kind = .identifier, .text = "", .offset = param.syntax.offset }).offset - node.offset;
    const bid = for (b.params) |p| {
        if (b.binding(p).range.start == start) break p;
    } else return null;
    for (b.scopes, 0..) |s, i| {
        if (s.bindings.len == 1 and s.bindings[0] == bid) return @fromBackingInt(@as(u32, @intCast(i)));
    }
    return null;
}

/// A function with no body yet, at whose return type the cursor is (`fn f(comptime T: type) |`),
/// or a `const`/`var` declaration with no initializer yet (`const S = |`): the cursor is past the
/// end of its node
fn trailingOwner(r: *Resolver, file: FileId, offset: u32) resolve.Error!?u32 {
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const prev = tokenBefore(root, offset) orelse return null;
    if (prev.kind == .equal) {
        const item = try r.ownerAt(file, prev.offset, false) orelse return null;
        const kind = (try r.itemTree(file)).items[item].kind;
        if (kind != .@"const" and kind != .@"var") return null;
        const node = try r.itemNode(file, item) orelse return null;
        if (node.kind() != .var_decl or node.childToken(.semicolon) != null) return null;
        const eq = node.childToken(.equal) orelse return null;
        return if (eq.offset == prev.offset and (ast.VarDecl{ .syntax = node }).initExpr() == null) item else null;
    }
    if (prev.kind != .r_paren and prev.kind != .bang) return null;
    const item = try r.ownerAt(file, prev.offset, false) orelse return null;
    if ((try r.itemTree(file)).items[item].kind != .@"fn") return null;
    const decl = ast.cast(ast.FnDecl, try r.itemNode(file, item) orelse return null) orelse return null;
    if (decl.body() != null) return null;
    const proto = decl.proto() orelse return null;
    // `prev` ends the parameter list or is the `!` of the return type
    const end = if (prev.kind == .r_paren)
        (proto.syntax.childNode(.param_list) orelse return null).childToken(.r_paren)
    else
        proto.syntax.childToken(.bang);
    return if (end != null and end.?.offset == prev.offset) item else null;
}

/// Typing at the cursor can make a name in an expression that `importPrefix` accepts: no
/// identifier precedes the cursor, or the one that does is a reference `importPrefix` does not take
/// (a primitive name or `_`, which more characters turn into a name)
fn namePosition(root: SyntaxNode, text: []const u8, offset: u32) bool {
    if (offset == 0 or !isIdentChar(text[offset - 1])) return true;
    const token = root.tokenAtOffset(offset - 1) orelse return false;
    return token.kind == .identifier and tokenParent(root, offset - 1) == .name_ref;
}

const ImportPrefix = struct {
    prefix: []const u8,
    range: Item.Range,
    escaped_prefix: ?[]const u8 = null,
    closed: bool = false,
};

/// The text typed so far in an escaped identifier (`@"..."`, also unterminated): its raw
/// spelling, the decoded prefix, and whether the cursor is at the end of the token (after the
/// closing quote)
const EscapedPrefix = struct {
    raw: []const u8,
    prefix: []const u8,
    closed: bool,
};

/// Decodes the text typed so far in an escaped identifier; null when an escape sequence is cut
/// off, since the name would be a guess
fn escapedPrefix(arena: Allocator, text: []const u8, token: SyntaxToken, offset: u32) Allocator.Error!?EscapedPrefix {
    const spelling = if (token.kind == .invalid) std.mem.trimEnd(u8, token.text, "\r\n") else token.text;
    const token_end = token.offset + @as(u32, @intCast(spelling.len));
    if (offset <= token.offset or offset > token_end) return null;
    const raw = text[token.offset..offset];
    const closed = token.kind == .identifier and offset == token_end;
    if (raw.len <= 2) return .{ .raw = raw, .prefix = "", .closed = closed };
    const literal: []const u8 = if (closed) raw[1..] else blk: {
        const quoted = try arena.allocSentinel(u8, raw.len, 0);
        @memcpy(quoted[0 .. raw.len - 1], raw[1..]);
        quoted[raw.len - 1] = '"';
        // The added closing quote must not be swallowed by an unfinished escape; only pass a
        // single, lexically closed literal to the string decoder.
        var tokenizer = std.zig.Tokenizer.init(quoted);
        const checked = tokenizer.next();
        if (checked.tag != .string_literal or checked.loc.end != quoted.len) return null;
        break :blk quoted;
    };
    const prefix = std.zig.string_literal.parseAlloc(arena, literal) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return null,
    };
    return .{ .raw = raw, .prefix = prefix, .closed = closed };
}

/// Accepts only names in expressions; declaration names, member names, labels, and capture names
/// are not direct tokens of a name_ref.
fn importPrefix(arena: Allocator, root: SyntaxNode, text: []const u8, offset: u32) Allocator.Error!?ImportPrefix {
    const token = root.tokenAtOffset(offset - 1) orelse return null;
    if (token.kind != .identifier and token.kind != .invalid) return null;
    const parent = tokenParent(root, offset - 1);
    if (parent != .name_ref) return null;
    // Enum members and union(enum) tags have no colon, so the parser puts the name in the type
    // expression position of the container_field. They are still declaration names, and replacing
    // them with a qualified path would break the declaration.
    if (try isBareEnumOrUnionMember(arena, root, token.offset)) return null;
    const escaped = std.mem.startsWith(u8, token.text, "@\"");
    if (token.kind == .invalid and !escaped) return null;
    const spelling = if (token.kind == .invalid) std.mem.trimEnd(u8, token.text, "\r\n") else token.text;
    const token_end = token.offset + @as(u32, @intCast(spelling.len));
    if (offset <= token.offset or offset > token_end) return null;
    // An invalid token has no closing quote to delimit its end; keep the source after the cursor
    // instead of mistaking the following statements for part of the name and replacing them too.
    const end = if (token.kind == .invalid) offset else token_end;
    var prefix = text[token.offset..offset];
    var escaped_prefix: ?[]const u8 = null;
    var closed = false;
    if (escaped) {
        const typed = (try escapedPrefix(arena, text, token, offset)) orelse return null;
        prefix = typed.prefix;
        escaped_prefix = typed.raw;
        closed = typed.closed;
    } else {
        if (std.zig.primitives.isPrimitive(token.text) or std.mem.eql(u8, token.text, "_")) return null;
    }
    if (prefix.len == 0) return null;
    return .{
        .prefix = prefix,
        .range = .{ .start = token.offset, .end = end },
        .escaped_prefix = escaped_prefix,
        .closed = closed,
    };
}

/// Enum members and `union(enum)` tags are container_fields without a colon, with the name in the
/// type expression position; tuple fields of a struct have no colon either, but their type
/// expression is a real type reference, so they are not included.
fn isBareEnumOrUnionMember(arena: Allocator, root: SyntaxNode, offset: u32) Allocator.Error!bool {
    const path = try root.coveringPath(arena, offset);
    if (path.len < 3) return false;
    if (path[path.len - 1].kind() != .name_ref) return false;
    const field = path[path.len - 2];
    if (field.kind() != .container_field) return false;
    const container = path[path.len - 3];
    if (container.kind() != .container_decl) return false;
    const keyword = (ast.ContainerDecl{ .syntax = container }).keyword() orelse return false;
    if (keyword != .@"enum" and keyword != .@"union") return false;
    const name = (ast.ContainerField{ .syntax = field }).enumName() orelse return false;
    return name.offset == offset;
}

/// The client filters from the start of the replace range; keep the quotes and escape spelling
/// that the user typed instead of returning only the decoded name. `raw` is null for a name typed
/// without quotes.
fn completionFilter(arena: Allocator, raw: ?[]const u8, prefix: []const u8, closed: bool, target: []const u8) Allocator.Error![]const u8 {
    const typed = raw orelse return target;
    // A candidate matched by path is filtered by its path (see `imports.Builder.filterOf`)
    if (!std.ascii.startsWithIgnoreCase(target, prefix)) return target;
    return std.fmt.allocPrint(arena, "{s}{f}{s}", .{
        typed, std.zig.fmtString(target[prefix.len..]), if (closed) "" else "\"",
    });
}

fn tokenParent(node: SyntaxNode, offset: u32) @import("../syntax/kind.zig").SyntaxKind {
    var children = node.children();
    while (children.next()) |child| {
        if (!child.range().contains(offset)) continue;
        return switch (child) {
            .token => node.kind(),
            .node => |inner| tokenParent(inner, offset),
        };
    }
    return node.kind();
}

const Collector = struct {
    arena: Allocator,
    items: std.ArrayList(Item) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Members / fields after `.`: names of primitive types and primitive values need no quoting
    /// (`S.u8`)
    member_mode: bool = false,

    /// Inner names shadow outer names of the same name. Names in scope are always quoted per
    /// `fmtId` (primitive types, names with special characters); members after `.` may use
    /// primitive names.
    fn add(c: *Collector, item: Item) Allocator.Error!void {
        if (item.label.len == 0) return;
        if ((try c.seen.getOrPut(c.arena, item.label)).found_existing) return;
        var out = item;
        const is_name = switch (item.kind) {
            .builtin, .module, .file, .folder => false,
            else => true,
        };
        if (is_name) out.label = try std.fmt.allocPrint(c.arena, "{f}", .{std.zig.fmtIdFlags(item.label, .{ .allow_primitive = c.member_mode })});
        try c.items.append(c.arena, out);
    }
};

/// Source weights of names in scope (see `rank`): local names, parameters and members of the
/// enclosing container come in that order, and members of outer containers lose another
/// `container_step` per level; all are above auto-import candidates accessed through a namespace
/// (`imports.visible_weight`)
const local_weight = 1.0;
const param_weight = 0.98;
const container_weight = 0.94;
const container_step = 0.02;
const min_container_weight = 0.86;

/// Types of bindings: from `At` for the member at the cursor, and from the inference result for
/// an enclosing function
const BindingTypes = union(enum) {
    none,
    at: context.At,
    res: *const infer.Result,

    fn of(t: BindingTypes, id: Body.BindingId) TypedValue {
        return switch (t) {
            .none => .unknown,
            .at => |a| a.bindingType(id),
            .res => |res| if (@backingInt(id) < res.bindings.len) res.bindings[@backingInt(id)] else .unknown,
        };
    }
};

/// Which bindings of an enclosing function a function in a container declared in its body can
/// access (as in the compiler: AstGen rejects non-comptime `var`s, Sema runtime values)
const Access = enum {
    /// Every binding: the function at the cursor, a comptime initializer (not a function), or
    /// inside `@TypeOf`, where only the types are used
    all,
    /// A function returning `type`, whose calls are all evaluated at comptime: every binding but
    /// the non-comptime `var`s
    no_vars,
    /// Comptime parameters, `comptime var`s, and the values known at comptime; a binding whose
    /// type is unknown counts as accessible
    comptime_known,

    fn allows(access: Access, binding: Body.Binding, tv: TypedValue) bool {
        if (access == .all or binding.is_comptime) return true;
        if (binding.kind == .local_var) return false;
        if (access == .no_vars or tv.ty == .unknown) return true;
        const v = tv.val orelse return false;
        return v != .runtime;
    }
};

/// Whether the body of the function `fb` returns `type`
fn returnsType(fb: *const Body, res: *const infer.Result) bool {
    const t = fb.type_expr orelse return false;
    if (@backingInt(t) >= res.exprs.len) return false;
    return res.exprs[@backingInt(t)].asType() == .type_type;
}

/// The position `rel` is inside the parentheses of `@TypeOf(...)`
fn inTypeOf(b: *const Body, rel: u32) bool {
    for (b.exprs, 0..) |x, i| switch (x) {
        .builtin_call => |c| if (std.mem.eql(u8, c.name, "@TypeOf")) {
            const range = b.range(@fromBackingInt(@as(u32, @intCast(i))));
            if (rel > range.start + c.name.len and rel < range.end) return true;
        },
        else => {},
    };
    return false;
}

/// When `weight` is null, the weight follows the kind of the binding; otherwise every name gets
/// `weight` (names in an enclosing function). Only the bindings that `access` allows are listed.
/// Local values that are not shadowed are recorded in `roots` (see `rootOf`)
fn locals(r: *Resolver, out: *Collector, b: *const Body, from: Body.ScopeId, weight: ?f32, types: BindingTypes, access: Access, roots: *std.ArrayList(Root)) resolve.Error!void {
    var s: ?Body.ScopeId = from;
    while (s) |id| : (s = b.scope(id).parent) {
        for (b.scope(id).bindings) |bid| {
            const binding = b.binding(bid);
            const tv = types.of(bid);
            if (!access.allows(binding, tv)) continue;
            if (!out.seen.contains(binding.name)) if (rootOf(binding, tv, weight != null)) |root| try roots.append(out.arena, root);
            const kind = kindOf(try symbol_kind.ofBinding(r, binding, tv));
            try out.add(.{
                .label = binding.name,
                .kind = kind,
                .doc = if (binding.kind == .local_const) try context.valueFileDoc(r, tv) else null,
                .weight = weight orelse if (binding.kind == .param) param_weight else local_weight,
                .target = if (kind == .function) try fnTarget(r, tv) else null,
                .origin = .{ .value = tv },
            });
        }
    }
}

/// A local value as the root of member paths: not when its value is a type or its type cannot be
/// computed; in an enclosing function (`outer`), only comptime-known values are, since functions in
/// a container cannot access the runtime values of the enclosing function
fn rootOf(binding: Body.Binding, tv: TypedValue, outer: bool) ?Root {
    // A bare `_` introduces no name
    if (binding.range.end - binding.range.start == 1 and std.mem.eql(u8, binding.name, "_")) return null;
    if (tv.ty == .unknown or tv.isType()) return null;
    if (outer) {
        const known = if (tv.val) |v| v != .unknown and v != .runtime else false;
        if (binding.kind == .local_var or !(known or (binding.kind == .param and binding.is_comptime))) return null;
    }
    return .{ .name = binding.name, .ty = tv.ty, .mutable = binding.kind == .local_var };
}

fn decls(r: *Resolver, out: *Collector, file: FileId, tree: *const ItemTree, container: u32, private: bool, weight: f32) resolve.Error!void {
    const is_enum = tree.containers[container].kind == .@"enum";
    for (tree.containerMembers(container)) |m| {
        const it = tree.items[m];
        const name = it.name orelse continue;
        switch (it.kind) {
            .@"fn", .@"const", .@"var" => {},
            // Fields are not names in scope; enum members can be accessed through the type
            .field => if (!is_enum or private) continue,
            .@"test", .@"comptime", .zon => continue,
        }
        if (!private and it.kind != .field and !it.flags.is_pub) continue;
        const kind = kindOf(try symbol_kind.ofDecl(r, file, m));
        const target: ?imports.Target = switch (it.kind) {
            .@"fn" => .{ .decl = .{ .file = file, .item = m } },
            // An alias of a function: the function it refers to (the type of the declaration has
            // already been computed for the kind)
            .@"const" => if (kind == .function) try fnTarget(r, try r.ctx.get(queries.DeclType, .{ .owner = .{ .file = file, .item = it.ast_id } })) else null,
            else => null,
        };
        // A namespace or struct constant may be a file: its doc comment and the file's (the type of
        // the declaration has already been computed for the kind); an alias without a doc comment
        // takes the one along its alias chain
        const doc = if (it.kind == .@"const" and (kind == .namespace or kind == .@"struct"))
            try context.docOf(r, .{ .item = .{ .file = file, .item = m } }, try r.ctx.get(queries.DeclType, .{ .owner = .{ .file = file, .item = it.ast_id } }))
        else
            try context.doc(r, .{ .item = .{ .file = file, .item = m } });
        try out.add(.{ .label = name, .kind = kind, .doc = doc, .target = target, .weight = weight, .origin = .{ .target = .{ .decl = .{ .file = file, .item = m } } } });
    }
}

/// Kind of a completion item: a variable that cannot be modified is a constant
fn kindOf(symbol: symbol_kind.Symbol) Item.Kind {
    return switch (symbol.kind) {
        .namespace => .namespace,
        .@"struct" => .@"struct",
        .@"enum" => .@"enum",
        .type => .type,
        .function => .function,
        .method => .method,
        .variable => if (symbol.readonly) .constant else .variable,
        .field => .field,
        .enum_member => .enum_member,
        .parameter => .param,
        .type_parameter => .type_param,
    };
}

/// Detail and label annotation of a field completion
const FieldText = struct {
    detail: ?[]const u8 = null,
    annotation: ?[]const u8 = null,
};

/// Text of a field completion: the type and, when the declaration has one, the source of its
/// default value. The annotation uses the leading colon of a field declaration.
fn fieldText(r: *Resolver, ty: Index, default_node: ?SyntaxNode) resolve.Error!FieldText {
    const type_text = if (ty != .unknown) try render.typeAlloc(r, ty) else null;
    const default_text = if (default_node) |node| try ast.collapsedAlloc(r.arena, node) else null;
    if (type_text) |t| {
        if (default_text) |d| return .{
            .detail = try std.fmt.allocPrint(r.arena, "{s} = {s}", .{ t, d }),
            .annotation = try std.fmt.allocPrint(r.arena, ": {s} = {s}", .{ t, d }),
        };
        return .{ .detail = t, .annotation = try std.fmt.allocPrint(r.arena, ": {s}", .{t}) };
    }
    if (default_text) |d| {
        const text = try std.fmt.allocPrint(r.arena, "= {s}", .{d});
        return .{ .detail = text, .annotation = text };
    }
    return .{};
}

/// Type and default value (the value `default_value_ptr` points to) of field `i` of a constructed struct
fn reifiedFieldText(r: *Resolver, rt: InternPool.Reified, i: usize, ty: Index) resolve.Error!FieldText {
    const d: Index = if (i < rt.field_defaults.len) rt.field_defaults[i] else .unknown;
    if (d == .unknown or ty == .unknown) return fieldText(r, ty, null);
    const text = try render.typedValueAlloc(r, .{ .ty = ty, .val = d });
    return .{ .detail = text, .annotation = try std.fmt.allocPrint(r.arena, ": {s}", .{text}) };
}

/// The default value node of a struct field declaration; in an enum or union field the
/// expression after `=` is a tag value
fn fieldDefaultNode(r: *Resolver, file: FileId, item: u32) resolve.Error!?SyntaxNode {
    const tree = try r.itemTree(file);
    switch (tree.containers[tree.items[item].container].kind) {
        .file, .@"struct" => {},
        else => return null,
    }
    const node = try r.itemNode(file, item) orelse return null;
    const field = ast.cast(ast.ContainerField, node) orelse return null;
    return field.defaultValue();
}

/// Text of the completion of a field declared in source
fn sourceFieldText(r: *Resolver, ty: Index, file: FileId, item: u32) resolve.Error!FieldText {
    return fieldText(r, ty, try fieldDefaultNode(r, file, item));
}

/// Lists members by type: declarations when the value is a type; for other values (also through a
/// single pointer), their members (see `valueMembers`): the fields, and the functions that can be
/// called on the value as methods (see `receives`; `mutable` tells whether the value can be
/// modified)
fn typedMembers(r: *Resolver, out: *Collector, tv: TypedValue, mutable: bool, from: FileId) resolve.Error!void {
    const ip = r.ctx.db.env.ip;
    if (tv.asType()) |t| {
        switch (ip.key(t)) {
            // Constructed types have no declarations: the members of a constructed enum, and the
            // tags of a tagged constructed union (`U.a` is the tag of the field)
            .reified_type => |rt| {
                if (rt.kind == .@"enum" or (rt.kind == .@"union" and rt.tag != null)) {
                    for (rt.names) |name| try out.add(.{ .label = name, .kind = .enum_member });
                }
                return;
            },
            // The tag enum of a union(enum): its members
            .union_tag_type => {
                for (try eval.enumMemberNames(r, t)) |name| try out.add(.{ .label = name, .kind = .enum_member });
                return;
            },
            // Error set (after `Error.`): its error names
            .error_set_type => |es| {
                for (es.sorted) |i| try out.add(.{ .label = es.names[i], .kind = .enum_member });
                return;
            },
            else => {},
        }
        const ns = try queries.namespaceOfType(r, t) orelse return;
        return members(r, out, ns, ns.file == from);
    }
    // A single pointer is dereferenced automatically once: fields and methods of `*S`, len and ptr
    // of `*[]T`; whether the value can be modified then depends on the pointer. A pointer to an
    // array keeps its own members (see `valueMembers`)
    const holder = (Place{ .ty = tv.ty, .mutable = mutable }).deref(ip);
    for (try valueMembers(r, from, holder.ty)) |m| switch (m.what) {
        .typed => |ty| {
            const text = try fieldText(r, ty, null);
            try out.add(.{ .label = m.name, .kind = .field, .detail = text.detail, .type_annotation = text.annotation });
        },
        .field => |f| {
            const ty = (try declType(r, f)).ty;
            const text = try sourceFieldText(r, ty, f.file, f.item);
            try out.add(.{ .label = m.name, .kind = .field, .doc = m.doc, .detail = text.detail, .type_annotation = text.annotation });
        },
        .method => |f| {
            const ftv = try declType(r, f);
            if (!callableOn(ip, ftv.ty, f.alias, holder)) continue;
            // Function aliases (`pub const isPowerPC = isPowerpc;`) show the signature of the
            // function they refer to when selected
            try out.add(if (f.alias)
                .{ .label = m.name, .kind = .function, .doc = m.doc, .target = try fnTarget(r, ftv) }
            else
                .{ .label = m.name, .kind = kindOf(try symbol_kind.ofDecl(r, f.file, f.item)), .doc = m.doc, .target = .{ .decl = .{ .file = f.file, .item = f.item } } });
        },
    };
}

const TagSet = std.StringHashMapUnmanaged(void);

/// Tags already covered by the switch prong item `current`, when it is one. Both earlier and
/// later items count: a repeated case value is a compile error wherever it is written
fn switchCoveredTags(r: *Resolver, a: context.At, current: Body.ExprId) resolve.Error!?TagSet {
    for (a.body.exprs) |x| {
        if (x != .@"switch") continue;
        const sw = x.@"switch";
        var found = false;
        for (sw.prongs) |p| {
            if (std.mem.indexOfScalar(Body.ExprId, p.items, current) != null) {
                found = true;
                break;
            }
        }
        if (!found) continue;
        var covered: TagSet = .empty;
        for (sw.prongs) |p| for (p.items) |item| {
            if (item != current) try coveredSwitchItem(r, a, item, &covered);
        };
        return covered;
    }
    return null;
}

/// Adds the tag that a switch prong item definitely evaluates to. Unknown values are ignored:
/// they may leave duplicates in the list, but never hide a tag that is still available
fn coveredSwitchItem(r: *Resolver, a: context.At, item: Body.ExprId, covered: *TagSet) resolve.Error!void {
    if (a.exprType(item).val) |val| switch (a.ip.key(val)) {
        .enum_tag => |tag| {
            try covered.put(r.arena, tag.name, {});
            return;
        },
        .enum_literal => |name| {
            if (name.len != 0) try covered.put(r.arena, name, {});
            return;
        },
        .union_value => |u| {
            try covered.put(r.arena, u.tag, {});
            return;
        },
        else => {},
    };
    if (a.body.expr(item) == .enum_literal) {
        const name = a.body.expr(item).enum_literal;
        if (name.len != 0) try covered.put(r.arena, name, {});
    }
}

fn tagCovered(covered: ?TagSet, name: []const u8) bool {
    const set = covered orelse return false;
    return set.contains(name);
}

fn valueCovered(ip: *InternPool, val: ?Index, covered: ?TagSet) bool {
    const set = covered orelse return false;
    const v = val orelse return false;
    return switch (ip.key(v)) {
        .enum_tag => |tag| set.contains(tag.name),
        .enum_literal => |name| set.contains(name),
        .union_value => |u| set.contains(u.tag),
        else => false,
    };
}

/// Which declarations of the expected type `expectedMembers` lists
const DeclLiterals = enum {
    /// None: the expected type comes from peer type resolution, which names only tags
    none,
    /// Declarations that can serve as decl literals (see `producesType`)
    value,
    /// The operand of `try` (`try .|`, `try .f|()`): only functions returning an error union whose
    /// payload coerces to the type (see `producesType`); tags are not error unions
    @"try",
    /// None, in a `.zon` file: the compiler parses only the names of an enum and the tags of a union
    /// without a payload as enum literals, also through a pointer, which it parses as the pointee
    zon,
};

/// After `.`: enum members and union fields of the expected type, and the declarations selected
/// by `decl_literals`. As in the compiler, the members are looked up in the expected type with
/// error unions, optionals and single-item pointers stripped (`fn f() !Color { return .red; }`),
/// and must coerce to the expected type itself: a tag does not coerce to a pointer
fn expectedMembers(r: *Resolver, out: *Collector, ty: Index, decl_literals: DeclLiterals, from: FileId, covered: ?TagSet) resolve.Error!void {
    const ip = r.ctx.db.env.ip;
    var t = ty;
    var through_ptr = false;
    while (true) t = switch (ip.key(t)) {
        .error_union_type => |eu| eu.payload,
        .optional_type => |c| c,
        .ptr_type => |p| if (p.size == .one) blk: {
            through_ptr = true;
            break :blk p.child;
        } else break,
        else => break,
    };
    const tags = decl_literals == .zon or (decl_literals != .@"try" and !through_ptr);
    // A union result type takes only the tags of a tagged union whose field type has one possible
    // value (`.none`), the only tags that coerce to it (see `onePossibleValue`); for a peer type
    // (switch prongs, comparisons), all the tags
    const all_tags = decl_literals == .none;
    switch (ip.key(t)) {
        // Constructed types have no declarations: the members of a constructed enum, and the tags
        // of a tagged constructed union
        .reified_type => |rt| {
            if (!tags) return;
            switch (rt.kind) {
                .@"enum" => for (rt.names) |name| if (!tagCovered(covered, name)) try out.add(.{ .label = name, .kind = .enum_member }),
                .@"union" => if (rt.tag != null) for (rt.names, 0..) |name, i| {
                    if ((all_tags or try onePossibleValue(r, if (i < rt.types.len) rt.types[i] else .unknown)) and !tagCovered(covered, name)) try out.add(.{ .label = name, .kind = .enum_member });
                },
                .@"struct" => {},
            }
            return;
        },
        .union_tag_type => {
            if (tags) for (try eval.enumMemberNames(r, t)) |name| if (!tagCovered(covered, name)) try out.add(.{ .label = name, .kind = .enum_member });
            return;
        },
        .container_type => {},
        else => return,
    }
    const ns = try queries.namespaceOfType(r, t) orelse return;
    const tree = try r.itemTree(ns.file);
    const kind = tree.containers[ns.container].kind;
    const inst = queries.instOfType(ip, t);
    const tagged = tags and kind == .@"union" and try eval.unionTag(r, t) != null;
    for (tree.containerMembers(ns.container)) |m| {
        const it = tree.items[m];
        const name = it.name orelse continue;
        switch (it.kind) {
            .field => if (tags) switch (kind) {
                .@"enum" => if (!tagCovered(covered, name)) try out.add(.{ .label = name, .kind = .enum_member, .doc = it.doc }),
                .@"union" => if (tagged) {
                    const field_ty = if (all_tags) .unknown else (try r.ctx.get(queries.DeclType, .{ .owner = .{ .file = ns.file, .item = it.ast_id }, .inst = inst })).ty;
                    if ((try onePossibleValue(r, field_ty)) and !tagCovered(covered, name)) try out.add(.{ .label = name, .kind = .enum_member, .doc = it.doc });
                },
                else => {},
            },
            .@"const", .@"fn" => {
                if (decl_literals == .none or decl_literals == .zon or (ns.file != from and !it.flags.is_pub)) continue;
                const decl_tv = try r.ctx.get(queries.DeclType, .{ .owner = .{ .file = ns.file, .item = it.ast_id }, .inst = inst });
                if (!producesType(ip, decl_tv.ty, ty, it.kind == .@"fn", decl_literals == .@"try")) continue;
                if (valueCovered(ip, decl_tv.val, covered)) continue;
                const is_fn = it.kind == .@"fn";
                try out.add(.{ .label = name, .kind = kindOf(try symbol_kind.ofDecl(r, ns.file, m)), .doc = try context.doc(r, .{ .item = .{ .file = ns.file, .item = m } }), .target = if (is_fn) .{ .decl = .{ .file = ns.file, .item = m } } else null });
            },
            else => {},
        }
    }
}

/// Whether a declaration of type `decl_ty` can serve as a decl literal with the result type `want`
/// (as in the compiler, its value, or the result of calling it, is coerced to `want`; see
/// `declCoerces`): a constant whose type coerces, or a function whose return type does; for the
/// operand of `try` (`in_try`), only a function returning an error union whose payload coerces.
/// Unknown types count as yes
fn producesType(ip: *InternPool, decl_ty: Index, want: Index, is_fn: bool, in_try: bool) bool {
    if (!is_fn) return !in_try and declCoerces(ip, want, decl_ty);
    if (decl_ty == .unknown) return true;
    const ret = switch (ip.key(decl_ty)) {
        .fn_type => |f| f.ret,
        else => return false,
    };
    if (ret == .unknown) return true;
    if (!in_try) return declCoerces(ip, want, ret);
    return switch (ip.key(ret)) {
        .error_union_type => |eu| declCoerces(ip, want, eu.payload),
        else => false,
    };
}

/// Whether a value of type `have` coerces to `want` (see `coerces`), also an error union to an
/// error union whose error set contains its errors (see `errorSetCoerces`); an unknown type counts
/// as yes
fn declCoerces(ip: *InternPool, want: Index, have: Index) bool {
    if (have == .unknown or coerces(ip, want, have)) return true;
    const w = switch (ip.key(want)) {
        .error_union_type => |eu| eu,
        else => return false,
    };
    const h = switch (ip.key(have)) {
        .error_union_type => |eu| eu,
        else => return false,
    };
    return errorSetCoerces(ip, w.err, h.err) and declCoerces(ip, w.payload, h.payload);
}

/// Whether the errors of the error set `have` belong to `want`: `want` is `anyerror` or inferred
/// (it takes whatever errors are returned), or both are explicit sets and `want` contains every
/// error of `have`. An inferred or unknown `have` counts as yes
fn errorSetCoerces(ip: *InternPool, want: Index, have: Index) bool {
    if (want == .anyerror_type or want == .unknown or have == .unknown) return true;
    const w = switch (ip.key(want)) {
        .error_set_type => |es| es.names,
        .inferred_error_set => return true,
        else => return false,
    };
    const h = switch (ip.key(have)) {
        .error_set_type => |es| es.names,
        .inferred_error_set => return true,
        else => return false,
    };
    for (h) |name| {
        for (w) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else return false;
    }
    return true;
}

/// Whether a value of type `ty` has exactly one possible value, so that the tag of a union field
/// of this type coerces to the union (as in the compiler): `void`, zero-bit integers, `null`,
/// `undefined`, empty arrays, enums with one member, and arrays, structs, and tuples whose
/// elements and fields all have one possible value. An unknown type counts as yes, and so does a
/// type nested more than 16 levels deep (only an invalid type that contains itself gets there)
fn onePossibleValue(r: *Resolver, ty: Index) resolve.Error!bool {
    return onePossibleValueAt(r, ty, 16);
}

fn onePossibleValueAt(r: *Resolver, ty: Index, depth: u32) resolve.Error!bool {
    switch (ty) {
        .unknown, .void_type, .null_type, .undefined_type => return true,
        else => {},
    }
    if (depth == 0) return true;
    switch (r.ctx.db.env.ip.key(ty)) {
        .int_type => |i| return i.bits == 0,
        .array_type => |a| return a.len == 0 or try onePossibleValueAt(r, a.child, depth - 1),
        .container_type => |c| switch (c.kind) {
            .@"enum" => return (try eval.enumMemberNames(r, ty)).len == 1,
            .@"struct", .file => {},
            .@"union", .@"opaque" => return false,
        },
        .tuple_type, .anon_struct_type => {},
        .reified_type => |rt| switch (rt.kind) {
            .@"enum" => return rt.names.len == 1,
            .@"struct" => {},
            .@"union" => return false,
        },
        else => return false,
    }
    for (try eval.fieldNames(r, ty)) |f| if (!try onePossibleValueAt(r, f.ty, depth - 1)) return false;
    return true;
}

/// The expression the enum literal `e` stands for: the call it is the callee of (`.f()`), or `e`
fn literalOperand(b: *const Body, e: Body.ExprId) Body.ExprId {
    for (b.exprs, 0..) |x, i| switch (x) {
        .call => |c| if (c.callee == e) return @fromBackingInt(@as(u32, @intCast(i))),
        else => {},
    };
    return e;
}

/// `operand` is the operand of `try`
fn isTryOperand(b: *const Body, operand: Body.ExprId) bool {
    for (b.exprs) |x| switch (x) {
        .prefix => |p| if (p.op == .keyword_try and p.operand == operand) return true,
        else => {},
    };
    return false;
}

/// The result type of the enum literal standing for `operand` (see `literalOperand`), whose
/// expected type inference records as `want`: the body of a function with an inferred error set
/// (`fn f() !T`) records `T` as the result type of `return`, while the compiler coerces the
/// returned value to `E!T`, which also takes an error union
fn literalResultType(r: *Resolver, a: context.At, operand: Body.ExprId, want: Index) resolve.Error!Index {
    const returned = for (a.body.exprs) |x| switch (x) {
        .@"return" => |v| if (v == operand) break true,
        else => {},
    } else false;
    if (!returned) return want;
    const it = (try r.itemTree(a.file)).items[a.item];
    if (it.kind != .@"fn" or !it.flags.inferred_error_set) return want;
    const set = try a.ip.get(.{ .inferred_error_set = .{ .file = a.owner.file, .decl = a.owner.item } });
    return a.ip.get(.{ .error_union_type = .{ .err = set, .payload = want } });
}

/// The function declaration that a function value refers to
fn fnTarget(r: *Resolver, tv: TypedValue) resolve.Error!?imports.Target {
    const v = tv.val orelse return null;
    const f = switch (r.ctx.db.env.ip.key(v)) {
        .fn_value => |f| f,
        else => return null,
    };
    const def = try context.defOfKey(r, .{ .file = f.file, .item = f.decl }) orelse return null;
    return .{ .decl = .{ .file = def.item.file, .item = def.item.item } };
}

/// Weight of the member paths of local values, also multiplied by the depth factor of the path (see
/// `imports.segmentFactor`): below the names in scope (at least `min_container_weight`) and above
/// the candidates accessed through a namespace (`imports.visible_weight` times the depth factor)
const local_member_weight = 0.9;

/// Root of the member paths of local values (see `localMembers`): a local value that is visible at
/// the cursor and not shadowed
const Root = struct {
    name: []const u8,
    ty: Index,
    /// A local var: values accessed through it can be modified
    mutable: bool,
};

/// The value a member path refers to: its type, and whether it can be modified (methods that
/// receive `*T` require that it can)
pub const Place = struct {
    ty: Index,
    mutable: bool,

    /// A single-item pointer is dereferenced once automatically; whether the value it points to can
    /// be modified depends on the pointer. A pointer to an array is kept: it has a `ptr` that the
    /// array does not have (see `valueMembers`)
    pub fn deref(p: Place, ip: *InternPool) Place {
        return switch (ip.key(p.ty)) {
            .ptr_type => |ptr| if (ptr.size == .one and arrayElem(ip, ptr.child) == null) .{ .ty = ptr.child, .mutable = !ptr.is_const } else p,
            else => p,
        };
    }
};

/// The element type and sentinel of an array type
fn arrayElem(ip: *InternPool, t: Index) ?struct { child: Index, sentinel: ?Index } {
    return switch (ip.key(t)) {
        .array_type => |a| .{ .child = a.child, .sentinel = a.sentinel },
        .abstract_array_type => |a| .{ .child = a.child, .sentinel = a.sentinel },
        else => null,
    };
}

/// A member of a value; the types of container fields and the signatures of methods are computed
/// only when used
const Member = struct {
    name: []const u8,
    doc: ?[]const u8 = null,
    what: union(enum) {
        /// A field whose type is known: `len` / `ptr` of slices and arrays, and the fields of
        /// tuples, anonymous structs, and reified types
        typed: Index,
        /// A field of a container
        field: Decl,
        /// A function in a container, or a const whose value may be a function (`Decl.alias`)
        method: Decl,
    },

    /// A member of a container; `inst` is the instance of the container
    const Decl = struct { file: FileId, item: u32, ast_id: ItemTree.AstId, inst: ?Index, alias: bool = false };
};

/// Members of a value (dereferenced): fields, and the functions and consts in `from` or pub
/// (whether a const is a function is known only when it is used). Enum and opaque values have no
/// fields: enum members are accessed through the type. A slice and a single-item pointer to an
/// array have `len` and `ptr` (a many-item pointer with the sentinel of the slice or array), an
/// array only `len`. Values that are not containers, tuples, slices, arrays, or pointers to arrays
/// have no members (`?T`, `E!T`, single-item pointers to pointers, many-item pointers, and so on)
fn valueMembers(r: *Resolver, from: FileId, t: Index) resolve.Error![]const Member {
    const ip = r.ctx.db.env.ip;
    var out: std.ArrayList(Member) = .empty;
    switch (ip.key(t)) {
        .ptr_type => |p| {
            const child: Index, const sentinel: ?Index = switch (p.size) {
                .slice => .{ p.child, p.sentinel },
                .one => if (arrayElem(ip, p.child)) |a| .{ a.child, a.sentinel } else return &.{},
                .many, .c => return &.{},
            };
            try out.append(r.arena, .{ .name = "len", .what = .{ .typed = .usize_type } });
            const many = try ip.get(.{ .ptr_type = .{ .child = child, .size = .many, .is_const = p.is_const, .sentinel = sentinel } });
            try out.append(r.arena, .{ .name = "ptr", .what = .{ .typed = many } });
        },
        .array_type => try out.append(r.arena, .{ .name = "len", .what = .{ .typed = .usize_type } }),
        .tuple_type, .anon_struct_type, .reified_type => {
            for (try eval.fieldNames(r, t)) |f| try out.append(r.arena, .{ .name = f.name, .what = .{ .typed = f.ty } });
            if (ip.key(t) == .tuple_type) try out.append(r.arena, .{ .name = "len", .what = .{ .typed = .usize_type } });
        },
        .container_type => |c| if (try queries.namespaceOfType(r, t)) |ns| {
            const tree = try r.itemTree(ns.file);
            const fields = c.kind != .@"enum" and c.kind != .@"opaque";
            for (tree.containerMembers(ns.container)) |m| {
                const it = tree.items[m];
                const name = it.name orelse continue;
                const decl: Member.Decl = .{ .file = ns.file, .item = m, .ast_id = it.ast_id, .inst = c.inst, .alias = it.kind == .@"const" };
                switch (it.kind) {
                    .field => if (fields) try out.append(r.arena, .{ .name = name, .doc = it.doc, .what = .{ .field = decl } }),
                    .@"fn", .@"const" => if (ns.file == from or it.flags.is_pub) try out.append(r.arena, .{ .name = name, .doc = try context.doc(r, .{ .item = .{ .file = ns.file, .item = m } }), .what = .{ .method = decl } }),
                    else => {},
                }
            }
        },
        else => {},
    }
    return out.items;
}

/// A matched member path: `root.leaf`, or `root.mid.leaf` / `root.mid().leaf` through a middle
/// segment
const MemberPath = struct {
    score: f32,
    /// The name starts with the input in the same case: preferred among equal scores
    case_exact: bool,
    root: []const u8,
    mid: ?Step,
    /// The value holding the leaf (dereferenced)
    holder: Place,
    leaf: Member,

    const Step = struct { name: []const u8, call: bool };

    fn higher(_: void, a: MemberPath, b: MemberPath) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.case_exact and !b.case_exact;
    }
};

const LocalMembers = struct { items: []const Item, incomplete: bool };

/// Member paths of local values: fields and methods that can be called there (`a.b`), as well as
/// members of fields and of the results of methods that take only self (`a.b.c`, `a.b().c`). The
/// whole path is fuzzy-matched against the input, whether or not the leading segments match; the
/// score is the match score multiplied by `local_member_weight` and the depth factor. Items are
/// built from the highest score down (checking that methods can be called there) until `limit` of
/// them are built; the list is `incomplete` when another path left out could be built
fn localMembers(r: *Resolver, file: FileId, roots: []const Root, name: ImportPrefix, limit: usize) resolve.Error!LocalMembers {
    if (roots.len == 0) return .{ .items = &.{}, .incomplete = false };
    const ip = r.ctx.db.env.ip;
    var search: MemberSearch = .{ .r = r, .file = file, .prefix = name.prefix, .matcher = try .init(r.arena, name.prefix) };
    for (roots) |root| {
        const holder = (Place{ .ty = root.ty, .mutable = root.mutable }).deref(ip);
        for (try search.membersOf(holder.ty)) |m| {
            try search.consider(root.name, null, holder, m);
            const next = try search.through(m, holder) orelse continue;
            const step: MemberPath.Step = .{ .name = m.name, .call = m.what == .method };
            for (try search.membersOf(next.ty)) |leaf| try search.consider(root.name, step, next, leaf);
        }
    }
    std.mem.sort(MemberPath, search.found.items, {}, MemberPath.higher);
    var items: std.ArrayList(Item) = .empty;
    for (search.found.items, 0..) |p, i| {
        if (items.items.len >= limit) {
            // Incomplete only when a path left out can be built (methods that cannot be called
            // there are not items)
            for (search.found.items[i..]) |rest| {
                if (try search.construct(rest, name) != null) return .{ .items = items.items, .incomplete = true };
            }
            break;
        }
        if (try search.construct(p, name)) |item| try items.append(r.arena, item);
    }
    return .{ .items = items.items, .incomplete = false };
}

const MemberSearch = struct {
    r: *Resolver,
    file: FileId,
    prefix: []const u8,
    matcher: fuzzy.Matcher,
    found: std.ArrayList(MemberPath) = .empty,
    /// Members recorded by type: values of the same type appear through several paths
    members: std.AutoHashMapUnmanaged(Index, []const Member) = .empty,

    fn consider(s: *MemberSearch, root: []const u8, mid: ?MemberPath.Step, holder: Place, leaf: Member) Allocator.Error!void {
        const match = if (mid) |m|
            try s.matcher.scoreJoined(&.{ root, ".", m.name, ".", leaf.name })
        else
            try s.matcher.scoreJoined(&.{ root, ".", leaf.name });
        const score = match orelse return;
        try s.found.append(s.r.arena, .{
            .score = score * local_member_weight * imports.segmentFactor(if (mid == null) 2 else 3),
            .case_exact = std.mem.startsWith(u8, leaf.name, s.prefix),
            .root = root,
            .mid = mid,
            .holder = holder,
            .leaf = leaf,
        });
    }

    /// Members of a value (see `valueMembers`)
    fn membersOf(s: *MemberSearch, t: Index) resolve.Error![]const Member {
        if (s.members.get(t)) |known| return known;
        const found = try valueMembers(s.r, s.file, t);
        try s.members.put(s.r.arena, t, found);
        return found;
    }

    /// The value (dereferenced) reached through the first-level member `m`, whose members form the
    /// second level: the value of a field, or the result of a method that takes only self and
    /// returns a container or a single-item pointer (when a pointer is returned, whether the value
    /// can be modified depends on the pointer; a returned value is a temporary that cannot be
    /// modified)
    fn through(s: *MemberSearch, m: Member, holder: Place) resolve.Error!?Place {
        const r = s.r;
        const ip = r.ctx.db.env.ip;
        switch (m.what) {
            .typed => |t| return (Place{ .ty = t, .mutable = holder.mutable }).deref(ip),
            .field => |f| return (Place{ .ty = (try declType(r, f)).ty, .mutable = holder.mutable }).deref(ip),
            .method => |f| {
                if (f.alias or !try onlySelf(r, f.file, f.item)) return null;
                const sig = switch (ip.key((try declType(r, f)).ty)) {
                    .fn_type => |sig| sig,
                    else => return null,
                };
                if (sig.params.len != 1 or sig.varargs or !receives(ip, sig.params[0], holder)) return null;
                return switch (ip.key(sig.ret)) {
                    .ptr_type => |p| if (p.size == .one) (Place{ .ty = sig.ret, .mutable = false }).deref(ip) else null,
                    .container_type, .tuple_type, .anon_struct_type, .reified_type => .{ .ty = sig.ret, .mutable = false },
                    else => null,
                };
            },
        }
    }

    /// The completion item: a method must be callable on the value holding the leaf; a field
    /// carries its type
    fn construct(s: *MemberSearch, p: MemberPath, name: ImportPrefix) resolve.Error!?Item {
        const r = s.r;
        const ip = r.ctx.db.env.ip;
        var item: Item = .{ .label = "", .kind = .field, .doc = p.leaf.doc, .replace = name.range, .score = p.score };
        switch (p.leaf.what) {
            .typed => |t| {
                const text = try fieldText(r, t, null);
                item.detail = text.detail;
                item.type_annotation = text.annotation;
                item.origin = .{ .value = .{ .ty = t } };
            },
            .field => |f| {
                const t = (try declType(r, f)).ty;
                const text = try sourceFieldText(r, t, f.file, f.item);
                item.detail = text.detail;
                item.type_annotation = text.annotation;
                item.origin = .{ .value = .{ .ty = t } };
            },
            .method => |f| {
                const tv = try declType(r, f);
                if (!callableOn(ip, tv.ty, f.alias, p.holder)) return null;
                // Classified like the same declaration after `.` (a function in a file is Function)
                item.kind = kindOf(try symbol_kind.ofDecl(r, f.file, f.item));
                item.bound = true;
                item.target = if (f.alias) try fnTarget(r, tv) else .{ .decl = .{ .file = f.file, .item = f.item } };
                item.origin = .{ .value = tv };
            },
        }
        var label: std.Io.Writer.Allocating = .init(r.arena);
        const w = &label.writer;
        w.print("{f}", .{std.zig.fmtId(p.root)}) catch return error.OutOfMemory;
        if (p.mid) |m| w.print(".{f}{s}", .{ std.zig.fmtIdP(m.name), if (m.call) "()" else "" }) catch return error.OutOfMemory;
        w.print(".{f}", .{std.zig.fmtIdP(p.leaf.name)}) catch return error.OutOfMemory;
        item.label = label.written();
        // The same as for auto-import candidates (see `imports.Builder.filterOf`)
        const filter = if (std.ascii.startsWithIgnoreCase(p.leaf.name, name.prefix)) p.leaf.name else item.label;
        item.filter = try completionFilter(r.arena, name.escaped_prefix, name.prefix, name.closed, filter);
        return item;
    }
};

fn declType(r: *Resolver, d: Member.Decl) resolve.Error!TypedValue {
    return r.ctx.get(queries.DeclType, .{ .owner = .{ .file = d.file, .item = d.ast_id }, .inst = d.inst });
}

/// Whether the function or function alias of type `ty` can be called as a method on the value at
/// `holder` (see `receives`): a function whose signature cannot be computed counts as yes, an alias
/// only when its value is known to be a function
fn callableOn(ip: *InternPool, ty: Index, alias: bool, holder: Place) bool {
    return switch (ip.key(ty)) {
        .fn_type => |sig| sig.params.len != 0 and receives(ip, sig.params[0], holder),
        else => !alias and ty == .unknown,
    };
}

/// Whether the first parameter of a method can receive the value at `holder` (matches the
/// compiler): the parameter is the enclosing container `T`, `?T`, `E!T`, or a single-item or C
/// pointer to it (also `?*T`), and a pointer that is not const needs a value that can be modified;
/// an `anytype` parameter, whose type is not known before a call, and a parameter whose type cannot
/// be computed count as yes
pub fn receives(ip: *InternPool, param: Index, holder: Place) bool {
    if (param == .unknown or sameContainer(ip, param, holder.ty)) return true;
    return switch (ip.key(param)) {
        .ptr_type => |p| (p.size == .one or p.size == .c) and sameContainer(ip, p.child, holder.ty) and (p.is_const or holder.mutable),
        .optional_type => |c| sameContainer(ip, c, holder.ty) or (ip.key(c) == .ptr_type and receives(ip, c, holder)),
        .error_union_type => |eu| sameContainer(ip, eu.payload, holder.ty),
        else => false,
    };
}

/// The same container definition: method signatures are inferred in the instance of their
/// container
fn sameContainer(ip: *InternPool, a: Index, b: Index) bool {
    const x = switch (ip.key(a)) {
        .container_type => |c| c,
        else => return false,
    };
    const y = switch (ip.key(b)) {
        .container_type => |c| c,
        else => return false,
    };
    return x.file == y.file and x.ast_id == y.ast_id;
}

/// The function declaration has exactly one parameter: a method that takes only self (judged by
/// syntax, so that the signatures of the other methods need not be computed)
fn onlySelf(r: *Resolver, file: FileId, item: u32) resolve.Error!bool {
    if ((try r.itemTree(file)).items[item].kind != .@"fn") return false;
    const node = try r.itemNode(file, item) orelse return false;
    const proto = (ast.cast(ast.FnDecl, node) orelse return false).proto() orelse return false;
    var params = proto.params();
    var n: usize = 0;
    while (params.next()) |_| n += 1;
    return n == 1;
}

/// The scores of candidates whose types fit the expected type at the cursor are multiplied by this
/// factor (see `rank`): it exceeds the ratio between any two weights of names in scope, so fitting
/// members of outer containers rank before local names that do not fit
const expected_boost = 1.25;

/// The expected type of the name at the cursor (see `expectedAt`), and the context needed to decide
/// whether a candidate fits it
const Expected = struct {
    r: *Resolver,
    ty: Index,
    /// The instance of the member at the cursor (the call-site instance inside a generic function
    /// body), for computing the types of declarations in scope
    inst: ?Index,

    /// Whether the type of the candidate fits the expected type (see `fits`; `called`: the
    /// candidate is inserted as a call); the types of declarations and files are computed only here
    fn matches(x: Expected, origin: Item.Origin, called: bool) resolve.Error!bool {
        const tv: TypedValue = switch (origin) {
            .none => return false,
            .value => |tv| tv,
            .target => |t| switch (t) {
                .decl => |d| try queries.defType(x.r, .{ .item = .{ .file = d.file, .item = d.item } }, null, x.inst),
                .file => |f| try queries.importValue(x.r, f),
            },
        };
        return fits(x.r.ctx.db.env.ip, x.ty, tv.ty, called);
    }
};

/// The expected type of the name at the cursor (see `expectedOf`). Only concrete types count:
/// anytype parameters and parameters that depend on comptime parameters have none, and none is
/// taken when the statement at the cursor has syntax errors (see `wellFormed`)
fn expectedAt(r: *Resolver, file: FileId, offset: u32, at: ?context.At) resolve.Error!?Expected {
    const a = at orelse return null;
    if (a.rel == 0) return null;
    const e = a.body.exprAt(a.rel - 1) orelse return null;
    if (a.body.expr(e) != .name_ref) return null;
    const want = try expectedOf(r, a, e) orelse return null;
    if (!value.isConcrete(a.ip, want) or !try wellFormed(r, file, offset, null)) return null;
    return .{ .r = r, .ty = want, .inst = if (a.seeded) |s| s.inst else null };
}

/// The expected type at a cursor with nothing typed (see `expectedEmptySlot`), by the same rules
/// as `expectedOf`
fn expectedAtEmpty(r: *Resolver, file: FileId, offset: u32, at: ?context.At) resolve.Error!?Expected {
    const found = try expectedEmptySlot(r, at orelse return null, file, offset) orelse return null;
    const want = try expectedIn(r, found.a, found.parent, found.slot) orelse return null;
    if (!value.isConcrete(found.a.ip, want) or !try wellFormed(r, file, offset, found.end)) return null;
    return .{ .r = r, .ty = want, .inst = if (found.a.seeded) |s| s.inst else null };
}

/// The parent of a slot whose expected type applies: an expression, a local binding's initializer,
/// or the value of a declaration or field default
const ExpectedParent = union(enum) {
    expr: Body.ExprId,
    binding: Body.BindingId,
    body,
};

/// Which part of the parent holds the value whose expected type is wanted
const ExpectedSlot = union(enum) {
    /// Argument `n` of a call, or the second argument of `@as` (which may be missing)
    arg: usize,
    /// The value of the initializer field named `name`
    init_field: []const u8,
    /// The value of `return`
    return_value,
    /// The right-hand side of a `=` assignment
    assign_rhs,
    /// The left-hand side of a comparison
    comparison_lhs,
    /// The right-hand side of a comparison
    comparison_rhs,
    /// The right-hand side of `orelse`
    orelse_rhs,
    /// The right-hand side of `catch`
    catch_rhs,
    /// The value of a `break`
    break_value,
    /// A branch whose expected type is the expected type of the parent: a branch of `if` or
    /// `switch`, or the value of `comptime`
    branch,
    /// The initializer of a local binding
    binding_init,
    /// The value of a declaration or a field default
    body_value,
};

/// The expected type of the value in `slot` of `parent`, computed from the parent expression and
/// the inference result: a call argument takes the type of the called function's parameter;
/// `const x: T = e` (including declarations in containers and default values of fields) takes the
/// annotated type; `return e` takes the return type of the function; `.f = e` in an initializer
/// takes the type of the field; `lhs = e` takes the type of the left-hand side; a comparison takes
/// the type of the other side; `@as(T, e)` takes `T`. The branches of `if`, `switch`, `orelse`, and
/// `catch`, the value of `break :label`, and `comptime e` take the expected type of the expression
/// they produce
fn expectedIn(r: *Resolver, a: context.At, parent: ExpectedParent, slot: ExpectedSlot) resolve.Error!?Index {
    const b = a.body;
    const id = switch (parent) {
        .binding => |binding| {
            if (slot != .binding_init) return null;
            return a.exprType(b.binding(binding).ty orelse return null).asType();
        },
        .body => {
            if (slot != .body_value) return null;
            return a.exprType(b.type_expr orelse return null).asType();
        },
        .expr => |e| e,
    };
    switch (slot) {
        .arg => |n| switch (b.expr(id)) {
            .call => |c| return argType(r, a, c.callee, n),
            .builtin_call => |c| {
                // `@as(T, e)`; at an empty second argument only `T` is written
                if (!std.mem.eql(u8, c.name, "@as") or n != 1 or c.args.len == 0 or c.args.len > 2) return null;
                return a.exprType(c.args[0]).asType();
            },
            else => return null,
        },
        .init_field => |name| {
            if (b.expr(id) != .init) return null;
            return initFieldType(r, a, id, name);
        },
        .return_value => {
            if (b.expr(id) != .@"return") return null;
            const it = (try r.itemTree(a.file)).items[a.item];
            if (it.kind != .@"fn") return null;
            const ret = a.exprType(b.type_expr orelse return null).asType() orelse return null;
            // `!T`: `T` with the error set inferred from the body (see `queries.returnType`)
            if (!it.flags.inferred_error_set or ret == .unknown) return ret;
            const set = try a.ip.get(.{ .inferred_error_set = .{ .file = a.file, .decl = it.ast_id, .inst = if (a.seeded) |s| s.inst else null } });
            return try a.ip.get(.{ .error_union_type = .{ .err = set, .payload = ret } });
        },
        .assign_rhs => {
            const s = switch (b.expr(id)) {
                .assign => |s| s,
                else => return null,
            };
            return if (s.op == .equal) a.exprType(s.lhs).ty else null;
        },
        .comparison_lhs => {
            const s = switch (b.expr(id)) {
                .binary => |s| s,
                else => return null,
            };
            if (!isComparison(s.op)) return null;
            return comparedType(r, a.exprType(s.rhs).ty, s.op);
        },
        .comparison_rhs => {
            const s = switch (b.expr(id)) {
                .binary => |s| s,
                else => return null,
            };
            if (!isComparison(s.op)) return null;
            return comparedType(r, a.exprType(s.lhs).ty, s.op);
        },
        .orelse_rhs => {
            const s = switch (b.expr(id)) {
                .binary => |s| s,
                else => return null,
            };
            if (s.op != .keyword_orelse) return null;
            return expectedOf(r, a, id);
        },
        .catch_rhs => {
            if (b.expr(id) != .@"catch") return null;
            return expectedOf(r, a, id);
        },
        .break_value => {
            const s = switch (b.expr(id)) {
                .@"break" => |s| s,
                else => return null,
            };
            return expectedOf(r, a, labeledBlock(b, id, s.label orelse return null) orelse return null);
        },
        .branch => return expectedOf(r, a, id),
        .binding_init, .body_value => return null,
    }
}

/// The slot of the expression `e` in the parent expression `id` whose expected type applies, or
/// null when `e` is not a child in such a slot
fn expectedSlotOf(b: *const Body, id: Body.ExprId, e: Body.ExprId) ?ExpectedSlot {
    switch (b.expr(id)) {
        .call => |c| for (c.args, 0..) |arg, n| {
            if (arg == e) return .{ .arg = n };
        },
        .builtin_call => |c| if (std.mem.eql(u8, c.name, "@as") and c.args.len == 2 and c.args[1] == e) return .{ .arg = 1 },
        .init => |init| for (init.fields) |f| {
            if (f.value == e) return .{ .init_field = f.name orelse return null };
        },
        .@"return" => |v| if (v == e) return .return_value,
        .assign => |s| if (s.rhs == e) return .assign_rhs,
        .binary => |s| {
            if (isComparison(s.op)) {
                if (s.lhs == e) return .comparison_lhs;
                if (s.rhs == e) return .comparison_rhs;
            }
            if (s.op == .keyword_orelse and s.rhs == e) return .orelse_rhs;
        },
        .@"if" => |s| if (s.then == e or s.@"else" == e) return .branch,
        .@"switch" => |s| for (s.prongs) |prong| {
            if (prong.body == e) return .branch;
        },
        .@"catch" => |s| if (s.rhs == e) return .catch_rhs,
        .@"comptime" => |inner| if (inner == e) return .branch,
        .@"break" => |s| if (s.value == e) return .break_value,
        else => {},
    }
    return null;
}

/// The expected type of the expression `e` (see `expectedIn`)
fn expectedOf(r: *Resolver, a: context.At, e: Body.ExprId) resolve.Error!?Index {
    const b = a.body;
    for (0..b.exprs.len) |i| {
        const id: Body.ExprId = @fromBackingInt(@as(u32, @intCast(i)));
        if (expectedSlotOf(b, id, e)) |slot| return expectedIn(r, a, .{ .expr = id }, slot);
    }
    for (b.bindings, 0..) |binding, i| if (binding.init == e) {
        const id: Body.BindingId = @fromBackingInt(@as(u32, @intCast(i)));
        return expectedIn(r, a, .{ .binding = id }, .binding_init);
    };
    if (b.value == e) return expectedIn(r, a, .body, .body_value);
    return null;
}

/// A slot with no expression at the cursor: the parent whose expected type applies, the slot, and
/// the `At` of the member that holds them. `a` differs from the cursor's member for a container
/// field whose default value is not written yet, since the field node ends at the `=`.
const ExpectedEmpty = struct {
    a: context.At,
    parent: ExpectedParent,
    slot: ExpectedSlot,
    /// Start of the token after the cursor (the end of the file when none): the parse error of the
    /// missing expression is there
    end: u32,
};

/// The empty expression slot at the cursor, found from the previous non-trivia token and its
/// syntax parent, and mapped to the parent expression in the HIR body. Only a position that is
/// empty and followed by the end of an expression (`;`, `,`, or a closing `)`, `}`, `]`) counts.
fn expectedEmptySlot(r: *Resolver, a: context.At, file: FileId, offset: u32) resolve.Error!?ExpectedEmpty {
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const prev = tokenBefore(root, offset) orelse return null;
    const end = emptyEnd(root, offset) orelse return null;
    const path = try root.coveringPath(r.arena, prev.offset);
    const node = path[path.len - 1];
    switch (prev.kind) {
        .equal => return emptyAfterEqual(r, a, file, path, node, end),
        .l_paren, .comma => {
            if (node.kind() != .arg_list or path.len < 2) return null;
            const call = path[path.len - 2];
            const e = exprForNode(a.body, a.node.offset, call) orelse return null;
            switch (a.body.expr(e)) {
                .call, .builtin_call => {
                    return .{ .a = a, .parent = .{ .expr = e }, .slot = .{ .arg = commasBefore(node, offset) }, .end = end };
                },
                else => return null,
            }
        },
        .keyword_return => {
            const e = exprForNode(a.body, a.node.offset, node) orelse return null;
            if (a.body.expr(e) != .@"return" or a.body.expr(e).@"return" != null) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .return_value, .end = end };
        },
        .keyword_else => {
            const if_node = ancestorOf(path, .if_expr) orelse return null;
            const e = exprForNode(a.body, a.node.offset, if_node) orelse return null;
            const s = switch (a.body.expr(e)) {
                .@"if" => |s| s,
                else => return null,
            };
            const els = s.@"else" orelse return null;
            if (a.body.expr(els) != .missing) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .branch, .end = end };
        },
        .keyword_orelse => {
            const e = exprForNode(a.body, a.node.offset, node) orelse return null;
            const s = switch (a.body.expr(e)) {
                .binary => |s| s,
                else => return null,
            };
            if (s.op != .keyword_orelse or a.body.expr(s.rhs) != .missing) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .orelse_rhs, .end = end };
        },
        .keyword_catch => {
            const e = exprForNode(a.body, a.node.offset, node) orelse return null;
            const s = switch (a.body.expr(e)) {
                .@"catch" => |s| s,
                else => return null,
            };
            if (a.body.expr(s.rhs) != .missing) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .catch_rhs, .end = end };
        },
        .equal_equal, .bang_equal, .angle_bracket_left, .angle_bracket_right, .angle_bracket_left_equal, .angle_bracket_right_equal => {
            const e = exprForNode(a.body, a.node.offset, node) orelse return null;
            const s = switch (a.body.expr(e)) {
                .binary => |s| s,
                else => return null,
            };
            if (!isComparison(s.op) or a.body.expr(s.rhs) != .missing) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .comparison_rhs, .end = end };
        },
        .equal_angle_bracket_right => {
            if (node.kind() != .switch_prong) return null;
            const switch_node = ancestorOf(path, .switch_expr) orelse return null;
            const e = exprForNode(a.body, a.node.offset, switch_node) orelse return null;
            const s = switch (a.body.expr(e)) {
                .@"switch" => |s| s,
                else => return null,
            };
            // The prongs of the syntax tree and of the HIR correspond by position
            var index: usize = 0;
            var it = switch_node.children();
            while (it.nextNode()) |child| {
                if (child.offset == node.offset and child.range().end == node.range().end) break;
                if (child.kind() == .switch_prong) index += 1;
            } else return null;
            if (index >= s.prongs.len or a.body.expr(s.prongs[index].body) != .missing) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .branch, .end = end };
        },
        .keyword_comptime => {
            if (node.kind() != .comptime_expr) return null;
            const e = exprForNode(a.body, a.node.offset, node) orelse return null;
            const inner = switch (a.body.expr(e)) {
                .@"comptime" => |inner| inner,
                else => return null,
            };
            if (a.body.expr(inner) != .missing) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .branch, .end = end };
        },
        .keyword_break => return emptyBreakValue(a, path, end),
        .identifier => {
            if (node.kind() != .break_label) return null;
            return emptyBreakValue(a, path, end);
        },
        else => return null,
    }
}

/// The empty value of the `break` whose syntax node contains the cursor
fn emptyBreakValue(a: context.At, path: []const SyntaxNode, end: u32) resolve.Error!?ExpectedEmpty {
    const break_node = ancestorOf(path, .break_expr) orelse return null;
    const e = exprForNode(a.body, a.node.offset, break_node) orelse return null;
    const s = switch (a.body.expr(e)) {
        .@"break" => |s| s,
        else => return null,
    };
    if (s.value != null) return null;
    return .{ .a = a, .parent = .{ .expr = e }, .slot = .break_value, .end = end };
}

/// The empty expression slot after the `=` at the end of `node`
fn emptyAfterEqual(r: *Resolver, a: context.At, file: FileId, path: []const SyntaxNode, node: SyntaxNode, end: u32) resolve.Error!?ExpectedEmpty {
    const b = a.body;
    const base = a.node.offset;
    switch (node.kind()) {
        .var_decl => {
            // The declaration itself: its value is the slot
            if (node.offset == a.node.offset and node.range().end == a.node.range().end) {
                if (b.value != null or b.type_expr == null) return null;
                return .{ .a = a, .parent = .body, .slot = .body_value, .end = end };
            }
            // A local variable (a target of a destructuring declaration has its own rule)
            if (path.len < 2) return null;
            switch (path[path.len - 2].kind()) {
                .block, .comptime_stmt => {},
                else => return null,
            }
            const name = (ast.cast(ast.VarDecl, node) orelse return null).name() orelse return null;
            const start = name.offset - base;
            for (b.bindings, 0..) |binding, i| {
                if (binding.range.start != start or binding.init != null) continue;
                const id: Body.BindingId = @fromBackingInt(@as(u32, @intCast(i)));
                return .{ .a = a, .parent = .{ .binding = id }, .slot = .binding_init, .end = end };
            }
            return null;
        },
        // The cursor may be outside the field node, which ends at the `=`: take the field's Body
        // instead of the one of the enclosing declaration
        .container_field => {
            const item = try itemOfNode(r, file, node) orelse return null;
            const fa = try context.atItem(r, file, item) orelse return null;
            const fb = try r.body(file, item);
            if (fb.value != null or fb.type_expr == null) return null;
            return .{ .a = fa, .parent = .body, .slot = .body_value, .end = end };
        },
        .field_init => {
            const init = ancestorOf(path, .init_expr) orelse return null;
            const e = exprForNode(b, base, init) orelse return null;
            if (b.expr(e) != .init) return null;
            const field = ast.cast(ast.FieldInit, node) orelse return null;
            const name_token = field.name() orelse return null;
            const name = try ast.identNameAlloc(r.arena, name_token.text);
            for (b.expr(e).init.fields) |f| {
                if (f.name == null or !std.mem.eql(u8, f.name.?, name)) continue;
                if (b.expr(f.value) != .missing) return null;
                return .{ .a = a, .parent = .{ .expr = e }, .slot = .{ .init_field = name }, .end = end };
            }
            return null;
        },
        .assign_expr => {
            const e = exprForNode(b, base, node) orelse return null;
            const s = switch (b.expr(e)) {
                .assign => |s| s,
                else => return null,
            };
            if (s.op != .equal or b.expr(s.rhs) != .missing) return null;
            return .{ .a = a, .parent = .{ .expr = e }, .slot = .assign_rhs, .end = end };
        },
        else => return null,
    }
}

/// The expression whose range is exactly the range of `node`
fn exprForNode(b: *const Body, base: u32, node: SyntaxNode) ?Body.ExprId {
    const range = node.range();
    if (range.end <= base) return null;
    const e = b.exprAt(range.end - 1 - base) orelse return null;
    const r = b.range(e);
    if (r.start != range.start - base or r.end != range.end - base) return null;
    return e;
}

/// The innermost node of `path` of the given kind
fn ancestorOf(path: []const SyntaxNode, kind: SyntaxKind) ?SyntaxNode {
    var i = path.len;
    while (i > 0) {
        i -= 1;
        if (path[i].kind() == kind) return path[i];
    }
    return null;
}

/// The number of commas directly inside the argument list `node` before `offset`
fn commasBefore(node: SyntaxNode, offset: u32) usize {
    var n: usize = 0;
    var it = node.children();
    while (it.next()) |child| switch (child) {
        .token => |t| if (t.kind == .comma and t.offset < offset) {
            n += 1;
        },
        .node => {},
    };
    return n;
}

/// The member whose node is `node`: a container field is not the member at the cursor when its
/// default value is not written yet, because its node ends at the `=`
fn itemOfNode(r: *Resolver, file: FileId, node: SyntaxNode) resolve.Error!?u32 {
    const tree = try r.itemTree(file);
    const map = try r.ctx.get(database.syntax.FileAstIdMap, file);
    for (tree.items, 0..) |it, i| {
        const n = map.get(it.ast_id) orelse continue;
        if (n.offset == node.offset and n.range().end == node.range().end) return @intCast(i);
    }
    return null;
}

/// The end of the empty expression slot at the cursor: the start of the next non-trivia token,
/// which must be able to end an expression (`;`, `,`, or a closing `)`, `}`, `]`), or the end of
/// the file. Null when text follows the cursor before such a token.
fn emptyEnd(root: SyntaxNode, offset: u32) ?u32 {
    const end = root.range().end;
    var at = offset;
    while (at < end) {
        const t = root.tokenAtOffset(at) orelse return null;
        switch (t.kind) {
            .whitespace, .line_comment, .doc_comment, .container_doc_comment, .unknown => {},
            else => {
                if (t.offset < at) return null;
                return switch (t.kind) {
                    .semicolon, .comma, .r_paren, .r_brace, .r_bracket => t.offset,
                    else => null,
                };
            },
        }
        at = t.range().end;
    }
    return offset;
}

/// The innermost block labeled `label` that contains the expression `e`
fn labeledBlock(b: *const Body, e: Body.ExprId, label: []const u8) ?Body.ExprId {
    const range = b.range(e);
    var found: ?Body.ExprId = null;
    for (b.exprs, 0..) |x, i| {
        const block = switch (x) {
            .block => |block| block,
            else => continue,
        };
        const l = block.label orelse continue;
        if (!std.mem.eql(u8, l, label)) continue;
        const id: Body.ExprId = @fromBackingInt(@as(u32, @intCast(i)));
        const r = b.range(id);
        if (r.start > range.start or r.end < range.end) continue;
        if (found) |f| if (b.range(f).start > r.start) continue;
        found = id;
    }
    return found;
}

/// The expected type of argument `n` of a call: the type of the called function's parameter. A
/// method call skips self (see `context.callee`); when the member called through a value cannot be
/// resolved, whether it binds self is unknown and there is no expected type
fn argType(r: *Resolver, a: context.At, callee: Body.ExprId, n: usize) resolve.Error!?Index {
    const ip = a.ip;
    const f = switch (ip.key(a.exprType(callee).ty)) {
        .fn_type => |f| f,
        .ptr_type => |p| if (p.size == .one) switch (ip.key(p.child)) {
            .fn_type => |f| f,
            else => return null,
        } else return null,
        else => return null,
    };
    const target = try context.callee(r, a, callee);
    if (target == null and a.body.expr(callee) == .field_access) return null;
    const skip: usize = if (target) |t| @intFromBool(t.bound) else 0;
    return if (n + skip < f.params.len) f.params[n + skip] else null;
}

/// The type of the field `name` in the initializer `init_e`: the field of the initializer's type
/// (`T` for `?T` and `E!T`)
fn initFieldType(r: *Resolver, a: context.At, init_e: Body.ExprId, name: []const u8) resolve.Error!?Index {
    const ip = a.ip;
    var t = if (a.body.expr(init_e).init.ty != null) a.exprType(init_e).ty else a.literalExpected(init_e) orelse return null;
    while (true) switch (ip.key(t)) {
        .optional_type => |c| t = c,
        .error_union_type => |eu| t = eu.payload,
        else => break,
    };
    return eval.fieldType(r, t, name);
}

fn isComparison(op: SyntaxKind) bool {
    return switch (op) {
        .equal_equal, .bang_equal, .angle_bracket_left, .angle_bracket_right, .angle_bracket_left_equal, .angle_bracket_right_equal => true,
        else => false,
    };
}

/// The type of one side of a comparison as the expected type of the other side: a tagged union is
/// compared with its tag (`u == .none`), and an error union only with an error set (`eu ==
/// error.X`, by `==` and `!=`); comptime numbers, enum literals, null, and undefined have no
/// definite type, and types whose values cannot be compared (see `comparable`) have none either
fn comparedType(r: *Resolver, t: Index, op: SyntaxKind) resolve.Error!?Index {
    switch (t) {
        .unknown, .comptime_int_type, .comptime_float_type, .enum_literal_type, .null_type, .undefined_type => return null,
        else => {},
    }
    const ip = r.ctx.db.env.ip;
    switch (ip.key(t)) {
        .container_type => |c| if (c.kind == .@"union") return eval.unionTag(r, t),
        .reified_type => |rt| if (rt.kind == .@"union") return eval.unionTag(r, t),
        .error_union_type => |eu| return if (op == .equal_equal or op == .bang_equal) eu.err else null,
        else => {},
    }
    return if (comparable(ip, t)) t else null;
}

/// Whether values of type `t` can be compared with each other: not slices, arrays, and tuples (or
/// optionals of them), as in the compiler
fn comparable(ip: *InternPool, t: Index) bool {
    return switch (ip.key(t)) {
        .ptr_type => |p| p.size != .slice,
        .array_type, .abstract_array_type, .tuple_type, .anon_struct_type => false,
        .optional_type => |child| comparable(ip, child),
        else => true,
    };
}

/// Whether the structure of the statement at the cursor (the innermost item of a block, file, or
/// container that contains the cursor) can be trusted: error recovery can produce a wrong
/// structure, e.g. after an unclosed call, `const x: u32 = cd` on the next line is recovered as an
/// error node and `u32 = cd`. It cannot be trusted when there is a syntax error inside the
/// statement, the previous item is an error node, or the call or initializer at the cursor is not
/// closed; an error at the start of the statement belongs to the previous statement (a missing
/// `;`), and errors at its end or after it are outside the statement. `slot_end` is set at an empty
/// expression slot: the parse error of the missing expression, between the cursor and the token
/// that follows it, is expected
fn wellFormed(r: *Resolver, file: FileId, offset: u32, slot_end: ?u32) resolve.Error!bool {
    const parse = try r.ctx.get(database.syntax.ParseFile, file);
    const path = try parse.rootNode().coveringPath(r.arena, offset - 1);
    var i = path.len;
    const stmt = while (i > 1) {
        i -= 1;
        switch (path[i - 1].kind()) {
            .block, .source_file, .container_decl => break path[i],
            else => {},
        }
    } else return false;
    if (stmt.kind() == .error_node) return false;
    var siblings = path[i - 1].children();
    var prev: ?SyntaxNode = null;
    while (siblings.nextNode()) |n| {
        if (n.offset == stmt.offset and n.green == stmt.green) break;
        prev = n;
    }
    if (prev) |p| if (p.kind() == .error_node) return false;
    const range = stmt.range();
    for (parse.errors) |err| {
        if (err.offset <= range.start or err.offset >= range.end) continue;
        if (slot_end) |end| if (err.offset >= offset and err.offset <= end) continue;
        return false;
    }
    for (path[i..]) |n| switch (n.kind()) {
        .arg_list => if (n.childToken(.r_paren) == null) return false,
        .init_list => if (n.childToken(.r_brace) == null) return false,
        else => {},
    };
    return true;
}

/// Whether a candidate of type `have` can be a value of the expected type `want`, counting only
/// what can be decided exactly: the same type; `T` when `?T` or `E!T` is expected; `*T` as
/// `*const T` and `[]T` as `[]const T`, with the compiler's rules for the other pointer attributes
/// (see `ptrAttrsCoerce`); functions whose return value fits, and function pointers whose return
/// value fits when the candidate is inserted as a call (`called`; a function pointer never
/// coerces to what it returns). Other conversions (integer widening, comptime_int, and so on) do
/// not count
fn fits(ip: *InternPool, want: Index, have: Index, called: bool) bool {
    if (coerces(ip, want, have)) return true;
    const f = switch (ip.key(have)) {
        .fn_type => |f| f,
        .ptr_type => |p| if (called and p.size == .one) switch (ip.key(p.child)) {
            .fn_type => |f| f,
            else => return false,
        } else return false,
        else => return false,
    };
    return coerces(ip, want, f.ret);
}

fn coerces(ip: *InternPool, want: Index, have: Index) bool {
    if (have == .unknown) return false;
    if (value.eqlTypes(ip, want, have) orelse false) return true;
    switch (ip.key(want)) {
        // `null` as any optional
        .optional_type => |child| return have == .null_type or coerces(ip, child, have),
        .error_union_type => |eu| {
            if (coerces(ip, eu.payload, have)) return true;
            // An error set that fits in `E`, and `E'!T` whose error set fits in `E`
            if (isErrorSet(ip, have)) return errorSetFits(ip, eu.err, have);
            const h = switch (ip.key(have)) {
                .error_union_type => |h| h,
                else => return false,
            };
            return errorSetFits(ip, eu.err, h.err) and (value.eqlTypes(ip, eu.payload, h.payload) orelse false);
        },
        .ptr_type => |w| {
            const h = switch (ip.key(have)) {
                .ptr_type => |h| h,
                // A function as a pointer to it
                .fn_type => return w.size == .one and (value.eqlTypes(ip, w.child, have) orelse false),
                else => return false,
            };
            if (h.size == .one and (w.size == .slice or w.size == .many)) {
                // A pointer to an array as a slice or a many-item pointer (`*const [5:0]u8` as
                // `[]const u8`)
                const array = switch (ip.key(h.child)) {
                    .array_type => |array| array,
                    else => return false,
                };
                if (h.is_const and !w.is_const) return false;
                if (w.sentinel) |s| if (array.sentinel != s) return false;
                return ptrAttrsCoerce(ip, w, h) and (value.eqlTypes(ip, w.child, array.child) orelse false);
            }
            if (w.size != h.size or (w.size != .one and w.size != .slice)) return false;
            if (!w.is_const or h.is_const or !std.meta.eql(w.sentinel, h.sentinel)) return false;
            return ptrAttrsCoerce(ip, w, h) and (value.eqlTypes(ip, w.child, h.child) orelse false);
        },
        else => return false,
    }
}

/// Whether the attributes of the pointer `h` allow it to coerce to the pointer `w` (the
/// compiler's `coerceInMemoryAllowedPtrs`): the alignment may only decrease, `volatile` and
/// `allowzero` may be added but not removed, and the address space and the bit range must be
/// the same. An alignment that cannot be computed does not count.
fn ptrAttrsCoerce(ip: *InternPool, w: InternPool.PtrType, h: InternPool.PtrType) bool {
    const a = w.attrs;
    const b = h.attrs;
    if ((b.is_volatile and !a.is_volatile) or (b.is_allowzero and !a.is_allowzero)) return false;
    if (a.address_space == null or b.address_space == null or a.address_space.? != b.address_space.?) return false;
    if (a.host_size != b.host_size or a.bit_offset != b.bit_offset) return false;
    if (a.alignment == .natural and b.alignment == .natural) return true;
    const want_align = ptrAlignment(ip, w) orelse return false;
    const have_align = ptrAlignment(ip, h) orelse return false;
    return have_align >= want_align;
}

/// Alignment in bytes of the address of a pointer: the explicit one, or that of its child; null
/// when not known
fn ptrAlignment(ip: *InternPool, p: InternPool.PtrType) ?u64 {
    if (p.attrs.alignment != .natural) return p.attrs.alignment.bytes();
    return (value.typeLayout(ip, p.child) orelse return null).alignment;
}

fn isErrorSet(ip: *InternPool, t: Index) bool {
    return t == .anyerror_type or switch (ip.key(t)) {
        .error_set_type, .inferred_error_set => true,
        else => false,
    };
}

/// Whether every error of the error set `have` is in the error set `want`: always for `anyerror`
/// and for an inferred error set (the one of the function being written, which takes in the
/// errors returned to it); for a written set, when `have` is a written set with no other names
fn errorSetFits(ip: *InternPool, want: Index, have: Index) bool {
    if (want == .anyerror_type) return isErrorSet(ip, have);
    switch (ip.key(want)) {
        .inferred_error_set => return isErrorSet(ip, have),
        .error_set_type => |want_set| {
            const own = switch (ip.key(have)) {
                .error_set_type => |own| own.names,
                else => return false,
            };
            for (own) |name| {
                for (want_set.names) |n| {
                    if (std.mem.eql(u8, n, name)) break;
                } else return false;
            }
            return true;
        },
        else => return false,
    }
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn identEnd(text: []const u8, offset: u32) u32 {
    var i = offset;
    while (i < text.len and isIdentChar(text[i])) i += 1;
    return i;
}

/// Whether the cursor is in a comment, inside a string or character literal, or inside a quoted
/// identifier (`@"..."`, also unterminated), judged by the token containing the character before
/// the cursor
fn commentOrString(r: *Resolver, file: FileId, offset: u32) resolve.Error!enum { none, comment, string, quoted } {
    if (offset == 0) return .none;
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const t = root.tokenAtOffset(offset - 1) orelse return .none;
    return switch (t.kind) {
        .line_comment, .doc_comment, .container_doc_comment => .comment,
        // A cursor after the closing quote is already outside the literal
        .string_literal, .char_literal => if (offset < t.offset + t.text.len) .string else .none,
        .identifier => if (std.mem.startsWith(u8, t.text, "@\"") and offset < t.offset + t.text.len) .quoted else .none,
        .multiline_string_literal_line => .string,
        // Unterminated string or quoted identifier
        .invalid => if (std.mem.startsWith(u8, t.text, "@\"")) .quoted else if (t.text.len > 0 and (t.text[0] == '"' or t.text[0] == '\'')) .string else .none,
        else => .none,
    };
}

/// Inside a quoted identifier (`@"my v|"`, also unterminated) at a reference (a name, the member
/// name of a field access, an enum literal, an error name): the candidates at the same position
/// with no name typed yet (the client filters them), replacing the quoted text (up to the closing
/// quote when there is one) and filtered by their quoted spellings. Error names are filtered by
/// the decoded text inside the quotes, keeping the spelling typed so far. No candidates at other
/// names (declarations, labels, and so on), and no builtins: `@"@sizeOf"` is a name
fn quotedName(r: *Resolver, file: FileId, offset: u32, cursor_owner: *imports.Owner) resolve.Error!Visible {
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const tok = root.tokenAtOffset(offset - 1) orelse return .{ .context = .ignored };
    switch (tokenParent(root, tok.offset)) {
        .name_ref, .field_access, .enum_literal, .error_value => {},
        else => return .{ .context = .ignored },
    }
    var visible = try completeVisible(r, file, tok.offset, cursor_owner, false);
    const end: u32 = if (tok.kind == .identifier) @intCast(tok.offset + tok.text.len) else offset;
    const text = (try r.ctx.get(database.syntax.SourceText, file)).text;
    const typed = if (visible.context == .error_name) (try escapedPrefix(r.arena, text, tok, offset)) else null;
    const items = try r.arena.dupe(Item, visible.items);
    for (items) |*it| {
        it.replace = .{ .start = tok.offset, .end = end };
        it.filter = if (typed) |t|
            try quotedErrorFilter(r.arena, it.label, t)
        else if (std.mem.startsWith(u8, it.label, "@\""))
            it.label
        else
            try std.fmt.allocPrint(r.arena, "@\"{s}\"", .{it.label});
    }
    visible.items = items;
    // Suppress keywords, primitives, and keyword snippets inside a quoted identifier while keeping
    // `pos` for call-snippet position checks
    visible.quoted = true;
    visible.syntax = .{};
    // The expression at the cursor is the quoted name itself
    if (visible.at) |*a| a.rel = offset - a.node.offset;
    return visible;
}

/// The name of a completion label formatted by `std.zig.fmtId`: escaped names are `@"..."`
fn decodedLabel(arena: Allocator, label: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, label, "@\"")) return label;
    return std.zig.string_literal.parseAlloc(arena, label[1..]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return label,
    };
}

/// The filter text of an error name inside `error.@"..."`: the spelling typed so far and the rest
/// of the candidate's decoded name, so the client filters by the decoded prefix while keeping the
/// quotes and escapes as typed. Names that do not match keep their quoted spelling.
fn quotedErrorFilter(arena: Allocator, label: []const u8, typed: EscapedPrefix) Allocator.Error![]const u8 {
    const name = try decodedLabel(arena, label);
    if (std.ascii.startsWithIgnoreCase(name, typed.prefix)) {
        return completionFilter(arena, typed.raw, typed.prefix, typed.closed, name);
    }
    return if (std.mem.startsWith(u8, label, "@\"")) label else std.fmt.allocPrint(arena, "@\"{s}\"", .{label});
}

/// Error names after `error.`: when the expected type is an error set (or error union), lists its
/// members; otherwise lists the error names that appear in this file (in error set definitions and
/// `error.X`, except the one at the cursor: an unfinished `error.` picks up the name on the next
/// line)
fn errorNames(r: *Resolver, out: *Collector, file: FileId, offset: u32, item: u32, e: Body.ExprId) resolve.Error!void {
    const ip = r.ctx.db.env.ip;
    if (try context.atSeeded(r, file, offset, true)) |a| if (a.literalExpected(e)) |want| {
        const set = switch (ip.key(want)) {
            .error_union_type => |eu| eu.err,
            else => want,
        };
        if (try queries.errorSetOf(r, set)) |es| {
            for (es.sorted) |i| try out.add(.{ .label = es.names[i], .kind = .error_name });
            return;
        }
    };
    const tree = try r.itemTree(file);
    for (0..tree.items.len) |i| {
        const b = try r.body(file, @intCast(i));
        for (b.exprs, 0..) |x, xi| switch (x) {
            .error_set => |names| for (names) |name| try out.add(.{ .label = name, .kind = .error_name }),
            .error_value => |name| if (i != item or xi != @backingInt(e)) try out.add(.{ .label = name, .kind = .error_name }),
            else => {},
        };
    }
}

/// Position of the `@` when the cursor is in `@` or `@name` (excluding identifiers of the form
/// `@"..."`)
fn builtinStart(text: []const u8, offset: u32) ?u32 {
    var i = offset;
    while (i > 0 and isIdentChar(text[i - 1])) i -= 1;
    if (i == 0 or text[i - 1] != '@') return null;
    return i - 1;
}

/// The last token before `offset`, skipping whitespace, is a single `.` (not `..` or `...`, after
/// which an expression follows)
fn afterDot(text: []const u8, offset: u32) bool {
    var i = offset;
    while (i > 0 and std.ascii.isWhitespace(text[i - 1])) i -= 1;
    return i > 0 and text[i - 1] == '.' and (i == 1 or text[i - 2] != '.');
}

/// Start of the string content when the cursor is in the string argument of an `@import` call
/// (the string may be unterminated; escaped quotes do not end it). The call is found through the
/// syntax tree, so it and the string may span lines.
fn importString(arena: Allocator, root: SyntaxNode, offset: u32) Allocator.Error!?u32 {
    if (offset == 0) return null;
    const tok = root.tokenAtOffset(offset - 1) orelse return null;
    switch (tok.kind) {
        // A cursor after the closing quote is outside the string
        .string_literal => if (offset >= tok.offset + tok.text.len) return null,
        .invalid => if (tok.text.len == 0 or tok.text[0] != '"') return null,
        else => return null,
    }
    const path = try root.coveringPath(arena, @intCast(tok.offset));
    // The string is a direct argument: `builtin_call` > `arg_list` > `literal` (or `error_node`
    // when the string is unterminated)
    if (path.len < 3) return null;
    const call = ast.cast(ast.BuiltinCall, path[path.len - 3]) orelse return null;
    const name = call.name() orelse return null;
    if (!std.mem.eql(u8, name.text, "@import")) return null;
    if (path[path.len - 2].kind() != .arg_list) return null;
    return @intCast(tok.offset + 1);
}

/// End of the content of the string literal holding `offset`: its closing quote, or `offset` when
/// the string is not closed in the line
fn stringContentEnd(text: []const u8, offset: u32) u32 {
    var i = offset;
    while (i < text.len and text[i] != '\n') : (i += 1) switch (text[i]) {
        '"' => return i,
        '\\' => i += 1,
        else => {},
    };
    return offset;
}

/// The keyword when the cursor is at the label position after `break :` / `continue :`
fn labelKeyword(text: []const u8, offset: u32) ?enum { @"break", @"continue" } {
    var i = offset;
    while (i > 0 and isIdentChar(text[i - 1])) i -= 1;
    while (i > 0 and (text[i - 1] == ' ' or text[i - 1] == '\t')) i -= 1;
    if (i == 0 or text[i - 1] != ':') return null;
    i -= 1;
    while (i > 0 and (text[i - 1] == ' ' or text[i - 1] == '\t')) i -= 1;
    const end = i;
    while (i > 0 and isIdentChar(text[i - 1])) i -= 1;
    const word = text[i..end];
    if (std.mem.eql(u8, word, "break")) return .@"break";
    if (std.mem.eql(u8, word, "continue")) return .@"continue";
    return null;
}

/// Module names in `@import("...` (std, builtin, root, and the modules imported by each module
/// the file belongs to), and `.zig` / `.zon` files and subdirectories under the relative path.
/// Completion items are full paths from the start of the string.
fn importPaths(r: *Resolver, out: *Collector, file: FileId, typed: []const u8, range: Item.Range) resolve.Error!void {
    if (std.mem.lastIndexOfScalar(u8, typed, '/') == null) {
        for ([_][]const u8{ "std", "builtin", "root" }) |m| try out.add(.{ .label = m, .kind = .module, .replace = range });
        if (try r.ctx.get(ModuleGraph.Input, {})) |graph| {
            for (try graph.importNames(r.arena, file)) |name| try out.add(.{ .label = name, .kind = .module, .replace = range });
        }
    }
    try listPaths(r, out, file, typed, range, .import);
}

/// Inside a path string of `build.zig.zon` (the string holding the character before the cursor):
/// an element of `.paths` lists files and directories, and the `.path` of a dependency lists only
/// directories. Completion items are full paths from the start of the string
fn manifestPaths(r: *Resolver, out: *Collector, file: FileId, text: []const u8, offset: u32) resolve.Error!void {
    const root = (try r.ctx.get(database.syntax.ParseFile, file)).rootNode();
    const tok = root.tokenAtOffset(offset - 1) orelse return;
    const kind = try manifest.pathKind(r, file, tok) orelse return;
    const start = tok.offset + 1;
    if (offset < start) return;
    try listPaths(r, out, file, text[start..offset], .{ .start = start, .end = stringContentEnd(text, offset) }, switch (kind) {
        .included => .any,
        .dependency => .directories,
    });
}

const PathFilter = enum {
    /// `.zig` / `.zon` files and directories; directories end with `/`, so typing continues with a
    /// path inside them
    import,
    /// Any files and directories
    any,
    /// Directories only
    directories,
};

/// The entries of the directory named by the part of `typed` (the string content as written, with
/// escapes) before its last `/`, relative to the directory of `file` (excluding entries that start
/// with `.`, the build output `zig-out`, and the fetched packages `zig-pkg`). Completion items are
/// full paths from the start of the string: the directory as written, followed by the entry name
/// escaped for a string literal
fn listPaths(r: *Resolver, out: *Collector, file: FileId, typed: []const u8, range: Item.Range, filter: PathFilter) resolve.Error!void {
    const vfs = r.ctx.db.env.vfs;
    const prefix = if (std.mem.lastIndexOfScalar(u8, typed, '/')) |s| typed[0 .. s + 1] else "";
    const quoted = try std.fmt.allocPrint(r.arena, "\"{s}\"", .{prefix});
    const dir_name = std.zig.string_literal.parseAlloc(r.arena, quoted) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return,
    };
    const base = std.fs.path.dirname(vfs.path(file)) orelse return;
    const dir_path = try std.fs.path.join(r.arena, &.{ base, dir_name });
    var dir = std.Io.Dir.cwd().openDir(vfs.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(vfs.io);
    var it = dir.iterate();
    while (it.next(vfs.io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.' or std.mem.eql(u8, entry.name, "zig-out") or std.mem.eql(u8, entry.name, "zig-pkg")) continue;
        switch (entry.kind) {
            .directory => {
                const slash = if (filter == .import) "/" else "";
                try out.add(.{ .label = try std.fmt.allocPrint(r.arena, "{s}{f}{s}", .{ prefix, std.zig.fmtString(entry.name), slash }), .kind = .folder, .replace = range });
            },
            .file => if (filter == .any or (filter == .import and
                (std.mem.endsWith(u8, entry.name, ".zig") or std.mem.endsWith(u8, entry.name, ".zon"))))
            {
                try out.add(.{ .label = try std.fmt.allocPrint(r.arena, "{s}{f}", .{ prefix, std.zig.fmtString(entry.name) }), .kind = .file, .replace = range });
            },
            else => {},
        }
    }
}

/// The initializer that has the enum literal `e` as an element (without a field name)
fn initOf(b: *const Body, e: Body.ExprId) ?Body.ExprId {
    for (b.exprs, 0..) |x, i| switch (x) {
        .init => |init| for (init.fields) |f| if (f.name == null and f.value == e) return @fromBackingInt(@as(u32, @intCast(i))),
        else => {},
    };
    return null;
}

/// The type whose fields an initializer of type `ty` names (`T` for `?T`): a struct or union,
/// also a constructed one (`@Struct`, `@Union`); null for the other types, whose initializers list
/// elements (arrays, slices, tuples)
fn fieldsType(ip: *InternPool, ty: Index) ?Index {
    const t = switch (ip.key(ty)) {
        .optional_type => |c| c,
        else => ty,
    };
    return switch (ip.key(t)) {
        .container_type => |c| if (c.kind.isStruct() or c.kind == .@"union") t else null,
        .reified_type => |rt| if (rt.kind != .@"enum") t else null,
        else => null,
    };
}

/// Whether the struct or union `t` (see `fieldsType`) is a union
fn isUnion(ip: *InternPool, t: Index) bool {
    return switch (ip.key(t)) {
        .container_type => |c| c.kind == .@"union",
        .reified_type => |rt| rt.kind == .@"union",
        else => false,
    };
}

/// Whether `fields` assigns at least one field name (the element at the cursor may be unnamed)
fn hasFieldName(fields: []const Body.FieldInit) bool {
    for (fields) |f| if (f.name != null) return true;
    return false;
}

/// Fields of the struct or union `t` (see `fieldsType`) that `given` does not assign. A union
/// initializer takes exactly one field, so a union offers none once the initializer names one
/// (`named`)
fn initFields(r: *Resolver, out: *Collector, t: Index, given: []const Body.FieldInit, named: bool) resolve.Error!void {
    const ip = r.ctx.db.env.ip;
    if (named and isUnion(ip, t)) return;
    if (ip.key(t) == .reified_type) {
        outer: for (try eval.fieldNames(r, t), 0..) |f, i| {
            for (given) |g| if (g.name) |n| if (std.mem.eql(u8, n, f.name)) continue :outer;
            const text = try reifiedFieldText(r, ip.key(t).reified_type, i, f.ty);
            try out.add(.{ .label = f.name, .kind = .field, .detail = text.detail, .type_annotation = text.annotation });
        }
        return;
    }
    const ns = try queries.namespaceOfType(r, t) orelse return;
    const tree = try r.itemTree(ns.file);
    outer: for (tree.containerMembers(ns.container)) |m| {
        const it = tree.items[m];
        if (it.kind != .field) continue;
        const name = it.name orelse continue;
        for (given) |g| if (g.name) |n| if (std.mem.eql(u8, n, name)) continue :outer;
        const fty = (try r.ctx.get(queries.DeclType, .{ .owner = .{ .file = ns.file, .item = it.ast_id }, .inst = queries.instOfType(ip, t) })).ty;
        const text = try sourceFieldText(r, fty, ns.file, m);
        try out.add(.{ .label = name, .kind = .field, .doc = it.doc, .detail = text.detail, .type_annotation = text.annotation });
    }
}

/// Members after `ns.`; non-pub declarations are accessible within the same file
fn members(r: *Resolver, out: *Collector, ns: Namespace, same_file: bool) resolve.Error!void {
    const tree = try r.itemTree(ns.file);
    if (ns.container >= tree.containers.len) return;
    try decls(r, out, ns.file, tree, ns.container, same_file, 0);
    const kind = tree.containers[ns.container].kind;
    // Enum members in the same file (those of other files come from `decls`); accessing a field
    // on the type of a tagged union yields the tag of the field (`Value.null_val`), which can
    // be coerced to the union
    const fields = (same_file and kind == .@"enum") or
        (kind == .@"union" and try eval.unionTag(r, try queries.containerType(r, ns, null)) != null);
    if (!fields) return;
    for (tree.containerMembers(ns.container)) |m| {
        const it = tree.items[m];
        if (it.kind == .field) if (it.name) |name| try out.add(.{ .label = name, .kind = .enum_member, .doc = it.doc });
    }
}

// ── keyword ──

/// Source weight of keywords (see `rank`): the same as snippets
const keyword_weight = snippet_weight;

const MemberKeyword = struct {
    name: []const u8,
    /// Cannot follow `pub`
    no_pub: bool = false,
    /// Cannot have a doc comment
    no_doc: bool = false,
};

/// Keywords that start a container member
const member_keywords = [_]MemberKeyword{
    .{ .name = "pub", .no_pub = true },
    .{ .name = "const" },
    .{ .name = "var" },
    .{ .name = "fn" },
    .{ .name = "test", .no_pub = true, .no_doc = true },
    .{ .name = "comptime", .no_pub = true, .no_doc = true },
    .{ .name = "extern" },
    .{ .name = "export" },
    .{ .name = "inline" },
    .{ .name = "noinline" },
    .{ .name = "threadlocal" },
};

/// Keywords that start a statement, besides those that leave it (see `Jumps`)
const statement_keywords = [_][]const u8{ "const", "var", "if", "for", "while", "switch", "defer", "errdefer", "try", "comptime", "inline", "unreachable" };

/// Keywords that start an expression, besides those that leave it (see `Jumps`)
const expression_keywords = [_][]const u8{ "if", "switch", "for", "while", "inline", "try", "comptime", "unreachable", "struct", "enum", "union", "opaque", "error", "fn", "packed", "extern" };

/// Keywords that start a type expression (the `PrimaryTypeExpr` of the grammar, without the
/// labeled loops)
const type_keywords = [_][]const u8{ "struct", "enum", "union", "opaque", "error", "fn", "packed", "extern", "comptime", "if", "switch" };

/// The `return`, `break` and `continue` that are allowed at a position
const Jumps = struct {
    /// In the body of a function or test
    @"return": bool = false,
    /// In a loop or a labeled block or switch
    @"break": bool = false,
    /// In a loop or a labeled switch
    @"continue": bool = false,
};

/// Stands for the word at the cursor when the member is parsed again (see `syntaxAt`)
const keyword_placeholder = "__zig_analyzer_keyword";

/// Syntactic classification of the word at the cursor inside a member (see `syntaxAt`):
/// determines whether names in scope are valid and which keywords apply, parsing the member at
/// most once
const SyntaxAt = struct {
    /// Names in scope (locals, container declarations, member paths, and auto-imports) are valid
    /// at this position
    scope: bool = false,
    keywords: Keywords = .none,
    /// The word ends a `var_decl` initializer, `return` expression, or assignment right-hand side
    /// whose owning declaration or statement has no `;`
    expression_end_missing_semicolon: bool = false,
    /// The next non-trivia token is `(` or a `{` other than the body of an enclosing `fn_decl`
    /// whose return type ends at the cursor
    followed_by_brace_or_paren: bool = false,

    const Keywords = union(enum) {
        none,
        member,
        statement: Jumps,
        expression: Jumps,
        type,
        ptr_type: PtrAttrs,
        param: struct { fn_type: bool, has_colon: bool, has_any: bool },
        switch_else,
    };

    const PtrAttrs = struct {
        @"const": bool,
        @"volatile": bool,
        @"allowzero": bool,
        @"align": bool,
        @"addrspace": bool,
    };
};

/// Classifies the word at `pos` inside the member `item` (`node`), deciding whether names in scope
/// are valid and which keywords the syntax admits.
///
/// Error recovery leaves an empty or keyword word out of the syntax tree, so the member at the
/// cursor is parsed again with a name in place of the word, and the position is that of the name
fn syntaxAt(r: *Resolver, file: FileId, text: []const u8, root: SyntaxNode, item: u32, node: SyntaxNode, pos: Position) resolve.Error!SyntaxAt {
    if (!imports.isZigSource(r.ctx.db.env.vfs.path(file))) return .{};
    // The word starts inside a token (the digits after the `.` of `1.5`, between the characters
    // of `=>`), or the cursor is inside or at the end of a number
    if (pos.prev) |p| if (p.range().end > pos.start) return .{};
    if (pos.start < pos.cursor and std.ascii.isDigit(text[pos.start])) return .{};
    if (pos.kind == .member) {
        const next = nextTokenKind(root, pos.end);
        // `name: T`: already the name of a named container field
        if (next == .colon) return .{};
        const container = pos.node.?;
        const keywords: SyntaxAt.Keywords = if (next == .equal or betweenFields(container, pos.start, pos.end)) .none else .member;
        // A bare identifier at member position is a type expression only for a tuple field of a
        // `struct` (not a file, enum, union, opaque, or a struct with named fields)
        const tuple_field = !pos.after_pub and !pos.doc and isTupleStruct(container);
        return .{ .scope = tuple_field, .keywords = keywords };
    }
    if (pos.after_pub or pos.doc) return .{};
    // Right after the closing quote of an escaped identifier (`@"name"|`), classify the escaped
    // identifier itself (never a keyword)
    const closed_escaped = pos.start == pos.end and if (pos.prev) |p|
        p.kind == .identifier and p.range().end == pos.start and std.mem.startsWith(u8, p.text, "@\"")
    else
        false;
    const word_start = if (closed_escaped) pos.prev.?.offset else pos.start;
    const word_end = pos.end;
    const member = node.range();
    if (word_start < member.start) return .{};
    const fragment = try std.mem.concat(r.arena, u8, &.{
        text[member.start..word_start],
        keyword_placeholder,
        if (word_end < member.end) text[word_end..member.end] else "",
    });
    const parse = try Parse.createIn(r.arena, fragment, .zig, try r.ctx.get(database.syntax.SyntaxDialect, {}));
    defer parse.destroy();
    const reparsed = parse.rootNode();
    const at = word_start - member.start;
    const token = reparsed.tokenAtOffset(at) orelse return .{};
    if (token.kind != .identifier or token.offset != at or !std.mem.eql(u8, token.text, keyword_placeholder)) return .{};
    // Inside the name, so that a node ending right before it is not taken
    const path = try reparsed.coveringPath(r.arena, at + 1);
    if (path.len < 2) return .{};
    const last = path[path.len - 1];
    if (last.kind() != .name_ref) {
        return switch (last.kind()) {
            // Decltest (`test Foo {}`): references a declaration in the enclosing container
            .test_decl => .{ .scope = true },
            // Inline assembly output variable (`[out] "=r" (val)`): after `(` (not `[out]`)
            .asm_output => .{ .scope = if (last.childToken(.l_paren)) |lp| lp.offset < at else false },
            else => .{},
        };
    }
    const name = last;
    const parent = path[path.len - 2];
    const tree = try r.itemTree(file);
    const jumps = jumpsAt(path, switch (tree.items[item].kind) {
        .@"fn", .@"test" => true,
        else => false,
    });
    var result: SyntaxAt = if (pos.kind == .statement)
        .{ .scope = true, .keywords = .{ .statement = jumps } }
    else switch (parent.kind()) {
        .optional_type, .error_union_type => .{ .scope = true, .keywords = .type },
        // The child type is the last node; an array length or a sentinel is an expression
        .array_type, .ptr_type, .slice_type => if (lastChildNode(parent).?.offset != name.offset)
            .{ .scope = true, .keywords = .{ .expression = jumps } }
        else if (parent.kind() == .array_type)
            .{ .scope = true, .keywords = .type }
        else
            .{ .scope = true, .keywords = .{ .ptr_type = .{
                .@"const" = parent.childToken(.keyword_const) == null,
                .@"volatile" = parent.childToken(.keyword_volatile) == null,
                .@"allowzero" = parent.childToken(.keyword_allowzero) == null,
                .@"align" = parent.childNode(.align_clause) == null,
                .@"addrspace" = parent.childNode(.addrspace_clause) == null,
            } } },
        .var_decl => blk: {
            const before = tokensBefore(parent, name);
            if (before.equal) break :blk .{ .scope = true, .keywords = .{ .expression = jumps } };
            if (before.colon) break :blk .{ .scope = true, .keywords = .type };
            break :blk .{};
        },
        // `name: T = value`; a container field without `:` or `=` is a bare enum/union member or a
        // tuple field (only in a `struct` without named fields)
        .container_field => blk: {
            const before = tokensBefore(parent, name);
            if (before.equal) break :blk .{ .scope = true, .keywords = .{ .expression = jumps } };
            if (before.colon) break :blk .{ .scope = true, .keywords = .type };
            // A bare container field outside the reparsed member (such as `pub const x |` whose
            // placeholder spilled past the `var_decl`) is not a field at all
            if (path.len == 3 and node.kind() != .container_field) break :blk .{};
            // After a declaration modifier, only a declaration or type keyword follows, not a tuple
            // field
            if (pos.prev) |p| switch (p.kind) {
                .keyword_pub, .keyword_extern, .keyword_export, .keyword_inline, .keyword_noinline, .keyword_threadlocal => break :blk .{},
                else => {},
            };
            const container_node: ?SyntaxNode = if (path.len >= 3 and path[path.len - 3].kind() == .container_decl)
                path[path.len - 3]
            else
                try r.containerNode(.{ .file = file, .container = tree.items[item].container });
            break :blk .{ .scope = if (container_node) |cn| isTupleStruct(cn) else false };
        },
        .param => blk: {
            const before = tokensBefore(parent, name);
            // A parameter of a function type (or an `extern fn` declaration) may have no name
            const fn_decl: ?SyntaxNode = if (path.len >= 5 and path[path.len - 5].kind() == .fn_decl) path[path.len - 5] else null;
            const fn_type = fn_decl == null;
            const is_extern = if (fn_decl) |fd| fd.childToken(.keyword_extern) != null else false;
            const scope = before.colon or fn_type or is_extern;
            const has_keywords = before.colon or !before.any;
            break :blk .{
                .scope = scope,
                .keywords = if (has_keywords) .{ .param = .{ .fn_type = fn_type, .has_colon = before.colon, .has_any = before.any } } else .none,
            };
        },
        // The return type
        .fn_proto => .{ .scope = true, .keywords = .type },
        // The tag type of an enum or union
        .container_decl => .{ .scope = true, .keywords = .type },
        // `else` is the only item of its case
        .switch_case => .{
            .scope = true,
            .keywords = if (!tokensBefore(parent, name).any and lastChildNode(parent).?.offset == name.offset and parent.childToken(.comma) == null)
                .switch_else
            else
                .none,
        },
        .test_decl, .error_node => .{},
        else => .{ .scope = true, .keywords = .{ .expression = jumps } },
    };
    result.expression_end_missing_semicolon = expressionEndMissingSemicolon(path);
    result.followed_by_brace_or_paren = switch (nextTokenKind(root, pos.end) orelse .eof) {
        .l_paren => true,
        .l_brace => !isFnDeclReturnTypeEnd(path),
        else => false,
    };
    if (closed_escaped) result.keywords = .none;
    return result;
}

/// Whether the last node in `path` ends a `var_decl` initializer, `return` expression, or
/// assignment right-hand side whose owning declaration or statement has no `;`
fn expressionEndMissingSemicolon(path: []const SyntaxNode) bool {
    if (path.len < 2) return false;
    const name = path[path.len - 1];
    const parent = path[path.len - 2];
    if ((lastChildNode(parent) orelse return false).offset != name.offset) return false;
    return switch (parent.kind()) {
        .var_decl => tokensBefore(parent, name).equal and parent.childToken(.semicolon) == null,
        .return_expr => path.len >= 3 and statementEndMissingSemicolon(path, path.len - 2),
        .assign_expr => tokensBefore(parent, name).equal and path.len >= 3 and statementEndMissingSemicolon(path, path.len - 2),
        else => false,
    };
}

/// Whether the expression at `path[index]` ends a statement whose `;` is missing. In an unbraced
/// control-flow body, an `else` takes the place of the semicolon.
fn statementEndMissingSemicolon(path: []const SyntaxNode, index: usize) bool {
    const expr = path[index];
    const stmt = path[index - 1];
    return switch (stmt.kind()) {
        .expr_stmt, .comptime_stmt, .defer_stmt, .errdefer_stmt, .nosuspend_stmt, .suspend_stmt => stmt.childToken(.semicolon) == null,
        .if_expr, .while_expr, .for_expr => isControlBody(stmt, expr) and controlEndMissingSemicolon(path, index - 1, expr.range().end),
        .comptime_expr => controlEndMissingSemicolon(path, index - 1, expr.range().end),
        .else_clause => blk: {
            if (index < 2) break :blk false;
            const control = path[index - 2];
            break :blk switch (control.kind()) {
                .if_expr, .while_expr, .for_expr => controlEndMissingSemicolon(path, index - 2, expr.range().end),
                else => false,
            };
        },
        else => false,
    };
}

/// Whether `child` is the unbraced body of `control`, rather than its condition or inputs
fn isControlBody(control: SyntaxNode, child: SyntaxNode) bool {
    return switch (control.kind()) {
        .if_expr, .while_expr => if (control.childToken(.r_paren)) |rp| child.offset > rp.offset else false,
        .for_expr => if (control.childNode(.for_inputs)) |inputs| child.offset >= inputs.range().end else false,
        else => false,
    };
}

/// Whether the control-flow or `comptime` node at `path[index]` is inside a statement or
/// declaration that ends at `expression_end` and whose `;` is missing, walking out through nested
/// control-flow bodies, `else` branches, `comptime` expressions, assignments, and `return` operands
fn controlEndMissingSemicolon(path: []const SyntaxNode, index: usize, expression_end: u32) bool {
    var i = index;
    while (i > 0) {
        const node = path[i];
        if (node.childToken(.semicolon) != null) return false;
        if (node.childNode(.else_clause)) |else_clause| {
            if (else_clause.range().start >= expression_end) return false;
        }
        if (node.range().end != expression_end) return false;
        const child = node;
        const parent = path[i - 1];
        switch (parent.kind()) {
            .block => return true,
            .expr_stmt, .comptime_stmt, .defer_stmt, .errdefer_stmt, .nosuspend_stmt, .suspend_stmt => return parent.childToken(.semicolon) == null,
            .if_expr, .while_expr, .for_expr => {
                if (!isControlBody(parent, child)) return false;
                i -= 1;
            },
            .else_clause => {
                if (i < 2) return false;
                switch (path[i - 2].kind()) {
                    .if_expr, .while_expr, .for_expr => i -= 2,
                    else => return false,
                }
            },
            .comptime_expr, .assign_expr, .return_expr => i -= 1,
            .var_decl => return parent.childToken(.semicolon) == null,
            else => return false,
        }
    }
    return false;
}

/// Whether the last node in `path` ends the return type of an `fn_decl` that already has a body
fn isFnDeclReturnTypeEnd(path: []const SyntaxNode) bool {
    var i = path.len - 1;
    while (i > 0) {
        const p = path[i - 1];
        if ((lastChildNode(p) orelse return false).offset != path[i].offset) return false;
        switch (p.kind()) {
            .optional_type, .error_union_type, .ptr_type, .slice_type, .array_type => i -= 1,
            .fn_proto => {
                if (i >= 2 and path[i - 2].kind() == .fn_decl) return path[i - 2].childNode(.block) != null;
                i -= 1;
            },
            else => return false,
        }
    }
    return false;
}

/// Whether `container` is a `struct` (not a file, enum, union, or opaque) with no named fields
fn isTupleStruct(container: SyntaxNode) bool {
    if (container.kind() != .container_decl) return false;
    if ((ast.ContainerDecl{ .syntax = container }).keyword() != .@"struct") return false;
    var it = container.children();
    while (it.nextNode()) |c| {
        if (c.kind() == .container_field and c.childToken(.colon) != null) return false;
    }
    return true;
}

/// Kind of the first non-trivia token at or after `offset`
fn nextTokenKind(root: SyntaxNode, offset: u32) ?SyntaxKind {
    const end = root.range().end;
    var at = offset;
    while (at < end) {
        const t = root.tokenAtOffset(at) orelse return null;
        switch (t.kind) {
            .whitespace, .line_comment, .doc_comment, .container_doc_comment, .unknown => {},
            else => return t.kind,
        }
        at = t.range().end;
    }
    return null;
}

/// Keywords that the syntax admits at the word at the cursor: at the start of a container member,
/// of a statement, of an expression, of a type (with the attributes a pointer type does not have
/// yet), and of a parameter, and `else` as a switch case. `return` is offered only in the body of a
/// function or test, `break` only in a loop or a labeled block or switch, `continue` only in a loop
/// or a labeled switch, none of them inside `defer` and `errdefer`, which they cannot leave.
fn addKeywords(arena: Allocator, text: []const u8, visible: Visible, pos: Position, items: *std.ArrayList(Item)) Allocator.Error!void {
    const range: Item.Range = .{ .start = pos.start, .end = pos.end };
    if (visible.context == .none) {
        // The word starts inside a token, or the cursor is inside or at the end of a number
        if (pos.prev) |p| if (p.range().end > pos.start) return;
        if (pos.start < pos.cursor and std.ascii.isDigit(text[pos.start])) return;
        if (pos.kind != .member or betweenFields(pos.node.?, pos.start, pos.end)) return;
        for (member_keywords) |k| {
            if ((pos.after_pub and k.no_pub) or (pos.doc and k.no_doc)) continue;
            try addKeyword(arena, items, k.name, range);
        }
        return;
    }
    switch (visible.syntax.keywords) {
        .none => {},
        .member => for (member_keywords) |k| {
            if ((pos.after_pub and k.no_pub) or (pos.doc and k.no_doc)) continue;
            try addKeyword(arena, items, k.name, range);
        },
        .statement => |jumps| {
            try addKeywordList(arena, items, &statement_keywords, range);
            try addJumps(arena, items, jumps, range);
        },
        .expression => |jumps| try addExpressionKeywords(arena, items, jumps, range),
        .type => try addKeywordList(arena, items, &type_keywords, range),
        .ptr_type => |attrs| {
            try addKeywordList(arena, items, &type_keywords, range);
            // Pointer attributes come before the child type, each at most once
            if (attrs.@"const") try addKeyword(arena, items, "const", range);
            if (attrs.@"volatile") try addKeyword(arena, items, "volatile", range);
            if (attrs.@"allowzero") try addKeyword(arena, items, "allowzero", range);
            if (attrs.@"align") try addKeyword(arena, items, "align", range);
            if (attrs.@"addrspace") try addKeyword(arena, items, "addrspace", range);
        },
        .param => |p| {
            if (p.has_colon or (p.fn_type and !p.has_any)) {
                try addKeywordList(arena, items, &type_keywords, range);
                try addKeyword(arena, items, "anytype", range);
            }
            if (!p.has_any) {
                try addKeyword(arena, items, "comptime", range);
                try addKeyword(arena, items, "noalias", range);
            }
        },
        .switch_else => try addKeyword(arena, items, "else", range),
    }
}

/// The jumps allowed at the deepest node of `path`, a path in a member alone (see `addKeywords`);
/// `in_fn` when the member is a function or a test
fn jumpsAt(path: []const SyntaxNode, in_fn: bool) Jumps {
    var jumps: Jumps = .{};
    var i = path.len - 1;
    while (i > 0) {
        i -= 1;
        const n = path[i];
        switch (n.kind()) {
            .while_expr, .for_expr => {
                jumps.@"break" = true;
                jumps.@"continue" = true;
            },
            .switch_expr => if (n.childNode(.label) != null) {
                jumps.@"break" = true;
                jumps.@"continue" = true;
            },
            .block => {
                if (n.childNode(.label) != null) jumps.@"break" = true;
                if (i > 0) switch (path[i - 1].kind()) {
                    .fn_decl, .test_decl => {
                        jumps.@"return" = in_fn;
                        return jumps;
                    },
                    else => {},
                };
            },
            // Control cannot leave a deferred expression, and a container starts a new scope: only
            // the loops and labels inside count
            .defer_stmt, .errdefer_stmt, .container_decl, .fn_proto => return jumps,
            else => {},
        }
    }
    return jumps;
}

/// The tokens of `parent` that come before its child `child`
fn tokensBefore(parent: SyntaxNode, child: SyntaxNode) struct { any: bool = false, colon: bool = false, equal: bool = false } {
    var out: @TypeOf(tokensBefore(parent, child)) = .{};
    var it = parent.children();
    while (it.next()) |c| {
        if (c.range().start >= child.offset) break;
        if (isTrivia(c.kind())) continue;
        out.any = true;
        switch (c.kind()) {
            .colon => out.colon = true,
            .equal => out.equal = true,
            else => {},
        }
    }
    return out;
}

fn lastChildNode(node: SyntaxNode) ?SyntaxNode {
    var last: ?SyntaxNode = null;
    var it = node.children();
    while (it.nextNode()) |c| last = c;
    return last;
}

fn addExpressionKeywords(arena: Allocator, items: *std.ArrayList(Item), jumps: Jumps, range: Item.Range) Allocator.Error!void {
    try addKeywordList(arena, items, &expression_keywords, range);
    try addJumps(arena, items, jumps, range);
}

fn addJumps(arena: Allocator, items: *std.ArrayList(Item), jumps: Jumps, range: Item.Range) Allocator.Error!void {
    if (jumps.@"return") try addKeyword(arena, items, "return", range);
    if (jumps.@"break") try addKeyword(arena, items, "break", range);
    if (jumps.@"continue") try addKeyword(arena, items, "continue", range);
}

fn addKeywordList(arena: Allocator, items: *std.ArrayList(Item), list: []const []const u8, range: Item.Range) Allocator.Error!void {
    for (list) |k| try addKeyword(arena, items, k, range);
}

fn addKeyword(arena: Allocator, items: *std.ArrayList(Item), keyword: []const u8, range: Item.Range) Allocator.Error!void {
    try items.append(arena, .{ .label = keyword, .kind = .keyword, .replace = range, .weight = keyword_weight });
}

/// Primitive values (`true`, `false`, `null`, `undefined`) offered in expressions
const primitive_values = [_][]const u8{ "true", "false", "null", "undefined" };

/// Primitive type names offered in expressions and types. Integer types of other widths (`u7`) are
/// valid too, but only the common widths are listed
const primitive_types = [_][]const u8{
    "bool",       "void",        "type",         "noreturn", "anyerror", "anyopaque", "comptime_int", "comptime_float",
    "usize",      "isize",       "u8",           "u16",      "u32",      "u64",       "u128",         "i8",
    "i16",        "i32",         "i64",          "i128",     "f16",      "f32",       "f64",          "f80",
    "f128",       "c_char",      "c_short",      "c_ushort", "c_int",    "c_uint",    "c_long",       "c_ulong",
    "c_longlong", "c_ulonglong", "c_longdouble",
};

/// Primitive type names and values where the syntax admits them (see `addKeywords`): types and
/// values in expressions (a type is a value), types alone in type positions. The type of each is
/// known, so they take part in ranking by the expected type (`Item.Origin`)
fn addPrimitives(r: *Resolver, visible: Visible, pos: Position, items: *std.ArrayList(Item)) resolve.Error!void {
    if (visible.context == .none) return;
    const values = switch (visible.syntax.keywords) {
        .expression => true,
        .type, .ptr_type => false,
        .param => |p| if (p.has_colon or (p.fn_type and !p.has_any)) false else return,
        else => return,
    };
    const range: Item.Range = .{ .start = pos.start, .end = pos.end };
    const ip = r.ctx.db.env.ip;
    if (values) for (primitive_values) |name| {
        const tv = (try infer.primitive(ip, name)).?;
        try items.append(r.arena, .{ .label = name, .kind = .primitive_value, .replace = range, .weight = keyword_weight, .origin = .{ .value = tv } });
    };
    for (primitive_types) |name| {
        const tv = (try infer.primitive(ip, name)).?;
        try items.append(r.arena, .{ .label = name, .kind = .primitive_type, .replace = range, .weight = keyword_weight, .origin = .{ .value = tv } });
    }
}

// ── postfix ──────────────────────────────────────────────────────────

/// A field access `lhs.word` at the cursor whose left-hand side is a value (see `addPostfix`).
/// Offsets are in the file
const Postfix = struct {
    lhs_start: u32,
    /// The `.` after the left-hand side
    dot: u32,
    /// End of the word at the cursor
    end: u32,
    /// The left-hand side and the field access
    lhs: Body.ExprId,
    access: Body.ExprId,
};

/// The postfix position of the field access `access` (its left-hand side `lhs`) at the cursor:
/// only a word, from the `.` to the cursor
fn postfixAt(text: []const u8, base: u32, b: *const Body, access: Body.ExprId, lhs: Body.ExprId, offset: u32) ?Postfix {
    const lhs_range = b.range(lhs);
    var dot = base + lhs_range.end;
    while (dot < offset and std.ascii.isWhitespace(text[dot])) dot += 1;
    if (dot >= offset or text[dot] != '.') return null;
    for (text[dot + 1 .. offset]) |c| if (!isIdentChar(c)) return null;
    return .{ .lhs_start = base + lhs_range.start, .dot = dot, .end = identEnd(text, offset), .lhs = lhs, .access = access };
}

/// Postfix completions on a value by its type, sorted after its members: `.*` on a single-item
/// pointer that is not a function pointer, `.?` on an optional, and, with snippets, `.try` (`try
/// lhs`, where the enclosing function can return the errors) and `.catch` (`lhs catch |err|
/// switch (err) { ... }` with a prong per error of a known error set, where `catch` takes `lhs`
/// alone as its operand) on an error union
fn addPostfix(r: *Resolver, text: []const u8, root: SyntaxNode, visible: Visible, snippets: bool, items: *std.ArrayList(Item)) resolve.Error!void {
    const p = visible.postfix orelse return;
    const a = visible.at orelse return;
    const ip = a.ip;
    const ty = a.exprType(p.lhs).ty;
    if (ty == .unknown) return;
    const word: Item.Range = .{ .start = p.dot + 1, .end = p.end };
    switch (ip.key(ty)) {
        .ptr_type => |ptr| {
            if (ptr.size != .one or ip.key(ptr.child) == .fn_type) return;
            try items.append(r.arena, .{ .label = "*", .kind = .postfix, .detail = try postfixDetail(r, ptr.child), .replace = word, .sort = postfix_sort });
        },
        .optional_type => |child| try items.append(r.arena, .{ .label = "?", .kind = .postfix, .detail = try postfixDetail(r, child), .replace = word, .sort = postfix_sort }),
        .error_union_type => |eu| {
            if (!snippets) return;
            const whole: Item.Range = .{ .start = p.dot, .end = p.end };
            const lhs_text = text[p.lhs_start..p.dot];
            if (try tryAllowed(r, root, a, p, eu.err)) try items.append(r.arena, .{
                .label = "try",
                .kind = .postfix,
                .detail = try std.fmt.allocPrint(r.arena, "try {s}", .{std.mem.trimEnd(u8, lhs_text, " \t\r\n")}),
                .replace = whole,
                .filter = ".try",
                .snippet = "",
                .prefix_edit = .{ .start = p.lhs_start, .end = p.lhs_start, .text = "try " },
                .sort = postfix_sort,
            });
            if (catchAllowed(a.body, p.access)) try items.append(r.arena, .{
                .label = "catch",
                .kind = .postfix,
                .detail = "catch |err| switch (err) {…}",
                .replace = whole,
                .filter = ".catch",
                .snippet = try catchSnippet(r, eu.err),
                .sort = postfix_sort,
            });
        },
        else => {},
    }
}

/// Sort text of postfix completions: after the members, which have none
const postfix_sort = "~";

fn postfixDetail(r: *Resolver, ty: Index) resolve.Error!?[]const u8 {
    return if (ty == .unknown) null else try render.typeAlloc(r, ty);
}

/// Whether `try` is valid before the left-hand side: in the body of a function or a test, not in a
/// deferred expression, and, when the function at the cursor is the member and declares its error
/// set, the errors of `have` are in it
fn tryAllowed(r: *Resolver, root: SyntaxNode, a: context.At, p: Postfix, have: Index) resolve.Error!bool {
    const path = try root.coveringPath(r.arena, p.dot);
    var i = path.len;
    const decl = while (i > 0) {
        i -= 1;
        switch (path[i].kind()) {
            .defer_stmt, .errdefer_stmt, .container_decl => return false,
            .test_decl => return true,
            .fn_decl => break path[i],
            else => {},
        }
    } else return false;
    // In the body, not in the prototype
    if (i + 1 >= path.len or path[i + 1].kind() != .block) return false;
    // A function nested in a container of the member: its return type is not computed here
    if (decl.offset != a.node.offset) return true;
    const it = (try r.itemTree(a.file)).items[a.item];
    if (it.kind != .@"fn" or it.flags.inferred_error_set) return true;
    const ret = a.exprType(a.body.type_expr orelse return true).asType() orelse return true;
    if (ret == .unknown) return true;
    const want = switch (a.ip.key(ret)) {
        .error_union_type => |eu| eu.err,
        else => return false,
    };
    return errorsReturnable(r, want, have);
}

/// Whether the errors of the error set `have` can be returned from a function whose error set is
/// `want`; true when either cannot be computed
fn errorsReturnable(r: *Resolver, want: Index, have: Index) resolve.Error!bool {
    const ip = r.ctx.db.env.ip;
    const want_set = switch (ip.key(want)) {
        .error_set_type => |es| es,
        else => return true,
    };
    if (have == .anyerror_type) return false;
    const have_set = try queries.errorSetOf(r, have) orelse return true;
    for (have_set.names) |name| {
        for (want_set.names) |n| {
            if (std.mem.eql(u8, n, name)) break;
        } else return false;
    }
    return true;
}

/// Whether `lhs catch ...` keeps `lhs` alone as the operand of `catch`, whose precedence is the
/// lowest: not when the access is the operand of a prefix or binary operator, or of another
/// `catch`
fn catchAllowed(b: *const Body, access: Body.ExprId) bool {
    for (b.exprs) |x| switch (x) {
        .prefix => |p| if (p.operand == access) return false,
        .binary => |x_| if (x_.lhs == access or x_.rhs == access) return false,
        .@"catch" => |c| if (c.lhs == access or c.rhs == access) return false,
        else => {},
    };
    return true;
}

/// ` catch |err| switch (err) { ... }`: a prong for each error of the error set, or an `else`
/// prong when the set is `anyerror` or cannot be computed. The capture name is a placeholder that
/// the switch operand mirrors
fn catchSnippet(r: *Resolver, err_set: Index) resolve.Error![]const u8 {
    const names: []const []const u8 = if (err_set == .anyerror_type) &.{} else if (try queries.errorSetOf(r, err_set)) |es| es.names else &.{};
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(r.arena, " catch |${1:err}| switch (${1:err}) {\n");
    var n: u32 = 2;
    for (names) |name| {
        try out.appendSlice(r.arena, "    ");
        try appendEscaped(r.arena, &out, try std.fmt.allocPrint(r.arena, "error.{f}", .{std.zig.fmtId(name)}));
        try out.print(r.arena, " => ${d},\n", .{n});
        n += 1;
    }
    if (names.len == 0) try out.print(r.arena, "    else => ${d},\n", .{n});
    try out.appendSlice(r.arena, "}$0");
    return out.items;
}

// ── snippet ──────────────────────────────────────────────────────────

/// Source weight of snippets (see `rank`): below names in scope and auto-import candidates
/// accessed through an existing namespace (`imports.visible_weight`), above candidates that need a
/// new import (`imports.import_weight`)
const snippet_weight = 0.8;

/// Syntactic position of the word at the cursor
const Position = struct {
    /// Range of the word: the identifier characters before and after the cursor
    start: u32,
    end: u32,
    /// The cursor: a word that starts with a digit is a number only when the cursor is past its
    /// first digit (inside or at the end of the number)
    cursor: u32,
    /// The last token before the word (skipping comments)
    prev: ?SyntaxToken,
    /// The word immediately follows `pub`
    after_pub: bool = false,
    /// A doc comment precedes the word (or the `pub` it follows)
    doc: bool = false,
    kind: Kind = .other,
    /// For `.statement`, the enclosing block; for `.member`, the enclosing container
    /// (`container_decl` or the file)
    node: ?SyntaxNode = null,

    const Kind = enum {
        /// Start of a statement in a block
        statement,
        /// Start of a container member
        member,
        other,
    };
};

fn positionOf(arena: Allocator, root: SyntaxNode, text: []const u8, offset: u32) Allocator.Error!Position {
    var start = offset;
    while (start > 0 and isIdentChar(text[start - 1])) start -= 1;
    var pos: Position = .{ .start = start, .end = identEnd(text, offset), .cursor = offset, .prev = tokenBefore(root, start) };
    // Right before a number literal, the word is the whole number: a `.` or a sign in `1.5` or
    // `1e-5` is not an identifier character
    if (start == offset) if (root.tokenAtOffset(start)) |t| if (t.kind == .number_literal and t.offset == start) {
        pos.end = t.range().end;
    };
    // The word starts inside a token (the digits after the `.` of `1.5`, the cursor between the
    // two characters of `=>`): neither a statement nor a member starts there
    if (pos.prev) |p| if (p.range().end > start) return pos;
    var before = pos.prev;
    var gap_end = start;
    if (before) |p| if (p.kind == .keyword_pub) {
        pos.after_pub = true;
        gap_end = p.offset;
        before = tokenBefore(root, p.offset);
    };
    const gap_start = if (before) |p| p.range().end else 0;
    pos.doc = hasDocComment(text[gap_start..gap_end]);
    const node = try scopeAfter(arena, root, before) orelse return pos;
    pos.node = node;
    pos.kind = switch (node.kind()) {
        .block => .statement,
        .source_file, .container_decl => .member,
        else => .other,
    };
    return pos;
}

/// The last token before `offset`, skipping whitespace and comments (including doc comments)
fn tokenBefore(root: SyntaxNode, offset: u32) ?SyntaxToken {
    var at = offset;
    while (at > 0) {
        const t = root.tokenAtOffset(at - 1) orelse return null;
        switch (t.kind) {
            .doc_comment, .container_doc_comment => {},
            else => if (!isTrivia(t.kind)) return t,
        }
        at = t.offset;
    }
    return null;
}

/// The text contains a `///` doc comment (`////` is a normal comment)
fn hasDocComment(gap: []const u8) bool {
    var lines = std.mem.splitScalar(u8, gap, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trimStart(u8, line, " \t\r");
        if (std.mem.startsWith(u8, t, "///") and !std.mem.startsWith(u8, t, "////")) return true;
    }
    return false;
}

/// The block or container of a statement or member that starts after `prev`: `prev` is the `{` of
/// a block or container, the `;` or `}` that ends a statement or member, or the `,` that ends a
/// field; without `prev`, the file. Null at other positions
fn scopeAfter(arena: Allocator, root: SyntaxNode, prev: ?SyntaxToken) Allocator.Error!?SyntaxNode {
    const p = prev orelse return root;
    switch (p.kind) {
        .l_brace, .semicolon, .comma, .r_brace => {},
        else => return null,
    }
    const path = try root.coveringPath(arena, p.offset);
    var i = path.len - 1;
    switch (p.kind) {
        .l_brace => return path[i],
        // Statements that end with a block (`if`, `while`, `switch`, etc.) need no semicolon
        .r_brace => switch (path[i].kind()) {
            .block, .switch_expr => {},
            else => return null,
        },
        else => {},
    }
    // Outside the statement or member that ends at `prev`
    const end = p.range().end;
    while (i > 0 and path[i].range().end == end) i -= 1;
    const node = path[i];
    if (p.kind == .comma and node.kind() != .container_decl and node.kind() != .source_file) return null;
    return node;
}

/// Functions complete as calls (`f(${1:a}, ${2:b})`), skipping the receiver parameter for members
/// of a value (method calls); builtins complete as calls too. Only the name is inserted when `(`
/// already follows the cursor or the position expects a function value (see `expectsFnValue`).
/// When completing in scope, declaration names and names at the start of a container member do not
/// complete as calls
fn addCallSnippets(r: *Resolver, file: FileId, text: []const u8, root: SyntaxNode, offset: u32, visible: Visible, pos: ?Position, items: []Item, placeholders: bool) resolve.Error!void {
    const word: ?Item.Range = switch (visible.context) {
        // Builtin items already have a replace range
        .builtin => null,
        .member, .enum_literal => callWord(root, text, offset, visible.context) orelse return,
        .scope => blk: {
            const p = pos orelse return;
            if (p.kind == .member or p.after_pub) return;
            if (p.prev) |prev| switch (prev.kind) {
                .keyword_const, .keyword_var, .keyword_fn, .keyword_test => return,
                else => {},
            };
            break :blk callWord(root, text, offset, .scope) orelse return;
        },
        else => return,
    };
    const bound = visible.context == .member and visible.bound;
    var fn_value: ?bool = null;
    for (items) |*it| {
        const range = it.replace orelse word orelse continue;
        if (range.end < text.len and text[range.end] == '(') continue;
        it.snippet = switch (it.kind) {
            .builtin => try builtinSnippet(r.arena, builtins.get(it.label) orelse continue, placeholders),
            .function, .method => blk: {
                const w = word orelse continue;
                const def = try calledFn(r, it.target) orelse continue;
                if (fn_value == null) fn_value = try expectsFnValue(r, file, root, offset, visible, w);
                if (fn_value.?) continue;
                break :blk try callSnippet(r, def, it.label, bound or it.bound, placeholders);
            },
            else => continue,
        };
        it.replace = range;
    }
}

/// Range replaced by a call: from the name before the cursor (from the cursor when there is none)
/// to the end of the identifier characters after it. Null when the word before the cursor is a
/// keyword or a number, or, when completing in scope, not a name in an expression (a declaration
/// name, a capture name, etc.)
fn callWord(root: SyntaxNode, text: []const u8, offset: u32, ctx: Visible.Context) ?Item.Range {
    if (offset > 0) if (root.tokenAtOffset(offset - 1)) |t| {
        if (t.kind == .identifier) {
            if (ctx == .scope and tokenParent(root, offset - 1) != .name_ref) return null;
            return .{ .start = t.offset, .end = t.range().end };
        }
        if (t.kind == .invalid and std.mem.startsWith(u8, t.text, "@\"")) {
            if (ctx == .scope and tokenParent(root, t.offset) != .name_ref) return null;
            return .{ .start = t.offset, .end = offset };
        }
    };
    if (offset > 0 and isIdentChar(text[offset - 1])) return null;
    return .{ .start = offset, .end = identEnd(text, offset) };
}

/// The function declaration an item refers to: the function, or the function an alias refers to
fn calledFn(r: *Resolver, target: ?imports.Target) resolve.Error!?resolve.Def {
    const d = switch (target orelse return null) {
        .decl => |d| d,
        .file => return null,
    };
    const it = (try r.itemTree(d.file)).items[d.item];
    switch (it.kind) {
        .@"fn" => return .{ .item = .{ .file = d.file, .item = d.item } },
        .@"const" => {
            const t = try fnTarget(r, try r.ctx.get(queries.DeclType, .{ .owner = .{ .file = d.file, .item = it.ast_id } })) orelse return null;
            return .{ .item = .{ .file = t.decl.file, .item = t.decl.item } };
        },
        else => return null,
    }
}

/// Snippet calling `def`: the placeholders of the parameters come from `CallParams`; when `bound`,
/// the first parameter (the receiver) is skipped. Without placeholders the cursor stops inside the
/// parentheses; with varargs `...` the last stop is before the `)`, where the remaining arguments
/// can follow
fn callSnippet(r: *Resolver, def: resolve.Def, label: []const u8, bound: bool, placeholders: bool) resolve.Error![]const u8 {
    const d = def.item;
    const params = try r.ctx.get(CallParams, .{ .file = d.file, .item = (try r.itemTree(d.file)).items[d.item].ast_id });
    var out: std.ArrayList(u8) = .empty;
    try appendEscaped(r.arena, &out, label);
    try out.append(r.arena, '(');
    var n: u32 = 0;
    var rest = false;
    // Varargs `...` come after `names`
    const total = params.names.len + @intFromBool(params.varargs);
    for (@min(@intFromBool(bound), total)..total) |i| {
        if (!placeholders or i == params.names.len) {
            rest = true;
            break;
        }
        if (n > 0) try out.appendSlice(r.arena, ", ");
        n += 1;
        try out.print(r.arena, "${{{d}:", .{n});
        try appendEscaped(r.arena, &out, params.names[i]);
        try out.append(r.arena, '}');
    }
    if (rest) try out.print(r.arena, "${d}", .{n + 1});
    try out.append(r.arena, ')');
    return out.items;
}

/// Placeholders of the parameters of a function declaration in call snippets. The value is small
/// and never evicted: the functions listed by completion are spread across many files, which then
/// need not be parsed again after their parse results are evicted
pub const CallParams = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = database.hir.OwnerKey;
    pub const Value = struct {
        arena: std.heap.ArenaAllocator.State,
        /// Placeholders of the parameters before varargs `...`: the parameter name, or the type
        /// when the parameter has no name or is `_`
        names: []const []const u8,
        /// The last parameter is varargs `...`
        varargs: bool,
    };

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var arena: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var names: std.ArrayList([]const u8) = .empty;
        var varargs = false;
        const node = (try ctx.get(database.syntax.FileAstIdMap, key.file)).get(key.item);
        if (node) |n| if (ast.cast(ast.FnDecl, n)) |f| if (f.proto()) |proto| {
            var params = proto.params();
            while (params.next()) |p| {
                const param = ast.cast(ast.Param, p).?;
                if (param.syntax.childToken(.ellipsis3) != null) {
                    varargs = true;
                    break;
                }
                try names.append(a, try placeholder(a, param));
            }
        };
        return .{ .arena = arena.state, .names = names.items, .varargs = varargs };
    }

    fn placeholder(a: Allocator, p: ast.Param) Allocator.Error![]const u8 {
        if (p.name()) |t| if (!std.mem.eql(u8, t.text, "_")) return a.dupe(u8, t.text);
        if (p.typeExpr()) |t| return ast.collapsedAlloc(a, t);
        return "anytype";
    }

    pub fn eql(x: Value, y: Value) bool {
        if (x.varargs != y.varargs or x.names.len != y.names.len) return false;
        for (x.names, y.names) |p, q| if (!std.mem.eql(u8, p, q)) return false;
        return true;
    }

    pub fn bytes(v: Value) usize {
        return mem.arenaBytes(v.arena);
    }

    pub fn deinit(v: *Value, gpa: Allocator) void {
        var arena = v.arena.promote(gpa);
        arena.deinit();
    }
};

/// Snippet calling a builtin: the placeholders are the names of the documented parameters (without
/// `comptime`, `noalias` and the types); varargs as in `callSnippet`. For a builtin without
/// documented parameters, the parameter count of the compiler decides whether arguments are needed
fn builtinSnippet(arena: Allocator, entry: *const builtins.Entry, placeholders: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendEscaped(arena, &out, entry.name);
    try out.append(arena, '(');
    var n: u32 = 0;
    var rest = false;
    for (entry.parameters) |raw| {
        var param = std.mem.trim(u8, raw, " \t\r\n");
        if (!placeholders or std.mem.eql(u8, param, "...")) {
            rest = true;
            break;
        }
        for ([_][]const u8{ "comptime ", "noalias " }) |prefix| {
            if (std.mem.startsWith(u8, param, prefix)) param = param[prefix.len..];
        }
        if (std.mem.indexOfScalar(u8, param, ':')) |colon| param = std.mem.trimEnd(u8, param[0..colon], " ");
        if (n > 0) try out.appendSlice(arena, ", ");
        n += 1;
        try out.print(arena, "${{{d}:", .{n});
        try appendEscaped(arena, &out, param);
        try out.append(arena, '}');
    }
    if (rest or (n == 0 and (entry.compiler_param_count orelse 1) > 0)) try out.print(arena, "${d}", .{n + 1});
    try out.append(arena, ')');
    return out.items;
}

/// Text inserted verbatim in a snippet: escapes `$`, `}` and `\`
fn appendEscaped(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        if (c == '$' or c == '}' or c == '\\') try out.append(arena, '\\');
        try out.append(arena, c);
    }
}

/// Position of a name in an expression
const Slot = union(enum) {
    none,
    /// `&f`, the callee of `@call`
    fn_value,
    /// Argument `index` of the call `call`
    arg: struct { call: Body.ExprId, index: u32 },
    /// Value of field `index` in the initializer `init`
    field: struct { init: Body.ExprId, index: u32 },
    /// Element `index` of the array or tuple initializer `init`
    elem: struct { init: Body.ExprId, index: u32 },
    /// Right-hand side of an assignment (`=`); the payload is the left-hand side
    assign: Body.ExprId,
    /// Initializer of a local variable
    local: Body.BindingId,
    /// Value of a member: the initializer of a variable, the default value of a field
    value,
    @"return",
};

/// The position of the name at the cursor expects a function value: `&f`, the callee of `@call`,
/// and arguments, fields, array and tuple elements, assignments, variables and return values whose
/// type is a function or a function pointer (including inside optionals and error unions). The
/// branches of `if`, `switch`, `orelse`, `catch` and the value of `break :label` take the position
/// of the expression they produce
fn expectsFnValue(r: *Resolver, file: FileId, root: SyntaxNode, offset: u32, visible: Visible, word: Item.Range) resolve.Error!bool {
    const a = visible.at orelse try context.atSeeded(r, file, offset, true) orelse return false;
    const slot: Slot = switch (visible.context) {
        .member => exprSlot(a.body, a.rel, .field_access),
        .scope => if (word.start < offset) exprSlot(a.body, a.rel, .name_ref) else try emptySlot(r.arena, root, a, offset),
        else => return false,
    };
    return slotIsFn(r, a, slot);
}

/// Position of the expression containing the character before the cursor, which must be a `tag`
fn exprSlot(b: *const Body, rel: u32, tag: std.meta.Tag(Body.Expr)) Slot {
    if (rel == 0) return .none;
    const e = b.exprAt(rel - 1) orelse return .none;
    return if (std.meta.activeTag(b.expr(e)) == tag) slotOf(b, e) else .none;
}

fn slotOf(b: *const Body, e: Body.ExprId) Slot {
    for (b.exprs, 0..) |x, i| {
        const id: Body.ExprId = @fromBackingInt(@as(u32, @intCast(i)));
        switch (x) {
            .prefix => |p| if (p.operand == e and p.op == .ampersand) return .fn_value,
            .builtin_call => |c| if (std.mem.eql(u8, c.name, "@call") and c.args.len > 1 and c.args[1] == e) return .fn_value,
            .call => |c| for (c.args, 0..) |arg, j| {
                if (arg == e) return .{ .arg = .{ .call = id, .index = @intCast(j) } };
            },
            .init => |init| for (init.fields, 0..) |f, j| {
                if (f.value == e) return if (f.name != null) .{ .field = .{ .init = id, .index = @intCast(j) } } else .{ .elem = .{ .init = id, .index = @intCast(j) } };
            },
            .assign => |x_| if (x_.rhs == e and x_.op == .equal) return .{ .assign = x_.lhs },
            .@"return" => |v| if (v == e) return .@"return",
            // A branch value takes the position of the whole expression
            .@"if" => |x_| if (x_.then == e or x_.@"else" == e) return slotOf(b, id),
            .@"switch" => |s| for (s.prongs) |prong| {
                if (prong.body == e) return slotOf(b, id);
            },
            .binary => |x_| if (x_.op == .keyword_orelse and x_.rhs == e) return slotOf(b, id),
            .@"catch" => |c| if (c.rhs == e) return slotOf(b, id),
            .@"comptime" => |inner| if (inner == e) return slotOf(b, id),
            .@"break" => |x_| if (x_.value == e) {
                const block = labeledBlock(b, id, x_.label orelse return .none) orelse return .none;
                return slotOf(b, block);
            },
            else => {},
        }
    }
    for (b.bindings, 0..) |binding, i| if (binding.init) |init| if (init == e) return .{ .local = @fromBackingInt(@as(u32, @intCast(i))) };
    if (b.value == e) return .value;
    return .none;
}

/// Position at the cursor when no name precedes it: the expression is missing and has no position
/// in the Body, so the position follows from the token before the cursor
fn emptySlot(arena: Allocator, root: SyntaxNode, a: context.At, offset: u32) Allocator.Error!Slot {
    const b = a.body;
    const p = tokenBefore(root, offset) orelse return .none;
    if (p.offset < a.node.offset) return .none;
    const rel = p.offset - a.node.offset;
    if (b.exprAt(rel)) |e| switch (b.expr(e)) {
        .call => |c| if (p.kind == .l_paren or p.kind == .comma) return .{ .arg = .{ .call = e, .index = argsBefore(b, c.args, rel) } },
        .builtin_call => |c| if (p.kind == .comma and std.mem.eql(u8, c.name, "@call") and argsBefore(b, c.args, rel) == 1) return .fn_value,
        .prefix => |x| if (p.kind == .ampersand and x.op == .ampersand) return .fn_value,
        .@"return" => if (p.kind == .keyword_return) return .@"return",
        .init => |init| switch (p.kind) {
            .equal => {
                // The last field name before the `=`
                var index: ?usize = null;
                for (init.fields, 0..) |f, j| {
                    if (f.name != null and f.name_range.end <= rel) index = j;
                }
                if (index) |j| return .{ .field = .{ .init = e, .index = @intCast(j) } };
            },
            // An element of an array or tuple initializer: the elements before the cursor are
            // counted (missing elements have no position)
            .l_brace, .comma => {
                var index: u32 = 0;
                for (init.fields) |f| {
                    if (f.name != null) return .none;
                    const range = b.range(f.value);
                    if (range.end > range.start and range.end <= rel) index += 1;
                }
                return .{ .elem = .{ .init = e, .index = index } };
            },
            else => {},
        },
        .assign => |x| if (p.kind == .equal and x.op == .equal) return .{ .assign = x.lhs },
        else => {},
    };
    if (p.kind != .equal) return .none;
    // Variables and fields whose initializer is not written yet (`const f: T = `)
    const path = try root.coveringPath(arena, p.offset);
    const decl = path[path.len - 1];
    if (decl.offset == a.node.offset) return switch (decl.kind()) {
        .var_decl, .container_field => .value,
        else => .none,
    };
    if (decl.kind() != .var_decl) return .none;
    const name = (ast.VarDecl{ .syntax = decl }).name() orelse return .none;
    for (b.bindings, 0..) |binding, i| {
        if (binding.kind != .param and binding.range.start == name.offset - a.node.offset) return .{ .local = @fromBackingInt(@as(u32, @intCast(i))) };
    }
    return .none;
}

/// Number of arguments that end before `rel` (missing arguments have no position and are not
/// counted)
fn argsBefore(b: *const Body, args: []const Body.ExprId, rel: u32) u32 {
    var n: u32 = 0;
    for (args) |arg| {
        const range = b.range(arg);
        if (range.end > range.start and range.end <= rel) n += 1;
    }
    return n;
}

fn slotIsFn(r: *Resolver, a: context.At, slot: Slot) resolve.Error!bool {
    const b = a.body;
    switch (slot) {
        .none => return false,
        .fn_value => return true,
        .arg => |arg| {
            const c = try context.callee(r, a, b.expr(arg.call).call.callee) orelse return false;
            var visited: Visited = .empty;
            return paramIsFn(r, c.def, arg.index + @intFromBool(c.bound), &visited);
        },
        .field => |f| {
            const key = a.fieldRef(f.init, f.index) orelse return false;
            if (isFnType(a.ip, (try r.ctx.get(queries.DeclType, .{ .owner = key })).ty)) return true;
            const def = try context.defOfKey(r, key) orelse return false;
            const fb = try r.body(def.item.file, def.item.item);
            return if (fb.type_expr) |t| isFnTypeExpr(fb, t) else false;
        },
        .elem => |el| {
            // By syntax (`[_]*const fn () void{ ... }`), or by the computed type of the initializer
            if (b.expr(el.init).init.ty) |t| switch (b.expr(t)) {
                .array_type => |arr| if (isFnTypeExpr(b, arr.child)) return true,
                else => {},
            };
            return switch (a.ip.key(a.exprType(el.init).ty)) {
                .array_type => |arr| isFnType(a.ip, arr.child),
                .abstract_array_type => |arr| isFnType(a.ip, arr.child),
                .tuple_type => |tuple| el.index < tuple.types.len and isFnType(a.ip, tuple.types[el.index]),
                else => false,
            };
        },
        .assign => |lhs| return isFnType(a.ip, a.exprType(lhs).ty),
        .local => |id| return typeExprIsFn(a, b.binding(id).ty),
        .value, .@"return" => return typeExprIsFn(a, b.type_expr),
    }
}

/// The `anytype` parameters `paramIsFn` has looked into: a parameter passed on in a cycle (a
/// recursive function, or functions passing it to each other) is looked into once
const Visited = std.AutoHashMapUnmanaged(struct { file: FileId, item: u32, index: u32 }, void);

/// The type of parameter `index` of the function `def` is a function or a function pointer, or the
/// parameter is `anytype` and receives a function (see `receivesFn`)
fn paramIsFn(r: *Resolver, def: resolve.Def, index: u32, visited: *Visited) resolve.Error!bool {
    const d = switch (def) {
        .item => |d| d,
        else => return false,
    };
    const it = (try r.itemTree(d.file)).items[d.item];
    if (it.kind != .@"fn") return false;
    const fb = try r.body(d.file, d.item);
    if (index < fb.params.len) {
        if (fb.binding(fb.params[index]).ty) |t| {
            if (isFnTypeExpr(fb, t)) return true;
        } else if (!(try visited.getOrPut(r.arena, .{ .file = d.file, .item = d.item, .index = index })).found_existing) {
            if (try receivesFn(r, d.file, d.item, fb, fb.params[index], visited)) return true;
        }
    }
    const ip = r.ctx.db.env.ip;
    return switch (ip.key((try r.ctx.get(queries.DeclType, .{ .owner = .{ .file = d.file, .item = it.ast_id } })).ty)) {
        .fn_type => |f| index < f.params.len and isFnType(ip, f.params[index]),
        else => false,
    };
}

/// The `anytype` parameter `param` receives a function: the type of another parameter is
/// `std.meta.ArgsTuple(@TypeOf(param))`, which accepts only function types (`Io.async(io, function,
/// args)`), or the function uses the parameter as a function (see `usesAsFn`)
fn receivesFn(r: *Resolver, file: FileId, item: u32, fb: *const Body, param: Body.BindingId, visited: *Visited) resolve.Error!bool {
    const name = fb.binding(param).name;
    for (fb.params) |other| {
        const t = fb.binding(other).ty orelse continue;
        const call = switch (fb.expr(t)) {
            .call => |c| c,
            else => continue,
        };
        if (call.args.len != 1) continue;
        const type_of = switch (fb.expr(call.args[0])) {
            .builtin_call => |c| c,
            else => continue,
        };
        if (!std.mem.eql(u8, type_of.name, "@TypeOf") or type_of.args.len != 1) continue;
        const arg = type_of.args[0];
        switch (fb.expr(arg)) {
            .name_ref => |n| if (!std.mem.eql(u8, n, name)) continue,
            else => continue,
        }
        const local = try r.resolveName(file, item, fb, fb.expr_scopes[@backingInt(arg)], name) orelse continue;
        if (local != .local or local.local.binding != param) continue;
        const callee: resolve.Def = switch (fb.expr(call.callee)) {
            .name_ref => |n| try r.resolveName(file, item, fb, fb.expr_scopes[@backingInt(call.callee)], n),
            .field_access => |fa| if (try r.evalNamespace(file, item, fb, fa.lhs)) |ns| try r.memberDef(ns, file, fa.field orelse continue) else null,
            else => null,
        } orelse continue;
        const args_tuple = try stdDecl(r, file, &.{ "meta", "ArgsTuple" }) orelse break;
        if (std.meta.eql(try r.aliasTarget(callee), args_tuple)) return true;
    }
    const p: Param = .{ .file = file, .item = item, .binding = param, .name = name };
    if (try usesAsFn(r, p, item, visited)) return true;
    // The functions of containers declared in the body can use the parameter too (when it is
    // comptime)
    const tree = try r.itemTree(file);
    for (tree.items, 0..) |it, i| {
        const user: u32 = @intCast(i);
        if (it.kind != .@"fn" or !declaredIn(tree, user, item) or !try r.mayMention(file, user, name)) continue;
        if (try usesAsFn(r, p, user, visited)) return true;
    }
    return false;
}

/// Member `member` is in a container declared (directly or not) in the body of member `item`
fn declaredIn(tree: *const ItemTree, member: u32, item: u32) bool {
    var container = tree.items[member].container;
    while (tree.containers[container].parent_item) |parent| {
        if (parent == item) return true;
        container = tree.items[parent].container;
    }
    return false;
}

/// A parameter of a function
const Param = struct {
    file: FileId,
    /// The function
    item: u32,
    binding: Body.BindingId,
    name: []const u8,

    /// `e` in the body `b` of function `user` (in the same file) refers to the parameter
    fn isRef(p: Param, r: *Resolver, user: u32, b: *const Body, e: Body.ExprId) resolve.Error!bool {
        switch (b.expr(e)) {
            .name_ref => |n| if (!std.mem.eql(u8, n, p.name)) return false,
            else => return false,
        }
        const def = try r.resolveName(p.file, user, b, b.expr_scopes[@backingInt(e)], p.name) orelse return false;
        return def == .local and def.local.item == p.item and def.local.binding == p.binding;
    }
};

/// The body of function `user` (the function of `p` or a function declared in its body) uses `p`
/// as a function: calls it (`p(...)`, `@call(modifier, p, args)`), reads
/// `@typeInfo(@TypeOf(p)).@"fn"`, or passes it on to a parameter that takes a function (see
/// `paramIsFn`; `std.Thread.spawn` passes its function to `Impl.spawn`, which passes it to
/// `callFn`, which calls it)
fn usesAsFn(r: *Resolver, p: Param, user: u32, visited: *Visited) resolve.Error!bool {
    const b = try r.body(p.file, user);
    // The inference result of `user`, needed only to resolve the callees that receive `p`
    var at: ?context.At = null;
    for (b.exprs) |x| switch (x) {
        .call => |c| {
            if (try p.isRef(r, user, b, c.callee)) return true;
            for (c.args, 0..) |arg, k| {
                if (!try p.isRef(r, user, b, arg)) continue;
                if (at == null) at = try context.atItem(r, p.file, user) orelse break;
                const callee = try context.callee(r, at.?, c.callee) orelse break;
                if (try paramIsFn(r, callee.def, @as(u32, @intCast(k)) + @intFromBool(callee.bound), visited)) return true;
            }
        },
        .builtin_call => |c| if (std.mem.eql(u8, c.name, "@call") and c.args.len == 3 and try p.isRef(r, user, b, c.args[1])) return true,
        .field_access => |fa| if (fa.field != null and std.mem.eql(u8, fa.field.?, "fn")) {
            const type_info = builtinArg(b, fa.lhs, "@typeInfo") orelse continue;
            if (try p.isRef(r, user, b, builtinArg(b, type_info, "@TypeOf") orelse continue)) return true;
        },
        else => {},
    };
    return false;
}

/// The only argument of the builtin call `name(arg)` at `e`
fn builtinArg(b: *const Body, e: Body.ExprId, name: []const u8) ?Body.ExprId {
    return switch (b.expr(e)) {
        .builtin_call => |c| if (c.args.len == 1 and std.mem.eql(u8, c.name, name)) c.args[0] else null,
        else => null,
    };
}

/// The type annotation is a function or a function pointer: by syntax, or by the computed type (for
/// aliases)
fn typeExprIsFn(a: context.At, t: ?Body.ExprId) bool {
    const e = t orelse return false;
    if (isFnTypeExpr(a.body, e)) return true;
    return if (a.exprType(e).asType()) |ty| isFnType(a.ip, ty) else false;
}

/// Function types, single pointers to functions, and optionals and error unions of them
fn isFnTypeExpr(b: *const Body, e: Body.ExprId) bool {
    var cur = e;
    while (true) cur = switch (b.expr(cur)) {
        .optional_type => |child| child,
        .error_union_type => |eu| eu.payload,
        .ptr_type => |p| if (p.size == .one) p.child else return false,
        .fn_type => return true,
        else => return false,
    };
}

/// Like `isFnTypeExpr`, for a computed type
fn isFnType(ip: *InternPool, t: Index) bool {
    var cur = t;
    while (true) cur = switch (ip.key(cur)) {
        .optional_type => |child| child,
        .error_union_type => |eu| eu.payload,
        .ptr_type => |p| if (p.size == .one) p.child else return false,
        .fn_type => return true,
        else => return false,
    };
}

const Snippet = struct {
    label: []const u8,
    text: []const u8,
    /// Cannot follow `pub`
    no_pub: bool = false,
    /// Cannot have a doc comment
    no_doc: bool = false,
};

/// Snippets at the start of a statement
const statement_snippets = [_]Snippet{
    .{ .label = "if", .text = "if ($1) {$0}" },
    .{ .label = "if else", .text = "if ($1) {$2} else {$0}" },
    .{ .label = "if capture", .text = "if ($1) |${2:value}| {$0}" },
    .{ .label = "if error", .text = "if ($1) |${2:value}| {$3} else |${4:err}| {$0}" },
    .{ .label = "for", .text = "for ($1) |${2:value}| {$0}" },
    .{ .label = "fori", .text = "for ($1, 0..) |${2:value}, ${3:i}| {$0}" },
    .{ .label = "for range", .text = "for (0..$1) |${2:i}| {$0}" },
    .{ .label = "inline for", .text = "inline for ($1) |${2:item}| {$0}" },
    .{ .label = "while", .text = "while ($1) {$0}" },
    .{ .label = "while capture", .text = "while ($1) |${2:value}| {$0}" },
    .{ .label = "while continue", .text = "while ($1) : ($2) {$0}" },
    .{ .label = "switch", .text = "switch ($1) {$0}" },
    .{ .label = "defer", .text = "defer $0;" },
    .{ .label = "errdefer", .text = "errdefer $0;" },
    .{ .label = "try", .text = "try $1;" },
    .{ .label = "const", .text = "const ${1:name} = $0;" },
    .{ .label = "var", .text = "var ${1:name} = $0;" },
};

/// Snippets at the start of a statement when `std` is the standard library
const std_statement_snippets = [_]Snippet{
    .{ .label = "print", .text = "std.debug.print(\"$1\", .{$0});" },
    .{ .label = "assert", .text = "std.debug.assert(${1:condition});" },
    .{ .label = "log err", .text = "std.log.err(\"$1\", .{$0});" },
    .{ .label = "log warn", .text = "std.log.warn(\"$1\", .{$0});" },
    .{ .label = "log info", .text = "std.log.info(\"$1\", .{$0});" },
    .{ .label = "log debug", .text = "std.log.debug(\"$1\", .{$0});" },
    .{ .label = "expect", .text = "try std.testing.expect(${1:condition});" },
    .{ .label = "expectEqual", .text = "try std.testing.expectEqual(${1:expected}, ${2:actual});" },
    .{ .label = "expectEqualStrings", .text = "try std.testing.expectEqualStrings(${1:expected}, ${2:actual});" },
};

/// Snippets at the start of a container member
const member_snippets = [_]Snippet{
    .{ .label = "fn", .text = "fn ${1:name}($2) ${3:!void} {$0}" },
    .{ .label = "pub fn", .text = "pub fn ${1:name}($2) ${3:!void} {$0}", .no_pub = true },
    .{ .label = "test", .text = "test \"${1:name}\" {$0}", .no_pub = true, .no_doc = true },
    .{ .label = "const", .text = "const ${1:name} = $0;" },
    .{ .label = "struct", .text = "const ${1:Name} = struct {$0};" },
    .{ .label = "packed struct", .text = "const ${1:Name} = packed struct {$0};" },
    .{ .label = "extern struct", .text = "const ${1:Name} = extern struct {$0};" },
    .{ .label = "enum", .text = "const ${1:Name} = enum {$0};" },
    .{ .label = "enum(u8)", .text = "const ${1:Name} = enum(u8) {$0};" },
    .{ .label = "union", .text = "const ${1:Name} = union {$0};" },
    .{ .label = "union(enum)", .text = "const ${1:Name} = union(enum) {$0};" },
    .{ .label = "error set", .text = "const ${1:Error} = error{$0};" },
    .{ .label = "import", .text = "const $1 = @import(\"$2\");" },
    .{ .label = "comptime", .text = "comptime {$0}", .no_pub = true, .no_doc = true },
};

/// Common snippets at the start of a statement or a container member: control flow, `defer`,
/// `errdefer`, `try`, `const` and `var` declarations, printing, assertions, logging and testing;
/// declarations of functions, types, tests and imports, `comptime` blocks, and the `main` and
/// `format` functions. A snippet whose label is a keyword replaces that keyword's plain completion
/// item. Snippets that use `std` are offered only when `std` is the standard library; the `std` and
/// `builtin` imports, `main` and `format` only when not declared yet
fn addKeywordSnippets(r: *Resolver, file: FileId, text: []const u8, offset: u32, visible: Visible, pos: Position, items: *std.ArrayList(Item)) resolve.Error!void {
    switch (visible.context) {
        .none, .keyword_only, .scope => {},
        else => return,
    }
    // Inside a number literal
    if (pos.start < offset and std.ascii.isDigit(text[pos.start])) return;
    const range: Item.Range = .{ .start = pos.start, .end = pos.end };
    switch (pos.kind) {
        .statement => {
            if (visible.context != .scope or pos.after_pub or pos.doc) return;
            for (statement_snippets) |s| try addSnippet(r.arena, items, s.label, s.text, range);
            const b = try r.body(file, visible.item);
            if (try isStd(r, file, try r.resolveName(file, visible.item, b, visible.scope, "std"))) {
                for (std_statement_snippets) |s| try addSnippet(r.arena, items, s.label, s.text, range);
            }
        },
        .member => {
            const node = pos.node.?;
            if (betweenFields(node, pos.start, pos.end)) return;
            const container = try containerIndex(r, file, node) orelse return;
            for (member_snippets) |s| {
                if ((pos.after_pub and s.no_pub) or (pos.doc and s.no_doc)) continue;
                try addSnippet(r.arena, items, s.label, s.text, range);
            }
            const std_def = try r.resolveInContainer(file, container, "std");
            if (!pos.after_pub) {
                if (std_def == null) try addSnippet(r.arena, items, "std", "const std = @import(\"std\");", range);
                if (try r.resolveInContainer(file, container, "builtin") == null) try addSnippet(r.arena, items, "builtin", "const builtin = @import(\"builtin\");", range);
            }
            const is_std = try isStd(r, file, std_def);
            const tree = try r.itemTree(file);
            // Drop the leading `pub ` when `pub` is already written
            const skip: usize = if (pos.after_pub) "pub ".len else 0;
            if (container == 0 and Resolver.lookupDecl(tree, 0, "main") == null) {
                const main = if (is_std and try stdHas(r, file, &.{ "process", "Init" }))
                    "pub fn main(init: std.process.Init) !void {$0}"
                else
                    "pub fn main() !void {$0}";
                try addSnippet(r.arena, items, "main", main[skip..], range);
            }
            // `format` belongs to types: containers other than the file, and the file when it has
            // fields (a file used as a struct)
            const is_type = container != 0 or for (tree.containerMembers(0)) |m| {
                if (tree.items[m].kind == .field) break true;
            } else false;
            if (is_type and is_std and tree.containers[container].kind != .@"opaque" and
                Resolver.lookupDecl(tree, container, "format") == null and try stdHas(r, file, &.{ "Io", "Writer" }))
            {
                const format = "pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {$0}";
                try addSnippet(r.arena, items, "format", format[skip..], range);
            }
        },
        .other => {
            if (visible.syntax.followed_by_brace_or_paren) return;
            for (items.items) |it| {
                if (it.kind == .keyword and std.mem.eql(u8, it.label, "struct")) {
                    const snippet = if (visible.syntax.expression_end_missing_semicolon) "struct {$0};" else "struct {$0}";
                    try addSnippet(r.arena, items, "struct", snippet, range);
                    break;
                }
            }
        },
    }
}

fn addSnippet(arena: Allocator, items: *std.ArrayList(Item), label: []const u8, snippet: []const u8, range: Item.Range) Allocator.Error!void {
    // A snippet with the same label completes the keyword; do not offer both
    if (std.zig.Token.keywords.has(label)) {
        for (items.items, 0..) |it, i| {
            if (it.kind == .keyword and std.mem.eql(u8, it.label, label)) {
                _ = items.orderedRemove(i);
                break;
            }
        }
    }
    try items.append(arena, .{ .label = label, .kind = .snippet, .detail = try preview(arena, snippet), .replace = range, .snippet = snippet, .weight = snippet_weight });
}

/// How a snippet looks once inserted: placeholders take their default text, empty placeholders
/// show as `…`, and the final position `$0` is dropped
fn preview(arena: Allocator, snippet: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < snippet.len) {
        const c = snippet[i];
        if (c == '\\' and i + 1 < snippet.len) {
            try out.append(arena, snippet[i + 1]);
            i += 2;
        } else if (c == '$' and i + 1 < snippet.len and std.ascii.isDigit(snippet[i + 1])) {
            var j = i + 1;
            while (j < snippet.len and std.ascii.isDigit(snippet[j])) j += 1;
            if (!std.mem.eql(u8, snippet[i + 1 .. j], "0")) try out.appendSlice(arena, "…");
            i = j;
        } else if (c == '$' and i + 1 < snippet.len and snippet[i + 1] == '{') {
            i += 2;
            while (i < snippet.len and std.ascii.isDigit(snippet[i])) i += 1;
            if (i < snippet.len and snippet[i] == ':') i += 1;
            while (i < snippet.len and snippet[i] != '}') : (i += 1) {
                if (snippet[i] == '\\' and i + 1 < snippet.len) i += 1;
                try out.append(arena, snippet[i]);
            }
            i += 1;
        } else {
            try out.append(arena, c);
            i += 1;
        }
    }
    return out.items;
}

/// `def` is the standard library (`@import("std")`)
fn isStd(r: *Resolver, file: FileId, def: ?resolve.Def) resolve.Error!bool {
    const d = def orelse return false;
    const std_file = try r.resolveImport(file, "std") orelse return false;
    const ns = try r.namespaceOf(d) orelse return false;
    return ns.file == std_file and ns.container == 0;
}

/// The standard library declares `path` (such as `process.Init`)
fn stdHas(r: *Resolver, file: FileId, path: []const []const u8) resolve.Error!bool {
    return try stdDecl(r, file, path) != null;
}

/// The declaration `path` of the standard library
fn stdDecl(r: *Resolver, file: FileId, path: []const []const u8) resolve.Error!?resolve.Def {
    var ns: Namespace = .{ .file = try r.resolveImport(file, "std") orelse return null, .container = 0 };
    for (path, 0..) |name, i| {
        const def = try r.memberDef(ns, file, name) orelse return null;
        if (i + 1 == path.len) return def;
        ns = try r.namespaceOf(def) orelse return null;
    }
    return null;
}

/// The container has fields both before and after the range `start..end`: declarations cannot be
/// placed between fields
fn betweenFields(container: SyntaxNode, start: u32, end: u32) bool {
    var before = false;
    var after = false;
    var it = container.children();
    while (it.nextNode()) |c| {
        if (c.kind() != .container_field) continue;
        if (c.range().end <= start) before = true;
        if (c.range().start >= end) after = true;
    }
    return before and after;
}

/// Index of the container node in the ItemTree
fn containerIndex(r: *Resolver, file: FileId, node: SyntaxNode) resolve.Error!?u32 {
    if (node.kind() == .source_file) return 0;
    const n = (try r.itemTree(file)).containers.len;
    for (1..n) |i| {
        if (try r.containerOffset(.{ .file = file, .container = @intCast(i) })) |o| if (o == node.offset) return @intCast(i);
    }
    return null;
}
