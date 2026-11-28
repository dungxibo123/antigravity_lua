-- Mock ACP JSON-RPC 2.0 server for headless end-to-end integration tests.
-- Reads NDJSON from stdin and writes NDJSON to stdout.

local uv = vim.uv or vim.loop
local stdin = uv.new_tty(0, true) or uv.new_pipe(false)
if stdin.open then
  pcall(stdin.open, stdin, 0)
end
local stdout = uv.new_pipe(false)
stdout:open(1)

local rx = ""
local next_id = 100
local pending_client_reqs = {}
local current_model = "gemini-4-hydrogen"
local current_mode = "auto"

local function send(tbl)
  stdout:write(vim.json.encode(tbl) .. "\n")
end

local function send_request(method, params, cb)
  local id = next_id
  next_id = next_id + 1
  pending_client_reqs[id] = cb
  send({ jsonrpc = "2.0", id = id, method = method, params = params })
end

local function make_config_options()
  return {
    {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      currentValue = current_model,
      options = {
        { value = "gemini-4-hydrogen", name = "Gemini 4 Hydrogen" },
        { value = "gemini-4-flash", name = "Gemini 4 Flash" },
        { value = "gemini-4-pro", name = "Gemini 4 Pro" },
      },
    },
    {
      id = "mode",
      name = "Mode",
      category = "mode",
      type = "select",
      currentValue = current_mode,
      options = {
        { value = "auto", name = "Auto" },
        { value = "plan", name = "Plan" },
        { value = "accept-edits", name = "Accept Edits" },
      },
    },
  }
end

local function handle_prompt(req_id, params)
  local sid = params.sessionId
  local prompt_text = ""
  for _, block in ipairs(params.prompt or {}) do
    if block.type == "text" and block.text then
      prompt_text = prompt_text .. block.text .. "\n"
    end
  end

  send({
    jsonrpc = "2.0",
    method = "session/update",
    params = {
      sessionId = sid,
      update = {
        sessionUpdate = "agent_thought_chunk",
        content = { type = "text", text = "Inspecting workspace files..." },
      },
    },
  })

  -- Special test trigger: EDIT_FILES:<open_path>|<unopened_path>
  local open_path, closed_path = prompt_text:match("EDIT_FILES:([^|\n]+)|([^\n]+)")
  if open_path and closed_path then
    send({
      jsonrpc = "2.0",
      method = "session/update",
      params = {
        sessionId = sid,
        update = {
          sessionUpdate = "tool_call",
          toolCallId = "tc_read_1",
          title = "Read open buffer",
          kind = "read",
          status = "in_progress",
          locations = { { path = open_path } },
        },
      },
    })

    send_request("fs/read_text_file", { sessionId = sid, path = open_path }, function(err, res)
      local original = (res and res.content) or ""
      send({
        jsonrpc = "2.0",
        method = "session/update",
        params = {
          sessionId = sid,
          update = {
            sessionUpdate = "tool_call_update",
            toolCallId = "tc_read_1",
            status = "completed",
          },
        },
      })

      send_request("session/request_permission", {
        sessionId = sid,
        toolCall = {
          toolCallId = "tc_write_1",
          title = "Edit files",
          kind = "edit",
          locations = { { path = open_path }, { path = closed_path } },
        },
        options = {
          { optionId = "allow_once", name = "Allow once", kind = "allow_once" },
          { optionId = "reject_once", name = "Reject", kind = "reject_once" },
        },
      }, function()
        local new_open = original .. "-- added by antigravity\n"
        send_request("fs/write_text_file", {
          sessionId = sid,
          path = open_path,
          content = new_open,
        }, function()
          send_request("fs/write_text_file", {
            sessionId = sid,
            path = closed_path,
            content = "local x = 1\nlocal y = 2\n",
          }, function()
            send({
              jsonrpc = "2.0",
              method = "session/update",
              params = {
                sessionId = sid,
                update = {
                  sessionUpdate = "agent_message_chunk",
                  content = { type = "text", text = "Updated both files; read buffer had: " .. vim.trim(original) },
                },
              },
            })
            send({ jsonrpc = "2.0", id = req_id, result = { stopReason = "end_turn" } })
          end)
        end)
      end)
    end)
    return
  end

  send({
    jsonrpc = "2.0",
    method = "session/update",
    params = {
      sessionId = sid,
      update = {
        sessionUpdate = "agent_message_chunk",
        content = { type = "text", text = "Hello from mock Antigravity! Model=" .. current_model },
      },
    },
  })
  send({ jsonrpc = "2.0", id = req_id, result = { stopReason = "end_turn" } })
