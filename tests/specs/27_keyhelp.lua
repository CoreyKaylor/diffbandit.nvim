-- Suite: in-view key help (issue #21): mapping descriptions, the g? window,
-- and the header hints. Uses the git fixtures from 20_git_merge.

local keyhelp = require("diffbandit.util.keyhelp")

-- Every DiffBandit mapping in `buf` that `host` installed carries a
-- "DiffBandit: " description, so :map / which-key / g? can explain it.
local function assert_described(buf, label)
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    if map.desc == nil or map.desc:sub(1, #keyhelp.PREFIX) ~= keyhelp.PREFIX then
      error(string.format("%s: mapping %q has no DiffBandit description", label, map.lhs))
    end
  end
end

local function section_names(sections)
  local names = {}
  for _, section in ipairs(sections) do
    names[#names + 1] = section.name
  end
  return table.concat(names, ",")
end

local function find_row(sections, desc)
  for _, section in ipairs(sections) do
    for _, row in ipairs(section.rows) do
      if row.desc == desc then
        return row, section.name
      end
    end
  end
  return nil
end

local function help_lines()
  local win = vim.api.nvim_get_current_win()
  return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), "\n")
end

-- keyhelp: grouping, collapsing, display, and live state.
do
  local buf = vim.api.nvim_create_buf(false, true)
  local base = { buffer = buf }
  vim.keymap.set("n", "]c", function() end, keyhelp.opts(buf, "Hunks", "Next hunk", base))
  vim.keymap.set("n", "<CR>", function() end, keyhelp.opts(buf, "Folder", "Open entry", base))
  vim.keymap.set("n", "o", function() end, keyhelp.opts(buf, "Folder", "Open entry", base))
  vim.keymap.set("n", "<Space>", function() end, keyhelp.opts(buf, "Staging and actions", "Stage", base))
  vim.keymap.set("n", "<<", function() end, keyhelp.opts(buf, "Staging and actions", "Apply right", base))
  vim.keymap.set("n", "g?", function() end, keyhelp.opts(buf, "General", "Show this key help", base))
  vim.keymap.set("n", "x", function() end, { buffer = buf, desc = "someone else's map" })

  local sections = keyhelp.sections(buf)
  assert_eq(section_names(sections), "General,Hunks,Staging and actions,Folder",
    "Help sections follow the canonical order and skip empty ones")
  local open_row = find_row(sections, "Open entry")
  assert_eq(open_row and open_row.keys, "<CR>, o", "Keys sharing a description collapse into one row")
  assert_eq((find_row(sections, "Stage") or {}).keys, "<Space>", "A space lhs displays as <Space>")
  assert_eq((find_row(sections, "Apply right") or {}).keys, "<<", "A < lhs displays as <, not <lt>")
  assert_eq(find_row(sections, "someone else's map"), nil, "Mappings from other plugins are not listed")
  assert_eq(section_names(keyhelp.sections(buf, { "Folder" })), "Folder,General,Hunks,Staging and actions",
    "A view can list its own sections first")

  vim.keymap.del("n", "]c", { buffer = buf })
  assert_eq(find_row(keyhelp.sections(buf), "Next hunk"), nil, "Help lists live mappings, so a removed key disappears")

  assert_eq(keyhelp.hint("g?"), "g? help", "Header hint names the help key")
  assert_eq(keyhelp.hint(false), nil, "A disabled help key shows no hint")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- 2-way git diff: descriptions, g? window, header hint, and the panel.
do
  -- Wide enough for the header to fit the hint next to the path; narrower
  -- headers drop the hint and keep the path.
  local saved_columns = vim.o.columns
  vim.o.columns = 220
  local repo = make_git_repo()
  write_repo_file(repo, "a.txt", { "one", "two" })
  commit_baseline(repo)
  write_repo_file(repo, "a.txt", { "one", "TWO" })
  local queue = assert((git_mod.queue({ root = repo, mode = "all" }, config.git)))
  local loaded = assert((queue.load(1)))
  queue.index = 1
  local session = assert((Session.start({ left = loaded.left, right = loaded.right }, config, {
    queue = queue,
    panel = true,
    panel_initial_selection = 1,
  })))
  state_mod.register(session)

  for _, field in ipairs({ "left_buf", "left_num_buf", "connector_buf", "right_num_buf" }) do
    assert_described(session[field], "Diff " .. field)
  end
  assert_described(session.panel.nav_buf, "Panel file list")

  vim.api.nvim_set_current_win(session.right_win)
  buffer_keymap_callback(session.right_buf, "n", "g?")()
  assert_eq(keyhelp.is_open(), true, "g? in a diff pane opens the key help")
  local text = help_lines()
  assert_eq(text:find("Next hunk", 1, true) ~= nil, true, "Diff help lists hunk navigation")
  assert_eq(text:find("Close this view", 1, true) ~= nil, true, "Diff help lists the close key")
  assert_eq(text:find("Header", 1, true) ~= nil, true, "Diff help explains the compact header fields")
  assert_eq(text:find(":DiffBandit close", 1, true) ~= nil, true, "Help points at the close command")
  keyhelp.close()
  assert_eq(keyhelp.is_open(), false, "The help window closes")

  local header = vim.api.nvim_buf_get_lines(session.right_header_buf, 0, 1, false)[1] or ""
  assert_eq(vim.trim(header):sub(-#"g? help"), "g? help", "The diff header shows the help hint on the right")

  local nav_hint = vim.api.nvim_buf_get_extmarks(session.panel.nav_buf, session.ns, { 0, 0 }, { 0, -1 }, { details = true })
  local found_hint = false
  for _, mark in ipairs(nav_hint) do
    for _, chunk in ipairs((mark[4] or {}).virt_text or {}) do
      found_hint = found_hint or chunk[1] == "g? help"
    end
  end
  assert_eq(found_hint, true, "The panel's first row shows the help hint")

  local label_marks = vim.api.nvim_buf_get_extmarks(session.panel.commit_buf, session.ns, { 1, 0 }, { 1, -1 }, { details = true })
  local label = ""
  for _, mark in ipairs(label_marks) do
    for _, chunk in ipairs((mark[4] or {}).virt_text or {}) do
      label = label .. chunk[1]
    end
  end
  assert_eq(label:find(":w commit", 1, true) ~= nil, true, "The commit message label says how to commit")

  vim.api.nvim_set_current_win(session.panel.nav_win)
  buffer_keymap_callback(session.panel.nav_buf, "n", "g?")()
  text = help_lines()
  assert_eq(text:find("Stage or unstage the selected file", 1, true) ~= nil, true, "Panel help lists file staging")
  assert_eq(text:find("Partly staged", 1, true) ~= nil, true, "Panel help explains the staged symbols")
  keyhelp.close()

  vim.api.nvim_buf_set_lines(session.panel.commit_buf, 2, -1, false, { "" })
  session:close()
  vim.o.columns = saved_columns
end

-- Review hint line follows remapped keys; help_key = false removes help.
do
  local review_config = config_mod.apply({
    navigation = { help_key = false },
    git = { panel = { keys = { focus_diff = "o", close = "Q" } } },
  })
  local fake = {
    config = review_config,
    file_queue = { kind = "git" },
    panel = { mode = "review" },
  }
  assert_eq(panel_mod.review_help(fake), "o focus diff  ]f/[f files  ]c/[c hunks  Q close",
    "The review hint line uses the configured keys and omits a disabled help key")
  fake.config = config
  assert_eq(panel_mod.review_help(fake), "<CR> focus diff  ]f/[f files  ]c/[c hunks  q close  g? help",
    "The default review hint line includes the help key")

  local left = vim.fn.tempname()
  local right = vim.fn.tempname()
  vim.fn.writefile({ "a" }, left)
  vim.fn.writefile({ "b" }, right)
  local session = assert((Session.start({
    left = source_mod.from_file(left, nil, review_config),
    right = source_mod.from_file(right, nil, review_config),
  }, review_config, {})))
  assert_eq(buffer_keymap_callback(session.left_buf, "n", "g?"), nil, "help_key = false leaves g? unmapped")
  session:close()
end

-- Remapping or disabling keys frees <Space>: the amend toggle doesn't move
-- into the panel file list, and false disables a folder key.
do
  local function map_info(buf, lhs)
    local info
    vim.api.nvim_buf_call(buf, function()
      local map = vim.fn.maparg(lhs, "n", false, true)
      info = map.buffer == 1 and map or nil
    end)
    return info
  end

  local function map_desc(buf, lhs)
    local info = map_info(buf, lhs)
    return info and info.desc or nil
  end
  local function start_panel(keys)
    local cfg = config_mod.apply({ git = { panel = { keys = keys } } })
    local repo = make_git_repo()
    write_repo_file(repo, "a.txt", { "one", "two" })
    commit_baseline(repo)
    write_repo_file(repo, "a.txt", { "one", "TWO" })
    local queue = assert((git_mod.queue({ root = repo, mode = "all" }, cfg.git)))
    local loaded = assert((queue.load(1)))
    queue.index = 1
    return assert((Session.start({ left = loaded.left, right = loaded.right }, cfg, {
      queue = queue,
      panel = true,
      panel_initial_selection = 1,
    })))
  end
  local STAGE = "DiffBandit: Stage or unstage the selected file or folder"
  local AMEND = "DiffBandit: Toggle amend mode"

  local session = start_panel({})
  assert_eq(map_desc(session.panel.nav_buf, "<Space>"), STAGE, "By default <Space> stages in the file list")
  assert_eq(map_desc(session.panel.commit_buf, "<Space>"), AMEND, "By default <Space> toggles amend in the commit window")
  session:close()

  session = start_panel({ toggle_stage = "s" })
  assert_eq(map_desc(session.panel.nav_buf, "s"), STAGE, "The remapped stage key is on the file list")
  assert_eq(map_desc(session.panel.nav_buf, "<Space>"), nil,
    "Remapping only toggle_stage leaves <Space> free in the file list")
  assert_eq(map_desc(session.panel.commit_buf, "<Space>"), AMEND, "The default amend key stays on the commit window")
  session:close()

  session = start_panel({ toggle_amend = "<space>" })
  assert_eq(map_desc(session.panel.nav_buf, "<Space>"), STAGE, "Another spelling of the default amend key stays off the file list")
  session:close()

  session = start_panel({ toggle_stage = "s", toggle_amend = "s" })
  assert_eq(map_desc(session.panel.nav_buf, "s"), STAGE, "Stage wins when both file list keys are the same")
  assert_eq(map_desc(session.panel.commit_buf, "s"), AMEND, "A shared key still toggles amend in the commit window")
  session:close()

  session = start_panel({ toggle_stage = "s", toggle_amend = "gA" })
  assert_eq(map_desc(session.panel.nav_buf, "gA"), AMEND, "A custom amend key works in the file list")
  assert_eq(map_desc(session.panel.commit_buf, "gA"), AMEND, "A custom amend key works in the commit window")
  assert_eq(map_desc(session.panel.commit_buf, "<Space>"), nil, "A custom amend key frees <Space>")
  session:close()

  local left_dir = vim.fn.tempname()
  local right_dir = vim.fn.tempname()
  vim.fn.mkdir(left_dir, "p")
  vim.fn.mkdir(right_dir, "p")
  local folder_cfg = config_mod.apply({ folder = { keys = { toggle_expand = false, alternate_toggle_expand = "gt" } } })
  local folder = assert((require("diffbandit.folder").start(left_dir, right_dir, folder_cfg, {})))
  assert_eq(map_desc(folder.left_buf, "<Space>"), nil, "toggle_expand = false leaves <Space> unmapped")
  assert_eq(map_desc(folder.left_buf, "gt"), "DiffBandit: Expand or collapse the directory", "Folder keys can be remapped")
  assert_eq(map_desc(folder.left_buf, "za"), nil, "A remapped folder key replaces its default")
  folder:close()
end

-- Merge resolver mappings are described too.
do
  local repo = make_git_repo()
  local session = assert((merge_mod.start({
    root = repo,
    path = "help_conflict.txt",
    base_lines = { "base" },
    local_lines = { "local" },
    remote_lines = { "remote" },
    result_lines = { "base" },
    conflicts = {},
    non_conflicting = {},
    local_hunks = {},
    remote_hunks = {},
  }, config, {})))
  for _, field in ipairs({ "local_buf", "remote_buf" }) do
    assert_described(session[field], "Merge " .. field)
  end
  vim.api.nvim_set_current_win(session.result_win)
  buffer_keymap_callback(session.result_buf, "n", "g?")()
  local text = help_lines()
  assert_eq(text:find("Accept local (ours) into the result", 1, true) ~= nil, true, "Merge help lists accept actions")
  assert_eq(text:find(":w", 1, true) ~= nil, true, "Merge help explains writing the result")
  keyhelp.close()
  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = session.result_buf })
  session:close()
end

-- Issue #52: navigation.close_key configures the close key across log,
-- branches, stashes, reflog, ops, rebase, keyhelp, and propagates to
-- panel/folder/merge defaults unless explicitly overridden.
do
  local log_view = require("diffbandit.util.log_view")
  local branches_view = require("diffbandit.util.branches_view")
  local stashes_view = require("diffbandit.util.stashes_view")
  local reflog_view = require("diffbandit.util.reflog_view")
  local ops_view = require("diffbandit.util.ops_view")
  local rebase_view = require("diffbandit.util.rebase_view")
  local vcs = require("diffbandit.vcs")

  -- Config helper and propagation checks.
  local custom_cfg = config_mod.apply({ navigation = { close_key = "<C-c>" } })
  assert_eq(config_mod.close_key(custom_cfg), "<C-c>", "close_key helper returns navigation.close_key")
  assert_eq(custom_cfg.git.panel.keys.close, "<C-c>", "panel.keys.close inherits navigation.close_key")
  assert_eq(custom_cfg.folder.keys.close, "<C-c>", "folder.keys.close inherits navigation.close_key")
  assert_eq(custom_cfg.merge.keys.close, "<C-c>", "merge.keys.close inherits navigation.close_key")

  local overridden_cfg = config_mod.apply({
    navigation = { close_key = "<C-c>" },
    git = { panel = { keys = { close = "Q" } }, log = { keys = { close = "X" } } },
    folder = { keys = { close = false } },
    merge = { keys = { close = "q" } },
  })
  assert_eq(overridden_cfg.git.panel.keys.close, "Q", "explicit panel.keys.close overrides navigation.close_key")
  assert_eq(overridden_cfg.folder.keys.close, false, "explicit folder.keys.close = false wins")
  assert_eq(overridden_cfg.merge.keys.close, "q", "explicit merge.keys.close wins")
  assert_eq(config_mod.close_key(overridden_cfg, overridden_cfg.git.log.keys.close), "X",
    "per-view close override wins over navigation.close_key")

  local disabled_cfg = config_mod.apply({ navigation = { close_key = false } })
  assert_eq(config_mod.close_key(disabled_cfg), nil, "navigation.close_key = false disables close key")
  assert_eq(disabled_cfg.git.panel.keys.close, false, "panel inherits disabled close_key")

  -- Prepare a small git repo with two commits and one stash.
  local repo = make_git_repo()
  local function git_run(...)
    local res = vim.system({ "git", "-C", repo, ... }, { text = true }):wait()
    if res.code ~= 0 then
      error("git failed: " .. tostring(res.stderr))
    end
    return vim.trim(res.stdout or "")
  end
  write_repo_file(repo, "f.txt", { "one" })
  git_run("add", "f.txt")
  git_run("commit", "-m", "initial")
  local base_sha = git_run("rev-parse", "HEAD")
  write_repo_file(repo, "f.txt", { "two" })
  git_run("add", "f.txt")
  git_run("commit", "-m", "second")
  write_repo_file(repo, "f.txt", { "wip" })
  git_run("stash", "push", "-m", "wip-stash")

  local function map_info(buf, lhs)
    local info
    vim.api.nvim_buf_call(buf, function()
      local map = vim.fn.maparg(lhs, "n", false, true)
      info = map.buffer == 1 and map or nil
    end)
    return info
  end

  local function map_desc(buf, lhs)
    local info = map_info(buf, lhs)
    return info and info.desc or nil
  end

  local function assert_close_remapped(buf, expected_lhs, label)
    assert_eq(map_desc(buf, "q"), nil, label .. ": default q is not mapped when close_key is customized")
    local desc = map_desc(buf, expected_lhs)
    assert_eq(desc ~= nil and desc:lower():find("close", 1, true) ~= nil, true,
      label .. ": " .. expected_lhs .. " is mapped to close (" .. tostring(desc) .. ")")
  end

  -- 1. log_view respects navigation.close_key and git.log.keys.close
  local lview = assert(log_view.open(custom_cfg, { root = repo, tab = true }))
  assert_close_remapped(lview.buf, "<C-c>", "log_view list")
  if lview.details_buf and vim.api.nvim_buf_is_valid(lview.details_buf) then
    assert_close_remapped(lview.details_buf, "<C-c>", "log_view details")
  end
  -- keyhelp opened from log_view also uses <C-c> instead of q
  buffer_keymap_callback(lview.buf, "n", "g?")()
  assert_eq(keyhelp.is_open(), true, "log_view keyhelp opens")
  local hbuf = vim.api.nvim_get_current_buf()
  assert_eq(map_info(hbuf, "q"), nil, "keyhelp does not bind q when close_key is <C-c>")
  local kh_close = map_info(hbuf, "<C-c>")
  assert_eq(type(kh_close and kh_close.callback), "function", "keyhelp binds configured close_key")
  kh_close.callback()
  assert_eq(keyhelp.is_open(), false, "configured close_key closes keyhelp window")
  lview.close_home()

  local lview_disabled = assert(log_view.open(disabled_cfg, { root = repo, tab = true }))
  assert_eq(map_desc(lview_disabled.buf, "q"), nil, "log_view with close_key=false leaves q unmapped")
  lview_disabled.close_home()

  -- 2. branches_view respects navigation.close_key
  local bview = assert(branches_view.open(custom_cfg, { root = repo }))
  assert_close_remapped(bview.buf, "<C-c>", "branches_view list")
  if bview.details_buf and vim.api.nvim_buf_is_valid(bview.details_buf) then
    assert_close_remapped(bview.details_buf, "<C-c>", "branches_view details")
  end
  bview.close()

  -- 3. stashes_view respects navigation.close_key
  local sview = assert(stashes_view.open(custom_cfg, { root = repo }))
  assert_close_remapped(sview.buf, "<C-c>", "stashes_view list")
  if sview.details_buf and vim.api.nvim_buf_is_valid(sview.details_buf) then
    assert_close_remapped(sview.details_buf, "<C-c>", "stashes_view details")
  end
  sview.close()

  -- 4. reflog_view respects navigation.close_key
  local rview = assert(reflog_view.open(custom_cfg, { root = repo }))
  assert_close_remapped(rview.list_buf, "<C-c>", "reflog_view list")
  if rview.details_buf and vim.api.nvim_buf_is_valid(rview.details_buf) then
    assert_close_remapped(rview.details_buf, "<C-c>", "reflog_view details")
  end
  rview:close()

  -- 5. rebase_view respects navigation.close_key (including legend)
  local rbview = assert(rebase_view.open(custom_cfg, { root = repo, base = base_sha }))
  assert_close_remapped(rbview.buf, "<C-c>", "rebase_view plan")
  if rbview.details_buf and vim.api.nvim_buf_is_valid(rbview.details_buf) then
    assert_close_remapped(rbview.details_buf, "<C-c>", "rebase_view details")
  end
  local legend_line = table.concat(vim.api.nvim_buf_get_lines(rbview.buf, 0, 5, false), "\n")
  assert_eq(legend_line:find("<C-c> cancel", 1, true) ~= nil, true, "rebase_view legend reflects custom close_key")
  rbview.close()

  -- 6. ops_view respects navigation.close_key (stub vcs so test runs even without jj)
  local orig_root, orig_kind, orig_list_ops, orig_op_show =
    vcs.root, vcs.kind_for_path, vcs.list_ops, vcs.op_show
  local ops_ok, ops_err = pcall(function()
    vcs.root = function() return repo end
    vcs.kind_for_path = function() return "jj" end
    vcs.list_ops = function()
      return {
        { id = "abcdef123456", short_id = "abcdef12", user = "tester", timestamp = "now", description = "snapshot", current = true },
      }
    end
    vcs.op_show = function() return { "op details" } end
    local oview = assert(ops_view.open(custom_cfg, { root = repo }))
    assert_close_remapped(oview.list_buf, "<C-c>", "ops_view list")
    if oview.details_buf and vim.api.nvim_buf_is_valid(oview.details_buf) then
      assert_close_remapped(oview.details_buf, "<C-c>", "ops_view details")
    end
    oview:close()
  end)
  vcs.root, vcs.kind_for_path, vcs.list_ops, vcs.op_show =
    orig_root, orig_kind, orig_list_ops, orig_op_show
  if not ops_ok then
    error(ops_err)
  end
end
