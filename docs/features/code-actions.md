# Code actions

## Quick fixes

Edits are built from the CST, anchored at the spans of compiler diagnostics.

Diagnostics carry no codes, and their message text is not an interface: it can change between Zig versions, and `zig ast-check` replaces in-process AstGen when the zig in use differs from the built-in standard library. A fix is therefore never chosen by reading a message. It is proposed from the code at the diagnostic's position (the name of a local binding, the operand of `_ = x;`), and kept only when AstGen, run on the edited text, no longer reports that diagnostic and reports no new error. A check that cannot run confirms nothing. Several diagnostics at one position (an unused name that also shadows another) each get only the fixes that remove them.

The live diagnostics are read through the resolver. When the result for the current text is not prepared, the request ends its read transaction, prepares it outside (see `publishing.prepareLive`), and runs again, so AstGen or `zig ast-check` does not run in the transaction while typing.

- **Discards**: a `var`, an error set, or an error union is discarded by address (`_ = &x;`), since Sema rejects discarding errors and a discard does not count as mutating a `var`.
- **`const`**: a never-mutated local `var` becomes `const` by replacing only the keyword; `comptime var` also wraps the initializer in `comptime`.
- **Receivers that cannot be modified**: on a method call `x.m()` whose receiver parameter is `*T` while `x` cannot be modified (the rule completion uses to leave such methods out, see [`completion.md`](completion.md)), the value is made modifiable where its constness is written. A local constant becomes a `var`; a parameter or local annotated with a pointer or slice to const (`o: *const T`, also when `x` is a field or element reached through it) loses the `const`. Constness from anything else (a by-value parameter, a capture, a declaration, a temporary, a pointer without such an annotation) gets no fix. Removing `const` from a parameter changes the signature, so callers passing a const pointer need changing too. Offered at the call without a diagnostic: the compiler reports the error only in functions it analyzes. AstGen must report no new error after the edit.

## String literal conversion

String conversion (`refactor.rewrite`) looks only at the syntax tree and source text, and preserves the actual bytes. Converting to a multiline string is not offered when a string has bytes the form cannot hold, nor where Zig requires a regular literal (`@import`, `build.zig.zon` manifests).

In a file already formatted with `zig fmt`, the edit is laid out by `zig fmt`, so the file stays formatted; otherwise only the literal is replaced.

## Dependency hashes in `build.zig.zon`

On a dependency with a `.url`, the server offers **fetch hash for `name`**, or **update hash for `name`** when it already has one (`quickfix`). The action carries the `zig-analyzer/fetchDependencyHash` command, so the network request starts only when the user selects it: the server runs `zig fetch <url>` with the configured `zig.path` (or `zig` in `PATH`), in the manifest's directory, with work-done progress. It then reads the manifest again (the dependency and its URL must be unchanged), replaces the `.hash` string or inserts `.hash = "..."` after `.url`, and applies the edit with `workspace/applyEdit`. The editor must declare `workspace.applyEdit` for the action to be offered; the result is still checked by the compiler.

## Unfetched dependencies in `build.zig`

