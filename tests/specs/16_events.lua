-- Suite: public session events + snapshot getters (integration surface).
--
-- Covers the User autocmds (DiffBanditSessionOpen / DiffBanditSessionClose /
-- DiffBanditFileChanged / DiffBanditQueueChanged) and the snapshot getters
-- (get_session, get_sessions, get_session_files, goto_file) on
-- require("diffbandit").

local events = {}
local group = vim.api.nvim_create_augroup("DiffBanditEventTest", { clear = true })
vim.api.nvim_create_autocmd("User", {
  group = group,
  pattern = "DiffBandit*",
  callback = function(args)
    table.insert(events, { name = args.match, data = args.data })
  end,
})

local function find_event(name)
  for _, e in ipairs(events) do
    if e.name == name then
      return e
    end
  end
  return nil
end

-- (1) Opening a diff session emits DiffBanditSessionOpen after registration.
do
  events = {}
  local diffbandit = require("diffbandit")
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local b1 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b1, 0, -1, false, { "left original" })
  local b2 = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b2, 0, -1, false, { "right original" })
  local session = assert(diffbandit.buffers(b1, b2))

  local open_ev = find_event("DiffBanditSessionOpen")
  assert_eq(open_ev ~= nil, true, "opening a diff session should emit DiffBanditSessionOpen")
  assert_eq(open_ev.data.kind, "diff", "DiffBanditSessionOpen data.kind should be 'diff'")
  assert_eq(open_ev.data.tabpage, session.tabpage, "DiffBanditSessionOpen data.tabpage should match the session tab")
  assert_eq(open_ev.data.id, session.id, "DiffBanditSessionOpen data.id should match the session id")
  assert_eq(open_ev.data.left_buf, session.left_buf, "DiffBanditSessionOpen data.left_buf should match the left buffer")
  assert_eq(open_ev.data.right_buf, session.right_buf, "DiffBanditSessionOpen data.right_buf should match the right buffer")
  assert_eq(open_ev.data.has_left, true, "DiffBanditSessionOpen data.has_left should be true for a diff session")
  assert_eq(open_ev.data.has_right, true, "DiffBanditSessionOpen data.has_right should be true for a diff session")
  assert_eq(open_ev.data.is_left_editable, false, "DiffBanditSessionOpen data.is_left_editable should be false for a read-only left pane")
  assert_eq(open_ev.data.is_right_editable, true, "DiffBanditSessionOpen data.is_right_editable should be true for the editable right buffer")

  -- The open event fires after registration, so get_session() already sees it.
  assert_ne(diffbandit.get_session(session.tabpage), nil, "open event should fire after the session is registered")

  session:close()
  state_mod.sessions = saved_sessions
end

