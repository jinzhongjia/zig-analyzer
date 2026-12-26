# zig-analyzer design

zig-analyzer is a language server (LSP) for Zig 0.17. Current stage: feature-complete and entering large-scale pre-production validation on real projects.

## Related documents

- `docs/diagnostics.md`: the definition of diagnostic consistency with the compiler, the file model (origin, compile context, file identity), and the live and compiler diagnostic pipelines.
- `docs/perf.md`: performance targets and current status (latest data only), benchmark tooling, and current acceptance results.
- `docs/features/completion.md` and `docs/features/auto-import.md`: completion, including builtin completion, item kinds, ordering, member paths, snippets, and expected types.
- `docs/features/navigation.md`: goto, hover, signature help, and type / value display.
- `docs/features/references-rename.md`: find references, rename (also of files), document highlight, and workspace symbol.
- `docs/features/code-actions.md`: code actions, organize imports, removing unused parameters, unused captures, and naming checks.
- `docs/features/inlay-hints.md`, `docs/features/semantic-tokens.md`, `docs/features/document-structure.md` (folding, selection ranges, document symbols), and `docs/features/formatting.md`.
- `docs/features/runnables.md`: run, debug, and test commands from the build graph, and their code lenses.

---

## Design goals

1. **Incremental**: a query-based engine (dependency tracking + early cutoff) reuses results across requests; editing only a function body does not invalidate the analysis of other functions.
2. **Error-tolerant**: any input (including half-written code) yields a lossless syntax tree and as much semantic information as possible; results that cannot be inferred are `unknown`, which propagates without reporting errors or guessing.
3. **Semantic correctness first**: generics and type construction use real comptime evaluation, not pattern matching; inside a generic function body without a concrete instance, inference uses the instances from the call sites.
4. **Low latency**: edits are not blocked by read requests, and outdated requests can be canceled.
5. **Diagnostics 100% consistent with the compiler**: diagnostics come only from the official Zig implementation; zig-analyzer's own semantic analysis serves only IDE features and never publishes error diagnostics (see `docs/diagnostics.md` for the definition).
6. **Build integration**: the project model is obtained through the official build system protocol (`zig build --listen=-`), without maintaining a custom build runner; without `build.zig`, it falls back to single-file mode and remains usable.

### Non-goals

- Persisting analysis results to disk (the cold-start budget is already met; see `docs/perf.md`).
- Non-LSP features such as a debugger or a test runner.

### Design principles

1. **Everything is a query**: apart from inputs, all derived data are pure-function queries, cached and invalidated by the engine.
2. **Signatures separate from function bodies**: the declaration skeleton (ItemTree) contains no function bodies and is the most important early cutoff point.
3. **Stable IDs**: cache keys do not depend on indices that shift with edits (AstId and relative positions within a member are used instead).
4. **Unknown is a first-class citizen**: any problem in user code is data (`ERROR` nodes, `unknown`), not an error, and is not turned into a diagnostic either.
5. **Reuse the official implementation**: formatting, parse errors, and AstGen use `std.zig` directly; semantic errors are produced by the compiler process.

---

## Layers

```
server/       LSP main loop, scheduling, cancellation, workspace and project management
ide/          hover · completion · goto · refs · rename · inlay hints · code actions · naming · unused · lint …
ide_db/       reference search · call-site seeds
sema/         InternPool · type inference · comptime interpreter · type rendering
names/        module graph · import / name resolution
hir/          function body IR lowering · local scopes
syntax/       error-tolerant lossless CST · local reparse · ItemTree · AstId · typed AST layer · file indexes (FileIndex, StringLiterals, ErrorSets)
diagnostics/  live (official parser + AstGen) · compiler (ErrorBundle) · compile sets
project/      build system protocol client · child-process ErrorBundle validation · zig env · builtin.zig generation
base/         Vfs · URI · inputs · ProjectModel
db/           query engine
util/         helpers shared by all layers: LSP position conversion, structural comparison, memory statistics, logging
lsp/          types generated from metaModel.json · JSON-RPC · transport
```

- Each layer depends only on the layers below it; tests may reference higher layers to drive end-to-end scenarios.
- All queries are registered in `database.zig` to form a single `Db` type. The names layer and the layers above it obtain `Db.Ctx` and the queries of the lower layers through it.
- `Config.zig` (the settings and the project configuration file) sits beside `database.zig`: its settings use types of the IDE layers, and the IDE layer reads its schema to complete `zig-analyzer.zon`.

---

## Query engine (`db/`)

### Verification and early cutoff

A memo records `verified_at` / `changed_at` and its dependencies. After an input changes, dependencies are verified one by one; when a recomputation produces an equal value, the old `changed_at` is kept and nothing downstream is recomputed. A query may declare `computeIncremental(ctx, key, prev)` to receive its previous value (used for local reparse). A compute may read a derived query with `getUntracked`, which brings it up to date without recording it as a dependency; this is only valid when the result is determined by the dependencies it does record (see HIR).

### Durability

Set from the file's origin (see `docs/diagnostics.md`) when contents are written: high for the Zig installation and fetched packages, medium for generated files, low otherwise; verification skips unchanged levels as a whole. Files read from disk on demand are low.

A memo that passes verification takes the current lowest durability of its dependencies: when an input's durability is lowered but early cutoff keeps its value, downstream memos must not keep skipping verification.

### Cycles and depth

Each thread keeps an active query stack; a cycle calls the query's `cycleFallback`.

- A result in a cycle is not written to a memo, and its reader does not record it as a dependency: the dependencies it read go to the nearest frame not in a cycle. Memos therefore form no cycles among themselves, and early cutoff on a member's old memo cannot mask a change seen by the cycle's entry.
- Such a result is freed when the query that read it returns, or at the end of the read transaction when read outside any query. A value may point only into values of queries that are never in a cycle (those that read no query declaring `cycleFallback`, such as the syntax queries and `FileDecls`), so nothing else can hold it, and a read that computes a cycle repeatedly does not accumulate its results.
- During verification, a memo whose dependencies lead through a cycle back to a query on the stack is unverifiable until that query is popped: reading it recomputes it, and verifying other memos treats it as changed.
- When nested computations exceed the native stack limit (48 MiB on 64 MiB worker stacks, 4 MiB elsewhere), they fall back the same way, and no query on the stack writes a memo. The interrupted read computes from the bottom of the stack and retries, so deep chains complete in segments; at most 16 segments per top-level read, so infinite recursion terminates.

### Cancellation

- `pending_write` counts write transactions waiting for the exclusive lock. While it is nonzero, read queries return `error.Canceled` on entry to `get`, canceled computations write no memos, and read requests stop (see "Read requests"). A write transaction decrements it only after acquiring the lock, so overlapping writes do not clear each other's registration.
- `waitPendingWrites` waits until `pending_write` is zero; a read that begins afterwards sees the changes of the writes that were waiting. Diagnostic publishing, read requests, the background tasks (indexing, compile sets), and the comparisons that decide whether to write (external changes against the known text, a module graph update against the current one, a scan against the listed files) call it before beginning a canceled read again: the lock's mutex is not fair, so a read that begins again at once can take the shared lock ahead of the waiting write, be canceled again, and keep the write waiting for as long as it retries.
- A write may declare the inputs it changes (`beginWriteOf`), and a read the inputs its results may depend on (`Mark`): a write cancels only the reads it may affect, and the others finish first.

### Concurrent reads

Read transactions that need the same memo brought up to date do it once: the first claims it, the others wait, then use what it wrote or claim it themselves when nothing was written. A memo whose dependencies did not change at its durability is verified by the durability check alone, under its table's lock and without the claim: that verification computes nothing and only marks the memo, so concurrent reads repeating it are harmless. Waiting reads are canceled like running ones. A wait that would close a cycle of read transactions is not taken: the read computes the memo on its own stack, where the cycle falls back as usual.

### Memory reclamation

A query may declare `lru` (count) and `lru_bytes`; eviction deletes the value and keeps the dependencies. Capacities can be changed with `cache.capacity` and `cache.queries`. `resetQueries` clears the type-related queries a generation at a time, together with `InternPool.reset`.

An evicted memo whose dependencies changed cannot compare its new value with the old one, so it counts as changed. A query may therefore declare `fingerprint`, which eviction keeps; values with the same fingerprint must be equal. A recomputed value with the same fingerprint keeps the original changed_at. `FileItemTree` declares a 128-bit hash of what its `eql` compares, and `ItemBody` a hash of the `ItemSyntax` it is lowered from. Without them, editing or reverting a file whose item tree or bodies were evicted recomputes everything that depends on them, and in a long session that is most of the closures of `AllInstances`, which then read back the evicted syntax trees and inference results.

