//! Call-site seeding: when a generic function body has no concrete instance (abstract parameters,
//! unknown), infer it under the instance from one call site, and hover notes the call site it is
//! based on. The same file is searched first in source order, then other files via the file index;
//! the first call that yields a concrete instance is taken, so the result is deterministic and
//! reproducible.

const std = @import("std");
const engine = @import("../db/engine.zig");
const resolve = @import("../names/resolve.zig");
const Resolver = resolve.Resolver;
const database = @import("../database.zig");
const hir = database.hir;
const Body = @import("../hir/Body.zig");
const queries = @import("../sema/queries.zig");
const infer = @import("../sema/infer.zig");
const eval = @import("../sema/eval.zig");
const value = @import("../sema/value.zig");
const InternPool = @import("../sema/InternPool.zig");
const Index = InternPool.Index;
const TypedValue = InternPool.TypedValue;
const FileId = @import("../base/Vfs.zig").FileId;
const search = @import("search.zig");
const FileIndex = @import("../syntax/FileIndex.zig");

pub const Seed = struct {
    /// Inference result of member `item` under the call-site instance
    res: *const infer.Result,
    /// The instance used
    inst: ?Index,
    /// Position of the call expression; the position of the loop when `iteration` is not null,
    /// of the exit when `exit` is not null
    file: FileId,
    offset: u32,
    /// Inferred for this iteration (0-based) of a loop over a list of types, or for an exit of a
    /// `defer` body (`exit`, see `infer.LoopSeed.exit`)
    iteration: ?u32 = null,
    /// With `iteration`: the iterations of the enclosing loops it is inferred in, outermost first
    enclosing: []const LoopIteration = &.{},
    /// With `iteration`: inferred for the exit at `offset` of the block of a `defer` body
    exit: ?Exit = null,

    /// The `iteration`-th iteration (0-based) of the loop at `offset`, or the exit at `offset`
    /// (`exit`)
    pub const LoopIteration = struct { offset: u32, iteration: u32, exit: ?Exit = null };
    /// An exit that runs a `defer` body: a `return`, `break`, `continue` or `try`, or the end of
    /// the block (`fall_through`); inside `inline for` loops inferred as a whole, the iteration
    /// of each that reaches it, outermost first (see `infer.Result.DeferExit.iterations`)
    pub const Exit = struct { fall_through: bool, iterations: []const LoopIteration = &.{} };
};

/// Result of inferring member `item` (inside some generic function) under the instance of the first
/// call site: the same file is searched first, then the other files of the project that can
/// reference the function, in file order
pub fn find(r: *Resolver, file: FileId, item: u32) resolve.Error!?Seed {
    if (!r.ctx.db.env.callsite_seeding.load(.monotonic)) return null;
    const owner = try r.ownerKey(file, item);
    const found = try r.ctx.get(Query, .{ .owner = owner, .depth = max_depth }) orelse return null;
    return present(r, owner, found);
}

/// The part at the cursor that must resolve to a concrete type: an expression or a local binding
pub const Subject = union(enum) { expr: Body.ExprId, binding: Body.BindingId };

/// One member analysis shares call-site candidates and per-iteration inference; each position
/// chooses among the combinations of call sites and loop iterations.
pub const Refiner = struct {
    r: *Resolver,
    owner: hir.OwnerKey,
    node_offset: u32,
    body: *const Body,
    abstract: Variant,
    candidates: std.ArrayList(Variant) = .empty,
    loaded: u8 = 0,
    stage_ends: [3]usize = @splat(0),
    loop_regions: ?[]const Region = null,

    const Variant = struct {
        res: ?*const infer.Result = null,
        inst: ?Index = null,
        origin: ?Found = null,
        presentation: ?Seed = null,
        loops: std.ArrayList(LoopResults) = .empty,
    };
    const LoopResults = struct {
        region: Region,
        level: ?Level,
        results: []?*const infer.Result,
    };

    pub fn init(r: *Resolver, file: FileId, item: u32, node_offset: u32, body: *const Body, res: *const infer.Result) resolve.Error!Refiner {
        return .{ .r = r, .owner = try r.ownerKey(file, item), .node_offset = node_offset, .body = body, .abstract = .{ .res = res } };
    }

    pub fn at(f: *Refiner, rel: u32, subject: ?Subject) resolve.Error!?Seed {
        if (!f.r.ctx.db.env.callsite_seeding.load(.monotonic)) return null;
        if (subject != null and fits(f.r.ctx.db.env.ip, f.body, f.abstract.res.?, f.abstract.res.?, rel, subject)) return null;
        var fallback: ?Seed = null;
        if (try f.tryVariant(&f.abstract, rel, subject, &fallback)) |s| return s;
        var checked: usize = 0;
        // Each position goes through the same stages independently; deeper candidates warmed up by
        // earlier positions do not change the selection order.
        for (0..3) |stage| {
            if (f.loaded <= stage) {
                switch (stage) {
                    0 => if (try f.r.ctx.get(Query, .{ .owner = f.owner, .depth = max_depth })) |found| try f.add(found),
                    1 => for (try f.r.ctx.get(Instances, .{ .owner = f.owner, .depth = max_depth })) |found| try f.add(found),
                    // All instances: branches that run only in some instances (the prongs of
                    // `switch (@typeInfo(T))`) are refined by them
                    2 => for ((try allFound(f.r, f.owner)).found) |found| try f.add(found),
                    else => unreachable,
                }
                f.stage_ends[stage] = f.candidates.items.len;
                f.loaded += 1;
            }
            while (checked < f.stage_ends[stage]) : (checked += 1) {
                if (try f.tryVariant(&f.candidates.items[checked], rel, subject, &fallback)) |s| return s;
            }
        }
        return fallback;
    }

    fn add(f: *Refiner, found: Found) resolve.Error!void {
        for (f.candidates.items) |candidate| if (candidate.inst == found.inst) return;
        try f.candidates.append(f.r.arena, .{
            .inst = found.inst,
            .origin = found,
        });
    }

    fn presented(f: *Refiner, candidate: *Variant) resolve.Error!?Seed {
        if (candidate.presentation) |cached| return cached;
        const origin = candidate.origin orelse return null;
        candidate.presentation = try present(f.r, f.owner, origin);
        return candidate.presentation;
    }

    fn regions(f: *Refiner) resolve.Error![]const Region {
        if (f.loop_regions) |cached| return cached;
        const out = try allRegions(f.r, f.body);
        f.loop_regions = out;
        return out;
    }

    fn tryVariant(f: *Refiner, candidate: *Variant, rel: u32, subject: ?Subject, fallback: *?Seed) resolve.Error!?Seed {
        const ip = f.r.ctx.db.env.ip;
        const res = candidate.res orelse blk: {
            const inferred = try f.r.ctx.get(queries.Infer, .{ .owner = f.owner, .mode = .full, .inst = candidate.inst });
            candidate.res = inferred;
            break :blk inferred;
        };
        if (fits(ip, f.body, f.abstract.res.?, res, rel, subject) and candidate.origin != null) return f.presented(candidate);
        // The compiler analyzes the body of a loop nested in other loops inferred per iteration
        // once per combination of their iterations: in an iteration of the innermost loop alone,
        // the captures of the enclosing loops have no value
        if (try f.nested(candidate, res, rel, subject)) |s| return s;
        // Pick only the innermost heterogeneous loop containing this position; Infer refines the
        // other captures of the same loop along with it.
        var best: ?LoopResults = null;
        var best_len: u32 = std.math.maxInt(u32);
        for (try f.regions()) |region| {
            const range = region.range;
            if (rel < range.start or rel > range.end or range.end - range.start >= best_len) continue;
            const cached = for (candidate.loops.items) |entry| {
                if (entry.region.same(region)) break entry;
            } else blk: {
                const level = try regionIterations(f.r, f.body, res, region);
                const results = try f.r.arena.alloc(?*const infer.Result, if (level) |l| l.indices.len else 0);
                @memset(results, null);
                const entry: LoopResults = .{ .region = region, .level = level, .results = results };
                try candidate.loops.append(f.r.arena, entry);
                break :blk entry;
            };
            if (cached.results.len == 0) continue;
            best = cached;
            best_len = range.end - range.start;
        }
        if (best) |loop| for (loop.results, 0..) |*result, k| {
            const step = loop.level.?.step(loop.region, k);
            if (result.* == null) result.* = try f.r.ctx.get(queries.Infer, .{
                .owner = f.owner,
                .mode = .full,
                .inst = candidate.inst,
                .loop = step.seed,
            });
            const where = try step.at(f.r, f.body, f.node_offset);
            const s: Seed = .{
                .res = result.*.?,
                .inst = candidate.inst,
                .file = f.owner.file,
                .offset = where.offset,
                .iteration = where.iteration,
                .exit = where.exit,
            };
            if (fits(ip, f.body, f.abstract.res.?, s.res, rel, subject)) return s;
            if (fallback.* == null and !inactiveUnder(f.body, f.abstract.res.?, s.res, rel)) fallback.* = s;
        };
        if (fallback.* == null and !inactiveUnder(f.body, f.abstract.res.?, res, rel)) {
            fallback.* = try f.presented(candidate);
        }
        return null;
    }

    /// The first combination of iterations of the regions containing `rel` (see `Combinations`)
    /// in which the subject is concrete; null when `rel` is not in nested regions.
    fn nested(f: *Refiner, candidate: *Variant, res: *const infer.Result, rel: u32, subject: ?Subject) resolve.Error!?Seed {
        var chain: std.ArrayList(Region) = .empty;
        for (try f.regions()) |region| if (rel >= region.range.start and rel <= region.range.end) try chain.append(f.r.arena, region);
        if (chain.items.len < 2) return null;
        std.mem.sort(Region, chain.items, {}, Region.outerFirst);
        var combos: Combinations = .{ .r = f.r, .owner = f.owner, .body = f.body, .inst = candidate.inst, .chain = chain.items };
        const Check = struct {
            f: *Refiner,
            rel: u32,
            subject: ?Subject,
            fn visit(c: @This(), node: *const infer.Result) bool {
                return fits(c.f.r.ctx.db.env.ip, c.f.body, c.f.abstract.res.?, node, c.rel, c.subject);
            }
        };
        const found = try combos.find(res, Check{ .f = f, .rel = rel, .subject = subject }) orelse return null;
        return try combos.seed(found, f.node_offset);
    }
};

/// Region inferred per iteration: a `for` loop body, or the body of an `inline` switch prong
/// (`prong` is the prong index); or inferred per exit: the body of a `defer` / `errdefer`
/// statement (`exit`, `expr` is the body)
const Region = struct {
    expr: Body.ExprId,
    prong: ?u32 = null,
    exit: bool = false,
    range: Body.Range,

    /// Enclosing regions first: regions containing the same position are nested
    fn outerFirst(_: void, a: Region, b: Region) bool {
        return a.range.end - a.range.start > b.range.end - b.range.start;
    }

    fn same(a: Region, b: Region) bool {
        return a.expr == b.expr and a.prong == b.prong and a.exit == b.exit;
    }
};

/// One step of a combination: the region at `expr` inferred for one iteration or exit (`seed`);
/// `exit` is the exit of a `defer` body region
const Step = struct {
    expr: Body.ExprId,
    seed: infer.LoopSeed,
    exit: ?infer.Result.DeferExit = null,

    /// The iteration or exit the step presents (positions relative to the member start
    /// `node_offset`)
    fn at(s: Step, r: *Resolver, body: *const Body, node_offset: u32) resolve.Error!Seed.LoopIteration {
        if (s.exit) |x| {
            const its = try r.arena.alloc(Seed.LoopIteration, x.iterations.len);
            for (x.iterations, its) |it, *o| o.* = .{ .offset = node_offset + it.loop, .iteration = it.index };
            return .{ .offset = node_offset + x.at, .iteration = s.seed.index, .exit = .{ .fall_through = x.fall_through, .iterations = its } };
        }
        return .{ .offset = node_offset + body.range(s.expr).start, .iteration = s.seed.index };
    }
};

/// The iterations or exits of a region that are inferred separately: the loop variable or prong
/// capture that takes them (an exit seed for a `defer` body region), the seed index of each, and
/// for a `defer` body the exits (parallel to `indices`)
const Level = struct {
    binding: u32,
    indices: []const u32,
    exits: []const infer.Result.DeferExit = &.{},

    /// The step for the `k`-th of `indices`
    fn step(l: Level, region: Region, k: usize) Step {
        return .{
            .expr = region.expr,
            .seed = .{ .binding = l.binding, .index = l.indices[k] },
            .exit = if (region.exit) l.exits[k] else null,
        };
    }
};

