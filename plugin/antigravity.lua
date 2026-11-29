-- Neovim plugin bootstrap: defines :Antigravity* user commands.

if vim.g.loaded_antigravity then
  return
end
vim.g.loaded_antigravity = 1

local function agy()
  local mod = require("antigravity")
  if not mod._setup_done then
    mod.setup({})
  end
  return mod
end

vim.api.nvim_create_user_command("Antigravity", function(opts)
  local arg = vim.trim(opts.args or "")
  if arg ~= "" then
    agy().ask(arg, opts.range > 0 and { range = { opts.line1, opts.line2 } } or nil)
  else
    agy().toggle()
  end
end, {
  nargs = "*",
  range = true,
  desc = "Toggle Antigravity side-chat or ask a prompt",
})

local function complete_positions(arg_lead)
  local positions = { "right", "left", "bottom", "top", "vsplit", "split", "float" }
  return vim.tbl_filter(function(p)
    return p:find(arg_lead or "", 1, true) == 1
  end, positions)
end

vim.api.nvim_create_user_command("AntigravityToggle", function(opts)
  local arg = vim.trim(opts.args or "")
  agy().toggle(arg ~= "" and arg or nil)
end, { nargs = "?", complete = complete_positions, desc = "Toggle Antigravity chat window" })

vim.api.nvim_create_user_command("AntigravityOpen", function(opts)
  local arg = vim.trim(opts.args or "")
  agy().open(arg ~= "" and arg or nil)
end, { nargs = "?", complete = complete_positions, desc = "Open Antigravity chat window (optional layout)" })

vim.api.nvim_create_user_command("AntigravityClose", function()
  agy().close()
end, { desc = "Close Antigravity side-chat window" })

vim.api.nvim_create_user_command("AntigravityAsk", function(opts)
  agy().ask(opts.args, opts.range > 0 and { range = { opts.line1, opts.line2 } } or nil)
end, {
  nargs = "*",
  range = true,
  desc = "Ask Antigravity (includes visual range if selected)",
})

vim.api.nvim_create_user_command("AntigravityInline", function(opts)
  agy().inline(opts.args, opts.range > 0 and { range = { opts.line1, opts.line2 } } or nil)
end, {
  nargs = "*",
  range = true,
  desc = "Ask Antigravity to edit selected code/file",
})

vim.api.nvim_create_user_command("AntigravityFix", function()
  agy().fix()
end, { desc = "Ask Antigravity to fix LSP diagnostics in current buffer" })

vim.api.nvim_create_user_command("AntigravityModel", function(opts)
  local arg = vim.trim(opts.args or "")
  if arg ~= "" then
    require("antigravity.session").set_model(arg, function(err)
      if err then
        vim.notify("Antigravity: " .. err, vim.log.levels.ERROR)
      else
        require("antigravity.ui.chat").update_winbar()
        vim.notify("Antigravity: switched model to " .. arg, vim.log.levels.INFO)
      end
    end)
  else
    agy().select_model()
  end
end, { nargs = "?", desc = "Select or switch Antigravity model" })

vim.api.nvim_create_user_command("AntigravityMode", function(opts)
  local arg = vim.trim(opts.args or "")
  if arg ~= "" then
    require("antigravity.session").set_mode(arg, function(err)
      if err then
        vim.notify("Antigravity: " .. err, vim.log.levels.ERROR)
      else
        require("antigravity.ui.chat").update_winbar()
      end
    end)
  else
    agy().select_mode()
  end
end, { nargs = "?", desc = "Select or switch Antigravity agent mode" })

vim.api.nvim_create_user_command("AntigravityChanges", function()
  agy().changes()
end, { desc = "Toggle Antigravity tracked changes drawer" })

vim.api.nvim_create_user_command("AntigravityDiff", function(opts)
  local arg = vim.trim(opts.args or "")
  agy().diff(arg ~= "" and arg or nil)
end, { nargs = "?", complete = "file", desc = "Open side-by-side diff against Antigravity baseline" })

vim.api.nvim_create_user_command("AntigravityAccept", function(opts)
  local arg = vim.trim(opts.args or "")
  if arg == "all" then
    agy().accept(nil)
  elseif arg ~= "" then
    agy().accept(arg)
  else
    local cur = vim.api.nvim_buf_get_name(0)
    agy().accept(cur ~= "" and cur or nil)
  end
end, { nargs = "?", complete = "file", desc = "Accept Antigravity changes (clears diff signs)" })

vim.api.nvim_create_user_command("AntigravityRevert", function(opts)
  local arg = vim.trim(opts.args or "")
  agy().revert(arg ~= "" and arg or nil)
end, { nargs = "?", complete = "file", desc = "Revert file back to pre-Antigravity baseline" })

vim.api.nvim_create_user_command("AntigravitySessions", function(opts)
  local arg = vim.trim(opts.args or "")
  agy().sessions(arg ~= "" and arg or nil)
end, { nargs = "?", desc = "Browse and resume saved Antigravity sessions" })

vim.api.nvim_create_user_command("AntigravityContinue", function()
  agy().continue_session()
end, { desc = "Continue the most recent Antigravity session in this workspace" })

vim.api.nvim_create_user_command("AntigravityNew", function()
  agy().new_session()
end, { desc = "Start a new Antigravity chat session" })

vim.api.nvim_create_user_command("AntigravityCancel", function()
  agy().cancel()
end, { desc = "Cancel the active Antigravity response" })

vim.api.nvim_create_user_command("AntigravityLogin", function()
  agy().login()
end, { desc = "Authenticate Antigravity CLI inside Neovim terminal" })

-- Initialize change tracking early on BufReadPost/BufEnter if user hasn't called setup() yet.
vim.api.nvim_create_autocmd("VimEnter", {
  once = true,
  callback = function()
    agy()
  end,
})