Eviction normally waits for a moment without read transactions, but one read transaction can compute a large part of a project under many instances. A query may therefore declare `lru_read_bytes`: above that size, a read evicts the least recently used values that nothing holds. A read pins the value until the compute that read it returns, or until its transaction ends when read outside any query; values store no pointers into the values they read, so nothing else can hold it. Only `Infer` declares it, at 512 MB: recomputing it costs little there, while the syntax trees and bodies are read again so often during such a computation that evicting them dominates its time.

### Allocator

Release builds use `PagedAllocator`, one heap shared by all threads: cached values are allocated on worker threads but freed on the threads that sweep and run write transactions, so a block freed by any thread must be reusable by any thread. `std.heap.smp_allocator` splits its free lists by thread slot, so resident memory keeps growing over a session.

- Blocks up to 32 KiB come from 64 KiB pages carved from 4 MiB segments; each page holds one size class. Larger allocations are mapped directly and unmapped when freed. Keeping freed mappings for reuse by allocations of the same length saves page faults but raises the peak resident memory of the long session (see `docs/perf.md`), so they are not kept.
- A size class allocates from the page that most recently got room, reusing blocks likely still cached; pages with less than an eighth of their blocks in use get new blocks only when no other page has room, which lets the rest become empty.
- Empty pages go to a pool shared by all classes, which keeps 256 committed and returns the others to the system. The analyzer has transient peaks of several GB, so memory that is never returned would stay near the peak; the cost is the system time of faulting pages in again. Segments stay mapped: once all its pages are returned, a segment keeps only its header page resident.
- Returning pages differs per platform: `madvise(MADV_DONTNEED)` on Linux; a new mapping on macOS, where `madvise` leaves the resident size unchanged; decommit on Windows.
- On Linux, segments are excluded from transparent huge pages: with THP `always`, touching a page would back the whole 2 MiB around it.

### Errors and results

Only `Canceled` and `OutOfMemory` propagate within the engine. Query results are self-contained immutable values that store IDs, never pointers to other memos.

---

## Syntax layer (`syntax/`)

`std.zig.Ast` is used only for formatting (rendered by the version-specific copies in `src/ide/render/`) and AstGen diagnostics, not as the IDE syntax tree: its recovery from half-written expressions such as `foo.` is coarse-grained, it does not preserve trivia structure, and its node indices shift globally, which makes local reparse impossible.

- **Red-green CST**: hand-written recursive descent following the official PEG grammar that never fails. Where no structure can be recovered, an `ERROR` node is produced; concatenating the tree's text always yields the source. Every node records summary bits of its whole subtree — whether it contains a `container_decl` and whether it contains an `@import` — so a walk that looks for one of them skips a subtree whose bit is clear. The local reparse computes the bits of the nodes it builds by hand (the copied ancestors and the spliced roots).
- **Local reparse**: an edit inside a brace-balanced `block` / `container_decl` reparses only that node. An edit at the top level reparses from two members before the edit (or the start of the file) through the first member that starts after the edit, and reuses the old members after it when that member parses the same as before with no errors in it or at its end; otherwise it reparses to the end of the file. The edit range is found with scans that compare a vector of bytes at a time. The result must equal a full parse (ensured by corpus and random-edit tests). The file text is shared, not copied: `FileText` and every parse result of the file hold a reference to a reference-counted buffer, so an edit allocates only the new text and the next parse retains it. A parse whose contents come from disk (no `FileText`) keeps a copy of them. An incremental result holds the results it was built on, whose arenas keep the reused nodes, but not their copies of the text: its tokens point into the reparsed fragments, so its own source is freed with its last user. The chain therefore grows by the reparsed nodes only, and a full parse replaces it once that growth exceeds the size of the full parse at its base.
- **Incremental derived values**: `FileItemTree`, `FileAstIdMap`, `ItemSummaries` and `ImportStrings` are rebuilt from their previous value after a reparse. What a top-level member contributes to them depends only on its own subtree, so the members whose node is the same green node as in the old tree are copied (AstIds are assigned again in the same order, node offsets shifted), and only the reparsed members are visited. A green node can be compared by pointer only while the old tree is alive: `FileAstIdMap` holds its parse result, and the other values record the id of a parse result they describe (`Parse.id`, unique in the process), which must be in the new result's chain of `base` results; otherwise they are built from scratch. Early cutoff keeps the old value, so a value equal to the new one is moved on to the new parse result. Random-edit tests and the corpus check compare every value with one built from scratch.
- **ZON mode**: the root of a `.zon` file holds a single expression parsed as Zig; other tokens go into `ERROR` nodes. Whether the file stays within the ZON subset is diagnosed by `zig ast-check --zon`.
- **ItemTree**: the declaration skeleton of a file, without function bodies. When only bodies change its value stays the same, so neither the name layer nor signature inference is invalidated. It also holds the file's `//!` doc, so that completion and hover can show the doc of an imported file without its syntax tree, which is evicted far sooner (see Memory reclamation). A ZON file has one member, its root expression, which is a BodyOwner and not a declaration.
- **AstId**: derived from the parent AstId, kind, name, and ordinal among same-named nodes, and stable across edits. Nodes inside function bodies are located by their HIR `ExprId`.
- **Position-independent summaries**: `ItemNames` and `ContainerRels` hold no absolute positions (those stay in `ItemSummaries` / `FileAstIdMap`), so moving code does not invalidate semantic search.
- **String literals**: `StringLiterals` holds the decoded value of each string literal outside test names with the offset of its first occurrence, so rename checks the string references of a candidate file without parsing and decoding it again. The offsets are part of the value: an edit that moves a literal changes it, so the reported position follows the literal. At most 16 MiB of decoded literals are kept resident; a file evicted from the query is read again from a new parse, with the same result.
- **Typed AST layer** (`ast.zig`): centralizes which child node holds which information; accessors return optionals.
- **Incomplete names**: an unterminated quoted identifier is recovered as a name in syntactic decisions; HIR lowers a reference without a valid name to an unknown expression.
- **Line table**: `LineStarts`, the line starts of a file's `SourceText`, is computed once per revision of the text. Requests and diagnostics convert between byte offsets and LSP positions with it (`offsets.LineIndex`), so a conversion scans only the line of the position. The scans for line breaks and for runs of ASCII bytes (one code unit per byte in every encoding) compare a vector of bytes at a time where the compiler backend supports vectors, under the condition `std.mem` uses.

### Nesting depth

Neither the parser nor the tree limits depth; recursion is limited only by the thread stack (64 MiB on workers). Deeper nesting than that overflows and crashes the process, which the client restarts; current limits are far above real code.

Responses that return nested structures do limit depth, because `std.json.Stringify` panics past 256 levels with safety checks: selection ranges keep the innermost 200 levels, document symbols list 100 levels, and requests whose params nest more than 128 levels (they may be echoed back) are answered with `InvalidParams`.

---

## Name layer and HIR (`names/`, `hir/`)

### Module graph

The graph comes from the build graph, plus:

- `std`: `std/std.zig` of the compile step's `zig_lib_dir`, or of the zig environment.
- `builtin`: generated by `zig --show-builtin` with the module's options in the compilation that reaches it first, with inheritance as in the compiler. It is cached globally by zig version, detected native target, and options, so a host change generates it again. zig runs with the global cache as its local cache (unless `ZIG_LOCAL_CACHE_DIR` is set): it would otherwise look for a `build.zig` above the server's working directory, which on case-insensitive file systems also matches the standard library's `Build.zig`, and create a `.zig-cache` there.
- `root`.
- A module for the `build.zig` of the project and of each dependency package with one, as in the maker's configure program.

### Module membership

- A file's modules come from the compile sets of the compile steps, and it can belong to several (an exe and a test sharing a root).
- Compile sets follow the `@import`s in the syntax tree, not ZIR: a file with a parse error has no ZIR, but what it imports keeps its modules while it is edited. Each module checks its named import table by exact string before treating a `.zig` or `.zon` name as a relative path (as in the compiler, e.g. `addAnonymousImport("build.zig.zon", ...)`; a spelling with no exact table entry, such as `./foo.zig` when only `foo.zig` is registered, resolves relatively); a named import whose root is unknown does not fall back to a sibling file. A relative `@import` leaving the module's root directory is not followed, as in the compiler.
- Compile sets are recomputed when the imports of a reached file change, without waiting for a build, so a new `@import` joins the module at once.

### Several modules, one name

When modules resolve the same `@import` name to different targets (whether different named modules, or a named module in one and a relative `.zig` / `.zon` file in another), name resolution uses the highest-priority module: diagnostics steps first (native-target ones first), then other compile steps in build graph order (`diagnostics.steps` changes it). Position makes no difference.

