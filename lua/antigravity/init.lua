-- Public entrypoint for antigravity.nvim

local config = require("antigravity.config")
local session = require("antigravity.session")
local context = require("antigravity.context")
local tracker = require("antigravity.tracker")
local highlights = require("antigravity.ui.highlights")
local chat = require("antigravity.ui.chat")
local picker = require("antigravity.ui.picker")
local diff_ui = require("antigravity.ui.diff")

local M = {}

M._setup_done = false

---@param opts? table
function M.setup(opts)
  config.setup(opts)
  highlights.setup()
  local hl_group = vim.api.nvim_create_augroup("AntigravityHighlights", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = hl_group,
    callback = function()
      highlights.setup()
    end,
  })
  tracker.setup()
  M._register_keymaps()
  M._setup_done = true
end

function M._register_keymaps()
  local km = config.options.keymaps or {}
  local map = function(mode, lhs, rhs, desc)
    if lhs and lhs ~= false and lhs ~= "" then
      vim.keymap.set(mode, lhs, rhs, { silent = true, desc = "Antigravity: " .. desc })
    end
  end

  map("n", km.toggle, function() M.toggle() end, "Toggle side chat")
  map("n", km.ask, function() M.ask() end, "Ask Antigravity")
  map("v", km.ask, function() M.ask_visual() end, "Ask Antigravity about selection")
  map({ "n", "v" }, km.inline, function() M.inline() end, "Inline edit request")
  map("n", km.fix, function() M.fix() end, "Fix LSP diagnostics")
  map("n", km.model, function() M.select_model() end, "Select model")
  map("n", km.mode, function() M.select_mode() end, "Select mode")
  map("n", km.changes, function() M.changes() end, "View tracked changes")
  map("n", km.diff, function() M.diff() end, "Diff current/changed file")
  map("n", km.sessions, function() M.sessions() end, "Browse sessions")
  map("n", km.next_change, function() tracker.jump_hunk("next") end, "Next Antigravity change")
  map("n", km.prev_change, function() tracker.jump_hunk("prev") end, "Previous Antigravity change")
end

---@param opts? string|{ focus?: "input"|"transcript", position?: string }
function M.toggle(opts)
  chat.toggle(type(opts) == "string" and { position = opts } or opts)
end

---@param opts? string|{ focus?: "input"|"transcript", position?: string }
function M.open(opts)
  chat.open(type(opts) == "string" and { position = opts } or opts)
end

function M.close()
  chat.close()
end

---Ask Antigravity a question (prompts via vim.ui.input if `prompt` is omitted).
---@param prompt? string
---@param opts? { range?: integer[], selection?: table, extra_files?: string[] }
function M.ask(prompt, opts)
  opts = opts or {}
  chat._capture_origin()

  local sel = opts.selection
  if not sel and opts.range and opts.range[1] and opts.range[2] then
    sel = context.get_range_context(0, opts.range[1], opts.range[2])
  end

  if prompt and vim.trim(prompt) ~= "" then
    chat.send(prompt, { selection = sel, extra_files = opts.extra_files })
    return
  end

  vim.ui.input({ prompt = "Ask Antigravity: " }, function(input)
    if input and vim.trim(input) ~= "" then
      chat.send(input, { selection = sel, extra_files = opts.extra_files })
    end
  end)
end

---Capture visual selection and prompt Antigravity.
function M.ask_visual()
  local vstart = vim.fn.line("v")
  local vend = vim.fn.line(".")
  local bufnr = vim.api.nvim_get_current_buf()
  local sel = context.get_range_context(bufnr, vstart, vend)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
  M.ask(nil, { selection = sel })
end

