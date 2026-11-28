-- High-level Antigravity ACP session state, model/mode management,
-- client-side fs handlers, permission handling, and streaming turn lifecycle.

local AcpClient = require("antigravity.acp")
local config = require("antigravity.config")
local tracker = require("antigravity.tracker")
local workspace = require("antigravity.workspace")

local M = {}
local active_workspace

---@class AntigravityModelInfo
---@field id string
---@field name string
---@field description? string

---@class AntigravityModeInfo
---@field id string
---@field name string
---@field description? string

---@class AntigravitySessionState
---@field connected boolean
---@field connecting boolean
---@field streaming boolean
---@field session_id? string
---@field cwd string
---@field agent_info? table
---@field agent_capabilities? table
---@field auth_methods table[]
---@field auth_required boolean
---@field current_model? string
---@field current_model_name? string
---@field available_models AntigravityModelInfo[]
---@field current_mode? string
---@field available_modes AntigravityModeInfo[]
---@field config_options table[]
---@field available_commands table[]
---@field active_turn_id? string
---@field tool_calls table<string, table>
---@field last_error? string
M.state = {
  connected = false,
  connecting = false,
  streaming = false,
  session_id = nil,
  cwd = vim.fn.getcwd(),
  agent_info = nil,
  agent_capabilities = nil,
  auth_methods = {},
  auth_required = false,
  current_model = nil,
  current_model_name = nil,
  available_models = {},
  current_mode = nil,
  available_modes = {},
  config_options = {},
  available_commands = {},
  tool_calls = {},
  last_error = nil,
}

---@type AntigravityAcpClient?
M.client = nil

---@type fun(event: string, data?: any)[]
M._listeners = {}

---@type fun(params: table, reply: fun(result?: any, err?: table))?
M._permission_handler = nil

---@type fun()?
M._connect_queue = {}

---@param cb fun(event: string, data?: any)
function M.subscribe(cb)
  table.insert(M._listeners, cb)
end

---@param event string
---@param data? any
function M._emit(event, data)
  for _, cb in ipairs(M._listeners) do
    pcall(cb, event, data)
  end
end

---@param handler fun(params: table, reply: fun(result?: any, err?: table))
function M.set_permission_handler(handler)
  M._permission_handler = handler
end

local function session_matches(scope, params)
  return scope and scope == active_workspace and type(params) == "table"
    and type(M.state.session_id) == "string" and M.state.session_id ~= ""
    and params.sessionId == M.state.session_id
end

local function activate_session(session_id)
  M.state.session_id = session_id
  workspace.reset_observations(active_workspace)
end

---Extract models, modes, and configOptions from ACP session/new, session/load, or config_option_update payloads.
---@param payload table
function M._ingest_session_metadata(payload)
  if not payload or type(payload) ~= "table" then
    return
  end

  if type(payload.configOptions) == "table" then
    M.state.config_options = payload.configOptions
    for _, opt in ipairs(payload.configOptions) do
      if opt.category == "model" or opt.id == "model" then
        M.state.current_model = opt.currentValue
        local models = {}
        for _, v in ipairs(opt.options or {}) do
          -- Support both flat options and grouped options
          if v.options then
            for _, sub in ipairs(v.options) do
              table.insert(models, { id = sub.value, name = sub.name or sub.value, description = sub.description })
              if sub.value == opt.currentValue then
                M.state.current_model_name = sub.name or sub.value
              end
            end
          else
            table.insert(models, { id = v.value, name = v.name or v.value, description = v.description })
            if v.value == opt.currentValue then
              M.state.current_model_name = v.name or v.value
            end
          end
        end
        if #models > 0 then
          M.state.available_models = models
        end
      elseif opt.category == "mode" or opt.id == "mode" then
        M.state.current_mode = opt.currentValue
        local modes = {}
        for _, v in ipairs(opt.options or {}) do
          if not v.options then
            table.insert(modes, { id = v.value, name = v.name or v.value, description = v.description })
          end
        end
        if #modes > 0 then
          M.state.available_modes = modes
        end
      end
    end
  end

  -- Legacy/dedicated `models` field
  if type(payload.models) == "table" then
    if payload.models.currentModelId then
      M.state.current_model = payload.models.currentModelId
    end
    if type(payload.models.availableModels) == "table" then
      local models = {}
      for _, m in ipairs(payload.models.availableModels) do
        local id = m.modelId or m.id or m.value
        local name = m.name or id
        if id then
          table.insert(models, { id = id, name = name, description = m.description })
          if id == M.state.current_model then
            M.state.current_model_name = name
          end
        end
      end
      if #models > 0 then
        M.state.available_models = models
      end
    end
  end

  -- Legacy/dedicated `modes` field
  if type(payload.modes) == "table" then
    if payload.modes.currentModeId then
      M.state.current_mode = payload.modes.currentModeId
    end
    if type(payload.modes.availableModes) == "table" then
      local modes = {}
      for _, m in ipairs(payload.modes.availableModes) do
        local id = m.id or m.value
        if id then
          table.insert(modes, { id = id, name = m.name or id, description = m.description })
        end
      end
      if #modes > 0 then
        M.state.available_modes = modes
      end
    end
  end

  if M.state.current_model and not M.state.current_model_name then
    M.state.current_model_name = M.state.current_model
  end
