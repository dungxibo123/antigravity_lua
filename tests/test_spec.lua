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
  local workspace_dir = tmpdir .. "/workspace"
  vim.fn.mkdir(workspace_dir, "p")

  local agy = require("antigravity")
  local session = require("antigravity.session")
  local tracker = require("antigravity.tracker")
  local config = require("antigravity.config")
  local workspace = require("antigravity.workspace")
  local context = require("antigravity.context")
  local chat = require("antigravity.ui.chat")
  local diff_ui = require("antigravity.ui.diff")

  agy.setup({
    cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", root .. "/tests/mock_acp.lua" },
    auto_approve = true,
    ui = { position = "right", width = 45, use_nerd_icons = false },
  })

  -- Load plugin commands
  vim.cmd("runtime plugin/antigravity.lua")
  vim.api.nvim_set_current_dir(workspace_dir)

  local function rpc(method, params)
    params.sessionId = params.sessionId or session.state.session_id
    local result, err, replied
    session.client.handlers[method](params, function(value, failure)
      result, err, replied = value, failure, true
    end)
    assert_true(replied, method .. " replied")
    return result, err
  end

  local function read(path, session_id)
    return rpc("fs/read_text_file", { path = path, sessionId = session_id })
  end

  local function write(path, content, session_id)
    return rpc("fs/write_text_file", { path = path, content = content, sessionId = session_id })
  end

  local function fixture(path, text)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local fd = assert(uv.fs_open(path, "w", 438))
    local count = uv.fs_write(fd, text, 0)
    assert_true(uv.fs_close(fd), "close test fixture")
    assert_eq(count, #text, "write complete test fixture")
  end

  test("User commands are registered", function()
    local cmds = vim.api.nvim_get_commands({})
    assert_true(cmds.Antigravity ~= nil, ":Antigravity command missing")
    assert_true(cmds.AntigravityModel ~= nil, ":AntigravityModel command missing")
    assert_true(cmds.AntigravityChanges ~= nil, ":AntigravityChanges command missing")
    assert_true(cmds.AntigravityDiff ~= nil, ":AntigravityDiff command missing")
    assert_true(cmds.AntigravityInline ~= nil, ":AntigravityInline command missing")
    assert_true(cmds.AntigravityFix ~= nil, ":AntigravityFix command missing")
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
    wait_until(function() return not chat.is_open() end, 2000, "paired window cleanup on WinClosed")
  end)

  test("Context builder expands @file, @buffers, and selection", function()
    local f = workspace_dir .. "/ctx_sample.lua"
    fixture(f, "local a = 1\nlocal b = 2\n")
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

  test("Tracks changes in clean open buffers and files opened later", function()
    local open_file = workspace_dir .. "/open_file.lua"
    local later_file = workspace_dir .. "/opened_later.lua"

    fixture(open_file, "local v = 1\n")
    fixture(later_file, "local x = 1\n")

    -- Open only `open_file` and leave it clean so the mock agent can edit it.
    vim.cmd("edit " .. vim.fn.fnameescape(open_file))
    local open_buf = vim.api.nvim_get_current_buf()

    -- Send prompt triggering mock ACP to read open buffer, write both open_file and later_file
    chat.open()
    chat.send("EDIT_FILES:" .. open_file .. "|" .. later_file)
    wait_until(function()
      return not session.state.streaming and chat._ui.active_turn == nil
    end, 5000, "EDIT_FILES turn completion")
    assert_eq(session.state.last_error, nil, "edit prompt completed successfully")

    local tlines = table.concat(vim.api.nvim_buf_get_lines(chat._ui.transcript_buf, 0, -1, false), "\n")
    assert_true(tlines:find("read buffer had: local v = 1", 1, true) ~= nil, "agent read the source text")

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

  test("Session list and resume work over ACP", function()
    local list_res = nil
    session.list_sessions(function(sessions, err)
      assert_eq(err, nil, "list_sessions err")
      list_res = sessions
    end)
    wait_until(function() return list_res ~= nil end, 3000, "list_sessions")
    assert_eq(#list_res, 2, "two mock sessions listed")

    local resumed = false
    session.resume_session("sess_mock_2", function(err)
      assert_eq(err, nil, "resume_session err")
      resumed = true
    end)
    wait_until(function() return resumed end, 3000, "resume_session")
    assert_eq(session.state.session_id, "sess_mock_2", "session id updated to resumed session")
  end)

  test("Automatic permission handling fails closed and selects only explicit allows", function()
    local old_policy, old_handler = config.options.auto_approve, session._permission_handler
    local reject = { kind = "reject_once", optionId = "decline" }
    local allow = { kind = "allow_once", optionId = "permit" }
    local function permission(kind, options)
      return rpc("session/request_permission", { toolCall = { kind = kind }, options = options }).outcome
    end
    local ok, err = pcall(function()
      session.set_permission_handler(nil)
      config.options.auto_approve = false
      assert_eq(permission("edit", { allow }).outcome, "cancelled", "default without UI")

      config.options.auto_approve = "edits"
      assert_eq(permission("execute", { allow }).outcome, "cancelled", "shell is outside the edits policy")
      assert_eq(permission("edit", { reject, allow }).optionId, allow.optionId, "explicit edit approval")
      assert_eq(permission("read", { allow }).optionId, allow.optionId, "explicit read approval")

      config.options.auto_approve = true
      assert_eq(permission("execute", { reject }).outcome, "cancelled", "no allow option")
      assert_eq(permission("edit", { { kind = "other", optionId = "unknown" } }).outcome, "cancelled", "unknown kind")
      assert_eq(permission("edit", { { kind = "allow_once", optionId = "" } }).outcome, "cancelled", "invalid ID")
      local duplicate = { kind = "reject_always", optionId = allow.optionId }
      assert_eq(permission("edit", { allow, duplicate }).outcome, "cancelled", "ambiguous ID")
      local always = { kind = "allow_always", optionId = "remember" }
      assert_eq(permission("execute", { reject, always }).optionId, always.optionId, "explicit allow-always")

      config.options.auto_approve = false
      session.set_permission_handler(function(_, reply)
        reply({ outcome = { outcome = "selected", optionId = reject.optionId } })
      end)
      assert_eq(permission("edit", { reject, allow }).optionId, reject.optionId, "explicit user rejection")
      session.set_permission_handler(require("antigravity.ui.picker").prompt_permission)
      assert_eq(permission("edit", { allow }).outcome, "cancelled", "headless picker")
    end)
    config.options.auto_approve = old_policy
    session.set_permission_handler(old_handler)
    assert_true(ok, err)
  end)

  test("ACP filesystem access stays inside the active session workspace", function()
    local sibling = tmpdir .. "/workspace-sibling/file.txt"
    fixture(sibling, "sibling")
    local paths = { sibling, "../workspace-sibling/file.txt", "sub/../file.txt", ".", "bad\0name" }
    if vim.fn.has("win32") == 1 then
      vim.list_extend(paths, { "..\\workspace-sibling\\file.txt", "file.txt:stream", "C:relative", "NUL.txt" })
    end
    for _, path in ipairs(paths) do
      assert_eq(read(path), nil, "out-of-scope or malformed read")
      assert_eq(write(path, "other content"), nil, "out-of-scope or malformed write")
    end
    assert_eq(tracker.read_disk(sibling), "sibling", "sibling file preserved")

    vim.api.nvim_set_current_dir(tmpdir)
    local result, err = write("new-dir/relative.txt", "one\ntwo\n")
    vim.api.nvim_set_current_dir(workspace_dir)
    assert_true(result, err and err.message)
    local relative = workspace_dir .. "/new-dir/relative.txt"
    assert_eq(tracker.read_disk(relative), "one\ntwo\n", "relative write used the session root")
    assert_eq(tracker.read_disk(tmpdir .. "/new-dir/relative.txt"), nil, "editor cwd was not used")
    local sliced = rpc("fs/read_text_file", { path = relative, line = 2, limit = 1 })
    assert_eq(sliced.content, "two", "in-workspace line slicing")
    assert_eq(read(relative, "sess_mock_1"), nil, "old session read denied after resume")
    assert_eq(write(relative, "stale", "sess_mock_1"), nil, "old session write denied after resume")
    assert_eq(read(relative, vim.NIL), nil, "missing session denied")

    session._handle_notification("session/update", {
      sessionId = session.state.session_id,
      update = { sessionUpdate = "tool_call", locations = { { path = sibling } }, status = "completed" },
    })
    assert_eq(tracker.files[tracker.normalize_path(sibling)], nil, "tool hints cannot track out-of-workspace files")
  end)

  test("ACP resolves links and refuses an alias that has changed target", function()
    local outside = tmpdir .. "/outside"
    local first = workspace_dir .. "/first"
    local second = workspace_dir .. "/second"
    fixture(outside .. "/file.txt", "outside")
    fixture(first .. "/file.txt", "first")
    fixture(second .. "/file.txt", "second")
    local alias = workspace_dir .. "/link"
    local windows = vim.fn.has("win32") == 1
    local function link(dir)
      assert_true(uv.fs_symlink(dir, alias, windows and { junction = true } or { dir = true }), "create link")
    end
    local function unlink()
      assert_true(uv.fs_unlink(alias), "remove link")
    end

    link(outside)
    assert_eq(read(alias .. "/file.txt"), nil, "outside link read")
    assert_eq(write(alias .. "/file.txt", "edit"), nil, "outside link write")
    assert_eq(write(alias .. "/new/sub.txt", "edit"), nil, "write below outside link")
    assert_eq(tracker.read_disk(outside .. "/file.txt"), "outside", "outside file preserved")
    assert_eq(uv.fs_stat(outside .. "/new"), nil, "outside directories not created")
    unlink()

    local dangling = tmpdir .. "/dangling"
    assert_true(uv.fs_mkdir(dangling, 448), "create link target")
    link(dangling)
    assert_true(uv.fs_rmdir(dangling), "remove link target")
    assert_eq(write(alias .. "/new.txt", "edit"), nil, "dangling link denied")
    unlink()

    link(first)
    assert_eq(read(alias .. "/file.txt").content, "first", "canonical in-workspace read")
    unlink()
    link(second)
    assert_eq(write(alias .. "/file.txt", "edit"), nil, "changed link conflicts")
    assert_eq(tracker.read_disk(second .. "/file.txt"), "second", "new target preserved")
    unlink()

    local hardlink = workspace_dir .. "/linked-file.txt"
    assert_true(uv.fs_link(outside .. "/file.txt", hardlink), "create hard link")
    assert_eq(read(hardlink), nil, "multiply linked file read denied")
    assert_eq(write(hardlink, "edit"), nil, "multiply linked file write denied")
    assert_eq(tracker.read_disk(outside .. "/file.txt"), "outside", "hard-linked contents preserved")
  end)

  test("Dirty buffers remain readable and are protected with tracking disabled", function()
    local path = workspace_dir .. "/dirty.txt"
    fixture(path, "saved\n")
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "unsaved" })
    local enabled = config.options.tracker.enabled
    config.options.tracker.enabled = false
    local response = read(path)
    local result, err = write(path, "agent\n")
    config.options.tracker.enabled = enabled
    assert_eq(response.content, "unsaved\n", "live editor text")
    assert_eq(result, nil, "write refused")
    assert_true(err.message:find("unsaved", 1, true), "conflict mentions unsaved editor changes")
    assert_eq(tracker.get_buffer_text(bufnr), "unsaved\n", "buffer contents preserved")
    assert_true(vim.bo[bufnr].modified, "buffer still modified")
    assert_eq(tracker.read_disk(path), "saved\n", "disk left untouched")
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)

  test("An editor change after the turn starts conflicts even if marked clean", function()
    local path = workspace_dir .. "/changed-tick.txt"
    fixture(path, "before\n")
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    local scope = assert(workspace.open(workspace_dir))
    tracker.begin_turn(scope)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "user edit" })
    vim.bo[bufnr].modified = false
    local ok, err = tracker.apply_agent_write(scope, tracker.normalize_path(path), "agent\n")
    assert_true(not ok and err:find("buffer changed", 1, true), "changedtick conflict")
    assert_eq(tracker.get_buffer_text(bufnr), "user edit\n", "buffer version preserved")
    assert_eq(tracker.read_disk(path), "before\n", "disk version preserved")
  end)

  test("Same-size disk edits with the same mtime conflict after an ACP read", function()
    local path = workspace_dir .. "/concurrent.txt"
    fixture(path, "before")
    local mtime = os.time() - 10
    assert_true(uv.fs_utime(path, mtime, mtime), "set initial file time")
    assert_eq(read(path).content, "before", "start version read")
    local fd = assert(uv.fs_open(path, "r+", 0))
    assert_eq(uv.fs_write(fd, "newer!", 0), 6, "external same-size edit")
    assert_true(uv.fs_close(fd), "close externally edited file")
    assert_true(uv.fs_utime(path, mtime, mtime), "restore mtime")
    assert_eq(uv.fs_stat(path).mtime.sec, mtime, "mtime matches initial version")
    assert_eq(read(path).content, "newer!", "later reads still serve the current file")
    local result, err = write(path, "agent!")
    assert_true(not result and err.message:find("changed on disk", 1, true), "disk conflict")
    assert_eq(tracker.read_disk(path), "newer!", "external version preserved")
  end)

  test("Revert restores exact disk bytes across multiple verified writes", function()
    local path = workspace_dir .. "/exact.txt"
    local baseline = "\239\187\191first\r\nsecond"
    fixture(path, baseline)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    assert_true(write(path, "agent one\n"), "first edit")
    assert_true(write(path, "agent two\n"), "second edit")
    assert_true(tracker.revert(path), "verified edits reverted")
    assert_eq(tracker.read_disk(path), baseline, "BOM, CRLF and lack of final newline preserved")
    assert_eq(vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1], "first", "clean buffer reloaded")
    assert_eq(vim.bo[bufnr].modified, false, "buffer still clean")
  end)

  test("Revert rejects newer buffer or disk changes even after refreshing the diff", function()
    local path = workspace_dir .. "/revert-conflict.txt"
    fixture(path, "original\n")
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    assert_true(write(path, "agent edit\n"), "agent write")
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "user edit" })
    tracker.refresh_file(path)
    assert_eq(tracker.revert(path), false, "dirty buffer vetoes revert")
    assert_eq(tracker.get_buffer_text(bufnr), "user edit\n", "dirty text preserved")
    assert_eq(tracker.read_disk(path), "agent edit\n", "disk left untouched")
    vim.cmd("silent write")
    vim.api.nvim_buf_delete(bufnr, {})
    tracker.refresh_file(path)
    assert_eq(tracker.revert(path), false, "saved changes veto revert")
    assert_eq(tracker.read_disk(path), "user edit\n", "saved user edit preserved")

    local scope = assert(workspace.open(workspace_dir))
    tracker.begin_turn(scope)
    assert_true(tracker.apply_agent_write(scope, tracker.normalize_path(path), "later agent edit\n"), "edit in fresh turn")
    assert_true(tracker.revert(path), "later write is independently revertible")
    assert_eq(tracker.read_disk(path), "user edit\n", "revert restores intervening user edit")
  end)

  test("A new empty file is tracked and a failed unlink keeps it revertible", function()
    local path = workspace_dir .. "/created.txt"
    assert_true(write(path, ""), "create empty file")
    local key = tracker.normalize_path(path)
    assert_eq(tracker.files[key].status, "created", "empty file tracked as created")
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    local unlink = uv.fs_unlink
    uv.fs_unlink = function() return nil, "test unlink failure" end
    local called, result, err = pcall(tracker.revert, path)
    uv.fs_unlink = unlink
    assert_true(called and not result and err == "test unlink failure", "failed unlink is reported")
    assert_true(vim.api.nvim_buf_is_loaded(bufnr), "failed unlink leaves buffer loaded")
    assert_eq(tracker.read_disk(path), "", "failed unlink leaves file intact")
    assert_true(tracker.files[key] ~= nil, "failed unlink leaves tracker entry")
    assert_true(tracker.revert(path), "verified new file deleted")
    assert_eq(tracker.read_disk(path), nil, "new file absent")
  end)

  test("A short staged write leaves the original file intact", function()
    local path = workspace_dir .. "/short-write.txt"
    fixture(path, "original")
    local fs_write = uv.fs_write
    uv.fs_write = function(fd, content, offset)
      return fs_write(fd, content:sub(1, 1), offset)
    end
    local called, result, err = pcall(write, path, "replacement")
    uv.fs_write = fs_write
    assert_true(called and not result and err, "short write is reported")
    assert_eq(tracker.read_disk(path), "original", "original was not truncated")
    assert_eq(vim.fn.globpath(workspace_dir, ".antigravity-*"), "", "staging file cleaned up")
  end)

  test("A disk edit made during staging prevents replacement", function()
    local path = workspace_dir .. "/changed-during-staging.txt"
    fixture(path, "before")
    local fsync = uv.fs_fsync
    uv.fs_fsync = function(fd)
      local other = assert(uv.fs_open(path, "r+", 0))
      assert(uv.fs_write(other, "newer!", 0))
      assert(uv.fs_close(other))
      return fsync(fd)
    end
    local called, result, err = pcall(write, path, "agent")
    uv.fs_fsync = fsync
    assert_true(called and not result and err.message:find("changed on disk", 1, true), "commit rechecks file state")
    assert_eq(tracker.read_disk(path), "newer!", "concurrent file contents preserved")
  end)

  test("Creating a file never replaces a concurrent creation", function()
    local path = workspace_dir .. "/concurrent-create.txt"
    local link = uv.fs_link
    uv.fs_link = function(source, dest)
      local other = assert(uv.fs_open(dest, "wx", 384))
      assert(uv.fs_write(other, "user contents", 0))
      assert(uv.fs_close(other))
      return link(source, dest)
    end
    local called, result, err = pcall(write, path, "agent")
    uv.fs_link = link
    assert_true(called and not result and err, "concurrent creation refused")
    assert_eq(tracker.read_disk(path), "user contents", "new user file preserved")
  end)

  if vim.fn.has("win32") == 1 then
    test("A temporary Windows sharing error is retried", function()
      local path = workspace_dir .. "/sharing.txt"
      fixture(path, "before")
      local rename = uv.fs_rename
      local attempts = 0
      uv.fs_rename = function(source, dest)
        attempts = attempts + 1
        if attempts == 1 then
          return nil, "test sharing error", "EPERM"
        end
        return rename(source, dest)
      end
      local called, result, err = pcall(write, path, "agent")
      uv.fs_rename = rename
      assert_true(called and result, err and err.message)
      assert_true(attempts >= 2, "temporary sharing error retried")
      assert_eq(tracker.read_disk(path), "agent", "completed replacement")
    end)
  end

  test("Agent-reported diffs cannot become destructive revert snapshots", function()
    local path = workspace_dir .. "/reported.txt"
    fixture(path, "actual")
    session._handle_notification("session/update", {
      sessionId = session.state.session_id,
      update = {
        sessionUpdate = "tool_call",
        status = "completed",
        content = { { type = "diff", path = path, oldText = "reported", newText = "actual" } },
      },
    })
    local entry = tracker.files[tracker.normalize_path(path)]
    assert_eq(entry.status, "modified", "reported diff remains visible")
    assert_eq(tracker.revert(path), false, "no verified write to revert")
    assert_eq(tracker.read_disk(path), "actual", "unverified report cannot overwrite file")
  end)

  session.shutdown()
  vim.api.nvim_set_current_dir(root)
  vim.fn.delete(tmpdir, "rf")

  print(string.format("\nSummary: %d passed, %d failed", passed, failed))
  if failed > 0 then
    os.exit(1)
  end
  os.exit(0)
end

return M