/// The iterations or exits of `region` that are inferred separately in the inference `res`; null
/// when they need no separate inference. As in `Refiner`, for a loop the first loop variable that
/// needs it is chosen, and Infer refines the other captures of the same loop along with it.
fn regionIterations(r: *Resolver, body: *const Body, res: *const infer.Result, region: Region) resolve.Error!?Level {
    if (region.exit) {
        var exits: std.ArrayList(infer.Result.DeferExit) = .empty;
        for (res.defer_exits) |x| if (x.body == region.expr) try exits.append(r.arena, x);
        if (exits.items.len < 2) return null;
        const indices = try r.arena.alloc(u32, exits.items.len);
        for (exits.items, indices) |x, *i| i.* = x.index;
        return .{ .binding = infer.LoopSeed.exit(region.expr, 0).binding, .indices = indices, .exits = exits.items };
    }
    if (region.prong) |pi| {
        const sw = body.expr(region.expr).@"switch";
        const n = try prongIterations(r, body, res, sw, pi) orelse return null;
        return .{ .binding = @backingInt(sw.prongs[pi].capture[0]), .indices = try countUp(r, n) };
    }
    const loop = body.expr(region.expr).loop;
    for (loop.capture, 0..) |capture, k| {
        const n = try iterations(r, res, loop, k) orelse continue;
        return .{ .binding = @backingInt(capture), .indices = try countUp(r, n) };
    }
    return null;
}

/// 0, 1, ..., n - 1
fn countUp(r: *Resolver, n: u32) resolve.Error![]const u32 {
    const out = try r.arena.alloc(u32, n);
    for (out, 0..) |*i, k| i.* = @intCast(k);
    return out;
}

/// The combinations of iterations of nested regions inferred per iteration (`chain`, outermost
/// first) under instance `inst`, as the compiler analyzes them: the body of an inner region once
/// per iteration of every enclosing one. Starting from an inference, the outermost region whose
/// iterations it infers separately is inferred for each iteration, and so on inward in each of
/// those inferences (a loop over a list that depends on an outer loop variable is unrolled only in
/// an iteration of that loop).
const Combinations = struct {
    r: *Resolver,
    owner: hir.OwnerKey,
    body: *const Body,
    inst: ?Index,
    chain: []const Region,
    steps: std.ArrayList(Step) = .empty,

    const Combo = struct { res: *const infer.Result, steps: []const Step };

    /// The first inference of a combination, outer iterations first, for which `check.visit`
    /// holds. A partial combination is taken only when none of its refinements holds: the loop
    /// variables of the inner loops are abstract in it, and a type built from their values can
    /// still hold (`[c]u8` is `[_]u8`, whose unknown length depends on no abstract parameter).
    fn find(c: *Combinations, res: *const infer.Result, check: anytype) resolve.Error!?Combo {
        return c.findFrom(res, 0, check);
    }

    fn findFrom(c: *Combinations, res: *const infer.Result, from: usize, check: anytype) resolve.Error!?Combo {
        for (c.chain[from..], from..) |region, k| {
            const level = try regionIterations(c.r, c.body, res, region) orelse continue;
            for (0..level.indices.len) |idx| {
                const node = try c.push(level.step(region, idx));
                if (try c.findFrom(node, k + 1, check)) |found| return found;
                if (check.visit(node)) return .{ .res = node, .steps = try c.r.arena.dupe(Step, c.steps.items) };
                _ = c.steps.pop();
            }
            return null;
        }
        return null;
    }

    /// Every complete combination: no region inside the last one inferred is still inferred as a
    /// whole loop with differing iterations
    fn all(c: *Combinations, res: *const infer.Result, out: *std.ArrayList(Combo)) resolve.Error!void {
        return c.allFrom(res, 0, out);
    }

    fn allFrom(c: *Combinations, res: *const infer.Result, from: usize, out: *std.ArrayList(Combo)) resolve.Error!void {
        for (c.chain[from..], from..) |region, k| {
            const level = try regionIterations(c.r, c.body, res, region) orelse continue;
            for (0..level.indices.len) |idx| {
                const node = try c.push(level.step(region, idx));
                try c.allFrom(node, k + 1, out);
                _ = c.steps.pop();
            }
            return;
        }
        if (c.steps.items.len > 0) try out.append(c.r.arena, .{ .res = res, .steps = try c.r.arena.dupe(Step, c.steps.items) });
    }

    /// Adds the step and infers the combination so far: the seeds of the enclosing regions are
    /// carried by the instance (see `infer.LoopSeed`)
    fn push(c: *Combinations, step: Step) resolve.Error!*const infer.Result {
        try c.steps.append(c.r.arena, step);
        const steps = c.steps.items;
        var seeds = try c.r.arena.alloc(infer.LoopSeed, steps.len - 1);
        for (steps[0 .. steps.len - 1], 0..) |s, i| seeds[i] = s.seed;
        return c.r.ctx.get(queries.Infer, .{
            .owner = c.owner,
            .mode = .full,
            .inst = try infer.iterationInst(c.r.ctx.db.env.ip, c.owner, c.inst, seeds),
            .loop = steps[steps.len - 1].seed,
        });
    }

    /// The seed presenting a combination (positions relative to the member start `node_offset`)
    fn seed(c: *const Combinations, found: Combo, node_offset: u32) resolve.Error!Seed {
        const last = try found.steps[found.steps.len - 1].at(c.r, c.body, node_offset);
        const enclosing = try c.r.arena.alloc(Seed.LoopIteration, found.steps.len - 1);
        for (found.steps[0 .. found.steps.len - 1], enclosing) |s, *e| e.* = try s.at(c.r, c.body, node_offset);
        return .{
            .res = found.res,
            .inst = c.inst,
            .file = c.owner.file,
            .offset = last.offset,
            .iteration = last.iteration,
            .enclosing = enclosing,
            .exit = last.exit,
        };
    }
};

/// Inference results of member `item` at position `rel` (relative to the member) under every
/// instance of the generic function containing it (see `allFound`; each instance once, at its first
/// call site) whose code at `rel` executes, in discovery order. In a region inferred per iteration
/// (see `iterationResults`), the results of each combination of iterations of the abstract
/// inference `res` and of every instance. Used where an answer must cover all instances, such as
/// goto, which lists the target under each of them. `complete` is false when the instances were
/// truncated because instantiation grows without bound.
pub fn allSeeds(r: *Resolver, file: FileId, item: u32, body: *const Body, res: *const infer.Result, rel: u32) resolve.Error!struct { seeds: []const Seed, complete: bool } {
    if (!r.ctx.db.env.callsite_seeding.load(.monotonic)) return .{ .seeds = &.{}, .complete = true };
    const owner = try r.ownerKey(file, item);
    const node_offset = try r.itemOffset(file, item) orelse return .{ .seeds = &.{}, .complete = true };
    var out: std.ArrayList(Seed) = .empty;
    var instances: std.ArrayList(?Seed) = .empty;
    try instances.append(r.arena, null);
    var seen: std.AutoHashMapUnmanaged(Index, void) = .empty;
    const all = try allFound(r, owner);
    for (all.found) |found| {
        const inst = found.inst orelse continue;
        if (seen.contains(inst)) continue;
        try instances.append(r.arena, try present(r, owner, found) orelse continue);
        try seen.put(r.arena, inst, {});
    }
    for (instances.items) |instance| {
        const inst_res = if (instance) |s| s.res else res;
        if (instance) |s| if (!inactiveUnder(body, res, s.res, rel)) try out.append(r.arena, s);
        if (inst_res.exprs.len != body.exprs.len) continue;
        const inst = if (instance) |s| s.inst else null;
        const per = try iterationCombinations(r, owner, body, inst_res, inst, rel);
        for (per.found) |it| {
            if (inactiveUnder(body, res, it.res, rel)) continue;
            try out.append(r.arena, try per.combos.seed(it, node_offset));
        }
    }
    return .{ .seeds = out.items, .complete = all.complete };
}

/// Inference results of member `item` (whose abstract result is `res`) at position `rel`
/// (relative to the member) for each combination of iterations and exits of the regions containing
/// it (see `Combinations`) that infers a `defer` body per exit: the compiler analyzes the body once
/// per exit, each with the `comptime var` values there (see `infer.Result.defer_exits`). Empty
/// when no such body contains `rel`.
pub fn exitSeeds(r: *Resolver, file: FileId, item: u32, body: *const Body, res: *const infer.Result, rel: u32) resolve.Error![]const Seed {
    if (!r.ctx.db.env.callsite_seeding.load(.monotonic)) return &.{};
    if (res.defer_exits.len == 0 or res.exprs.len != body.exprs.len) return &.{};
    const owner = try r.ownerKey(file, item);
    const node_offset = try r.itemOffset(file, item) orelse return &.{};
    const per = try iterationCombinations(r, owner, body, res, null, rel);
    var out: std.ArrayList(Seed) = .empty;
    for (per.found) |it| {
        for (it.steps) |st| {
            if (st.exit != null) break;
        } else continue;
        if (inactiveUnder(body, res, it.res, rel)) continue;
        try out.append(r.arena, try per.combos.seed(it, node_offset));
    }
    return out.items;
}

/// The regions inferred per iteration or per exit of a member body, in expression order
fn allRegions(r: *Resolver, body: *const Body) resolve.Error![]const Region {
    var out: std.ArrayList(Region) = .empty;
    for (body.exprs, 0..) |expr, ei| {
        const id: Body.ExprId = @fromBackingInt(@as(u32, @intCast(ei)));
        switch (expr) {
            .loop => |loop| if (loop.kind == .@"for") try out.append(r.arena, .{ .expr = id, .range = body.range(loop.body) }),
            .@"switch" => |sw| for (sw.prongs, 0..) |prong, pi| {
                if (prong.is_inline and prong.capture.len > 0) try out.append(r.arena, .{ .expr = id, .prong = @intCast(pi), .range = body.range(prong.body) });
            },
            .block => |blk| for (blk.stmts) |st| switch (st.kind) {
                .@"defer", .@"errdefer" => |d| try out.append(r.arena, .{ .expr = d, .exit = true, .range = body.range(d) }),
                else => {},
            },
            else => {},
        }
    }
    return out.items;
}

const IterationCombinations = struct { combos: Combinations, found: []const Combinations.Combo };

fn iterationCombinations(r: *Resolver, owner: hir.OwnerKey, body: *const Body, res: *const infer.Result, inst: ?Index, rel: u32) resolve.Error!IterationCombinations {
    var chain: std.ArrayList(Region) = .empty;
    for (try allRegions(r, body)) |region| if (rel >= region.range.start and rel <= region.range.end) try chain.append(r.arena, region);
    std.mem.sort(Region, chain.items, {}, Region.outerFirst);
    var combos: Combinations = .{ .r = r, .owner = owner, .body = body, .inst = inst, .chain = chain.items };
    var found: std.ArrayList(Combinations.Combo) = .empty;
    try combos.all(res, &found);
    return .{ .combos = combos, .found = found.items };
}

/// Inference results, under instance `inst` (whose result is `res`), of every combination of
/// iterations of the regions containing `rel` (relative to the member) that are inferred per
/// iteration (see `Combinations`): loops whose loop variable differs per iteration (see
/// `iterations`), and `inline` switch prongs (see `prongIterations`); empty when there is none.
pub fn iterationResults(r: *Resolver, owner: hir.OwnerKey, body: *const Body, res: *const infer.Result, inst: ?Index, rel: u32) resolve.Error![]const *const infer.Result {
    const per = try iterationCombinations(r, owner, body, res, inst, rel);
    const out = try r.arena.alloc(*const infer.Result, per.found.len);
    for (per.found, out) |it, *o| o.* = it.res;
    return out;
}

/// Number of per-value inferences for an `inline` switch prong (the `pi`-th of `sw`), when the
/// capture has no value in the inference: on a tagged union, the number of payloads the prong is
/// instantiated for when their types differ (see `infer.inlineUnionPayloads`); on an operand that
/// is neither a union nor an error set, the number of values after expanding the prong items (see
/// `infer.inlineProngValues`), unless the capture is a pointer
fn prongIterations(r: *Resolver, body: *const Body, res: *const infer.Result, sw: @FieldType(Body.Expr, "switch"), pi: u32) resolve.Error!?u32 {
    const ip = r.ctx.db.env.ip;
    const prong = sw.prongs[pi];
    if (!prong.is_inline or prong.capture.len == 0 or res.exprs.len != body.exprs.len) return null;
    const cap = prong.capture[0];
    if (@backingInt(cap) >= res.bindings.len or res.bindings[@backingInt(cap)].val != null) return null;
    const operand = res.exprs[@backingInt(sw.operand)].ty;
    const is_union = switch (ip.key(operand)) {
        .container_type => |c| c.kind == .@"union",
        .reified_type => |rt| rt.kind == .@"union",
        .error_set_type, .inferred_error_set => return null,
        else => false,
    };
    if (is_union) {
        const payloads = try infer.inlineUnionPayloads(r, body, res.exprs, sw.prongs, pi, operand) orelse return null;
        for (payloads) |p| if (p.ty != payloads[0].ty) return @intCast(payloads.len);
        return null;
    }
    if (body.binding(cap).is_ptr) return null;
    const n = (try infer.inlineProngValues(ip, body, res.exprs, prong, operand, null)).count orelse return null;
    return if (n > 0) n else null;
}

