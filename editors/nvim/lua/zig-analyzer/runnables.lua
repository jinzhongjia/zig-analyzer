local M = {}

--- The nvim-dap adapter type used to debug a runnable
M.debug_adapter = 'lldb'

--- The command as an argv list
local function argv(command)
  local out = { command.program }
  vim.list_extend(out, command.args or {})
  return out
end

--- The command's environment as a table for jobstart and vim.system
local function env(command)
  local out = {}
  for _, v in ipairs(command.env or {}) do out[v.name] = v.value end
  return out
end

--- The runnable in a client command's argument, or nil after reporting an invalid one
local function runnable_of(command)
  local args = command and command.arguments
  local runnable = args and args[1]
  if type(runnable) ~= 'table' or type(runnable.command) ~= 'table' then
    vim.notify('zig-analyzer: invalid runnable', vim.log.levels.ERROR)
    return nil
  end
  return runnable
end

--- Runs a runnable in a terminal buffer
---@param command lsp.Command
function M.run(command)
  local runnable = runnable_of(command)
  if not runnable then return end
  vim.cmd('botright new')
  local terminal_buf = vim.api.nvim_get_current_buf()
  -- `jobstart` with `term` does not accept `env`; set the variables while the child starts instead
  local saved = {}
  local unset = {}
  for name, value in pairs(env(runnable.command)) do
    if vim.env[name] == nil then
      table.insert(unset, name)
    else
      saved[name] = vim.env[name]
    end
    vim.env[name] = value
  end
  local ok, job = pcall(vim.fn.jobstart, argv(runnable.command), {
    term = true,
    cwd = runnable.command.cwd,
  })
  for name, value in pairs(saved) do vim.env[name] = value end
  for _, name in ipairs(unset) do vim.env[name] = nil end
  if not ok or job <= 0 then
    if vim.api.nvim_get_current_buf() == terminal_buf then pcall(vim.cmd.close) end
    local reason = ''
    if not ok then reason = ': ' .. tostring(job) end
    vim.notify(('zig-analyzer: failed to run %s%s'):format(runnable.label, reason), vim.log.levels.ERROR)
  end
end

--- Builds and debugs a runnable through nvim-dap
---@param command lsp.Command
function M.debug(command)
  local runnable = runnable_of(command)
  if not runnable then return end
  if not runnable.debug then
    vim.notify(('zig-analyzer: %s cannot be debugged'):format(runnable.label), vim.log.levels.WARN)
    return
  end
  local ok, dap = pcall(require, 'dap')
  if not ok then
    vim.notify('zig-analyzer: nvim-dap is required to debug', vim.log.levels.WARN)
    return
  end
  local build = runnable.debug.build
  local program_dir = vim.fn.fnamemodify(runnable.debug.program, ':h')
  if program_dir ~= '' then vim.fn.mkdir(program_dir, 'p') end
  vim.system(argv(build), { cwd = build.cwd, env = env(build), text = true }, function(result)
    if result.code ~= 0 then
      vim.schedule(function()
        local stderr = vim.trim(result.stderr or '')
        vim.notify('zig-analyzer: build for debug failed' .. (stderr ~= '' and (': ' .. stderr) or ''),
          vim.log.levels.ERROR)
      end)
      return
    end
    vim.schedule(function()
      local started, err = pcall(dap.run, {
        type = M.debug_adapter,
        request = 'launch',
        name = runnable.label,
        program = runnable.debug.program,
        cwd = build.cwd,
      })
      if not started then
        vim.notify(('zig-analyzer: cannot start nvim-dap: %s'):format(err), vim.log.levels.ERROR)
      end
    end)
  end)
end

--- Registers the client commands and enables code lenses for zig-analyzer clients
function M.attach()
  vim.lsp.commands['zig-analyzer.run'] = M.run
  vim.lsp.commands['zig-analyzer.debug'] = M.debug
  local group = vim.api.nvim_create_augroup('zig-analyzer.runnables', { clear = true })
  local function enable(client)
    if client and client.name == 'zig_analyzer' then
      vim.lsp.codelens.enable(true, { client_id = client.id })
    end
  end
  for _, client in ipairs(vim.lsp.get_clients({ name = 'zig_analyzer' })) do enable(client) end
  vim.api.nvim_create_autocmd('LspAttach', {
    group = group,
    callback = function(args) enable(vim.lsp.get_client_by_id(args.data.client_id)) end,
  })
end

---@param opts? table
function M.setup(opts)
  if opts and opts.debug_adapter ~= nil then M.debug_adapter = opts.debug_adapter end
end

return M
