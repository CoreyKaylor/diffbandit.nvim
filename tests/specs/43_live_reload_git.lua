-- Live reload in Git sessions and the commit panel: what a background scan
-- must not overwrite, and what it must not miss.
do
  local t = dofile(root .. "/tests/helpers/live.lua").new("live_git")
  local case, eq, wait, settle, write = t.case, t.eq, t.wait, t.settle, t.write
  local live = t.live

  case("a held scan does not replace the list amend mode made", function(open)
    local repo = t.repo("amend", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" }, ["c.txt"] = { "c" } })
    write(repo .. "/b.txt", { "B" })
    t.git(repo, "commit", "-qam", "second")
    write(repo .. "/a.txt", { "A" })
    local session = open(t.api.git_panel({ root = repo }))
    t.in_insert_mode(function()
      local scans = live.stats.scans
      write(repo .. "/c.txt", { "C" })
      wait("a scan runs", function() return live.stats.scans > scans end)
      vim.wait(400)
      session:set_amend_mode(true)
      eq(t.names(session), "a.txt,b.txt,c.txt", "amend list")
    end)
    vim.wait(300)
    settle()
    eq(t.names(session), "a.txt,b.txt,c.txt", "the amend list stays")
    eq(session.file_queue.opts.amend_mode, true, "the queue is still for amending")
  end)

  case("the first edit to a file just switched to is shown", function(open)
    local repo = t.repo("switch", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" } })
    write(repo .. "/a.txt", { "A" })
    write(repo .. "/b.txt", { "B" })
    local session = open(t.api.git({ root = repo, mode = "all" }))
    session:goto_queue_file(2, "top")
    write(repo .. "/b.txt", { "B2" })
    wait("the pane follows", function() return t.text(session.right_buf) == "B2" end)
  end)

  case("a rename or deletion keeps unsaved edits on screen", function(open)
    for _, args in ipairs({ { "mv", "a.txt", "b.txt" }, { "rm", "-qf", "a.txt" } }) do
      local repo = t.repo("rename_" .. args[1], { ["a.txt"] = { "a", "b", "c", "d", "e" } })
      write(repo .. "/a.txt", { "a", "b", "c", "d", "E" })
      local session = open(t.api.git({ root = repo, mode = "all" }))
      local buf = session.right_buf
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "mine" })
      t.git(repo, unpack(args))
      wait(args[1] .. ": the update waits", function() return live.status().waiting == true end)
      eq(vim.api.nvim_win_get_buf(session.right_win), buf, "the edited buffer stays")
      vim.bo[buf].modified = false
      session:close()
    end
  end)

  case("the user is told when a file with unsaved edits changes", function(open)
    local repo = t.repo("unsaved", { ["a.txt"] = { "a" } })
    write(repo .. "/a.txt", { "A" })
    local session = open(t.api.git({ root = repo }))
    vim.api.nvim_buf_set_lines(session.right_buf, 0, -1, false, { "mine" })
    live.check_now()
    settle()
    eq(#t.messages, 0, "no message while the file is the same")
    write(repo .. "/a.txt", { "theirs" })
    wait("one message", function() return #t.messages > 0 end)
    settle()
    eq(#t.messages, 1, "one message for one change")
    eq(t.messages[1]:find("unsaved edits were kept", 1, true) ~= nil, true, "message")
    eq(t.text(session.right_buf), "mine", "edits are kept")
  end)

  case("files Git writes for itself cause no scan", function(open)
    local repo = t.repo("noise", { ["a.txt"] = { "a" } })
    write(repo .. "/a.txt", { "A" })
    local session = open(t.api.git({ root = repo }))
    local scans = live.stats.scans
    write(repo .. "/.git/fsmonitor--daemon/cookies/1-0", "x")
    write(repo .. "/.git/FETCH_HEAD", "x")
    write(repo .. "/.git/index.lock", "x")
    vim.wait(500)
    settle()
    eq(live.stats.scans, scans, "no scan")
    os.remove(repo .. "/.git/index.lock")
    t.git(repo, "add", "a.txt")
    wait("staging is still seen", function() return live.stats.scans > scans end)
    settle()
    eq(session.disposed, false, "session is open")
  end)

  case("the operation banner comes and goes", function(open)
    local repo = t.repo("banner", { ["a.txt"] = { "a" } })
    local head = t.git(repo, "rev-parse", "HEAD")
    write(repo .. "/a.txt", { "A" })
    local function banner(host)
      for _, row in ipairs(host.panel.rows) do
        if row.type == "op_banner" then
          return true
        end
      end
      return false
    end
    local function follows(host, what)
      write(repo .. "/.git/CHERRY_PICK_HEAD", head .. "\n")
      wait(what .. ": the banner appears", function() return banner(host) end)
      settle()
      os.remove(repo .. "/.git/CHERRY_PICK_HEAD")
      wait(what .. ": the banner goes away", function() return not banner(host) end)
      settle()
    end
    local session = open(t.api.git_panel({ root = repo }))
    follows(session, "with changes")
    write(repo .. "/a.txt", { "a" })
    wait("the list empties", function() return #session.file_queue.entries == 0 end)
    settle()
    follows(session, "on a clean tree")
  end)

  case("staged markers follow git add in amend mode", function(open)
    local repo = t.repo("markers", { ["a.txt"] = { "a", "b", "c", "d", "e" } })
    write(repo .. "/a.txt", { "A", "b", "c", "d", "e" })
    t.git(repo, "commit", "-qam", "second")
    write(repo .. "/a.txt", { "A", "b", "c", "d", "E" })
    local session = open(t.api.git_panel({ root = repo }))
    session:set_amend_mode(true)
    settle()
    eq(#session.view.chunks, 2, "the last commit's hunk and a new one")
    eq(session.staged_chunk_states[2], nil, "the new hunk is not staged")
    t.git(repo, "add", "a.txt")
    wait("the marker follows", function() return session.staged_chunk_states[2] == true end)
  end)

  case("the header counts files added around the open one", function(open)
    local repo = t.repo("header", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" }, ["c.txt"] = { "c" } })
    write(repo .. "/b.txt", { "B" })
    local session = open(t.api.git({ root = repo, mode = "all" }))
    local function header()
      return table.concat({ session.status_lines.left, session.status_lines.center, session.status_lines.right }, " ")
    end
    eq(header():find("1/1", 1, true) ~= nil, true, "one file at first")
    write(repo .. "/a.txt", { "A" })
    write(repo .. "/c.txt", { "C" })
    wait("the header follows: " .. header(), function() return header():find("2/3", 1, true) ~= nil end)
  end)

  case("a list held back by edits moves on with the user", function(open)
    local repo = t.repo("waiting", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" } })
    write(repo .. "/a.txt", { "A" })
    write(repo .. "/b.txt", { "B" })
    local session = open(t.api.git({ root = repo, mode = "all" }))
    vim.api.nvim_buf_set_lines(session.right_buf, 0, -1, false, { "mine" })
    t.git(repo, "commit", "-qm", "a", "a.txt")
    wait("the update waits", function() return live.status().waiting == true end)
    settle()
    session:goto_queue_file(2, "top")
    wait("the list is brought up to date", function() return t.names(session) == "b.txt" end)
  end)

  case("scans that keep failing stop until something changes", function(open)
    local repo = t.repo("failing", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" } })
    write(repo .. "/a.txt", { "A" })
    local session = open(t.api.git({ root = repo, mode = "all" }))
    local backend = require("diffbandit.git")
    local scan_async, retry_ms = backend.scan_async, live.failed_retry_ms
    live.failed_retry_ms = 40
    local times = {}
    backend.scan_async = function(_, _, _, callback)
      times[#times + 1] = vim.uv.hrtime() / 1e6
      if #times == 1 then
        error("spawn failed")
      end
      vim.schedule(function() callback(nil, "broken") end)
    end
    local ok, err = pcall(function()
      write(repo .. "/b.txt", { "B" })
      wait("six attempts", function() return #times >= 6 end)
      eq(times[6] - times[5] > 3 * (times[3] - times[2]), true, "attempts get further apart")
      vim.wait(2000)
      eq(#times, 6, "attempts stop")
      eq(#t.messages, 1, "the user is told once")
    end)
    backend.scan_async, live.failed_retry_ms = scan_async, retry_ms
    assert(ok, err)
    write(repo .. "/b.txt", { "B2" })
    wait("a file event starts again", function() return t.names(session) == "a.txt,b.txt" end)
    settle()
    eq(live.status().failures, 0, "failures are forgotten")
  end)

  case("a watch that breaks is replaced", function(open)
    local repo = t.repo("watch", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" } })
    write(repo .. "/a.txt", { "A" })
    local session = open(t.api.git({ root = repo, mode = "all" }))
    live.on_event_for_test(repo, nil, "EIO")
    settle()
    vim.wait(100)
    write(repo .. "/b.txt", { "B" })
    wait("later changes are seen", function() return t.names(session) == "a.txt,b.txt" end)
    settle()
    t.enable({ live_reload = { fallback_interval_ms = 300 } })
    session:close()
    session = open(t.api.git({ root = repo, mode = "all" }))
    for _ = 1, 3 do
      live.on_event_for_test(repo, nil, "EIO")
      settle()
      vim.wait(100)
    end
    eq(live.status().fallback, 300, "the fallback takes over from a watch that keeps breaking")
  end)

  case("an entry keeps its disabled actions until it is loaded again", function(open)
    local repo = t.repo("disabled", { ["a.bin"] = "a\0a\n" })
    write(repo .. "/a.bin", "b\0b\n")
    local session = open(t.api.git({ root = repo }))
    eq(session.file_queue.entries[1].actions_enabled, false, "no actions on a hex view")
    write(repo .. "/a.bin", "text\n")
    local queue = assert(require("diffbandit.git").queue(session.file_queue.opts))
    local second_step = session:live_apply_queue(queue)
    eq(session.file_queue, queue, "the new list is in place")
    eq(queue.entries[1].actions_enabled, false, "no actions while the panes show hex")
    second_step()
    eq(queue.entries[1].classified, true, "loading decides again")
  end)

  case("the disk snapshot belongs to the text in the buffer", function(open)
    local repo = t.repo("snapshot", { ["a.txt"] = { "a" } })
    write(repo .. "/a.txt", { "A" })
    local session = open(t.api.git({ root = repo }))
    local editable = session.right.editable
    require("diffbandit.util.document").update_disk_snapshot(editable)
    t.in_insert_mode(function()
      write(repo .. "/a.txt", { "theirs" })
      local second_step = session:live_apply_queue(assert(require("diffbandit.git").queue(session.file_queue.opts)))
      second_step()
      eq(t.text(vim.fn.bufnr(repo .. "/a.txt")), "A", "the buffer is still old")
      eq(session.right.editable.disk_snapshot, "A\n", "hunk actions can tell that the file changed")
    end)
    wait("the buffer follows", function() return t.text(session.right_buf) == "theirs" end)
    settle()
    eq(session.right.editable.disk_snapshot, "theirs\n", "and then the snapshot does")
  end)

  case("a file that leaves and returns during Insert mode stays open", function(open)
    local repo = t.repo("returns", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" }, ["c.txt"] = { "c" } })
    for _, name in ipairs({ "a", "b", "c" }) do
      write(repo .. "/" .. name .. ".txt", { name:upper() })
    end
    local session = open(t.api.git({ root = repo, mode = "all" }))
    session:goto_queue_file(2, "top")
    settle()
    t.in_insert_mode(function()
      local scans = live.stats.scans
      write(repo .. "/b.txt", { "b" })
      wait("a scan runs", function() return live.stats.scans > scans end)
      vim.wait(500)
      write(repo .. "/b.txt", { "B2" })
      vim.wait(50)
    end)
    wait("the pane follows", function() return t.text(session.right_buf) == "B2" end)
    settle()
    eq(t.names(session), "a.txt,b.txt,c.txt", "the list")
    eq(session.file_queue.entries[session.file_queue_index].path, "b.txt", "the same file is open")
  end)

  case("a list that cannot be built is reported with its reason", function(open)
    local repo = t.repo("unbuildable", { ["a.txt"] = { "a" }, ["b.txt"] = { "b" } })
    write(repo .. "/a.txt", { "A" })
    local session = open(t.api.git({ root = repo, mode = "all" }))
    local backend = require("diffbandit.git")
    local scan_async, retry_ms = backend.scan_async, live.failed_retry_ms
    live.failed_retry_ms = 40
    local builds = 0
    backend.scan_async = function(_, _, _, callback)
      vim.schedule(function()
        callback({
          fingerprint = { "same" },
          build = function()
            builds = builds + 1
            return nil, "no single parent"
          end,
        })
      end)
    end
    local ok, err = pcall(function()
      write(repo .. "/b.txt", { "B" })
      wait("the user is told", function() return #t.messages > 0 end)
      settle()
      eq(t.messages[1]:find("no single parent", 1, true) ~= nil, true, "the reason")
      eq(builds, 2, "one retry")
      live.check_now()
      settle()
      eq(builds, 2, "no build while the repository is the same")
      eq(#t.messages, 1, "one message")
    end)
    backend.scan_async, live.failed_retry_ms = scan_async, retry_ms
    assert(ok, err)
    write(repo .. "/b.txt", { "B2" })
    wait("the list follows again", function() return t.names(session) == "a.txt,b.txt" end)
  end)

  case("the open file is followed when its rename is undone", function(open)
    local repo = t.repo("unrename", { ["m.txt"] = { "a", "b", "c", "d", "e" }, ["p.txt"] = { "p" } })
    write(repo .. "/p.txt", { "P" })
    t.git(repo, "mv", "m.txt", "z.txt")
    write(repo .. "/z.txt", { "a", "b", "c", "d", "E" })
    local session = open(t.api.git({ root = repo, mode = "all" }))
    eq(t.names(session), "p.txt,z.txt", "the renamed file comes last")
    session:goto_queue_file(2, "top")
    settle()
    t.git(repo, "mv", "z.txt", "m.txt")
    wait("the list follows", function() return t.names(session) == "m.txt,p.txt" end)
    settle()
    eq(session.file_queue.entries[session.file_queue_index].path, "m.txt", "the same file is open")
  end)

  t.finish()
end
