//! Name resolution: local scopes → the chain of lexically enclosing containers; for `a.b.c`, the
//! namespace is evaluated along `@import`, container definitions, `@This()` and alias chains, and
//! then the member is looked up. No type inference: namespaces obtained through function calls or
//! variable types (such as `std.ArrayList(u8)`, or `x.` for `var x: S`) are handled by sema.

const std = @import("std");
const Allocator = std.mem.Allocator;
const engine = @import("../db/engine.zig");
const database = @import("../database.zig");
const Db = database.Db;
const syntax = database.syntax;
const hir = database.hir;
const ModuleGraph = @import("ModuleGraph.zig");
const Vfs = @import("../base/Vfs.zig");
const FileId = Vfs.FileId;
const ItemTree = @import("../syntax/ItemTree.zig");
const FileIndex = @import("../syntax/FileIndex.zig");
const Parse = @import("../syntax/Parse.zig");
const ast = @import("../syntax/ast.zig");
const SyntaxNode = ast.SyntaxNode;
const Body = @import("../hir/Body.zig");
const offsets = @import("../util/offsets.zig");

/// Result of name resolution
pub const Def = union(enum) {
    /// Container member (index into `ItemTree.items`)
    item: struct { file: FileId, item: u32 },
    /// Local binding: parameter, local variable or capture (`item` is the enclosing BodyOwner)
    local: struct { file: FileId, item: u32, binding: Body.BindingId },
    /// Target file of an `@import`
    file: FileId,
};

/// A namespace that supports member access: a container in a file (0 is the file itself)
pub const Namespace = struct {
    file: FileId,
    container: u32,
};

pub const Error = error{ Canceled, OutOfMemory };

/// Maximum length of an alias chain, guarding against cycles such as `const a = b; const b = a;`.
/// Same as the recursion limit for glob imports in rust-analyzer's name resolution.
pub const max_depth = 100;

/// The targets of the `@import` strings of a file, in import-string order (see
/// `Resolver.resolveImportTargets`). The computation reads the file's `FileIndex.ImportStrings`,
/// `ModuleGraph.Input`, and, for `@import("root")` in a file outside the module graph,
/// `inputs.WorkspaceFiles` and the import strings of the other workspace files (see
/// `Resolver.singleFileRoots`). The key is the file alone: resolution depends on the file's own
/// compilation (`ModuleGraph.home`), not on `Resolver.context`. The import graph of a search
/// (`ImportGraph`), `search.reachable` for files outside it, and `Resolver.moduleAlternatives`
/// read this instead of resolving the strings again.
pub const FileImportTargets = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = FileId;
    pub const Value = Table;

    pub const Table = struct {
        /// The targets of the `i`-th string of `FileIndex.ImportStrings`:
        /// `targets[starts[i]..starts[i + 1]]`
        targets: []const FileId,
        starts: []const u32,

        /// The number of import strings the targets are for
        pub fn count(t: Table) usize {
            return t.starts.len - 1;
        }

        /// The targets of import string `i`
        pub fn of(t: Table, i: usize) []const FileId {
            return t.targets[t.starts[i]..t.starts[i + 1]];
        }
    };

    pub fn compute(ctx: *Db.Ctx, file: Key) Error!Value {
        const gpa = ctx.db.gpa;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        const imports = (try ctx.get(FileIndex.ImportStrings, file)).imports;
        const starts = try gpa.alloc(u32, imports.len + 1);
        errdefer gpa.free(starts);
        var targets: std.ArrayList(FileId) = .empty;
        errdefer targets.deinit(gpa);
        for (imports, 0..) |name, i| {
            starts[i] = @intCast(targets.items.len);
            try targets.appendSlice(gpa, try r.resolveImportTargets(file, name));
        }
        starts[imports.len] = @intCast(targets.items.len);
        return .{ .targets = try targets.toOwnedSlice(gpa), .starts = starts };
    }

    pub fn eql(a: Value, b: Value) bool {
        return std.mem.eql(FileId, a.targets, b.targets) and std.mem.eql(u32, a.starts, b.starts);
    }

    pub fn deinit(v: *Value, gpa: Allocator) void {
        gpa.free(v.targets);
        gpa.free(v.starts);
    }
};

