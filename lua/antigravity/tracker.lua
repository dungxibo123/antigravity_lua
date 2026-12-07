-- Tracks code changes made by Antigravity across both currently-open buffers
-- and files that are opened later.

local uv = vim.uv or vim.loop
local config = require("antigravity.config")

local M = {}

local NS = vim.api.nvim_create_namespace("antigravity_tracker")
local AUGROUP = vim.api.nvim_create_augroup("AntigravityTracker", { clear = true })

---@class AntigravityTrackedFile
---@field path string Normalized absolute path
---@field baseline? string Original file content before Antigravity modified it (nil if newly created)
---@field baseline_known boolean Whether baseline was captured (false if unknown)
---@field existed_before boolean Whether file existed before Antigravity touched it
---@field current_text? string Latest known disk/buffer content
---@field status "modified"|"created"|"deleted"|"unchanged"
---@field added integer
---@field removed integer
---@field hunks table[]
---@field touched_by_agent boolean
---@field accepted boolean
---@field updated_at integer

---@type table<string, AntigravityTrackedFile>
M.files = {}

---@type integer
M.session_start_time = os.time()

---True once a real ACP session has actually been opened in this Neovim instance.
---@type boolean
M._session_active = false

---True once the agent has performed a write/execute during this Neovim instance.
---Gates the git-baseline heuristic so the user's own uncommitted work is never
---attributed to Antigravity when the agent never wrote anything.
---@type boolean
M._agent_writes_seen = false

---True if the current turn has run a write/execute-kind tool call.
---@type boolean
M._turn_had_write_tool = false

---True while an agent turn is in flight (begin_turn..end_turn).
---@type boolean
M._turn_active = false

---True while diff signs / line highlights should be visible in code buffers.
---Only active while the Antigravity chat window is open in this Neovim
---instance, so manual coding is never visually disturbed when it is closed.
---The tracked change data itself is unaffected by this flag.
---@type boolean
M._highlights_active = false

---Paths the USER saved (`:w`) during the current turn; never attributed to the agent.
---@type table<string, boolean>
M._user_written_in_turn = {}

---ACP tool-call kinds that may modify files on disk.
local WRITE_TOOL_KINDS = { edit = true, write = true, execute = true, multi_edit = true }

---@type table<string, { text: string, mtime: integer }>
M._pre_turn_snapshots = {}

---@type string[]
M._self_written_paths = {}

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
  local real = uv.fs_realpath(abs)
  return real or abs
end

