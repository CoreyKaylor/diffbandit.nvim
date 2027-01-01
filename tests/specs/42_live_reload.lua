-- Live reload (live_reload.enabled): diffs and the commit panel follow changes
-- made outside Neovim.
do
  local api = require("diffbandit")
  local live = require("diffbandit.host.live")
  local uv = vim.uv
  local dir = uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/live"
  vim.fn.mkdir(dir, "p")
  local saved_config = state_mod._config

  local function enable(opts)
    api.setup({ live_reload = vim.tbl_extend("force", { enabled = true, debounce_ms = 20 }, opts or {}) })
  end

  local function write(path, lines)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local file = assert(io.open(path, "wb"))
    file:write(table.concat(lines, "\n") .. "\n")
    file:close()
  end

  local function replace(path, lines)
    write(path .. ".tmp~", lines)
    assert(uv.fs_rename(path .. ".tmp~", path))
  end

  local function numbered(count, prefix)
    local lines = {}
    for index = 1, count do
      lines[index] = (prefix or "line ") .. index
    end
    return lines
  end

  local function sh(repo, ...)
    local cmd = { "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", ... }
    local result = vim.system(cmd, { text = true }):wait()
    assert(result.code == 0, table.concat(cmd, " ") .. ": " .. (result.stderr or ""))
    return result.stdout
  end

  local function repo(name, files)
    local root = dir .. "/" .. name
    vim.fn.mkdir(root, "p")
    sh(root, "init", "-q", "-b", "main")
    for path, lines in pairs(files) do
      write(root .. "/" .. path, lines)
    end
    sh(root, "add", ".")
    sh(root, "commit", "-qm", "base")
    return root
  end

  local function wait(message, condition, timeout)
    assert_eq(vim.wait(timeout or 8000, condition, 10), true, message)
  end

  -- Nothing left to check, scan, or apply.
  local function settle()
    wait("live reload settles", function()
      local status = live.status()
      return status == nil or not status.busy
    end, 15000)
  end

  local function text(buf)
    -- Scratch panes are padded with blank lines.
    return (table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "|"):gsub("|+$", ""))
  end

  local function names(host)
    local out = {}
    for _, entry in ipairs(host.file_queue.entries) do
      out[#out + 1] = entry.path
    end
    return table.concat(out, ",")
  end

  local function wipe(path)
    local bufnr = vim.fn.bufnr(path)
    if bufnr > 0 then
      vim.cmd("silent! bwipeout! " .. bufnr)
    end
  end

  local function with_notifications(fn)
    local messages, original = {}, vim.notify
    vim.notify = function(message)
      messages[#messages + 1] = tostring(message)
    end
    local ok, err = xpcall(fn, debug.traceback, messages)
    vim.notify = original
    assert(ok, err)
  end

  local function count_calls(object, name, fn)
    local calls, original = 0, object[name]
    object[name] = function(...)
      calls = calls + 1
      return original(...)
    end
    local ok, err = xpcall(fn, debug.traceback, function() return calls end)
    object[name] = original
    assert(ok, err)
    return calls
  end

  -- Off by default: nothing runs, nothing follows.
  do
    api.setup({})
    write(dir .. "/off_l", { "a" })
    write(dir .. "/off_r", { "b" })
    local session = assert(api.files(dir .. "/off_l", dir .. "/off_r"))
    assert_eq(live.status(), nil, "no watcher with the default config")
    write(dir .. "/off_l", { "changed" })
    write(dir .. "/off_r", { "changed" })
    vim.wait(300)
    assert_eq(text(session.left_buf), "a", "left pane unchanged when off")
    assert_eq(text(session.right_buf), "b", "right pane unchanged when off")
    session:close()
    wipe(dir .. "/off_r")
  end

  enable()

  -- Two files: in-place edits, saves by rename, delete and recreate.
  do
    local left, right = dir .. "/l.txt", dir .. "/r.txt"
    write(left, numbered(200))
    write(right, numbered(200))
    local session = assert(api.files(left, right))
    settle()
    vim.bo[session.right_buf].autoread = false
    vim.api.nvim_set_current_win(session.right_win)
    session:set_viewport_toplines(100, 100)
    vim.api.nvim_win_set_cursor(session.right_win, { 110, 2 })
    vim.cmd("redraw")

    local lines = numbered(200)
    for index = 1, 5 do
      table.insert(lines, 1, "new " .. index)
    end
    replace(right, lines)
    wait("right pane follows a save by rename", function()
      return vim.api.nvim_buf_line_count(session.right_buf) == 205
    end)
    settle()
    assert_eq(vim.api.nvim_win_get_cursor(session.right_win)[1], 115, "cursor stays on its line")
    assert_eq(vim.fn.line("w0", session.right_win), 105, "scroll position stays on its line")
    assert_eq(#session.view.chunks, 1, "diff is rebuilt")
    assert_eq(vim.bo[session.right_buf].autoread, false, "'noautoread' is restored")
    assert_eq(vim.bo[session.right_buf].modified, false, "buffer matches disk")

    vim.cmd("silent undo")
    assert_eq(vim.api.nvim_buf_line_count(session.right_buf), 200, "undo returns to the text before the reload")
    vim.cmd("silent redo")
    vim.bo[session.right_buf].modified = false
    settle()

    write(left, { "left only" })
    wait("read-only left pane follows its file", function()
      return text(session.left_buf) == "left only"
    end)

    assert(uv.fs_unlink(right))
    vim.wait(400)
    settle()
    assert_eq(vim.api.nvim_buf_line_count(session.right_buf), 205, "a deleted file keeps its last text")
    write(right, { "back" })
    wait("right pane follows a recreated file", function()
      return text(session.right_buf) == "back"
    end)

    -- Unsaved edits are kept, with one message per change on disk.
    settle()
    with_notifications(function(messages)
      vim.api.nvim_buf_set_lines(session.right_buf, 0, -1, false, { "mine" })
      write(right, { "theirs" })
      wait("the user is told once", function() return #messages > 0 end)
      live.check_now()
      settle()
      assert_eq(#messages, 1, "one message for one change")
      assert_eq(messages[1]:find("unsaved edits were kept", 1, true) ~= nil, true, "message says what happened")
      assert_eq(text(session.right_buf), "mine", "unsaved edits are kept")
    end)
    vim.bo[session.right_buf].modified = false

    -- Nothing changed: no repaint.
    local paints = count_calls(session, "replace_sources", function()
      live.check_now()
      settle()
    end)
    assert_eq(paints, 0, "an unchanged view is not rebuilt")
    session:close()
    assert_eq(live.status(), nil, "the watcher stops with the last view")
    wipe(right)
  end

  -- :DiffBanditOrig keeps the buffer on the right and follows the disk side.
  do
    local path = dir .. "/orig.txt"
    write(path, { "one", "two" })
    vim.cmd("silent edit " .. path)
    local bufnr = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "TWO" })
    local session = assert(api.orig(bufnr))
    with_notifications(function()
      write(path, { "ONE", "two" })
      wait("the disk side follows", function() return text(session.left_buf) == "ONE|two" end)
    end)
    assert_eq(text(bufnr), "one|TWO", "the buffer keeps its edits")
    vim.bo[bufnr].modified = false
    session:close()
    wipe(path)
  end

  -- Input: no reload in Insert mode or while keys keep arriving.
  do
    local left, right = dir .. "/input_l", dir .. "/input_r"
    write(left, { "a" })
    write(right, { "b" })
    local session = assert(api.files(left, right))
    settle()
    local original = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function() return { mode = "i", blocking = false } end
    write(left, { "during insert" })
    vim.wait(500)
    vim.api.nvim_get_mode = original
    assert_eq(text(session.left_buf), "a", "nothing is applied in Insert mode")
    vim.api.nvim_exec_autocmds("ModeChanged", {})
    wait("applied after Insert mode", function() return text(session.left_buf) == "during insert" end)
    settle()

    local applied = count_calls(session, "live_reload_files", function(calls)
      write(left, { "while typing" })
      for _ = 1, 20 do
        vim.api.nvim_feedkeys("\27", "nx", false)
        vim.wait(30)
      end
      assert_eq(calls(), 0, "no reload while keys arrive")
      wait("applied after a pause", function() return text(session.left_buf) == "while typing" end)
      settle()
    end)
    assert_eq(applied, 1, "one reload after the pause")

    -- A burst of events is one check.
    local checks = live.stats.file_checks
    for index = 1, 1000 do
      live.on_event_for_test(dir, index % 2 == 0 and "input_l" or "other" .. index)
    end
    settle()
    assert_eq(live.stats.file_checks - checks, 1, "1,000 events cause one check")
    session:close()
    wipe(right)
  end

  -- Git: staging, commits, new files, and a file leaving the list.
  do
    local root = repo("git", {
      ["a.txt"] = numbered(40),
      ["b.txt"] = { "b" },
      ["c.txt"] = { "c" },
      ["yarn.lock"] = { "lock" },
      ["deep/er/d.txt"] = { "d" },
    })
    local changed = numbered(40)
    changed[20] = "changed"
    write(root .. "/a.txt", changed)
    write(root .. "/b.txt", { "B" })
    local session = assert(api.git({ root = root, mode = "all" }))
    settle()
    assert_eq(names(session), "a.txt,b.txt", "initial list")
    session:show_commit_panel({})
    settle()
    vim.api.nvim_set_current_win(session.right_win)

    local queue_calls = count_calls(git_mod, "queue", function()
      local emitted = 0
      local autocmd = vim.api.nvim_create_autocmd("User", {
        pattern = "DiffBanditQueueChanged",
        callback = function() emitted = emitted + 1 end,
      })
      changed[21] = "changed too"
      write(root .. "/a.txt", changed)
      wait("the open file follows", function()
        return vim.api.nvim_buf_get_lines(session.right_buf, 20, 21, false)[1] == "changed too"
      end)
      settle()
      assert_eq(emitted, 0, "no queue event when the list is the same")

      write(root .. "/yarn.lock", { "new lock" })
      write(root .. "/deep/er/new.txt", { "new" })
      wait("new and newly changed files appear", function()
        return names(session) == "a.txt,b.txt,deep/er/new.txt,yarn.lock"
      end, 15000)
      assert_eq(emitted > 0, true, "queue event when the list changed")
      vim.api.nvim_del_autocmd(autocmd)
      settle()

      sh(root, "add", "a.txt")
      wait("staged state follows git add", function()
        return session.panel.stage_states[1] == "staged"
      end)
      wait("staged hunks follow git add", function() return session.staged_chunk_states[1] == true end)
      settle()
      assert_eq(vim.api.nvim_get_current_win(), session.right_win, "focus stays in the diff")

      -- The selected row and a message being written survive.
      vim.api.nvim_buf_set_lines(session.panel.commit_buf, 2, -1, false, { "draft message" })
      vim.api.nvim_set_current_win(session.panel.nav_win)
      for row, model in ipairs(session.panel.rows) do
        if model.entry and model.entry.path == "b.txt" then
          vim.api.nvim_win_set_cursor(session.panel.nav_win, { row, 0 })
        end
      end
      write(root .. "/aa.txt", { "sorts before b" })
      wait("the list grows", function() return names(session):find("aa.txt", 1, true) ~= nil end)
      settle()
      local row = vim.api.nvim_win_get_cursor(session.panel.nav_win)[1]
      assert_eq(session.panel.rows[row].entry.path, "b.txt", "selection follows its file")
      vim.api.nvim_set_current_win(session.panel.commit_win)
      sh(root, "add", "b.txt")
      wait("staged state follows", function()
        return session.panel.stage_states[3] == "staged"
      end)
      settle()
      assert_eq(vim.api.nvim_buf_get_lines(session.panel.commit_buf, 2, -1, false)[1], "draft message",
        "the draft is kept")
      vim.api.nvim_set_current_win(session.right_win)

      -- Unsaved edits hold the file in place when it leaves the list.
      vim.api.nvim_buf_set_lines(session.right_buf, 0, 1, false, { "unsaved" })
      with_notifications(function()
        sh(root, "commit", "-qm", "a and b")
        wait("the update waits", function() return live.status().waiting == true end)
        assert_eq(vim.api.nvim_buf_get_lines(session.right_buf, 0, 1, false)[1], "unsaved", "edits stay on screen")
        vim.api.nvim_buf_call(session.right_buf, function() vim.cmd("silent undo") end)
        vim.bo[session.right_buf].modified = false
        vim.api.nvim_exec_autocmds("BufModifiedSet", { buffer = session.right_buf })
        wait("the list moves on", function() return names(session) == "aa.txt,deep/er/new.txt,yarn.lock" end)
      end)
      settle()

      -- No changes, then changes again.
      sh(root, "add", ".")
      sh(root, "commit", "-qm", "all")
      wait("the view empties", function() return #session.file_queue.entries == 0 end)
      settle()
      write(root .. "/c.txt", { "C" })
      wait("the view fills again", function()
        return names(session) == "c.txt" and text(session.right_buf) == "C"
      end)
      settle()
    end)
    assert_eq(queue_calls, 0, "live reload never runs the blocking queue build")

    -- DiffBandit's own action: checked once more, not repainted.
    local scans = live.stats.scans
    vim.api.nvim_set_current_win(session.right_win)
    session:goto_chunk(1)
    session:stage_hunk()
    local paints = count_calls(session, "replace_sources", function()
      wait("the action is noticed", function() return live.stats.scans > scans end)
      settle()
      scans = live.stats.scans
      vim.wait(600)
    end)
    assert_eq(paints, 0, "our own action does not repaint")
    assert_eq(live.stats.scans, scans, "a scan does not cause another")
    session:close()
    assert_eq(live.status(), nil, "the watcher stops with the session")
  end

  -- The standalone commit panel, and one in a linked worktree.
  do
    local root = repo("panel", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" } })
    local linked = dir .. "/linked"
    sh(root, "worktree", "add", "-q", linked)
    for _, top in ipairs({ root, linked }) do
      write(top .. "/a.txt", { "A" })
      local panel = assert(api.git_panel({ root = top }))
      settle()
      write(top .. "/b.txt", { "B" })
      wait("the panel lists the new change", function() return names(panel) == "a.txt,b.txt" end)
      settle()
      sh(top, "add", "b.txt")
      wait("the panel shows the staged file", function() return panel.panel.stage_states[2] == "staged" end)
      settle()
      panel:close()
    end
    assert_eq(live.status(), nil, "the watcher stops with the panel")
  end

  -- Revision reviews and hidden tabs are not watched.
  do
    local root = repo("rev", { ["a.txt"] = { "a" } })
    write(root .. "/a.txt", { "b" })
    sh(root, "commit", "-qam", "second")
    local session = assert(api.git({ root = root, mode = "rev", base = "HEAD~1", target = "HEAD" }))
    settle()
    assert_eq(#live.status().watches, 0, "a revision review starts no watches")
    session:close()

    write(root .. "/a.txt", { "c" })
    session = assert(api.git({ root = root }))
    settle()
    assert_eq(#live.status().watches > 0, true, "a worktree diff is watched")
    vim.cmd("tabnew")
    vim.wait(50)
    assert_eq(#live.status().watches, 0, "nothing is watched from another tab")
    write(root .. "/a.txt", { "d" })
    vim.cmd("tabclose")
    wait("the view catches up when its tab is entered", function() return text(session.right_buf) == "d" end)
    settle()
    session:close()
  end

  -- Without file events the fallback check finds changes.
  do
    local new_fs_event = uv.new_fs_event
    uv.new_fs_event = function()
      return { start = function() return nil, "ENOSYS" end, stop = function() end,
        close = function() end, is_closing = function() return false end }
    end
    enable({ fallback_interval_ms = 200 })
    local root = repo("fallback", { ["a.txt"] = { "a" }, ["deep/b.txt"] = { "b" } })
    write(root .. "/a.txt", { "A" })
    local session = assert(api.git({ root = root }))
    settle()
    assert_eq(live.status().fallback, 200, "the fallback runs")
    write(root .. "/deep/b.txt", { "B" })
    wait("the fallback finds the change", function() return names(session) == "a.txt,deep/b.txt" end)
    session:close()
    uv.new_fs_event = new_fs_event
  end

  if vim.fn.executable("jj") == 1 then
    enable()
    local root = dir .. "/jj"
    vim.fn.mkdir(root, "p")
    local function jj(...)
      local result = vim.system({ "jj", "--config", "user.name=t", "--config", "user.email=t@example.com", ... },
        { cwd = root, text = true }):wait()
      assert(result.code == 0, result.stderr)
      return result.stdout
    end
    jj("git", "init", ".")
    write(root .. "/a.txt", { "a" })
    jj("commit", "-m", "base")
    write(root .. "/a.txt", { "A" })
    local session = assert(api.git({ root = root }))
    settle()
    local function op()
      return jj("--ignore-working-copy", "op", "log", "--no-graph", "-n", "1", "-T", "id")
    end
    local before = op()
    live.check_now()
    settle()
    assert_eq(op(), before, "idle jj checks record no operations")
    write(root .. "/a.txt", { "AA" })
    wait("a jj diff follows its file", function() return text(session.right_buf) == "AA" end)
    settle()
    write(root .. "/b.txt", { "b" })
    jj("status")
    wait("a file jj snapshotted appears", function() return names(session) == "a.txt,b.txt" end)
    settle()
    session:close()
  end

  if vim.fn.executable("hg") == 1 then
    enable()
    local root = dir .. "/hg"
    vim.fn.mkdir(root, "p")
    local function hg(...)
      local result = vim.system({ "hg", "--config", "ui.username=t", ... }, { cwd = root, text = true }):wait()
      assert(result.code == 0, result.stderr)
    end
    hg("init")
    write(root .. "/a.txt", { "a" })
    hg("add", "a.txt")
    hg("commit", "-m", "base")
    write(root .. "/a.txt", { "A" })
    local session = assert(api.git({ root = root }))
    settle()
    write(root .. "/b.txt", { "b" })
    wait("an hg diff lists a new file", function() return names(session) == "a.txt,b.txt" end, 15000)
    settle()
    session:close()
  end

  api.setup({})
  state_mod._config = saved_config
  vim.fn.delete(dir, "rf")
end
