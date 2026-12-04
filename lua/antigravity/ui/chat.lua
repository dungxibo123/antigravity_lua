-- Side-chat window: scrollable Markdown transcript + multiline prompt input + live winbar.

local config = require("antigravity.config")
local session = require("antigravity.session")
local context = require("antigravity.context")
local tracker = require("antigravity.tracker")
local highlights = require("antigravity.ui.highlights")
local picker = require("antigravity.ui.picker")
local diff_ui = require("antigravity.ui.diff")

local M = {}

local NS = vim.api.nvim_create_namespace("antigravity_chat")
local MSG_NS = vim.api.nvim_create_namespace("antigravity_chat_msg_bg")

---@param buf integer
---@param start_line integer 0-indexed inclusive
---@param end_line integer 0-indexed exclusive
---@param hl_group string
local function apply_message_bg(buf, start_line, end_line, hl_group)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, MSG_NS, start_line, end_line)
  for l = start_line, end_line - 1 do
    vim.api.nvim_buf_set_extmark(buf, MSG_NS, l, 0, {
      line_hl_group = hl_group,
      hl_eol = true,
    })
  end
end

---@class AntigravityChatState
---@field transcript_buf? integer
---@field transcript_win? integer
---@field input_buf? integer
---@field input_win? integer
---@field origin_win? integer
---@field origin_buf? integer
---@field active_turn? table
---@field spinner_timer? uv_timer_t
---@field spinner_idx integer
---@field subscribed boolean
M._ui = {
  transcript_buf = nil,
  transcript_win = nil,
  input_buf = nil,
  input_win = nil,
  origin_win = nil,
  origin_buf = nil,
  active_turn = nil,
  position = nil,
  layout_gen = 0,
  loading_session = false,
  replay_user = nil,
  replay_agent = nil,
  spinner_timer = nil,
  spinner_idx = 1,
  subscribed = false,
}

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---@return boolean
function M.is_open()
  return M._ui.transcript_win ~= nil
    and vim.api.nvim_win_is_valid(M._ui.transcript_win)
    and M._ui.input_win ~= nil
    and vim.api.nvim_win_is_valid(M._ui.input_win)
end

---@return integer?
local function find_code_win()
  if M._ui.origin_win and vim.api.nvim_win_is_valid(M._ui.origin_win) then
    local buf = vim.api.nvim_win_get_buf(M._ui.origin_win)
    if buf ~= M._ui.transcript_buf and buf ~= M._ui.input_buf then
      return M._ui.origin_win
    end
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if buf ~= M._ui.transcript_buf and buf ~= M._ui.input_buf and vim.bo[buf].buftype == "" then
      return win
    end
  end
  return nil
end

---Record the last editor window/buffer before entering the chat UI so context stays accurate.
function M._capture_origin()
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  if cur_buf ~= M._ui.transcript_buf and cur_buf ~= M._ui.input_buf and vim.bo[cur_buf].buftype == "" then
    M._ui.origin_win = cur_win
    M._ui.origin_buf = cur_buf
  end
end

---Update winbars on transcript and input windows with live model, mode, status, and changed file count.
function M.update_winbar()
  local icons = highlights.icons()
  local st = session.state
  local model = st.current_model_name or st.current_model or "default"
  local mode = st.current_mode or "auto"
  local changes = tracker.get_changes(false)

  local status_str
  if st.streaming then
    local frame = SPINNER_FRAMES[M._ui.spinner_idx] or "*"
    status_str = "%#AntigravityStatusStreaming#" .. frame .. " Thinking..."
  elseif st.connecting then
    status_str = "%#AntigravityStatusStreaming#Connecting..."
  elseif st.connected then
    status_str = "%#AntigravityStatusConnected#● Connected"
  elseif st.last_error then
    status_str = "%#AntigravityStatusError#✗ Disconnected"
  else
    status_str = "%#AntigravityMuted#○ Idle"
  end

  local changes_str = #changes > 0 and string.format(" | %s %d changed", icons.diff, #changes) or ""

  if M._ui.transcript_win and vim.api.nvim_win_is_valid(M._ui.transcript_win) then
    local bar = string.format(
      " %%#AntigravityTitle#%s Antigravity%%* | %s %%#AntigravityHeaderAgent#%s%%* | mode: %s | %s%%*%s",
      icons.logo,
      icons.model,
      model,
      mode,
      status_str,
      changes_str
    )
    pcall(vim.api.nvim_set_option_value, "winbar", bar, { win = M._ui.transcript_win })
  end

  if M._ui.input_win and vim.api.nvim_win_is_valid(M._ui.input_win) then
    local bar = " %#AntigravityMuted#Prompt (<C-s>/<CR> send · <C-m> model · <C-c> cancel · @file @buffers @diagnostics)%*"
    pcall(vim.api.nvim_set_option_value, "winbar", bar, { win = M._ui.input_win })
  end
