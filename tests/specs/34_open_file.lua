-- navigation.open_file_key (gf): open the diffed file in a tab of its own.

-- map_line carries a line across hunks from the shown text to the file.
do
  local open_file = require("diffbandit.session.open_file")
  local function ml(h, line)
    local mapped, exact = open_file.map_line(h, line)
    return mapped .. "," .. tostring(exact)
  end
  local function hunks(left, right)
    return (diff.compute_hunks(to_text(left), to_text(right), config.diff))
  end
  -- Two lines inserted at the top shift everything below them.
  local h = hunks({ "a", "b", "c" }, { "x", "y", "a", "b", "c" })
  assert_eq(ml(h, 1), "3,true", "lines below an insertion shift down")
  assert_eq(ml(h, 3), "5,true", "every later line shifts the same")
  -- A deleted line lands on the line that follows it.
  h = hunks({ "a", "b", "c", "d" }, { "a", "d" })
  assert_eq(ml(h, 2), "2,false", "a deleted line lands on the next line")
  assert_eq(ml(h, 4), "2,true", "lines below a deletion shift up")
  -- A changed line lands at the same offset into its replacement.
  h = hunks({ "a", "b", "c", "z" }, { "a", "B", "z" })
  assert_eq(ml(h, 3), "2,false", "a changed line clamps into its replacement")
  assert_eq(ml(h, 4), "3,true", "lines below a shrinking change shift up")
  assert_eq(ml({}, 7), "7,true", "no hunks keeps the line")
end

