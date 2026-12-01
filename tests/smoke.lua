-- Run from the repository root with ROSLYN_NVIM and ROSLYN_SERVER set.
vim.opt.runtimepath:prepend(assert(vim.env.ROSLYN_NVIM, 'Set ROSLYN_NVIM to the roslyn.nvim checkout'))
vim.opt.runtimepath:prepend(vim.uv.cwd())
local executable = assert(vim.env.ROSLYN_SERVER, 'Set ROSLYN_SERVER to the Roslyn executable')
local scratch = vim.fn.tempname()
vim.fn.mkdir(scratch, 'p')
scratch = assert(vim.uv.fs_realpath(scratch))
vim.env.XDG_CACHE_HOME = scratch .. '/cache'
vim.env.XDG_STATE_HOME = scratch .. '/state'
local previous_spawn = vim.lsp.rpc.start
local spawned = {}
vim.lsp.rpc.start = function(cmd, dispatchers, extra)
  spawned[#spawned + 1] = { cmd = cmd, env = extra.env }
  return previous_spawn(cmd, dispatchers, extra)
end

local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  assert(vim.fn.writefile(vim.split(text, '\n', { plain = true }), path) == 0)
end

local function dotnet(root, args)
  local result = vim.system(vim.list_extend({ 'dotnet' }, args), { cwd = root, text = true }):wait(15000)
  assert(result.code == 0, result.stdout .. '\n' .. result.stderr)
  return result.stdout
end

local version = dotnet(scratch, { '--version' }):match('^(%d+)')

local function fixture(name, assembly, unity)
  local root = scratch .. '/' .. name
  local source = unity and 'Assets/Game/' or ''
  local proj = assembly .. '.csproj'
  if unity then
    write(root .. '/ProjectSettings/ProjectVersion.txt', 'm_EditorVersion: 6000.0.0f1')
  end
  if unity and assembly ~= 'Assembly-CSharp' then
    write(root .. '/Assets/Game/Game.asmdef', vim.json.encode({ name = assembly }))
  end
  write(
    root .. '/' .. proj,
    ([=[<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><TargetFramework>net%s.0</TargetFramework><EnableDefaultCompileItems>false</EnableDefaultCompileItems></PropertyGroup>
  <ItemGroup>
    <Compile Include="%sConsumer.cs" />
    <Compile Include="%sAnchor.cs" />
  </ItemGroup>
</Project>]=]):format(version, source, source)
  )
  write(root .. '/' .. name .. '.slnx', ('<Solution><Project Path="%s" /></Solution>'):format(proj))
  write(root .. '/' .. source .. 'Anchor.cs', 'class Anchor {}')
  local consumer = root .. '/' .. source .. 'Consumer.cs'
  write(consumer, 'class Consumer {\n  Anchor before;\n  Late after;\n}')
  dotnet(root, { 'restore', proj, '-p:NuGetAudit=false', '--ignore-failed-sources', '--nologo' })
  return root, consumer
end

local function open(path)
  vim.cmd.edit(vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].filetype = 'cs'
  return buf
end

local function definition(buf, row, path)
  local pending, found = false, false
  local ready = vim.wait(15000, function()
    local client = vim.lsp.get_clients({ bufnr = buf, name = 'roslyn' })[1]
    if client and client.initialized and not pending and not found then
      pending = true
      client:request('textDocument/definition', {
        textDocument = { uri = vim.uri_from_bufnr(buf) },
        position = { line = row, character = 3 },
      }, function(_, result)
        pending = false
        if type(result) ~= 'table' then
          return
        end
        local locations = (result.uri or result.targetUri) and { result } or result
        found = vim.iter(locations):any(function(location)
          return (location.uri or location.targetUri) == vim.uri_from_fname(path)
        end)
      end, buf)
    end
    return found
  end, 100)
  assert(ready, 'Definition did not resolve to ' .. path)
end

local function run()
  local one, consumer_one = fixture('GameOne', 'Assembly-CSharp', true)
  local two, consumer_two = fixture('GameTwo', 'Feature', true)
  local plain, consumer_plain = fixture('Console', 'Console', false)
  local project = require('unity-roslyn.project')
  assert(project.for_file(consumer_one) == one and project.for_file(consumer_two) == two)
  assert(not project.for_file(consumer_plain) and not project.for_file(one .. '/Tools/Tool.cs'))
  assert(project.solution(one) == one .. '/GameOne.slnx')
  local missing = scratch .. '/NotGenerated'
  write(missing .. '/Assets/Empty.cs', 'class Empty {}')
  write(missing .. '/ProjectSettings/ProjectVersion.txt', 'm_EditorVersion: 6000.0.0f1')
  assert(not project.solution(missing))

  assert(vim.fn.filereadable(vim.env.ROSLYN_NVIM .. '/lsp/roslyn.lua') == 1, 'roslyn.nvim LSP config not found')
  vim.lsp.config('roslyn', {
    cmd = { executable, '--stdio', '--daemon-mode', '--logLevel', 'Warning', '--extensionLogDirectory', scratch },
    cmd_env = { ROSLYN_LANGUAGE_SERVER_DAEMON_KEEPALIVE = '0' },
  })
  vim.cmd.runtime('plugin/roslyn.lua')
  require('unity-roslyn').setup()

  print('Checking existing definitions and workspace isolation')
  local b1, b2, b3 = open(consumer_one), open(consumer_two), open(consumer_plain)
  definition(b1, 1, one .. '/Assets/Game/Anchor.cs')
  definition(b2, 1, two .. '/Assets/Game/Anchor.cs')
  definition(b3, 1, plain .. '/Anchor.cs')
  assert(#spawned == 3, 'Expected three workspace clients')
  local env_key = 'CustomAfterMicrosoftCommonTargets'
  local first, second = spawned[1].env[env_key], spawned[2].env[env_key]
  assert(first and second and first ~= second and not spawned[3].env[env_key])
  assert(
    not vim.tbl_contains(spawned[1].cmd, '--daemon-mode') and not vim.tbl_contains(spawned[2].cmd, '--daemon-mode')
  )
  assert(vim.tbl_contains(spawned[3].cmd, '--daemon-mode'))

  print('Checking live script discovery')
  local late_one = one .. '/Assets/Game/Late.cs'
  local late_two = two .. '/Assets/Game/Late.cs'
  write(late_one, 'class Late {}')
  write(late_two, 'class Late {}')
  definition(b1, 2, late_one)
  definition(b2, 2, late_two)
  assert(#spawned == 3, 'Creating a C# file should not restart Roslyn')

  print('Checking scoped assembly refresh')
  -- Move a script out of the current assembly by adding an assembly boundary.
  local nested = two .. '/Assets/Game/Nested'
  write(nested .. '/Nested.cs', 'class Nested {}')
  vim.cmd.edit(vim.fn.fnameescape(nested .. '/Nested.asmdef'))
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { '{"name":"AnotherAssembly"}' })
  vim.cmd.write()
  assert(
    vim.wait(5000, function()
      return #spawned == 4
    end, 50),
    'Expected a scoped reload after saving an asmdef'
  )
  assert(spawned[4].env[env_key] == second)
  definition(b2, 2, late_two)
  definition(b3, 1, plain .. '/Anchor.cs')
end

local ok, err = xpcall(run, debug.traceback)
for _, client in ipairs(vim.lsp.get_clients({ name = 'roslyn' })) do
  client:stop()
end
vim.wait(2000, function()
  return #vim.lsp.get_clients({ name = 'roslyn' }) == 0
end, 50)
vim.fn.delete(scratch, 'rf')
assert(ok, err)
print('Unity and .NET isolation, live script discovery, and scoped assembly refresh passed.')