end

function M._start_spinner()
  if M._ui.spinner_timer then
    return
  end
  local uv = vim.uv or vim.loop
  local t = uv.new_timer()
  M._ui.spinner_timer = t
  t:start(100, 100, function()
    vim.schedule(function()
      if not session.state.streaming then
        M._stop_spinner()
        return
      end
      M._ui.spinner_idx = (M._ui.spinner_idx % #SPINNER_FRAMES) + 1
      M.update_winbar()
    end)
  end)
end

function M._stop_spinner()
  if M._ui.spinner_timer then
    M._ui.spinner_timer:stop()
    M._ui.spinner_timer:close()
    M._ui.spinner_timer = nil
  end
  M.update_winbar()
end

---@param lines string[]
local function append_transcript_lines(lines)
  local buf = M._ui.transcript_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  local win = M._ui.transcript_win
  local at_bottom = false
  local prev_count = vim.api.nvim_buf_line_count(buf)
  if win and vim.api.nvim_win_is_valid(win) then
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    at_bottom = cur >= math.max(1, prev_count - 1)
  end

  vim.bo[buf].modifiable = true
  if prev_count == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "" then
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, lines)
  else
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, lines)
  end
  vim.bo[buf].modifiable = false

  if at_bottom and win and vim.api.nvim_win_is_valid(win) then
    local new_count = vim.api.nvim_buf_line_count(buf)
    pcall(vim.api.nvim_win_set_cursor, win, { new_count, 0 })
  end
end

---Replace a specific line range `[start_line, end_line)` (0-indexed) in transcript buffer.
---@param start_line integer
---@param end_line integer
---@param lines string[]
local function replace_transcript_range(start_line, end_line, lines)
  local buf = M._ui.transcript_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  local win = M._ui.transcript_win
  local at_bottom = false
  local prev_count = vim.api.nvim_buf_line_count(buf)
  if win and vim.api.nvim_win_is_valid(win) then
    local cur = vim.api.nvim_win_get_cursor(win)[1]
    at_bottom = cur >= math.max(1, prev_count - 2)
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, start_line, end_line, false, lines)
  vim.bo[buf].modifiable = false

  if at_bottom and win and vim.api.nvim_win_is_valid(win) then
    local new_count = vim.api.nvim_buf_line_count(buf)
    pcall(vim.api.nvim_win_set_cursor, win, { new_count, 0 })
  end
end

