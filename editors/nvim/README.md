# zig-analyzer.nvim

Neovim plugin for the [zig-analyzer](https://github.com/jinzhongjia/zig-analyzer) Zig language
server: configures it with `vim.lsp.config` and adds `:ZigAnalyzer` for the server's own requests.
Requires Neovim 0.12+, the server (see below), and Zig 0.17.0 or 0.17.1.

This repository is a read-only mirror of
[`editors/nvim`](https://github.com/jinzhongjia/zig-analyzer/tree/main/editors/nvim) in the
zig-analyzer repository, where the plugin is developed and tested: report issues and send pull
requests there.

## Installation

### vim.pack (built in)

```lua
vim.pack.add({ 'https://github.com/jinzhongjia/zig-analyzer.nvim' })
require('zig-analyzer').setup()
```

### lazy.nvim

```lua
{
  'jinzhongjia/zig-analyzer.nvim',
  ft = 'zig',
  opts = {
    -- settings = { build = { args = { '-Dtarget=aarch64-linux' } } },
  },
}
```

`ft = 'zig'` loads it when the first Zig or ZON file opens; `opts` is passed to `setup()`.

## Server

`:ZigAnalyzer install` downloads the latest release for the system from
`https://releases.zig-analyzer.dev` into `stdpath('data')/zig-analyzer` and restarts the running
servers with it (`:ZigAnalyzer install v0.1.1 ReleaseFast` picks a release and build mode). It
verifies the release's minisign signature and the archive's SHA-256 first, and needs `curl` and
`tar`. The plugin installs nothing on its own.

The server is `cmd` from `setup()` if set, else the installed release, else `zig-analyzer` in
`PATH`.

## Updates

A few seconds after a server starts, the plugin reads the release metadata
(`https://releases.zig-analyzer.dev/metadata.json`) once per session and reports a newer release
with `:ZigAnalyzer install` as the way to get it. It never installs anything by itself. A failed
check is silent; `:ZigAnalyzer checkUpdates` checks at any time. `setup({ check_updates = false })`
turns the automatic check off.

## Setup

```lua
require('zig-analyzer').setup({
  -- Any field of vim.lsp.Config, such as cmd = { '/path/to/zig-analyzer' }
  settings = {
    build = { args = { '-Dtarget=aarch64-linux' } },
  },
})
```

`settings` holds the options of
[`zig-analyzer.default.zon`](https://github.com/jinzhongjia/zig-analyzer/blob/main/zig-analyzer.default.zon)
as a Lua table. Without `setup()`, `vim.lsp.enable('zig_analyzer')` uses the configuration in
`lsp/zig_analyzer.lua`.

See `:help zig-analyzer` for the settings and commands, and `:checkhealth zig-analyzer`.

## Health

`:ZigAnalyzer health` shows the zig in use, the state of each project (and why one failed), the
problems that hold now, and the recent warnings. `:ZigAnalyzer status` starts with the same summary
and continues with the query and memory statistics. `:checkhealth zig-analyzer` includes it for each
running server. `:ZigAnalyzer report` copies a report for an issue to the clipboard (`+`, or the
unnamed register without a clipboard); nothing is copied unless you run it. A shown health or status
view updates itself when the server reports a change. These need a server that implements
`zig-analyzer/health`.

## Runnables

The plugin enables the server's run, debug, and test code lenses. The lenses appear above their
declarations; put the cursor on the declaration line and run `:lua vim.lsp.codelens.run()`; map it
if you like:

```lua
vim.keymap.set('n', '<leader>cl', vim.lsp.codelens.run)
```

**Run** and **Run test** start the command in a terminal buffer. **Debug** builds the runnable and
starts nvim-dap; it needs nvim-dap and an adapter configured for `debug_adapter` (default `lldb`).
Set it in `setup()`:

```lua
require('zig-analyzer').setup({ debug_adapter = 'codelldb' })
```

## Test

From the zig-analyzer repository: the smoke test opens a copy of `editors/test-project` and needs
Zig 0.17 in `PATH`; the install test installs fake releases signed with a temporary key and also
needs Node, `curl`, and `tar`.

```sh
cd editors/nvim
XDG_STATE_HOME=$(mktemp -d) ZIG_ANALYZER=/path/to/zig-analyzer nvim --headless --clean -u NONE -l test/smoke.lua
XDG_DATA_HOME=$(mktemp -d) XDG_STATE_HOME=$(mktemp -d) ZIG_ANALYZER=/path/to/zig-analyzer nvim --headless --clean -u NONE -l test/install.lua
XDG_STATE_HOME=$(mktemp -d) nvim --headless --clean -u NONE -l test/update.lua
```
