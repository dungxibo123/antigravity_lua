local config = require("antigravity.config")

local M = {}

function M.setup()
  local groups = {
    AntigravityTitle = { link = "Title", default = true },
    AntigravityHeaderUser = { link = "Statement", default = true },
    AntigravityHeaderAgent = { link = "Function", default = true },
    -- High-contrast user callout band (very dark bg + light fg) vs normal agent turns
    AntigravityUserBg = {
      bg = "#0b0d12",
      fg = "#eef2f8",
      ctermbg = 232,
      ctermfg = 255,
      default = true,
    },
    AntigravityAgentBg = { link = "Normal", default = true },
    AntigravityThought = { link = "Comment", default = true },
    AntigravityToolPending = { link = "DiagnosticWarn", default = true },
    AntigravityToolRunning = { link = "DiagnosticInfo", default = true },
    AntigravityToolDone = { link = "DiagnosticOk", default = true },
    AntigravityToolError = { link = "DiagnosticError", default = true },
    AntigravityStatusConnected = { link = "DiagnosticOk", default = true },
    AntigravityStatusStreaming = { link = "DiagnosticInfo", default = true },
    AntigravityStatusError = { link = "DiagnosticError", default = true },
    AntigravityMuted = { link = "Comment", default = true },
    AntigravitySignAdd = { link = "DiffAdd", default = true },
    AntigravitySignChange = { link = "DiffChange", default = true },
    AntigravitySignDelete = { link = "DiffDelete", default = true },
    AntigravityDiffAdd = { link = "DiffAdd", default = true },
    AntigravityDiffChange = { link = "DiffChange", default = true },
    AntigravityDiffDeleteVirtual = { link = "DiffDelete", default = true },
    AntigravityWinbar = { link = "StatusLine", default = true },
  }

  for name, opts in pairs(groups) do
    vim.api.nvim_set_hl(0, name, opts)
  end
end

---@return table<string, string>
function M.icons()
  if config.options.ui.use_nerd_icons then
    return {
      logo = "✦",
      user = "󰀄",
      agent = "✦",
      thought = "󰧑",
      pending = "○",
      running = "◐",
      done = "✓",
      error = "✗",
      model = "󰚩",
      file = "󰈙",
      diff = "",
      added = "+",
      modified = "~",
      deleted = "-",
    }
  end
  return {
    logo = "*",
    user = ">",
    agent = "*",
    thought = "~",
    pending = ".",
    running = "*",
    done = "+",
    error = "x",
    model = "M",
    file = "F",
    diff = "D",
    added = "+",
    modified = "~",
    deleted = "-",
  }
end

return M