On an `@import` of a dependency that is not fetched (the `build.unfetched_dependency` warning, see [`diagnostics.md`](../diagnostics.md#analyzer-owned-diagnostics)), the server offers **fetch the dependencies** (`quickfix`), or **fetch the dependencies, lazy ones included** for a lazy dependency. The action carries the `zig-analyzer/fetchDependencies` command, so the network request starts only when the user selects it: the server runs `zig build --fetch` (or `--fetch=all`) in the project with its `build.args` and work-done progress, then restarts the project, which configures with the fetched packages. A failure is shown with zig's first error. The server never fetches on its own beyond what `zig build` does when it configures.

## Organize imports (`source.organizeImports`, `ide_db/organize_imports.zig`)

- **Blocks**: consecutive top-level imports and declarations derived from them, with only blank lines between, are organized in place. Attached comments move with their declaration, and a file header stays first. Declarations are never moved between blocks or removed, and nothing is organized with syntax errors.
- **Order**: `std` / `builtin` / `root`, dependency modules, then files, with a blank line between groups. `imports.derived` and `imports.sort` set the style and can be shared through `zig-analyzer.zon`. Comparisons use rustfmt's version sort, as rust-analyzer does.
- **When offered**: always when requested through `context.only`, which keybindings and organize on save use; in menus, only when the range intersects a block. It is not offered when already organized, and applying it twice changes nothing.

## Fix all (`source.fixAll`)

Applies, across the whole file, the fixes that need no decision: `var` to `const` and deleting pointless discards. They are confirmed by AstGen together, as above; when that fails, each one alone. Returned only when requested through `context.only` (the range is ignored), which on-save actions and keybindings use, and not offered when there is nothing to fix.

LSP excludes fixes that suppress errors or are unsafe, so these remain individual quick fixes: fixes of unused names (discards, removing or renaming captures and parameters), and the `undefined` / `@panic("TODO")` placeholders for missing fields and prongs.

## Removing unused parameters (`ide/remove_param.zig`)

Offered on an AstGen diagnostic on a parameter name that discarding the parameter removes (`unused function parameter`), besides the preferred discard, for functions with a body in the user's code. Not offered for `export` / `extern` or variadic functions, or receivers of methods.

- **Call sites**: searched in the same scope as rename. Every reference must be the callee of a call with a matching argument count, and in a generic function all instances must agree on whether `x.f(...)` passes `x`.
- **Refusal**: no partial edits. A fix is refused with a reason when any place cannot be updated: the function is used other than in a call, a reference cannot be confirmed, its name appears as a string literal in a file that can access it, a method call passes the receiver as the removed parameter, or a removed argument may have side effects.
- **Validation**: AstGen errors before and after are compared per file, and new errors refuse the fix. The exception is another parameter of the same list that becomes unused (an error there with the same message as the one the fix was offered on), which can be removed next.
- **Limits**: only calls in the workspace are updated for `pub` functions, so with change annotation support the edit needs user confirmation.

## Unused captures (`ide/unused_capture.zig`)

Offered on AstGen's `unused capture` or `unused switch tag capture`, as "remove capture" or "rename to `_`". Only rewrites that keep the meaning are offered, following AstGen's rules. It is preferred only when no discard can be inserted.

- **Removing**: an optional `if` / `while` compares its condition with null (`if (x != null)`), and `catch |err|`, switch captures, and unbounded for counters drop the capture. AstGen checks a rewritten for input that contains a name.
- **Renaming**: used where removal would change the meaning, such as both captures of an error union `if`; a pointer capture loses its `*`.

## Naming checks

These follow the Names section of the Zig 0.17 style guide (the diagnostics link to the documentation of the user's version), are off by default, and are enabled by `naming.enable`.

- **Classification**: style follows what a declaration actually represents, not its keyword: types and functions returning `type` are TitleCase, other callables camelCase, and namespaces and other values snake_case. Only abstract-instance results are used, so one call site's instance is never generalized.
- **Skipped**: whatever is unknown or instance-dependent, or where a style is not decidable: extern and export declarations, `@compileError` stubs, root declarations std looks up by name, same-name re-exports, `@"..."` names, and names with an ambiguous word split. Dependency libraries, generated code, and `naming.exclude` are not checked.
- **Hints**: published for open files only, with code `naming.<rule>` and a link to the rule. `naming.ignore` and `naming.rules` set exceptions. Results are cached per member, so an edit recomputes only changed members, reads no other files, and starts no compiler.
- **Fixes**: refused in the same cases as rename (see `docs/features/references-rename.md`), with a final AstGen check of the renamed file. Only workspace references of public names are updated, so with change annotation support the edit needs confirmation.
- **Suppression**: a hint can be silenced for a line or a range with a comment (see "Suppression comments" in `docs/diagnostics.md`), without turning the rule off for the file.

## Lint fixes

A `lint.redundant_cast` hint (`ide/lint.zig`, see `docs/diagnostics.md`) has the preferred fix "remove `@as`" (or `@intCast`, `@truncate`, `@floatCast`), which replaces the cast with its operand. The operand is always a name or a field access, so the replacement needs no parentheses. Offered only while `lint.enable` and the rule are on.