/// Number of iterations when the `k`-th loop variable of loop `l` needs per-iteration inference:
/// iterating a comptime-known list of types (`inline for`, or `for` in comptime; the loop variable
/// is an abstract type in the inference), a comptime-known list of values (the loop variable has a
/// type but no value), or a tuple whose items have different types
/// (`inline for (.{ &posix, &windows }) |cases|`; the loop variable's type cannot be resolved)
fn iterations(r: *Resolver, res: *const infer.Result, l: Body.Loop, k: usize) resolve.Error!?u32 {
    if (k >= l.inputs.len or k >= l.capture.len) return null;
    const ip = r.ctx.db.env.ip;
    const cap = l.capture[k];
    if (@backingInt(cap) >= res.bindings.len or @backingInt(l.inputs[k]) >= res.exprs.len) return null;
    const list = res.exprs[@backingInt(l.inputs[k])];
    const binding = res.bindings[@backingInt(cap)];
    const by_value = if (binding.val) |v| ip.key(v) == .opaque_param else binding.ty != .unknown and list.val != null;
    if (by_value) {
        // Bounded by the element count: an element whose value is `undefined` still has a value
        // (`undefined`), so checking only whether elements have values would never find the end
        const count = try eval.elemCount(r, list) orelse return null;
        var n: u32 = 0;
        while (n < count and try eval.elemValue(r, list, n) != null) n += 1;
        return if (n > 0) n else null;
    }
    if (binding.ty != .unknown) return null;
    const tt = infer.tupleOf(ip, list.ty) orelse return null;
    if (tt.types.len == 0) return null;
    return @intCast(tt.types.len);
}

/// Calls mentioning `names` inside loops of member `i` (in `in`) whose loop variable type differs
/// per iteration (see `iterations`), inside `inline` switch prongs (see `prongIterations`), and
/// inside `defer` bodies whose exits differ (see `infer.Result.defer_exits`): the arguments do
/// not resolve to a concrete instance, so each iteration or exit is inferred (the result under
/// instance `inst` is `res`) and searched again. Collects when `all` is not null.
fn loopCall(r: *Resolver, in: FileId, i: u32, owner: hir.OwnerKey, body: *const Body, res: *const infer.Result, inst: ?Index, names: []const []const u8, file: FileId, item: u32, root_key: hir.OwnerKey, all: ?*Collector, strict: bool) resolve.Error!?Found {
    if (res.exprs.len != body.exprs.len) return null;
    for (body.exprs) |e| {
        const l = switch (e) {
            .loop => |l| l,
            .@"switch" => |sw| {
                for (sw.prongs, 0..) |prong, pi| {
                    if (!prong.is_inline or !mentionsWithin(body, prong.body, names)) continue;
                    const n = try prongIterations(r, body, res, sw, @intCast(pi)) orelse continue;
                    for (0..n) |idx| {
                        const res_i = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full, .inst = inst, .loop = .{ .binding = @backingInt(prong.capture[0]), .index = @intCast(idx) } });
                        if (try callIn(r, in, i, body, res_i, file, item, root_key, all, strict)) |found| return found;
                        if (all) |c| if (c.full()) return null;
                    }
                }
                continue;
            },
            .block => |blk| {
                for (blk.stmts) |st| switch (st.kind) {
                    .@"defer", .@"errdefer" => |d| {
                        if (!mentionsWithin(body, d, names)) continue;
                        const region: Region = .{ .expr = d, .exit = true, .range = body.range(d) };
                        const level = try regionIterations(r, body, res, region) orelse continue;
                        for (0..level.indices.len) |k| {
                            const res_k = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full, .inst = inst, .loop = level.step(region, k).seed });
                            if (try callIn(r, in, i, body, res_k, file, item, root_key, all, strict)) |found| return found;
                            if (all) |c| if (c.full()) return null;
                        }
                    },
                    else => {},
                };
                continue;
            },
            else => continue,
        };
        if (l.kind != .@"for" or !mentionsWithin(body, l.body, names)) continue;
        for (l.capture, 0..) |cap, k| {
            const n = try iterations(r, res, l, k) orelse continue;
            for (0..n) |idx| {
                const res_i = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full, .inst = inst, .loop = .{ .binding = @backingInt(cap), .index = @intCast(idx) } });
                if (try callIn(r, in, i, body, res_i, file, item, root_key, all, strict)) |found| return found;
                if (all) |c| if (c.full()) return null;
            }
        }
    }
    return null;
}

/// Calls to `root_key` in caller `owner` under its concrete instance `inst` whose inferred
/// arguments leave the callee's instance abstract, such as a comptime counter that a loop
/// increments (`paramName(T, m, n)` with `n += 1`): inference does not track mutation across
/// iterations, so the interpreter runs the caller under `inst` and records the arguments of every
/// execution of the call (see `EvaluatedCalls`). Values that inference does know must agree.
fn evaluatedCallIn(r: *Resolver, owner: hir.OwnerKey, body: *const Body, res: *const infer.Result, inst: Index, file: FileId, item: u32, root_key: hir.OwnerKey, all: ?*Collector, strict: bool) resolve.Error!?Found {
    if (res.exprs.len != body.exprs.len) return null;
    const ip = r.ctx.db.env.ip;
    for (body.exprs, 0..) |expr, ei| {
        const call_e: Body.ExprId = @fromBackingInt(@intCast(ei));
        const c = switch (expr) {
            .call => |c| c,
            else => continue,
        };
        const callee = res.exprs[@backingInt(c.callee)];
        const fv = switch (ip.key(callee.val orelse continue)) {
            .fn_value => |v| v,
            else => continue,
        };
        if (fv.file != root_key.file or fv.decl != root_key.item) continue;
        if (strict and withinInactive(body, res, call_e)) continue;
        const receiver: ?TypedValue = switch (body.expr(c.callee)) {
            .field_access => |fa| if (!res.exprs[@backingInt(fa.lhs)].isType()) res.exprs[@backingInt(fa.lhs)] else null,
            else => null,
        };
        // Inference already gives a concrete instance: `callIn` has it
        if (try calleeInstance(r, res, callee, receiver, c.args, root_key) != null) continue;
        const captured = try r.ctx.get(EvaluatedCalls, .{ .owner = owner, .inst = inst, .expr = call_e });
        for (0..captured.count) |execution| {
            const args = captured.values[execution * captured.arity ..][0..captured.arity];
            if (!argsMatch(res, c, receiver, args)) continue;
            if (try calleeInstanceValues(r, callee, args, root_key)) |called| {
                if (try recordCalled(r, called, owner, call_e, file, item, all)) |found| return found;
            }
            if (all) |collector| if (collector.full()) return null;
        }
    }
    return null;
}

/// Whether an evaluated argument list agrees with every value inference knows at the call.
fn argsMatch(res: *const infer.Result, call: @FieldType(Body.Expr, "call"), receiver: ?TypedValue, args: []const TypedValue) bool {
    const skip: usize = @intFromBool(receiver != null);
    if (args.len != call.args.len + skip) return false;
    for (args, 0..) |actual, i| {
        const expected: TypedValue = if (i < skip) receiver.? else res.exprs[@backingInt(call.args[i - skip])];
        if (expected.val != null and actual.val != expected.val) return false;
        if (expected.val == null and expected.ty != .unknown and actual.ty != expected.ty) return false;
    }
    return true;
}

fn recordCalled(r: *Resolver, called: Called, owner: hir.OwnerKey, expr: Body.ExprId, file: FileId, item: u32, all: ?*Collector) resolve.Error!?Found {
    const norm = queries.genericInst(r.ctx.db.env.ip, try queries.normalizeInst(r, file, item, called.inst));
    const found: Found = .{ .inst = norm, .owner = owner, .expr = expr };
    if (all) |collector| {
        try collector.add(r.arena, found);
        return null;
    }
    return found;
}

/// The range of `e` references a name in `names` (as a name or a member name)
fn mentionsWithin(body: *const Body, e: Body.ExprId, names: []const []const u8) bool {
    const range = body.range(e);
    for (body.exprs, body.expr_ranges) |x, rg| {
        if (rg.start < range.start or rg.end > range.end) continue;
        const name = switch (x) {
            .name_ref => |n| n,
            .field_access => |fa| fa.field orelse continue,
            else => continue,
        };
        if (contains(names, name)) return true;
    }
    return false;
}

/// In the instance's inference result `res`, the code at `rel` executes (see `inactiveUnder`;
/// `abstract` is the abstract inference) and `subject` has a concrete type. An enum literal not yet
/// coerced to an enum (`.input =>` in `switch (Q.kind)`, whose type is still `@Type(.enum_literal)`)
/// does not know yet which member it refers to, so it does not count.
fn fits(ip: *InternPool, body: *const Body, abstract: *const infer.Result, res: *const infer.Result, rel: u32, subject: ?Subject) bool {
    if (inactiveUnder(body, abstract, res, rel)) return false;
    const tv = switch (subject orelse return true) {
        .expr => |e| if (@backingInt(e) < res.exprs.len) res.exprs[@backingInt(e)] else return false,
        .binding => |b| if (@backingInt(b) < res.bindings.len) res.bindings[@backingInt(b)] else return false,
    };
    // Type is noreturn: this instance or iteration never gets past this point
    // (e.g. `const T = switch (x) { .none => continue, ... }`)
    return !wanted(ip, tv) and tv.ty != .enum_literal_type and tv.ty != .noreturn_type;
}

/// The relative position `rel` falls in inactive code of `res` (an inference under an instance or
/// iteration) that is not inactive in the abstract inference `abstract`: code that another instance
/// may execute. Code inactive in the abstract inference (a branch on the target, as in
/// `if (builtin.os.tag == .windows)`) is inactive under every instance, so it does not reject one.
/// The end of a branch counts too: the completion position is often right after a just-typed `a.`,
/// i.e. at the end of the branch.
fn inactiveUnder(body: *const Body, abstract: *const infer.Result, res: *const infer.Result, rel: u32) bool {
    for (res.inactive) |e| {
        const rg = body.range(e);
        if (rg.start <= rel and rel <= rg.end and !coveredInactive(body, abstract, rg)) return true;
    }
    for (res.dead_spans) |rg| if (rg.start <= rel and rel <= rg.end and !coveredInactive(body, abstract, rg)) return true;
    return false;
}

/// The range `rg` lies entirely in inactive code of inference result `res`
fn coveredInactive(body: *const Body, res: *const infer.Result, rg: Body.Range) bool {
    for (res.inactive) |x| {
        const xr = body.range(x);
        if (xr.start <= rg.start and rg.end <= xr.end) return true;
    }
    for (res.dead_spans) |xr| if (xr.start <= rg.start and rg.end <= xr.end) return true;
    return false;
}

/// Expression `e` lies entirely in inactive code of inference result `res`
fn withinInactive(body: *const Body, res: *const infer.Result, e: Body.ExprId) bool {
    const er = body.range(e);
    for (res.inactive) |x| {
        const rg = body.range(x);
        if (rg.start <= er.start and er.end <= rg.end) return true;
    }
    for (res.dead_spans) |rg| if (rg.start <= er.start and er.end <= rg.end) return true;
    return false;
}

/// A call site keeps only the stable member and expression identities; the current position is
/// resolved when results are returned to the IDE.
pub const Found = struct { inst: ?Index, owner: hir.OwnerKey, expr: Body.ExprId };

fn present(r: *Resolver, target: hir.OwnerKey, found: Found) resolve.Error!?Seed {
    const tree = try r.itemTree(found.owner.file);
    const item: u32 = tree.itemOf(found.owner.item) orelse return null;
    const offset = try r.itemOffset(found.owner.file, item) orelse return null;
    const body = try r.ctx.get(hir.ItemBody, found.owner);
    if (@backingInt(found.expr) >= body.exprs.len) return null;
    return .{
        .res = try r.ctx.get(queries.Infer, .{ .owner = target, .mode = .full, .inst = found.inst }),
        .inst = found.inst,
        .file = found.owner.file,
        .offset = offset + body.range(found.expr).start,
    };
}

/// Maximum number of levels passed through generic callers: z2d's `toRGBA` is called by the generic
/// `hue`, which in turn is dispatched by the generic `run`; websocket.zig's `_handleClientData`
/// goes through `handleClientData`, a method of `NonBlockingBase`, a field of `NonBlocking`,
/// `listen`, and `listenInNewThread` (passed to `Thread.spawn`) before reaching the concrete
/// `Server(TestHandler)`
pub const max_depth = 16;

/// Call-site lookups are cached per member and depth: frequent requests such as completion and
/// inlay hints need not search again every time. The lookup is strict first and is relaxed when it
/// finds nothing (see `callIn`).
/// A lookup at depth d uses the lookup at depth d - 1 to get instances for callers located inside
/// generic functions (depth 0 only looks at call sites whose arguments are concrete by themselves).
/// The depth strictly decreases, so no cycles form: if mutually calling generic functions
/// (`execute` and `init` in http.zig) recursed with the same key, results within the cycle would
/// not be written to the memo, and every request would recompute them, amplified at every level.
pub const Query = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct { owner: hir.OwnerKey, depth: u8 };
    pub const Value = ?Found;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        return try search_(&r, key.owner, key.depth, true) orelse search_(&r, key.owner, key.depth, false);
    }

    pub fn cycleFallback(_: Key) Value {
        return null;
    }
};

/// Number of instances kept by `Instances`: they are tried in turn when the first does not apply;
/// with many call sites only the first few are taken
pub const max_seeds = 32;