do
  local diffbandit = require("diffbandit")
  local open_file = require("diffbandit.session.open_file")
  local open_key = config.navigation.open_file_key
  assert_eq(open_key, "gf", "the open-file key defaults to gf")

  local repo = make_git_repo()
  local base = {}
  for i = 1, 20 do
    base[i] = "line " .. i
  end
  write_repo_file(repo, "a.txt", base)
  write_repo_file(repo, "gone.txt", { "bye" })
  commit_baseline(repo)

  local saved_number = vim.o.number
  vim.o.number = true
  local function opened()
    return {
      name = vim.api.nvim_buf_get_name(0),
      line = vim.api.nvim_win_get_cursor(0)[1],
      col = vim.api.nvim_win_get_cursor(0)[2],
    }
  end
  local real = vim.uv.fs_realpath(repo .. "/a.txt")

  -- Working tree: a line inserted at the top, one changed further down.
  local work = vim.deepcopy(base)
  table.insert(work, 1, "new top")
  work[11] = "changed 10"
  write_repo_file(repo, "a.txt", work)
  os.remove(repo .. "/gone.txt")

  local session = assert(diffbandit.git({ root = repo }))
  local diff_tab = vim.api.nvim_get_current_tabpage()
  while session.right.git_relpath ~= "a.txt" do
    assert(session:goto_next_file() ~= false, "the review reaches a.txt")
  end
  assert(buffer_keymap_callback(session.right_buf, "n", open_key), "gf is mapped in the right pane")
  assert(buffer_keymap_callback(session.left_buf, "n", open_key), "gf is mapped in the left pane")

  -- Right pane: the working tree, so the cursor line opens as is.
  vim.api.nvim_set_current_win(session.right_win)
  vim.api.nvim_win_set_cursor(session.right_win, { 15, 3 })
  assert_eq(session:open_file(), true, "gf opens the file from the right pane")
  local tab = vim.api.nvim_get_current_tabpage()
  assert_ne(tab, diff_tab, "the file opens in a new tab")
  local got = opened()
  assert_eq(vim.uv.fs_realpath(got.name), real, "the working-tree file opens")
  assert_eq(got.line .. ":" .. got.col, "15:3", "the cursor line and column carry over")
  assert_eq(vim.wo.winhighlight:find("DiffBandit", 1, true), nil, "the pane's highlights stay behind")
  assert_eq(vim.wo.number, true, "the user's number setting comes back")
  local opened_buf = vim.api.nvim_get_current_buf()
  vim.cmd("tabclose")

  -- Left pane: the HEAD line maps to its working-tree counterpart.
  vim.api.nvim_set_current_tabpage(diff_tab)
  vim.api.nvim_set_current_win(session.left_win)
  vim.api.nvim_win_set_cursor(session.left_win, { 5, 0 })
  assert_eq(session:open_file(), true, "gf opens the file from the left pane")
  assert_eq(opened().line, 6, "a HEAD line opens at its working-tree line")
  vim.cmd("tabclose")

  -- The pane's buffer belongs to the user once opened: closing the diff
  -- keeps it.
  vim.api.nvim_set_current_tabpage(diff_tab)
  session:close()
  assert_eq(vim.api.nvim_buf_is_valid(opened_buf), true, "closing the diff keeps the opened buffer")
  vim.cmd("bwipeout! " .. opened_buf)

  -- A deleted file has nothing in the working tree to open.
  session = assert(diffbandit.git({ root = repo }))
  while session.right.git_relpath ~= "gone.txt" do
    assert(session:goto_next_file() ~= false, "the review reaches gone.txt")
  end
  local tabs = #vim.api.nvim_list_tabpages()
  local target, err = open_file.resolve(session, "right", 1)
  assert_eq(target, nil, "a deleted file does not resolve")
  assert_eq(err, "gone.txt is not in the working tree", "the reason names the file")
  vim.api.nvim_set_current_win(session.right_win)
  assert_eq(session:open_file(), false, "gf on a deleted file opens nothing")
  assert_eq(#vim.api.nvim_list_tabpages(), tabs, "no tab opens for a deleted file")
  session:close()

  -- A commit review: the commit's lines carry to the working tree, which has
  -- moved on since (two more lines at the top).
  vim.fn.writefile(work, repo .. "/a.txt")
  git_test_command({ "add", "a.txt" }, repo)
  git_test_command({ "commit", "-q", "-m", "second" }, repo)
  local later = vim.deepcopy(work)
  table.insert(later, 1, "newer 2")
  table.insert(later, 1, "newer 1")
  vim.fn.writefile(later, repo .. "/a.txt")

  local review = assert((diffbandit.git_commit("HEAD", { root = repo })))
  while review.right.git_relpath ~= "a.txt" do
    assert(review:goto_next_file() ~= false, "the commit review reaches a.txt")
  end
  vim.api.nvim_set_current_win(review.right_win)
  vim.api.nvim_win_set_cursor(review.right_win, { 5, 2 })
  assert_eq(review:open_file(), true, "gf opens the file from a commit review")
  got = opened()
  assert_eq(vim.uv.fs_realpath(got.name), real, "a commit review opens the working-tree file")
  assert_eq(got.line .. ":" .. got.col, "7:2", "the commit's line carries to the working tree")
  vim.cmd("tabclose")

  -- From the commit panel: the first hunk, then the hunk ]c moved to.
  vim.api.nvim_set_current_tabpage(review.tabpage)
  local panel = review.panel
  assert(panel and panel.nav_win, "the commit review has a panel")
  assert(buffer_keymap_callback(panel.nav_buf, "n", open_key), "gf is mapped in the file list")
  for row, model in ipairs(panel.rows) do
    if model.type == "file" and model.entry.path == "a.txt" then
      vim.api.nvim_win_set_cursor(panel.nav_win, { row, 0 })
    end
  end
  vim.api.nvim_set_current_win(panel.nav_win)
  review.current_chunk = 0
  assert_eq(panel_mod.open_file(review), true, "gf in the panel opens the selected file")
  -- Hunk 1 of HEAD~..HEAD is "new top": commit line 1, working-tree line 3.
  assert_eq(opened().line, 3, "the panel opens at the first hunk")
  vim.cmd("tabclose")

  vim.api.nvim_set_current_tabpage(review.tabpage)
  vim.api.nvim_set_current_win(panel.nav_win)
  review:goto_chunk(2)
  vim.api.nvim_set_current_win(panel.nav_win)
  assert_eq(panel_mod.open_file(review), true, "gf in the panel opens the active hunk")
  -- Hunk 2 is "changed 10": commit line 11, working-tree line 13.
  assert_eq(opened().line, 13, "the panel opens at the hunk ]c moved to")
  vim.cmd("tabclose")

  vim.api.nvim_set_current_tabpage(review.tabpage)
  review:close()
  vim.o.number = saved_number
  vim.fn.delete(repo, "rf")