end

---Extract file paths and diffs from ACP tool_call / tool_call_update payloads so the tracker watches them.
local function track_tool_call_files(scope, update, is_completed)
  local function observe(path, opts)
    local resolved = workspace.resolve(scope, path, true)
    if resolved then
      tracker.observe_agent_path(scope, resolved, opts)
    end
  end
  if type(update.locations) == "table" then
    for _, loc in ipairs(update.locations) do
      if type(loc) == "table" then
        observe(loc.path, { is_completed = is_completed })
      end
    end
  end

  if type(update.content) == "table" then
    for _, item in ipairs(update.content) do
      if type(item) == "table" and item.type == "diff" and type(item.path) == "string" then
        observe(item.path, {
          old_text = item.oldText,
          is_completed = true,
        })
      end
    end
  end

  if type(update.rawInput) == "table" then
    local raw = update.rawInput
    local candidate = raw.path or raw.file_path or raw.filePath or raw.targetFile or raw.TargetFile
    observe(candidate, { is_completed = is_completed })
  end
end

---@param method string
---@param params table
function M._handle_notification(method, params)
  if method ~= "session/update" or type(params) ~= "table" then
    return
  end

  local update = params.update or params
  if type(update) ~= "table" then
    return
  end

  local kind = update.sessionUpdate or update.type

  if kind == "agent_message_chunk" then
    local text = update.content and update.content.text or ""
    if text ~= "" then
      M._emit("message_chunk", { text = text })
    end
  elseif kind == "agent_thought_chunk" then
    local text = update.content and update.content.text or ""
    if text ~= "" then
      M._emit("thought_chunk", { text = text })
    end
  elseif kind == "tool_call" then
    if not session_matches(active_workspace, params) then
      return
    end
    local id = update.toolCallId or tostring(#M.state.tool_calls + 1)
    M.state.tool_calls[id] = update
    track_tool_call_files(active_workspace, update, update.status == "completed")
    M._emit("tool_call", update)
  elseif kind == "tool_call_update" then
    if not session_matches(active_workspace, params) then
      return
    end
    local id = update.toolCallId
    if id and M.state.tool_calls[id] then
      M.state.tool_calls[id] = vim.tbl_deep_extend("force", M.state.tool_calls[id], update)
    elseif id then
      M.state.tool_calls[id] = update
    end
    local merged = id and M.state.tool_calls[id] or update
    local done = merged.status == "completed" or merged.status == "failed"
    track_tool_call_files(active_workspace, merged, done)
    M._emit("tool_call_update", merged)
  elseif kind == "plan" then
    M._emit("plan", update)
  elseif kind == "available_commands_update" then
    M.state.available_commands = update.availableCommands or {}
    M._emit("commands_updated", M.state.available_commands)
  elseif kind == "current_mode_update" then
    M.state.current_mode = update.currentModeId or update.modeId
    M._emit("state_changed", M.state)
  elseif kind == "config_option_update" then
    if update.configOptions then
      M._ingest_session_metadata({ configOptions = update.configOptions })
    elseif update.configId then
      for _, opt in ipairs(M.state.config_options) do
        if opt.id == update.configId then
          opt.currentValue = update.value
        end
      end
      M._ingest_session_metadata({ configOptions = M.state.config_options })
    end
    M._emit("state_changed", M.state)
  end
end

local permission_kinds = { allow_once = true, allow_always = true, reject_once = true, reject_always = true }

local function valid_permission_options(options)
  if type(options) ~= "table" or #options == 0 then
    return false
  end
  local seen = {}
  for _, opt in ipairs(options) do
    if type(opt) ~= "table" or not permission_kinds[opt.kind] or type(opt.optionId) ~= "string"
        or opt.optionId == "" or seen[opt.optionId] or (opt.name ~= nil and type(opt.name) ~= "string") then
      return false
    end
    seen[opt.optionId] = true
  end
  return true
end

function M.allow_option_id(options)
  for _, opt in ipairs(options) do
    if (opt.kind == "allow_once" or opt.kind == "allow_always")
        and type(opt.optionId) == "string" and opt.optionId ~= "" then
      return opt.optionId
    end
  end
end

---Client-side handlers for ACP agent->client requests.
function M._build_client_handlers(scope)
  local function resolve_request(params, reply)
    if type(params) ~= "table" or type(params.path) ~= "string" or params.path == "" then
      reply(nil, { code = -32602, message = "Expected a file path" })
      return
    end
    if not session_matches(scope, params) then
      reply(nil, { code = -32000, message = "File request does not belong to the active ACP session" })
      return
    end
    local path, err = workspace.resolve(scope, params.path, true)
    if not path then
      reply(nil, { code = -32000, message = err })
    end
    return path
  end

  return {
    ["fs/read_text_file"] = function(params, reply)
      local path = resolve_request(params, reply)
      if not path then
        return
      end
      local content, err = tracker.read_agent_file(scope, path)
      if content == nil then
        reply(nil, { code = err and -32000 or -32002, message = err or ("File not found: " .. params.path) })
        return
      end

      -- Apply optional 1-based line and limit slicing per ACP spec
      if params.line or params.limit then
        local lines = vim.split(content, "\n", { plain = true })
        local start_l = math.max(1, tonumber(params.line) or 1)
        local limit = tonumber(params.limit)
        local end_l = limit and math.min(#lines, start_l + limit - 1) or #lines
        local sliced = {}
        for i = start_l, end_l do
          table.insert(sliced, lines[i])
        end
        content = table.concat(sliced, "\n")
      end

      reply({ content = content })
    end,

    ["fs/write_text_file"] = function(params, reply)
      local path = resolve_request(params, reply)
      if not path then
        return
      end
      if type(params.content) ~= "string" then
        reply(nil, { code = -32602, message = "Expected text content" })
        return
      end
      local ok, err = tracker.apply_agent_write(scope, path, params.content)
      if not ok then
        reply(nil, { code = -32000, message = "Failed to write file: " .. tostring(err) })
        return
      end
      reply(vim.empty_dict())
    end,

    ["session/request_permission"] = function(params, reply)
      local cancelled = { outcome = { outcome = "cancelled" } }
      if not session_matches(scope, params) or type(params.toolCall) ~= "table"
          or not valid_permission_options(params.options) then
        reply(cancelled)
        return
      end

      local kind = params.toolCall.kind
      local policy = config.options.auto_approve
      if policy == true or (policy == "edits" and (kind == "read" or kind == "edit")) then
        local opt_id = M.allow_option_id(params.options)
        if opt_id then
          reply({ outcome = { outcome = "selected", optionId = opt_id } })
          return
        end
      end

      if M._permission_handler and pcall(M._permission_handler, params, reply) then
        return
      end
      reply(cancelled)
    end,
  }
end

---Ensure ACP subprocess is spawned, initialized, and a session is active.
---@param cb? fun(err?: string, state?: AntigravitySessionState)
function M.ensure_connected(cb)
  cb = cb or function() end
  if M.state.connected and M.state.session_id and M.client and M.client:is_running() then
    cb(nil, M.state)
    return
  end

  table.insert(M._connect_queue, cb)
  if M.state.connecting then
    return
  end

  local function flush_queue(err)
    local q = M._connect_queue
    M._connect_queue = {}
    for _, fn in ipairs(q) do
      pcall(fn, err, err and nil or M.state)
    end
  end

  M.state.connecting = true
  M.state.last_error = nil
  M._emit("state_changed", M.state)

  tracker.setup()

  local cmd = vim.deepcopy(config.options.cmd)
  for _, arg in ipairs(config.options.extra_args or {}) do
    table.insert(cmd, arg)
  end

  local scope, cwd_err = workspace.open(vim.fn.getcwd())
  if not scope then
    M.state.connecting = false
    M.state.last_error = cwd_err
    M._emit("error", cwd_err)
    M._emit("state_changed", M.state)
    flush_queue(cwd_err)
    return
  end
  active_workspace = scope
  M.state.session_id = nil
  M.state.cwd = scope.root

  M.client = AcpClient.new({
    cmd = cmd,
    cwd = scope.root,
    handlers = M._build_client_handlers(scope),
    on_notification = function(method, params)
      if active_workspace == scope then
        M._handle_notification(method, params)
      end
    end,
    on_exit = function(code, signal, stderr)
      if active_workspace ~= scope then
        return
      end
      active_workspace = nil
      local was_streaming = M.state.streaming
      M.state.connected = false
      M.state.connecting = false
      M.state.streaming = false
      M.state.session_id = nil
      if code ~= 0 then
        local tail = #stderr > 0 and stderr[#stderr] or ("exit code " .. tostring(code))
        M.state.last_error = tail
      end
      if was_streaming then
        tracker.end_turn(scope)
        M._emit("turn_end", { cancelled = true, exit_code = code })
      end
      M._emit("disconnected", { code = code, signal = signal, stderr = stderr })
      M._emit("state_changed", M.state)
    end,
  })

  local ok, spawn_err = M.client:start()
  if not ok then
    M.state.connecting = false
    M.state.last_error = spawn_err
    M._emit("error", spawn_err)
    M._emit("state_changed", M.state)
    flush_queue(spawn_err)
    return
  end

  M.client:request("initialize", {
    protocolVersion = 1,
    clientCapabilities = {
      fs = {
        readTextFile = true,
        writeTextFile = true,
      },
    },
    clientInfo = {
      name = "antigravity.nvim",
      title = "Neovim Antigravity",
      version = "0.1.0",
    },
  }, function(err, res)
    if err then
      M.state.connecting = false
      M.state.last_error = err.message
      M._emit("error", err.message)
      M._emit("state_changed", M.state)
      flush_queue(err.message)
      return
    end

    M.state.agent_info = res.agentInfo
    M.state.agent_capabilities = res.agentCapabilities
    M.state.auth_methods = res.authMethods or {}

    M._create_session_internal(function(serr)
      M.state.connecting = false
      if serr then
        M.state.last_error = serr
        M._emit("error", serr)
        M._emit("state_changed", M.state)
        flush_queue(serr)
        return
      end
      M.state.connected = true
      M.state.auth_required = false
      M._emit("connected", M.state)
      M._emit("state_changed", M.state)
      flush_queue(nil)
    end)
  end, config.options.rpc_timeout_ms)
end

---@param cb fun(err?: string)
function M._create_session_internal(cb)
  M.client:request("session/new", {
    cwd = M.state.cwd,
    mcpServers = {},
  }, function(err, res)
    if err then
      local msg = err.message or "Failed to create ACP session"
      if msg:lower():find("auth") or msg:lower():find("login") or err.code == -32000 then
        M.state.auth_required = true
      end
      cb(msg)
      return
    end

    activate_session(res.sessionId)
    M.state.tool_calls = {}
    M._ingest_session_metadata(res)

    local apply_defaults = function()
      if config.options.default_model and config.options.default_model ~= M.state.current_model then
        M.set_model(config.options.default_model, function()
          if config.options.default_mode and config.options.default_mode ~= M.state.current_mode then
            M.set_mode(config.options.default_mode, function() cb(nil) end)
          else
            cb(nil)
          end
        end)
      elseif config.options.default_mode and config.options.default_mode ~= M.state.current_mode then
        M.set_mode(config.options.default_mode, function() cb(nil) end)
      else
        cb(nil)
      end
    end

    apply_defaults()
  end, config.options.rpc_timeout_ms)
end

---Start a fresh session on the existing (or newly started) ACP connection.
---@param cb? fun(err?: string)
function M.new_session(cb)
  cb = cb or function() end
  if not M.client or not M.client:is_running() then
    M.state.session_id = nil
    M.state.connected = false
    M.ensure_connected(function(err)
      cb(err)
    end)
    return
  end
  M._create_session_internal(function(err)
    if not err then
      M._emit("session_reset", M.state)
      M._emit("state_changed", M.state)
    end
    cb(err)
  end)
end

---Send a prompt turn to Antigravity.
---@param prompt_blocks table[]
---@param cb? fun(err?: string, result?: table)
function M.send_prompt(prompt_blocks, cb)
  cb = cb or function() end
  local busy = "Antigravity is already processing a prompt. Cancel it first with :AntigravityCancel."
  if M.state.streaming then
    cb(busy)
    return
  end

  M.ensure_connected(function(err)
    if err then
      cb(err)
      return
    end
    if M.state.streaming then
      cb(busy)
      return
    end

    local scope = active_workspace
    M.state.streaming = true
    M.state.tool_calls = {}
    tracker.begin_turn(scope)
    M._emit("turn_start", { session_id = M.state.session_id })
    M._emit("state_changed", M.state)

    M.client:request("session/prompt", {
      sessionId = M.state.session_id,
      prompt = prompt_blocks,
    }, function(perr, pres)
      M.state.streaming = false
      tracker.end_turn(scope)
      if perr then
        M.state.last_error = perr.message
        M._emit("turn_end", { error = perr.message })
        M._emit("state_changed", M.state)
        cb(perr.message)
        return
      end
      M._emit("turn_end", pres or {})
      M._emit("state_changed", M.state)
      cb(nil, pres)
    end, 0) -- no short timeout for agent turns
  end)
end

---Cancel the active streaming prompt turn.
function M.cancel()
  if not M.client or not M.client:is_running() or not M.state.session_id then
    return
  end
  M.client:notify("session/cancel", {
    sessionId = M.state.session_id,
  })
end

---Switch the active model via ACP (`session/set_config_option` or `session/set_model`).
---@param model_id string
---@param cb? fun(err?: string)
function M.set_model(model_id, cb)
  cb = cb or function() end
  M.ensure_connected(function(err)
    if err then
      cb(err)
      return
    end

    -- Prefer configOptions if a model config option exists
    local model_opt_id = nil
    for _, opt in ipairs(M.state.config_options) do
      if opt.category == "model" or opt.id == "model" then
        model_opt_id = opt.id
        break
      end
    end

    local function on_done(merr, res)
      if merr then
        cb(merr.message)
        return
      end
      M.state.current_model = model_id
      M.state.current_model_name = model_id
      for _, m in ipairs(M.state.available_models) do
        if m.id == model_id then
          M.state.current_model_name = m.name
          break
        end
      end
      if res then
        M._ingest_session_metadata(res)
      end
      M._emit("state_changed", M.state)
      cb(nil)
    end

    if model_opt_id then
      M.client:request("session/set_config_option", {
        sessionId = M.state.session_id,
        configId = model_opt_id,
        value = model_id,
      }, function(cerr, cres)
        if cerr and cerr.code == -32601 then
          -- Fallback to session/set_model
          M.client:request("session/set_model", {
            sessionId = M.state.session_id,
            modelId = model_id,
          }, on_done, config.options.rpc_timeout_ms)
        else
          on_done(cerr, cres)
        end
      end, config.options.rpc_timeout_ms)
    else
      M.client:request("session/set_model", {
        sessionId = M.state.session_id,
        modelId = model_id,
      }, on_done, config.options.rpc_timeout_ms)
    end
  end)
end

---Switch the active agent mode (e.g. code, plan, auto) via ACP.
---@param mode_id string
---@param cb? fun(err?: string)
function M.set_mode(mode_id, cb)
  cb = cb or function() end
  M.ensure_connected(function(err)
    if err then
      cb(err)
      return
    end

    local mode_opt_id = nil
    for _, opt in ipairs(M.state.config_options) do
      if opt.category == "mode" or opt.id == "mode" then
        mode_opt_id = opt.id
        break
      end
    end

    local function on_done(merr, res)
      if merr then
        cb(merr.message)
        return
      end
      M.state.current_mode = mode_id
      if res then
        M._ingest_session_metadata(res)
      end
      M._emit("state_changed", M.state)
      cb(nil)
    end

    if mode_opt_id then
      M.client:request("session/set_config_option", {
        sessionId = M.state.session_id,
        configId = mode_opt_id,
        value = mode_id,
      }, function(cerr, cres)
        if cerr and cerr.code == -32601 then
          M.client:request("session/set_mode", {
            sessionId = M.state.session_id,
            modeId = mode_id,
          }, on_done, config.options.rpc_timeout_ms)
        else
          on_done(cerr, cres)
        end
      end, config.options.rpc_timeout_ms)
    else
      M.client:request("session/set_mode", {
        sessionId = M.state.session_id,
        modeId = mode_id,
      }, on_done, config.options.rpc_timeout_ms)
    end
  end)
end

---Fetch available models: returns ACP session models, or falls back to `agy models`.
---@param cb fun(models: AntigravityModelInfo[], err?: string)
function M.fetch_models(cb)
  local function cli_fallback()
    local bin = config.options.agy_cmd or "agy"
    if vim.fn.executable(bin) ~= 1 then
      cb(M.state.available_models or {})
      return
    end
    vim.system({ bin, "models" }, { text = true }, function(res)
      vim.schedule(function()
        if res.code ~= 0 or not res.stdout then
          cb(M.state.available_models or {}, res.stderr)
          return
        end
        local parsed = {}
        for line in res.stdout:gmatch("[^\r\n]+") do
          local trimmed = vim.trim(line)
          if trimmed ~= "" and not trimmed:match("^Available") and not trimmed:match("^Model") and not trimmed:match("^%-+$") then
            local id, desc = trimmed:match("^([%w%._%-%/:]+)%s+(.+)$")
            if id then
              table.insert(parsed, { id = id, name = id, description = vim.trim(desc) })
            elseif trimmed:match("^[%w%._%-%/:]+$") then
              table.insert(parsed, { id = trimmed, name = trimmed })
            end
          end
        end
        if #parsed > 0 then
          M.state.available_models = parsed
        end
        cb(M.state.available_models or {})
      end)
    end)
  end

  M.ensure_connected(function(err)
    if not err and #M.state.available_models > 0 then
      cb(M.state.available_models)
      return
    end
    cli_fallback()
  end)
end

---List saved ACP sessions for current workspace.
---@param cb fun(sessions: table[], err?: string)
function M.list_sessions(cb)
  M.ensure_connected(function(err)
    if err then
      cb({}, err)
      return
    end
    M.client:request("session/list", {
      cwd = M.state.cwd,
    }, function(lerr, res)
      if lerr then
        cb({}, lerr.message)
        return
      end
      cb((res and res.sessions) or {})
    end, config.options.rpc_timeout_ms)
  end)
end

---Load or resume an existing ACP session by ID.
---@param session_id string
---@param cb? fun(err?: string)
function M.resume_session(session_id, cb)
  cb = cb or function() end
  M.ensure_connected(function(err)
    if err then
      cb(err)
      return
    end
    M.client:request("session/load", {
      sessionId = session_id,
      cwd = M.state.cwd,
      mcpServers = {},
    }, function(lerr, res)
      if lerr and lerr.code == -32601 then
        M.client:request("session/resume", {
          sessionId = session_id,
          cwd = M.state.cwd,
          mcpServers = {},
        }, function(rerr, rres)
          if rerr then
            cb(rerr.message)
            return
          end
          activate_session(session_id)
          M._ingest_session_metadata(rres or {})
          M._emit("session_reset", M.state)
          M._emit("state_changed", M.state)
          cb(nil)
        end, config.options.rpc_timeout_ms)
        return
      end
      if lerr then
        cb(lerr.message)
        return
      end
      activate_session(session_id)
      M._ingest_session_metadata(res or {})
      M._emit("session_reset", M.state)
      M._emit("state_changed", M.state)
      cb(nil)
    end, config.options.rpc_timeout_ms)
  end)
end

---Shut down the ACP server cleanly.
function M.shutdown()
  if M.client then
    M.client:stop()
    M.client = nil
  end
  M.state.connected = false
  M.state.connecting = false
  M.state.streaming = false
  M.state.session_id = nil
  active_workspace = nil
  M._emit("state_changed", M.state)
end

return M