/// The first `max_seeds` distinct instances of the member across call sites (in lookup order,
/// deduplicated): tried in turn when the first instance does not apply (the code at the cursor does
/// not execute, the expression's type cannot be resolved, the call is in a branch the instance does
/// not execute). When the caller itself is inside a generic function, the caller's instances are
/// used (one level less). Like `Query`, relaxes when the strict lookup finds nothing. Use
/// `AllInstances` when all instances must be covered.
pub const Instances = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct { owner: hir.OwnerKey, depth: u8 };
    pub const Value = []const Found;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        var out: Collector = .{ .limit = max_seeds };
        try collect(&r, key.owner, key.depth, &out);
        if (out.found.items.len == 0) {
            out.strict = false;
            try collect(&r, key.owner, key.depth, &out);
        }
        return ctx.db.gpa.dupe(Found, out.found.items);
    }

    pub fn eql(a: Value, b: Value) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    pub fn cycleFallback(_: Key) Value {
        return &.{};
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        gpa.free(v.*);
    }
};

/// All concrete instances in the project of member `item` (inside some generic function; see
/// `AllInstances`). Used where every instance must be covered (find references and rename): when
/// `complete` is false there may be other instances.
pub fn allInstances(r: *Resolver, file: FileId, item: u32) resolve.Error!struct { insts: []const Index, complete: bool } {
    if (!r.ctx.db.env.callsite_seeding.load(.monotonic)) return .{ .insts = &.{}, .complete = true };
    const root = try genericRoot(r, file, item) orelse return .{ .insts = &.{}, .complete = true };
    const all = try r.ctx.get(AllInstances, try r.ownerKey(file, root));
    const insts = try r.arena.alloc(Index, all.found.len);
    for (all.found, insts) |f, *inst| inst.* = (try queries.normalizeInst(r, file, item, f.inst.?)).?;
    return .{ .insts = insts, .complete = all.complete };
}

/// A caller of a generic function (see `rootCallers`): member `i` of file `in`, at position `order`
/// in the lookup order. When inferred outside generic functions it gives the instances
/// `found[found_start..][0..found_len]` of its list; a caller inside another generic function also
/// records that function (`from`), and the closure infers it under each of its instances (see
/// `CallsIn`).
pub const Caller = struct { in: FileId, i: u32, order: u64, from: ?hir.OwnerKey, found_start: usize, found_len: usize };

/// Callers in lookup order, then the instances given by type flow (from `flow_start` on). An
/// instance is listed only for the first caller in the list that gives it.
pub const CallerList = struct {
    found: []const Found,
    callers: []const Caller,
    flow_start: usize,
    cut: bool,

    fn eql(a: CallerList, b: CallerList) bool {
        if (a.cut != b.cut or a.flow_start != b.flow_start or a.found.len != b.found.len or a.callers.len != b.callers.len) return false;
        for (a.found, b.found) |x, y| if (!std.meta.eql(x, y)) return false;
        for (a.callers, b.callers) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    fn deinit(v: *CallerList, gpa: std.mem.Allocator) void {
        gpa.free(v.found);
        gpa.free(v.callers);
    }
};

/// The callers of generic function `root` inside generic functions, and the instances given by
/// type flow. Depends only on the function and `strict`, so it is shared by the closures of all
/// targets.
pub const GenericCallers = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct { root: hir.OwnerKey, strict: bool };
    pub const Value = CallerList;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        return rootCallers(ctx, key.root, key.strict, .generic);
    }

    pub fn eql(a: Value, b: Value) bool {
        return a.eql(b);
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        v.deinit(gpa);
    }
};

/// The callers of generic function `root` outside generic functions. When `target` is not null
/// (the function is in a file that does not import `target`; see `Closure.importers`), only the
/// callers in files that import `target` are taken: other code outside generic functions cannot
/// pass arguments leading to `target`.
pub const RootCallers = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct { root: hir.OwnerKey, strict: bool, target: ?FileId = null };
    pub const Value = CallerList;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        return rootCallers(ctx, key.root, key.strict, .{ .outside = key.target });
    }

    pub fn eql(a: Value, b: Value) bool {
        return a.eql(b);
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        v.deinit(gpa);
    }
};

/// The callers of generic function `root` in `part` (see `GenericCallers` and `RootCallers`), in
/// lookup order: the function's own file, then the files of `Candidates` that mention its names.
/// The closure merges both parts by `order` into one sequence, the same for every target. In a
/// file that does not import the function's file, code outside generic functions cannot name the
/// function's types, so it does not call the function.
fn rootCallers(ctx: *database.Db.Ctx, root: hir.OwnerKey, strict: bool, part: union(enum) { generic, outside: ?FileId }) engine.Error!CallerList {
    var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
    defer scratch.deinit();
    var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
    const empty: CallerList = .{ .found = &.{}, .callers = &.{}, .flow_start = 0, .cut = false };
    const tree = try r.itemTree(root.file);
    const item: u32 = tree.itemOf(root.item) orelse return empty;
    const candidates = try ctx.get(Candidates, root);
    const files = candidates.all_files;
    var importers: std.AutoHashMapUnmanaged(FileId, void) = .empty;
    for (candidates.files) |f| try importers.put(r.arena, f, {});
    var target_importers: std.AutoHashMapUnmanaged(FileId, void) = .empty;
    const target: ?FileId = switch (part) {
        .generic => null,
        .outside => |t| t,
    };
    if (target) |t| {
        for (try ctx.get(search.ProjectImporters, t)) |f| try target_importers.put(r.arena, f, {});
        try target_importers.put(r.arena, t, {});
    }
    var out: Collector = .{ .limit = std.math.maxInt(usize), .strict = strict };
    var callers: std.ArrayList(Caller) = .empty;
    const mention = try mentioning(&r, root.file, candidates.names);
    for (0..files.len + 1) |fi| {
        const f = if (fi == 0) root.file else files[fi - 1];
        if (fi != 0 and (f == root.file or !mention.contains(f))) continue;
        for (try ctx.get(Callers, .{ .root = root, .in = f }), 0..) |i, k| {
            const outer = try genericRoot(&r, f, i);
            if ((outer != null) != (part == .generic)) continue;
            if (outer == null and ((f != root.file and !importers.contains(f)) or (target != null and !target_importers.contains(f)))) continue;
            const owner = try r.ownerKey(f, i);
            const body = try ctx.get(hir.ItemBody, owner);
            const res = try ctx.get(queries.Infer, .{ .owner = owner, .mode = .full });
            const start = out.found.items.len;
            _ = try callIn(&r, f, i, body, res, root.file, item, root, &out, strict);
            _ = try loopCall(&r, f, i, owner, body, res, null, candidates.names, root.file, item, root, &out, strict);
            const from: ?hir.OwnerKey = if (outer != null and mayCall(ctx.db.env.ip, body, res, root)) try r.ownerKey(f, outer.?) else null;
            if (from == null and out.found.items.len == start) continue;
            try callers.append(r.arena, .{ .in = f, .i = i, .order = @as(u64, fi) << 32 | k, .from = from, .found_start = start, .found_len = out.found.items.len - start });
        }
    }
    const flow_start = out.found.items.len;
    var cut = false;
    if (part == .generic) _ = try typeFlow(&r, root.file, item, item, files, max_closure_flow_depth, &out, strict, &cut);
    const gpa = ctx.db.gpa;
    const found = try gpa.dupe(Found, out.found.items);
    errdefer gpa.free(found);
    return .{ .found = found, .callers = try gpa.dupe(Caller, callers.items), .flow_start = flow_start, .cut = cut };
}

/// Evaluated arguments of every execution of call `expr` in generic caller `owner` under its
/// instance `inst` (see `evaluatedCallIn`)
pub const EvaluatedCalls = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct { owner: hir.OwnerKey, inst: Index, expr: Body.ExprId };
    pub const Value = eval.CallArgs;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        const body = try ctx.get(hir.ItemBody, key.owner);
        const args = try eval.callArgsAll(&r, key.owner, key.inst, body, key.expr);
        return .{ .values = try ctx.db.gpa.dupe(TypedValue, args.values), .arity = args.arity, .count = args.count };
    }

    pub fn eql(a: Value, b: Value) bool {
        return std.meta.eql(a, b);
    }

    pub fn cycleFallback(_: Key) Value {
        return .{ .values = &.{}, .arity = 0, .count = 0 };
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        gpa.free(v.values);
    }
};

/// Instances given by the calls of caller `owner` to generic function `target` under instance
/// `inst` (including calls in loops inferred per iteration). Shared by the closures of all targets.
pub const CallsIn = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct { target: hir.OwnerKey, owner: hir.OwnerKey, inst: Index, strict: bool };
    pub const Value = []const Found;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        const target_tree = try r.itemTree(key.target.file);
        const item: u32 = target_tree.itemOf(key.target.item) orelse return &.{};
        const tree = try r.itemTree(key.owner.file);
        const i: u32 = tree.itemOf(key.owner.item) orelse return &.{};
        const names = (try ctx.get(Candidates, key.target)).names;
        const body = try ctx.get(hir.ItemBody, key.owner);
        const seeded = try ctx.get(queries.Infer, .{ .owner = key.owner, .mode = .full, .inst = key.inst });
        var out: Collector = .{ .limit = std.math.maxInt(usize), .strict = key.strict };
        _ = try callIn(&r, key.owner.file, i, body, seeded, key.target.file, item, key.target, &out, key.strict);
        _ = try loopCall(&r, key.owner.file, i, key.owner, body, seeded, key.inst, names, key.target.file, item, key.target, &out, key.strict);
        _ = try evaluatedCallIn(&r, key.owner, body, seeded, key.inst, key.target.file, item, key.target, &out, key.strict);
        return ctx.db.gpa.dupe(Found, out.found.items);
    }

    pub fn eql(a: Value, b: Value) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        gpa.free(v.*);
    }
};

/// Call sites of all instances of member `owner` (see `AllInstances`), with the instances
/// normalized for the member. `complete` is false when the closure was truncated because
/// instantiation grows without bound.
pub fn allFound(r: *Resolver, owner: hir.OwnerKey) resolve.Error!struct { found: []const Found, complete: bool } {
    const tree = try r.itemTree(owner.file);
    const item: u32 = tree.itemOf(owner.item) orelse return .{ .found = &.{}, .complete = true };
    const root = try genericRoot(r, owner.file, item) orelse return .{ .found = &.{}, .complete = true };
    const all = try r.ctx.get(AllInstances, try r.ownerKey(owner.file, root));
    const out = try r.arena.alloc(Found, all.found.len);
    for (all.found, out) |f, *o| {
        o.* = f;
        o.inst = try queries.normalizeInst(r, owner.file, item, f.inst.?);
    }
    return .{ .found = out, .complete = all.complete };
}

/// Limit on the argument nesting depth of instances in the closure: code that compiles instantiates
/// a finite set, while argument types nesting ever deeper with recursion (`grow(?T)`) mean the
/// instantiation grows without bound; it is truncated beyond the limit
const max_closure_depth = 64;
/// Limit on the total number of instances in the closure: arguments that do not get deeper but
/// grow without bound in number (comptime integers increasing with recursion) likewise only occur
/// in code that does not compile. Projects with many tests (each test type propagating through
/// dozens of levels of generic functions) can reach tens of thousands of instances, so the limit
/// must be far above that.
const max_closure = 1 << 18;
/// Depth limit of type flow in the closure (see `typeFlow`; an instance already entered is not
/// entered again, so the depth only matters for code whose instantiation grows without bound)
const max_closure_flow_depth = 64;

/// All concrete instances in the project of the generic function (key), in discovery order:
/// starting from calls outside generic functions (plus type flow and dispatch sites in std), the
/// closure is taken along the calls to it in each instance of its generic callers until no new
/// instances appear. `complete` is false when truncated because instantiation grows without bound.
pub const AllInstances = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = hir.OwnerKey;
    pub const Value = struct { found: []const Found, complete: bool };

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        var c: Closure = .{ .r = &r };
        for ((try ctx.get(Candidates, key)).files) |f| try c.importers.put(r.arena, f, {});
        try c.importers.put(r.arena, key.file, {});
        c.target_file = key.file;
        const target = try c.root(key) orelse return .{ .found = &.{}, .complete = true };
        try c.run();
        return .{ .found = try ctx.db.gpa.dupe(Found, c.roots.items[target].found.found.items), .complete = c.complete };
    }

    pub fn eql(a: Value, b: Value) bool {
        if (a.complete != b.complete or a.found.len != b.found.len) return false;
        for (a.found, b.found) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    pub fn cycleFallback(_: Key) Value {
        return .{ .found = &.{}, .complete = false };
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        gpa.free(v.found);
    }
};