end

-- A file a view loaded outlives the view, and Neovim gives a buffer back the
-- window options it last had: re-showing the file after the diff closes must
-- not bring the pane's look (padding winbar, highlights, no number column,
-- hidden separator) into the user's window.
do
  local diffbandit = require("diffbandit")
  local winbar = require("diffbandit.util.winbar")
  local session_layout = require("diffbandit.session.layout")

  local repo = make_git_repo()
  write_repo_file(repo, "a.txt", { "a", "b", "c" })
  write_repo_file(repo, "b.txt", { "x", "y" })
  commit_baseline(repo)
  write_repo_file(repo, "a.txt", { "a", "B", "c" })
  write_repo_file(repo, "b.txt", { "x", "Y" })

  local saved_number, saved_fcs = vim.o.number, vim.o.fillchars
  vim.o.number = true
  vim.o.fillchars = "vert:|"
  local user_win = vim.api.nvim_get_current_win()

  local session = assert(diffbandit.git({ root = repo }))
  local first = session.right.git_relpath
  -- A breadcrumb bar on one pane puts the blank bar on the other.
  vim.wo[session.left_win].winbar = "crumbs"
  winbar.align(session_layout.winbar_spec(session))
  assert_eq(vim.wo[session.right_win].winbar, winbar.BLANK, "the right pane gets a blank bar")
  local loaded = session.right_buf

  -- Moving through the review swaps buffers in the panes; they keep their look.
  assert(session:goto_next_file() ~= false, "the review moves to the next file")
  assert_ne(session.right.git_relpath, first, "the review shows another file")
  local winhl = vim.wo[session.right_win].winhighlight
  assert(winhl:find("DiffBandit", 1, true), "a pane keeps DiffBandit's highlights across files")
  session:close()

  assert_eq(vim.api.nvim_buf_is_valid(loaded), true, "the loaded file outlives the view")
  vim.api.nvim_set_current_win(user_win)
  vim.cmd("buffer " .. loaded)
  assert_eq(vim.wo.winbar, "", "the pane's blank winbar stays behind")
  assert_eq(vim.wo.winhighlight, "", "the pane's highlights stay behind")
  assert_eq(vim.wo.number, true, "the user's number setting comes back")
  assert_eq(vim.wo.fillchars, "vert:|", "the user's fillchars come back")

  vim.o.number, vim.o.fillchars = saved_number, saved_fcs
  vim.cmd("enew")
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):find(repo, 1, true) then
      pcall(vim.cmd, "bwipeout! " .. buf)
    end
  end
  vim.fn.delete(repo, "rf")
end

-- Issue #63: floating windows opened inside a DiffBandit tab (such as
-- noice.nvim's style="minimal" cmdline popup) must not get global editor
-- options like 'number' enabled by window_options.reset(), while leaked
-- DiffBandit highlight entries are still stripped.
do
  local diffbandit = require("diffbandit")
  local saved_number = vim.o.number
  local saved_rnu = vim.o.relativenumber
  local saved_spell = vim.o.spell
  vim.o.number = true
  vim.o.relativenumber = true
  vim.o.spell = true

  local repo = make_git_repo()
  write_repo_file(repo, "a.txt", { "alpha", "beta" })
  commit_baseline(repo)
  write_repo_file(repo, "a.txt", { "alpha", "BETA" })

  local session = assert(diffbandit.git({ root = repo }))
  vim.api.nvim_set_current_win(session.right_win)

  local float_buf = vim.api.nvim_create_buf(false, true)
  local float_win = vim.api.nvim_open_win(float_buf, false, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 30,
    height = 3,
    style = "minimal",
  })
  assert_eq(vim.wo[float_win].number, false, "minimal float opened in DiffBandit keeps number=false")
  assert_eq(vim.wo[float_win].relativenumber, false, "minimal float opened in DiffBandit keeps relativenumber=false")
  assert_eq(vim.wo[float_win].spell, false, "minimal float opened in DiffBandit keeps spell=false")
  assert_eq(vim.wo[float_win].winhighlight:find("DiffBandit", 1, true), nil,
    "minimal float opened in DiffBandit strips leaked DiffBandit winhighlight entries")
  pcall(vim.api.nvim_win_close, float_win, true)
  pcall(vim.api.nvim_buf_delete, float_buf, { force = true })

  session:close()
  vim.o.number, vim.o.relativenumber, vim.o.spell = saved_number, saved_rnu, saved_spell
  vim.fn.delete(repo, "rf")
