-- Smoke test against a real server, on a copy of editors/test-project:
--   ZIG_ANALYZER=/path/to/zig-analyzer nvim --headless --clean -u NONE -l test/smoke.lua
-- Run with a temporary XDG_STATE_HOME to keep the LSP log out of the user's state directory.
-- Needs Zig 0.17 in PATH (the project is loaded through `zig build`).
local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.runtimepath:prepend(root)
vim.cmd('runtime plugin/zig-analyzer.lua')
vim.cmd('filetype on')

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, 'p')
vim.system({ 'cp', '-R', root .. '/../test-project/.', dir }):wait()
dir = vim.uv.fs_realpath(dir)

local failures = 0
local function check(cond, what)
  print((cond and 'ok   ' or 'FAIL ') .. what)
  if not cond then failures = failures + 1 end
end

local function path(rel) return dir .. '/' .. rel end
local function uri(rel) return vim.uri_from_fname(path(rel)) end

--- The position of `needle` in a file of the project, `delta` characters after its start
local function pos(rel, needle, delta)
  for i, line in ipairs(vim.fn.readfile(path(rel))) do
    local col = line:find(needle, 1, true)
    if col then return { line = i - 1, character = col - 1 + (delta or 0) } end
  end
  error('not found: ' .. needle)
end

require('zig-analyzer').setup({
  cmd = { os.getenv('ZIG_ANALYZER') or 'zig-analyzer' },
  check_updates = false,
  settings = { inlay_hints = { exclude_single_argument = false } },
})

vim.cmd.edit(path('src/main.zig'))
local main_buf = vim.api.nvim_get_current_buf()
check(vim.bo.filetype == 'zig', 'filetype is zig')

local client
vim.wait(30000, function()
  client = vim.lsp.get_clients({ name = 'zig_analyzer', bufnr = 0 })[1]
  return client ~= nil and client.initialized
end, 50)
check(client ~= nil, 'client attached')
if not client then os.exit(1) end
check(client.root_dir == dir, 'root directory is the project')

local function request(method, params, bufnr)
  local r = client:request_sync(method, params, 60000, bufnr or main_buf)
  if r and r.err then print('     ' .. method .. ': ' .. r.err.message) end
  return r and r.result
end

-- Waits for the project to load (`zig build`) and for the analysis
request('zig-analyzer/waitIdle', nil)

local status = request('zig-analyzer/fileStatus', { textDocument = { uri = uri('src/main.zig') } })
check(status and #status.projects == 1 and status.projects[1].root == dir and #status.modules > 0,
  'the file belongs to the build.zig project')

local call = pos('src/main.zig', 'shapes.area(square)', 7)
local doc = { uri = uri('src/main.zig') }

local hover = request('textDocument/hover', { textDocument = doc, position = call })
local hover_text = hover and hover.contents.value or ''
check(hover_text:find('fn area(s: Square) u32', 1, true) and hover_text:find('The area of a square.', 1, true),
  'hover shows the signature and the doc comment')

local defs = request('textDocument/definition', { textDocument = doc, position = call }) or {}
local def = defs[1] or defs
check(def and (def.uri or def.targetUri) == uri('src/shapes.zig')
  and (def.range or def.targetSelectionRange).start.line == pos('src/shapes.zig', 'pub fn area').line,
  'definition in the other file')

local refs = request('textDocument/references',
  { textDocument = doc, position = call, context = { includeDeclaration = true } }) or {}