---Render a turn table (live or replayed) in place in the transcript buffer.
---@param turn table
local function render_turn(turn)
  local buf = M._ui.transcript_buf
  if not turn or not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  local icons = highlights.icons()
  local lines = {}

  if config.options.ui.show_thoughts and turn.thought ~= "" then
    table.insert(lines, string.format("> %s **Thinking**", icons.thought))
    for _, l in ipairs(vim.split(turn.thought, "\n", { plain = true })) do
      table.insert(lines, "> " .. l)
    end
    table.insert(lines, "")
  end

  if config.options.ui.show_tool_calls and #turn.tool_order > 0 then
    for _, tid in ipairs(turn.tool_order) do
      local tc = turn.tools[tid]
      local badge = icons.pending
      if tc.status == "in_progress" or tc.status == "running" then
        badge = icons.running
      elseif tc.status == "completed" then
        badge = icons.done
      elseif tc.status == "failed" then
        badge = icons.error
      end
      local title = tc.title or tc.name or tc.kind or "tool"
      local loc = ""
      if type(tc.locations) == "table" and tc.locations[1] and tc.locations[1].path then
        loc = " — `" .. vim.fn.fnamemodify(tc.locations[1].path, ":.") .. "`"
      end
      table.insert(lines, string.format("- %s `%s`%s", badge, title, loc))
    end
    table.insert(lines, "")
  end

  if turn.message ~= "" then
    for _, l in ipairs(vim.split(turn.message, "\n", { plain = true })) do
      table.insert(lines, l)
    end
  elseif not turn.finished then
    table.insert(lines, "_Waiting for response..._")
  end

  if turn.finished then
    if not turn.replayed then
      local changes = tracker.get_changes(false)
      if #changes > 0 then
        table.insert(lines, "")
        table.insert(lines, string.format("**%s Tracked Changes (%d files):** *(press `gc` to review, `gd` to diff)*", icons.diff, #changes))
        for _, c in ipairs(changes) do
          local rel = vim.fn.fnamemodify(c.path, ":.")
          table.insert(lines, string.format("- `%s` (%s, +%d/-%d)", rel, c.status, c.added, c.removed))
        end
      end
    end
    table.insert(lines, "")
    table.insert(lines, "---")
    table.insert(lines, "")
  end

  if #lines == 0 then
    lines = { "" }
  end

  local cur_total = vim.api.nvim_buf_line_count(buf)
  local start_l = math.min(turn.start_line, cur_total)
  local end_l = math.min(turn.end_line, cur_total)
  replace_transcript_range(start_l, end_l, lines)
  turn.end_line = start_l + #lines

  -- Highlight Antigravity's response lines (including its header line above start_l)
  local agent_start = math.max(0, start_l - 1)
  local agent_end = turn.finished and math.max(agent_start, turn.end_line - 2) or turn.end_line
  apply_message_bg(buf, agent_start, agent_end, "AntigravityAgentBg")
end

---@param turn table
---@param event string
---@param data table
local function apply_turn_event(turn, event, data)
  if event == "message_chunk" then
    turn.message = turn.message .. (data.text or "")
  elseif event == "thought_chunk" then
    turn.thought = turn.thought .. (data.text or "")
  elseif event == "tool_call" or event == "tool_call_update" then
    local tid = data.toolCallId or tostring(#turn.tool_order + 1)
    if not turn.tools[tid] then
      table.insert(turn.tool_order, tid)
    end
    turn.tools[tid] = data
  end
end

---Render the active turn's live streaming section in place without rewriting prior history.
function M._render_active_turn()
  render_turn(M._ui.active_turn)
end

function M._ensure_buffers()
  highlights.setup()

  if not M._ui.transcript_buf or not vim.api.nvim_buf_is_valid(M._ui.transcript_buf) then
    local tbuf = vim.api.nvim_create_buf(false, true)
    M._ui.transcript_buf = tbuf
    vim.bo[tbuf].buftype = "nofile"
    vim.bo[tbuf].bufhidden = "hide"
    vim.bo[tbuf].swapfile = false
    vim.bo[tbuf].filetype = "markdown"
    vim.bo[tbuf].modifiable = false

    local icons = highlights.icons()
    append_transcript_lines({
      string.format("# %s Antigravity", icons.logo),
      "",
      "Type a message below and press `<C-s>` (or `<CR>` in normal mode) to chat.",
      "Useful mentions: `@file`, `@buffers`, `@diagnostics`, `@changes`, `@path/to/file`.",
      "Commands: `/model`, `/mode`, `/changes`, `/diff`, `/sessions`, `/continue`, `/new`, `/clear`, `/help`.",
      "",
      "---",
      "",
    })

    local map = function(lhs, fn)
      vim.keymap.set("n", lhs, fn, { buffer = tbuf, silent = true, nowait = true })
    end
    map("q", function() M.close() end)
    map("gm", function() picker.pick_model(function() M.update_winbar() end) end)
    map("gM", function() picker.pick_mode(function() M.update_winbar() end) end)
    map("gc", function() diff_ui.open() end)
    map("gd", function()
      local cword = vim.fn.expand("<cfile>")
      if cword ~= "" and vim.fn.filereadable(cword) == 1 then
        diff_ui.open_diff(cword)
      else
        diff_ui.open_diff(nil)
      end
    end)
    map("gf", function()
      local cfile = vim.fn.expand("<cfile>")
      if cfile == "" or vim.fn.filereadable(cfile) ~= 1 then
        return
      end
      local win = find_code_win()
      if win then
        vim.api.nvim_set_current_win(win)
      else
        vim.cmd("wincmd p")
      end
      vim.cmd("edit " .. vim.fn.fnameescape(cfile))
    end)
    map("gn", function() M.new_chat() end)
    map("gs", function() picker.pick_session() end)
    map("<C-c>", function() session.cancel() end)
    map("<Tab>", function()
      if M._ui.input_win and vim.api.nvim_win_is_valid(M._ui.input_win) then
        vim.api.nvim_set_current_win(M._ui.input_win)
      end
    end)
    map("i", function()
      if M._ui.input_win and vim.api.nvim_win_is_valid(M._ui.input_win) then
        vim.api.nvim_set_current_win(M._ui.input_win)
        vim.cmd("startinsert!")
      end
    end)
    map("a", function()
      if M._ui.input_win and vim.api.nvim_win_is_valid(M._ui.input_win) then
        vim.api.nvim_set_current_win(M._ui.input_win)
        vim.cmd("startinsert!")
      end
    end)
  end

  if not M._ui.input_buf or not vim.api.nvim_buf_is_valid(M._ui.input_buf) then
    local ibuf = vim.api.nvim_create_buf(false, true)
    M._ui.input_buf = ibuf
    vim.bo[ibuf].buftype = "nofile"
    vim.bo[ibuf].bufhidden = "hide"
    vim.bo[ibuf].swapfile = false
    vim.bo[ibuf].filetype = "antigravity-input"
    vim.bo[ibuf].modifiable = true

    -- Omnifunc & auto-popup completion for @mentions and /slash commands
    vim.bo[ibuf].omnifunc = "v:lua.require'antigravity.ui.chat'.complete_input"
    vim.bo[ibuf].completeopt = "menuone,noselect,noinsert"

    vim.api.nvim_create_autocmd("TextChangedI", {
      buffer = ibuf,
      callback = function()
        M._trigger_input_completion()
      end,
    })

    vim.keymap.set("i", "<CR>", function()
      if vim.fn.pumvisible() == 1 and vim.fn.complete_info({ "selected" }).selected ~= -1 then
        return "\25"
      end
      return "\r"
    end, { buffer = ibuf, expr = true, silent = true })

    vim.keymap.set("i", "<Tab>", function()
      if vim.fn.pumvisible() == 1 then
        return "\14"
      end
      return "\t"
    end, { buffer = ibuf, expr = true, silent = true })

    vim.keymap.set("n", "<CR>", function() M.submit_input() end, { buffer = ibuf, silent = true })
    vim.keymap.set({ "n", "i" }, "<C-s>", function()
      vim.cmd("stopinsert")
      M.submit_input()
    end, { buffer = ibuf, silent = true })
    vim.keymap.set({ "n", "i" }, "<C-CR>", function()
      vim.cmd("stopinsert")
      M.submit_input()
    end, { buffer = ibuf, silent = true })
    vim.keymap.set({ "n", "i" }, "<C-m>", function()
      vim.cmd("stopinsert")
      picker.pick_model(function() M.update_winbar() end)
    end, { buffer = ibuf, silent = true })
    vim.keymap.set({ "n", "i" }, "<C-c>", function()
      session.cancel()
    end, { buffer = ibuf, silent = true })
    vim.keymap.set("n", "q", function() M.close() end, { buffer = ibuf, silent = true })
    vim.keymap.set("n", "<Tab>", function()
      if M._ui.transcript_win and vim.api.nvim_win_is_valid(M._ui.transcript_win) then
        vim.api.nvim_set_current_win(M._ui.transcript_win)
      end
    end, { buffer = ibuf, silent = true })
  end

  if not M._ui.subscribed then
    M._ui.subscribed = true
    session.set_permission_handler(picker.prompt_permission)

    session.subscribe(function(event, data)
      if event == "state_changed" then
        M.update_winbar()
      elseif event == "turn_start" then
        M._start_spinner()
      elseif event == "session_loading" then
        M._ui.loading_session = true
        M._ui.active_turn = nil
        M._ui.replay_user = nil
        M._ui.replay_agent = nil
        local tbuf = M._ui.transcript_buf
        if tbuf and vim.api.nvim_buf_is_valid(tbuf) then
          local icons = highlights.icons()
          vim.bo[tbuf].modifiable = true
          vim.api.nvim_buf_clear_namespace(tbuf, MSG_NS, 0, -1)
          vim.api.nvim_buf_set_lines(tbuf, 0, -1, false, {
            string.format("# %s Antigravity", icons.logo),
            "",
          })
          vim.bo[tbuf].modifiable = false
        end
      elseif event == "user_message_chunk" and M._ui.loading_session then
        if M._ui.replay_agent then
          M._ui.replay_agent.finished = true
          render_turn(M._ui.replay_agent)
          M._ui.replay_agent = nil
        end
        local tbuf = M._ui.transcript_buf
        if tbuf and vim.api.nvim_buf_is_valid(tbuf) then
          local icons = highlights.icons()
          if not M._ui.replay_user then
            local header_line = vim.api.nvim_buf_line_count(tbuf)
            append_transcript_lines({ string.format("## %s You", icons.user) })
            local body_start = vim.api.nvim_buf_line_count(tbuf)
            M._ui.replay_user = {
              header_line = header_line,
              start_line = body_start,
              end_line = body_start,
              text = "",
            }
          end
          M._ui.replay_user.text = M._ui.replay_user.text .. (data.text or "")
          local body_lines = vim.split(M._ui.replay_user.text, "\n", { plain = true })
          replace_transcript_range(M._ui.replay_user.start_line, M._ui.replay_user.end_line, body_lines)
          M._ui.replay_user.end_line = M._ui.replay_user.start_line + #body_lines
          apply_message_bg(tbuf, M._ui.replay_user.header_line, M._ui.replay_user.end_line, "AntigravityUserBg")
        end
      elseif (event == "message_chunk" or event == "thought_chunk" or event == "tool_call" or event == "tool_call_update") then
        if M._ui.active_turn then
          apply_turn_event(M._ui.active_turn, event, data)
          M._render_active_turn()
        elseif M._ui.loading_session then
          if M._ui.replay_user then
            append_transcript_lines({ "" })
            M._ui.replay_user = nil
          end
          local tbuf = M._ui.transcript_buf
          if tbuf and vim.api.nvim_buf_is_valid(tbuf) then
            if not M._ui.replay_agent then
              local icons = highlights.icons()
              append_transcript_lines({ string.format("## %s Antigravity", icons.agent) })
              local start_line = vim.api.nvim_buf_line_count(tbuf)
              M._ui.replay_agent = {
                start_line = start_line,
                end_line = start_line,
                thought = "",
                message = "",
                tools = {},
                tool_order = {},
                finished = false,
                replayed = true,
              }
            end
            apply_turn_event(M._ui.replay_agent, event, data)
            render_turn(M._ui.replay_agent)
          end
        end
      elseif event == "turn_end" then
        M._stop_spinner()
        if M._ui.active_turn then
          M._ui.active_turn.finished = true
          if data and data.error then
            M._ui.active_turn.message = M._ui.active_turn.message
              .. (M._ui.active_turn.message ~= "" and "\n\n" or "")
              .. "**Error:** " .. tostring(data.error)
          end
          M._render_active_turn()
          M._ui.active_turn = nil
        end
        M.update_winbar()
      elseif event == "error" then
        append_transcript_lines({
          "",
          "**Error:** " .. tostring(data),
          "",
        })
        M.update_winbar()
      elseif event == "session_load_failed" then
        M._ui.loading_session = false
        M._ui.replay_user = nil
        M._ui.replay_agent = nil
      elseif event == "session_reset" then
        local was_loading = M._ui.loading_session
        M._ui.loading_session = false
        if M._ui.replay_user then
          append_transcript_lines({ "" })
          M._ui.replay_user = nil
        end
        if M._ui.replay_agent then
          M._ui.replay_agent.finished = true
          render_turn(M._ui.replay_agent)
          M._ui.replay_agent = nil
        end
        local icons = highlights.icons()
        local verb = was_loading and "Resumed" or "Switched to"
        append_transcript_lines({
          "",
          string.format("> %s *%s session `%s`*", icons.logo, verb, tostring(session.state.session_id)),
          "",
        })
        M.update_winbar()
      end
    end)

    tracker.on_change(function()
      M.update_winbar()
    end)
  end
end

---Find a `/` command or `@` mention token at the cursor (start of line or after whitespace).
---@param prefix string
---@return integer? start_0col 0-indexed byte offset of `/` or `@`
---@return string? token
local function find_completion_token(prefix)
  local before, token = prefix:match("^(.*%s)([/@][^%s]*)$")
  if token then
    return #before, token
  end
  local head = prefix:match("^([/@][^%s]*)$")
  if head then
    return 0, head
  end
  return nil, nil
end

---Automatically open the completion popup when typing `/` commands or `@` mentions.
function M._trigger_input_completion()
  if vim.api.nvim_get_mode().mode:sub(1, 1) ~= "i" then
    return
  end
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2]
  local start0, token = find_completion_token(line:sub(1, col))
  if not start0 or not token then
    return
  end
  local matches = M.complete_input(0, token)
  if #matches > 0 then
    vim.fn.complete(start0 + 1, matches)
  end
end

---Omnifunc for `@` mentions and `/` slash commands in the prompt buffer.
function M.complete_input(findstart, base)
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2]
  local prefix = line:sub(1, col)

  if findstart == 1 then
    local start0 = find_completion_token(prefix)
    return start0 or -3
  end

  local results = {}
  if base:sub(1, 1) == "/" then
    local cmds = {
      { word = "/model", menu = "Switch Antigravity model" },
      { word = "/mode", menu = "Switch agent mode" },
      { word = "/changes", menu = "Open tracked changes drawer" },
      { word = "/diff", menu = "Open baseline diff for changed file" },
      { word = "/sessions", menu = "List & resume saved sessions" },
      { word = "/continue", menu = "Continue most recent session" },
      { word = "/layout", menu = "Switch chat layout (right/left/bottom/top/vsplit/split/float)" },
      { word = "/new", menu = "Start a fresh conversation" },
      { word = "/clear", menu = "Clear chat transcript" },
      { word = "/cancel", menu = "Cancel active turn" },
      { word = "/login", menu = "Authenticate Antigravity CLI" },
      { word = "/help", menu = "Show help" },
    }
    local seen = {}
    for _, c in ipairs(cmds) do
      seen[c.word] = true
      if c.word:find(base, 1, true) == 1 then
        table.insert(results, c)
      end
    end
    for _, ac in ipairs(session.state.available_commands or {}) do
      local name = ac.name or ""
      local word = name:sub(1, 1) == "/" and name or ("/" .. name)
      if name ~= "" and not seen[word] and word:find(base, 1, true) == 1 then
        seen[word] = true
        table.insert(results, { word = word, menu = ac.description or "ACP command" })
      end
    end
    return results
  end

  if base:sub(1, 1) == "@" then
    local builtins = {
      { word = "@file", menu = "Attach current active buffer" },
      { word = "@buffers", menu = "Attach all open buffers" },
      { word = "@diagnostics", menu = "Attach LSP diagnostics" },
      { word = "@changes", menu = "Attach tracked Antigravity changes" },
    }
    for _, b in ipairs(builtins) do
      if b.word:find(base, 1, true) == 1 then
        table.insert(results, b)
      end
    end
    for _, ob in ipairs(context.get_open_buffers()) do
      local w = "@" .. ob.relpath
      if w:find(base, 1, true) == 1 then
        table.insert(results, { word = w, menu = "Open buffer" })
      end
    end
  end
  return results
end

M.POSITIONS = { "right", "left", "bottom", "top", "vsplit", "split", "float" }

local POSITION_ALIASES = {
  vertical = "vsplit",
  horizontal = "split",
}

---@param pos? string
---@return string
local function normalize_position(pos)
  local p = pos or config.options.ui.position or "right"
  return POSITION_ALIASES[p] or p
end

---Open the side-chat window layout.
---@param opts? { focus?: "input"|"transcript", position?: string }
function M.open(opts)
  opts = opts or {}
  M._capture_origin()
  M._ensure_buffers()

  local pos = normalize_position(opts.position)

  if M.is_open() then
    if opts.position and M._ui.position ~= pos then
      M.close()
    else
      local target = opts.focus == "transcript" and M._ui.transcript_win or M._ui.input_win
      vim.api.nvim_set_current_win(target)
      M.update_winbar()
      return
    end
  end

  local w, h = config.get_dimensions()
  local input_h = config.options.ui.input_height or 6
  M._ui.position = pos
  M._ui.layout_gen = (M._ui.layout_gen or 0) + 1
  local open_gen = M._ui.layout_gen

  if pos == "float" then
    local total_h = math.max(16, math.floor(vim.o.lines * 0.78))
    local total_w = math.max(50, w)
    local row = math.floor((vim.o.lines - total_h) / 2)
    local col = math.floor((vim.o.columns - total_w) / 2)
    local t_h = total_h - input_h - 2

    M._ui.transcript_win = vim.api.nvim_open_win(M._ui.transcript_buf, true, {
      relative = "editor",
      width = total_w,
      height = t_h,
      row = row,
      col = col,
      border = config.options.ui.border or "rounded",
      style = "minimal",
    })
    M._ui.input_win = vim.api.nvim_open_win(M._ui.input_buf, true, {
      relative = "editor",
      width = total_w,
      height = input_h,
      row = row + t_h + 2,
      col = col,
      border = config.options.ui.border or "rounded",
      style = "minimal",
    })
  elseif pos == "bottom" or pos == "top" or pos == "split" then
    local split_cmd = pos == "top" and ("topleft " .. h .. "split")
      or (pos == "split" and ("rightbelow " .. h .. "split") or ("botright " .. h .. "split"))
    vim.cmd(split_cmd)
    M._ui.transcript_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(M._ui.transcript_win, M._ui.transcript_buf)
    vim.cmd(string.format("rightbelow %dvsplit", math.max(32, math.floor(vim.o.columns * 0.35))))
    M._ui.input_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(M._ui.input_win, M._ui.input_buf)
    vim.wo[M._ui.transcript_win].winfixheight = true
    vim.wo[M._ui.input_win].winfixheight = true
  else
    local split_cmd = pos == "left" and ("topleft " .. w .. "vsplit")
      or (pos == "vsplit" and ("rightbelow " .. w .. "vsplit") or ("botright " .. w .. "vsplit"))
    vim.cmd(split_cmd)
    M._ui.transcript_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(M._ui.transcript_win, M._ui.transcript_buf)

    vim.cmd(string.format("rightbelow %dsplit", input_h))
    M._ui.input_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(M._ui.input_win, M._ui.input_buf)
    vim.wo[M._ui.input_win].winfixheight = true
    vim.wo[M._ui.transcript_win].winfixwidth = true
    vim.wo[M._ui.input_win].winfixwidth = true
  end

  for _, win in ipairs({ M._ui.transcript_win, M._ui.input_win }) do
    vim.wo[win].wrap = config.options.ui.wrap ~= false
    vim.wo[win].linebreak = true
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].spell = false
  end
  vim.wo[M._ui.transcript_win].conceallevel = 2

  M.update_winbar()

  -- Keep transcript and input panes paired: closing one with :q closes the other.
  local chat_group = vim.api.nvim_create_augroup("AntigravityChatWin", { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = chat_group,
    callback = function(ev)
      local closed = tonumber(ev.match)
      if closed == M._ui.transcript_win or closed == M._ui.input_win then
        vim.schedule(function()
          if M._ui.layout_gen == open_gen then
            M.close()
          end
        end)
      end
    end,
  })

  if opts.focus == "transcript" then
    vim.api.nvim_set_current_win(M._ui.transcript_win)
  else
    vim.api.nvim_set_current_win(M._ui.input_win)
  end

  -- Pre-warm connection in the background when chat opens
  if not session.state.connected and not session.state.connecting then
    session.ensure_connected(function(err)
      if err and session.state.auth_required then
        append_transcript_lines({
          "",
          "**Authentication required.** Run `:AntigravityLogin` to authenticate `agy`, then try again.",
          "",
        })
      end
      M.update_winbar()
    end)
  end

  -- Show diff signs / line highlights in code buffers while the chat is open
  tracker.set_highlights_active(true)