- Goto on an `@import` returns all targets in that order.
- A member reached through such an import corresponds to the member at the same name path in each other target: goto lists them all, and the use is a reference of each, recorded as ambiguous since renaming it would break the other modules. `Resolver.moduleAlternatives` maps a definition in a file the import reaches directly; `Resolver.pathAlternatives` evaluates the name path of a use or alias (`cfg.sub.value`, through constants) in each other target, so the member may also be in a file reached past the import.
- In a test compilation, `@import("root")` is the test runner. A custom runner is a module of its own: it has the tested root module's import table, and relative imports are confined to the runner's module directory.

The resolved targets of a file's `@import` strings, in import-string order, are a derived query (`FileImportTargets`): it reads the file's import strings and the module graph, and, for `@import("root")` in a file outside the module graph, the workspace files and their import strings. The import graph of a search (`ImportGraph`), `search.reachable` for files outside that graph, and `Resolver.moduleAlternatives` read it.

### Files in no module

Single-file roots, files in no compile set, files during project loading, and build scripts are in a compilation of their own (`ModuleGraph.none`): they use std of the zig environment and a native Debug `builtin`.

`@import("root")` is `unknown` there, since such a file may be imported by another or run by `zig test`; values read through `@hasDecl(root, ...)` are therefore `unknown` and produce no inactive code. Navigation targets the files that may be compiled as the root (`Resolver.singleFileRoots`).

### Compilations

A compilation (`ModuleGraph.Compile`) determines `@import("std")`, `@import("root")`, each `builtin`, and the type layout; steps with the same root, standard library, and builtin are one compilation. Code is analyzed in the compilation of the code that reaches it, as the compiler compiles a shared file once per compilation: a Windows exe and its host tool read std with their own `builtin`, and two workspace folders never read each other's `root`.

- The compilation is part of the instance context of the sema queries and of the identity of the values they produce. It travels like an instance, normalized to null in a file's own compilation (`ModuleGraph.home`), so a project with one compilation analyzes every file once with unchanged keys.
- A computation runs entirely in one compilation (`enterContext`), as the compiler never mixes them.
- Only the analysis is per compilation: files, trees, HIR, indexes, returned locations, and declarations (`Def`, `OwnerKey`) are not, so references, rename, and workspace symbol see each position once.
- Shared files are analyzed lazily, only for the members a compilation uses (cost in `docs/perf.md`).

### Name resolution and HIR

- **Name resolution**: local scopes, then the chain of enclosing containers; `a.b.c` resolves along `@import`, container definitions, `@This()`, and aliases. An imported `.zon` file is a value, not a namespace.
- **HIR**: function bodies, initializers, comptime / test blocks, field types and defaults, and the ZON root are BodyOwners, lowered to an error-tolerant IR (not ZIR, which syntax errors prevent) along with local scopes. A Body records one dependency, `ItemSyntax`: a hash of the member's text and how it is lowered, without its position. Every edit of a file changes `FileAstIdMap`, which holds absolute positions, so `ItemSyntax` runs again for each member read, but a member with unchanged text keeps its value, and its Body is neither lowered again nor, when evicted, restored to be compared. `ItemBody` locates the node through an untracked read (`Ctx.getUntracked`), which is valid because the Body is determined by the member's text and lowering mode.

---

## Semantic layer (`sema/`)

### Core queries

`DeclType` (type and comptime value of a declaration; reads only the signature), `Infer` (BodyOwner + instance → type and target of every expression), `CallEval` (comptime calls, memoized per instance and arguments), `ErrorSetOf`, `LocalValue` (one local of a member, inferred from its initializer alone), `LocalEval` (a local constant as the interpreter computes it by executing its function), and `CapturedVar` (a local variable as a container in the function body captures it).

### InternPool

The unique representation of types and comptime values. The identity of a container type does not depend on its field types, so recursive types form no cycles.

- Past `sema.max_intern_pool_mb` it is reclaimed as a generation once no read is in progress; this changes no result, so it cancels nothing. The reclaim also waits until the type information is twice the most one request has added: otherwise every later request would infer it all again and exceed the limit once more.
- Interpreter integers are interned only when a result is handed out, so comptime loops do not bloat the pool.
- A value of an optional or error union type is represented by its payload, and `null_value` is the null of every optional type (and the null C pointer). A non-null optional whose payload is itself represented as null (a `??u8` holding a null `?u8`, or a `?[*]T` made from a null C pointer, which the compiler wraps as a non-null optional) is an `opt_payload` of its type, so it never equals the null of that type. Coercing to an optional decides from the source type whether null stays null (`null` itself, or an optional that coerces in memory such as `?*T` to `?*const T`) or becomes the payload, and comparisons of optionals of different depths coerce to the deeper one, their peer type. Since a value does not always give back its type, `CallEval` keys record the argument types; when the source type is unknown and the value is represented as null, there is no value.
- A pointer to an array, a slice and a many-item pointer are represented by the elements they point to (an aggregate of the pointer type); other pointers are a `ptr_value` holding the pointee. Interned with the type of an optional or error union holding it (the result of a call returning `?[]const u16`), a pointer to elements is a `ptr_value` holding the array of those elements: once unwrapped, a slice or many-item pointer reads that array as its elements, with its own element type.
- Error sets, pointer attributes (`align`, bit ranges, `addrspace`, `volatile`, `allowzero`), and function types (calling convention, `noinline`, `comptime` and `noalias` parameters) follow the compiler's identity and derivation rules (`fieldPtrType`, `elemPtrType`, `builtin.target.cCallingConvention()`). An attribute that cannot be evaluated is unknown, never equal to another, and printed as such (`align(unknown)`, `callconv(unknown)`).
- As in the compiler, a parameter or return type of a function declaration is generic when the parameter is `anytype` or the type expression refers to a parameter (also from a container defined in it): it is `anytype` in the function type (`fn (comptime type, anytype) anytype`), `null` in `@typeInfo`, and not part of the type's identity. The inferred error set of `!T` is named after its function (`@typeInfo(@typeInfo(@TypeOf(main.f)).@"fn".return_type.?).error_union.error_set`).
- An enum value is its member (`enum_tag`) whenever a member has it, so each value has one representation; a value of a non-exhaustive enum that no member has is its tag integer (`enum_unnamed`), and a `switch` takes the `_` prong for it, as the compiler does.

### Inference

Bidirectional inference mirrors Zig's result type semantics, with peer type resolution where branches merge; `unknown` absorbs everything. To decide whether a call is generic, the call site reads only the callee's parameter forms (`ParamForms`), so callers are not re-inferred when only a body changes.

- An enum literal received by an anytype parameter refers to a member of the type it is coerced to in the callee's instance (`testing.expectEqual(.x, actual)`).
- As in the compiler, an anytype parameter is comptime when the argument's type is comptime-only (`comptime_int`, `type`, an enum literal, a function): the instance records the argument's value rather than its type, so the signature and the body see it (`@TypeOf(arrOf(3))` is `[3]u8` for `fn arrOf(x: anytype) [x]u8`), and `Any(5)` and `Any(6)` are different instances. An argument whose value cannot be determined keeps its type, and so does an argument that refers to storage that can change (see **Calls** in the comptime interpreter section): such a call runs on the caller's storage.
- As in the compiler, a branch whose condition or `switch` operand is comptime-known gives the type and value of the branch that executes, and the other branches are inactive. `switch` items are coerced to the operand type (the tag type for a tagged union); a scalar item matches by value and a range `a...b` by both bounds inclusive.
- Outside a comptime context, inference gives a string literal only its type, so a slice coerced from it has no value. Where the compiler needs such a value, the interpreter evaluates the expression under the current bindings: a field of a tuple or anonymous struct literal is a comptime field whenever its value is comptime-known (`.{@as([]const u8, "abc")}`, which gives `std.fmt.comptimePrint` with slice arguments its value), and a call to a non-inline function returning a comptime-only type runs at comptime, so all its arguments, anytype ones included, are evaluated at comptime.
- As in the compiler, each anonymous struct literal `.{ .a = x }` has a type of its own: the type records the literal's location (file, owning item, expression), so two literals with the same contents are different types, while one literal evaluated again with the same field types and values is the same type. Tuple literals with the same contents are the same type.
- The capture of an `inline` prong on a tagged union is inferred per payload, like a loop over types.
- `@tagName` and `@errorName` of a comptime-known operand are string literals `*const [N:0]u8`, as in the compiler (`Sema.zirTagName`); when inference has no value for the operand (a tagged union literal, `@enumFromInt`, a call in a container-level initializer), the interpreter evaluates the name, and the type is `unknown` when it cannot. Only a runtime operand gives `[:0]const u8`.
- A `comptime x: anytype` parameter takes the type of the argument, which the instance records with the value, as the compiler records the argument as a value of its type: arguments of different types are different instances even when their values have the same representation (`@as(?u8, 3)` and `@as(u8, 3)`, `null` of different optional types), and a parameter whose argument type is not known is `unknown`.
- Builtin operands have the result types the compiler gives them (`AstGen.builtinCall`), in inference and in the interpreter alike, so result-type builtins inside them (`@intCast(n)`, `@floatFromInt(n)`) have values: the field type for `@unionInit`, the element type of the destination for `@memset`, the element type of the array or vector in the result type for `@splat`, the float or float vector in the result type for the float math builtins, the type argument for `@mulAdd`, `u16` for the bit count of `@Int`, and `u32` for the length of `@Vector`. As in `Sema.zirRoundCast`, the operand of `@floor` / `@ceil` / `@trunc` / `@round` must be a float before it is coerced, so `@ceil(3)` has no value with any result type.
- The operand of `&` takes the child of a single-item pointer result type, and a list literal coerced to a slice or a many-item pointer is an array of its length with the sentinel of the pointer (`Sema.zirValidateArrayInitRefTy`), so its elements have result types (`&.{@splat(1)}` as a `[]const [3]u8`). Both look through optionals and error unions (`Type.optEuBaseType`), in inference and in the interpreter alike.
- An instance records the values of comptime arguments and the types of anytype arguments. A function returning a comptime-only type (such as `type`) executes at comptime, and the compiler memoizes such calls by the argument values, so its instance records every anytype argument as it records a `comptime x: anytype` one, by value and with its type: `AnyCap(@as(u8, 3))` and `AnyCap(@as(u8, 4))` are different instances, and a container defined in the body is a different type in each when it captures the argument. Whether an argument is recorded by value is read per argument (`Instance.byValue`).