/// Computation of `AllInstances`: the instance sets of each participating generic function (the
/// target and its generic callers, level by level upward), propagated with a work queue to a
/// fixpoint
const Closure = struct {
    r: *Resolver,
    /// Files that can reach the target's file via `@import` chains: instances of generic functions
    /// in them all take part in propagation; generic functions in other files cannot name the
    /// target's types and can only call the target when instance arguments lead to types defined
    /// in these files (see `reaches`)
    importers: std.AutoHashMapUnmanaged(FileId, void) = .empty,
    target_file: FileId = undefined,
    reach_memo: std.AutoHashMapUnmanaged(Index, bool) = .empty,
    roots: std.ArrayList(Root) = .empty,
    /// Generic functions waiting to be scanned (for their callers)
    unscanned: std.ArrayList(usize) = .empty,
    /// Newly found instances not yet propagated: the generic function and the `found` index
    queue: std.ArrayList(struct { root: usize, index: usize }) = .empty,
    total: usize = 0,
    complete: bool = true,

    const Root = struct {
        key: hir.OwnerKey,
        file: FileId,
        item: u32,
        found: Collector,
        /// Callers inside generic function `from` (member `i` in `in`): the caller is inferred
        /// under each instance of `from` to find the calls to this function
        callers: std.ArrayList(Edge) = .empty,
        /// Callers to infer under this function's instances: indices into the `callers` of generic
        /// function `to`
        outs: std.ArrayList(struct { to: usize, edge: usize }) = .empty,
        scanned: bool = false,
        dispatch_tried: bool = false,
        /// In a file that does not import the target's file: keep only instances whose arguments
        /// lead to the target
        filtered: bool,
        /// Some instance was found (including filtered ones): dispatch sites and the relaxed
        /// lookup are used only when none was, the same as without filtering
        seen: bool = false,
    };
    const Edge = struct { in: FileId, i: u32, from: usize };

    /// Whether type or value `x` can lead to types defined in `importers`: containers defined in
    /// them, or instances whose arguments lead to them; pointers, arrays, tuples, function types
    /// and the like are judged by their components. Unresolvable values, abstract parameters and
    /// kinds not listed count as leading there.
    fn reaches(c: *Closure, x: Index) resolve.Error!bool {
        if (x == .runtime) return false;
        if (x == .unknown) return true;
        if (c.reach_memo.get(x)) |v| return v;
        const v = try c.reachesInner(x);
        try c.reach_memo.put(c.r.arena, x, v);
        return v;
    }

    fn reachesInner(c: *Closure, x: Index) resolve.Error!bool {
        const ip = c.r.ctx.db.env.ip;
        return switch (ip.key(x)) {
            .simple_type, .int_type, .error_set_type, .simple_value, .int_value, .big_int, .float_value, .enum_literal, .error_value, .runtime, .context => false,
            .unknown, .opaque_param => true,
            .ptr_type => |p| c.reaches(p.child),
            .array_type => |a| c.reaches(a.child),
            .abstract_array_type => |a| c.reaches(a.child),
            .vector_type => |v| c.reaches(v.child),
            .optional_type => |o| c.reaches(o),
            .error_union_type => |e| c.reaches(e.payload),
            .inferred_error_set => |e| c.importers.contains(e.file) or (if (e.inst) |i| try c.reaches(i) else false),
            .fn_type => |f| blk: {
                for (f.params) |t| if (try c.reaches(t)) break :blk true;
                break :blk c.reaches(f.ret);
            },
            .container_type => |k| c.importers.contains(k.file) or (if (k.inst) |i| try c.reaches(i) else false),
            .tuple_type => |t| c.anyReaches(t.types, t.values),
            .anon_struct_type => |t| c.anyReaches(t.types, t.values),
            .reified_type => |t| c.importers.contains(t.file) or (if (t.inst) |i| try c.reaches(i) else false) or try c.anyReaches(t.types, &.{}),
            .union_tag_type => |u| c.reaches(u),
            .enum_tag => |e| c.reaches(e.ty),
            .enum_unnamed => |e| c.reaches(e.ty),
            .fn_value => |f| c.importers.contains(f.file) or (if (f.inst) |i| try c.reaches(i) else false) or try c.reaches(f.ty),
            .aggregate => |a| (try c.reaches(a.ty)) or try c.anyReaches(a.elems, &.{}),
            .bytes => |b| c.reaches(b.ty),
            .union_value => |u| (try c.reaches(u.ty)) or try c.reaches(u.payload),
            // The `base` of a pointer is only where it points: the pointer's type and the value
            // it points to are what lead to types
            .ptr_value => |p| (try c.reaches(p.ty)) or try c.reaches(p.pointee),
            .ptr_int => |p| c.reaches(p.ty),
            .opt_payload => |o| (try c.reaches(o.ty)) or try c.reaches(o.payload),
            .ptr_base => |b| switch (b.root) {
                .decl => |d| c.importers.contains(d.file) or (if (d.inst) |i| try c.reaches(i) else false),
                .constant => |k| (try c.reaches(k.ty)) or try c.reaches(k.value),
            },
            .instance => |i| blk: {
                if (try c.anyReaches(i.args, i.arg_types)) break :blk true;
                for (i.captured) |cap| if ((try c.reaches(cap.ty)) or try c.reaches(cap.val)) break :blk true;
                break :blk if (i.parent) |p| try c.reaches(p) else false;
            },
        };
    }

    fn anyReaches(c: *Closure, a: []const Index, b: []const Index) resolve.Error!bool {
        for (a) |x| if (try c.reaches(x)) return true;
        for (b) |x| if (try c.reaches(x)) return true;
        return false;
    }

    /// Index of generic function `key` in `roots`, added (pending scan) on first appearance
    fn root(c: *Closure, key: hir.OwnerKey) resolve.Error!?usize {
        for (c.roots.items, 0..) |x, k| if (std.meta.eql(x.key, key)) return k;
        const r = c.r;
        const tree = try r.itemTree(key.file);
        const item: u32 = tree.itemOf(key.item) orelse return null;
        try c.roots.append(r.arena, .{ .key = key, .file = key.file, .item = item, .found = .{ .limit = std.math.maxInt(usize) }, .filtered = !c.importers.contains(key.file) });
        try c.unscanned.append(r.arena, c.roots.items.len - 1);
        return c.roots.items.len - 1;
    }

    fn run(c: *Closure) resolve.Error!void {
        while (true) {
            while (true) {
                if (c.unscanned.pop()) |g| {
                    try c.scan(g);
                } else if (c.queue.pop()) |p| {
                    for (c.roots.items[p.root].outs.items) |o| try c.propagate(o.to, o.edge, p.index);
                } else break;
            }
            // Fixpoint: functions without instances first take dispatch sites in std; those still
            // without any relax the strict lookup (see `callIn`)
            var progressed = false;
            for (0..c.roots.items.len) |g| {
                const st = &c.roots.items[g];
                if (st.seen) continue;
                if (!st.dispatch_tried) {
                    st.dispatch_tried = true;
                    if (try dispatched(c.r, st.file, st.item, st.item)) |found| {
                        try c.add(g, found);
                        progressed = true;
                        continue;
                    }
                }
                if (c.roots.items[g].found.strict) {
                    c.roots.items[g].found.strict = false;
                    try c.rescan(g);
                    progressed = true;
                }
            }
            if (!progressed) return;
        }
    }

    /// Callers of generic function `g` (see `rootCallers`), inside and outside generic functions
    /// in one sequence: directly given instances are added; callers inside other generic
    /// functions are registered as depending on that function's instances and are inferred under
    /// the instances it already has
    fn scan(c: *Closure, g: usize) resolve.Error!void {
        const r = c.r;
        if (c.roots.items[g].scanned) return;
        c.roots.items[g].scanned = true;
        const key = c.roots.items[g].key;
        const strict = c.roots.items[g].found.strict;
        const inside = try r.ctx.get(GenericCallers, .{ .root = key, .strict = strict });
        const outside = try r.ctx.get(RootCallers, .{ .root = key, .strict = strict, .target = if (c.roots.items[g].filtered) c.target_file else null });
        if (inside.cut) c.complete = false;
        var a: usize = 0;
        var b: usize = 0;
        while (a < inside.callers.len or b < outside.callers.len) {
            if (b == outside.callers.len or (a < inside.callers.len and inside.callers[a].order < outside.callers[b].order)) {
                try c.visit(g, inside, inside.callers[a]);
                a += 1;
            } else {
                try c.visit(g, outside, outside.callers[b]);
                b += 1;
            }
        }
        for (inside.found[inside.flow_start..]) |found| try c.add(g, found);
    }

    /// Caller `caller` of generic function `g`, from `list`. An instance the other list gave for
    /// an earlier caller adds nothing (`add` keeps the first).
    fn visit(c: *Closure, g: usize, list: CallerList, caller: Caller) resolve.Error!void {
        for (list.found[caller.found_start..][0..caller.found_len]) |found| try c.add(g, found);
        const from = caller.from orelse return;
        const h = try c.root(from) orelse return;
        const edge = c.roots.items[g].callers.items.len;
        try c.roots.items[g].callers.append(c.r.arena, .{ .in = caller.in, .i = caller.i, .from = h });
        try c.roots.items[h].outs.append(c.r.arena, .{ .to = g, .edge = edge });
        for (0..c.roots.items[h].found.found.items.len) |k| try c.propagate(g, edge, k);
    }

    /// Rescan after relaxing: registered generic callers get registered again, so clear them first
    fn rescan(c: *Closure, g: usize) resolve.Error!void {
        c.roots.items[g].scanned = false;
        for (c.roots.items[g].callers.items) |e| {
            const outs = &c.roots.items[e.from].outs;
            var k: usize = 0;
            while (k < outs.items.len) {
                if (outs.items[k].to == g) _ = outs.swapRemove(k) else k += 1;
            }
        }
        c.roots.items[g].callers.clearRetainingCapacity();
        try c.scan(g);
    }

    /// Calls to `g` by generic caller `g.callers[edge]` under the `k`-th instance of its enclosing
    /// function (see `CallsIn`)
    fn propagate(c: *Closure, g: usize, edge: usize, k: usize) resolve.Error!void {
        const r = c.r;
        const e = c.roots.items[g].callers.items[edge];
        const inst = c.roots.items[e.from].found.found.items[k].inst.?;
        const found = try r.ctx.get(CallsIn, .{
            .target = c.roots.items[g].key,
            .owner = try r.ownerKey(e.in, e.i),
            .inst = inst,
            .strict = c.roots.items[g].found.strict,
        });
        for (found) |f| try c.add(g, f);
    }

    fn add(c: *Closure, g: usize, found: Found) resolve.Error!void {
        if (found.inst != null) c.roots.items[g].seen = true;
        if (found.inst) |inst| if (depthExceeds(c.r.ctx.db.env.ip, inst, max_closure_depth)) {
            c.complete = false;
            return;
        };
        if (c.roots.items[g].filtered) if (found.inst) |inst| if (!try c.reaches(inst)) return;
        const before = c.roots.items[g].found.found.items.len;
        try c.roots.items[g].found.add(c.r.arena, found);
        try c.queueFrom(g, before);
    }

    /// Queues the instances newly added to `g` from `before` on for propagation; once the total
    /// exceeds the limit, they are no longer propagated
    fn queueFrom(c: *Closure, g: usize, before: usize) resolve.Error!void {
        const now = c.roots.items[g].found.found.items.len;
        for (before..now) |k| {
            c.total += 1;
            if (c.total > max_closure) {
                c.complete = false;
                continue;
            }
            try c.queue.append(c.r.arena, .{ .root = g, .index = k });
        }
    }
};

/// The nesting depth of type or value `x` (level by level through instance arguments, pointer and
/// optional child types, aggregate elements, etc.) exceeds `limit`
fn depthExceeds(ip: *InternPool, x: Index, limit: u32) bool {
    if (limit == 0) return true;
    const sub = limit - 1;
    return switch (ip.key(x)) {
        .ptr_type => |p| depthExceeds(ip, p.child, sub),
        .array_type => |a| depthExceeds(ip, a.child, sub),
        .abstract_array_type => |a| depthExceeds(ip, a.child, sub),
        .vector_type => |v| depthExceeds(ip, v.child, sub),
        .optional_type => |o| depthExceeds(ip, o, sub),
        .error_union_type => |e| depthExceeds(ip, e.payload, sub),
        .fn_type => |f| anyExceeds(ip, f.params, sub) or depthExceeds(ip, f.ret, sub),
        .container_type => |k| if (k.inst) |i| depthExceeds(ip, i, sub) else false,
        .reified_type => |t| anyExceeds(ip, t.types, sub) or (if (t.inst) |i| depthExceeds(ip, i, sub) else false),
        .tuple_type => |t| anyExceeds(ip, t.types, sub),
        .anon_struct_type => |t| anyExceeds(ip, t.types, sub),
        .aggregate => |a| anyExceeds(ip, a.elems, sub),
        .ptr_value => |p| depthExceeds(ip, p.pointee, sub),
        .union_value => |u| depthExceeds(ip, u.payload, sub),
        .opt_payload => |o| depthExceeds(ip, o.payload, sub),
        .instance => |i| blk: {
            for (i.captured) |cap| if (depthExceeds(ip, cap.ty, sub) or depthExceeds(ip, cap.val, sub)) break :blk true;
            break :blk anyExceeds(ip, i.args, sub) or anyExceeds(ip, i.arg_types, sub) or (if (i.parent) |p| depthExceeds(ip, p, sub) else false);
        },
        else => false,
    };
}

fn anyExceeds(ip: *InternPool, xs: []const Index, limit: u32) bool {
    for (xs) |x| if (depthExceeds(ip, x, limit)) return true;
    return false;
}

