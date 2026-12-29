local M = {}

local name = 'zig_analyzer'

--- Configures and enables the server. `opts` is merged into the `vim.lsp.config` of
--- `zig_analyzer`; `opts.settings` holds the server settings, with or without the `zig-analyzer`
--- wrapper.
---@param opts? vim.lsp.Config
function M.setup(opts)
  opts = vim.deepcopy(opts or {})
  require('zig-analyzer.update').setup(opts)
  require('zig-analyzer.runnables').setup(opts)
  opts.debug_adapter = nil
  opts.check_updates = nil
  if opts.settings and opts.settings['zig-analyzer'] == nil then
    opts.settings = { ['zig-analyzer'] = opts.settings }
  end
  vim.lsp.config(name, opts)
  vim.lsp.enable(name)
  M.create_command()
  M.link_highlights()
  require('zig-analyzer.runnables').attach()
end

--- Downloads and verifies a release of the server, and starts it (see `:ZigAnalyzer install`).
--- `opts.version` is a release tag (the latest release by default), `opts.optimize` `ReleaseSafe`
--- (default) or `ReleaseFast`.
---@param opts? { version?: string, optimize?: string }
function M.install(opts)
  require('zig-analyzer.install').install(opts)
end

--- Default links of the highlight groups of the server's custom semantic token modifiers, which
--- no colorscheme defines. Without them, the `string` token of an escape sequence or a format
--- placeholder paints over the escape highlighting of the syntax. The VS Code extension maps the
--- same modifiers to TextMate scopes.
M.highlights = {
  ['@lsp.mod.escape'] = '@string.escape',
  ['@lsp.mod.placeholder'] = '@string.special',
}

--- Links the groups of `M.highlights` unless the colorscheme or the user defines them, now and
--- after each colorscheme, which clears them. `plugin/zig-analyzer.lua` and `setup()` call it, as
--- with `create_command()`.
function M.link_highlights()
  local function link()
    for group, target in pairs(M.highlights) do
      vim.api.nvim_set_hl(0, group, { link = target, default = true })
    end
  end
  link()
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = vim.api.nvim_create_augroup('zig-analyzer.highlights', {}),
    callback = link,
  })
end

