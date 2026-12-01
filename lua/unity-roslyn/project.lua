local M = {}

local function is_directory(path)
  local stat = vim.uv.fs_stat(path)
  return stat and stat.type == 'directory'
end

function M.is_unity_root(root)
  return root ~= nil
    and is_directory(vim.fs.joinpath(root, 'Assets'))
    and vim.fn.filereadable(vim.fs.joinpath(root, 'ProjectSettings', 'ProjectVersion.txt')) == 1
end

function M.for_file(path)
  if path == '' or path:find('://', 1, true) then
    return nil
  end
  path = vim.fs.normalize(path)
  for dir in vim.fs.parents(path) do
    -- Reject build tools and other .NET sources living alongside Assets in a Unity checkout.
    local folder = path:sub(#dir + 2):match('^([^/]+)/')
    if (folder == 'Assets' or folder == 'Packages') and M.is_unity_root(dir) then
      return vim.fs.normalize(vim.uv.fs_realpath(dir) or dir)
    end
  end
end

local function stem(path)
  return vim.fs.basename(path):gsub('%.slnx?$', '')
end

function M.solution(root, select_solution)
  local files, has_project = {}, false
  for filename, kind in vim.fs.dir(root) do
    if kind == 'file' or (kind == 'link' and vim.fn.filereadable(vim.fs.joinpath(root, filename)) == 1) then
      if vim.endswith(filename, '.csproj') then
        has_project = true
      elseif filename:match('%.slnx?$') then
        files[#files + 1] = vim.fs.joinpath(root, filename)
      end
    end
  end
  if not has_project or #files == 0 then
    return nil,
      'Unity solution or C# projects are missing. Generate project files in Unity, then run :UnityRoslynRefresh.'
  end
  table.sort(files, function(a, b)
    if stem(a) == stem(b) then
      return vim.endswith(a, '.slnx') and not vim.endswith(b, '.slnx')
    end
    return stem(a) < stem(b)
  end)
  if select_solution then
    local chosen = select_solution(root, vim.deepcopy(files))
    if chosen then
      if vim.tbl_contains(files, chosen) then
        return chosen
      end
      return nil, 'select_solution must return one of the discovered solution paths.'
    end
  end
  local name = vim.fs.basename(root)
  for _, path in ipairs(files) do
    if stem(path) == name then
      return path
    end
  end
  if stem(files[1]) == stem(files[#files]) then
    return files[1]
  end
  return nil,
    'Multiple Unity solutions found. Set select_solution or remove stale generated solutions, then run :UnityRoslynRefresh.'
end

return M