/// Collected instances: deduplicated by instance (the first call site of each is kept, in
/// discovery order), at most `limit` of them. Closures add every instance found at every caller
/// under every instance of that caller, so deduplication must not scan `found`.
const Collector = struct {
    found: std.ArrayList(Found) = .empty,
    /// The instances in `found`
    seen: std.AutoHashMapUnmanaged(Index, void) = .empty,
    limit: usize,
    /// See `callIn`
    strict: bool = true,

    fn full(c: *const Collector) bool {
        return c.found.items.len >= c.limit;
    }

    /// `a` must be the same allocator on every call
    fn add(c: *Collector, a: std.mem.Allocator, f: Found) std.mem.Allocator.Error!void {
        if (f.inst == null or c.full()) return;
        try c.found.ensureUnusedCapacity(a, 1);
        if ((try c.seen.getOrPut(a, f.inst.?)).found_existing) return;
        c.found.appendAssumeCapacity(f);
    }
};

test Collector {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const at = struct {
        fn f(inst: ?u32, expr: u32) Found {
            return .{
                .inst = if (inst) |i| @fromBackingInt(i) else null,
                .owner = .{ .file = @fromBackingInt(0), .item = @fromBackingInt(0) },
                .expr = @fromBackingInt(expr),
            };
        }
    }.f;
    var c: Collector = .{ .limit = 3 };
    for ([_]Found{ at(7, 0), at(null, 1), at(5, 2), at(7, 3), at(5, 4), at(9, 5), at(11, 6), at(9, 7) }) |f| try c.add(a, f);
    // The first call site of each instance, in discovery order; no more than the limit
    try std.testing.expectEqualSlices(Found, &.{ at(7, 0), at(5, 2), at(9, 5) }, c.found.items);
}

fn collect(r: *Resolver, key: hir.OwnerKey, depth: u8, out: *Collector) resolve.Error!void {
    const tree = try r.itemTree(key.file);
    const item: u32 = tree.itemOf(key.item) orelse return;
    const root = try genericRoot(r, key.file, item) orelse return;
    const root_key = try r.ownerKey(key.file, root);
    const candidates = try r.ctx.get(Candidates, root_key);
    const files = candidates.files;
    const mention = try mentioning(r, key.file, candidates.names);
    for (0..files.len + 1) |fi| {
        const f = if (fi == 0) key.file else files[fi - 1];
        if (fi != 0 and (f == key.file or !mention.contains(f))) continue;
        for (try r.ctx.get(Callers, .{ .root = root_key, .in = f })) |i| {
            if (out.full()) return;
            try collectIn(r, f, i, key.file, item, root_key, candidates.names, depth, out);
        }
    }
    // The type flow depth is not bounded by the collection depth: it only enters instances whose
    // arguments contain the target container, so it does not grow multiplicatively
    _ = try typeFlow(r, key.file, item, root, files, max_depth, out, out.strict, null);
    if (out.found.items.len == 0) if (try dispatched(r, key.file, item, root)) |found| try out.add(r.arena, found);
}

/// Like `findIn`, but collects all instances
fn collectIn(r: *Resolver, in: FileId, i: u32, file: FileId, item: u32, root_key: hir.OwnerKey, names: []const []const u8, depth: u8, out: *Collector) resolve.Error!void {
    const owner = try r.ownerKey(in, i);
    const body = try r.ctx.get(hir.ItemBody, owner);
    const res = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full });
    _ = try callIn(r, in, i, body, res, file, item, root_key, out, out.strict);
    _ = try loopCall(r, in, i, owner, body, res, null, names, file, item, root_key, out, out.strict);
    if (depth == 0 or try genericRoot(r, in, i) == null) return;
    if (!mayCall(r.ctx.db.env.ip, body, res, root_key)) return;
    for (try r.ctx.get(Instances, .{ .owner = owner, .depth = depth - 1 })) |o| {
        if (out.full()) return;
        const seeded = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full, .inst = o.inst });
        _ = try callIn(r, in, i, body, seeded, file, item, root_key, out, out.strict);
        _ = try loopCall(r, in, i, owner, body, seeded, o.inst, names, file, item, root_key, out, out.strict);
        if (o.inst) |oi| _ = try evaluatedCallIn(r, owner, body, seeded, oi, file, item, root_key, out, out.strict);
    }
}

/// The first call site of member `key` that yields a concrete instance. See `callIn` for `strict`.
fn search_(r: *Resolver, key: hir.OwnerKey, depth: u8, strict: bool) resolve.Error!?Found {
    const tree = try r.itemTree(key.file);
    const item: u32 = tree.itemOf(key.item) orelse return null;
    const root = try genericRoot(r, key.file, item) orelse return null;
    const root_key = try r.ownerKey(key.file, root);
    const candidates = try r.ctx.get(Candidates, root_key);
    const files = candidates.files;
    const mention = try mentioning(r, key.file, candidates.names);
    for (0..files.len + 1) |fi| {
        const f = if (fi == 0) key.file else files[fi - 1];
        if (fi != 0 and (f == key.file or !mention.contains(f))) continue;
        for (try r.ctx.get(Callers, .{ .root = root_key, .in = f })) |i| {
            if (try findIn(r, f, i, key.file, item, root_key, candidates.names, depth, strict)) |s| return s;
        }
    }
    if (try typeFlow(r, key.file, item, root, files, depth, null, strict, null)) |s| return s;
    return dispatched(r, key.file, item, root);
}

/// The target's container is passed to a generic function as a comptime type argument, and the
/// target is then called through the type parameter (`ctx.get(hir.ItemBody, k)` → `get` → ... →
/// `Q.compute(ctx, key)` in `execute`). The file of the dispatch site need not import the target's
/// file, so following import chains does not find it: starting from calls that pass this
/// container type in their arguments, generic calls whose arguments still contain it are entered
/// level by level until the target is called.
/// When `all` is not null, collects all instances found this way and returns null.
fn typeFlow(r: *Resolver, file: FileId, item: u32, root: u32, files: []const FileId, depth: u8, all: ?*Collector, strict: bool, cut: ?*bool) resolve.Error!?Found {
    const tree = try r.itemTree(file);
    const container = tree.items[root].container;
    const decl_item = tree.containers[container].parent_item orelse return null;
    const name = tree.items[decl_item].name orelse return null;
    if (try genericRoot(r, file, decl_item) != null) return null;
    const target = try queries.containerType(r, .{ .file = file, .container = container }, null);
    const root_key = try r.ownerKey(file, root);
    const names = [_][]const u8{name};
    var flow: Flow = .{ .r = r, .target = target, .file = file, .item = item, .root_key = root_key, .all = all, .strict = strict, .cut = cut };
    const mention = try mentioning(r, file, &names);
    for (files) |f| {
        if (!mention.contains(f)) continue;
        const ft = try r.itemTree(f);
        for (ft.items, 0..) |_, i| {
            if (flow.full()) return null;
            if (!try mayMentionAny(r, f, @intCast(i), &names)) continue;
            const owner = try r.ownerKey(f, @intCast(i));
            const body = try r.ctx.get(hir.ItemBody, owner);
            if (!mentionsAny(body, &names)) continue;
            const res = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full });
            if (try flow.from(body, res, depth)) |found| return found;
        }
    }
    return null;
}

/// One `typeFlow` search: instances already entered are not entered again (mutually calling
/// generic functions)
const Flow = struct {
    r: *Resolver,
    target: Index,
    file: FileId,
    item: u32,
    root_key: hir.OwnerKey,
    all: ?*Collector,
    strict: bool,
    /// When not null, set to true when the depth is used up and entering stops
    cut: ?*bool,
    visited: std.ArrayList(Index) = .empty,

    fn full(fl: *const Flow) bool {
        const c = fl.all orelse return false;
        return c.full();
    }

    /// Generic calls in inference result `res` whose arguments contain the target container type:
    /// the calls to the target are searched for in that instance of the callee
    fn from(fl: *Flow, body: *const Body, res: *const infer.Result, depth: u8) resolve.Error!?Found {
        if (depth == 0) {
            if (fl.cut) |c| c.* = true;
            return null;
        }
        if (res.exprs.len != body.exprs.len) return null;
        const r = fl.r;
        const ip = r.ctx.db.env.ip;
        for (body.exprs, 0..) |e, ei| {
            if (fl.full()) return null;
            const c = switch (e) {
                .call => |c| c,
                else => continue,
            };
            if (fl.strict and withinInactive(body, res, @fromBackingInt(@as(u32, @intCast(ei))))) continue;
            const receiver: ?TypedValue = switch (body.expr(c.callee)) {
                .field_access => |fa| if (!res.exprs[@backingInt(fa.lhs)].isType()) res.exprs[@backingInt(fa.lhs)] else null,
                else => null,
            };
            const called = try calleeInstance(r, res, res.exprs[@backingInt(c.callee)], receiver, c.args, null) orelse continue;
            if (std.mem.indexOfScalar(Index, ip.key(called.inst).instance.args, fl.target) == null) continue;
            if (std.mem.indexOfScalar(Index, fl.visited.items, called.inst) != null) continue;
            try fl.visited.append(r.arena, called.inst);
            const ct = try r.itemTree(called.file);
            const ci: u32 = ct.itemOf(called.decl) orelse continue;
            const owner = try r.ownerKey(called.file, ci);
            const callee_body = try r.ctx.get(hir.ItemBody, owner);
            const norm = try queries.normalizeInst(r, called.file, ci, called.inst);
            const callee_res = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full, .inst = norm });
            if (try callIn(r, called.file, ci, callee_body, callee_res, fl.file, fl.item, fl.root_key, fl.all, fl.strict)) |found| return found;
            if (try fl.from(callee_body, callee_res, depth - 1)) |found| return found;
        }
        return null;
    }
};

/// Functions in the standard library that dispatch by method name to methods of their arguments:
/// for `{f}` and the like, `printValue` calls `value.format(w)` and `value.formatNumber(w, ...)`.
/// When a generic method (such as `format(self, writer: anytype)`) has no call site in the
/// project, its instances are computed from the calls at these dispatch sites.
const dispatchers = [_]struct { path: []const []const u8, func: []const u8 }{
    .{ .path = &.{ "Io", "Writer" }, .func = "printValue" },
};

/// Instance of generic method `root` (which contains member `item`) at a standard library
/// dispatch site: the dispatch function calls the method of the same name on an anytype
/// parameter; the receiver is the method's container (not inside a generic function), and the
/// other arguments take the types inferred at the dispatch site
fn dispatched(r: *Resolver, file: FileId, item: u32, root: u32) resolve.Error!?Found {
    const ip = r.ctx.db.env.ip;
    const tree = try r.itemTree(file);
    const name = tree.items[root].name orelse return null;
    const container = tree.items[root].container;
    if (tree.containers[container].parent_item) |p| if (try genericRoot(r, file, p) != null) return null;
    const method: resolve.Def = .{ .item = .{ .file = file, .item = root } };
    const callee = try queries.defType(r, method, null, null);
    const f = switch (ip.key(callee.ty)) {
        .fn_type => |x| x,
        else => return null,
    };
    const g = try infer.genericCallee(r, r.arena, callee, f) orelse return null;
    if (g.body.params.len == 0) return null;
    const receiver: TypedValue = .{ .ty = try queries.containerType(r, .{ .file = file, .container = container }, null) };
    const std_root = try r.ctx.get(database.ModuleGraph.StdRoot, null) orelse return null;
    for (dispatchers) |d| {
        var t = try queries.containerType(r, .{ .file = std_root, .container = 0 }, null);
        for (d.path) |part| {
            const ns = try queries.namespaceOfType(r, t) orelse return null;
            // The dispatcher path is not written at a use site: each namespace's declarations
            // are visible as its own
            const def = try r.memberDef(ns, ns.file, part) orelse return null;
            t = (try queries.defType(r, def, null, null)).asType() orelse return null;
        }
        const ns = try queries.namespaceOfType(r, t) orelse continue;
        const it = switch (try r.memberDef(ns, ns.file, d.func) orelse continue) {
            .item => |x| x,
            else => continue,
        };
        const owner = try r.ownerKey(it.file, it.item);
        const body = try r.ctx.get(hir.ItemBody, owner);
        const res = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full });
        if (res.exprs.len != body.exprs.len) continue;
        for (body.exprs, 0..) |e, ei| {
            const c = switch (e) {
                .call => |c| c,
                else => continue,
            };
            const fa = switch (body.expr(c.callee)) {
                .field_access => |x| x,
                else => continue,
            };
            if (!std.mem.eql(u8, fa.field orelse continue, name)) continue;
            // The receiver is an anytype parameter of the dispatch function
            const n = switch (body.expr(fa.lhs)) {
                .name_ref => |x| x,
                else => continue,
            };
            const l = switch (try r.resolveName(it.file, it.item, body, body.expr_scopes[@backingInt(fa.lhs)], n) orelse continue) {
                .local => |x| x,
                else => continue,
            };
            const binding = body.binding(l.binding);
            if (binding.kind != .param or binding.ty != null) continue;
            const args = try r.arena.alloc(TypedValue, g.body.params.len);
            for (args, 0..) |*a, ai| a.* = if (ai == 0) receiver else if (ai - 1 < c.args.len) res.exprs[@backingInt(c.args[ai - 1])] else .unknown;
            const inst = try infer.instanceOf(r, r.arena, g, f, args);
            if (!value.isConcrete(ip, inst)) continue;
            const norm = queries.genericInst(ip, try queries.normalizeInst(r, file, item, inst));
            return .{ .inst = norm, .owner = owner, .expr = @fromBackingInt(@as(u32, @intCast(ei))) };
        }
    }
    return null;
}

