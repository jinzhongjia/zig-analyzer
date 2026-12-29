# Plan: run, debug, and test lenses from the server

Goal: every client offers the same run, debug, and test entries, computed by the server (see
`features/runnables.md`) and executed by the client.

1. Server: `zig-analyzer/runnables` and `textDocument/codeLens` for clients that declare
   `zig-analyzer.run` / `zig-analyzer.debug`. Done.
2. VS Code: declare both commands, run `command` in a terminal and `debug` through the debugger
   extensions it already supports, and drop its own entry finder (`entries.ts`) and command
   construction (`run.ts`).
3. Neovim: run `command` in a terminal buffer, `debug` through nvim-dap when it is installed. Done.
4. Vim: run `command` with `:terminal`; `debug` through Termdebug.
5. Emacs: run `command` with `compile`; `debug` through `gud` / dape when available.
6. `docs/editors.md`: the run and debug commands of each client.
