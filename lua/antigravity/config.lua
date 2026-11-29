---@class AntigravityKeymapsConfig
---@field toggle? string|false
---@field ask? string|false
---@field inline? string|false
---@field fix? string|false
---@field model? string|false
---@field mode? string|false
---@field changes? string|false
---@field diff? string|false
---@field sessions? string|false
---@field next_change? string|false
---@field prev_change? string|false

---@class AntigravityConfig
local M = {}

---@type AntigravityConfig
M.defaults = {
  -- Command used to launch the Antigravity ACP stdio server.
  cmd = { "agy", "acp" },
  -- Path/name of the agy binary for auxiliary subcommands (e.g. `agy models`, `agy acp --login`).
  agy_cmd = "agy",
  -- Extra CLI flags appended to `cmd`, e.g. { "--sandbox" } or { "--dangerously-skip-permissions" }.
  extra_args = {},
  -- Optional initial model ID or alias to apply on session start.
  default_model = nil,
  -- Optional initial mode ID (e.g. "code", "plan", "auto") to apply on session start.
  default_mode = nil,
  -- Permission policy for `session/request_permission`:
  --   false   -> always prompt user in Neovim
  --   "edits" -> auto-approve file read/edit tool calls, prompt for shell/other
  --   true    -> auto-approve all tool calls
  auto_approve = false,
  -- Request timeout in milliseconds for control RPCs (initialize, session/new, etc.).
  -- Note: `session/prompt` has no short timeout because agent turns can run as long as needed.
  rpc_timeout_ms = 30000,
  ui = {
    -- "right" | "left" | "bottom" | "top" | "vsplit" | "split" | "float"
    position = "right",
    -- If < 1, fraction of editor columns; if >= 1, fixed column count.
    width = 0.38,
    -- If < 1, fraction of editor lines; if >= 1, fixed line count (used for bottom/float).
    height = 0.38,
    -- Height of the prompt input split at the bottom of the side-chat.
    input_height = 6,
    border = "rounded",
    show_thoughts = true,
    show_tool_calls = true,
    wrap = true,
    use_nerd_icons = true,
  },
  context = {
    -- Include a lightweight summary of currently open buffers in prompts.
    include_open_buffers_list = true,
    -- Automatically attach the active buffer path + cursor line when prompting.
    include_cursor_location = true,
    -- Maximum bytes read per attached file when embedding context.
    max_file_bytes = 120000,
  },
  tracker = {
    enabled = true,
    -- Automatically reload unmodified open buffers when modified externally by Antigravity.
    auto_reload = true,
    -- Show extmark signs & line highlights for Antigravity-modified lines.
    signs = true,
    -- Show deleted lines from Antigravity edits as virtual lines (toggleable).
    virtual_deleted_lines = true,
    -- Track files even if they were not open when modified, attaching diff signs once opened.
    track_new_files = true,
    -- Fall back to `git show HEAD:<path>` as baseline when a file is opened after edits without a snapshot.
    git_baseline = true,
  },
  keymaps = {
    toggle = "<leader>aa",
    ask = "<leader>ak",
    inline = "<leader>ai",
    fix = "<leader>af",
    model = "<leader>am",
    mode = "<leader>aM",
    changes = "<leader>ac",
    diff = "<leader>ad",
    sessions = "<leader>as",
    next_change = "]a",
    prev_change = "[a",
  },
}

---@type AntigravityConfig
M.options = vim.deepcopy(M.defaults)

---Merge user options into defaults.
---@param opts? table
---@return AntigravityConfig
function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

---Get resolved UI dimensions in columns/lines.
---@return integer width, integer height
function M.get_dimensions()
  local ui = M.options.ui
  local cols = vim.o.columns
  local lines = vim.o.lines - vim.o.cmdheight
  local w = ui.width < 1 and math.max(36, math.floor(cols * ui.width)) or math.floor(ui.width)
  local h = ui.height < 1 and math.max(12, math.floor(lines * ui.height)) or math.floor(ui.height)
  return math.min(w, cols - 4), math.min(h, lines - 4)
end

return M