/// Callers in file `in` that the call-site lookup of generic function `root` must infer (member
/// indices, in order): members that mention the function name or an alias and cannot be excluded
/// statically (see `mentionsOnlyOthers`), excluding the function itself and members inside its
/// body. Independent of depth, strictness, and whether all instances are collected: shared by the
/// `Query` and `Instances` of every depth, so files need not be rescanned each time. Cached per
/// file: a lookup that stops once a call site is found does not scan the remaining files.
pub const Callers = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct { root: hir.OwnerKey, in: FileId };
    pub const Value = []const u32;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        const file = key.root.file;
        const root: u32 = (try r.itemTree(file)).itemOf(key.root.item) orelse return &.{};
        const names = (try ctx.get(Candidates, key.root)).names;
        var out: std.ArrayList(u32) = .empty;
        const tree = try r.itemTree(key.in);
        for (tree.items, 0..) |_, i| {
            // Calls inside the generic function's own body (recursion) are abstract too
            if (key.in == file and try enclosedBy(&r, file, @intCast(i), root)) continue;
            if (!try mayMentionAny(&r, key.in, @intCast(i), names)) continue;
            const body = try ctx.get(hir.ItemBody, try r.ownerKey(key.in, @intCast(i)));
            if (!mentionsAny(body, names) or try mentionsOnlyOthers(&r, key.in, @intCast(i), body, names, key.root)) continue;
            try out.append(r.arena, @intCast(i));
        }
        return ctx.db.gpa.dupe(u32, out.items);
    }

    pub fn eql(a: Value, b: Value) bool {
        return std.mem.eql(u32, a, b);
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        gpa.free(v.*);
    }
};

/// Seed lookups at all depths share the import candidates and alias closure related to the
/// target function; no presentation positions are cached.
pub const Candidates = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = hir.OwnerKey;
    pub const Value = *const Data;

    pub const Data = struct {
        arena: std.heap.ArenaAllocator,
        /// Searched files (see `search.searchFiles`) that can reach the target's file via
        /// `@import` chains: lookups of the first instance and of the first few instances follow
        /// their order, so instances found earlier come first
        files: []const FileId,
        /// `files` followed by the remaining searched files: the closure of all instances does not
        /// miss calls in generic code through `anytype` values or comptime type parameters
        all_files: []const FileId,
        names: []const []const u8,
    };

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        const data = try ctx.db.gpa.create(Data);
        errdefer ctx.db.gpa.destroy(data);
        data.arena = .init(ctx.db.gpa);
        errdefer data.arena.deinit();
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        const tree = try r.itemTree(key.file);
        const root: u32 = tree.itemOf(key.item) orelse {
            data.files = &.{};
            data.all_files = &.{};
            data.names = &.{};
            return data;
        };
        const allocator = data.arena.allocator();
        data.files = try allocator.dupe(FileId, try ctx.get(search.ProjectImporters, key.file));
        var all: std.AutoArrayHashMapUnmanaged(FileId, void) = .empty;
        for (data.files) |f| try all.put(r.arena, f, {});
        for (try search.byPath(&r, try search.searchFiles(&r))) |f| try all.put(r.arena, f, {});
        data.all_files = try allocator.dupe(FileId, all.keys());
        const names = try callNames(&r, key.file, root, data.files);
        const owned = try allocator.alloc([]const u8, names.len);
        for (names, owned) |name, *out| out.* = try allocator.dupe(u8, name);
        data.names = owned;
        return data;
    }

    pub fn eql(a: Value, b: Value) bool {
        if (!std.mem.eql(FileId, a.files, b.files) or !std.mem.eql(FileId, a.all_files, b.all_files) or a.names.len != b.names.len) return false;
        for (a.names, b.names) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        const data = @constCast(v.*);
        data.arena.deinit();
        gpa.destroy(data);
    }
};

/// Names that calls to generic function `root` may use: the function name, plus container-level
/// aliases to it in `files` (`const biggest = lib.max;`, including aliases of aliases). Only files
/// whose file index contains these names are checked.
fn callNames(r: *Resolver, file: FileId, root: u32, files: []const FileId) resolve.Error![]const []const u8 {
    const target: resolve.Def = .{ .item = .{ .file = file, .item = root } };
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(r.arena, (try r.itemTree(file)).items[root].name orelse return &.{});
    var changed = true;
    while (changed) {
        changed = false;
        const mention = try mentioning(r, file, names.items);
        for (files) |f| {
            if (!mention.contains(f)) continue;
            const tree = try r.itemTree(f);
            for (tree.items, 0..) |it, i| {
                if (it.kind != .@"const") continue;
                const name = it.name orelse continue;
                if (contains(names.items, name)) continue;
                if (!try mayMentionAny(r, f, @intCast(i), names.items)) continue;
                if (!mentionsAny(try r.body(f, @intCast(i)), names.items)) continue;
                const def = try r.aliasTarget(.{ .item = .{ .file = f, .item = @intCast(i) } });
                if (!std.meta.eql(def, target)) continue;
                try names.append(r.arena, name);
                changed = true;
            }
        }
    }
    return names.items;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// A name in `NameIndex` (see `FileIndex.NameHash`)
const NameHash = FileIndex.NameHash;

fn nameHash(name: []const u8) NameHash {
    return FileIndex.nameHash(name);
}

/// The searched files by the names they contain. Queries that pre-filter files by name read
/// `FileIndex` of the project through this one memo rather than each recording one dependency per
/// file, which takes hundreds of MB on the Zig compiler source.
pub const NameIndex = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = void;
    pub const Value = *const Data;
    pub const Data = struct {
        arena: std.heap.ArenaAllocator.State,
        files: std.AutoHashMapUnmanaged(NameHash, []const FileId),
    };

    pub fn bytes(v: Value) usize {
        return @sizeOf(Data) + @import("../util/mem.zig").arenaBytes(v.arena);
    }

    pub fn compute(ctx: *database.Db.Ctx, _: Key) engine.Error!Value {
        const gpa = ctx.db.gpa;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        var lists: std.AutoHashMapUnmanaged(NameHash, std.ArrayList(FileId)) = .empty;
        for (try search.searchFiles(&r)) |f| {
            for ((try ctx.get(FileIndex.Query, f)).hashes) |hash| {
                const gop = try lists.getOrPut(r.arena, hash);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(r.arena, f);
            }
        }
        const data = try gpa.create(Data);
        errdefer gpa.destroy(data);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var files: std.AutoHashMapUnmanaged(NameHash, []const FileId) = .empty;
        try files.ensureTotalCapacity(a, lists.count());
        var it = lists.iterator();
        while (it.next()) |e| files.putAssumeCapacity(e.key_ptr.*, try a.dupe(FileId, e.value_ptr.items));
        data.* = .{ .arena = arena.state, .files = files };
        return data;
    }

    /// `NameFiles` cuts off what did not change
    pub fn eql(_: Value, _: Value) bool {
        return false;
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        const data: *Data = @constCast(v.*);
        var arena = data.arena.promote(gpa);
        arena.deinit();
        gpa.destroy(data);
    }
};

/// The searched files that contain a name. It changes only when a file gains or loses that name, so
/// other changes to the names of a file do not recompute the queries that read it.
pub const NameFiles = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = NameHash;
    pub const Value = []const FileId;

    pub fn compute(ctx: *database.Db.Ctx, name: Key) engine.Error!Value {
        const index = try ctx.get(NameIndex, {});
        return ctx.db.gpa.dupe(FileId, index.files.get(name) orelse &.{});
    }

    pub fn eql(a: Value, b: Value) bool {
        return std.mem.eql(FileId, a, b);
    }

    pub fn deinit(v: *Value, gpa: std.mem.Allocator) void {
        gpa.free(v.*);
    }
};

const Mentioning = std.AutoHashMapUnmanaged(FileId, void);

/// The candidate files of `target` that contain any of `names`. Candidates are searched files plus
/// `target` itself, which need not be one (see `search.importers`).
fn mentioning(r: *Resolver, target: FileId, names: []const []const u8) resolve.Error!Mentioning {
    var out: Mentioning = .empty;
    for (names) |n| for (try r.ctx.get(NameFiles, nameHash(n))) |f| try out.put(r.arena, f, {});
    const index = try r.ctx.get(FileIndex.Query, target);
    for (names) |n| if (index.contains(n)) try out.put(r.arena, target, {});
    return out;
}

/// Coarse filtering by the member summary first, to avoid building a Body for unrelated members
fn mayMentionAny(r: *Resolver, f: FileId, item: u32, names: []const []const u8) resolve.Error!bool {
    for (names) |n| if (try r.mayMention(f, item, n)) return true;
    return false;
}

fn mentionsAny(body: *const Body, names: []const []const u8) bool {
    for (names) |n| if (search.mentions(body, n)) return true;
    return false;
}

/// Every place where member `i` (in `in`) mentions `names` can be determined without inference to
/// refer to a function declaration other than `root_key`: the member does not call `root_key` and
/// need not be inferred (inferring members that mention common names such as `print` and `init`
/// is the main cost of call-site lookup).
/// False when a mention cannot be resolved, refers to an alias or a field (whose value may be the
/// target), is an enum literal (a decl literal may call the target), or is a field name in an
/// initializer.
fn mentionsOnlyOthers(r: *Resolver, in: FileId, i: u32, body: *const Body, names: []const []const u8, root_key: hir.OwnerKey) resolve.Error!bool {
    for (body.exprs, 0..) |e, ei| {
        switch (e) {
            .name_ref => |n| if (!contains(names, n)) continue,
            .field_access => |fa| if (!contains(names, fa.field orelse continue)) continue,
            .enum_literal => |n| if (contains(names, n)) return false else continue,
            .init => |x| {
                for (x.fields) |fi| if (fi.name) |n| if (contains(names, n)) return false;
                continue;
            },
            else => continue,
        }
        const def = try staticRef(r, in, i, body, @fromBackingInt(@as(u32, @intCast(ei)))) orelse return false;
        const it = switch (def) {
            .item => |x| x,
            else => return false,
        };
        if ((try r.itemTree(it.file)).items[it.item].kind != .@"fn") return false;
        if (std.meta.eql(try r.ownerKey(it.file, it.item), root_key)) return false;
    }
    return true;
}

/// The declaration that `e` (a name or member access) refers to, determined without inference:
/// names are resolved by lexical scope; for a member access whose left side is a namespace, or a
/// value of known type (see `staticValueType`), the member is looked up in the type's namespace.
/// Null when it cannot be resolved.
fn staticRef(r: *Resolver, in: FileId, i: u32, body: *const Body, e: Body.ExprId) resolve.Error!?resolve.Def {
    switch (body.expr(e)) {
        .name_ref => |n| return r.resolveName(in, i, body, body.expr_scopes[@backingInt(e)], n),
        .field_access => |fa| {
            const field = fa.field orelse return null;
            if (try r.evalNamespace(in, i, body, fa.lhs)) |ns| return r.memberDef(ns, in, field);
            const ty = try staticValueType(r, in, i, body, fa.lhs) orelse return null;
            const ns = try queries.namespaceOfType(r, ty) orelse return null;
            return r.memberDef(ns, in, field);
        },
        else => return null,
    }
}

/// The type of value `e` determined without inferring the function body (a single-item pointer
/// yields its pointee type): a global declaration's value takes the declaration's type, and a
/// parameter of the current member takes the type in the signature. Null when it cannot be
/// resolved, or is a type or abstract.
fn staticValueType(r: *Resolver, in: FileId, i: u32, body: *const Body, e: Body.ExprId) resolve.Error!?Index {
    switch (body.expr(e)) {
        .name_ref, .field_access => {},
        else => return null,
    }
    const tv: TypedValue = switch (try staticRef(r, in, i, body, e) orelse return null) {
        .item => |it| blk: {
            switch ((try r.itemTree(it.file)).items[it.item].kind) {
                .@"const", .@"var" => {},
                else => return null,
            }
            break :blk try queries.defType(r, .{ .item = it }, null, null);
        },
        .local => |l| blk: {
            if (l.file != in or l.item != i or body.binding(l.binding).kind != .param) return null;
            const sig = try r.ctx.get(queries.Infer, .{ .owner = try r.ownerKey(in, i), .mode = .signature });
            if (@backingInt(l.binding) >= sig.bindings.len) return null;
            break :blk sig.bindings[@backingInt(l.binding)];
        },
        .file => return null,
    };
    if (tv.ty == .unknown or tv.isType()) return null;
    const ip = r.ctx.db.env.ip;
    const ty = switch (ip.key(tv.ty)) {
        .ptr_type => |p| if (p.size == .one) p.child else return null,
        else => tv.ty,
    };
    return if (ty == .unknown) null else ty;
}

