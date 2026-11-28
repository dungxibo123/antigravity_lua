-- Tracks code changes made by Antigravity across both currently-open buffers
-- and files that are opened later.

local uv = vim.uv or vim.loop
local config = require("antigravity.config")
local workspace = require("antigravity.workspace")
local windows = vim.fn.has("win32") == 1

local M = {}

local NS = vim.api.nvim_create_namespace("antigravity_tracker")
local AUGROUP = vim.api.nvim_create_augroup("AntigravityTracker", { clear = true })

---@class AntigravityTrackedFile
---@field path string Normalized absolute path
---@field baseline? string Original file content before Antigravity modified it (nil if newly created)
---@field existed_before boolean Whether file existed before Antigravity touched it
---@field current_text? string Latest known disk/buffer content
---@field status "modified"|"created"|"deleted"|"unchanged"
---@field added integer
---@field removed integer
---@field hunks table[]
---@field accepted boolean
---@field updated_at integer
---@field workspace? table Workspace used to verify this path
---@field written? table Verified disk and buffer state after the client's last write

---@type table<string, AntigravityTrackedFile>
M.files = {}

---@type integer
M.session_start_time = os.time()

---@type fun()[]
M._listeners = {}

---@type boolean
M._initialized = false

---@param path string
---@return string
function M.normalize_path(path)
  if not path or path == "" then
    return ""
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  local resolved = uv.fs_realpath(abs) or abs
  return windows and resolved:gsub("\\", "/") or resolved
end

local function same_time(a, b)
  return a.sec == b.sec and a.nsec == b.nsec
end

local function same_file(a, b)
  return a.dev == b.dev and a.ino == b.ino
end

local function same_stat(a, b)
  return a and b and same_file(a, b) and a.type == b.type and a.mode == b.mode and a.nlink == b.nlink
    and a.size == b.size and same_time(a.mtime, b.mtime) and same_time(a.ctime, b.ctime)
end

local function same_disk(a, b)
  return a.text == b.text and ((not a.stat and not b.stat) or same_stat(a.stat, b.stat))
end

-- An empty snapshot means the file is absent. An error must never stand in for it.
local function disk_snapshot(path, scope)
  if scope then
    local resolved, err = workspace.resolve(scope, path)
    if resolved ~= path then
      return nil, err or "The workspace file path changed"
    end
  end
  local stat, stat_err, code = uv.fs_lstat(path)
  if not stat then
    if code == "ENOENT" then
      return {}
    end
    return nil, stat_err
  end
  if stat.type ~= "file" or (scope and stat.nlink > 1) then
    return nil, "Expected a regular file"
  end

  local flags = (uv.constants.O_NOFOLLOW or 0) + (uv.constants.O_NONBLOCK or 0)
  local fd, open_err = uv.fs_open(path, flags, 0)
  if not fd then
    return nil, open_err
  end
  if not same_stat(stat, uv.fs_fstat(fd)) then
    uv.fs_close(fd)
    return nil, "The file changed while opening it"
  end
  local data, read_err = uv.fs_read(fd, stat.size, 0)
  local after = uv.fs_fstat(fd)
  uv.fs_close(fd)
  if data == nil then
    return nil, read_err
  end
  if #data ~= stat.size or not same_stat(stat, after) or not same_stat(stat, uv.fs_lstat(path)) then
    return nil, "The file changed while reading it"
  end
  if scope and workspace.resolve(scope, path) ~= path then
    return nil, "The workspace file path changed"
  end
  return { text = data, stat = after }
end

---@param path string
---@return string?
function M.read_disk(path)
  local disk = disk_snapshot(M.normalize_path(path))
  return disk and disk.text
end

local function check_disk(path, scope, expected)
  local current, err = disk_snapshot(path, scope)
  if current and expected and not same_disk(current, expected) then
    return nil, "Conflict: the file changed on disk"
  end
  return current, err
end