end

function M.close()
  M._ui.layout_gen = (M._ui.layout_gen or 0) + 1
  -- Clear diff signs / line highlights from code buffers so manual coding
  -- is undisturbed while the chat is closed.
  tracker.set_highlights_active(false)
  local wins = {}
  for _, key in ipairs({ "input_win", "transcript_win" }) do
    local win = M._ui[key]
    M._ui[key] = nil
    if win and vim.api.nvim_win_is_valid(win) then
      table.insert(wins, win)
    end
  end
  M._ui.position = nil
  for _, win in ipairs(wins) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
end

---@param opts? { focus?: "input"|"transcript", position?: string }
function M.toggle(opts)
  opts = opts or {}
  if M.is_open() and (not opts.position or M._ui.position == normalize_position(opts.position)) then
    M.close()
  else
    M.open(opts)
  end
end

function M.clear()
  M._ensure_buffers()
  vim.bo[M._ui.transcript_buf].modifiable = true
  vim.api.nvim_buf_set_lines(M._ui.transcript_buf, 0, -1, false, {})
  vim.bo[M._ui.transcript_buf].modifiable = false
  M._ui.active_turn = nil
end

function M.new_chat()
  session.new_session(function(err)
    if err then
      vim.notify("Antigravity: failed to create session: " .. err, vim.log.levels.ERROR)
      return
    end
    M.clear()
    local icons = highlights.icons()
    append_transcript_lines({
      string.format("# %s Antigravity (New Session)", icons.logo),
      "",
      "---",
      "",
    })
    M.update_winbar()
  end)