### `.zon` files

- `@import` of a `.zon` file yields its value (`ZonValue`), processed by the official parser and ZonGen; with errors it is `unknown`, without guessing at half-edited content. Without a result type, values are as in the compiler: anonymous structs, tuples, `comptime_int`, and so on. As in the compiler, each struct literal of a `.zon` file has a type of its own: the type records the file and the path of field and element indices to the literal, so literals with the same contents are different types, and two imports of a file give the same type.
- With a result type, scalars are coerced, and anything else is evaluated at the root of the file with that type, since the compiler parses the text according to that type: an optional parses as its payload, a single-item pointer as its pointee, and a slice literal as an array of its elements. A value stored in a comptime field must equal the field's default. Infinity and NaN are available for float result types although they are invalid without one. For example, when the fields of a typed configuration are known, `config.has_hal` in `if (config.has_hal) @import("hal") else void` chooses a branch. When the file has errors or the root has no value of that type, only the type is taken.
- Editing a `.zon` file infers its root with the result type of its import sites (`ZonImports`, read through `ZonResultType`). When all import sites with a result type agree, ignoring optionals and single-item pointers around the value, that type is used; when they differ or depend on a generic parameter, there is none, without guessing. Completion, goto, references, and inlay hints then behave as for the same typed literal in a `.zig` file.
- The dependency chain is `.zon` root → `ZonResultType` → `ZonImports` → importers' inference → the imported value, which uses `ZonValue` (`ZonShape` for validation against a result type) and can evaluate the root with the type from that import site. Evaluating the imported value does not query `ZonResultType`.

### comptime interpreter

Executes on HIR: arithmetic by bit width, control flow, calls, container construction, `@typeInfo`, and type-constructing builtins. Runtime values and extern functions are `unknown`, so std's generic containers and `std.meta` need no special-casing. Builtins meaningful only at runtime and `@intFromError` cannot be evaluated.