---Replace a file only after the full contents are staged and its version is rechecked.
function M.write_disk(path, content, scope, expected)
  local before, err = check_disk(path, scope, expected)
  if not before then
    return false, err
  end
  if before.stat and not uv.fs_access(path, "W") then
    return false, "The file is not writable"
  end
  local parent = vim.fn.fnamemodify(path, ":h")
  if vim.fn.isdirectory(parent) == 0 then
    local made, mkdir_err = pcall(vim.fn.mkdir, parent, "p")
    if not made then
      return false, mkdir_err
    end
  end
  if scope and workspace.resolve(scope, path) ~= path then
    return false, "The workspace file path changed"
  end

  local fd, tmp = uv.fs_mkstemp(parent .. "/.antigravity-XXXXXX")
  if not fd then
    return false, tmp
  end
  local written, write_err = uv.fs_write(fd, content, 0)
  local ready = written == #content
  if ready and before.stat then
    ready, write_err = uv.fs_fchmod(fd, before.stat.mode % 512)
  end
  if ready then
    ready, write_err = uv.fs_fsync(fd)
  end
  local staged = ready and uv.fs_fstat(fd)
  local closed, close_err = uv.fs_close(fd)
  if not staged or not closed then
    uv.fs_unlink(tmp)
    return false, write_err or close_err or "Could not stage the complete file"
  end

  local committed, commit_err
  local attempts = windows and 6 or 1
  for attempt = 1, attempts do
    -- shortcut: pathname APIs leave a race after revalidation, use handle-relative operations if a local sandbox is required.
    local current
    current, commit_err = check_disk(path, scope, before)
    if not current then
      break
    end
    local code
    if before.stat then
      committed, commit_err, code = uv.fs_rename(tmp, path)
    else
      committed, commit_err, code = uv.fs_link(tmp, path)
    end
    if committed or attempt == attempts or (code ~= "EPERM" and code ~= "EACCES" and code ~= "EBUSY") then
      break
    end
    uv.sleep(20 * 2 ^ (attempt - 1))
  end
  if not committed or not before.stat then
    uv.fs_unlink(tmp)
  end
  if not committed then
    return false, commit_err
  end

  local after = disk_snapshot(path, scope)
  if after and after.stat and after.text == content and same_file(staged, after.stat) then
    return true, nil, after
  end
  return true
end

