-- The log reads history a page at a time: on scroll, for a filter's search,
-- and when a review steps past the commits loaded so far.
do
  local diffbandit = require("diffbandit")
  local git_mod = require("diffbandit.git")
  local state = require("diffbandit.state")
  local log_cfg = state.get_config().git.log
  local saved_size = log_cfg.page_size
  log_cfg.page_size = 20

  -- 120 commits, "change 120" the newest and the third "needle", each adding a line to a.txt.
  local repo = make_git_repo()
  local stream, content = {}, ""
  for n = 1, 120 do
    content = content .. "line " .. n .. "\n"
    local subject = n == 3 and "needle" or "change " .. n
    vim.list_extend(stream, {
      "commit refs/heads/paged",
      "committer Pager <pager@example.invalid> " .. (1700000000 + n * 60) .. " +0000",
      "data " .. #subject, subject,
      "M 100644 inline a.txt",
      "data " .. #content, content,
    })
  end
  local import = vim.system({ "git", "-C", repo, "fast-import", "--quiet" },
    { stdin = table.concat(stream, "\n") .. "\n" }):wait()
  assert_eq(import.code, 0, "fast-import builds the history: " .. tostring(import.stderr))
  git_test_command({ "switch", "-q", "paged" }, repo)
  local every = assert(git_mod.log(repo, {}))
  assert_eq(#every, 120, "the history has 120 commits")

  local function subjects(commits)
    return table.concat(vim.tbl_map(function(commit) return commit.subject end, commits), "\n")
  end
  local function settle(browser)
    assert_eq(vim.wait(10000, function()
      return not browser.loading and not browser.stats_loading
    end, 10), true, "the log settles")
  end
  local function header(browser)
    return vim.api.nvim_buf_get_lines(browser.buf, 0, 1, false)[1]
  end
  local function move(browser, row)
    vim.api.nvim_win_set_cursor(browser.win, { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = browser.buf })
  end

  -- Backend: skip and max_count read one page; hashes name what to measure.
  local page
  git_mod.log_async(repo, { skip = 30, max_count = 5 }, function(commits) page = commits end)
  vim.wait(5000, function() return page ~= nil end, 10)
  assert_eq(subjects(page), subjects(vim.list_slice(every, 31, 35)), "log_async reads one page")
  local stats
  git_mod.log_stats_async(repo, { hashes = { every[7].hash, every[120].hash } }, function(s) stats = s end)
  vim.wait(5000, function() return stats ~= nil end, 10)
  assert_eq(vim.tbl_count(stats), 2, "only the named commits are measured")
  assert_eq(stats[every[7].hash].added, 1, "a named commit is measured against its parent")
  assert_eq(stats[every[120].hash].added, 1, "a root commit is measured")

  -- Scrolling.
  vim.cmd("tabnew")
  local browser = assert((diffbandit.git_log({ root = repo })))
  assert_eq(#browser.commits, 20, "the log opens on one page")
  assert_eq(header(browser):find("(20+ ", 1, true) ~= nil, true, "the header says there is more")
  settle(browser)
  local loaded = #browser.commits
  assert_eq(loaded < 120, true, "an idle log does not read the whole history")
  move(browser, loaded + 1)
  local topline = vim.fn.line("w0", browser.win)
  settle(browser)
  assert_eq(#browser.commits > loaded, true, "reaching the end reads older commits")
  assert_eq(vim.api.nvim_win_get_cursor(browser.win)[1], loaded + 1, "the cursor stays on its commit")
  assert_eq(vim.fn.line("w0", browser.win), topline, "the list does not scroll")
  for _ = 1, 20 do
    move(browser, #browser.commits + 1)
    settle(browser)
  end
  assert_eq(subjects(browser.commits), subjects(every), "paging lists every commit once, in order")
  assert_eq(header(browser), "Git Log (120 · HEAD)", "the full history has a plain count")
  assert_eq(vim.tbl_count(browser.stats), 120, "every listed commit is measured")

  -- Rows added a page at a time match the same rows drawn at once.
  local function drawn()
    local marks = vim.tbl_map(function(mark)
      return { mark[2], mark[3], mark[4].end_col, mark[4].hl_group }
    end, vim.api.nvim_buf_get_extmarks(browser.buf, browser.ns, 0, -1, { details = true }))
    return { vim.api.nvim_buf_get_lines(browser.buf, 0, -1, false), marks }
  end
  local paged = drawn()
  browser.refresh()
  settle(browser)
  assert_eq(#browser.commits, 120, "a refresh keeps as many commits as were loaded")
  assert_eq(vim.deep_equal(paged, drawn()), true, "paged rows match a full render")
  browser.close_home()
  vim.wait(1000, function() return browser.disposed end)

  -- A filter searches past the loaded page, and clearing it drops that.
  browser = assert((diffbandit.git_log({ root = repo })))
  settle(browser)
  loaded = #browser.commits
  browser.set_filter("needle")
  settle(browser)
  assert_eq(subjects(browser.commits), "needle", "a filter finds commits not loaded yet")
  browser.set_filter("nosuchcommit")
  settle(browser)
  assert_eq(#browser.commits, 0, "no commit matches")
  assert_eq(vim.api.nvim_buf_get_lines(browser.buf, 1, 2, false)[1]:match("^No commits matching") ~= nil, true,
    "the whole history was searched")
  browser.set_filter("")
  assert_eq(#browser.commits, loaded, "clearing the filter returns to the browsed commits")
  settle(browser)

  -- History that moves between pages is reread, without gaps or repeats.
  git_test_command({ "commit", "-q", "--allow-empty", "-m", "moved on" }, repo)
  move(browser, #browser.commits + 1)
  settle(browser)
  assert_eq(browser.commits[1].subject, "moved on", "a history that moved is read again")
  for index = 2, #browser.commits do
    assert_eq(browser.commits[index].hash, every[index - 1].hash, "reread commit " .. index)
  end
  git_test_command({ "reset", "-q", "--hard", "HEAD~1" }, repo)
  browser.close_home()
  vim.wait(1000, function() return browser.disposed end)

  -- max_count caps the log across pages.
  browser = assert((diffbandit.git_log({ root = repo, max_count = 27 })))
  settle(browser)
  move(browser, #browser.commits + 1)
  settle(browser)
  assert_eq(#browser.commits, 27, "max_count limits the whole log")
  assert_eq(browser.more, false, "nothing is left to read at the cap")
  browser.close_home()
  vim.wait(1000, function() return browser.disposed end)

  -- ]r steps from the last loaded commit to the first one of the next page.
  browser = assert((diffbandit.git_log({ root = repo })))
  settle(browser)
  loaded = #browser.commits
  browser.loading = true -- hold the background page back, as a slow git would
  move(browser, loaded + 1)
  buffer_keymap_callback(browser.buf, "n", "<CR>")()
  local review = state.sessions[vim.api.nvim_get_current_tabpage()]
  assert_eq(review.file_queue.log_walk.index, loaded, "the review opens on the last loaded commit")
  assert_eq(diffbandit.git_log_step(review, 1), true, "]r goes past the loaded commits")
  review = state.sessions[vim.api.nvim_get_current_tabpage()]
  local walk = review.file_queue.log_walk
  assert_eq(walk.commits[walk.index].hash, every[loaded + 1].hash, "]r opens the next older commit")
  review:close()
  vim.wait(1000, function() return browser.disposed end)
  state.unregister_view(browser)
  log_cfg.page_size = saved_size
end
