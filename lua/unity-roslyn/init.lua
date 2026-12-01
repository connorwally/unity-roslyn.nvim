local M = {}
local project = require('unity-roslyn.project')
local overlay = require('unity-roslyn.overlay')

local server = 'roslyn'
local configured = false
local workspaces = {}
local warnings = {}
local options = {}
local env_key = 'CustomAfterMicrosoftCommonTargets'

local function warn_once(root, message)
  if warnings[root] ~= message then
    warnings[root] = message
    vim.notify(message, vim.log.levels.WARN, { title = 'unity-roslyn.nvim' })
  end
end

local function update(root)
  local solution, message = project.solution(root, options.select_solution)
  local workspace = { solution = solution, message = message }
  local changed = false
  if solution then
    local ok, target, updated = pcall(overlay.generate, root)
    if ok then
      workspace.target, changed = target, updated
    else
      workspace.message = 'Cannot generate the Unity overlay: ' .. tostring(target)
    end
  end
  workspaces[root] = workspace
  if workspace.message then
    warn_once(root, workspace.message)
  else
    warnings[root] = nil
  end
  return workspace, changed
end

local function stdio_args(cmd)
  local result, skip_next = {}, false
  for i, arg in ipairs(cmd) do
    if skip_next then
      skip_next = false
    elseif i > 1 and arg == '--daemonKeepAlive' then
      skip_next = true
    elseif i == 1 or (arg ~= '--daemon-mode' and not vim.startswith(arg, '--daemonKeepAlive=')) then
      result[#result + 1] = arg
    end
  end
  return result
end

local function spawn(cmd, dispatchers, config, env)
  if type(cmd) == 'function' then
    return cmd(dispatchers, config)
  end
  return vim.lsp.rpc.start(cmd, dispatchers, { cwd = config.cmd_cwd, env = env, detached = config.detached })
end

local function find_workspace(root)
  return root and workspaces[root]
end

local function run_callbacks(callbacks, ...)
  if type(callbacks) == 'function' then
    callbacks(...)
  elseif callbacks then
    for _, callback in ipairs(callbacks) do
      callback(...)
    end
  end
end

local function config_for(base)
  return {
    root_dir = function(buf, on_dir)
      local path = vim.api.nvim_buf_get_name(buf)
      local root = project.for_file(path)
      if root then
        local workspace = workspaces[root]
        if not workspace or not workspace.solution then
          workspace = update(root)
        end
        if workspace.solution then
          on_dir(root)
        end
        return
      end
      local function delegate(dir)
        -- A previously selected Unity solution must not capture an unrelated buffer.
        if not project.is_unity_root(dir) or path:match('^roslyn%-source%-generated://') then
          on_dir(dir)
        end
      end
      if type(base.root_dir) == 'function' then
        base.root_dir(buf, delegate)
      elseif base.root_dir then
        delegate(base.root_dir)
      end
    end,
    cmd = function(dispatchers, config)
      local workspace = find_workspace(config.root_dir)
      local env = config.cmd_env
      if workspace and workspace.target then
        local existing = (env or {})[env_key] or vim.env[env_key]
        if type(base.cmd) ~= 'table' then
          workspace.message = 'Unity overlay requires Roslyn cmd to be an argument list, not a function.'
        elseif existing and existing ~= '' and existing ~= workspace.target then
          workspace.message = 'Unity overlay not applied because CustomAfterMicrosoftCommonTargets is already set.'
        else
          env = vim.tbl_extend('force', env or {}, { [env_key] = workspace.target })
          workspace.applied = true
          -- Unity must get its own MSBuild environment, even if another client owns the Roslyn daemon.
          return spawn(stdio_args(base.cmd), dispatchers, config, env)
        end
        warn_once(config.root_dir, workspace.message)
      end
      return spawn(base.cmd, dispatchers, config, env)
    end,
    before_init = function(params, config)
      run_callbacks(base.before_init, params, config)
      local workspace = find_workspace(config.root_dir)
      if workspace and workspace.applied then
        -- Let Roslyn watch its own globs instead of registering Neovim watchers across Assets.
        params.capabilities = vim.deepcopy(params.capabilities)
        local ws = params.capabilities.workspace or {}
        local watched = ws.didChangeWatchedFiles or {}
        watched.dynamicRegistration = false
        ws.didChangeWatchedFiles = watched
        params.capabilities.workspace = ws
      end
    end,
    on_init = function(client, result)
      local workspace = find_workspace(client.config.root_dir)
      if workspace and workspace.solution then
        -- Use Roslyn's solution-open protocol without changing its global target selection.
        client:notify('solution/open', { solution = vim.uri_from_fname(workspace.solution) })
      else
        run_callbacks(base.on_init, client, result)
      end
    end,
  }
end

local function clients_at(root)
  return vim.tbl_filter(function(client)
    return client.config.root_dir == root and not client:is_stopped()
  end, vim.lsp.get_clients({ name = server }))
end

local function refresh(root, force, buf)
  local old = workspaces[root]
  local workspace, changed = update(root)
  if not force and not changed and old and old.solution == workspace.solution and old.target == workspace.target then
    workspaces[root] = old
    return
  end
  local clients = clients_at(root)
  for _, client in ipairs(clients) do
    if workspace.solution then
      local buffers = vim.tbl_keys(client.attached_buffers)
      local id = vim.lsp.start(client.config, {
        attach = false,
        reuse_client = function()
          return false
        end,
      })
      if id then
        for _, b in ipairs(buffers) do
          if vim.api.nvim_buf_is_loaded(b) then
            vim.lsp.buf_attach_client(b, id)
          end
        end
        client:stop()
      end
    else
      client:stop()
    end
  end
  if force and #clients == 0 and workspace.solution and vim.bo[buf].filetype == 'cs' then
    local config = vim.tbl_extend('force', vim.lsp.config[server], { root_dir = root })
    vim.lsp.start(config, { bufnr = buf })
  end
end

function M.setup(opts)
  if configured then
    return
  end
  options = opts or {}
  local base = assert(vim.lsp.config[server], 'unity-roslyn.nvim requires roslyn.nvim')
  vim.lsp.config[server] = vim.tbl_extend('force', base, config_for(base))
  configured = true

  vim.api.nvim_create_user_command('UnityRoslynStatus', function()
    local root = project.for_file(vim.api.nvim_buf_get_name(0))
    if not root then
      vim.notify('This buffer is not in a Unity project.', vim.log.levels.INFO, { title = 'unity-roslyn.nvim' })
      return
    end
    local workspace = workspaces[root] or update(root)
    local status = workspace.message
      or (
        workspace.applied and #clients_at(root) > 0 and 'Overlay active'
        or 'Overlay ready; no Unity Roslyn client attached'
      )
    vim.notify(
      table.concat({ root, workspace.solution or '(no generated solution)', status }, '\n'),
      vim.log.levels.INFO,
      { title = 'unity-roslyn.nvim' }
    )
  end, { desc = 'Show Unity Roslyn workspace status' })

  vim.api.nvim_create_user_command('UnityRoslynRefresh', function()
    local buf = vim.api.nvim_get_current_buf()
    local root = project.for_file(vim.api.nvim_buf_get_name(buf))
    if root then
      refresh(root, true, buf)
    end
  end, { desc = 'Regenerate the overlay and reload this Unity Roslyn workspace' })

  local group = vim.api.nvim_create_augroup('UnityRoslynOverlay', { clear = true })
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    pattern = { '*.asmdef', '*.asmref' },
    callback = function(event)
      local root = project.for_file(vim.api.nvim_buf_get_name(event.buf))
      if root and workspaces[root] then
        refresh(root, false, event.buf)
      end
    end,
  })
  vim.lsp.enable(server)
end

return M