end

local function handle_msg(msg)
  if msg.id ~= nil and msg.method == nil then
    local cb = pending_client_reqs[msg.id]
    if cb then
      pending_client_reqs[msg.id] = nil
      cb(msg.error, msg.result)
    end
    return
  end

  local m = msg.method
  if m == "initialize" then
    send({
      jsonrpc = "2.0",
      id = msg.id,
      result = {
        protocolVersion = 1,
        agentInfo = { name = "Mock Antigravity ACP", version = "1.0.0" },
        agentCapabilities = { loadSession = true },
        authMethods = {},
      },
    })
  elseif m == "session/new" then
    send({
      jsonrpc = "2.0",
      id = msg.id,
      result = {
        sessionId = "sess_mock_1",
        configOptions = make_config_options(),
      },
    })
  elseif m == "session/set_config_option" then
    if msg.params.configId == "model" then
      current_model = msg.params.value
    elseif msg.params.configId == "mode" then
      current_mode = msg.params.value
    end
    send({
      jsonrpc = "2.0",
      id = msg.id,
      result = { configOptions = make_config_options() },
    })
  elseif m == "session/list" then
    send({
      jsonrpc = "2.0",
      id = msg.id,
      result = {
        sessions = {
          { sessionId = "sess_mock_1", title = "Mock Session 1", updatedAt = "2026-11-28T08:00:00Z" },
          { sessionId = "sess_mock_2", title = "Mock Session 2", updatedAt = "2026-11-28T08:10:00Z" },
        },
      },
    })
  elseif m == "session/load" then
    local sid = msg.params and msg.params.sessionId or "sess_mock_2"
    send({
      jsonrpc = "2.0",
      method = "session/update",
      params = {
        sessionId = sid,
        update = {
          sessionUpdate = "user_message_chunk",
          content = { type = "text", text = "Previous user question" },
        },
      },
    })
    send({
      jsonrpc = "2.0",
      method = "session/update",
      params = {
        sessionId = sid,
        update = {
          sessionUpdate = "agent_thought_chunk",
          content = { type = "text", text = "Recalling earlier context" },
        },
      },
    })
    send({
      jsonrpc = "2.0",
      method = "session/update",
      params = {
        sessionId = sid,
        update = {
          sessionUpdate = "agent_message_chunk",
          content = { type = "text", text = "Previous Antigravity reply" },
        },
      },
    })
    send({
      jsonrpc = "2.0",
      id = msg.id,
      result = { configOptions = make_config_options() },
    })
  elseif m == "session/prompt" then
    handle_prompt(msg.id, msg.params or {})
  elseif m == "session/cancel" then
    -- no-op notification
  else
    if msg.id ~= nil then
      send({ jsonrpc = "2.0", id = msg.id, error = { code = -32601, message = "Unknown method: " .. tostring(m) } })
    end
  end
end

stdin:read_start(function(err, data)
  if err or not data then
    os.exit(0)
    return
  end
  rx = rx .. data
  while true do
    local nl = rx:find("\n", 1, true)
    if not nl then
      break
    end
    local line = rx:sub(1, nl - 1):gsub("\r$", "")
    rx = rx:sub(nl + 1)
    if line ~= "" then
      local ok, decoded = pcall(vim.json.decode, line)
      if ok and type(decoded) == "table" then
        vim.schedule(function()
          handle_msg(decoded)
        end)
      end
    end
  end
end)

-- Event loop runs until stdin closes
while true do
  vim.wait(50)
end
