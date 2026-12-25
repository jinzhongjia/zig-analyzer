# References, rename, document highlight, and workspace symbol

## How references are found

`FileIndex` filters files by the hashes of the names they contain → the Bloom filter of `ItemNames` filters members → each occurrence is confirmed by precise resolution.

The candidate files are those reaching the definition through an `@import` chain, plus the files those reach: generic code can access a definition's members through an `anytype` value or comptime type parameter without importing its file, while a file none of them reaches is never compiled with the definition. In files not importing the definition, only generic code and typed `.zon` roots are checked. A declaration that is neither `pub` nor a field is visible only in its own file, so only that file is searched: another file cannot refer to it, so a syntax error there, or a member access there that cannot be confirmed, does not make rename refuse.

Document highlight checks only its own file and reports declarations and assignment targets as writes.

A member access through a namespace chosen by build configuration, or in a region inferred per iteration or per exit of a `defer` body, refers to the member of every choice; rename and fixes are refused when the choices have different members.

On a member name in a generic function that refers to a different declaration under each instance (a member of a comptime type parameter or of an `anytype` value), references and document highlight cover the references of each declaration it refers to under the instances whose code at the cursor compiles: the declarations goto lists. Code after a guard such as `if (!@hasDecl(T, "x")) @compileError(...)` does not compile under the instances the guard rejects, so their declarations are not included there. Rename works on one declaration and is refused when its uses also refer to others.

## Search scope

The scope of references, rename, reference-editing fixes, and workspace symbol: project files in the module graph (excluding std), user source files under the root directories, and open documents. Root directories are walked in the background, skipping hidden directories, `zig-pkg`, `zig-out`, and project caches, so files in no build graph are searched too. They are walked again when a source file under them is created or deleted, when a directory the walk enters (or a root) is created or removed, and when notifications are lost; directories the walk skips, such as those every build creates in `.zig-cache` and `zig-out`, do not start a walk. When the server watches the root directories itself, it watches every directory a walk enters, so a source file created later in a new or empty directory is found too (see "New source files in the workspace folders" in `design.md`).

References, rename, and those fixes that meet a walk scheduled or in progress wait until the walks scheduled up to then have finished and then answer, so a change on disk just before the request does not make them fail. Walks scheduled during the wait are for changes noticed after the request and are not waited for, so the wait ends even while source files keep being created. Before the first walk is scheduled and during a project's first load, they fail with that reason rather than returning partial results. Local names and non-`pub` declarations other than fields are exempt, since only their file can refer to them.

Files of a sub-project (an example or benchmark under the root whose `build.zig.zon` depends on the root by `.path`, see "Sub-projects" in `design.md`) refer to the root's declarations only through their own build. When a sub-project whose project is not loaded has a file with the name being searched for in its `FileIndex`, the request starts that project, waits for its first load, and runs again, so renaming a library function also renames its calls in the examples. A sub-project still not loaded then (its project failed to load or cannot be started, or `build.sub_projects` is off) makes rename and those fixes fail with its directory and the reason; find references lists the references it found.

## Rename

Only user code is modified. A rename whose references reach a dependency library or a stale copy in `.zig-cache` / `zig-pkg` is refused: a fetched package is restored from its hash, and the Zig installation is shared.

- Outside the workspace folders, only local names and non-`pub` declarations other than fields can be renamed or lose a parameter, since other users are unknown. This holds for files a project's module graph includes too (modules added by path, such as a library that a workspace folder depends on by `.path`): the library's own tests and other dependents are not in the workspace. Opening the library's directory as a workspace folder makes its declarations renamable.
- Declarations std looks up through `@import("root")` (`main`, `panic`, `std_options`, and so on) cannot be renamed in a compilation's root file: std would silently fall back to its defaults.
- Tags of an enum built from a container's members (`std.meta.FieldEnum(T)`) refer to the member they are named after.

Rename and naming fixes return only a reason and location, with no edit, when:

- a reference cannot be confirmed (ambiguous in a generic function, a member access of unknown type, incomplete instances, a file with syntax errors that mentions the name) in a file that can refer to the declaration;
- the new name conflicts (a member of the same container, shadowing, a newly ambiguous reference, or any new AstGen error in the declaration's file);
- a container member's name appears as a string literal in a file that can access it (`@field`, `@hasDecl`, serialization keys). Test names (`test "name" {}`) do not count: they only describe the test.

## Renaming and moving files

When the client sends `workspace/willRenameFiles` (`workspace.fileOperations.willRename`), renaming or moving `.zig` and `.zon` files returns the edits that keep the paths to and in them valid. The client applies them before it moves the files; it may leave the edited files unsaved, as VS Code does, and a build sees the new paths only once they are saved. Only clients with the capability are told about it (`**/*.{zig,zon}`, files only); a renamed directory is not handled.

- **`@import` and `@embedFile`**: a string is compared by the file it resolves to, in every file of the search scope that a rename may edit. In a file that moves to another directory, its own relative paths are rewritten too. Files renamed together are resolved together, so paths between them change only when needed. A new path that is also the name of a module the file can import is prefixed with `./` (repeated if the prefixed spelling is itself a module name), since the compiler looks up module names by exact string before relative paths.
- **Build scripts**: in a `build.zig` and the files it imports by relative path, the path arguments of the `std.Build` functions `path`, `pathList`, `installFile`, `installBinFile`, and `installLibFile` are relative to the build root. The called function is confirmed by inference, so `path` of a dependency or a `LazyPath` is left alone. The build root moves with `build.zig`: when it moves to another directory, the paths to existing files and directories in it and in the scripts it imports are rewritten. A script shared by several `build.zig` files is edited only when the same text is right for each build root under which the path names something before or after the move.
- **`.paths` of `build.zig.zon`**: an element that names a moved file is rewritten relative to the build root, also when an import site gives the manifest a result type. Elements that name a directory, and all other strings of the manifest, stay. An element whose file leaves the build root stays too, since a package cannot include it. A manifest that is moved itself is not changed: its paths cannot leave the directory it moves to.
- **Left alone**: names of modules in `@import` and `@embedFile` (`std`, `root`, `builtin`, and imports by name, including names ending in `.zig` or `.zon` and modules whose root file is not known), paths that are not a single string literal, absolute paths, and paths in a moved file that name no existing file (such a string may name a module of a project that is not loaded).

Limits:

- Renaming a symbolic link to a file does not update the paths that name the link. The file it points to stays in place, and so do the paths to it.
- A file moved out of a directory listed in `.paths` to one that is not listed is no longer in the package: no element is added for it.
- A file moved outside the root directory of its module gets correct paths, but the compiler still rejects an `@import` or `@embedFile` that leaves that directory.
- Renaming files other than `.zig` and `.zon` does not update the `@embedFile` strings that name them.

A request with nothing to edit is answered with null. While the search scope is incomplete (see "Search scope"), the request fails with the reason instead of returning partial edits; whether the rename then goes on is up to the client. It also fails when an edited `@import` or `@embedFile` is in a sub-project whose project is not loaded and cannot be loaded, as the string may name a module there, or when a move would require rewriting an `@import` or `@embedFile` literal that names a module in one of the file's modules and a relative file in another (reporting the conflict location), since no single path preserves both.

## Labels and error names

- A label is visible only inside the expression it labels; AstGen confirms the renamed file.
- Error names are global within a compilation, whichever set they are written in, so references are searched across files compiled together. Renaming is refused when a file not being renamed uses the name, when the new name is already an error, or when a string literal equals the name (`@errorName` comparisons).

## Workspace symbol

Files in the search scope are indexed in the background (ItemTree and `ItemSummaries`), so queries need no parse results. While indexing runs, a request waits for the index of the module graph it started with, then searches every file of the scope.

Dependency libraries are listed only with `workspace_symbol.dependencies`. At most `workspace_symbol.limit` best matches are returned (default 256, 0 for no limit), plus every exact name match. LSP results have no "incomplete" flag, so clients that query once and filter themselves (Neovim's `vim.lsp.buf.workspace_symbol`) need a higher limit or 0.

## Fields of `.zon` files

- A field of a literal in a file without a result type is a symbol of its own (`search.ZonField`), identified by the type of the literal. References and rename find field accesses on values of that type and the field names of initializers of it, in the files that can reach the `.zon` file and the files those reach, under each instance and iteration where the abstract inference does not determine the type. Rename is refused when a use also refers to another literal, a string may name the field, the new name is taken in the literal, or the file is a `build.zig.zon` handled by the schema, whose names are fixed.
- An import site without a result type uses the value through the anonymous type of its literal; when the file has a result type, a field access on that type refers to the declaration the field in the file refers to, so references and rename follow it.
- When the sites give several result types, or a generic one, references find the names that refer to the declaration under any of them, including each instance of a generic function: the root expression is inferred again with that type (`InferKey.zon_type`). Rename is refused when it would change such a name, since the sites of the other types would break, or when a site's type cannot be determined and the file mentions the name.