---@param path string
---@return string?
function M.read_disk(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return nil
  end
  local data = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  return data
end

---@param path string
---@param content string
---@return boolean, string?
function M.write_disk(path, content)
  local parent = vim.fn.fnamemodify(path, ":h")
  if parent ~= "" and vim.fn.isdirectory(parent) == 0 then
    vim.fn.mkdir(parent, "p")
  end
  local fd, err = uv.fs_open(path, "w", 438)
  if not fd then
    return false, err
  end
  local ok, werr = uv.fs_write(fd, content, 0)
  uv.fs_close(fd)
  if not ok then
    return false, werr
  end
  return true
end

---@param path string
---@return integer?
function M.find_open_buffer(path)
  local target = M.normalize_path(path)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" and M.normalize_path(name) == target then
        return bufnr
      end
    end
  end
  return nil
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

---Ensure a baseline snapshot is recorded for `path` BEFORE modification if possible.
---@param path string
---@param explicit_before? string
function M.capture_baseline(path, explicit_before)
  if not config.options.tracker.enabled then
    return
  end
  local norm = M.normalize_path(path)
  if norm == "" then
    return
  end

  local existing = M.files[norm]
  if existing and existing.baseline_known and not existing.accepted then
    return
  end

  local baseline = explicit_before
  local existed = false

  if baseline ~= nil then
    existed = true
  else
    -- The open buffer's current text is the true pre-agent state: the agent
    -- reads through fs/read_text_file, which serves the buffer (unsaved edits
    -- included), so any write it makes is based on exactly this content.
    -- The disk (and any pre-turn snapshot) may be stale behind the user's
    -- unsaved edits.
    local bufnr = M.find_open_buffer(norm)
    if bufnr then
      baseline = M.get_buffer_text(bufnr)
      existed = true
    else
      local disk = M.read_disk(norm)
      if disk ~= nil then
        baseline = disk
        existed = true
      else
        baseline = ""
        existed = false
      end
    end
  end

  M.files[norm] = {
    path = norm,
    baseline = baseline,
    baseline_known = true,
    existed_before = existed,
    current_text = baseline,
    status = "unchanged",
    added = 0,
    removed = 0,
    hunks = {},
    touched_by_agent = false,
    accepted = false,
    updated_at = os.time(),
  }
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
  -- Show line highlights / signs only while an Antigravity session/chat is
  -- open in this Neovim instance.
  if not M._highlights_active then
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
---@param opts? { reload_buffer?: boolean, current_text?: string }
function M.refresh_file(path, opts)
  opts = opts or {}
  local norm = M.normalize_path(path)
  local entry = M.files[norm]
  if not entry then
    return
  end

  local bufnr = M.find_open_buffer(norm)
  if bufnr and opts.reload_buffer and config.options.tracker.auto_reload and not vim.bo[bufnr].modified then
    pcall(vim.cmd, "silent! checktime " .. bufnr)
  end

  local current = opts.current_text
  if current == nil then
    if bufnr and vim.bo[bufnr].modified then
      current = M.get_buffer_text(bufnr)
    else
      current = M.read_disk(norm)
    end
  end

  if current == nil then
    if entry.existed_before then
      entry.status = "deleted"
      entry.current_text = ""
      local added, removed, hunks = compute_diff_stats(entry.baseline or "", "")
      entry.added = added
      entry.removed = removed
      entry.hunks = hunks
    else
      entry.status = "unchanged"
      entry.added = 0
      entry.removed = 0
      entry.hunks = {}
    end
  else
    entry.current_text = current
    if not entry.existed_before then
      entry.status = current == "" and "unchanged" or "created"
    elseif current == (entry.baseline or "") then
      entry.status = "unchanged"
    else
      entry.status = "modified"
    end
    local added, removed, hunks = compute_diff_stats(entry.baseline or "", current)
    entry.added = added
    entry.removed = removed
    entry.hunks = hunks
  end

  entry.touched_by_agent = true
  entry.updated_at = os.time()

  if bufnr then
    M.render_buffer_marks(bufnr, entry)
  end
  M._emit_change()
end

---Called when Antigravity writes a file via ACP `fs/write_text_file`.
---@param path string
---@param content string
---@return boolean ok, string? err
function M.apply_agent_write(path, content)
  local norm = M.normalize_path(path)
  M._agent_writes_seen = true
  M._turn_had_write_tool = true
  M.capture_baseline(norm)

  local ok, err = M.write_disk(norm, content)
  if not ok then
    return false, err
  end

  -- If open in a buffer, update buffer contents cleanly
  local bufnr = M.find_open_buffer(norm)
  if bufnr then
    local lines = split_lines(content)
    if #lines == 0 then
      lines = { "" }
    end
    local view = nil
    local win = vim.fn.bufwinid(bufnr)
    if win ~= -1 then
      vim.api.nvim_win_call(win, function()
        view = vim.fn.winsaveview()
      end)
    end
    local was_modifiable = vim.bo[bufnr].modifiable
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].modifiable = was_modifiable
    if not vim.bo[bufnr].modified then
      pcall(vim.cmd, "silent! checktime " .. bufnr)
    elseif M.get_buffer_text(bufnr) == content then
      -- Buffer now matches disk exactly: just clear the modified flag.
      -- Running `:edit!` here would wipe the buffer's undo history and
      -- flash the window for no reason.
      vim.bo[bufnr].modified = false
    else
      -- Keep buffer synced cleanly with disk
      pcall(vim.api.nvim_buf_call, bufnr, function()
        vim.cmd("silent! edit!")
      end)
    end
    if win ~= -1 and view then
      vim.api.nvim_win_call(win, function()
        pcall(vim.fn.winrestview, view)
      end)
    end
  end

  M.refresh_file(norm, { current_text = content })
  return true
end

---Record a file path observed in an ACP `tool_call` or `tool_call_update` event.
---@param path string
---@param opts? { old_text?: string, new_text?: string, is_completed?: boolean, kind?: string }
function M.observe_agent_path(path, opts)
  if not config.options.tracker.enabled or not path or path == "" then
    return
  end
  opts = opts or {}
  local norm = M.normalize_path(path)
  if norm == "" then
    return
  end

  local is_write_tool = WRITE_TOOL_KINDS[opts.kind] == true
  if is_write_tool then
    M._agent_writes_seen = true
    M._turn_had_write_tool = true
  end

  if not M.files[norm] or not M.files[norm].baseline_known then
    M.capture_baseline(norm, opts.old_text)
  end

  if is_write_tool then
    -- Only tool calls that can modify files mark a path as agent-touched.
    -- Read/search/etc. tool calls must NOT create tracked changes.
    M.files[norm].touched_by_agent = true
    if opts.is_completed or opts.new_text ~= nil then
      M.refresh_file(norm, {
        reload_buffer = true,
        current_text = opts.new_text,
      })
    end
  elseif opts.new_text ~= nil then
    -- An explicit diff payload is a modification report even without a kind
    M.files[norm].touched_by_agent = true
    M.refresh_file(norm, {
      reload_buffer = true,
      current_text = opts.new_text,
    })
  end
end