local function open_buffers(path)
  local buffers = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" and M.normalize_path(name) == path then
        buffers[#buffers + 1] = bufnr
      end
    end
  end
  return buffers
end

---@param path string
---@return integer?
function M.find_open_buffer(path)
  return open_buffers(M.normalize_path(path))[1]
end

---@param bufnr integer
---@return string
function M.get_buffer_text(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local text = table.concat(lines, "\n")
  if vim.bo[bufnr].eol and text ~= "" then
    text = text .. "\n"
  end
  return text
end

---@param cb fun()
function M.on_change(cb)
  table.insert(M._listeners, cb)
end

function M._emit_change()
  for _, cb in ipairs(M._listeners) do
    pcall(cb)
  end
end

---@param text string
---@return string[]
local function split_lines(text)
  if not text or text == "" then
    return {}
  end
  local lines = vim.split(text, "\n", { plain = true })
  if #lines > 0 and lines[#lines] == "" then
    table.remove(lines, #lines)
  end
  return lines
end

---@param baseline string
---@param current string
---@return integer added, integer removed, table[] hunks
local function compute_diff_stats(baseline, current)
  if baseline == current then
    return 0, 0, {}
  end
  local ok, indices = pcall(vim.diff, baseline, current, {
    result_type = "indices",
    algorithm = "histogram",
  })
  if not ok or type(indices) ~= "table" then
    return 0, 0, {}
  end

  local added, removed = 0, 0
  local hunks = {}
  local old_lines = split_lines(baseline)
  local new_lines = split_lines(current)

  for _, hunk in ipairs(indices) do
    local start_a, count_a, start_b, count_b = hunk[1], hunk[2], hunk[3], hunk[4]
    removed = removed + count_a
    added = added + count_b

    local old_slice = {}
    if count_a > 0 then
      for i = start_a, start_a + count_a - 1 do
        table.insert(old_slice, old_lines[i] or "")
      end
    end
    local new_slice = {}
    if count_b > 0 then
      for i = start_b, start_b + count_b - 1 do
        table.insert(new_slice, new_lines[i] or "")
      end
    end

    table.insert(hunks, {
      start_a = start_a,
      count_a = count_a,
      start_b = start_b,
      count_b = count_b,
      old_lines = old_slice,
      new_lines = new_slice,
    })
  end

  return added, removed, hunks
end

---Attempt to read a git HEAD baseline for `path` if inside a git repo.
---@param path string
---@return string?
local function try_git_baseline(path)
  if not config.options.tracker.git_baseline then
    return nil
  end
  local dir = vim.fn.fnamemodify(path, ":h")
  local root_res = vim.system({ "git", "-C", dir, "rev-parse", "--show-toplevel" }, { text = true }):wait()
  if root_res.code ~= 0 then
    return nil
  end
  local root = vim.trim(root_res.stdout or "")
  if root == "" then
    return nil
  end
  local rel = path
  if path:sub(1, #root + 1) == root .. "/" then
    rel = path:sub(#root + 2)
  end
  local show_res = vim.system({ "git", "-C", root, "show", "HEAD:" .. rel }, { text = true }):wait()
  if show_res.code == 0 then
    return show_res.stdout or ""
  end
  return nil
end

local function capture_baseline(path, baseline, scope)
  local entry = {
    path = path,
    baseline = baseline or "",
    existed_before = baseline ~= nil,
    current_text = baseline,
    status = "unchanged",
    added = 0,
    removed = 0,
    hunks = {},
    accepted = false,
    updated_at = os.time(),
    workspace = scope,
  }
  M.files[path] = entry
  return entry
end

---Apply diff signs and virtual lines to an open buffer for a tracked file.
---@param bufnr integer
---@param entry AntigravityTrackedFile
function M.render_buffer_marks(bufnr, entry)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)

  if not config.options.tracker.enabled or not config.options.tracker.signs then
    return
  end
  if not entry or entry.accepted or entry.status == "unchanged" then
    return
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local show_virt = config.options.tracker.virtual_deleted_lines

  for _, h in ipairs(entry.hunks) do
    if h.count_b > 0 then
      local is_change = h.count_a > 0
      local sign_text = is_change and "~" or "+"
      local sign_hl = is_change and "AntigravitySignChange" or "AntigravitySignAdd"
      local line_hl = is_change and "AntigravityDiffChange" or "AntigravityDiffAdd"

      for i = 0, h.count_b - 1 do
        local lnum = h.start_b - 1 + i
        if lnum >= 0 and lnum < line_count then
          local opts = {
            sign_text = sign_text,
            sign_hl_group = sign_hl,
            line_hl_group = line_hl,
            priority = 20,
          }
          if i == 0 and is_change and show_virt and #h.old_lines > 0 then
            local virt = {}
            for _, old_l in ipairs(h.old_lines) do
              table.insert(virt, { { "- " .. old_l, "AntigravityDiffDeleteVirtual" } })
            end
            opts.virt_lines = virt
            opts.virt_lines_above = true
          end
          pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, lnum, 0, opts)
        end
      end
    elseif h.count_a > 0 then
      -- Pure deletion: attach virtual line / delete sign near start_b
      local lnum = math.max(0, math.min(line_count - 1, h.start_b > 0 and (h.start_b - 1) or 0))
      local opts = {
        sign_text = "-",
        sign_hl_group = "AntigravitySignDelete",
        priority = 20,
      }
      if show_virt and #h.old_lines > 0 then
        local virt = {}
        for _, old_l in ipairs(h.old_lines) do
          table.insert(virt, { { "- " .. old_l, "AntigravityDiffDeleteVirtual" } })
        end
        opts.virt_lines = virt
        opts.virt_lines_above = (h.start_b == 0)
      end
      pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, lnum, 0, opts)
    end
  end
end

---Recompute diff status for a tracked file against current disk/buffer state.
---@param path string
---@param opts? { buffer_ticks?: table, current_text?: string, disk?: table }
function M.refresh_file(path, opts)
  opts = opts or {}
  local norm = M.normalize_path(path)
  local entry = M.files[norm]
  if not entry then
    return
  end

  local disk = opts.disk or disk_snapshot(norm, entry.workspace)
  if not disk then
    return
  end
  local bufnr = M.find_open_buffer(norm)
  local tick = bufnr and opts.buffer_ticks and opts.buffer_ticks[bufnr]
  if tick and config.options.tracker.auto_reload and not vim.bo[bufnr].modified
      and vim.api.nvim_buf_get_changedtick(bufnr) == tick then
    pcall(vim.cmd, "silent! checktime " .. bufnr)
  end

  local current = disk.text
  if not opts.disk then
    if opts.current_text ~= nil then
      current = opts.current_text
    elseif bufnr and vim.bo[bufnr].modified then
      current = M.get_buffer_text(bufnr)
    end
  end

  entry.current_text = current or ""
  if current == nil then
    entry.status = entry.existed_before and "deleted" or "unchanged"
  elseif not entry.existed_before then
    entry.status = "created"
  else
    entry.status = current == entry.baseline and "unchanged" or "modified"
  end
  entry.added, entry.removed, entry.hunks = compute_diff_stats(entry.baseline or "", entry.current_text)

  entry.updated_at = os.time()

  if bufnr then
    M.render_buffer_marks(bufnr, entry)
  end
  M._emit_change()
end

local function file_state(scope, path)
  local disk, err = disk_snapshot(path, scope)
  if not disk then
    return nil, err
  end
  local buffers = {}
  for _, bufnr in ipairs(open_buffers(path)) do
    buffers[bufnr] = vim.api.nvim_buf_get_changedtick(bufnr)
  end
  return { disk = disk, buffers = buffers }
end

local function remember(scope, path, state)
  if scope.observations[path] == nil then
    scope.observations[path] = state and { initial = state.disk, expected = state } or false
  end
  return scope.observations[path]
end

function M.read_agent_file(scope, path)
  local current, err = file_state(scope, path)
  if not current then
    return nil, err
  end
  remember(scope, path, current)
  local buffer_text
  for bufnr in pairs(current.buffers) do
    if vim.bo[bufnr].modified then
      local text = M.get_buffer_text(bufnr)
      if buffer_text and buffer_text ~= text then
        return nil, "Conflict: open buffers have different unsaved contents"
      end
      buffer_text = text
    end
  end
  local bufnr = next(current.buffers)
  return buffer_text or current.disk.text or (bufnr and M.get_buffer_text(bufnr))
end

local function buffer_conflict(buffers, expected)
  for bufnr, tick in pairs(buffers) do
    if vim.bo[bufnr].modified then
      return "Conflict: the file has unsaved buffer changes"
    end
    if expected and expected[bufnr] and expected[bufnr] ~= tick then
      return "Conflict: the buffer changed since it was observed"
    end
  end
end

local function sync_buffers(scope, path, buffers, deleted)
  for bufnr, tick in pairs(buffers) do
    if vim.api.nvim_buf_is_loaded(bufnr) and not vim.bo[bufnr].modified
        and vim.api.nvim_buf_get_changedtick(bufnr) == tick
        and workspace.resolve(scope, vim.api.nvim_buf_get_name(bufnr)) == path then
      local ok, err
      if deleted then
        ok, err = pcall(vim.api.nvim_buf_delete, bufnr, {})
      else
        ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
          local view = vim.fn.winsaveview()
          vim.cmd("silent noautocmd keepalt keepjumps edit")
          vim.fn.winrestview(view)
        end)
        if ok then
          buffers[bufnr] = vim.api.nvim_buf_get_changedtick(bufnr)
        end
      end
      if not ok then
        vim.notify("Antigravity: disk updated, but could not refresh the buffer: " .. tostring(err), vim.log.levels.WARN)
      end
    end
  end
end

---Called when Antigravity writes a file via ACP `fs/write_text_file`.
function M.apply_agent_write(scope, path, content)
  local current, err = file_state(scope, path)
  if not current then
    return false, err
  end
  local observed = remember(scope, path, current)
  if not observed then
    return false, "Conflict: the original file version could not be read"
  end
  local conflict = buffer_conflict(current.buffers, observed.expected.buffers)
  if conflict then
    return false, conflict
  end
  if not same_disk(current.disk, observed.expected.disk) then
    return false, "Conflict: the file changed on disk"
  end
  if current.disk.text == content then
    return true
  end

  local ok, write_err, after = M.write_disk(path, content, scope, current.disk)
  if not ok then
    return false, write_err
  end
  if not after then
    vim.notify("Antigravity: the file changed immediately after writing. Automatic revert is unavailable.", vim.log.levels.WARN)
    return true
  end

  sync_buffers(scope, path, current.buffers)
  observed.expected = { disk = after, buffers = current.buffers }
  if config.options.tracker.enabled then
    local entry = M.files[path]
    if not entry or entry.accepted or not entry.written or not same_disk(entry.written.disk, current.disk) then
      entry = capture_baseline(path, current.disk.text, scope)
    end
    entry.written = observed.expected
    M.refresh_file(path, { disk = after })
  end
  return true
end

---Record a file path observed in an ACP `tool_call` or `tool_call_update` event.
function M.observe_agent_path(scope, path, opts)
  local previous = scope.observations[path]
  local observed = previous
  if observed == nil then
    observed = remember(scope, path, file_state(scope, path))
  end
  if not observed or not config.options.tracker.enabled then
    return
  end
  local entry = M.files[path]
  if not entry then
    local baseline = observed.initial.text
    if previous == nil and opts.is_completed and type(opts.old_text) == "string" then
      baseline = opts.old_text
    end
    entry = capture_baseline(path, baseline, scope)
  end
  if opts.is_completed then
    local disk = disk_snapshot(path, scope)
    if disk then
      M.refresh_file(path, { disk = disk, buffer_ticks = observed.expected.buffers })
    end
  end
end

---Capture disk and editor versions even when visual change tracking is disabled.
function M.begin_turn(scope)
  workspace.reset_observations(scope)
  local function watch(name)
    local path = workspace.resolve(scope, name, true)
    if path and scope.observations[path] == nil then
      local disk = disk_snapshot(path, scope)
      remember(scope, path, disk and { disk = disk, buffers = {} })
    end
    return path and scope.observations[path]
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      local observed = watch(vim.api.nvim_buf_get_name(bufnr))
      if observed then
        observed.expected.buffers[bufnr] = vim.api.nvim_buf_get_changedtick(bufnr)
      end
    end
  end
  for path in pairs(M.files) do
    watch(path)
  end
end

---Refresh the display from disk without advancing the trusted write versions.
function M.end_turn(scope)
  if not config.options.tracker.enabled then
    return
  end
  for path, observed in pairs(scope.observations) do
    local disk = observed and disk_snapshot(path, scope)
    if disk then
      local entry = M.files[path]
      if disk.text ~= observed.initial.text and (not entry or entry.accepted) then
        entry = capture_baseline(path, observed.initial.text, scope)
      end
      if entry then
        M.refresh_file(path, { disk = disk, buffer_ticks = observed.expected.buffers })
      end
    end
  end
end

---Handle a file being opened or entered in Neovim (`BufReadPost` / `BufEnter`).
---Ensures files that were modified while closed (or modified externally after session start)
---immediately display Antigravity diff signs and are tracked!
---@param bufnr integer
function M.on_buffer_open(bufnr)
  if not config.options.tracker.enabled then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return
  end
  local norm = M.normalize_path(name)
  local entry = M.files[norm]

  if entry then
    M.refresh_file(norm)
    return
  end

  if not config.options.tracker.track_new_files then
    return
  end

  -- If the file was modified on disk after this Antigravity session started,
  -- try recovering a git baseline so even shell-edited files get tracked when opened!
  local stat = uv.fs_stat(norm)
  if stat and stat.mtime and stat.mtime.sec >= M.session_start_time then
    local git_base = try_git_baseline(norm)
    if git_base ~= nil then
      local current = M.get_buffer_text(bufnr)
      if current ~= git_base then
        capture_baseline(norm, git_base)
        M.refresh_file(norm, { current_text = current })
      end
    end
  end
end

---Return sorted list of changed tracked files.
---@param include_accepted? boolean
---@return AntigravityTrackedFile[]
function M.get_changes(include_accepted)
  local out = {}
  for _, entry in pairs(M.files) do
    if entry.status ~= "unchanged" and (include_accepted or not entry.accepted) then
      table.insert(out, entry)
    end
  end
  table.sort(out, function(a, b)
    if a.updated_at ~= b.updated_at then
      return a.updated_at > b.updated_at
    end
    return a.path < b.path
  end)
  return out
end

---Accept changes for one file (or all files if path is nil), clearing signs.
---@param path? string
function M.accept(path)
  if path then
    local norm = M.normalize_path(path)
    local entry = M.files[norm]
    if entry then
      entry.accepted = true
      local bufnr = M.find_open_buffer(norm)
      if bufnr then
        vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
      end
    end
  else
    for norm, entry in pairs(M.files) do
      entry.accepted = true
      local bufnr = M.find_open_buffer(norm)
      if bufnr then
        vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
      end
    end
  end
  M._emit_change()
end

---Revert a tracked file back to its pre-Antigravity baseline.
---@param path string
---@return boolean ok, string? err
function M.revert(path)
  local absolute = vim.fn.fnamemodify(path, ":p")
  if windows then
    absolute = absolute:gsub("\\", "/")
  end
  local entry = M.files[absolute] or M.files[M.normalize_path(path)]
  if not entry then
    return false, "No baseline recorded for " .. path
  end
  if not entry.written then
    return false, "No verified Antigravity write to revert for " .. path
  end

  local norm = entry.path
  local current, err = file_state(entry.workspace, norm)
  if not current then
    return false, err
  end
  local conflict = buffer_conflict(current.buffers, entry.written.buffers)
  if conflict then
    return false, conflict
  end
  if not same_disk(current.disk, entry.written.disk) then
    return false, "Conflict: the file changed on disk since Antigravity wrote it"
  end

  if entry.existed_before then
    local ok, write_err, after = M.write_disk(norm, entry.baseline, entry.workspace, current.disk)
    if not ok then
      return false, write_err
    end
    if after then
      sync_buffers(entry.workspace, norm, current.buffers)
    else
      vim.notify("Antigravity: the file changed again immediately after reverting.", vim.log.levels.WARN)
    end
  else
    local ok, unlink_err = uv.fs_unlink(norm)
    if not ok then
      return false, unlink_err
    end
    sync_buffers(entry.workspace, norm, current.buffers, true)
  end

  for bufnr in pairs(current.buffers) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
    end
  end
  M.files[norm] = nil
  M._emit_change()
  return true
end

---Jump to the next or previous Antigravity change hunk in the current buffer.
---@param direction "next"|"prev"
function M.jump_hunk(direction)
  local bufnr = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return
  end
  local entry = M.files[M.normalize_path(name)]
  if not entry or #entry.hunks == 0 then
    vim.notify("Antigravity: no tracked changes in current buffer", vim.log.levels.INFO)
    return
  end

  local cur_line = vim.api.nvim_win_get_cursor(0)[1]
  local targets = {}
  for _, h in ipairs(entry.hunks) do
    table.insert(targets, math.max(1, h.start_b))
  end

  if direction == "next" then
    for _, line in ipairs(targets) do
      if line > cur_line then
        vim.api.nvim_win_set_cursor(0, { line, 0 })
        return
      end
    end
    vim.api.nvim_win_set_cursor(0, { targets[1], 0 })
  else
    for i = #targets, 1, -1 do
      if targets[i] < cur_line then
        vim.api.nvim_win_set_cursor(0, { targets[i], 0 })
        return
      end
    end
    vim.api.nvim_win_set_cursor(0, { targets[#targets], 0 })
  end
end

---Set up autocmds for tracking open and newly opened files.
function M.setup()
  if M._initialized then
    return
  end
  M._initialized = true
  M.session_start_time = os.time()

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufEnter", "FocusGained" }, {
    group = AUGROUP,
    callback = function(ev)
      M.on_buffer_open(ev.buf)
    end,
  })
end

return M