- **Integers**: a value that fits i128 is a machine integer (a u128 value keeps its bit pattern), computed by bit width without allocation. Values of `comptime_int` outside i128 and of types wider than 128 bits (up to `u65535`) are arbitrary-precision (`big_int` in the InternPool, which records the type), computed with `std.math.big` by the rules of the compiler's `Sema/arith.zig`; their layouts follow `std.zig.target.intByteSize` / `intAlignment` for every width.
- **Container-level initializers**: the compiler evaluates the initializer of every container-level declaration at comptime, including variables (`threadlocal`, `export`, and those in any container), whose initial value must be comptime-known. When inference gives a constant no value or a type with unknown parts as its value (`[_]u8` for `[n]u8`), or a declaration without a type annotation a type with unknown parts (no type at all, or `[_]u8` for an array whose length a non-inline loop computes, since inference does not execute such loops), the interpreter executes the initializer. When inference has a value or there is no annotation, the result is taken only when its type fills in the unknown parts of the inferred type and agrees with every part inference knows (`value.completes`), and so does its value when inference has one; otherwise the declaration keeps what inference gives. A variable takes only the type of the result: its value can change at runtime, so it is never shown and no comptime read of the variable gets it.
- **Limits**: backward branches are counted as in the compiler (default quota 1000, `@setEvalBranchQuota`), and evaluation never gives up before the compiler does: `CallEval` restarts counting with the current quota. Memory is limited to 1 GB, checked before aggregates expand; interned values nest at most 256 levels.
- **Calls**: a call goes through `CallEval` with interned arguments unless an argument refers to interpreter storage that can change: an aggregate or pointer passed to a runtime parameter, or a pointer to a `var` (directly, inside an aggregate, or behind constants) passed to an anytype or comptime parameter. Such a call runs on the caller's storage, so its writes and the pointers it returns stay visible, as in the compiler, which does not memoize a call whose arguments can mutate comptime state. Pointers to constants, to container-level declarations and to temporaries are interned, so those calls stay memoized.
- **Vectors and pointer arithmetic**: vector operators, `@reduce`, `@select`, and `@shuffle` work element by element with the scalar operators. A pointer into interpreter storage is a storage cell, a path into it, and, for many-item pointers and ranges, a window of elements; `p + n` / `p - n` on `[*]T` / `[*c]T` moves the window within the array (up to just past its end), and `p - q` counts the elements between two pointers into the same array. An interned pointer that records its place in a container-level declaration (see **Pointers**) moves within that declaration's storage. Other interned constant data is distinguished by value; arithmetic on a pointer to it places the elements in a constant cell shared by equal data within one evaluation, so the moved pointers compare and subtract with each other.
- **Goto for constructed types**: names are computed at comptime, so they are traced back to the string literal they came from, through call sites when passed as arguments; names from `@typeInfo(X)` go to the member of X. An untraceable name goes to the call that constructs the type. Fields of anonymous values go to the field names in their initializers.
- **`comptime var`**: tracked in statement order; once it may be modified indirectly, or in branches and loops that are not inferred per iteration, its value is unknown from there on. A `for` inferred for iteration n takes the value at the end of iteration n - 1. The body of a `defer` is inferred where its block is left, after the statements of the block, so its writes take effect at the block's exit; an `errdefer` body is inferred there too, but its writes are discarded, as it runs only when the function returns an error. The compiler analyzes a defer body once per exit that runs it (every `return`, `break`, `continue` and `try` that leaves the block, and its end; for an `errdefer`, the exits that may return an error), each with the `comptime var` values of that exit. Each exit records the values of the `comptime var`s the body reads; the body is inferred with the values all its exits share, the others unknown, and only the end of the block continues after it.
- **Captured locals**: a container defined in a function body captures the values the body has computed for the function's locals when it reaches the container, as in the compiler (`getCaptures`). When a member reads a local constant of the enclosing function and inferring the constant's initializer alone gives no value (it reads a local array, or a local variable that earlier statements modify), the interpreter executes the function in the container's instance up to the constant's definition (`LocalEval`). A local variable (a `comptime var`, or a `var` in a comptime block) can change between two containers, so its value belongs to the container that captures it: the container defined directly in the function body around the member that reads it (nested containers pass the capture on). The interpreter executes the function up to that container's expression and takes the variable's value there (`CapturedVar`), so containers defined before and after a modification capture different values, and the containers of two instances compare equal when they capture equal values of the same types (`@as(u8, 3)` and `@as(u16, 3)` are different captures, as the compiler interns a captured value with its type). Containers defined in the initializer of a container-level declaration, in a field's default value, or in a container-level comptime block capture the same way, since the compiler evaluates those at comptime (`analyzeNavVal`): `LocalEval` and `CapturedVar` execute the member's body in the member's instance context, with the type annotation (the field type for a default value) as its result type. A test body runs at runtime, and its locals get no such values. A container in the body, condition, or continue expression of a loop is defined again in every iteration: where the interpreter reaches it, its instance records the values of the function's locals other than parameters that it captures (`Instance.captured`), so iterations that capture different values define different types and iterations that capture equal values the same type, as in the compiler, and members read those locals from the instance. The same holds for the loops of a container-level declaration's initializer and of a field's default value, which have no instance of their own: such a container gets an instance of the member (in the instance the container has otherwise) that applies only to the code of the containers the member's body defines, while the body itself and its locals stay in the enclosing instance. Inference without the interpreter, which does not reach such a container per iteration, gives these locals no value: `LocalEval` and `CapturedVar` do not take values in loops. When the instance records only the type of an anytype argument (the function does not return a comptime-only type), values that depend on its value stay unknown. The call sites that produce the instance are not known, so the execution counts backward branches against the default quota, raised by `@setEvalBranchQuota` in the function itself; when only a caller's larger quota lets the function reach the constant or the container, its value is unknown.
- **Pointers** point into the interpreter's storage: locals, temporaries, and one cell per container-level declaration whose address is taken in the evaluation. Writes through them reach the variable, and `@fieldParentPtr` goes back from a field to the value containing it. They compare as in the compiler, equal when they point to the same location of the same storage. `&` of a container-level declaration, or of a field or element of one, points to that declaration's storage, the same for every `&` of it in an evaluation; `&` of a function points to the function, and so does a function body compared with a pointer to that function, whose type is their peer type (the compiler coerces the body with `analyzeNavRef`). `&` of a value that is not a place (a literal, an initializer, a call result), a `++` result that is a pointer, and pointers to a constant local, a parameter, a capture, or a value a container reads from its enclosing function or declaration (`&c` in a container that captures the constant or parameter `c`; the compiler rejects `&` of a captured `comptime var`) point to anonymous constants, which are the same constant for equal values of the same type (constants holding pointers are not compared by value). Each execution of a constant's binding has its own anonymous constant, so pointers taken in different iterations of a loop point to the value of their iteration. The alignment of a constant local declared with `align` is part of its identity and is not tracked, so its comparison with another constant of equal value is unknown. A `++` of two interned operands is interned as a string literal is, so it is the same interned value as an equal literal. An interned pointer into a container-level declaration (stored in a declaration's value, passed to or returned from a memoized call, or taken by `&` in type inference) records that place: the declaration and the field and element steps into its value (`InternPool.Key.ptr_base`, the compiler's `nav` base address). An interned pointer into an anonymous constant whose value is known and holds no pointer records its place the same way, with the constant's type and value in place of the declaration (the compiler's `uav`). Comparisons, `&p.x`, `&p[i]`, `&p.*`, slicing and `@fieldParentPtr` through it, also when it is the result of a call or of slicing (`&retArr()[1]`, `&retArr()[1..][0]`), continue from that place in the declaration's or the constant's storage, so with `const p = &s.b;`, `p == &s.b` holds and `@fieldParentPtr("b", p)` is `&s`, and a pointer to a constant returned from a call or held by a container's declaration (`const p = &c;`) or by another constant (`const c = &x;`, also in type inference) equals `&` of an equal temporary, as in the compiler. Pointers to anonymous constants interned outside the interpreter (string literals) record no place, so compared with such a pointer, and as a comptime argument of an instance, a pointer into an anonymous constant counts by the data it points to alone. Other interned pointers keep only the data they point to, not which storage holds it: compared with a pointer into a declaration or an anonymous constant, they are unequal when that data, including the sentinel of their type, cannot be at that location, and the comparison is unknown otherwise. Local variables and results of operations are storage of their own, distinct from declarations and from each other. A variable is distinct from anonymous constants as well, except that the compiler stores a variable of a zero-bit type as the anonymous constant of its only value, so for such a variable that comparison is unknown. Where pointers are compared without the interpreter (type inference of a container-level declaration, values captured by a container), only their interned values are known: the same value is the same location when it records one, pointers through which different data is visible are unequal, and the comparison is unknown otherwise, so equal data alone never makes two pointers equal (type inference then evaluates the declaration in the interpreter).
- **Bit and memory reinterpretation**: `@bitCast`, `@backingInt`, and `@fromBackingInt` pack the operand in logical bit order (fields of packed containers from the least significant bit, array and vector elements by index), as the compiler's `bitCastVal` does, so the results do not depend on the target. A pointer into interpreter storage cast to another pointee type (`@ptrCast`, as in `std.mem.asBytes` / `bytesAsValue`) stays a view of that storage: a load reinterprets the bytes of the outermost value the pointer is a byte offset into (elements of arrays, fields of extern structs) in the target's byte order, and a store writes its bytes back, so later reads of the original variable and of other views see it. An interned pointer that records its place in a container-level declaration is cast in that declaration's storage; other interned constant data is cast in a copy whose place is not known here. Compared with a pointer into the same storage whose path parts from it at a reinterpretation, such a pointer may point to the same memory, so the result is unknown. Nested arrays of one base element type are rearranged element by element instead. Types without a well-defined layout make the evaluation give up, as the compiler reports an error there; pointers, optionals, and unions in reinterpreted memory are `unknown`.
- **comptime-only types** are cached per type (`ComptimeOnly`); recursive types take the least fixpoint.

### Generic function bodies

Without a concrete instance, a body is inferred under an abstract instance: `comptime T: type` is an abstract parameter shown as `T`, and a container defined in the body is the same type as the call that names it (`Pair(A, B)`). A container in the function's prototype is outside the abstract instance in the function's own type, which that instance is made from, so arguments still coerce to it; elsewhere it has the abstract instance, computed once at the entry of that cycle (`SignatureInst`). **Call-site seeding** then infers under a call site that yields a concrete instance, and hover notes the source. An instance under which the code at the position does not execute is skipped for one that executes it; code that is inactive in the abstract inference too (a branch on the target, such as `if (builtin.os.tag == .windows)`) executes under no instance, so every instance's inference is used there, as find references uses it. Call sites are looked for only in files containing the function's name, found through one index of the names of all searched files (`NameIndex`), so that a change to a file's names recomputes the lookups only for the names it gains or loses.

- **First instance** (hover, goto, completion): call sites are searched in the target's file, then importers by import distance and path order, so the result depends only on the source, not on which files were opened. Lookup goes up at most 16 levels through generic callers.
- **All instances** (references, rename, goto, hover on member names, last stage of semantic tokens): a closure (`AllInstances`) from calls outside generic functions, type flow, and dispatch sites in std, propagated until no new instance appears, with no truncation by depth or count. Code that compiles has finitely many instances; when argument nesting exceeds 64 levels or instances exceed 2^18, the closure is marked incomplete and rename and naming fixes refuse.
- **Instance selection**: a `Refiner` shared by hover, goto, completion, and semantic tokens picks, per position, an instance where the code is active and the target has a concrete type, trying the first instance, the first 32, then all. Goto lists the target under that instance first, then under every other active instance, since the same member name can refer to different declarations. Hover shows the declaration under that instance and follows it with the number of other declarations by default, or with `hover.instances = full` with each of them once, in the same order, with its location and complete hover.
- **Only real instances**: when a caller calls the target through its own comptime type parameter, only its real instances are used, without piecing one together from the target's container. Callers whose every mention already resolves to something else are not inferred or followed (common names such as `print`).
- **Comptime type arguments**: when a container is passed as a type argument and the target is called through the parameter (`ctx.get(Q, key)` → `Q.compute(ctx, key)`), the dispatch file need not import the target, so the lookup follows the calls that pass this type.
- **Arguments only execution knows**: when a generic caller under a concrete instance calls the target with arguments that inference leaves abstract, such as a `comptime var` counter a loop increments (`paramName(T, m, n)` after `n += 1`), the interpreter runs the caller under that instance and records the arguments of every execution of that call (`EvaluatedCalls`); each recorded execution gives an instance, and arguments that inference does know must agree. Executions recorded before the interpreter stops are kept, since they did run with those arguments.
- **Function values and std dispatch**: `Thread.spawn(.{}, f, .{ a, b })` and `@call` use the tuple elements as arguments; methods with no call sites get instances from std dispatch sites such as `std.Io.Writer.printValue`.
- **`@hasDecl` / `@hasField`** on abstract parameters are unknown, so branches depending on them are not judged inactive.
- **Heterogeneous loops**: over comptime-known lists of types or values, tuples with differing element types, and `inline` switch prongs, inference runs one iteration at a time when the type at the cursor cannot be determined. Noreturn iterations are not chosen; containers defined in the body take that iteration's instance, and the captures they read have the values of that iteration: since the inference of that iteration is the one that reaches the container, a capture read there is inferred by running the same inference up to the capture. Hover notes `inferred from iteration <n> of the loop at <location>`. Without a chosen iteration, containers in the body of an `inline` loop or prong take the instance of an undetermined iteration, which is no particular iteration: the loop variables they read have their types and no values, as the compiler gives them a value only in each unrolled iteration. An `inline for` inferred as a whole that breaks out of the loop (`break :blk ...`) is unrolled one iteration at a time as well, since only the iterations whose comptime condition selects the break reach it: a break takes the peer of its value's types in the iterations that reach it, and the loop does not return when an iteration's body ends `noreturn` without a break to the loop itself.
- **Nested heterogeneous loops**: the compiler analyzes the body of an inner loop once per combination of iterations of the enclosing ones (`repeat_inline` restarts the outer body, which contains the inner loop). For a position in nested loops, inference runs one combination at a time, outer loops first; a partial combination, in which the loop variables of the inner loops have no value, is taken only when none of its refinements determines the type at the cursor (`[n]E` would be `[_]u8`). An inner loop whose list depends on an outer loop variable is unrolled within each iteration of the outer loop. The seeds of the enclosing loops are carried by a chain of iteration instances of the member, so a container in the inner body takes the instance of every loop containing it, and an inner iteration n starts from the `comptime var` values that iteration n - 1 left in the same outer iterations. Hover lists the iteration of each loop, outermost first. Goto and references cover every combination.
- **Defer exits**: a defer body whose exits read different `comptime var` values is inferred once per group of exits with the same values (an exit seed, which stops the inference once the body has been inferred at that exit), as a region combined with the enclosing loops like a loop iteration. The compiler unrolls an `inline for` or `inline while`, so when a pending defer reads a `comptime var` that such a loop modifies and the loop is inferred as a whole, each iteration that reaches an exit counts as its own exit: the inference of the whole loop takes the exits from each iteration's inference (`Result.loop_exits`; an iteration of an `inline while` starts from the values the previous one left after the continue expression, and they are inferred until the condition fails), stops at an iteration whose body does not return, and, without breaks out of the loop, gives the modified `comptime var`s their values after the last iteration. An `inline` switch prong needs no such counting: on a runtime operand the compiler rejects a store to a `comptime var` in it, so its copies have the same values at an exit. Hover shows the value at the first such exit (`inferred from the exit at <location>`, with `in iteration <n> of the loop at <location>` for an exit inside an unrolled loop, or `the end of the block at <location>`) and the others as set by `hover.instances`; goto and references cover every exit.
- **Caching**: search results store owners, expression identities, and instances, converted to positions only at presentation, so edits that only shift positions do not repeat the search. The callers of each function in a closure are cached in two parts: those inside generic functions and the instances from type flow (`GenericCallers`), which do not depend on the target and are shared by the closures of all targets, and those outside generic functions (`RootCallers`), filtered to the files that import the target when the function's file does not.

### Other build configurations

Members that do not exist under the current configuration (`posix.system.EVFILT.READ` on another OS) are looked up in the containers of other configurations, collected along aliases and comptime-conditional branches. Candidates are unlimited; alias and inference chains stop at 16 levels so that mutual references do not cycle.

### Target-dependent layout

Parameters are computed per compilation (`ContextTarget`) from the target parsed from its root module's builtin.zig, by the rules of the compiler's `Type.abiAlignment` / `abiSize`, and results depending on them are invalidated when the target changes. Error set width comes from the compile step's `error_limit`. The byte order of the target decides comptime memory reinterpretation (see the comptime interpreter).

- Outside every compilation, only what all builtins agree on is used (`TargetAbi`); the rest is `unknown`.
- When builtin.zig cannot be read, the last parsed parameters are used; when it was never read, only integers of at most 1 byte have a known layout.
- Values std does not define are `unknown` (AVR's 32-bit `long double`, the C types of ps3 / contiki / managarm).

---

## Build integration (`project/`)

### Build system protocol

zig-analyzer is a client of `zig build --listen=-`: the handshake checks `build_system_version`, `bsp_configuration` gives the build graph, builds are requested per step, and `bsp_step_completed` gives the `ErrorBundle` and generated paths. `bsp_configuration_failed` is published as diagnostics of `build.zig`. The same process provides the project model and compiler diagnostics.

A diagnostics step that fails without reporting errors (a missing system library, a failing Run step: the cause is only on the maker's stderr) is named at the end of the build progress, and the user is warned once.

### Module discovery

- The build graph contains only modules reachable from steps. A project without a compile step gets a probe package in `.zig-cache/zig-analyzer/exports` with an object step per exported module; what it reads is used only for membership and never built.
- C bindings are modules rooted at generated files from translate-c (Zig 0.17 removed `@cImport`), whose paths become known during the build.
- As those paths arrive, the compile set is recomputed, throttled to at least 1 second and 4 times the last recompute's duration: reading build events shares a task with recomputing, and on the Zig compiler one recompute takes seconds, so a fixed interval would stall the build.
- Generated paths are resolved against the local cache the maker actually uses, derived from the build graph path, so `--cache-dir` and `ZIG_LOCAL_CACHE_DIR` are respected.
- Packages whose root directory name is their hash are fetched packages, told apart from user code; `--fork` packages are not.

### Restarts

A restart runs as a new instance: the maker and its children are ended, and the new instance replaces the old one when its first build completes. Until then the old model and diagnostics stay in effect.

Triggers:

- `build.zig`, `build.zig.zon`, `zig-analyzer.zon`, or a build script of the project or a dependency package is saved or changes on disk;
- a configure input declared by `build.zig` changes (the build graph's `path_deps`), as `zig build` repeats configure then;
- the build configuration changes;
- the maker crashes (the 0.17 maker can panic after a build, see [zig-maker-build-request-race.md](zig-maker-build-request-race.md)): restarted at once, at most 3 times in a row without a completed build, since the crashes it recovers from are races waiting would not avoid;
- the local cache or its `h` directory is deleted or replaced, because the maker writes through handles opened at startup and would otherwise fail silently (checked by inode around each build).

Creating or deleting `build.zig` in a root starts or stops the project.

Failures:

- Configuration failing while the old instance has a model drops the new instance: the model stays, and the configuration errors replace its compiler diagnostics until `build.zig` is saved.
- An abandoned instance (too many crashes, protocol mismatch) clears the old diagnostics and keeps the model until the next save.
- A build graph that cannot be read stops the maker until `build.zig` is saved, and the user is told.
- A maker that exits before sending a build graph failed configure, so it is not restarted; the user is shown the stderr line with the cause (the last 64 KiB of stderr is always kept).
- `bsp_configuration_failed` without errors (a `build.zig.zon` or package problem) takes the located errors from stderr and publishes them on `build.zig.zon`.

### Sub-projects

A library often keeps examples or benchmarks as projects of their own under its root, each with a `build.zig` and a `build.zig.zon` that depends on the library by `.path` (`.lib = .{ .path = "../.." }`). Their files resolve `@import("lib")` only through their own build, so the root's project cannot analyze them, and a rename in the library would leave their uses behind.

- A sub-project is a directory under a root with `build.zig`, other than a root, that has a `build.zig` and whose `build.zig.zon` depends by `.path` on such a root or on another sub-project. Nested projects without such a dependency are not sub-projects: the Zig source tree has dozens of test projects, none of which depends on it, and none is loaded. Each workspace walk finds them again, and so does saving a nested `build.zig` or `build.zig.zon`.
- With `build.sub_projects` (default on), a sub-project's project is started on demand: when one of its files is opened, and when find references, rename, or a fix that edits references needs it. The latter applies to a sub-project with a file the request's name filter matches (the identifier index find references uses; `build.zig.zon` files are skipped, since their fields are the build system's): the request records the sub-projects, starts their projects outside its read transaction, waits until their first loads have ended, and runs again. Sub-projects that mention no such name stay unloaded, so renaming in a library with many examples loads only those that use it. A started sub-project's project stays loaded like a root's.
- A sub-project whose project failed to load is not waited for. One that is still not loaded after the wait (its project failed to load or cannot be started), or any while loading is off, leaves its uses out: rename and the fixes fail with the sub-project and the reason instead of returning a partial edit, and find references lists what it found. With loading off, its files get the unloaded-project hint.
- Removing a root, deleting its `build.zig`, turning the setting off, or a sub-project that no longer qualifies stops the projects of the sub-projects concerned.

### Process management

The maker and its children are a process group led by a watchdog `sh` on POSIX and a Job Object with `KILL_ON_JOB_CLOSE` on Windows, as is each single-file `zig build-obj`; however the server exits, they end with it. Shutdown does not wait for builds or publish their results. A maker ended this way never deletes a poisoned build graph left in `<local cache>/tmp`, so the server deletes it.

### zig environment

At startup `zig env` gives the lib, std, and global cache directories; when it fails the user is warned, since nothing works without them.

- `zig.lib_path` and `zig.global_cache_path` override them after validation and are passed through `ZIG_LIB_DIR` and `ZIG_GLOBAL_CACHE_DIR` to every zig process started after `zig env` (the build runner, single-file compiles, the builtin.zig generation, and the `zig ast-check` of live diagnostics), so all use the same standard library as name resolution.
- `zig.builtin_path` replaces `builtin` only for files in no project.
- Changes are applied again, restarting projects when the directories change. The effective environment, whether its lib directory is Zig's own source tree, and the default builtin.zig are published together as one immutable `Server.Toolchain`, so readers see values that belong together without a lock; a replaced toolchain or environment is freed only at exit, since running tasks may still use it.

### Version coupling

The `Configuration` format and in-process AstGen come from the standard library zig-analyzer is compiled with. zig-analyzer builds with Zig 0.17.0 and 0.17.1, and works with either as the user's zig whichever one built it. The build graph file has no version number and is read as raw structs, so it is read only from these versions, whose formats are compatible (`ZigEnv.supported_versions`), and its lengths and indices are validated first.

- When the user's zig is another of these versions, in-process AstGen would not match it, so live diagnostics use `zig ast-check`; everything else works as usual.
- `Parse.Dialect`, from the user's zig, selects the rules that differ, with versions other than 0.17.0 following the latest. The CST parser (the `SyntaxDialect` input): only 0.17.0 accepts doc comments on `...`. Type layouts (`InternPool.Target`): in 0.17.0 the size of a `@Vector` whose alignment is capped at the stack alignment (32-bit ARM, aarch64 and s390x) is its byte size padded to the alignment rather than rounded up to a power of two, and a pointer is aligned to its size even where the maximum integer alignment is smaller (AVR, spork8). The layouts of scalar types and the stack alignment that caps vector alignment come from `std.Target` of the Zig that zig-analyzer was built with and do not follow the user's zig (the stack alignments of those vector architectures are the same in both versions): with different versions they can disagree with the compiler on uncommon targets (C types and floats on sparc, xtensa, spirv64, amdgcn, avr and ez80, and types containing them). Builtin documentation: the links and notes name the user's version; the texts of the two versions are otherwise identical, so there is one generated table. Naming diagnostics link to the style guide of the user's version.
- Formatting uses the renderer of the user's zig, in process, and the parser of the standard library zig-analyzer is compiled with (see `docs/features/formatting.md`).
- With any other version, the build system is not started for roots with `build.zig`: no compiler diagnostics or named imports, only `zig ast-check` live diagnostics, and no single-file compiles there. The user is told at startup.
- Other files still compile in single-file mode; the `ErrorBundle` is validated as in `docs/diagnostics.md`, never read out of bounds, though contents may be garbled.
- Release versions are semantic versions independent of Zig versions. `.version` in `build.zig.zon` is the version, and a release is its tag `v<version>`; git only adds what follows it: `0.1.0` at the tagged commit, `0.1.0+12.gd8b0905` after it, `0.1.0-dev+d8b0905` while the tag does not exist. `build.zig` is marked not cacheable because git's answer is outside the configure cache.

---

## Server and concurrency (`server/`)

`Server` groups its state with the lock that protects it: client capabilities (`ClientCaps`, written once at `initialize`), open documents (`Documents`), the diagnostic publish queue and what was last sent (`PublishQueue`, `Sent`), single-file mode (`SingleFiles`), and background indexing and workspace scans (`Indexing`, `Scans`). Indexing and scans run one pass at a time (`Rerun`): scheduling during a pass makes the running task do another one. Test hooks (`Server.hooks`) exist only in test builds.

`Server.zig` holds the state, the message loop, and request scheduling and cancellation. The work behind it is split by concern, each file taking the `Server` as its first argument: `doc_sync.zig` (open and virtual documents), `file_changes.zig` (changes on disk and file watcher registration), `config_sync.zig` (pulling and applying settings), `project_set.zig` (startup, the zig toolchain, workspace roots and sub-projects, compile contexts, and `Workspace` instances), `indexing.zig` (module graph updates, workspace scans, background indexing), `publishing.zig` (the publish queue, debouncing, semantic cache resets), `file_diagnostics.zig` (computing a file's diagnostics), `health.zig` (current problems and recent warnings, reported by `zig-analyzer/health`), and `slow_log.zig` (slow request reports). The request handlers live by feature in `server/handlers/` (navigation, completion, hover, inlay hints, references, rename, code actions, document structure, semantic tokens, inspection, health): they convert between LSP types and the results of `ide/`, and `request_handlers` maps each method to its handler and scheduling mode.

Settings read on hot paths, inside queries, or under locks that come before `config_mutex` (`slow_request_ms`, `debounce_ms`, `max_intern_pool_mb`, `callsite_seeding`, `sub_projects_enabled`, `poll_interval_ms`) are also kept in atomics, written together when the configuration is applied.

### Write transactions

Writes (document sync, configuration, workspace and file events) run serially: register as waiting → wait for readers to exit → apply and advance the revision. No transaction is opened when inputs are unchanged, because an identical write would still cancel in-flight reads.

### Requests during project loading

Requests using name resolution are answered at once on what is known so far while the zig environment or a project's first load is pending; a hover says the project is still loading, and other answers may lack results.

With `sema.wait_for_project`, they are held until the load ends and every answer is complete; besides explicit cancellation and shutdown, only a change to the request's own document text ends the wait. While the configuration that starts projects is in flight they are held either way. A restart does not end a first load. Syntax features never wait.

### Read requests

Reads run concurrently on snapshots and are canceled by `$/cancelRequest` and writes. A request is answered on the state when it was received: when a later write interrupts it or its task starts reading after one, it gets `ContentModified`. The server's own updates (module graph, file list, live backend, files loaded from disk) are not ordered with requests: a request they interrupt runs again on the new state once they have taken the lock (`waitPendingWrites`), as the text it refers to has not changed, so loading a project does not fail requests. Requests depending only on text are canceled only by text writes. A response is serialized inside the read transaction, since it may point into memoized values, and written to the client after the transaction ends. A semantic token response is written before the refresh caused by an edit that arrived after its snapshot: requests hold a send order from before their read transaction ends until their response is written, and the refresh takes the same order (see `docs/features/semantic-tokens.md`).

Formatting copies the text and line table inside its read transaction and parses and renders after it ends, so edits do not wait for the whole-file work. Before answering, it checks that no write to the text, syntax dialect, or renderer has begun since the request was received, and answers `ContentModified` otherwise, because edits computed on the old text would be applied after the client's edit. A write of any order that is still waiting for the lock makes it discard the result and run again once the write has taken the lock, so the retry reads the new text, dialect, or renderer. Code actions whose live diagnostics are not prepared end their read transaction, prepare the live result outside it, and run the handler again (see `publishing.prepareLive`), so AstGen or `zig ast-check` does not run in the transaction.

### Diagnostic publishing

Edit-triggered publishing is debounced per file; live diagnostics are computed outside read transactions. During a compile the previous results are kept, then replaced atomically; compile results are immutable and reference counted.

- The queue coalesces by file, and a file being computed is published once more after it finishes.
- A publish interrupted by write transactions runs again until its result is sent, however often it is interrupted; it waits for each write to take the lock first (`waitPendingWrites`). When preparing the live diagnostics fails, the query computes them instead of the publish waiting for a preparation.
- A file's diagnostics may depend on other files' text, so other open files are recomputed when a document is edited, opened, or closed or a file changes on disk, and sent only when they differ.
- Edit-triggered publishes bypass the queue: each takes an increasing sequence number before reading state, and only results no older than the last sent are sent.

### Configuration

Options come from the client (`initializationOptions`, `workspace/configuration`), and a project-root `zig-analyzer.zon` can override project options; `src/Config.zig` describes each option. Pulled or pushed settings replace the current ones; a `null` section in a pull reply leaves them in effect.

### Exit

On `exit` and end of input, in-flight reads are canceled rather than awaited (`shutdown` still waits), then projects stop. When `initialize` gives a `processId`, the server also exits with the client, since stdin may be inherited and never closed; it uses pidfd, kqueue, or a process handle, and polls every 2 seconds only when none is available.

### External changes

The server registers `workspace/didChangeWatchedFiles` when the client supports it. With `files.watcher = auto`, it watches every file itself when the client cannot register or rejects the registration, and otherwise only files outside the workspace folders, which clients do not watch. `server` always watches on the server, and `client` never does. Clients report folder changes by the folder's path only, so such an event applies to every known file under it. When the server takes over watching, it compares known files with the disk once. It does the same for each file it starts watching: a file is interned and read before the server watches it, and a change in between is not notified. Only files with a known text are read for the comparison, and a file still being read is compared once the read is done.

Files of interest are interned files, configure inputs, and root build files, excluding dependency libraries. Open documents are included: buffers win over disk, but builds read the disk.

A batch of changes reads its disk contents before taking the write lock, so a large checkout does not stall other messages; the state decisions and database writes then re-check open documents under the lock, and batches are applied one at a time in the order they start.

**Unchanged contents are not a modification.** A build step that rewrites a source file unchanged would otherwise rebuild forever.

- Writing and republishing compares against the known text. A comparison canceled by a write waiting for the lock tells nothing either way and is made again (see `waitPendingWrites`). A file nothing has read is not changed: FSEvents reports writes from just before the stream started, which would cancel requests in flight. A notified file still being read is compared once the read is done, since what the read gets is not known yet; its rebuild does not wait.
- Rebuilding compares against a hash of the disk contents at the last rebuild, because builds read the disk while the known text may come from elsewhere. The first unchanged rewrite therefore still rebuilds once.
- A change notified while the project is building is compared when the build completes. The build may be writing the file itself, and contents read in the middle of that write are no basis: the write's own notification would then rebuild once more.
- Root build files without a record compare with their contents just before the newest maker started, so such a late notification does not restart the project.

**Watching**: native notifications (inotify, FSEvents, Windows directory changes), batched by 50 ms of quiet, at most 500 ms. An FSEvents stream reports the changes after the event it starts at, also those made before the system service registers it: the first starts at the latest event when watching starts, and one that replaces it when the watched directories change starts where the old one stopped reporting, since a stopped stream does not report the changes not handed to it yet. FSEvents may report the changes before a stream started (its history) again after them, with the same event IDs; an event ID names one change, so the repeated reports are dropped instead of scheduling a second walk for a root created just before. Missing directories are watched through their nearest ancestor. A reported name with files of interest under it is a directory, since Windows notifications do not distinguish them. Polling is the last resort, only for directories that cannot be watched natively, at intervals of at least 1 second and at least 20 times one check's duration. A batch that may change the user source files under the root directories (a source file created or deleted, a directory the walk of the roots enters created or removed, lost notifications) schedules a new walk; directories the walk skips, such as build output in `.zig-cache` and `zig-out`, do not (see `features/references-rename.md`).

**New source files in the workspace folders**: when the server watches the folders, a source file created wherever the workspace scan walks must be noticed, also in a directory without files of interest. FSEvents and Windows watch each folder with its subdirectories; on Windows an open directory keeps its ancestors from being renamed or deleted, so watching the directories inside a folder one by one would lock them. inotify watches directories one by one, so every directory the last scan entered is watched too. A directory created or moved in makes the server scan again; on Windows, whose notifications do not tell directories apart, a created name the scan would enter is checked on disk. A scan that started walking before a directory was watched is followed by another, and the server is not idle before that has run. Shutdown does not wait for it: the watch task hands it over only once it gets the main loop's lock, which shutdown holds while it waits. A scan directory that cannot be watched (the inotify watch limit) has its modification time polled.

**Known limitation**: on network file systems, `/mnt/c` in WSL2, and directories shared with containers or VMs, native watches succeed but miss remote changes, so there is no fallback to polling and these go unnoticed (as in rust-analyzer).

### Client capabilities

Results follow the capabilities: `rename.prepareSupport`, `codeActionLiteralSupport`, `hierarchicalDocumentSymbolSupport` (otherwise flat with `containerName`), `valueSet` (otherwise the closest initial kind), markdown support, `labelOffsetSupport`, and `fileOperations.willRename`.

### Observability

Slow requests are logged (`log.slow_request_ms`), and `-Dtracy=<dir>` enables tracy. Custom requests are prefixed with `zig-analyzer/`, with result fields in `server/handlers/inspection.zig`: `status` (query execution counts, hit rates, time, and memory; InternPool and heap usage), `fileStatus`, `packages` (the `build.zig.zon` of each workspace root and the directories its dependencies resolve to), `syntaxTree`, `moduleGraph`, `reloadWorkspace`, and `waitIdle` (returns once background tasks have finished; used by tests and benchmarks). `zig-analyzer/health` (result fields in `handlers/health.zig`) answers without waiting for projects to load or holding a read transaction: it reports the zig in use, each project's state and last build, the problems that currently hold, the recent warning history, and a plain-text report for issue reports; clients that opt in through `capabilities.experimental` receive `zig-analyzer/healthChanged` notifications without a payload. `workspace/executeCommand` runs `zig-analyzer/fetchDependencyHash` (a code action's command that runs `zig fetch` and applies the hash with `workspace/applyEdit`, advertised only when the client supports `workspace.applyEdit`) and `zig-analyzer/fetchDependencies` (a code action's command that runs `zig build --fetch` (`--fetch=all` for lazy dependencies) in a project and restarts it).

### Crashes

Zig has no unwinding, so a panic ends the process, after logging the message, thread context (the request, file, or build being handled, and the query stack), and call stack. Assumptions about input data use soft assertions (`util/assert.zig`) where degrading is possible: they panic in Debug and tests, and elsewhere log once and take the degraded path.

---

## Automated tests (CI, Linux / macOS / Windows)

| Command | What it covers |
|---|---|
| `zig build test-all` (Debug and ReleaseSafe) | All tests: engine (incrementality, cutoff, cycles, cancellation, eviction), syntax, names, sema, and IDE features, plus the build system protocol, single-file compilation, diagnostic consistency, and end-to-end tests, which run the zig in PATH. `-Dtest-shards=<n>` runs the analyzer tests in `n` processes in parallel |
| `zig build test --fuzz=<count>` | Coverage-guided fuzzing: URI ↔ path, parser losslessness, agreement between incremental and full parses, position conversion |
| `zig build corpus -- <dir or file>...` | Parser corpus cross-check (`.zig` and `.zon` files; `.zon` files are compared with the ZON mode of `std.zig.Ast`): lossless, no false errors, same structure as `std.zig.Ast`, no crash on truncation; HIR references correspond one to one to source positions and decoded names, including asm output targets, with nested containers checked by their own owners |
| `zig build check -Dtarget=x86_64-windows` (a Windows target whose minimum is Windows 10 1507, Zig's default) | Besides compiling everything, fails when the executable imports a function of ntdll, kernel32, or advapi32 that Windows 10 1507 lacks, per the version groups of the mingw-w64 `.def` files bundled with Zig; the loader would refuse to start it on earlier Windows 10 releases |
| `zig fmt --check`, no diff after `zig build gen` | Formatting and generated code |

- `zig build test`: runs only the tests that need no external tools, for quick checks during development. Under this step, zig is not found (`ZigEnv.query` returns `ZigNotFound` in this case), so the tests that depend on it (example projects, the real standard library) are skipped, and the server starts no projects or compiles.
- `zig build test-all -Dtest-shards=<n>`: splits the analyzer tests round-robin over `n` processes of the same test binary; the build runner runs the processes in parallel. A test joins a shard by its position, so a new test needs no shard list, and each test runs in exactly one shard. The CI test jobs use this to make a job as long as its longest shard.
- `zig build test-stress -Dstress-filter=<part of the full test name> [-Dstress-runs=<count>]`: runs the selected tests repeatedly, one after another, in server mode (50 times by default, each one actually run), to verify concurrency-related changes. A filter that matches no test fails.
- `zig build sema-corpus`: runs full type inference over the standard library, checking that nothing crashes and reporting the share of known types.
- The servers of the tests do not build the auto-import index ahead of the first completion (`Server.TestHooks.eager_imports`): indexing the standard library would take most of the time of each end-to-end test that waits for the server to be idle. A completion still builds the index when it needs it; the tests of `src/server/auto_import_test.zig` turn the eager index on, as outside tests.
- The fixtures of the tests run zig without the cache directory overrides of the environment, so their builds use zig's default global cache directory; the CI test jobs keep that directory in the Actions cache, keyed by system, Zig version, and optimize mode only.
- When tests write logs to stderr, `zig build test` and `test-all` also print `failed command: ...`; exit code 0 means they passed. Real failures come with "N pass, M fail" and the test names.
- The tests use the test runner bundled with Zig, patched by `tools/patch_test_runner.zig`: the testing allocator records 12 frames per allocation in every mode, so that leak reports have stack traces in ReleaseSafe too; tests that take 10 s or more are reported on stderr with their duration; `--test-shard=<index>/<count>` serves only every `<count>`-th test to the build runner, so that the test binary can run in several processes; and on aarch64 Darwin stack traces are unwound with frame pointers, because unwinding with the unwind info made stack capture most of the run time there (see `docs/zig-macos-stack-unwinding.md`).
- CI runs the fast matrix on pull requests: the whole suite in Debug on Linux for both supported Zig versions and on Windows, and `zig build test` (the tests that need no external tools) in Debug on macOS, where most of the duration is in the end-to-end tests. The build job builds every system on a pull request, and compiles the tools on Linux only. Main and releases run every combination, including ReleaseSafe; a release whose tagged commit changes only `CHANGELOG.md` and the version in `build.zig.zon` on a commit whose push to main passed CI uses that run instead (the `check` job of `.github/workflows/release.yml`). Each test job runs the suite in four parallel shards (`-Dtest-shards=4`); the `changes` job of `.github/workflows/ci.yml` decides which jobs and matrix entries a change runs.

Benchmark commands and current acceptance results: see `docs/perf.md`. The definition of diagnostic consistency and the diagnostic pipelines: see `docs/diagnostics.md`.