end

-- Issue #62: UI chrome windows disable 'spell', while source panes and the
-- editable commit message box keep the user's global 'spell' setting.
do
  local diffbandit = require("diffbandit")
  local saved_spell = vim.o.spell
  vim.o.spell = true

  local repo = make_git_repo()
  write_repo_file(repo, "a.txt", { "alpha", "beta" })
  commit_baseline(repo)
  write_repo_file(repo, "a.txt", { "alpha", "BETA" })

  local session = assert(diffbandit.git({ root = repo }))
  assert(session:show_commit_panel(), "git session opens commit panel")
  for name, win in pairs({
    left_num_win = session.left_num_win,
    right_num_win = session.right_num_win,
    connector_win = session.connector_win,
    left_overview_win = session.left_overview_win,
    right_overview_win = session.right_overview_win,
    left_header_win = session.left_header_win,
    center_header_win = session.center_header_win,
    right_header_win = session.right_header_win,
    panel_nav_win = session.panel and session.panel.nav_win,
  }) do
    if win and vim.api.nvim_win_is_valid(win) then
      assert_eq(vim.wo[win].spell, false, name .. " disables spellcheck")
    end
  end
  assert_eq(vim.wo[session.left_win].spell, true, "source left pane preserves user's spell setting")
  assert_eq(vim.wo[session.right_win].spell, true, "source right pane preserves user's spell setting")
  if session.panel and session.panel.commit_win then
    assert_eq(vim.wo[session.panel.commit_win].spell, true,
      "editable commit message pane preserves user's spell setting")
  end
  session:close()

  -- Review-mode commit panel is read-only metadata and disables spellcheck.
  local review = assert((diffbandit.git_commit("HEAD", { root = repo })))
  assert(review.panel and review.panel.commit_win, "commit review opens a review panel")
  assert_eq(vim.wo[review.panel.nav_win].spell, false, "review panel file list disables spellcheck")
  assert_eq(vim.wo[review.panel.commit_win].spell, false, "review panel details pane disables spellcheck")
  review:close()

  -- Folder diff panes are UI tree listings and disable spellcheck.
  local dir_l = vim.fn.tempname()
  local dir_r = vim.fn.tempname()
  vim.fn.mkdir(dir_l, "p")
  vim.fn.mkdir(dir_r, "p")
  vim.fn.writefile({ "x" }, dir_l .. "/one.txt")
  vim.fn.writefile({ "y" }, dir_r .. "/one.txt")
  local folder = assert(diffbandit.folder_diff(dir_l, dir_r))
  assert_eq(vim.wo[folder.left_win].spell, false, "folder left tree disables spellcheck")
  assert_eq(vim.wo[folder.right_win].spell, false, "folder right tree disables spellcheck")
  assert_eq(vim.wo[folder.gutter_win].spell, false, "folder gutter disables spellcheck")
  folder:close()

  vim.o.spell = saved_spell
  vim.fn.delete(dir_l, "rf")
  vim.fn.delete(dir_r, "rf")
  vim.fn.delete(repo, "rf")
end
