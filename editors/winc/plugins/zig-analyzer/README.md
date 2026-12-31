# zig-analyzer

English · [简体中文](README.zh-CN.md)

Starts the [zig-analyzer](https://github.com/jinzhongjia/zig-analyzer) language server for Zig and
ZON files: completion, diagnostics from the compiler, go to definition, find references, rename,
hover, signature help, inlay hints, code actions, semantic highlighting, and formatting. The
official Zig plugin (`winc.zig`) adds build, run, and test commands and works alongside this one.

## Requirements

- Winc 0.4.0 or later, with the Language Servers module turned on.
- The `zig-analyzer` server in `PATH`. The plugin starts only this program.
  - macOS and Linux: `brew install jinzhongjia/tap/zig-analyzer`
  - Windows: `scoop bucket add jin https://github.com/jinzhongjia/scoop-bucket`, then
    `scoop install jin/zig-analyzer`
  - Arch Linux: `zig-analyzer-bin` from the AUR
  - Or a release archive from [GitHub](https://github.com/jinzhongjia/zig-analyzer/releases)
- Zig 0.17.0 or 0.17.1 in `PATH`. A project with `build.zig` is not loaded with another version;
  files outside a project still get single-file analysis.

When the server is missing, the status bar says it was not found, and the plugin page lists it with
a link to the installation guide. On macOS and Linux the plugin page also offers **Install**, which
runs `brew install jinzhongjia/tap/zig-analyzer` in the terminal after you agree; Winc looks for
the server again when it finishes. Without Homebrew, install the server another way.

## Usage

Open the folder that contains `build.zig` and then a Zig file. Winc gives the server
the nearest folder above the file that contains a `build.zig` as its project root, so a project in a
subfolder (for example `app/build.zig` in a repository) is found without opening that subfolder on
its own. Without a `build.zig`, the opened folder is the root.

On an `@import` in `build.zig` of a dependency that is not fetched yet, the server offers a quick fix
(the code action menu) that runs `zig build --fetch` and restarts the project. On a dependency entry
in `build.zig.zon` that has a URL but no hash, it offers a quick fix that runs `zig fetch` and writes
the hash into the manifest; a dependency with only a `path` has no hash fix. Winc runs these server
commands itself, so they need no plugin code.

## Settings

Settings go in Winc's `config.json` under `lsp.servers`, keyed `zig-analyzer`. They have the
structure of [`zig-analyzer.default.zon`](https://github.com/jinzhongjia/zig-analyzer/blob/main/zig-analyzer.default.zon),
written as JSON: `.build = .{ .args = .{"-Dfoo"} }` becomes `{ "build": { "args": ["-Dfoo"] } }`.

```json
{
  "lsp": {
    "servers": {
      "zig-analyzer": {
        "settings": {
          "zig-analyzer": {
            "build": { "args": ["-Dtarget=aarch64-linux"] }
          }
        }
      }
    }
  }
}
```

`settings` is sent to the running server when it changes. `zig.path` takes effect only when the
server starts, so it can go in `initializationOptions` instead (without the `zig-analyzer`
wrapper), which restarts the server. A project's `.winc/config.json` accepts the same
`settings` and `initializationOptions`, and Winc asks before starting the server with them. For
settings shared through the repository, a `zig-analyzer.zon` in the project root takes precedence
over the editor's.

## Known limits

- The server's own views (status, file status, syntax tree, module graph) are not available:
  plugins cannot send custom requests.
- The plugin installs the server only with Homebrew. On Windows, and without Homebrew, use one of
  the other ways above.

## Source

This plugin is developed in
[`editors/winc`](https://github.com/jinzhongjia/zig-analyzer/tree/main/editors/winc) of the
zig-analyzer repository. Report issues there.