---Snapshot all currently loaded buffers and tracked paths before an agent turn begins.
function M.begin_turn()
  if not config.options.tracker.enabled then
    return
  end
  M._turn_active = true
  M._turn_had_write_tool = false
  M._user_written_in_turn = {}
  M._pre_turn_snapshots = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" then
        local norm = M.normalize_path(name)
        local disk = M.read_disk(norm)
        local stat = uv.fs_stat(norm)
        M._pre_turn_snapshots[norm] = {
          text = disk or M.get_buffer_text(bufnr),
          mtime = stat and stat.mtime and stat.mtime.sec or 0,
        }
      end
    end
  end
end

---Check all pre-turn open buffers and all agent-touched files after a turn ends.
function M.end_turn()
  if not config.options.tracker.enabled then
    return
  end

  -- Only attribute disk changes to the agent when the agent actually wrote
  -- something this turn. A read-only turn must not turn the user's own
  -- mid-turn saves into "Antigravity changes", and paths the user saved
  -- (`:w`) are never the agent's doing.
  if M._turn_had_write_tool then
    for norm, snap in pairs(M._pre_turn_snapshots) do
      if not M._user_written_in_turn[norm] then
        local disk = M.read_disk(norm)
        if disk ~= nil and disk ~= snap.text then
          M.capture_baseline(norm, snap.text)
          M.refresh_file(norm, { reload_buffer = true, current_text = disk })
        elseif disk == nil and snap.text ~= "" then
          M.capture_baseline(norm, snap.text)
          M.refresh_file(norm, { reload_buffer = false })
        end
      end
    end
  end

  -- Refresh all files touched by the agent's write tool calls (including unopened ones)
  for norm, entry in pairs(M.files) do
    if entry.touched_by_agent then
      M.refresh_file(norm, { reload_buffer = true })
    end
  end

  M._turn_active = false
  M._turn_had_write_tool = false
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
    M.refresh_file(norm, { reload_buffer = false })
    return
  end

  if not config.options.tracker.track_new_files then
    return
  end

  -- Heuristic: if a real session was opened AND the agent has written files
  -- in this instance, a file modified on disk after the session started may
  -- be an agent edit made while this buffer was closed — recover a git
  -- baseline so it gets diff signs when opened. Never fires for the user's
  -- own uncommitted work when no session was opened or the agent never wrote.
  local stat = uv.fs_stat(norm)
  if M._session_active
    and M._agent_writes_seen
    and stat and stat.mtime and stat.mtime.sec >= M.session_start_time then
    local git_base = try_git_baseline(norm)
    if git_base ~= nil then
      local current = M.get_buffer_text(bufnr)
      if current ~= git_base then
        M.files[norm] = {
          path = norm,
          baseline = git_base,
          baseline_known = true,
          existed_before = true,
          current_text = current,
          status = "modified",
          added = 0,
          removed = 0,
          hunks = {},
          touched_by_agent = true,
          accepted = false,
          updated_at = os.time(),
        }
        M.refresh_file(norm, { reload_buffer = false, current_text = current })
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
  local norm = M.normalize_path(path)
  local entry = M.files[norm]
  if not entry or not entry.baseline_known then
    return false, "No baseline recorded for " .. path
  end

  if not entry.existed_before then
    -- Delete newly created file
    local bufnr = M.find_open_buffer(norm)
    if bufnr then
      vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
      pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    end
    uv.fs_unlink(norm)
    M.files[norm] = nil
    M._emit_change()
    return true
  end

  local ok, err = M.write_disk(norm, entry.baseline or "")
  if not ok then
    return false, err
  end

  local bufnr = M.find_open_buffer(norm)
  if bufnr then
    vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
    pcall(vim.api.nvim_buf_call, bufnr, function()
      vim.cmd("silent! edit!")
    end)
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

---Called once a real ACP session has been opened (`session/new` or `session/load`).
function M.mark_session_active()
  M._session_active = true
  M.session_start_time = os.time()
end

---Toggle visibility of diff signs / line highlights in code buffers.
---Called by the chat UI when its window opens/closes. When turning off,
---all tracked buffers are cleared; when turning on, marks are re-rendered
---for every tracked file that has an open buffer.
---@param active boolean
function M.set_highlights_active(active)
  active = active and true or false
  if active == M._highlights_active then
    return
  end
  M._highlights_active = active
  for norm, entry in pairs(M.files) do
    local bufnr = M.find_open_buffer(norm)
    if bufnr then
      if active then
        M.render_buffer_marks(bufnr, entry)
      else
        vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
      end
    end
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

  -- Record files the USER saves while an agent turn is in flight so end_turn
  -- does not attribute them to the agent. (Agent writes go through
  -- write_disk and never fire BufWritePost.)
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = AUGROUP,
    callback = function(ev)
      if M._turn_active then
        local norm = M.normalize_path(ev.name)
        if norm ~= "" then
          M._user_written_in_turn[norm] = true
        end
      end
    end,
  })
end

return M