pub const Resolver = struct {
    ctx: *Db.Ctx,
    arena: Allocator,
    /// The compilation the current computation runs in (an index into `ModuleGraph.compiles`):
    /// `@import("std")`, `@import("builtin")` and `@import("root")` resolve in it, whichever file
    /// they are in. Null: each file resolves them in its own compilation (`ModuleGraph.home`).
    context: ?u32 = null,
    /// `fileContext` results already read by this resolver. A resolver belongs to one computation
    /// (or one request), whose first read records the dependency.
    file_contexts: std.AutoHashMapUnmanaged(FileId, ?u32) = .empty,
    /// The import graph of one search scope, built for this resolver's request (see
    /// `importGraph`). The scope slices it holds are allocated in `arena`.
    import_graph: ?*ImportGraphCache = null,

    fn vfs(r: *Resolver) *Vfs {
        return r.ctx.db.env.vfs;
    }

    /// The compilation `file` is analyzed in by itself (`ModuleGraph.FileContext`)
    pub fn fileContext(r: *Resolver, file: FileId) Error!?u32 {
        const gop = try r.file_contexts.getOrPut(r.arena, file);
        if (!gop.found_existing) gop.value_ptr.* = r.ctx.get(ModuleGraph.FileContext, file) catch |err| {
            _ = r.file_contexts.remove(file);
            return err;
        };
        return gop.value_ptr.*;
    }

    /// The import graph over `scope`, reused while `scope` has the same files in the same order:
    /// the scope order decides the order of the importers (see `ImportGraph`)
    pub fn importGraph(r: *Resolver, scope: []const FileId) Error!*const ImportGraph {
        if (r.import_graph) |cached| if (cached.context == r.context and std.mem.eql(FileId, cached.scope, scope)) return &cached.graph;
        const graph = try ImportGraph.build(r.arena, r, scope);
        const cached = try r.arena.create(ImportGraphCache);
        cached.* = .{ .scope = try r.arena.dupe(FileId, scope), .context = r.context, .graph = graph };
        r.import_graph = cached;
        return &cached.graph;
    }

    /// `.zon` files: `@import` of one yields the value in it, not a namespace
    pub fn isZon(r: *Resolver, file: FileId) bool {
        return Parse.modeOf(r.vfs().path(file)) == .zon;
    }

    pub fn itemTree(r: *Resolver, file: FileId) Error!*const ItemTree {
        return r.ctx.get(syntax.FileItemTree, file);
    }

    pub fn ownerKey(r: *Resolver, file: FileId, item: u32) Error!hir.OwnerKey {
        return .{ .file = file, .item = (try r.itemTree(file)).items[item].ast_id };
    }

    pub fn body(r: *Resolver, file: FileId, item: u32) Error!*const Body {
        return r.ctx.get(hir.ItemBody, try r.ownerKey(file, item));
    }

    /// Member node (in the current syntax tree)
    pub fn itemNode(r: *Resolver, file: FileId, item: u32) Error!?SyntaxNode {
        const tree = try r.itemTree(file);
        return (try r.ctx.get(syntax.FileAstIdMap, file)).get(tree.items[item].ast_id);
    }

    /// Number (1-based) of the line containing `offset` in `file`, from the line starts cached per
    /// revision of the text
    pub fn lineOf(r: *Resolver, file: FileId, offset: usize) Error!u32 {
        const text = (try r.ctx.get(syntax.SourceText, file)).text;
        const starts = try r.ctx.get(syntax.LineStarts, file);
        return (offsets.LineIndex{ .text = text, .line_starts = starts }).lineOf(offset) + 1;
    }

    /// Start offset of a member in the file: use this when only the position is needed, since it
    /// does not depend on the parse result (which may have been evicted)
    pub fn itemOffset(r: *Resolver, file: FileId, item: u32) Error!?u32 {
        return (try r.ctx.get(syntax.ItemSummaries, file)).items[item].offset;
    }

    /// Start offset of a container in the file (like `itemOffset`, independent of the parse result)
    pub fn containerOffset(r: *Resolver, ns: Namespace) Error!?u32 {
        const s = try r.ctx.get(syntax.ItemSummaries, ns.file);
        if (ns.container >= s.container_offsets.len) return null;
        return s.container_offsets[ns.container];
    }

    /// Container defined in the body of member `item`, at offset `rel` from the member's start
    pub fn containerAt(r: *Resolver, file: FileId, item: u32, rel: u32) Error!?Namespace {
        const tree = try r.itemTree(file);
        const rels = try r.ctx.get(syntax.ContainerRels, file);
        for (tree.containers, rels, 0..) |c, offset, i| {
            if (c.parent_item != item) continue;
            if (offset == rel) return .{ .file = file, .container = @intCast(i) };
        }
        return null;
    }

    /// Offset of container `ns`, defined in a body, relative to the start of its enclosing member
    pub fn containerRel(r: *Resolver, ns: Namespace) Error!?u32 {
        const rels = try r.ctx.get(syntax.ContainerRels, ns.file);
        return if (ns.container < rels.len) rels[ns.container] else null;
    }

    /// Whether the member may mention name `name` (with false positives): a coarse filter before
    /// building the Body
    pub fn mayMention(r: *Resolver, file: FileId, item: u32, name: []const u8) Error!bool {
        const names = try r.ctx.get(syntax.ItemNames, file);
        return (syntax.ItemSummary{ .offset = null, .names = names[item] }).mayMention(name);
    }

    pub fn containerNode(r: *Resolver, ns: Namespace) Error!?SyntaxNode {
        const tree = try r.itemTree(ns.file);
        return (try r.ctx.get(syntax.FileAstIdMap, ns.file)).get(tree.containers[ns.container].ast_id);
    }

    // ── Name lookup ──────────────────────────────────────────────────

    /// Resolves a name at `scope` of BodyOwner `item`
    pub fn resolveName(r: *Resolver, file: FileId, item: u32, b: *const Body, scope: Body.ScopeId, name: []const u8) Error!?Def {
        if (b.lookup(scope, name)) |binding| return .{ .local = .{ .file = file, .item = item, .binding = binding } };
        const def = try r.resolveContainerName(file, item, name);
        // A container-level variable does not see the declaration it initializes: `const x = x;`
        // is an error. A function body may refer to the function itself (`fn f() { _ = f; }`).
        if (def) |d| switch (d) {
            .item => |it| if (it.file == file and it.item == item) switch ((try r.itemTree(file)).items[item].kind) {
                .@"const", .@"var" => return null,
                else => {},
            },
            .local, .file => {},
        };
        return def;
    }

    /// Container-level names: member declarations and, when the container is defined in a member's
    /// body, the local names of that member visible at the container's position.
    /// Used at positions without a Body local scope (such as the name in a decltest `test helper`).
    pub fn resolveContainerName(r: *Resolver, file: FileId, item: u32, name: []const u8) Error!?Def {
        return r.resolveInContainer(file, (try r.itemTree(file)).items[item].container, name);
    }

    /// Names visible between the members of container `container_index` (such as at the position of
    /// a member declaration), looked up as in `resolveContainerName`.
    pub fn resolveInContainer(r: *Resolver, file: FileId, container_index: u32, name: []const u8) Error!?Def {
        const tree = try r.itemTree(file);
        var container = container_index;
        while (true) {
            if (lookupDecl(tree, container, name)) |m| return .{ .item = .{ .file = file, .item = m } };
            // The container is defined in a member's body: continue with the local names of that
            // member visible at the container's position
            const parent = tree.containers[container].parent_item orelse return null;
            if (try r.localAtContainer(file, parent, container, name)) |def| return def;
            container = tree.items[parent].container;
        }
    }

    fn localAtContainer(r: *Resolver, file: FileId, parent: u32, container: u32, name: []const u8) Error!?Def {
        const rel = try r.containerRel(.{ .file = file, .container = container }) orelse return null;
        const pb = try r.body(file, parent);
        const binding = pb.lookup(pb.scopeAt(rel), name) orelse return null;
        return .{ .local = .{ .file = file, .item = parent, .binding = binding } };
    }

    /// Members of a container that can be referenced directly by name (declarations; fields are not
    /// names in scope)
    pub fn lookupDecl(tree: *const ItemTree, container: u32, name: []const u8) ?u32 {
        return tree.lookupDecl(container, name);
    }

    /// `ns.name`: declarations, and for enums also their fields (`E.a`). `from` is the file of
    /// the member access: a declaration that is not `pub` is visible only from its own file.
    pub fn memberDef(r: *Resolver, ns: Namespace, from: FileId, name: []const u8) Error!?Def {
        const tree = try r.itemTree(ns.file);
        if (ns.container >= tree.containers.len) return null;
        if (lookupDecl(tree, ns.container, name)) |m| {
            if (ns.file != from and !tree.items[m].flags.is_pub) return null;
            return .{ .item = .{ .file = ns.file, .item = m } };
        }
        if (tree.containers[ns.container].kind == .@"enum") {
            for (tree.containerMembers(ns.container)) |m| {
                const it = tree.items[m];
                if (it.kind == .field and it.name != null and std.mem.eql(u8, it.name.?, name)) return .{ .item = .{ .file = ns.file, .item = m } };
            }
        }
        return null;
    }

    /// The definition an alias like `const f = a.b.c;` ultimately points to; `def` itself when it
    /// is not an alias
    pub fn aliasTarget(r: *Resolver, def: Def) Error!Def {
        var cur = def;
        for (0..max_depth) |_| cur = try r.aliasStep(cur) orelse return cur;
        return cur;
    }

    /// The definition a container-level alias `const f = name;` / `const f = a.b.c;` directly
    /// points to (one step of `aliasTarget`); null when `def` is not such an alias or its value
    /// cannot be resolved statically
    pub fn aliasStep(r: *Resolver, def: Def) Error!?Def {
        const it = switch (def) {
            .item => |it| it,
            else => return null,
        };
        if ((try r.itemTree(it.file)).items[it.item].kind != .@"const") return null;
        const b = try r.body(it.file, it.item);
        const value = b.value orelse return null;
        return switch (b.expr(value)) {
            .name_ref => |n| if (b.nameRefIsBuiltin(value)) null else try r.resolveName(it.file, it.item, b, b.expr_scopes[@backingInt(value)], n),
            .field_access => |fa| if (try r.evalNamespace(it.file, it.item, b, fa.lhs)) |ns| try r.memberDef(ns, it.file, fa.field orelse return null) else null,
            else => null,
        };
    }

    // ── Namespace evaluation ─────────────────────────────────────────

    /// The namespace a definition points to (`const x = @import(...)`, `const S = struct {...}`,
    /// aliases, etc.)
    pub fn namespaceOf(r: *Resolver, def: Def) Error!?Namespace {
        return r.namespaceOfDepth(def, 0);
    }

    fn namespaceOfDepth(r: *Resolver, def: Def, depth: u32) Error!?Namespace {
        if (depth > max_depth) return null;
        switch (def) {
            .file => |f| return if (r.isZon(f)) null else .{ .file = f, .container = 0 },
            .item => |it| {
                const tree = try r.itemTree(it.file);
                switch (tree.items[it.item].kind) {
                    .@"const", .@"var" => {},
                    else => return null,
                }
                const b = try r.body(it.file, it.item);
                const value = b.value orelse return null;
                return r.evalDepth(it.file, it.item, b, value, depth + 1);
            },
            .local => |l| {
                const b = try r.body(l.file, l.item);
                const binding = b.binding(l.binding);
                // A `var` (a `comptime var` holding a type) can be assigned after its
                // initializer: only inference knows its value at a use
                if (binding.kind == .local_var) return null;
                const init = binding.init orelse return null;
                return r.evalDepth(l.file, l.item, b, init, depth + 1);
            },
        }
    }

    /// The namespace an expression evaluates to
    pub fn evalNamespace(r: *Resolver, file: FileId, item: u32, b: *const Body, e: Body.ExprId) Error!?Namespace {
        return r.evalDepth(file, item, b, e, 0);
    }

    fn evalDepth(r: *Resolver, file: FileId, item: u32, b: *const Body, e: Body.ExprId, depth: u32) Error!?Namespace {
        if (depth > max_depth) return null;
        switch (b.expr(e)) {
            .name_ref => |name| {
                if (b.nameRefIsBuiltin(e)) return null;
                const def = try r.resolveName(file, item, b, b.expr_scopes[@backingInt(e)], name) orelse return null;
                return r.namespaceOfDepth(def, depth + 1);
            },
            .field_access => |fa| {
                const ns = try r.evalDepth(file, item, b, fa.lhs, depth + 1) orelse return null;
                const def = try r.memberDef(ns, file, fa.field orelse return null) orelse return null;
                return r.namespaceOfDepth(def, depth + 1);
            },
            .builtin_call => |call| {
                if (std.mem.eql(u8, call.name, "@import")) {
                    const target = try r.importTarget(file, b, call.args) orelse return null;
                    return r.namespaceOfDepth(.{ .file = target }, depth + 1);
                }
                if (std.mem.eql(u8, call.name, "@This")) {
                    return .{ .file = file, .container = (try r.itemTree(file)).items[item].container };
                }
                return null;
            },
            .container => return r.containerAt(file, item, b.range(e).start),
            .@"comptime" => |inner| return r.evalDepth(file, item, b, inner, depth + 1),
            else => return null,
        }
    }

    // ── import ───────────────────────────────────────────────────────

    /// Target file of `@import(args)`
    pub fn importTarget(r: *Resolver, file: FileId, b: *const Body, args: []const Body.ExprId) Error!?FileId {
        return r.resolveImport(file, r.importName(b, args) orelse return null);
    }

    /// All targets of `@import(args)` (see `resolveImportTargets`)
    pub fn importTargets(r: *Resolver, file: FileId, b: *const Body, args: []const Body.ExprId) Error![]const FileId {
        return r.resolveImportTargets(file, r.importName(b, args) orelse return &.{});
    }

    /// The argument string of `@import(args)`
    fn importName(r: *Resolver, b: *const Body, args: []const Body.ExprId) ?[]const u8 {
        if (args.len != 1) return null;
        const raw = switch (b.expr(args[0])) {
            .literal => |text| text,
            else => return null,
        };
        return stringValue(r.arena, raw);
    }

    pub fn resolveImport(r: *Resolver, file: FileId, name: []const u8) Error!?FileId {
        if (std.mem.endsWith(u8, name, ".zig") or std.mem.endsWith(u8, name, ".zon")) {
            return r.resolvePathOrModuleImport(try r.ctx.get(ModuleGraph.Input, {}), file, name);
        }
        if (r.context) |c| if (ModuleGraph.isContextName(name)) {
            const targets = try r.ctx.get(ModuleGraph.ContextImports, .{ .file = file, .context = c });
            for (ModuleGraph.ContextImports.names, targets) |n, t| if (std.mem.eql(u8, n, name)) return t;
        };
        // Through the file's import table: depends only on the part relevant to this file
        // (see `FileImports`)
        if ((try r.ctx.get(ModuleGraph.FileImports, file)).get(name)) |target| return target;
        const graph = try r.ctx.get(ModuleGraph.Input, {}) orelse return null;
        return graph.importTarget(file, name);
    }

    /// Resolves a `.zig` / `.zon` import name in `file` using the highest-priority module that
    /// accepts it: each module checks its named import table before treating the name as a
    /// relative path under that module's root directory. A named module whose root is unknown
    /// returns null rather than falling back to a sibling file.
    fn resolvePathOrModuleImport(r: *Resolver, graph: ?*const ModuleGraph, file: FileId, name: []const u8) Error!?FileId {
        const g = graph orelse return r.resolveUnrestrictedRelative(file, name);
        const e = g.entry(file) orelse return r.resolveUnrestrictedRelative(file, name);
        var rel_resolved = false;
        var rel_path: ?[]const u8 = null;
        for ([_][]const u32{ &.{e.module}, e.others }) |modules| for (modules) |m| {
            if (g.moduleImport(m, name)) |target_mod| return g.modules[target_mod].root;
            if (!rel_resolved) {
                rel_resolved = true;
                if (std.fs.path.dirname(r.vfs().path(file))) |dir| {
                    rel_path = try Vfs.resolve(.native, r.arena, dir, name);
                }
            }
            const target = rel_path orelse continue;
            const mdir = r.moduleDir(g, e, m) orelse continue;
            if (r.vfs().isUnder(target, mdir)) return try r.vfs().intern(target);
        };
        return null;
    }

    /// Resolves all distinct targets of a `.zig` / `.zon` import name across every module `file`
    /// belongs to, in module priority order: modules that define `name` in their import table
    /// contribute their module root (without falling back to a relative file), and modules that
    /// do not contribute the relative path if it stays under that module's root directory.
    fn resolvePathOrModuleTargets(r: *Resolver, graph: ?*const ModuleGraph, file: FileId, name: []const u8) Error![]const FileId {
        const g = graph orelse {
            const target = try r.resolveUnrestrictedRelative(file, name) orelse return &.{};
            return r.arena.dupe(FileId, &.{target});
        };
        const e = g.entry(file) orelse {
            const target = try r.resolveUnrestrictedRelative(file, name) orelse return &.{};
            return r.arena.dupe(FileId, &.{target});
        };
        var targets: std.ArrayList(FileId) = .empty;
        var rel_resolved = false;
        var rel_path: ?[]const u8 = null;
        var rel_file: ?FileId = null;
        for ([_][]const u32{ &.{e.module}, e.others }) |modules| for (modules) |m| {
            const target: FileId = if (g.moduleImport(m, name)) |target_mod|
                g.modules[target_mod].root orelse continue
            else blk: {
                if (!rel_resolved) {
                    rel_resolved = true;
                    if (std.fs.path.dirname(r.vfs().path(file))) |dir| {
                        rel_path = try Vfs.resolve(.native, r.arena, dir, name);
                    }
                }
                const path = rel_path orelse continue;
                const mdir = r.moduleDir(g, e, m) orelse continue;
                if (!r.vfs().isUnder(path, mdir)) continue;
                if (rel_file == null) rel_file = try r.vfs().intern(path);
                break :blk rel_file.?;
            };
            if (std.mem.indexOfScalar(FileId, targets.items, target) == null) try targets.append(r.arena, target);
        };
        return targets.items;
    }

    /// Relative import resolution for a file outside the module graph (build scripts are rooted
    /// at the build root, single-file roots are computed from imports, so their imports are not
    /// confined to a single module directory here)
    fn resolveUnrestrictedRelative(r: *Resolver, file: FileId, name: []const u8) Error!?FileId {
        const dir = std.fs.path.dirname(r.vfs().path(file)) orelse return null;
        const target = try Vfs.resolve(.native, r.arena, dir, name) orelse return null;
        return try r.vfs().intern(target);
    }

    /// Directory of the root file of module `m` for a relative-import boundary check: the compiler
    /// reports `import of file outside module path` when a relative import leaves it
    fn moduleDir(r: *Resolver, g: *const ModuleGraph, e: ModuleGraph.FileEntry, m: u32) ?[]const u8 {
        const root: ?FileId = if (m == ModuleGraph.std_module) blk: {
            // The standard library can have its own root in the compilation that reached the file
            // (its `zig_lib_dir`)
            const c = e.compile orelse break :blk g.std_root;
            if (c >= g.compiles.len) break :blk g.std_root;
            break :blk g.compiles[c].std_root orelse g.std_root;
        } else g.modules[m].root;
        return std.fs.path.dirname(r.vfs().path(root orelse return null));
    }

    /// The file `@embedFile(path)` in `file` reads: context names (`std`, `builtin`, `root`) use
    /// the module graph; otherwise the primary module's import table takes precedence over a
    /// relative file (returning null rather than falling back to a sibling file when that named
    /// module's root is unknown). When the primary module treats `path` as a relative file that
    /// does not exist and another module `file` belongs to imports `path` by name (such as a lazy
    /// test-only anonymous embed), secondary modules are checked in priority order
    /// (`ModuleGraph.importTarget`, so an earlier secondary module with an unknown root still wins
    /// over later ones).
    pub fn embedTarget(r: *Resolver, file: FileId, path: []const u8) Error!?FileId {
        if (try r.ctx.get(ModuleGraph.Input, {})) |graph| {
            if (ModuleGraph.isContextName(path)) return graph.importTarget(file, path);
            if (graph.entry(file)) |e| {
                if (graph.moduleImport(e.module, path)) |m| return graph.modules[m].root;
                if (e.others.len > 0 and graph.hasModuleImport(file, path)) {
                    if (try r.relativeFile(file, path)) |rel| {
                        if (try r.fileExists(rel)) return rel;
                    }
                    return graph.importTarget(file, path);
                }
            }
        }
        return r.relativeFile(file, path);
    }

    fn fileExists(r: *Resolver, target: FileId) Error!bool {
        const source = try r.ctx.get(syntax.SourceText, target);
        return source.owned or try r.ctx.get(database.inputs.FileText, target) != null;
    }

    /// The file at relative path `path` in the directory of `file` (`@embedFile`); null for
    /// absolute paths (the compiler rejects them)
    pub fn relativeFile(r: *Resolver, file: FileId, path: []const u8) Error!?FileId {
        if (std.fs.path.isAbsolute(path)) return null;
        const dir = std.fs.path.dirname(r.vfs().path(file)) orelse return null;
        return try r.vfs().intern(try std.fs.path.join(r.arena, &.{ dir, path }));
    }

    /// All targets of `@import(name)` in a file: there are several when the modules the file
    /// belongs to resolve `name` to different files (named module imports or, for `.zig` / `.zon`
    /// names not in a module's import table, a relative path), ordered by module priority without
    /// duplicates, with the result of `resolveImport` first when it is non-null. `@import("root")`
    /// in a file outside the module graph, which name resolution leaves unknown, has the files
    /// that may be compiled as its root (see `singleFileRoots`). Reads the module graph directly,
    /// without `FileImports` cutting off other changes; meant for requests such as goto, and must
    /// not be used in inference. `FileImportTargets` resolves all strings of a file at once and
    /// memoizes them.
    pub fn resolveImportTargets(r: *Resolver, file: FileId, name: []const u8) Error![]const FileId {
        const graph = try r.ctx.get(ModuleGraph.Input, {});
        if (std.mem.endsWith(u8, name, ".zig") or std.mem.endsWith(u8, name, ".zon")) {
            return r.resolvePathOrModuleTargets(graph, file, name);
        }
        const g = graph orelse return &.{};
        const targets = try g.importTargets(r.arena, file, name);
        if (targets.len == 0 and std.mem.eql(u8, name, "root") and g.entry(file) == null) return r.singleFileRoots(g, file);
        return targets;
    }

    /// The targets of the `@import` strings of `file` in import-string order (see
    /// `FileImportTargets`)
    pub fn importTargetsTable(r: *Resolver, file: FileId) Error!FileImportTargets.Value {
        return r.ctx.get(FileImportTargets, file);
    }

    /// The files that may be the root module of `file`, a file outside the module graph: such a
    /// file is compiled on its own as the root module (single-file mode compiles it with
    /// `zig build-obj`; `zig run` does the same), or imported through relative paths by a file
    /// compiled so. These are the files outside the module graph (among the user's source files)
    /// that reach `file` through relative imports and that no such file imports; `file` itself
    /// when there is none. `zig test` makes the test runner the root instead, so inference keeps
    /// `@import("root")` unknown there.
    fn singleFileRoots(r: *Resolver, graph: *const ModuleGraph, file: FileId) Error![]const FileId {
        // The files outside the module graph, with the files among them importing each
        var importers: std.AutoArrayHashMapUnmanaged(FileId, std.ArrayList(FileId)) = .empty;
        try importers.put(r.arena, file, .empty);
        for (try r.ctx.get(database.inputs.WorkspaceFiles, {})) |f| {
            if (graph.entry(f) == null) try importers.put(r.arena, f, .empty);
        }
        for (importers.keys()) |f| for ((try r.ctx.get(FileIndex.ImportStrings, f)).imports) |s| {
            if (!std.mem.endsWith(u8, s, ".zig")) continue;
            const to = importers.getPtr(try r.resolveImport(f, s) orelse continue) orelse continue;
            try to.append(r.arena, f);
        };
        var reached: std.AutoArrayHashMapUnmanaged(FileId, void) = .empty;
        try reached.put(r.arena, file, {});
        var roots: std.ArrayList(FileId) = .empty;
        var i: usize = 0;
        while (i < reached.count()) : (i += 1) {
            const f = reached.keys()[i];
            const from = importers.get(f).?;
            if (from.items.len == 0) try roots.append(r.arena, f);
            for (from.items) |x| try reached.put(r.arena, x, {});
        }
        if (roots.items.len == 0) try roots.append(r.arena, file);
        return roots.items;
    }

    /// The members `name` of `lhs` (an expression in `b`, the body of member `item` in `file`)
    /// when `lhs` names an `@import` or a nested member path on one (directly or through
    /// constants) that name resolution leaves unresolved but `resolveImportTargets` resolves
    /// (`@import("root")` in a file outside the module graph, or a primary rootless named import
    /// with a secondary target): the member in each target, without duplicates. Like
    /// `resolveImportTargets`, meant for requests such as goto and references, and must not be
    /// used in inference.
    pub fn unresolvedImportMembers(r: *Resolver, file: FileId, item: u32, b: *const Body, lhs: Body.ExprId, name: []const u8) Error![]const Def {
        const Step = struct { name: []const u8, from: FileId };
        var steps: std.ArrayList(Step) = .empty;
        try steps.append(r.arena, .{ .name = name, .from = file });
        var cur_file = file;
        var cur_item = item;
        var cur_body = b;
        var cur = lhs;
        for (0..max_depth) |_| switch (cur_body.expr(cur)) {
            .field_access => |fa| {
                try steps.append(r.arena, .{ .name = fa.field orelse return &.{}, .from = cur_file });
                cur = fa.lhs;
            },
            .name_ref => |n| {
                if (cur_body.nameRefIsBuiltin(cur)) return &.{};
                switch (try r.resolveName(cur_file, cur_item, cur_body, cur_body.expr_scopes[@backingInt(cur)], n) orelse return &.{}) {
                    .item => |it| {
                        if ((try r.itemTree(it.file)).items[it.item].kind != .@"const") return &.{};
                        cur_file = it.file;
                        cur_item = it.item;
                        cur_body = try r.body(it.file, it.item);
                        cur = cur_body.value orelse return &.{};
                    },
                    .local => |l| {
                        cur_file = l.file;
                        cur_item = l.item;
                        cur_body = try r.body(l.file, l.item);
                        const bind = cur_body.binding(l.binding);
                        if (bind.kind != .local_const) return &.{};
                        cur = bind.init orelse return &.{};
                    },
                    .file => return &.{},
                }
            },
            .builtin_call => |call| {
                if (!std.mem.eql(u8, call.name, "@import") or try r.importTarget(cur_file, cur_body, call.args) != null) return &.{};
                std.mem.reverse(Step, steps.items);
                var out: std.ArrayList(Def) = .empty;
                targets: for (try r.importTargets(cur_file, cur_body, call.args)) |t| {
                    if (r.isZon(t)) continue;
                    var ns: Namespace = .{ .file = t, .container = 0 };
                    for (steps.items[0 .. steps.items.len - 1]) |step| {
                        const def = try r.memberDef(ns, step.from, step.name) orelse continue :targets;
                        ns = try r.namespaceOf(def) orelse continue :targets;
                    }
                    const last = steps.items[steps.items.len - 1];
                    const def = try r.memberDef(ns, last.from, last.name) orelse continue;
                    for (out.items) |x| {
                        if (std.meta.eql(x, def)) break;
                    } else try out.append(r.arena, def);
                }
                return out.items;
            },
            else => return &.{},
        };
        return &.{};
    }

    /// The definitions that `def` corresponds to in the other modules of `file`: when `def` is in
    /// the file that `file` imports under a name whose target differs between the modules `file`
    /// belongs to (the highest-priority target, see `resolveImportTargets`), the definition at the
    /// same member path (`Mode.fast` for a field `fast` of `const Mode = enum {...}`) in each other
    /// target, in module priority order; the other targets themselves for `def` the file. Code in
    /// `file` compiled as another module reaches those through the same names, while name
    /// resolution and inference use the highest-priority module. Empty when `def` is not in such a
    /// file, or is not reached by a path of names (a container returned by a function). Like
    /// `resolveImportTargets`, meant for requests such as goto, and must not be used in inference.
    pub fn moduleAlternatives(r: *Resolver, file: FileId, def: Def) Error![]const Def {
        const def_file = switch (def) {
            .item => |it| it.file,
            .file => |f| f,
            .local => return &.{},
        };
        // A file in a single module imports one target under each name
        const graph = try r.ctx.get(ModuleGraph.Input, {}) orelse return &.{};
        if ((graph.entry(file) orelse return &.{}).others.len == 0) return &.{};
        var out: std.ArrayList(Def) = .empty;
        var path: ?[]const []const u8 = null;
        const table = try r.importTargetsTable(file);
        for (0..table.count()) |i| {
            const targets = table.of(i);
            if (targets.len < 2 or targets[0] != def_file) continue;
            const names = path orelse switch (def) {
                .item => |it| try r.memberPath(it.file, it.item) orelse return &.{},
                else => &.{},
            };
            path = names;
            for (targets[1..]) |t| {
                const alt: Def = switch (def) {
                    .item => |it| try r.memberAtPath(t, names, (try r.itemTree(it.file)).items[it.item].kind == .field) orelse continue,
                    else => .{ .file = t },
                };
                for (out.items) |x| {
                    if (std.meta.eql(x, alt)) break;
                } else try out.append(r.arena, alt);
            }
        }
        return out.items;
    }

    /// The definitions that the name or member access `e` (an expression in `b`, the body of
    /// member `item` in `file`) refers to in the other modules: when `e`, through constants, is a
    /// path of member names on an `@import` whose targets differ between the modules of the file
    /// containing that import (`cfg.sub.value` with `const cfg = @import("cfg")`), the member at
    /// the same path in each other target, in module priority order; the other targets themselves
    /// for a path that is only the import. Unlike `moduleAlternatives`, which starts from the
    /// definition, the path is taken from the expression, so the member may be in a file reached
    /// past the import (`sub` importing a different file in each target). Empty when `e` is not
    /// such a path. Like `resolveImportTargets`, meant for requests such as goto, and must not be
    /// used in inference.
    pub fn pathAlternatives(r: *Resolver, file: FileId, item: u32, b: *const Body, e: Body.ExprId) Error![]const Def {
        var names: std.ArrayList([]const u8) = .empty;
        var cur_file = file;
        var cur_item = item;
        var cur_body = b;
        var cur = e;
        for (0..max_depth) |_| switch (cur_body.expr(cur)) {
            .field_access => |fa| {
                try names.append(r.arena, fa.field orelse return &.{});
                cur = fa.lhs;
            },
            .name_ref => |n| {
                if (cur_body.nameRefIsBuiltin(cur)) return &.{};
                switch (try r.resolveName(cur_file, cur_item, cur_body, cur_body.expr_scopes[@backingInt(cur)], n) orelse return &.{}) {
                    .item => |it| {
                        if ((try r.itemTree(it.file)).items[it.item].kind != .@"const") return &.{};
                        cur_file = it.file;
                        cur_item = it.item;
                        cur_body = try r.body(it.file, it.item);
                        cur = cur_body.value orelse return &.{};
                    },
                    .local => |l| {
                        cur_file = l.file;
                        cur_item = l.item;
                        cur_body = try r.body(l.file, l.item);
                        const bind = cur_body.binding(l.binding);
                        if (bind.kind != .local_const) return &.{};
                        cur = bind.init orelse return &.{};
                    },
                    .file => return &.{},
                }
            },
            .builtin_call => |call| {
                if (!std.mem.eql(u8, call.name, "@import")) return &.{};
                // A file in a single module imports one target under each name
                const graph = try r.ctx.get(ModuleGraph.Input, {}) orelse return &.{};
                if ((graph.entry(cur_file) orelse return &.{}).others.len == 0) return &.{};
                const targets = try r.importTargets(cur_file, cur_body, call.args);
                if (targets.len < 2) return &.{};
                std.mem.reverse([]const u8, names.items);
                var out: std.ArrayList(Def) = .empty;
                for (targets[1..]) |t| {
                    // A container cannot have a field and a declaration of the same name
                    const alt: Def = if (names.items.len == 0)
                        .{ .file = t }
                    else
                        try r.memberAtPath(t, names.items, false) orelse try r.memberAtPath(t, names.items, true) orelse continue;
                    for (out.items) |x| {
                        if (std.meta.eql(x, alt)) break;
                    } else try out.append(r.arena, alt);
                }
                return out.items;
            },
            else => return &.{},
        };
        return &.{};
    }

    /// The names leading from the root of the file to member `item`, outermost first; null when a
    /// container on the way is not the value of a `const` declaration (`const S = struct {...}`)
    fn memberPath(r: *Resolver, file: FileId, item: u32) Error!?[]const []const u8 {
        const tree = try r.itemTree(file);
        var names: std.ArrayList([]const u8) = .empty;
        var cur = item;
        for (0..max_depth) |_| {
            try names.append(r.arena, tree.items[cur].name orelse return null);
            const c = tree.items[cur].container;
            if (c == 0) {
                std.mem.reverse([]const u8, names.items);
                return names.items;
            }
            const p = tree.containers[c].parent_item orelse return null;
            if (tree.items[p].kind != .@"const") return null;
            const rel_c = try r.containerRel(.{ .file = file, .container = c }) orelse return null;
            const b = try r.body(file, p);
            const v = b.value orelse return null;
            if (b.range(v).start != rel_c) return null;
            cur = p;
        }
        return null;
    }

    /// The member at `path` (see `memberPath`) in `file`, the containers on the way evaluated as
    /// for member access; the last name is a field when `field` is set, else a declaration
    fn memberAtPath(r: *Resolver, file: FileId, path: []const []const u8, field: bool) Error!?Def {
        if (path.len == 0) return null;
        var ns: Namespace = .{ .file = file, .container = 0 };
        for (path[0 .. path.len - 1]) |name| {
            // A structural traversal of the same path in another module: the names are not
            // written at a use site, so visibility is that of each namespace itself
            ns = try r.namespaceOf(try r.memberDef(ns, ns.file, name) orelse return null) orelse return null;
        }
        const last = path[path.len - 1];
        const tree = try r.itemTree(ns.file);
        if (ns.container >= tree.containers.len) return null;
        if (!field) return .{ .item = .{ .file = ns.file, .item = lookupDecl(tree, ns.container, last) orelse return null } };
        for (tree.containerMembers(ns.container)) |m| {
            const it = tree.items[m];
            if (it.kind == .field and it.name != null and std.mem.eql(u8, it.name.?, last)) return .{ .item = .{ .file = ns.file, .item = m } };
        }
        return null;
    }

    // ── Positions ────────────────────────────────────────────────────

    /// The innermost member containing `offset` (`inclusive_end`: a cursor at the end of the member
    /// also counts)
    pub fn ownerAt(r: *Resolver, file: FileId, offset: u32, inclusive_end: bool) Error!?u32 {
        // `AstIdMap.items` is parallel to `ItemTree.items`: each entry is the node of that item's
        // AstId
        const map = try r.ctx.get(syntax.FileAstIdMap, file);
        var best: ?u32 = null;
        var best_len: u32 = std.math.maxInt(u32);
        for (map.items, 0..) |node, i| {
            const range = node.range();
            const inside = range.start <= offset and (offset < range.end or (inclusive_end and offset == range.end));
            if (inside and range.end - range.start < best_len) {
                best = @intCast(i);
                best_len = range.end - range.start;
            }
        }
        return best;
    }

    /// Whether the member's container allows fields written as just a name (enums, unions; this
    /// determines where a field's name is)
    pub fn inEnum(r: *Resolver, file: FileId, item: u32) Error!bool {
        const tree = try r.itemTree(file);
        return ItemTree.bareFieldNames(tree.containers[tree.items[item].container].kind);
    }

    /// The file and name position of a definition (the start of the file for a file)
    pub fn location(r: *Resolver, def: Def) Error!?struct { file: FileId, start: u32, end: u32 } {
        switch (def) {
            .file => |f| return .{ .file = f, .start = 0, .end = 0 },
            .item => |it| {
                const node = try r.itemNode(it.file, it.item) orelse return null;
                if (ast.memberName(node, try r.inEnum(it.file, it.item))) |t| return .{ .file = it.file, .start = t.offset, .end = t.offset + @as(u32, @intCast(t.text.len)) };
                return .{ .file = it.file, .start = node.offset, .end = node.offset };
            },
            .local => |l| {
                const node = try r.itemNode(l.file, l.item) orelse return null;
                const range = (try r.body(l.file, l.item)).binding(l.binding).range;
                return .{ .file = l.file, .start = node.offset + range.start, .end = node.offset + range.end };
            },
        }
    }
};

