# Plan: structured handling of diagnostics

Make compiler and AstGen diagnostics easier to act on (clearer reference traces, quick fixes for
common errors) without depending on the wording of messages.

## Principles

- **Message text is never an interface.** `ErrorBundle` carries no error codes: a message is
  free-form text that may change between Zig versions. No diagnostic is classified, parsed,
  rewritten, or matched by its message text.
- **Structure comes from two sources only**: the fields of `ErrorBundle` (source locations, notes,
  reference trace entries and their `src_loc`), and zig-analyzer's own layers (CST, HIR, inference,
  file origin).
- **Fixes are derived, not recognized.** A quick fix is offered when the semantic layer proves the
  problem at the code under the cursor, by the same rules the compiler applies. A compiler
  diagnostic is never required as a trigger, so fixes also work inside functions the compiler did
  not analyze (lazy analysis). When a type or value is unknown, no fix is offered.
- **The compiler's errors stay as they are.** Message, severity, range, and notes are published
  verbatim (see `diagnostics.md`); only reference trace entries that carry no information for an
  editor change, decided by structure.

## Steps

### 1. Reference trace markers

The trailing reference trace entry without a source location is a command-line hint
(`N reference(s) hidden; use '-freference-trace=M' ...`, or `remaining reference traces
hidden ...`): the editor user cannot pass flags to the build, and the entry has no location. It is
recognized by `src_loc == .none` in `ErrorBundle.ReferenceTrace` and not published.

- `src/diagnostics/compiler.zig` (`referenceTrace`), tests in `src/diagnostics/compiler_test.zig`.
- `diagnostics.md`: notes and reference trace entries with a location correspond one to one.

Status: done.

### 2. Reference trace entries in dependency libraries (needs a decision)

Entries whose location is in a dependency library (`std/start.zig`: `callMain [inlined]`,
`callMainWithArgs [inlined]`, `main`) are classified by file origin, not by name. Options: publish
all (current), or drop library entries after the last entry in user code. The chain from the
error to user code stays complete either way.

Status: open.

### 3. Const receiver quick fix (issue #577)

A method call `x.m(...)` whose first parameter is `*T` (not const) on a place that cannot be
modified. Detection reuses the completion rule (`receives` in `ide/completion.zig`) and
`infer.placeIsConst`, which needs to report *where* constness comes from instead of a bool:

| Origin | Fix |
|---|---|
| a local `const` binding holding the value | `const` -> `var` |
| a parameter of type `*const T` that the place goes through | `*const T` -> `*T` in the annotation |
| other origins (by-value parameter, global `const`, a `*const` from a field or a call) | none |

The fix is offered as a code action at the call (like `missingProngs` / `missingFields`), not
attached to the compiler diagnostic: attaching would need a way to tell that error from another one
at the same range without reading its message.

- `src/sema/infer.zig` (`constOrigin`), `src/ide/code_actions.zig` (`modifiableReceiver`), tests
  in `src/ide/code_actions_test.zig`; `features/code-actions.md`.

Status: done.

### 4. Existing AstGen quick fixes match message text

`code_actions.zig` selects the fixes for AstGen diagnostics by message (`local variable is never
mutated`, `unused ...`, `pointless discard of ...`, `unused capture`). AstGen runs in process on
the built-in standard library, but falls back to `zig ast-check` for another zig version, whose
wording may differ. Each check moves to structural detection on HIR (an unused binding, a `var`
never mutated, a discard of a used binding), with the diagnostic range kept only to attach the fix.
`unused_capture.zig` already works on HIR and serves as the model.

Done differently: instead of reimplementing AstGen's rules on HIR, the fix is proposed from the code
at the diagnostic's position and kept when AstGen, run on the edited text, no longer reports that
diagnostic and reports no new error (`code_actions.removes`). That matches AstGen exactly by
construction, and tells apart several diagnostics at one position. `remove_param` finds its
targets the same way.

Status: done.

### 5. Further error classes

Each new class follows step 3: a semantic rule matching the compiler, a fix from the CST, tests
for the cases where no fix is offered. Candidates: `try` in a function whose return type cannot
hold an error (add `!` to the return type), missing call arguments (insert placeholders).

Status: open.
