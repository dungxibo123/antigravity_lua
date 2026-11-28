-- Resolve agent-supplied paths against the directory chosen by the client.

local uv = vim.uv or vim.loop
local windows = vim.fn.has("win32") == 1
local M = {}

local function slashes(path)
  return windows and path:gsub("\\", "/") or path
end

local function realpath(path)
  local real = uv.fs_realpath(path)
  return real and slashes(real)
end

local function prefix(dir)
  return dir:sub(-1) == "/" and dir or dir .. "/"
end

local function child_of(root, path)
  local base = prefix(root)
  return path:sub(1, #base) == base
end

local function relative_to(root, path)
  local base = prefix(root)
  local start = path:sub(1, #base)
  if start == base or (windows and start:lower() == base:lower() and realpath(start) == realpath(root)) then
    return path:sub(#base + 1)
  end
end

function M.open(cwd)
  local root = realpath(cwd)
  local stat = root and uv.fs_stat(root)
  if not stat or stat.type ~= "directory" then
    return nil, "Cannot resolve the Antigravity workspace directory"
  end
  local scope = { root = root, cwd = slashes(cwd), dev = stat.dev, ino = stat.ino }
  M.reset_observations(scope)
  return scope
end

function M.reset_observations(scope)
  scope.observations = {}
  scope.resolved_paths = {}
end

local function valid_component(part)
  if part == ".." then
    return false
  end
  if not windows then
    return true
  end
  if part:find('[%c<>:"|?*]') or part:find("[. ]$") then
    return false
  end
  local stem = part:upper():match("^[^.]*"):gsub(" +$", "")
  local digit = stem:sub(4)
  local numbered_device = (stem:sub(1, 3) == "COM" or stem:sub(1, 3) == "LPT")
    and (digit:match("^%d$") or digit == "¹" or digit == "²" or digit == "³")
  return stem ~= "CON" and stem ~= "PRN" and stem ~= "AUX" and stem ~= "NUL"
    and stem ~= "CONIN$" and stem ~= "CONOUT$" and not numbered_device
end

function M.resolve(workspace, path, remember)
  if type(path) ~= "string" or path == "" or path:find("%z") then
    return nil, "Expected a non-empty workspace file path"
  end
  path = slashes(path)
  if path:sub(-1) == "/" or path:sub(-2) == "/." then
    return nil, "Expected a workspace file path"
  end

  local root = workspace.root
  local stat = uv.fs_lstat(root)
  if not stat or stat.type ~= "directory" or stat.dev ~= workspace.dev or stat.ino ~= workspace.ino
      or realpath(root) ~= root then
    return nil, "The workspace directory has changed"
  end

  if path:sub(1, 1) == "/" or (windows and path:match("^%a:")) then
    local relative = relative_to(root, path)
    if not relative and workspace.cwd ~= root and realpath(workspace.cwd) == root then
      relative = relative_to(workspace.cwd, path)
    end
    if not relative then
      return nil, "Path is outside the session workspace"
    end
    path = relative
  end

  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part ~= "." then
      if not valid_component(part) then
        return nil, "Invalid workspace path component"
      end
      parts[#parts + 1] = part
    end
  end
  if #parts == 0 then
    return nil, "Expected a workspace file path"
  end

  local current, missing = root, false
  for i, part in ipairs(parts) do
    local next_path = prefix(current) .. part
    if not missing then
      local entry, err, code = uv.fs_lstat(next_path)
      if entry then
        next_path = realpath(next_path)
        if not next_path or (next_path ~= root and not child_of(root, next_path)) then
          return nil, "Path resolves outside the workspace or to a broken link"
        end
        local target = uv.fs_lstat(next_path)
        local expected_type = i == #parts and "file" or "directory"
        if not target or target.type ~= expected_type or (expected_type == "file" and target.nlink > 1) then
          return nil, "Expected a regular workspace file or directory"
        end
      elseif code == "ENOENT" then
        missing = true
      else
        return nil, err
      end
    end
    current = next_path
  end
  if remember then
    local key = table.concat(parts, "/")
    local previous = workspace.resolved_paths[key]
    if previous and previous ~= current then
      return nil, "Conflict: the workspace path resolves to a different file"
    end
    workspace.resolved_paths[key] = current
  end
  return current
end

return M
