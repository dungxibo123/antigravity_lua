-- Interactive pickers for Models, Modes, Sessions, and Tool Permissions.

local session = require("antigravity.session")
local config = require("antigravity.config")

local M = {}

---Open a model selector using `vim.ui.select` (with custom ID entry option).
---@param on_selected? fun(model_id: string)
function M.pick_model(on_selected)
  session.fetch_models(function(models, err)
    if err and #models == 0 then
      vim.notify("Antigravity: could not fetch models (" .. tostring(err) .. ")", vim.log.levels.WARN)
    end

    local items = {}
    for _, m in ipairs(models or {}) do
      table.insert(items, m)
    end
    table.insert(items, {
      id = "__custom__",
      name = "[Enter custom model ID...]",
      description = "Specify a model name or tier alias (flash, pro, etc.)",
    })

    vim.ui.select(items, {
      prompt = "Select Antigravity Model:",
      format_item = function(item)
        local active = (item.id == session.state.current_model) and " (active)" or ""
        local desc = item.description and item.description ~= "" and (" — " .. item.description) or ""
        return item.name .. active .. desc
      end,
    }, function(choice)
      if not choice then
        return
      end
      local apply = function(model_id)
        if not model_id or model_id == "" then
          return
        end
        session.set_model(model_id, function(serr)
          if serr then
            vim.notify("Antigravity: failed to switch model: " .. serr, vim.log.levels.ERROR)
            return
          end
          vim.notify("Antigravity: switched model to " .. model_id, vim.log.levels.INFO)
          if on_selected then
            on_selected(model_id)
          end
        end)
      end

      if choice.id == "__custom__" then
        vim.ui.input({ prompt = "Model ID: ", default = session.state.current_model or "" }, function(input)
          if input then
            apply(vim.trim(input))
          end
        end)
      else
        apply(choice.id)
      end
    end)
  end)
end

---Open an agent mode selector (`code`, `plan`, `auto`, etc.).
---@param on_selected? fun(mode_id: string)
function M.pick_mode(on_selected)
  session.ensure_connected(function(err)
    if err then
      vim.notify("Antigravity: not connected (" .. err .. ")", vim.log.levels.ERROR)
      return
    end
    local modes = session.state.available_modes
    if not modes or #modes == 0 then
      modes = {
        { id = "auto", name = "auto", description = "Standard autonomous mode" },
        { id = "accept-edits", name = "accept-edits", description = "Auto-approve file edits" },
        { id = "plan", name = "plan", description = "Read-only planning mode" },
      }
    end
    vim.ui.select(modes, {
      prompt = "Select Antigravity Mode:",
      format_item = function(item)
        local active = (item.id == session.state.current_mode) and " (active)" or ""
        local desc = item.description and (" — " .. item.description) or ""
        return item.name .. active .. desc
      end,
    }, function(choice)
      if not choice then
        return
      end
      session.set_mode(choice.id, function(serr)
        if serr then
          vim.notify("Antigravity: failed to switch mode: " .. serr, vim.log.levels.ERROR)
          return
        end
        vim.notify("Antigravity: switched mode to " .. choice.id, vim.log.levels.INFO)
        if on_selected then
          on_selected(choice.id)
        end
      end)
    end)
  end)
end

---List saved ACP sessions and resume a selected one.
function M.pick_session()
  session.list_sessions(function(sessions, err)
    if err then
      vim.notify("Antigravity: failed to list sessions: " .. err, vim.log.levels.ERROR)
      return
    end
    if #sessions == 0 then
      vim.notify("Antigravity: no saved sessions for this workspace", vim.log.levels.INFO)
      return
    end
    vim.ui.select(sessions, {
      prompt = "Resume Antigravity Session:",
      format_item = function(s)
        local title = s.title or s.summary or s.sessionId or "Untitled"
        local active = (s.sessionId == session.state.session_id) and " (current)" or ""
        local updated = s.updatedAt and (" [" .. s.updatedAt .. "]") or ""
        return title .. active .. updated
      end,
    }, function(choice)
      if not choice or not choice.sessionId then
        return
      end
      require("antigravity.ui.chat").open({ focus = "transcript" })
      session.resume_session(choice.sessionId, function(rerr)
        if rerr then
          vim.notify("Antigravity: failed to resume session: " .. rerr, vim.log.levels.ERROR)
          return
        end
        vim.notify("Antigravity: resumed session " .. choice.sessionId, vim.log.levels.INFO)
      end)
    end)
  end)
end

---Interactive floating permission dialog for ACP `session/request_permission`.
---@param params table
---@param reply fun(result?: any, err?: table)
function M.prompt_permission(params, reply)
  local tool_call = params.toolCall or {}
  local options = params.options or {}

  if #options == 0 then
    reply({ outcome = { outcome = "cancelled" } })
    return
  end

  local title = tool_call.title or tool_call.name or "Tool execution"
  local kind = tool_call.kind or "other"
  local detail = ""
  if type(tool_call.locations) == "table" and tool_call.locations[1] and tool_call.locations[1].path then
    detail = "Path: " .. tool_call.locations[1].path
  elseif type(tool_call.rawInput) == "table" then
    local ok, encoded = pcall(vim.json.encode, tool_call.rawInput)
    if ok then
      detail = encoded:sub(1, 120)
    end
  end

  -- In headless mode (no UI), fall back cleanly to vim.ui.select
  if #vim.api.nvim_list_uis() == 0 then
    vim.ui.select(options, {
      prompt = string.format("Antigravity Permission (%s): %s", kind, title),
      format_item = function(o) return o.name or o.optionId end,
    }, function(choice)
      if choice then
        reply({ outcome = { outcome = "selected", optionId = choice.optionId } })
      else
        reply({ outcome = { outcome = "cancelled" } })
      end
    end)
    return
  end

  local lines = {
    string.format("  Tool: %s (%s)", title, kind),
  }
  if detail ~= "" then
    table.insert(lines, "  " .. detail)
  end
  table.insert(lines, "")
  for i, opt in ipairs(options) do
    table.insert(lines, string.format("  [%d] %s", i, opt.name or opt.optionId))
  end
  table.insert(lines, "  [q] Cancel")

  local width = 56
  for _, l in ipairs(lines) do
    width = math.max(width, #l + 4)
  end
  width = math.min(width, vim.o.columns - 6)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = #lines,
    row = math.floor((vim.o.lines - #lines) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = config.options.ui.border or "rounded",
    title = " Antigravity Permission Request ",
    title_pos = "center",
  })

  local resolved = false
  local function finish(option_id)
    if resolved then
      return
    end
    resolved = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if option_id then
      reply({ outcome = { outcome = "selected", optionId = option_id } })
    else
      reply({ outcome = { outcome = "cancelled" } })
    end
  end

  for i, opt in ipairs(options) do
    vim.keymap.set("n", tostring(i), function()
      finish(opt.optionId)
    end, { buffer = buf, nowait = true })
  end

  vim.keymap.set("n", "y", function()
    for _, opt in ipairs(options) do
      if opt.kind == "allow_once" or opt.kind == "allow_always" then
        finish(opt.optionId)
        return
      end
    end
    finish(options[1].optionId)
  end, { buffer = buf, nowait = true })

  vim.keymap.set("n", "n", function()
    for _, opt in ipairs(options) do
      if opt.kind == "reject_once" or opt.kind == "reject_always" then
        finish(opt.optionId)
        return
      end
    end
    finish(nil)
  end, { buffer = buf, nowait = true })

  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, function()
      finish(nil)
    end, { buffer = buf, nowait = true })
  end

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      finish(nil)
    end,
  })
end

return M