-- (2) session:close() emits DiffBanditSessionClose exactly once.
do
  events = {}
  local session = assert((Session.start({
    left = source_mod.from_lines({ "left" }, nil, "left"),
    right = source_mod.from_lines({ "right" }, nil, "right"),
  }, config, {})))
  local id = session.id
  local tabpage = session.tabpage

  session:close()
  session:close()

  local close_evs = {}
  for _, e in ipairs(events) do
    if e.name == "DiffBanditSessionClose" then
      close_evs[#close_evs + 1] = e
    end
  end
  assert_eq(#close_evs, 1, "closing a session should emit DiffBanditSessionClose exactly once")
  assert_eq(close_evs[1].data.kind, "diff", "DiffBanditSessionClose data.kind should be 'diff'")
  assert_eq(close_evs[1].data.id, id, "DiffBanditSessionClose data.id should match the closed session")
  assert_eq(close_evs[1].data.tabpage, tabpage, "DiffBanditSessionClose data.tabpage should match the closed session")
end

-- (3) get_session() returns a curated copy.
do
  local diffbandit = require("diffbandit")
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local session = assert((Session.start({
    left = source_mod.from_lines({ "one" }, nil, "left"),
    right = source_mod.from_lines({ "two" }, nil, "right"),
  }, config, {})))
  state_mod.register(session)

  assert_eq(type(diffbandit.get_session), "function", "get_session should be a public function")

  local snap = diffbandit.get_session()
  assert_ne(snap, nil, "get_session() should return the current-tab session snapshot")
  assert_eq(snap.id, session.id, "get_session() snapshot id should match the live session")
  assert_eq(snap.tabpage, session.tabpage, "get_session() snapshot tabpage should match the live session")
  assert_eq(snap.kind, "diff", "get_session() snapshot kind should be 'diff'")
  assert_eq(snap.left_buf, session.left_buf, "get_session() snapshot left_buf should match the live session")
  assert_eq(snap.right_buf, session.right_buf, "get_session() snapshot right_buf should match the live session")

  local original_left_buf = session.left_buf
  snap.left_buf = -999
  snap.id = -1
  snap.kind = "mutated"
  assert_eq(session.left_buf, original_left_buf, "mutating the snapshot must not change the live session left_buf")
  assert_ne(session.id, -1, "mutating the snapshot must not change the live session id")

  local snap2 = diffbandit.get_session()
  assert_eq(snap2.left_buf, original_left_buf, "a fresh get_session() should return an unmutated copy")
  assert_eq(snap2.kind, "diff", "a fresh get_session() should keep the original kind")

  session:close()
  state_mod.sessions = saved_sessions
end

-- (4) get_sessions() lists only live, non-disposed hosts, sorted by tabpage.
do
  local diffbandit = require("diffbandit")
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local s1 = assert((Session.start({
    left = source_mod.from_lines({ "a" }, nil, "left"),
    right = source_mod.from_lines({ "b" }, nil, "right"),
  }, config, {})))
  local s2 = assert((Session.start({
    left = source_mod.from_lines({ "c" }, nil, "left"),
    right = source_mod.from_lines({ "d" }, nil, "right"),
  }, config, {})))
  state_mod.register(s1)
  state_mod.register(s2)

  assert_eq(type(diffbandit.get_sessions), "function", "get_sessions should be a public function")

  local list = diffbandit.get_sessions()
  assert_eq(#list, 2, "get_sessions() should list both live sessions")
  assert_eq(list[1].tabpage < list[2].tabpage, true, "get_sessions() should sort snapshots by tabpage")

  s1:close()

  local list2 = diffbandit.get_sessions()
  assert_eq(#list2, 1, "get_sessions() should drop a disposed session")
  assert_eq(list2[1].id, s2.id, "get_sessions() should keep the live session")

  s2:close()
  state_mod.sessions = saved_sessions
end

-- (5) goto_queue_file on a queue-backed session emits DiffBanditFileChanged.
do
  local diffbandit = require("diffbandit")
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local entries = {
    { path = "a.txt", old_path = nil },
    { path = "b.txt", old_path = "a.txt" },
  }
  local queue = {
    kind = "git",
    index = 1,
    entries = entries,
    load = function(i)
      return {
        left = source_mod.from_lines({ entries[i].path }, nil, "left"),
        right = source_mod.from_lines({ entries[i].path }, nil, "right"),
      }
    end,
  }

  events = {}
  local session = assert((Session.start({
    left = source_mod.from_lines({ "a.txt" }, nil, "left"),
    right = source_mod.from_lines({ "a.txt" }, nil, "right"),
  }, config, { queue = queue, chunk_position = "top" })))
  state_mod.register(session)

  local ok = session:goto_queue_file(2, "top")
  assert_eq(ok, true, "goto_queue_file should navigate to the second queue entry")

  local file_ev = find_event("DiffBanditFileChanged")
  assert_eq(file_ev ~= nil, true, "goto_queue_file should emit DiffBanditFileChanged")
  assert_eq(file_ev.data.kind, "diff", "DiffBanditFileChanged data.kind should be 'diff'")
  assert_eq(file_ev.data.path, "b.txt", "DiffBanditFileChanged data.path should be the new file")
  assert_eq(file_ev.data.old_path, "a.txt", "DiffBanditFileChanged data.old_path should be the previous path")
  assert_eq(file_ev.data.file_index, 2, "DiffBanditFileChanged data.file_index should be the new index")
  assert_eq(file_ev.data.file_count, 2, "DiffBanditFileChanged data.file_count should be the queue length")
  assert_eq(file_ev.data.tabpage, session.tabpage, "DiffBanditFileChanged data.tabpage should match the session")
  assert_eq(file_ev.data.id, session.id, "DiffBanditFileChanged data.id should match the session")

  assert_eq(type(diffbandit.get_session_files), "function", "get_session_files should be a public function")
  local files_snap = diffbandit.get_session_files(session.tabpage)
  assert_ne(files_snap, nil, "get_session_files should return a snapshot for a queue-backed session")
  assert_eq(files_snap.file_index, 2, "get_session_files file_index should track the active file")
  assert_eq(files_snap.file_count, 2, "get_session_files file_count should be the queue length")
  assert_eq(files_snap.files[1].path, "a.txt", "get_session_files should list the first entry path")
  assert_eq(files_snap.files[2].path, "b.txt", "get_session_files should list the second entry path")
  assert_eq(files_snap.files[2].old_path, "a.txt", "get_session_files should list the second entry old_path")

  -- Reloading the entry already on screen is not a file change.
  events = {}
  assert_eq(session:goto_queue_file(2, "top"), true, "goto_queue_file should reload the same entry")
  assert_eq(find_event("DiffBanditFileChanged"), nil, "reloading the same entry should not emit DiffBanditFileChanged")

  -- Navigating back is.
  events = {}
  assert_eq(session:goto_queue_file(1, "top"), true, "goto_queue_file should navigate back to the first entry")
  local back_ev = find_event("DiffBanditFileChanged")
  assert_eq(back_ev ~= nil, true, "navigating back should emit DiffBanditFileChanged")
  assert_eq(back_ev.data.path, "a.txt", "DiffBanditFileChanged data.path should be the new file")

  session:close()
  state_mod.sessions = saved_sessions
end

-- (6) merge and folder hosts emit SessionOpen/Close with their kind.
do
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")

  events = {}
  local merge_session = assert((merge_mod.start({
    root = repo,
    path = "merge-events.txt",
    base_lines = { "base" },
    local_lines = { "local" },
    remote_lines = { "remote" },
    result_lines = { "base" },
    conflicts = {},
    non_conflicting = {},
    local_hunks = {},
    remote_hunks = {},
  }, config, {})))

  local merge_open = find_event("DiffBanditSessionOpen")
  assert_eq(merge_open ~= nil, true, "merge_mod.start should emit DiffBanditSessionOpen")
  assert_eq(merge_open.data.kind, "merge", "merge DiffBanditSessionOpen data.kind should be 'merge'")
  assert_eq(merge_open.data.tabpage, merge_session.tabpage, "merge DiffBanditSessionOpen data.tabpage should match")
  assert_eq(merge_open.data.id, merge_session.id, "merge DiffBanditSessionOpen data.id should match")

  local merge_id = merge_session.id
  local merge_tab = merge_session.tabpage
  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = merge_session.result_buf })
  merge_session:close()

  local merge_close = find_event("DiffBanditSessionClose")
  assert_eq(merge_close ~= nil, true, "merging close should emit DiffBanditSessionClose")
  assert_eq(merge_close.data.kind, "merge", "merge DiffBanditSessionClose data.kind should be 'merge'")
  assert_eq(merge_close.data.id, merge_id, "merge DiffBanditSessionClose data.id should match")
  assert_eq(merge_close.data.tabpage, merge_tab, "merge DiffBanditSessionClose data.tabpage should match")

  local left_root = vim.fn.tempname()
  local right_root = vim.fn.tempname()
  vim.fn.mkdir(left_root, "p")
  vim.fn.mkdir(right_root, "p")
  vim.fn.writefile({ "one" }, left_root .. "/a.txt")
  vim.fn.writefile({ "two" }, right_root .. "/a.txt")

  events = {}
  local folder_session = assert((folder_mod.start(left_root, right_root, config, {})))

  local folder_open = find_event("DiffBanditSessionOpen")
  assert_eq(folder_open ~= nil, true, "folder_mod.start should emit DiffBanditSessionOpen")
  assert_eq(folder_open.data.kind, "folder", "folder DiffBanditSessionOpen data.kind should be 'folder'")
  assert_eq(folder_open.data.tabpage, folder_session.tabpage, "folder DiffBanditSessionOpen data.tabpage should match")
  assert_eq(folder_open.data.id, folder_session.id, "folder DiffBanditSessionOpen data.id should match")

  local folder_id = folder_session.id
  local folder_tab = folder_session.tabpage
  folder_session:close()

  local folder_close = find_event("DiffBanditSessionClose")
  assert_eq(folder_close ~= nil, true, "folder close should emit DiffBanditSessionClose")
  assert_eq(folder_close.data.kind, "folder", "folder DiffBanditSessionClose data.kind should be 'folder'")
  assert_eq(folder_close.data.id, folder_id, "folder DiffBanditSessionClose data.id should match")
  assert_eq(folder_close.data.tabpage, folder_tab, "folder DiffBanditSessionClose data.tabpage should match")
end

-- (7) goto_file jumps a queue-backed session to the entry matching a path.
do
  local diffbandit = require("diffbandit")
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local entries = {
    { path = "a.txt" },
    { path = "b.txt", old_path = "old-a.txt" },
  }
  local queue = {
    kind = "git",
    root = "/repo",
    index = 1,
    entries = entries,
    load = function(i)
      return {
        left = source_mod.from_lines({ entries[i].path }, nil, "left"),
        right = source_mod.from_lines({ entries[i].path }, nil, "right"),
      }
    end,
  }

  events = {}
  local session = assert((Session.start({
    left = source_mod.from_lines({ "a.txt" }, nil, "left"),
    right = source_mod.from_lines({ "a.txt" }, nil, "right"),
  }, config, { queue = queue, chunk_position = "top" })))
  state_mod.register(session)

  assert_eq(type(diffbandit.goto_file), "function", "goto_file should be a public function")

  assert_eq(diffbandit.goto_file(session.tabpage, "b.txt"), true, "goto_file should navigate by entry path")
  assert_eq(session.file_queue_index, 2, "goto_file should advance to the matched index")

  local file_ev = find_event("DiffBanditFileChanged")
  assert_ne(file_ev, nil, "goto_file should emit DiffBanditFileChanged")
  assert_eq(file_ev.data.path, "b.txt", "goto_file file-change path should be the target path")

  assert_eq(diffbandit.goto_file(session.tabpage, "old-a.txt"), true, "goto_file should navigate by entry old_path")

  assert_eq(diffbandit.goto_file(session.tabpage, "missing.txt"), false, "goto_file should be false for an unknown path")

  -- An absolute path is normalized against the queue root before matching.
  assert_eq(diffbandit.goto_file(session.tabpage, "/repo/b.txt"), true, "goto_file should match an absolute path")
  assert_eq(session.file_queue_index, 2, "goto_file(absolute) should advance to the matched entry")

  -- Single-argument form defaults to the current tab's session.
  assert_eq(diffbandit.goto_file("a.txt"), true, "goto_file(path) should use the current tab's session")
  assert_eq(session.file_queue_index, 1, "goto_file(path) should advance to the matched entry")

  session:close()
  state_mod.sessions = saved_sessions
end

-- (8) the snapshot exposes git_root and git-relative paths.
do
  local diffbandit = require("diffbandit")
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local left = source_mod.from_lines({ "a" }, "/repo/src/a.txt", "left")
  left.git_relpath = "src/a.txt"
  local right = source_mod.from_lines({ "b" }, "/repo/src/a.txt", "right")
  right.git_relpath = "src/a.txt"
  local queue = {
    kind = "git",
    root = "/repo",
    entries = { { path = "src/a.txt" } },
  }

  local session = assert((Session.start({ left = left, right = right }, config, { queue = queue })))
  state_mod.register(session)

  local snap = diffbandit.get_session(session.tabpage)
  assert_ne(snap, nil, "get_session should return a snapshot")
  assert_eq(snap.git_root, "/repo", "snapshot git_root should be the queue root")
  assert_eq(snap.left_path, "/repo/src/a.txt", "snapshot left_path should be the absolute path")
  assert_eq(snap.left_relpath, "src/a.txt", "snapshot left_relpath should be the source git_relpath")
  assert_eq(snap.right_relpath, "src/a.txt", "snapshot right_relpath should be the source git_relpath")

  session:close()
  state_mod.sessions = saved_sessions
end

-- (9) the merge→diff handoff emits DiffBanditSessionOpen for the new diff
-- session and DiffBanditSessionClose for the merge it replaces.
do
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")

  local entries = {
    { path = "a.txt", status = "M" },
    { path = "b.txt", status = "M" },
  }
  local queue = {
    kind = "git",
    root = repo,
    index = 1,
    entries = entries,
    load = function(i)
      return {
        left = source_mod.from_lines({ entries[i].path }, nil, "left"),
        right = source_mod.from_lines({ entries[i].path }, nil, "right"),
      }
    end,
  }

  local merge_session = assert((merge_mod.start({
    root = repo,
    path = "a.txt",
    base_lines = { "base" },
    local_lines = { "local" },
    remote_lines = { "remote" },
    result_lines = { "base" },
    conflicts = {},
    non_conflicting = {},
    local_hunks = {},
    remote_hunks = {},
  }, config, { queue = queue, queue_index = 1 })))

  events = {}
  local ok = merge_session:goto_queue_file(2, "top")
  assert_eq(ok, true, "merge→diff handoff should navigate to the queue entry")

  local open_ev = find_event("DiffBanditSessionOpen")
  assert_eq(open_ev ~= nil, true, "merge→diff handoff should emit DiffBanditSessionOpen")
  assert_eq(open_ev.data.kind, "diff", "handoff DiffBanditSessionOpen data.kind should be 'diff'")
  assert_eq(open_ev.data.file_index, 2, "handoff DiffBanditSessionOpen data.file_index should be the target index")

  local close_ev = find_event("DiffBanditSessionClose")
  assert_eq(close_ev ~= nil, true, "merge→diff handoff should emit DiffBanditSessionClose for the merge")
  assert_eq(close_ev.data.kind, "merge", "handoff DiffBanditSessionClose data.kind should be 'merge'")

  local new_session = state_mod.sessions[vim.api.nvim_get_current_tabpage()]
  if new_session and not new_session.disposed then
    new_session:close()
  end
end

-- (10) a queue built by the git backend reports vcs = "git".
do
  local diffbandit = require("diffbandit")
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  local function git(args)
    local res = vim.system({ "git", "-C", repo, unpack(args) }, { text = true }):wait()
    assert_eq(res.code, 0, "git " .. table.concat(args, " ") .. " failed: " .. tostring(res.stderr))
  end
  git({ "init" })
  vim.fn.writefile({ "staged line" }, repo .. "/staged.txt")
  git({ "add", "staged.txt" })

  local queue, err = require("diffbandit.vcs").queue({ root = repo, mode = "staged" }, config)
  assert_ne(queue, nil, "git backend should build a staged queue: " .. tostring(err))
  assert_eq(queue.vcs, "git", "the git backend should set vcs = 'git'")

  local session = assert((Session.start({
    left = source_mod.from_lines({ "left" }, nil, "left"),
    right = source_mod.from_lines({ "right" }, nil, "right"),
  }, config, { queue = queue })))
  state_mod.register(session)

  local snap = diffbandit.get_session(session.tabpage)
  assert_eq(snap.vcs, "git", "snapshot vcs should be 'git' for a queue built by the git backend")

  session:close()
  state_mod.sessions = saved_sessions
end

-- (11) refresh_git_queue emits DiffBanditQueueChanged; an emptied queue emits
-- DiffBanditFileChanged with path = nil.
do
  local saved_sessions = state_mod.sessions
  state_mod.sessions = {}

  local entries = {
    { path = "a.txt", status = "M" },
    { path = "b.txt", status = "M" },
  }
  local queue = {
    kind = "git",
    root = "/repo",
    index = 1,
    entries = entries,
    load = function(i)
      return {
        left = source_mod.from_lines({ entries[i].path }, nil, "left"),
        right = source_mod.from_lines({ entries[i].path }, nil, "right"),
      }
    end,
  }

  local session = assert((Session.start({
    left = source_mod.from_lines({ "a.txt" }, nil, "left"),
    right = source_mod.from_lines({ "a.txt" }, nil, "right"),
  }, config, { queue = queue, chunk_position = "top" })))
  state_mod.register(session)

  -- Stub the backend rebuild so the refresh is hermetic (no real git).
  local git_mod = require("diffbandit.git")
  local real_queue = git_mod.queue
  git_mod.queue = function()
    return {
      kind = "git",
      vcs = "git",
      root = "/repo",
      index = 1,
      entries = entries,
      load = queue.load,
    }, nil
  end

  events = {}
  local ok = session:refresh_git_queue("a.txt", {})
  assert_eq(ok, true, "refresh_git_queue should refresh")

  -- The file on screen stayed put: no FileChanged, but the list was rebuilt.
  assert_eq(find_event("DiffBanditFileChanged"), nil, "refreshing while staying on the same file should not emit DiffBanditFileChanged")
  local queue_ev = find_event("DiffBanditQueueChanged")
  assert_eq(queue_ev ~= nil, true, "refresh should emit DiffBanditQueueChanged")
  assert_eq(queue_ev.data.file_count, 2, "DiffBanditQueueChanged data.file_count should be the queue length")
  assert_eq(queue_ev.data.files[1].path, "a.txt", "DiffBanditQueueChanged data.files should list the entries")

  -- When the queue empties, the active file went away.
  git_mod.queue = function()
    return nil, "no git changes"
  end

  events = {}
  ok = session:refresh_git_queue(nil, {})
  assert_eq(ok, true, "an empty refresh should succeed")

  local file_ev = find_event("DiffBanditFileChanged")
  assert_eq(file_ev ~= nil, true, "an emptied queue should emit DiffBanditFileChanged")
  assert_eq(file_ev.data.path, nil, "DiffBanditFileChanged data.path should be nil when the file went away")

  queue_ev = find_event("DiffBanditQueueChanged")
  assert_eq(queue_ev ~= nil, true, "an emptied queue should emit DiffBanditQueueChanged")
  assert_eq(queue_ev.data.file_count, 0, "DiffBanditQueueChanged data.file_count should be 0 for an empty queue")

  git_mod.queue = real_queue
  session:close()
  state_mod.sessions = saved_sessions
end
