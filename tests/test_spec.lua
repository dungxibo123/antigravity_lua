-- Headless test suite for antigravity.nvim

local uv = vim.uv or vim.loop

local M = {}

local passed = 0
local failed = 0

local function assert_true(cond, msg)
  if not cond then
    error("Assertion failed: " .. tostring(msg), 2)
  end
end

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("Assertion failed (%s): expected %s, got %s", tostring(msg), vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("  PASS: " .. name)
  else
    failed = failed + 1
    print("  FAIL: " .. name .. "\n    " .. tostring(err))
  end
end

local function wait_until(pred, timeout_ms, label)
  local ok = vim.wait(timeout_ms or 4000, pred, 20)
  assert_true(ok, "Timed out waiting for: " .. tostring(label))
end

function M.run()
  local root = vim.fn.getcwd()
  vim.opt.rtp:prepend(root)
  vim.o.swapfile = false

  local tmpdir = vim.fn.tempname()
  vim.fn.mkdir(tmpdir, "p")

  local agy = require("antigravity")
  local session = require("antigravity.session")
  local tracker = require("antigravity.tracker")
  local context = require("antigravity.context")
  local chat = require("antigravity.ui.chat")
  local diff_ui = require("antigravity.ui.diff")

  agy.setup({
    cmd = { "nvim", "--headless", "-u", "NONE", "-i", "NONE", "-l", root .. "/tests/mock_acp.lua" },
    auto_approve = true,
    ui = { position = "right", width = 45, use_nerd_icons = false },
  })

  -- Load plugin commands
  vim.cmd("runtime plugin/antigravity.lua")

  test("User commands are registered", function()
    local cmds = vim.api.nvim_get_commands({})
    assert_true(cmds.Antigravity ~= nil, ":Antigravity command missing")
    assert_true(cmds.AntigravityModel ~= nil, ":AntigravityModel command missing")
    assert_true(cmds.AntigravityChanges ~= nil, ":AntigravityChanges command missing")
    assert_true(cmds.AntigravityDiff ~= nil, ":AntigravityDiff command missing")
    assert_true(cmds.AntigravityInline ~= nil, ":AntigravityInline command missing")
    assert_true(cmds.AntigravityFix ~= nil, ":AntigravityFix command missing")
    assert_true(cmds.AntigravityContinue ~= nil, ":AntigravityContinue command missing")
  end)

  test("User's own edits are NOT tracked when no session was ever opened", function()
    if vim.fn.executable("git") ~= 1 then
      print("  (skipped: git not available)")
      return
    end
    assert_true(tracker._session_active == false, "no session opened yet at this point in the suite")
    local gitdir = tmpdir .. "/no_session_repo"
    vim.fn.mkdir(gitdir, "p")
    local f = gitdir .. "/own_edit.lua"
    tracker.write_disk(f, "local v = 1\n")
    local sh = function(args)
      vim.system(args, { text = true }):wait()
    end
    sh({ "git", "-C", gitdir, "init", "-q" })
    sh({ "git", "-C", gitdir, "config", "user.email", "t@example.com" })
    sh({ "git", "-C", gitdir, "config", "user.name", "T" })
    sh({ "git", "-C", gitdir, "add", "own_edit.lua" })
    sh({ "git", "-C", gitdir, "commit", "-qm", "init" })

    -- User edits the file in their own shell; Antigravity never ran.
    tracker.write_disk(f, "local v = 2 -- my own edit\n")

    vim.cmd("edit " .. vim.fn.fnameescape(f))
    local norm = tracker.normalize_path(f)
    assert_true(tracker.files[norm] == nil, "own edit not tracked with no session")
    local found = false
    for _, c in ipairs(tracker.get_changes(false)) do
      if c.path == norm then
        found = true
      end
    end
    assert_true(not found, "own edit absent from changes")
    vim.cmd("silent! bdelete!")
  end)

  test("ACP handshake, session creation, and model/mode switching", function()
    local done = false
    local conn_err = nil
    session.ensure_connected(function(err)
      conn_err = err
      done = true
    end)
    wait_until(function() return done end, 5000, "ACP ensure_connected")
    assert_eq(conn_err, nil, "connection error")
    assert_true(session.state.connected, "session connected")
    assert_eq(session.state.session_id, "sess_mock_1", "session id")
    assert_eq(session.state.current_model, "gemini-4-hydrogen", "initial model")
    assert_true(#session.state.available_models == 3, "available models count")

    local switched = false
    session.set_model("gemini-4-pro", function(err)
      assert_eq(err, nil, "set_model err")
      switched = true
    end)
    wait_until(function() return switched end, 3000, "set_model")
    assert_eq(session.state.current_model, "gemini-4-pro", "updated model")

    local mode_switched = false
    session.set_mode("plan", function(err)
      assert_eq(err, nil, "set_mode err")
      mode_switched = true
    end)
    wait_until(function() return mode_switched end, 3000, "set_mode")
    assert_eq(session.state.current_mode, "plan", "updated mode")
  end)

  test("Side-chat window opens, streams response, and closes", function()
    chat.open()
    assert_true(chat.is_open(), "chat window should be open")

    chat.send("Say hello")
    wait_until(function()
      return not session.state.streaming and chat._ui.active_turn == nil
    end, 5000, "chat.send turn completion")

    local lines = vim.api.nvim_buf_get_lines(chat._ui.transcript_buf, 0, -1, false)
    local joined = table.concat(lines, "\n")
    assert_true(joined:find("Hello from mock Antigravity! Model=gemini-4-pro", 1, true) ~= nil, "transcript contains streamed reply")
    assert_true(joined:find("Inspecting workspace files...", 1, true) ~= nil, "transcript contains thought chunk")

    chat.close()
    assert_true(not chat.is_open(), "chat window should be closed")

    -- Closing one chat pane with :close should close its sibling cleanly
    chat.open()
    assert_true(chat.is_open(), "chat reopened")
    vim.api.nvim_win_close(chat._ui.input_win, true)
    wait_until(function()
      return chat._ui.transcript_win == nil and chat._ui.input_win == nil
    end, 2000, "paired window cleanup on WinClosed")

    -- Switching layouts between vsplit, split, bottom, top, and float
    for _, layout in ipairs({ "vsplit", "split", "bottom", "top", "float" }) do
      chat.open({ position = layout })
      vim.wait(30)
      assert_true(chat.is_open(), "chat stays open after layout switch: " .. layout)
      assert_eq(chat._ui.position, layout, "chat position recorded: " .. layout)
    end
    chat.close()
    assert_true(not chat.is_open(), "chat closed after layout switches")
  end)

  test("Context builder expands @file, @buffers, and selection", function()
    local f = tmpdir .. "/ctx_sample.lua"
    tracker.write_disk(f, "local a = 1\nlocal b = 2\n")
    vim.cmd("edit " .. vim.fn.fnameescape(f))
    local bufnr = vim.api.nvim_get_current_buf()

    local sel = context.get_range_context(bufnr, 1, 2)
    assert_true(sel ~= nil, "range context returned")
    assert_true(sel.text:find("local a = 1", 1, true) ~= nil, "range text matches")

    local blocks, attached = context.build_prompt_blocks("Check @file and @buffers", {
      active_bufnr = bufnr,
      active_cursor = { 1, 0 },
      selection = sel,
    })
    assert_true(#blocks == 2, "context block + prompt block")
    assert_true(blocks[1].text:find("local a = 1", 1, true) ~= nil, "context block embeds file content")
    assert_true(#attached >= 1, "attached labels populated")
  end)

  test("Tracks changes on BOTH open buffers (unsaved edits) AND files opened later", function()
    local open_file = tmpdir .. "/open_file.lua"
    local later_file = tmpdir .. "/opened_later.lua"

    tracker.write_disk(open_file, "local v = 1\n")
    tracker.write_disk(later_file, "local x = 1\n")

    -- Open only `open_file` and make an unsaved buffer edit!
    vim.cmd("edit " .. vim.fn.fnameescape(open_file))
    local open_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(open_buf, 0, -1, false, { "local v = 42" })
    assert_true(vim.bo[open_buf].modified, "open buffer has unsaved modification")

    -- Send prompt triggering mock ACP to read open buffer, write both open_file and later_file
    chat.open()
    chat.send("EDIT_FILES:" .. open_file .. "|" .. later_file)
    wait_until(function()
      return not session.state.streaming and chat._ui.active_turn == nil
    end, 5000, "EDIT_FILES turn completion")

    -- Verify ACP fs/read_text_file served the UNSAVED Neovim buffer ("local v = 42")!
    local tlines = table.concat(vim.api.nvim_buf_get_lines(chat._ui.transcript_buf, 0, -1, false), "\n")
    assert_true(tlines:find("read buffer had: local v = 42", 1, true) ~= nil, "agent read unsaved buffer text")

    -- Verify open_file has updated content and diff signs
    local open_lines = vim.api.nvim_buf_get_lines(open_buf, 0, -1, false)
    assert_eq(open_lines[2], "-- added by antigravity", "open buffer updated by agent write")

    local ns = vim.api.nvim_get_namespaces()["antigravity_tracker"]
    local open_marks = vim.api.nvim_buf_get_extmarks(open_buf, ns, 0, -1, {})
    assert_true(#open_marks > 0, "open buffer has diff extmarks")

    -- Verify later_file is ALREADY tracked even before opening!
    local changes = tracker.get_changes(false)
    local found_later = false
    for _, c in ipairs(changes) do
      if c.path == tracker.normalize_path(later_file) then
        found_later = true
        assert_eq(c.status, "modified", "unopened file marked modified")
        assert_eq(c.added, 1, "unopened file added line count")
      end
    end
    assert_true(found_later, "unopened file present in tracker.get_changes()")

    -- Now open `later_file` in Neovim: BufReadPost/BufEnter must attach extmark signs automatically!
    vim.cmd("edit " .. vim.fn.fnameescape(later_file))
    local later_buf = vim.api.nvim_get_current_buf()
    local later_marks = vim.api.nvim_buf_get_extmarks(later_buf, ns, 0, -1, {})
    assert_true(#later_marks > 0, "newly opened file automatically received diff extmarks")

    -- Verify Changes drawer renders both files
    diff_ui.open()
    local dlines = table.concat(vim.api.nvim_buf_get_lines(diff_ui._buf, 0, -1, false), "\n")
    assert_true(dlines:find("open_file.lua", 1, true) ~= nil, "changes drawer lists open_file.lua")
    assert_true(dlines:find("opened_later.lua", 1, true) ~= nil, "changes drawer lists opened_later.lua")
    diff_ui.toggle()

    -- Verify statusline reflects active model & changed file count
    local sl = agy.statusline()
    assert_true(sl:find("Gemini 4 Pro", 1, true) ~= nil, "statusline shows model")
    assert_true(sl:find("[±2]", 1, true) ~= nil, "statusline shows changed count")

    -- Verify revert restores `later_file` back to baseline
    local ok, rerr = tracker.revert(later_file)
    assert_true(ok, "revert succeeded: " .. tostring(rerr))
    assert_eq(tracker.read_disk(later_file), "local x = 1\n", "disk file reverted to baseline")

    -- Verify accept clears remaining signs
    tracker.accept(open_file)
    local after_accept = vim.api.nvim_buf_get_extmarks(open_buf, ns, 0, -1, {})
    assert_eq(#after_accept, 0, "accept cleared extmarks")
  end)

  test("User's unsaved edits are NOT attributed to the agent after an agent write", function()
    local open2 = tmpdir .. "/open_file2.lua"
    local closed2 = tmpdir .. "/opened_later2.lua"
    tracker.write_disk(open2, "local v = 1\n")
    tracker.write_disk(closed2, "local x = 1\n")

    vim.cmd("edit " .. vim.fn.fnameescape(open2))
    local open2_buf = vim.api.nvim_get_current_buf()
    -- User's UNSAVED edit:
    vim.api.nvim_buf_set_lines(open2_buf, 0, -1, false, { "local v = 42" })
    assert_true(vim.bo[open2_buf].modified, "open buffer has unsaved modification")

    chat.open()
    chat.send("EDIT_FILES:" .. open2 .. "|" .. closed2)
    wait_until(function()
      return not session.state.streaming and chat._ui.active_turn == nil
    end, 5000, "EDIT_FILES2 turn completion")

    -- The agent read the unsaved buffer, not stale disk
    local tlines = table.concat(vim.api.nvim_buf_get_lines(chat._ui.transcript_buf, 0, -1, false), "\n")
    assert_true(tlines:find("read buffer had: local v = 42", 1, true) ~= nil, "agent read unsaved buffer text")

    local norm = tracker.normalize_path(open2)
    local e = tracker.files[norm]
    assert_true(e ~= nil, "open file tracked")
    assert_eq(e.baseline, "local v = 42\n", "baseline is the user's pre-turn buffer state")
    assert_eq(e.status, "modified", "file still shows the agent's change")
    assert_eq(e.added, 1, "only the agent's line is an addition (user's line is not)")
    assert_eq(e.removed, 0, "no lines attributed as removed")
    for _, h in ipairs(e.hunks) do
      for _, l in ipairs(h.new_lines) do
        assert_true(l ~= "local v = 42", "user's unsaved line must not appear as an agent addition")
      end
    end
    assert_eq(vim.bo[open2_buf].modified, false, "buffer cleanly synced (no stale modified flag)")
    local open2_lines = vim.api.nvim_buf_get_lines(open2_buf, 0, -1, false)
    assert_eq(open2_lines[1], "local v = 42", "user's line preserved in buffer")
    assert_eq(open2_lines[2], "-- added by antigravity", "agent's line present in buffer")

    -- Closed file still tracked correctly via its disk baseline
    local ce = tracker.files[tracker.normalize_path(closed2)]
    assert_true(ce ~= nil, "closed file tracked")
    assert_eq(ce.baseline, "local x = 1\n", "closed file baseline is pre-agent disk text")
    assert_eq(ce.status, "modified", "closed file marked modified")
    assert_eq(ce.added, 1, "closed file added line count")
    chat.close()
  end)

  test("Read-only agent turn creates no tracked changes for unsaved user edits", function()
    local f = tmpdir .. "/read_only_file.lua"
    tracker.write_disk(f, "local v = 1\n")
    vim.cmd("edit " .. vim.fn.fnameescape(f))
    local bufnr = vim.api.nvim_get_current_buf()
    tracker.begin_turn()
    -- User's own unsaved edits during the turn:
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "local v = 2" })
    assert_true(vim.bo[bufnr].modified, "unsaved user edit present")
    -- Agent only READ the file (tool_call in_progress, then completed):
    tracker.observe_agent_path(f, { kind = "read" })
    tracker.observe_agent_path(f, { kind = "read", is_completed = true })
    tracker.end_turn()
    local norm = tracker.normalize_path(f)
    local found = false
    for _, c in ipairs(tracker.get_changes(false)) do
      if c.path == norm then
        found = true
      end
    end
    assert_true(not found, "read-only turn did not create a tracked change")
    assert_true(tracker.files[norm] == nil or tracker.files[norm].status == "unchanged",
      "no modification recorded for a read-only tool call")
    vim.cmd("silent! bdelete!")
  end)

  test("User's own :w during a turn is NOT attributed to the agent", function()
    local f = tmpdir .. "/midturn_file.lua"
    tracker.write_disk(f, "local v = 1\n")
    vim.cmd("edit " .. vim.fn.fnameescape(f))
    local bufnr = vim.api.nvim_get_current_buf()

    tracker.begin_turn()
    -- User edits and SAVES the file while the agent turn is in flight:
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "local v = 2" })
    assert_true(vim.bo[bufnr].modified, "modified before user save")
    vim.api.nvim_buf_call(bufnr, function()
      vim.cmd("silent! write")
    end)
    assert_true(not vim.bo[bufnr].modified, "user save completed")
    assert_eq(tracker.read_disk(f), "local v = 2\n", "disk holds the user's save")

    -- The agent then reports an edit tool call for the same path:
    tracker.observe_agent_path(f, { kind = "edit" })
    tracker.end_turn()

    local norm = tracker.normalize_path(f)
    local found = false
    for _, c in ipairs(tracker.get_changes(false)) do
      if c.path == norm then
        found = true
      end
    end
    assert_true(not found, "user's mid-turn save not attributed to the agent")
    vim.cmd("silent! bdelete!")
  end)

  test("Diff signs/highlights only render while the Antigravity chat is open", function()
    local f3 = tmpdir .. "/gate_open.lua"
    local g3 = tmpdir .. "/gate_closed.lua"
    tracker.write_disk(f3, "local a = 1\n")
    tracker.write_disk(g3, "local b = 1\n")

    vim.cmd("edit " .. vim.fn.fnameescape(f3))
    local buf3 = vim.api.nvim_get_current_buf()
    local ns = vim.api.nvim_get_namespaces()["antigravity_tracker"]

    -- While the chat is open, marks are rendered
    chat.open()
    assert_true(tracker._highlights_active, "highlights active while chat is open")
    chat.send("EDIT_FILES:" .. f3 .. "|" .. g3)
    wait_until(function()
      return not session.state.streaming and chat._ui.active_turn == nil
    end, 5000, "gate turn completion")
    local marks_open = #vim.api.nvim_buf_get_extmarks(buf3, ns, 0, -1, {})
    assert_true(marks_open > 0, "marks rendered while chat is open")

    local function my_changes()
      local n = 0
      for _, c in ipairs(tracker.get_changes(false)) do
        if c.path == tracker.normalize_path(f3) or c.path == tracker.normalize_path(g3) then
          n = n + 1
        end
      end
      return n
    end

    -- Closing the chat clears the marks (data is still tracked)
    chat.close()
    assert_true(not tracker._highlights_active, "highlights inactive after chat close")
    assert_eq(#vim.api.nvim_buf_get_extmarks(buf3, ns, 0, -1, {}), 0, "marks cleared when chat closes")
    assert_eq(my_changes(), 2, "both files still tracked while chat is closed")

    -- An agent write while the chat is closed still does not draw marks
    session.send_prompt({ { type = "text", text = "EDIT_FILES:" .. f3 .. "|" .. g3 } }, function(err)
      assert_eq(err, nil, "closed-chat turn error")
    end)
    wait_until(function() return not session.state.streaming end, 5000, "closed-chat turn completion")
    assert_eq(#vim.api.nvim_buf_get_extmarks(buf3, ns, 0, -1, {}), 0, "no marks after agent write while chat closed")
    assert_eq(my_changes(), 2, "changes still tracked after closed-chat write")

    -- Reopening the chat restores the marks
    chat.open()
    assert_true(tracker._highlights_active, "highlights active again on reopen")
    local marks_reopen = #vim.api.nvim_buf_get_extmarks(buf3, ns, 0, -1, {})
    assert_true(marks_reopen > 0, "marks restored when chat reopens")
    chat.close()
    assert_eq(#vim.api.nvim_buf_get_extmarks(buf3, ns, 0, -1, {}), 0, "marks cleared again on close")
  end)

  test("Session list, resume replay, and continue work over ACP", function()
    local list_res = nil
    session.list_sessions(function(sessions, err)
      assert_eq(err, nil, "list_sessions err")
      list_res = sessions
    end)
    wait_until(function() return list_res ~= nil end, 3000, "list_sessions")
    assert_eq(#list_res, 2, "two mock sessions listed")

    chat.open({ focus = "input" })
    local continued = false
    local continued_sid = nil
    session.continue_latest(function(err, sid)
      assert_eq(err, nil, "continue_latest err")
      continued_sid = sid
      continued = true
    end)
    wait_until(function() return continued end, 3000, "continue_latest")
    assert_eq(continued_sid, "sess_mock_2", "continue_latest picked newest session")
    assert_eq(session.state.session_id, "sess_mock_2", "session id updated to resumed session")

    local lines = vim.api.nvim_buf_get_lines(chat._ui.transcript_buf, 0, -1, false)
    local joined = table.concat(lines, "\n")
    assert_true(joined:find("Previous user question", 1, true) ~= nil, "replayed user message in transcript")
    assert_true(joined:find("Recalling earlier context", 1, true) ~= nil, "replayed thought chunk in transcript")
    assert_true(joined:find("Previous Antigravity reply", 1, true) ~= nil, "replayed agent message in transcript")

    local msg_ns = vim.api.nvim_get_namespaces()["antigravity_chat_msg_bg"]
    local msg_marks = vim.api.nvim_buf_get_extmarks(chat._ui.transcript_buf, msg_ns, 0, -1, { details = true })
    local has_user_bg, has_agent_bg = false, false
    for _, m in ipairs(msg_marks) do
      if m[4] and m[4].line_hl_group == "AntigravityUserBg" then
        has_user_bg = true
      elseif m[4] and m[4].line_hl_group == "AntigravityAgentBg" then
        has_agent_bg = true
      end
    end
    assert_true(has_user_bg, "user message background highlight applied")
    assert_true(has_agent_bg, "agent message background highlight applied")

    local user_hl = vim.api.nvim_get_hl(0, { name = "AntigravityUserBg", link = false })
    assert_eq(user_hl.bg, 0x0b0d12, "AntigravityUserBg uses very dark background")
    assert_eq(user_hl.fg, 0xeef2f8, "AntigravityUserBg uses light foreground")
    local agent_hl = vim.api.nvim_get_hl(0, { name = "AntigravityAgentBg", link = true })
    assert_eq(agent_hl.link, "Normal", "AntigravityAgentBg links to Normal")

    -- Verify slash command suggestions trigger in input buffer
    vim.api.nvim_set_current_win(chat._ui.input_win)
    vim.api.nvim_buf_set_lines(chat._ui.input_buf, 0, -1, false, { "/ " })
    vim.api.nvim_win_set_cursor(chat._ui.input_win, { 1, 1 })
    local start0 = chat.complete_input(1, "")
    assert_eq(start0, 0, "complete_input findstart at /")
    local items = chat.complete_input(0, "/")
    assert_true(#items >= 10, "slash commands suggested for /")
    local has_continue = false
    for _, item in ipairs(items) do
      if item.word == "/continue" then
        has_continue = true
      end
    end
    assert_true(has_continue, "/continue included in slash completions")

    -- Verify path-like text does not falsely trigger slash-command completion
    vim.api.nvim_buf_set_lines(chat._ui.input_buf, 0, -1, false, { "src/main " })
    vim.api.nvim_win_set_cursor(chat._ui.input_win, { 1, 4 })
    assert_eq(chat.complete_input(1, ""), -3, "complete_input ignores mid-word slash")
    chat.close()
  end)

  session.shutdown()
  vim.fn.delete(tmpdir, "rf")

  print(string.format("\nSummary: %d passed, %d failed", passed, failed))
  if failed > 0 then
    os.exit(1)
  end
  os.exit(0)
end

return M