---Request an inline code modification on the current file / visual selection.
---@param instruction? string
---@param opts? { range?: integer[] }
function M.inline(instruction, opts)
  opts = opts or {}
  chat._capture_origin()

  local bufnr = vim.api.nvim_get_current_buf()
  local mode = vim.fn.mode()
  local l1, l2
  if opts.range and opts.range[1] and opts.range[2] then
    l1, l2 = opts.range[1], opts.range[2]
  elseif mode:match("[vV\22]") then
    l1, l2 = vim.fn.line("v"), vim.fn.line(".")
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
  else
    l1 = vim.api.nvim_win_get_cursor(0)[1]
    l2 = l1
  end

  local sel = context.get_range_context(bufnr, l1, l2)
  local function dispatch(text)
    if not text or vim.trim(text) == "" then
      return
    end
    local target = sel and string.format("%s (lines %d-%d)", sel.relpath, sel.start_line, sel.end_line)
      or vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":.")
    local full_prompt = string.format(
      "Edit `%s` directly on disk to fulfill this instruction, keeping surrounding code intact:\n%s",
      target,
      text
    )
    chat.send(full_prompt, { selection = sel, open_chat = true })
  end

  if instruction and vim.trim(instruction) ~= "" then
    dispatch(instruction)
  else
    vim.ui.input({ prompt = "Antigravity Inline Edit: " }, dispatch)
  end
end

---Send current buffer's LSP diagnostics to Antigravity to diagnose and fix.
function M.fix()
  chat._capture_origin()
  local bufnr = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(bufnr)
  local rel = name ~= "" and vim.fn.fnamemodify(name, ":.") or "[current buffer]"
  local diags = context.format_diagnostics(bufnr)
  local prompt = string.format(
    "Fix the LSP diagnostics in `%s`:\n\n%s\n\n@file",
    rel,
    diags
  )
  chat.send(prompt, { open_chat = true })
end

function M.select_model()
  picker.pick_model(function()
    chat.update_winbar()
  end)
end

function M.select_mode()
  picker.pick_mode(function()
    chat.update_winbar()
  end)
end

---@param session_id? string
function M.sessions(session_id)
  if session_id and session_id ~= "" then
    chat.open({ focus = "transcript" })
    session.resume_session(session_id, function(err)
      if err then
        vim.notify("Antigravity: failed to resume session: " .. err, vim.log.levels.ERROR)
      else
        vim.notify("Antigravity: resumed session " .. session_id, vim.log.levels.INFO)
      end
    end)
    return
  end
  picker.pick_session()
end

---Continue the most recently updated saved session for this workspace.
function M.continue_session()
  chat.open({ focus = "transcript" })
  session.continue_latest(function(err, sid)
    if err then
      vim.notify("Antigravity: " .. err, vim.log.levels.ERROR)
    elseif sid then
      vim.notify("Antigravity: resumed session " .. sid, vim.log.levels.INFO)
    end
  end)
end

function M.changes()
  diff_ui.toggle()
end

---@param path? string
function M.diff(path)
  diff_ui.open_diff(path)
end

---@param path? string
function M.accept(path)
  tracker.accept(path)
  diff_ui.render()
end

---@param path? string
function M.revert(path)
  local target = path or vim.api.nvim_buf_get_name(0)
  if not target or target == "" then
    vim.notify("Antigravity: specify a file path to revert", vim.log.levels.WARN)
    return
  end
  local ok, err = tracker.revert(target)
  if not ok then
    vim.notify("Antigravity: revert failed: " .. tostring(err), vim.log.levels.ERROR)
  else
    vim.notify("Antigravity: reverted " .. vim.fn.fnamemodify(target, ":."), vim.log.levels.INFO)
  end
  diff_ui.render()
end

function M.cancel()
  session.cancel()
end

function M.new_session()
  chat.new_chat()
end

---Open an interactive terminal split to log in to Antigravity (`agy acp --login`).
function M.login()
  local bin = config.options.agy_cmd or "agy"
  vim.cmd("botright 15split | terminal " .. vim.fn.shellescape(bin) .. " acp --login")
  vim.cmd("startinsert")
end

---Return a compact statusline component (for lualine, heirline, or native statusline).
---@return string
function M.statusline()
  local icons = highlights.icons()
  local st = session.state
  local changes = #tracker.get_changes(false)
  local parts = { icons.logo }
  if st.streaming then
    table.insert(parts, "working")
  elseif st.connected then
    table.insert(parts, st.current_model_name or st.current_model or "agy")
  else
    table.insert(parts, "idle")
  end
  if changes > 0 then
    table.insert(parts, string.format("[±%d]", changes))
  end
  return table.concat(parts, " ")
end

return M