--- Defines `:ZigAnalyzer`. `plugin/zig-analyzer.lua` calls it at startup; `setup()` calls it too,
--- for plugin managers that load the plugin after startup or add only `lua/` to 'runtimepath'
function M.create_command()
  vim.api.nvim_create_user_command('ZigAnalyzer', function(args)
    local f = M.commands[args.fargs[1] or '']
    if not f then
      vim.notify('ZigAnalyzer: unknown subcommand ' .. (args.fargs[1] or '(none)'), vim.log.levels.ERROR)
      return
    end
    f(vim.list_slice(args.fargs, 2))
  end, {
    nargs = '+',
    desc = 'zig-analyzer commands',
    complete = function(lead, line)
      local words = vim.split(line:sub(1, -#lead - 1), '%s+', { trimempty = true })
      local names = {}
      if #words <= 1 then
        names = vim.tbl_keys(M.commands)
      elseif words[2] == 'report' then
        names = { '+', '*', '"' }
      elseif words[2] == 'install' then
        names = { 'latest', unpack(require('zig-analyzer.install').optimize_modes) }
      end
      table.sort(names)
      return vim.tbl_filter(function(n) return vim.startswith(n, lead) end, names)
    end,
  })
end

--- The running zig-analyzer client of the current buffer, or else any running one
local function running_client()
  return vim.lsp.get_clients({ name = name, bufnr = 0 })[1] or vim.lsp.get_clients({ name = name })[1]
end

--- The zig-analyzer client of the current buffer, or else any running one
---@return vim.lsp.Client?
function M.client()
  local client = running_client()
  if not client then
    vim.notify('zig-analyzer is not running', vim.log.levels.WARN)
    return nil
  end
  return client
end

--- Sends the inspection request `zig-analyzer/<kind>` and shows its result in the view `title`
local function view(kind, title, params)
  local client = M.client()
  if not client then return end
  local source = params and vim.api.nvim_get_current_buf() or nil
  client:request('zig-analyzer/' .. kind, params, function(err, result)
    if err then
      vim.notify(('zig-analyzer: %s failed: %s'):format(kind, err.message), vim.log.levels.ERROR)
    elseif result == nil or result == vim.NIL then
      vim.notify('zig-analyzer: the file is not known to the server', vim.log.levels.WARN)
    else
      require('zig-analyzer.view').show(kind, title, result, kind == 'syntaxTree' and source or nil)
    end
  end, 0)
end

local function document()
  return { textDocument = vim.lsp.util.make_text_document_params(0) }
end

local method_not_found = -32601

--- Describes a failed `zig-analyzer/health` request, or the lack of an answer
local function health_failure(err)
  if err and err.code == method_not_found then
    return 'the server does not support zig-analyzer/health; update the server (:ZigAnalyzer install)'
  end
  return err and err.message or 'no answer'
end

--- Requests `zig-analyzer/health` of `client` and calls `done(result)`, or `done(nil, reason)` when
--- the server cannot answer
---@param client vim.lsp.Client
---@param done fun(result?: table, reason?: string)
function M.health(client, done)
  client:request('zig-analyzer/health', nil, function(err, result)
    if err or type(result) ~= 'table' then return done(nil, health_failure(err)) end
    done(result)
  end, 0)
end

--- Like `M.health`, but waits for the answer
---@param client vim.lsp.Client
---@return table? result, string? reason
function M.health_sync(client)
  local response, err = client:request_sync('zig-analyzer/health', nil, 5000, 0)
  if not response then return nil, err or 'no answer' end
  if response.err or type(response.result) ~= 'table' then return nil, health_failure(response.err) end
  return response.result
end

--- Shows the health summary view, or the status view with the health summary above its statistics
--- (`kind` is `health` or `status`). With `refresh`, only a view that is shown is updated, in place.
local function show_health(client, kind, refresh)
  M.health(client, function(health, reason)
    local view = require('zig-analyzer.view')
    if kind == 'health' then
      if not health then
        if not refresh then vim.notify('zig-analyzer: ' .. reason, vim.log.levels.WARN) end
        return
      end
      return view.show('health', 'health', health, nil, { refresh = refresh, client_id = client.id, root_dir = client.config.root_dir })
    end
    if refresh and not view.is_visible_for('status', client.id) then return end
    client:request('zig-analyzer/status', nil, function(err, result)
      if err or type(result) ~= 'table' then
        if not refresh then vim.notify(('zig-analyzer: status failed: %s'):format(err and err.message or 'no answer'), vim.log.levels.ERROR) end
        return
      end
      -- A server without health still has its statistics
      view.show('status', 'status', result, nil, { health = health, refresh = refresh, client_id = client.id, root_dir = client.config.root_dir })
    end, 0)
  end)
end

-- Pending refreshes by client id: the servers are independent
local refresh_pending = {}

--- Updates the health and status views that are shown. The server sends `zig-analyzer/healthChanged`
--- in bursts, so requests are coalesced.
---@param client_id integer
function M.health_changed(client_id)
  local client = vim.lsp.get_client_by_id(client_id)
  if not client or refresh_pending[client_id] then return end
  local view = require('zig-analyzer.view')
  if not (view.is_visible_for('health', client_id) or view.is_visible_for('status', client_id)) then return end
  refresh_pending[client_id] = true
  vim.defer_fn(function()
    refresh_pending[client_id] = nil
    if client:is_stopped() then return end
    show_health(client, 'health', true)
    show_health(client, 'status', true)
  end, 200)
end

--- The health report to paste into an issue, copied by the user
---@param register? string register to copy into, the clipboard (`+`) by default
local function copy_report(client, register)
  M.health(client, function(health, reason)
    if not health then return vim.notify('zig-analyzer: ' .. reason, vim.log.levels.WARN) end
    -- Only the requested register is written; the unnamed register is left alone unless asked for
    -- or the requested register cannot be set (a clipboard may be missing)
    local target = register or '+'
    -- Only the clipboard registers are read back: an uppercase register appends, so it differs
    local set, rc = pcall(vim.fn.setreg, target, health.report)
    local ok = set and rc == 0 and (not target:match('^[+*]$') or vim.fn.getreg(target) == health.report)
    if not ok then vim.fn.setreg('"', health.report) end
    vim.notify(ok and ('zig-analyzer: copied the health report to register %s'):format(target)
      or ('zig-analyzer: register %s is not available; copied the health report to register "'):format(target), vim.log.levels.INFO)
  end)
end

--- The subcommands of `:ZigAnalyzer`
M.commands = {
  status = function()
    local client = M.client()
    if client then show_health(client, 'status', false) end
  end,
  health = function()
    local client = M.client()
    if client then show_health(client, 'health', false) end
  end,
  report = function(args)
    local client = M.client()
    if client then copy_report(client, args[1]) end
  end,
  fileStatus = function()
    view('fileStatus', 'file-status', document())
  end,
  packages = function()
    view('packages', 'packages')
  end,
  syntaxTree = function()
    view('syntaxTree', 'syntax-tree', document())
  end,
  moduleGraph = function()
    view('moduleGraph', 'module-graph')
  end,
  reloadWorkspace = function()
    local client = M.client()
    if client then client:request('zig-analyzer/reloadWorkspace', nil, function() end) end
  end,
  restart = function()
    vim.cmd('lsp restart ' .. name)
  end,
  log = function()
    vim.cmd.tabnew(vim.lsp.log.get_filename())
  end,
  install = function(args)
    require('zig-analyzer.install').command_install(args)
  end,
  checkUpdates = function()
    require('zig-analyzer.update').check({ force = true, notify_no_version = true, client = running_client() }, function(tag, _, status)
      if status == 'up to date' then
        vim.notify(('zig-analyzer: %s is the latest release'):format(tag), vim.log.levels.INFO)
      elseif status == 'no data' then
        vim.notify('zig-analyzer: cannot read the release metadata', vim.log.levels.WARN)
      elseif status == 'invalid' then
        vim.notify('zig-analyzer: the release metadata is not valid', vim.log.levels.WARN)
      elseif status == 'checking' then
        vim.notify('zig-analyzer: an update check is already running', vim.log.levels.INFO)
      end
    end)
  end,
}

return M