end

---@param raw_text string
---@return boolean handled
function M._handle_slash_command(raw_text)
  local cmd, arg = raw_text:match("^/([%w%-_]+)%s*(.*)$")
  if not cmd then
    return false
  end
  cmd = cmd:lower()
  if cmd == "model" then
    if arg ~= "" then
      session.set_model(arg, function(err)
        if err then
          vim.notify("Antigravity: " .. err, vim.log.levels.ERROR)
        else
          M.update_winbar()
        end
      end)
    else
      picker.pick_model(function() M.update_winbar() end)
    end
    return true
  elseif cmd == "mode" then
    if arg ~= "" then
      session.set_mode(arg, function(err)
        if err then
          vim.notify("Antigravity: " .. err, vim.log.levels.ERROR)
        else
          M.update_winbar()
        end
      end)
    else
      picker.pick_mode(function() M.update_winbar() end)
    end
    return true
  elseif cmd == "changes" then
    diff_ui.open()
    return true
  elseif cmd == "diff" then
    diff_ui.open_diff(arg ~= "" and arg or nil)
    return true
  elseif cmd == "sessions" then
    require("antigravity").sessions(arg ~= "" and arg or nil)
    return true
  elseif cmd == "continue" then
    require("antigravity").continue_session()
    return true
  elseif cmd == "layout" then
    if arg ~= "" then
      M.open({ position = arg })
    else
      vim.ui.select(M.POSITIONS, { prompt = "Select Antigravity Chat Layout:" }, function(choice)
        if choice then
          M.open({ position = choice })
        end
      end)
    end
    return true
  elseif cmd == "new" then
    M.new_chat()
    return true
  elseif cmd == "clear" then
    M.clear()
    return true
  elseif cmd == "cancel" then
    session.cancel()
    return true
  elseif cmd == "login" then
    require("antigravity").login()
    return true
  elseif cmd == "help" then
    append_transcript_lines({
      "### Antigravity Chat Commands",
      "- `/model [id]` — Choose or switch model (`<C-m>`)",
      "- `/mode [id]` — Choose agent mode (`auto`, `accept-edits`, `plan`)",
      "- `/changes` — Open tracked code changes drawer",
      "- `/diff [path]` — Open side-by-side baseline diff",
      "- `/sessions [id]` — Browse saved sessions or resume by ID",
      "- `/continue` — Continue the most recent session",
      "- `/layout [pos]` — Switch layout (`right`, `left`, `bottom`, `top`, `vsplit`, `split`, `float`)",
      "- `/new` — Start a new session",
      "- `/clear` — Clear transcript buffer",
      "- `/cancel` — Cancel current generation (`<C-c>`)",
      "- `/login` — Authenticate `agy` CLI",
      "",
    })
    return true
  end
  return false