/// The first call to generic function `root_key` in caller `i` (in `in`; see `Callers`) that
/// yields a concrete instance
fn findIn(r: *Resolver, in: FileId, i: u32, file: FileId, item: u32, root_key: hir.OwnerKey, names: []const []const u8, depth: u8, strict: bool) resolve.Error!?Found {
    const owner = try r.ownerKey(in, i);
    const body = try r.ctx.get(hir.ItemBody, owner);
    const res = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full });
    if (try callIn(r, in, i, body, res, file, item, root_key, null, strict)) |s| return s;
    if (try loopCall(r, in, i, owner, body, res, null, names, file, item, root_key, null, strict)) |s| return s;
    // The caller itself is inside a generic function (such as `run(op, dst: anytype, ...)`, which
    // dispatches by enum to the generic implementations): the arguments are abstract, so infer the
    // caller under its call-site instance and search again; the caller's instance comes from the
    // lookup one level shallower
    if (depth == 0 or try genericRoot(r, in, i) == null) return null;
    if (!mayCall(r.ctx.db.env.ip, body, res, root_key)) return null;
    const outer = try r.ctx.get(Query, .{ .owner = owner, .depth = depth - 1 }) orelse return null;
    const seeded = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full, .inst = outer.inst });
    if (try callIn(r, in, i, body, seeded, file, item, root_key, null, strict)) |s| return s;
    if (try loopCall(r, in, i, owner, body, seeded, outer.inst, names, file, item, root_key, null, strict)) |s| return s;
    if (outer.inst) |oi| if (try evaluatedCallIn(r, owner, body, seeded, oi, file, item, root_key, null, strict)) |s| return s;
    // No valid call under the first instance (e.g. the call is in a `switch (Q.kind)` prong that
    // the instance does not execute): try the caller's other instances in turn
    for (try r.ctx.get(Instances, .{ .owner = owner, .depth = depth - 1 })) |other| {
        if (other.inst == outer.inst) continue;
        const res3 = try r.ctx.get(queries.Infer, .{ .owner = owner, .mode = .full, .inst = other.inst });
        if (try callIn(r, in, i, body, res3, file, item, root_key, null, strict)) |s| return s;
        if (try loopCall(r, in, i, owner, body, res3, other.inst, names, file, item, root_key, null, strict)) |s| return s;
        if (other.inst) |oi| if (try evaluatedCallIn(r, owner, body, res3, oi, file, item, root_key, null, strict)) |s| return s;
    }
    return null;
}

/// The first call to `root_key` in member `i` (in `in`) that yields a concrete instance according
/// to inference result `res`. A function passed as a value together with an argument tuple into
/// another call (`Thread.spawn(.{}, f, .{ a, b })`, `@call(.auto, f, .{ a, b })`) also counts as
/// a call with the tuple elements.
/// When `all` is not null, adds the instances of all calls (deduplicated) to it and returns null.
fn callIn(r: *Resolver, in: FileId, i: u32, body: *const Body, res: *const infer.Result, file: FileId, item: u32, root_key: hir.OwnerKey, all: ?*Collector, strict: bool) resolve.Error!?Found {
    if (res.exprs.len != body.exprs.len) return null;
    for (body.exprs, 0..) |e, ei| {
        switch (e) {
            .call, .builtin_call => {},
            else => continue,
        }
        // When `strict`, calls in code the caller does not compile under this instance (such as
        // the other prongs of `switch (Q.kind)`) produce no instances; the lookup is relaxed only
        // when the strict one finds nothing at all (all calls are in branches that no instance in
        // the project compiles), so that some instance is still available
        if (strict and withinInactive(body, res, @fromBackingInt(@as(u32, @intCast(ei))))) continue;
        const site: Site = .{ .r = r, .in = in, .i = i, .body = body, .res = res, .expr = @intCast(ei), .file = file, .item = item, .root_key = root_key, .all = all };
        switch (e) {
            .call => |c| {
                // Method call: the receiver is the first argument
                const receiver: ?TypedValue = switch (body.expr(c.callee)) {
                    .field_access => |fa| if (!res.exprs[@backingInt(fa.lhs)].isType()) res.exprs[@backingInt(fa.lhs)] else null,
                    else => null,
                };
                if (try site.instance(res.exprs[@backingInt(c.callee)], receiver, c.args)) |x| return x;
                if (try site.passed(c.args)) |x| return x;
            },
            .builtin_call => |b| if (try site.passed(b.args)) |x| return x,
            else => {},
        }
    }
    return null;
}

/// Whether inference result `res` may contain a call to `root_key`: the value of a callee
/// expression, or of a function argument passed along with a tuple (see `Site.passed`), is not a
/// known other function or other value. Values already resolved in the abstract inference are the
/// same under every instance of the caller (unknown conditions select no branch), so when all of
/// them are excluded, the caller's instances would not find a call either, and the caller's call
/// sites need not be searched.
fn mayCall(ip: *InternPool, body: *const Body, res: *const infer.Result, root_key: hir.OwnerKey) bool {
    if (res.exprs.len != body.exprs.len) return true;
    for (body.exprs) |e| switch (e) {
        .call => |c| if (mayBe(ip, res.exprs[@backingInt(c.callee)], root_key) or mayPass(ip, body, res, c.args, root_key)) return true,
        .builtin_call => |b| if (mayPass(ip, body, res, b.args, root_key)) return true,
        else => {},
    };
    return false;
}

/// Like `Site.passed`: an argument immediately followed by an anonymous tuple literal
fn mayPass(ip: *InternPool, body: *const Body, res: *const infer.Result, args: []const Body.ExprId, root_key: hir.OwnerKey) bool {
    if (args.len < 2) return false;
    for (args[0 .. args.len - 1], args[1..]) |f_e, tuple_e| {
        const init = switch (body.expr(tuple_e)) {
            .init => |x| x,
            else => continue,
        };
        if (init.ty != null) continue;
        for (init.fields) |fi| {
            if (fi.name != null) break;
        } else if (mayBe(ip, res.exprs[@backingInt(f_e)], root_key)) return true;
    }
    return false;
}

/// Value `tv` may be function `root_key` under some instance: the value is unknown or contains
/// abstract parts, or is that function itself
fn mayBe(ip: *InternPool, tv: TypedValue, root_key: hir.OwnerKey) bool {
    const v = tv.val orelse return true;
    if (!value.isConcrete(ip, v)) return true;
    return switch (ip.key(v)) {
        .fn_value => |f| f.file == root_key.file and f.decl == root_key.item,
        else => false,
    };
}

/// A call expression in `callIn`
const Site = struct {
    r: *Resolver,
    in: FileId,
    i: u32,
    body: *const Body,
    res: *const infer.Result,
    expr: u32,
    file: FileId,
    item: u32,
    root_key: hir.OwnerKey,
    all: ?*Collector,

    /// A function value in the arguments immediately followed by an anonymous tuple literal: the
    /// function is called with the tuple elements
    fn passed(s: Site, args: []const Body.ExprId) resolve.Error!?Found {
        if (args.len < 2) return null;
        for (args[0 .. args.len - 1], args[1..]) |f_e, tuple_e| {
            const init = switch (s.body.expr(tuple_e)) {
                .init => |x| x,
                else => continue,
            };
            if (init.ty != null) continue;
            const elems = try s.r.arena.alloc(Body.ExprId, init.fields.len);
            for (init.fields, elems) |fi, *out| {
                if (fi.name != null) break;
                out.* = fi.value;
            } else if (try s.instance(s.res.exprs[@backingInt(f_e)], null, elems)) |x| return x;
        }
        return null;
    }

    /// A call with `callee` (and the receiver) and arguments `args`: returns the call site when
    /// callee is `root_key` and the instance is concrete
    fn instance(s: Site, callee: TypedValue, receiver: ?TypedValue, args: []const Body.ExprId) resolve.Error!?Found {
        const r = s.r;
        const inst = (try calleeInstance(r, s.res, callee, receiver, args, s.root_key) orelse return null).inst;
        const site_owner = try r.ownerKey(s.in, s.i);
        const norm = queries.genericInst(r.ctx.db.env.ip, try queries.normalizeInst(r, s.file, s.item, inst));
        if (s.all) |c| {
            try c.add(r.arena, .{ .inst = norm, .owner = site_owner, .expr = @fromBackingInt(s.expr) });
            return null;
        }
        return .{ .inst = norm, .owner = site_owner, .expr = @fromBackingInt(s.expr) };
    }
};

/// The called generic function and concrete instance of a call: when callee is the value of a
/// generic function and the instance computed from the arguments (and receiver) is concrete. When
/// `only` is not null, only calls to it are considered (the callee is compared before computing
/// the instance).
const Called = struct { file: FileId, decl: @import("../syntax/ItemTree.zig").AstId, inst: Index };

fn calleeInstance(r: *Resolver, res: *const infer.Result, callee: TypedValue, receiver: ?TypedValue, args: []const Body.ExprId, only: ?hir.OwnerKey) resolve.Error!?Called {
    const ip = r.ctx.db.env.ip;
    const fv = switch (ip.key(callee.val orelse return null)) {
        .fn_value => |v| v,
        else => return null,
    };
    if (only) |k| if (fv.file != k.file or fv.decl != k.item) return null;
    const f = switch (ip.key(callee.ty)) {
        .fn_type => |f| f,
        else => return null,
    };
    const g = try infer.genericCallee(r, r.arena, callee, f) orelse return null;
    const skip: usize = @intFromBool(receiver != null);
    const tvs = try r.arena.alloc(TypedValue, g.body.params.len);
    for (tvs, 0..) |*a, ai| a.* = if (ai < skip) receiver.? else if (ai - skip < args.len) res.exprs[@backingInt(args[ai - skip])] else .unknown;
    return instanceOfValues(r, callee, f, g, tvs, only);
}

/// `calleeInstance` when the arguments (including a method receiver) are already evaluated.
fn calleeInstanceValues(r: *Resolver, callee: TypedValue, args: []const TypedValue, only: ?hir.OwnerKey) resolve.Error!?Called {
    const ip = r.ctx.db.env.ip;
    const fv = switch (ip.key(callee.val orelse return null)) {
        .fn_value => |v| v,
        else => return null,
    };
    if (only) |k| if (fv.file != k.file or fv.decl != k.item) return null;
    const f = switch (ip.key(callee.ty)) {
        .fn_type => |f| f,
        else => return null,
    };
    const g = try infer.genericCallee(r, r.arena, callee, f) orelse return null;
    return instanceOfValues(r, callee, f, g, args, null);
}

fn instanceOfValues(r: *Resolver, callee: TypedValue, f: infer.FnType, g: infer.Generic, args: []const TypedValue, only: ?hir.OwnerKey) resolve.Error!?Called {
    const ip = r.ctx.db.env.ip;
    const fv = switch (ip.key(callee.val orelse return null)) {
        .fn_value => |v| v,
        else => return null,
    };
    if (only) |k| if (fv.file != k.file or fv.decl != k.item) return null;
    const inst = try infer.instanceOf(r, r.arena, g, f, args);
    if (!value.isConcrete(ip, inst)) return null;
    return .{ .file = fv.file, .decl = fv.decl, .inst = inst };
}

/// The innermost generic function containing member `item` (the member itself, or an enclosing
/// function via a container defined in its body)
pub fn genericRoot(r: *Resolver, file: FileId, item: u32) resolve.Error!?u32 {
    const tree = try r.itemTree(file);
    var cur: ?u32 = item;
    while (cur) |it| : (cur = tree.containers[tree.items[it].container].parent_item) {
        if (tree.items[it].kind == .@"fn" and try isGeneric(r, file, it)) return it;
    }
    return null;
}

/// A function with comptime (including implicit) or anytype parameters, or one that returns a
/// comptime-only type
fn isGeneric(r: *Resolver, file: FileId, item: u32) resolve.Error!bool {
    const owner = try r.ownerKey(file, item);
    const body = try r.ctx.get(hir.ItemBody, owner);
    for (body.params) |p| {
        const b = body.binding(p);
        if (b.is_comptime or b.ty == null) return true;
    }
    const decl = try r.ctx.get(queries.DeclType, .{ .owner = owner });
    const f = switch (r.ctx.db.env.ip.key(decl.ty)) {
        .fn_type => |f| f,
        else => return false,
    };
    for (f.params) |p| if (try eval.isComptimeOnly(r, p)) return true;
    return eval.isComptimeOnly(r, f.ret);
}

fn enclosedBy(r: *Resolver, file: FileId, item: u32, root: u32) resolve.Error!bool {
    const tree = try r.itemTree(file);
    var cur: ?u32 = item;
    while (cur) |it| : (cur = tree.containers[tree.items[it].container].parent_item) {
        if (it == root) return true;
    }
    return false;
}

/// The type contains abstract parameters or unknown parts: worth re-inferring under a call-site
/// instance. An array length that depends on no abstract parameter is the same in every instance
/// (see `value.isSettled`).
pub fn wanted(ip: *InternPool, tv: TypedValue) bool {
    if (tv.ty == .unknown or !value.isSettled(ip, tv.ty)) return true;
    if (tv.ty == .type_type) return tv.val == null or !value.isSettled(ip, tv.val.?);
    return false;
}