/// One cached import graph and the exact scope (contents and order) it was built for
pub const ImportGraphCache = struct {
    scope: []const FileId,
    /// The compilation `@import("std")` and friends resolved in (see `Resolver.context`)
    context: ?u32,
    graph: ImportGraph,
};

/// Reverse and forward `@import` edges over the files in a scope and the files they reach (see
/// `search.importers`). Does not depend on the target, so the importers of every file in one scope
/// can share it; the forward edges give the closure from any node without resolving imports again
/// (see `search.reachable`).
pub const ImportGraph = struct {
    /// Files in scope first (indices below `scope_len`), followed by the reachable files outside
    /// the scope
    nodes: []const FileId,
    scope_len: u32,
    /// Importers of `nodes[i]`: `edges[edge_starts[i]..edge_starts[i + 1]]`, in the order the
    /// imports were found
    edge_starts: []const u32,
    edges: []const FileId,
    /// Files `nodes[i]` imports: `forward_edges[forward_starts[i]..forward_starts[i + 1]]`, in the
    /// order the imports were found
    forward_starts: []const u32,
    forward_edges: []const FileId,
    /// Index of each file in `nodes`
    index: std.AutoHashMapUnmanaged(FileId, u32),

    /// The graph is allocated with `a`; temporary data with `r.arena`
    pub fn build(a: Allocator, r: *Resolver, scope: []const FileId) Error!ImportGraph {
        const temp = r.arena;
        var nodes: std.AutoArrayHashMapUnmanaged(FileId, void) = .empty;
        var forward: std.ArrayList(std.ArrayList(FileId)) = .empty;
        for (scope) |f| {
            const gop = try nodes.getOrPut(temp, f);
            if (!gop.found_existing) try forward.append(temp, .empty);
        }
        const scope_len: u32 = @intCast(nodes.count());
        // Imported file → the files importing it
        var reverse: std.AutoHashMapUnmanaged(FileId, std.ArrayList(FileId)) = .empty;
        var n: usize = 0;
        while (n < nodes.count()) : (n += 1) {
            const f = nodes.keys()[n];
            // Every module the file belongs to may import a different file under a name
            for ((try r.importTargetsTable(f)).targets) |to| {
                try forward.items[n].append(temp, to);
                const gop = try reverse.getOrPut(temp, to);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(temp, f);
                const node = try nodes.getOrPut(temp, to);
                if (!node.found_existing) try forward.append(temp, .empty);
            }
        }
        const keys = try a.dupe(FileId, nodes.keys());
        const edge_starts = try a.alloc(u32, keys.len + 1);
        var edge_count: usize = 0;
        var it = reverse.valueIterator();
        while (it.next()) |from| edge_count += from.items.len;
        var edges: std.ArrayList(FileId) = try .initCapacity(a, edge_count);
        const forward_starts = try a.alloc(u32, keys.len + 1);
        var forward_count: usize = 0;
        for (forward.items) |targets| forward_count += targets.items.len;
        var forward_edges: std.ArrayList(FileId) = try .initCapacity(a, forward_count);
        var index: std.AutoHashMapUnmanaged(FileId, u32) = .empty;
        try index.ensureTotalCapacity(a, @intCast(keys.len));
        for (keys, 0..) |f, i| {
            edge_starts[i] = @intCast(edges.items.len);
            if (reverse.get(f)) |from| edges.appendSliceAssumeCapacity(from.items);
            forward_starts[i] = @intCast(forward_edges.items.len);
            forward_edges.appendSliceAssumeCapacity(forward.items[i].items);
            index.putAssumeCapacity(f, @intCast(i));
        }
        edge_starts[keys.len] = @intCast(edges.items.len);
        forward_starts[keys.len] = @intCast(forward_edges.items.len);
        return .{ .nodes = keys, .scope_len = scope_len, .edge_starts = edge_starts, .edges = edges.items, .forward_starts = forward_starts, .forward_edges = forward_edges.items, .index = index };
    }

    /// See `search.importers`
    pub fn importersOf(g: *const ImportGraph, a: Allocator, target: FileId) Allocator.Error![]const FileId {
        var seen: std.AutoArrayHashMapUnmanaged(FileId, void) = .empty;
        try seen.put(a, target, {});
        var i: usize = 0;
        while (i < seen.count()) : (i += 1) {
            const n = g.index.get(seen.keys()[i]) orelse continue;
            for (g.edges[g.edge_starts[n]..g.edge_starts[n + 1]]) |x| try seen.put(a, x, {});
        }
        var out: std.ArrayList(FileId) = .empty;
        for (seen.keys()) |f| {
            if (f == target or g.index.get(f).? < g.scope_len) try out.append(a, f);
        }
        return out.items;
    }

    pub fn eql(a: *const ImportGraph, b: *const ImportGraph) bool {
        return a.scope_len == b.scope_len and std.mem.eql(FileId, a.nodes, b.nodes) and
            std.mem.eql(u32, a.edge_starts, b.edge_starts) and std.mem.eql(FileId, a.edges, b.edges) and
            std.mem.eql(u32, a.forward_starts, b.forward_starts) and std.mem.eql(FileId, a.forward_edges, b.forward_edges);
    }
};

/// Value of a string literal; null when it is not a valid single-line string
fn stringValue(arena: Allocator, raw: []const u8) ?[]const u8 {
    if (raw.len < 2 or raw[0] != '"') return null;
    return std.zig.string_literal.parseAlloc(arena, raw) catch null;
}

test {
    _ = @import("resolve_test.zig");
}