end

---Send a prompt string (from input buffer or API/command) to Antigravity.
---@param text string
---@param opts? { selection?: table, extra_files?: string[], open_chat?: boolean }
function M.send(text, opts)
  opts = opts or {}
  local trimmed = vim.trim(text or "")
  if trimmed == "" then
    return
  end

  if opts.open_chat ~= false and not M.is_open() then
    M.open({ focus = "transcript" })
  else
    M._ensure_buffers()
  end

  if M._handle_slash_command(trimmed) then
    return
  end

  local active_buf = M._ui.origin_buf
  local active_cursor = nil
  if M._ui.origin_win and vim.api.nvim_win_is_valid(M._ui.origin_win) then
    active_cursor = vim.api.nvim_win_get_cursor(M._ui.origin_win)
  end

  local blocks, attached = context.build_prompt_blocks(trimmed, {
    active_bufnr = active_buf,
    active_cursor = active_cursor,
    selection = opts.selection,
    extra_files = opts.extra_files,
  })

  local user_start = vim.api.nvim_buf_line_count(M._ui.transcript_buf)
  local icons = highlights.icons()
  local header = { string.format("## %s You", icons.user) }
  if #attached > 0 then
    table.insert(header, "*Context: " .. table.concat(attached, ", ") .. "*")
  end
  for _, l in ipairs(vim.split(trimmed, "\n", { plain = true })) do
    table.insert(header, l)
  end
  local user_end = user_start + #header
  table.insert(header, "")
  table.insert(header, string.format("## %s Antigravity", icons.agent))
  append_transcript_lines(header)
  apply_message_bg(M._ui.transcript_buf, user_start, user_end, "AntigravityUserBg")

  local start_line = vim.api.nvim_buf_line_count(M._ui.transcript_buf)
  M._ui.active_turn = {
    start_line = start_line,
    end_line = start_line,
    thought = "",
    message = "",
    tools = {},
    tool_order = {},
    finished = false,
  }
  M._render_active_turn()

  session.send_prompt(blocks, function(err)
    if err and M._ui.active_turn then
      M._ui.active_turn.finished = true
      M._ui.active_turn.message = M._ui.active_turn.message
        .. (M._ui.active_turn.message ~= "" and "\n\n" or "")
        .. "**Error:** " .. tostring(err)
      M._render_active_turn()
      M._ui.active_turn = nil
    end
  end)
end

---Read text from the prompt input buffer, clear it, and send.
function M.submit_input()
  if not M._ui.input_buf or not vim.api.nvim_buf_is_valid(M._ui.input_buf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(M._ui.input_buf, 0, -1, false)
  local text = vim.trim(table.concat(lines, "\n"))
  if text == "" then
    return
  end
  vim.api.nvim_buf_set_lines(M._ui.input_buf, 0, -1, false, { "" })
  M.send(text, { open_chat = true })
end

return M