check(#refs == 3, 'references: declaration and two calls (' .. #refs .. ')')

local prepared = request('textDocument/prepareRename', { textDocument = doc, position = call })
check(prepared ~= nil, 'prepareRename')
local edit = request('textDocument/rename', { textDocument = doc, position = call, newName = 'surface' }) or {}
local edits, files = 0, 0
for _, e in pairs(edit.changes or {}) do
  files = files + 1
  edits = edits + #e
end
for _, c in ipairs(edit.documentChanges or {}) do
  files = files + 1
  edits = edits + #c.edits
end
check(files == 2 and edits == 3, ('rename: 3 edits in 2 files (%d in %d)'):format(edits, files))

local completion = request('textDocument/completion', { textDocument = doc, position = pos('src/main.zig', 'shapes.area(square)', 7) })
local labels = {}
for _, item in ipairs(completion and (completion.items or completion) or {}) do labels[item.label] = true end
check(labels.area and labels.Square, 'completion of the members of shapes')

local sig = request('textDocument/signatureHelp', { textDocument = doc, position = pos('src/main.zig', 'shapes.area(square)', 12) })
check(sig and sig.signatures[1] and sig.signatures[1].label:find('area(s: Square)', 1, true), 'signature help')

local hints = request('textDocument/inlayHint',
  { textDocument = doc, range = { start = { line = 0, character = 0 }, ['end'] = { line = 20, character = 0 } } }) or {}
local hint_labels = {}
for _, h in ipairs(hints) do
  table.insert(hint_labels, type(h.label) == 'string' and h.label or table.concat(vim.tbl_map(function(p) return p.value end, h.label)))
end
local joined = table.concat(hint_labels, ' ')
check(joined:find(': u32', 1, true), 'type hint (' .. joined .. ')')
-- Single-argument calls show no parameter names by default: this one comes from the settings
check(joined:find('s:', 1, true), 'parameter hint enabled by the settings')

local tokens = request('textDocument/semanticTokens/full', { textDocument = doc })
check(tokens and #tokens.data > 0 and #tokens.data % 5 == 0, 'semantic tokens')

-- The escape sequence and the placeholder of the format string get the groups of their modifiers
-- (with the filetype appended, falling back to the group without it), linked by the plugin, also
-- after a colorscheme
local function has_group(needle, delta, group)
  local p = pos('src/main.zig', needle, delta)
  local found = vim.inspect_pos(main_buf, p.line, p.character, { semantic_tokens = true }).semantic_tokens
  return vim.iter(found):any(function(t) return t.opts.hl_group == group .. '.zig' end)
end
check(vim.wait(10000, function() return has_group('{}\\n"', 2, '@lsp.mod.escape') end, 50), 'escape sequence highlighted as @lsp.mod.escape')
check(has_group('{}\\n"', 0, '@lsp.mod.placeholder'), 'placeholder highlighted as @lsp.mod.placeholder')
vim.cmd.colorscheme('default')
check(vim.api.nvim_get_hl(0, { name = '@lsp.mod.escape' }).link == '@string.escape'
  and vim.api.nvim_get_hl(0, { name = '@lsp.mod.placeholder' }).link == '@string.special',
  'modifier highlight links after a colorscheme')

-- A standard library file reached by going to a definition is attached to the running server: with
-- a root of its own (the git repository of Homebrew, or none for an official archive), it started
-- another server
local std_defs = request('textDocument/definition', { textDocument = doc, position = pos('src/main.zig', 'std.debug.print', 10) }) or {}
local std_def = std_defs[1] or std_defs
local std_uri = std_def and (std_def.uri or std_def.targetUri)
check(std_uri and std_uri:find('/std/', 1, true) ~= nil, 'definition in the standard library')
if std_uri then
  vim.cmd.edit(vim.uri_to_fname(std_uri))
  local std_buf = vim.api.nvim_get_current_buf()
  local attached
  vim.wait(10000, function()
    attached = vim.lsp.get_clients({ name = 'zig_analyzer', bufnr = std_buf })[1]
    return attached ~= nil
  end, 50)
  check(attached and attached.id == client.id and #vim.lsp.get_clients({ name = 'zig_analyzer' }) == 1,
    'the standard library file is attached to the running server')
  vim.api.nvim_set_current_buf(main_buf)
end

vim.cmd.edit(path('src/shapes.zig'))
local shapes_buf = vim.api.nvim_get_current_buf()
request('zig-analyzer/waitIdle', nil, shapes_buf)
local symbols = request('textDocument/documentSymbol', { textDocument = { uri = uri('src/shapes.zig') } }, shapes_buf) or {}
local names = {}
for _, s in ipairs(symbols) do names[s.name] = s end
check(names.Square and names.area and names.Square.children and names.Square.children[1].name == 'side',
  'document symbols with children')

local folds = request('textDocument/foldingRange', { textDocument = { uri = uri('src/shapes.zig') } }, shapes_buf) or {}
check(#folds > 0, 'folding ranges')

local ws = request('workspace/symbol', { query = 'Square' }) or {}
check(vim.iter(ws):any(function(s) return s.name == 'Square' and s.location.uri == uri('src/shapes.zig') end),
  'workspace symbol')

vim.cmd.edit(path('src/lint.zig'))
local lint_buf = vim.api.nvim_get_current_buf()
request('zig-analyzer/waitIdle', nil, lint_buf)
vim.wait(20000, function() return #vim.diagnostic.get(lint_buf) > 0 end, 50)
local diags = vim.diagnostic.get(lint_buf)
check(diags[1] and diags[1].message:find('unused local constant', 1, true), 'live diagnostic')

if diags[1] then
  local lsp_diag = diags[1].user_data and diags[1].user_data.lsp
  local actions = request('textDocument/codeAction', {
    textDocument = { uri = uri('src/lint.zig') },
    range = lsp_diag.range,
    context = { diagnostics = { lsp_diag }, only = { 'quickfix' } },
  }, lint_buf) or {}
  check(#actions > 0, 'quick fix for the unused constant (' .. #actions .. ')')
end

local fmt = request('textDocument/formatting',
  { textDocument = { uri = uri('src/lint.zig') }, options = { tabSize = 4, insertSpaces = true } }, lint_buf) or {}
check(#fmt > 0, 'formatting')

vim.cmd.edit(path('build.zig.zon'))
local zon_buf = vim.api.nvim_get_current_buf()
request('zig-analyzer/waitIdle', nil, zon_buf)
check(vim.bo.filetype == 'zig' or vim.bo.filetype == 'zon', 'build.zig.zon is handled')
vim.wait(10000, function() return #vim.lsp.get_clients({ name = 'zig_analyzer', bufnr = zon_buf }) > 0 end, 50)
local zon_symbols = request('textDocument/documentSymbol', { textDocument = { uri = uri('build.zig.zon') } }, zon_buf) or {}
check(vim.iter(zon_symbols):any(function(s) return s.name == 'name' or s.name == '.name' end), 'ZON outline')
local zon_hover = request('textDocument/hover', { textDocument = { uri = uri('build.zig.zon') }, position = pos('build.zig.zon', '.paths', 2) }, zon_buf)
check(zon_hover ~= nil, 'ZON hover on a manifest field')

vim.api.nvim_set_current_buf(main_buf)
vim.cmd('ZigAnalyzer syntaxTree')
vim.wait(10000, function() return vim.api.nvim_buf_get_name(0):find('syntax%-tree') ~= nil end, 50)
check(vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]:match('^source_file@') ~= nil, ':ZigAnalyzer syntaxTree')
-- `<CR>` on the `std` identifier of `const std = ...` goes to it in the source
local std_line = vim.fn.search('^\\s*identifier@\\d\\+\\.\\.\\d\\+ "std"$')
vim.api.nvim_win_set_cursor(0, { std_line, 0 })
vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'x', false)
local std_pos = pos('src/main.zig', 'std')
check(vim.api.nvim_get_current_buf() == main_buf
  and vim.deep_equal(vim.api.nvim_win_get_cursor(0), { std_pos.line + 1, std_pos.character }),
  ':ZigAnalyzer syntaxTree: <CR> goes to the source')
vim.cmd('only')

vim.cmd('ZigAnalyzer moduleGraph')
vim.wait(10000, function() return vim.api.nvim_buf_get_name(0):find('module%-graph') ~= nil end, 50)
check(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false)):find(vim.fn.fnamemodify(path('src/main.zig'), ':~:.'), 1, true) ~= nil,
  ':ZigAnalyzer moduleGraph lists the project root module')
vim.cmd.close()

vim.cmd('ZigAnalyzer status')
vim.wait(10000, function() return vim.api.nvim_buf_get_name(0):find('zig%-analyzer://status') ~= nil end, 50)
local status_text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
check(status_text:match('^ok  zig 0%.17%.%d+, 1 project loaded\n') ~= nil, ':ZigAnalyzer status starts with the health summary')
check(status_text:find('\nProjects [1]:\n  ' .. vim.fn.fnamemodify(dir, ':~:.'), 1, true) ~= nil, ':ZigAnalyzer status lists the project')
local stats_at = status_text:find('\nStatistics\n', 1, true)
check(stats_at ~= nil and status_text:find('\nVersion +%S', stats_at) ~= nil and status_text:find('\nRevision ', stats_at) ~= nil,
  ':ZigAnalyzer status ends with the statistics')
vim.cmd.close()

vim.cmd('ZigAnalyzer health')
vim.wait(10000, function() return vim.api.nvim_buf_get_name(0):find('zig%-analyzer://health') ~= nil end, 50)
local health_view = vim.api.nvim_buf_get_lines(0, 0, -1, false)
local health_text = table.concat(health_view, '\n')
check(health_view[1]:match('^ok  zig 0%.17%.%d+, 1 project loaded$') ~= nil, ':ZigAnalyzer health summary (' .. health_view[1] .. ')')
check(health_text:find('\nZig +0%.17%.%d+') ~= nil and health_text:find('\nProjects [1]:\n  ' .. vim.fn.fnamemodify(dir, ':~:.') .. '  loaded', 1, true) ~= nil
  and health_text:find('\nProblems [0]:\n  none', 1, true) ~= nil and health_text:find('\nRecent warnings [', 1, true) ~= nil,
  ':ZigAnalyzer health shows zig, projects, problems, and warnings')
check(health_text:find('Statistics', 1, true) == nil, ':ZigAnalyzer health has no statistics')

-- A refresh updates a shown view in place, keeps the focus, and opens nothing
local health_win = vim.api.nvim_get_current_win()
vim.cmd('wincmd p')
local other_win = vim.api.nvim_get_current_win()
local health_buf = vim.api.nvim_win_get_buf(health_win)
vim.bo[health_buf].modifiable = true
vim.api.nvim_buf_set_lines(health_buf, 0, 1, false, { 'stale' })
vim.bo[health_buf].modifiable = false
require('zig-analyzer').health_changed(client.id)
check(vim.wait(5000, function() return vim.api.nvim_buf_get_lines(health_buf, 0, 1, false)[1] ~= 'stale' end, 50)
  and vim.api.nvim_get_current_win() == other_win, 'healthChanged refreshes a shown health view without moving focus')
-- A refresh from another server never replaces this server's view
vim.bo[health_buf].modifiable = true
vim.api.nvim_buf_set_lines(health_buf, 0, 1, false, { 'mine' })
vim.bo[health_buf].modifiable = false
require('zig-analyzer.view').show('health', 'health', { report = 'x', summary = 'other', projects = {}, problems = {}, warnings = {} }, nil,
  { refresh = true, client_id = client.id + 1000 })
check(vim.api.nvim_buf_get_lines(health_buf, 0, 1, false)[1] == 'mine', 'a refresh from another server leaves the view alone')
-- A view owned by a server that is gone (restart) is taken over by the new server
local real
require('zig-analyzer').health(client, function(h) real = h end)
vim.wait(5000, function() return real ~= nil end, 50)
local V = require('zig-analyzer.view')
V.show('health', 'health', real, nil, { refresh = true, client_id = client.id + 5000, root_dir = client.config.root_dir })
vim.bo[health_buf].modifiable = true
vim.api.nvim_buf_set_lines(health_buf, 0, 1, false, { 'old owner' })
vim.bo[health_buf].modifiable = false
V.show('health', 'health', real, nil, { client_id = client.id + 5000, root_dir = client.config.root_dir })
vim.bo[health_buf].modifiable = true
vim.api.nvim_buf_set_lines(health_buf, 0, 1, false, { 'old owner' })
vim.bo[health_buf].modifiable = false
V.show('health', 'health', real, nil, { refresh = true, client_id = client.id, root_dir = client.config.root_dir })
check(vim.api.nvim_buf_get_lines(health_buf, 0, 1, false)[1] ~= 'old owner', 'a view of a stopped server is taken over by the new server')
-- ... but not by a server with another root
V.show('health', 'health', real, nil, { client_id = client.id + 5000, root_dir = '/elsewhere' })
vim.bo[health_buf].modifiable = true
vim.api.nvim_buf_set_lines(health_buf, 0, 1, false, { 'old owner' })
vim.bo[health_buf].modifiable = false
V.show('health', 'health', real, nil, { refresh = true, client_id = client.id, root_dir = client.config.root_dir })
check(vim.api.nvim_buf_get_lines(health_buf, 0, 1, false)[1] == 'old owner', 'a view of a stopped server is not taken over by a server with another root')
-- Multiline server text is flattened to one line
local multi = vim.deepcopy(real)
multi.summary = 'first\nsecond'
V.show('health', 'health', multi, nil, { client_id = client.id, root_dir = client.config.root_dir })
check(vim.api.nvim_buf_get_lines(health_buf, 0, 1, false)[1]:find('first second', 1, true) ~= nil, 'multiline health text stays on one line')
-- Uppercase registers append, and the report is still reported as copied
vim.fn.setreg('a', '')
vim.cmd('ZigAnalyzer report A')
check(vim.wait(5000, function() return vim.fn.getreg('a') ~= '' end, 50), ':ZigAnalyzer report into an uppercase register')
vim.api.nvim_win_close(health_win, true)
local windows = #vim.api.nvim_list_wins()
require('zig-analyzer').health_changed(client.id)
vim.wait(500)
check(#vim.api.nvim_list_wins() == windows, 'healthChanged opens no view')

-- The server asks to be told about health changes, and the handler is the plugin's
check(vim.tbl_get(client.config, 'capabilities', 'experimental', 'zig-analyzer/healthChanged') == true
  and client.handlers['zig-analyzer/healthChanged'] ~= nil, 'the client opts in to healthChanged')

-- Copy the report: the register that is not available falls back to the unnamed one
local result = request('zig-analyzer/health', nil)
vim.fn.setreg('"', '')
vim.cmd('ZigAnalyzer report "')
check(vim.wait(5000, function() return vim.fn.getreg('"') ~= '' end, 50) and vim.fn.getreg('"') == result.report
  and result.report:find('Health: ok', 1, true) ~= nil and result.report:find('Projects:', 1, true) ~= nil,
  ':ZigAnalyzer report copies the report')

vim.cmd('ZigAnalyzer fileStatus')
vim.wait(10000, function() return vim.api.nvim_buf_get_name(0):find('file%-status') ~= nil end, 50)
check(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('\nProjects +' .. vim.pesc(vim.fn.fnamemodify(dir, ':~:.'))) ~= nil,
  ':ZigAnalyzer fileStatus')
vim.cmd.close()

vim.cmd('ZigAnalyzer packages')
vim.wait(10000, function() return vim.api.nvim_buf_get_name(0):find('zig%-analyzer://packages') ~= nil end, 50)
local package_lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
check(package_lines[1] and package_lines[1]:match('^%[1%] ') ~= nil
  and table.concat(package_lines, '\n'):find('Dependencies [0]:', 1, true) ~= nil,
  ':ZigAnalyzer packages lists the workspace project')
vim.cmd.close()

vim.cmd('ZigAnalyzer reloadWorkspace')
request('zig-analyzer/waitIdle', nil)
status = request('zig-analyzer/fileStatus', { textDocument = { uri = uri('src/main.zig') } })
check(status and #status.projects == 1, ':ZigAnalyzer reloadWorkspace reloads the project')

local old = client.id
vim.cmd('ZigAnalyzer restart')
local restarted
vim.wait(30000, function()
  restarted = vim.lsp.get_clients({ name = 'zig_analyzer', bufnr = main_buf })[1]
  return restarted ~= nil and restarted.id ~= old and restarted.initialized
end, 50)
check(restarted ~= nil and restarted.id ~= old, ':ZigAnalyzer restart')

-- Runnables: code lenses and client commands
vim.fn.writefile({
  'const std = @import("std");',
  'pub fn main() void {}',
  '',
  'test "adds" {',
  '    try std.testing.expectEqual(@as(u32, 2), 1 + 1);',
  '}',
}, path('src/runnables.zig'))
vim.cmd.edit(path('src/runnables.zig'))
local runnable_buf = vim.api.nvim_get_current_buf()
restarted:request_sync('zig-analyzer/waitIdle', nil, 60000, runnable_buf)
local function restarted_request(method, params)
  local r = restarted:request_sync(method, params, 60000, runnable_buf)
  if r and r.err then print('     ' .. method .. ': ' .. r.err.message) end
  return r and r.result
end
local runnable_uri = uri('src/runnables.zig')
local runnables = restarted_request('zig-analyzer/runnables', { textDocument = { uri = runnable_uri } }) or {}
local has_run, has_test, has_debug = false, false, false
for _, runnable in ipairs(runnables) do
  if runnable.kind == 'run' then has_run = true end
  if runnable.kind == 'test' then has_test = true end
  if runnable.debug then has_debug = true end
end
check(has_run and has_test and has_debug, 'runnables for main and test, with debug')

local commands = vim.tbl_get(restarted.config, 'capabilities', 'experimental', 'commands', 'commands') or {}
check(vim.tbl_contains(commands, 'zig-analyzer.run') and vim.tbl_contains(commands, 'zig-analyzer.debug'),
  'the client opts in to runnables')
local lenses = restarted_request('textDocument/codeLens', { textDocument = { uri = runnable_uri } }) or {}
local run_lens, debug_lens
for _, lens in ipairs(lenses) do
  if lens.command and lens.command.command == 'zig-analyzer.run' then run_lens = run_lens or lens end
  if lens.command and lens.command.command == 'zig-analyzer.debug' then debug_lens = debug_lens or lens end
end
check(run_lens ~= nil and debug_lens ~= nil, 'code lenses for run and debug')
check(vim.wait(10000, function() return #vim.lsp.codelens.get({ bufnr = runnable_buf }) > 0 end, 50),
  'code lenses are enabled')

local source_lines = vim.api.nvim_buf_get_lines(runnable_buf, 0, -1, false)
if run_lens then
  vim.lsp.commands['zig-analyzer.run'](run_lens.command, { bufnr = runnable_buf, client_id = restarted.id })
  local terminal = vim.wait(10000, function() return vim.bo.buftype == 'terminal' end, 50)
  check(terminal and vim.api.nvim_get_current_buf() ~= runnable_buf, 'the run command starts a separate terminal buffer')
  check(vim.api.nvim_buf_is_valid(runnable_buf) and vim.bo[runnable_buf].buftype == ''
    and vim.deep_equal(vim.api.nvim_buf_get_lines(runnable_buf, 0, -1, false), source_lines),
    'the source buffer is unchanged by run')
end
local old_unset, old_set = vim.env.ZA_TEST_UNSET, vim.env.ZA_TEST_SET
vim.env.ZA_TEST_UNSET = nil
vim.env.ZA_TEST_SET = 'before'
require('zig-analyzer.runnables').run({ arguments = { { label = 'env', command = {
  program = 'zig',
  args = { 'version' },
  cwd = dir,
  env = {
    { name = 'ZA_TEST_UNSET', value = 'during' },
    { name = 'ZA_TEST_SET', value = 'during' },
  },
} } } })
check(vim.env.ZA_TEST_UNSET == nil and vim.env.ZA_TEST_SET == 'before', 'run restores environment variables')
vim.env.ZA_TEST_UNSET, vim.env.ZA_TEST_SET = old_unset, old_set
if debug_lens then
  local notices = {}
  local old_notify = vim.notify
  vim.notify = function(message, ...)
    table.insert(notices, message)
    old_notify(message, ...)
  end
  vim.lsp.commands['zig-analyzer.debug'](debug_lens.command, { bufnr = runnable_buf, client_id = restarted.id })
  vim.wait(500)
  check(vim.iter(notices):any(function(message) return message:find('nvim-dap is required', 1, true) ~= nil end),
    'debug explains that nvim-dap is missing')
  vim.notify = old_notify

  local started
  local old_dap = package.loaded.dap
  package.loaded.dap = {
    run = function(config) started = config end,
  }
  vim.lsp.commands['zig-analyzer.debug'](debug_lens.command, { bufnr = runnable_buf, client_id = restarted.id })
  vim.wait(30000, function() return started ~= nil end, 50)
  package.loaded.dap = old_dap
  local runnable = debug_lens.command.arguments[1]
  check(started ~= nil and started.type == 'lldb' and started.program == runnable.debug.program,
    'debug builds the runnable and starts nvim-dap')
end
vim.api.nvim_set_current_buf(main_buf)

-- checkhealth fills its buffer asynchronously
local function checkhealth_text()
  vim.cmd('checkhealth zig-analyzer')
  local b = vim.api.nvim_get_current_buf()
  vim.wait(30000, function()
    local t = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), '\n')
    return t:find(':ZigAnalyzer report`', 1, true) ~= nil or t:find('health is not available', 1, true) ~= nil
  end, 50)
  return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), '\n')
end
local health = checkhealth_text()
check(health:find('server (`cmd`): ', 1, true) ~= nil and health:find('zig_analyzer is enabled') ~= nil,
  ':checkhealth zig-analyzer')
-- The restarted server answers health while it loads: wait until its projects are loaded
restarted:request_sync('zig-analyzer/waitIdle', nil, 60000, main_buf)
health = checkhealth_text()
check(health:find('server %d+ %(ok%): zig 0%.17') ~= nil and health:find('project ') ~= nil and health:find(':ZigAnalyzer report`', 1, true) ~= nil,
  ':checkhealth zig-analyzer shows the running server (ok)')

-- A server without zig-analyzer/health is reported, not an error
local old_client = { id = 99, request_sync = function() return { err = { code = -32601, message = 'method not found' } } end }
local missing, reason = require('zig-analyzer').health_sync(old_client)
check(missing == nil and reason:find('does not support zig-analyzer/health', 1, true) ~= nil, 'a server without health is explained')
local timed_out, timeout_reason = require('zig-analyzer').health_sync({ id = 98, request_sync = function() return nil, 'timeout' end })
check(timed_out == nil and timeout_reason == 'timeout', 'a request that is not answered is explained')

-- A manual update check uses the running server, without an installed release to fall back to
local data_home = vim.fn.tempname()
local old_data_home = vim.env.XDG_DATA_HOME
vim.env.XDG_DATA_HOME = data_home
local update = require('zig-analyzer.update')
local metadata = dir .. '/metadata.json'
vim.fn.writefile({ '{"schema":1,"latest":"v99.99.99","versions":[]}' }, metadata)
update.url = 'file://' .. metadata
local notices = {}
local original_notify = vim.notify
vim.notify = function(message, ...)
  table.insert(notices, message)
  original_notify(message, ...)
end
vim.cmd('ZigAnalyzer checkUpdates')
local version = restarted and restarted.server_info and restarted.server_info.version
local expected = version and ('v99.99.99 is available (running %s)'):format(version) or ''
vim.wait(5000, function()
  return expected ~= '' and vim.iter(notices):any(function(message) return message:find(expected, 1, true) ~= nil end)
end, 50)
vim.notify = original_notify
vim.env.XDG_DATA_HOME = old_data_home
vim.fn.delete(data_home, 'rf')
check(expected ~= '' and vim.iter(notices):any(function(message) return message:find(expected, 1, true) ~= nil end),
  ':ZigAnalyzer checkUpdates uses the running server version')

for _, c in ipairs(vim.lsp.get_clients()) do c:stop(true) end
vim.fn.delete(dir, 'rf')
print(failures == 0 and 'all checks passed' or (failures .. ' checks failed'))
os.exit(failures == 0 and 0 or 1)
