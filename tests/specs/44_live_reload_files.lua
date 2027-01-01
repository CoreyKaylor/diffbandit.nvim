-- Live reload in two-file diffs and custom queues, and the jj and hg scans.
do
  local t = dofile(root .. "/tests/helpers/live.lua").new("live_files")
  local case, eq, wait, settle, write = t.case, t.eq, t.wait, t.settle, t.write
  local live, dir = t.live, t.dir

  case("undo works in a file longer than 'undoreload'", function(open)
    local lines = {}
    for index = 1, vim.o.undoreload + 50 do
      lines[index] = "line " .. index
    end
    write(dir .. "/long_l", lines)
    write(dir .. "/long_r", lines)
    local session = open(t.api.files(dir .. "/long_l", dir .. "/long_r"))
    local limit = vim.o.undoreload
    lines[1] = "changed"
    write(dir .. "/long_r", lines)
    local function first() return vim.api.nvim_buf_get_lines(session.right_buf, 0, 1, false)[1] end
    wait("the pane follows", function() return first() == "changed" end)
    settle()
    vim.api.nvim_buf_call(session.right_buf, function() vim.cmd("silent undo") end)
    eq(first(), "line 1", "undo brings the text back")
    eq(vim.o.undoreload, limit, "'undoreload' is restored")
  end)

  case("'autoread' is left as it was", function(open)
    write(dir .. "/auto_l", { "a" })
    write(dir .. "/auto_r", { "b" })
    local session = open(t.api.files(dir .. "/auto_l", dir .. "/auto_r"))
    local function own()
      return vim.api.nvim_buf_call(session.right_buf, function() return vim.api.nvim_eval("&l:autoread") end)
    end
    local before = own()
    write(dir .. "/auto_r", { "c" })
    wait("the pane follows", function() return t.text(session.right_buf) == "c" end)
    settle()
    eq(before, -1, "no buffer-local value at first")
    eq(own(), before, "no buffer-local value afterwards")
  end)

  case("hunk actions work after a reload in Smart View", function(open)
    write(dir .. "/l.json", '{"a": 1, "b": 2}\n')
    write(dir .. "/r.json", '{"a": 1, "b": 3}\n')
    local session = open(t.api.files(dir .. "/l.json", dir .. "/r.json"))
    session:set_structured_view(true)
    eq(session.structured_active, true, "Smart View is on")
    settle()
    write(dir .. "/r.json", '{"a": 1, "b": 4}\n')
    wait("Smart View follows", function() return t.text(session.right_buf):find("4", 1, true) ~= nil end)
    settle()
    session:set_structured_view(false)
    eq(t.text(session.right_buf), '{"a": 1, "b": 4}', "the text pane is current")
    eq(session.right.editable.disk_snapshot, '{"a": 1, "b": 4}\n', "hunk actions compare with the current file")
  end)

  local function queue(name, sides, opts)
    return t.api.open_queue(vim.tbl_extend("force", {
      root = dir .. "/" .. name,
      files = { "one.txt", "two.txt" },
      load = function(entry) return sides(entry) end,
    }, opts or {}))
  end

  case("an editable file previewed in a custom queue follows its file", function(open)
    local top = dir .. "/preview"
    for _, name in ipairs({ "one.txt", "two.txt", "one.txt.old", "two.txt.old" }) do
      write(top .. "/" .. name, { name })
    end
    local session = open(queue("preview", function(entry)
      return { left = { path = entry.path .. ".old", editable = false }, right = "disk" }
    end, { index = 2 }))
    session:goto_queue_file(1, "top", { defer_editable = true })
    eq(session:has_deferred_editable(), true, "the preview does not load the buffer")
    settle()
    write(top .. "/one.txt", { "NEW" })
    wait("the preview follows", function() return t.text(session.right_buf) == "NEW" end)
  end)

  case("a custom queue keeps reloaded text across files", function(open)
    local top = dir .. "/cache"
    for _, name in ipairs({ "one.txt", "two.txt" }) do
      write(top .. "/" .. name, { name })
    end
    local session = open(queue("cache", function(entry)
      return { left = { path = entry.path, editable = false }, right = "text\n" }
    end))
    write(top .. "/one.txt", { "NEW" })
    wait("the pane follows", function() return t.text(session.left_buf) == "NEW" end)
    settle()
    session:goto_queue_file(2, "top")
    session:goto_queue_file(1, "top")
    eq(t.text(session.left_buf), "NEW", "the old text does not come back")
  end)

  case("a filetype the caller chose is kept", function(open)
    write(dir .. "/types/one.lua", { "x = 1" })
    local session = open(t.api.open_queue({
      root = dir .. "/types",
      files = { "one.lua" },
      load = function() return { left = { path = "one.lua", filetype = "python", editable = false }, right = "x\n" } end,
    }))
    eq(vim.bo[session.left_buf].filetype, "python", "filetype at first")
    write(dir .. "/types/one.lua", { "x = 2" })
    wait("the pane follows", function() return t.text(session.left_buf) == "x = 2" end)
    eq(vim.bo[session.left_buf].filetype, "python", "filetype after the reload")
  end)

  case("a file created while its empty buffer is open is read", function(open)
    local path = dir .. "/created.txt"
    vim.cmd("silent edit " .. path)
    local session = open(t.api.orig(0))
    local buf = session.right_buf
    write(path, { "created" })
    wait("both panes follow", function()
      return t.text(buf) == "created" and t.text(session.left_buf) == "created"
    end)
    session:close()

    write(dir .. "/missing/two.txt", { "two" })
    session = open(queue("missing", function() return { left = "x\n", right = "disk" } end))
    write(dir .. "/missing/one.txt", { "created" })
    wait("a custom queue follows", function() return t.text(session.right_buf) == "created" end)
  end)

  case("images reload when binary text is hidden", function(open)
    t.enable({ ui = { hex = { enabled = false } } })
    local function png(width)
      return "\137PNG\r\n\26\n\0\0\0\rIHDR\0\0\0" .. string.char(width) .. "\0\0\0\1\8\6\0\0\0\0\0\0\0"
    end
    write(dir .. "/l.png", png(1))
    write(dir .. "/r.png", png(2))
    local session = open(t.api.files(dir .. "/l.png", dir .. "/r.png"))
    eq(session.right.image_bytes, png(2), "image at first")
    write(dir .. "/r.png", png(3))
    wait("the image follows", function() return session.right.image_bytes == png(3) end)
  end)

  case("hg scans see resolved conflicts and report a failed start", function()
    local hg = require("diffbandit.hg")
    local saved = vim.env.DIFFBANDIT_HG_BIN
    write(dir .. "/hg", '#!/bin/sh\n[ "$2" = resolve ] && cat "' .. dir .. '/resolve"\nexit 0\n')
    vim.fn.setfperm(dir .. "/hg", "rwxr-xr-x")
    local function scan()
      local result
      hg.scan_async(dir, {}, {}, function(found, err) result = { found, err } end)
      wait("the scan ends", function() return result ~= nil end)
      return unpack(result, 1, 2)
    end
    local ok, err = pcall(function()
      vim.env.DIFFBANDIT_HG_BIN = dir .. "/hg"
      write(dir .. "/resolve", { "U conf.txt" })
      local before = assert(scan()).fingerprint
      eq(scan().fingerprint, before, "the same state")
      write(dir .. "/resolve", { "R conf.txt" })
      eq(vim.deep_equal(scan().fingerprint, before), false, "a resolved conflict changes the fingerprint")
      vim.env.DIFFBANDIT_HG_BIN = dir .. "/no-such-hg"
      local found, scan_err = scan()
      eq({ found, scan_err ~= nil }, { nil, true }, "a failed start is reported")
    end)
    vim.env.DIFFBANDIT_HG_BIN = saved
    assert(ok, err)
  end)

  for _, noticed in ipairs({ false, true }) do
    case("undoing unsaved edits shows the change they held back" .. (noticed and " from :checktime" or ""), function(open)
      write(dir .. "/undo_l", { "a" })
      write(dir .. "/undo_r", { "b" })
      local session = open(t.api.files(dir .. "/undo_l", dir .. "/undo_r"))
      local buf = session.right_buf
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mine" })
      write(dir .. "/undo_r", { "theirs" })
      wait("the user is told", function() return #t.messages > 0 end)
      settle()
      if noticed then
        vim.cmd("silent! checktime " .. buf)
      end
      eq(t.text(buf), "mine", "edits are kept")
      vim.api.nvim_buf_call(buf, function() vim.cmd("silent undo") end)
      -- Headless Neovim does not redraw, which is when this event fires.
      vim.api.nvim_exec_autocmds("BufModifiedSet", { buffer = buf })
      wait("the change shows", function() return t.text(buf) == "theirs" end)
      settle()
      eq(#t.messages, 1, "one message")
    end)
  end

  case("line endings, byte order mark and encoding follow the file", function(open)
    write(dir .. "/format_l", { "a" })
    write(dir .. "/format_r", { "b" })
    local session = open(t.api.files(dir .. "/format_l", dir .. "/format_r"))
    local buf = session.right_buf
    for _, step in ipairs({
      { "one\r\ntwo\r\n", "one|two", "dos", false },
      { "one\nthree\n", "one|three", "unix", false },
      { "\239\187\191one\n", "one", "unix", true },
      { "four\n", "four", "unix", false },
      { "caf\233\n", "caf\195\169", "unix", false, "latin1" },
      { "th\195\169\n", "th\195\169", "unix", false, "utf-8" },
    }) do
      write(dir .. "/format_r", step[1])
      wait("the pane shows " .. step[2], function() return t.text(buf) == step[2] end)
      settle()
      eq(vim.bo[buf].fileformat, step[3], "'fileformat' of " .. step[2])
      eq(vim.bo[buf].bomb, step[4], "'bomb' of " .. step[2])
      if step[5] then
        eq(vim.bo[buf].fileencoding, step[5], "'fileencoding' of " .. step[2])
      end
    end
  end)

  -- A view of one file, from a directory with another file of that name.
  local function follows_one_file(open, top)
    write(top .. "/sub/a.txt", { "other" })
    local cwd = vim.fn.getcwd()
    vim.cmd("edit " .. top .. "/a.txt")
    vim.cmd("cd " .. top .. "/sub")
    local ok, err = pcall(function()
      local session = open(t.api.git({ scope = "current" }))
      write(top .. "/a.txt", { "A2" })
      wait("the pane follows", function() return t.text(session.right_buf) == "A2" end)
      live.check_now()
      settle()
      eq(t.names(session), "a.txt", "the same file is listed")
    end)
    vim.cmd("cd " .. cwd)
    assert(ok, err)
  end

  if vim.fn.executable("hg") == 1 then
    case("hg keeps to the one file a view was opened for", function(open)
      local top = dir .. "/hg_current"
      vim.fn.mkdir(top, "p")
      local function hg(...)
        local result = vim.system({ "hg", "--config", "ui.username=t", ... }, { cwd = top, text = true }):wait()
        assert(result.code == 0, result.stderr)
      end
      hg("init")
      write(top .. "/a.txt", { "a" })
      write(top .. "/b.txt", { "b" })
      hg("commit", "-qAm", "base")
      write(top .. "/a.txt", { "A" })
      follows_one_file(open, top)
    end)
  end

  if vim.fn.executable("jj") == 1 then
    case("jj lists an edit to a tracked file", function(open)
      local top = dir .. "/jj"
      vim.fn.mkdir(top, "p")
      local function jj(...) return t.jj(top, ...) end
      jj("git", "init", ".")
      write(top .. "/a.txt", { "a" })
      write(top .. "/b.txt", { "b" })
      jj("commit", "-m", "base")
      write(top .. "/a.txt", { "A" })
      local session = open(t.api.git({ root = top }))
      eq(t.names(session), "a.txt", "one file at first")
      write(top .. "/b.txt", { "B" })
      wait("the edited file appears", function() return t.names(session) == "a.txt,b.txt" end)
      settle()
    end)

    local function jj_repo(name)
      local top = dir .. "/" .. name
      vim.fn.mkdir(top, "p")
      t.jj(top, "git", "init", ".")
      write(top .. "/a.txt", { "a" })
      write(top .. "/b.txt", { "b" })
      t.jj(top, "commit", "-m", "base")
      return top
    end

    case("jj keeps to the one file a view was opened for", function(open)
      local top = jj_repo("jj_current")
      write(top .. "/a.txt", { "A" })
      follows_one_file(open, top)
    end)

    case("jj watches the shared repository of a second workspace", function()
      local top = jj_repo("jj_main")
      t.jj(top, "workspace", "add", dir .. "/jj_second")
      eq(require("diffbandit.jj").live_watch_paths(dir .. "/jj_second")[1].path,
        top .. "/.jj/repo/op_heads/heads", "the path that file events report")
    end)

    case("a jj view is editable again after a merge", function()
      local jj = require("diffbandit.jj")
      local top = jj_repo("jj_merge")
      for _, side in ipairs({ "one", "two" }) do
        t.jj(top, "new", 'description(substring:"base")', "-m", side)
        write(top .. "/a.txt", { side })
      end
      t.jj(top, "new", 'description(substring:"one")', 'description(substring:"two")', "-m", "merged")
      local queue = assert(jj.queue({ root = top }))
      eq(queue.opts.read_only, true, "a merge is read-only")
      t.jj(top, "new", 'description(substring:"base")', "-m", "after")
      write(top .. "/b.txt", { "B" })
      queue = assert(jj.queue(queue.opts))
      eq(t.names({ file_queue = queue }), "b.txt", "the list")
      eq(queue.opts.read_only, nil, "the view is editable")
    end)
  end

  t.finish()
end
