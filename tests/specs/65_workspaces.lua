-- Suite: Git workbench views (Log --all/filter, Branches & Divergence + Fork
-- Graph, Stashes with -u untracked support, and Panel workspace integration).
-- Runs under both DIFFBANDIT_NATIVE=1 and DIFFBANDIT_NATIVE=0.

do
  local diffbandit = require("diffbandit")
  local git_mod = require("diffbandit.git")
  local keyhelp = require("diffbandit.util.keyhelp")
  local graph_overlay = require("diffbandit.util.graph_overlay")

  local function assert_all_described(buf, label)
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
      if map.desc == nil or map.desc:sub(1, #keyhelp.PREFIX) ~= keyhelp.PREFIX then
        error(string.format("%s: mapping %q has no DiffBandit description", label, map.lhs))
      end
    end
  end

  local function buf_text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end

  local function wait_for(predicate, timeout_ms, label)
    local ok = vim.wait(timeout_ms or 2000, predicate, 15)
    assert_eq(ok, true, "timed out waiting for " .. tostring(label))
  end

  -- Fuzzy matcher sanity check
  assert_eq(graph_overlay.fuzzy_matches("", { "anything" }), true, "empty query matches everything")
  assert_eq(graph_overlay.fuzzy_matches("feat auth", { "feature/oauth-login" }), true, "multi-token fuzzy match")
  assert_eq(graph_overlay.fuzzy_matches("zzz", { "feature/oauth-login" }), false, "non-matching token fails")

  -- Build a multi-branch, stashed temporary git repo.
  local repo = make_git_repo()
  local function git_run(...)
    local cmd = { "git", "-C", repo, ... }
    local res = vim.system(cmd, { text = true }):wait()
    if res.code ~= 0 then
      error("git failed (" .. table.concat(cmd, " ") .. "): " .. tostring(res.stderr))
    end
    return res.stdout
  end

  write_repo_file(repo, "app.lua", { "local M = {}", "return M" })
  git_run("add", "app.lua")
  git_run("commit", "-m", "initial commit")
  -- Ensure default branch is named main for deterministic assertions.
  git_run("branch", "-M", "main")

  -- Create feature branch with 2 commits diverging from main.
  git_run("switch", "-c", "feature/oauth")
  write_repo_file(repo, "auth.lua", { "local Auth = {}", "function Auth.login() return true end", "return Auth" })
  git_run("add", "auth.lua")
  git_run("commit", "-m", "feat: add oauth login module")
  write_repo_file(repo, "app.lua", { "local Auth = require('auth')", "local M = { auth = Auth }", "return M" })
  git_run("add", "app.lua")
  git_run("commit", "-m", "feat: wire oauth into app")

  -- Advance main by 1 commit so feature/oauth is +2 ahead, -1 behind.
  git_run("switch", "main")
  write_repo_file(repo, "README.md", { "# Demo", "Main advance" })
  git_run("add", "README.md")
  git_run("commit", "-m", "docs: add readme on main")

  -- Create a stash with both a tracked modification AND an untracked file (-u).
  write_repo_file(repo, "app.lua", { "local M = { wip = true }", "return M" })
  write_repo_file(repo, "notes_untracked.txt", { "draft note 1", "draft note 2" })
  local push_ok, push_msg = git_mod.stash_push(repo, { message = "wip oauth notes", include_untracked = true })
  assert_eq(push_ok, true, "stash_push succeeds: " .. tostring(push_msg))

  -- 1. Git backend: enriched branches & divergence details
  local branches, berr = git_mod.list_branches(repo)
  assert_eq(berr, nil, "list_branches succeeds")
  assert_eq(#branches, 2, "two local branches exist")
  assert_eq(branches[1].name, "main", "current branch sorts first")
  assert_eq(branches[1].current, true, "main is marked current")
  assert_eq(branches[1].subject, "docs: add readme on main", "branch subject populated")
  assert_eq(branches[2].name, "feature/oauth", "feature branch listed second")

  local details, derr = git_mod.branch_details(repo, branches[2])
  assert_eq(derr, nil, "branch_details succeeds")
  assert_eq(details.base_ref, "main", "feature branch base_ref is main")
  assert_eq(details.ahead_base, 2, "feature/oauth is 2 commits ahead of main")
  assert_eq(details.behind_base, 1, "feature/oauth is 1 commit behind main")
  assert_eq(details.is_merged, false, "diverged feature branch is not merged")
  assert_eq(details.merge_base_hash ~= nil and #details.merge_base_hash >= 7, true, "merge-base hash resolved")
  assert_eq(#details.divergence_commits >= 3, true, "divergence mini-DAG includes branch, base, and fork commit")
  assert_eq(#details.changed_files, 2, "feature/oauth changed 2 files vs merge-base")

  -- 2. Git backend: stashes (list, details including -u untracked, stash_queue)
  local stashes, serr = git_mod.list_stashes(repo)
  assert_eq(serr, nil, "list_stashes succeeds")
  assert_eq(#stashes, 1, "one stash created")
  assert_eq(stashes[1].reference, "stash@{0}", "stash ref parsed")
  assert_eq(stashes[1].branch, "main", "stash branch parsed")
  assert_eq(stashes[1].message, "wip oauth notes", "stash message parsed")

  local sdet, sderr = git_mod.stash_details(repo, stashes[1])
  assert_eq(sderr, nil, "stash_details succeeds")
  assert_eq(#sdet.files, 2, "stash_details includes both tracked and -u untracked file")
  local found_tracked, found_untracked = false, false
  for _, f in ipairs(sdet.files) do
    if f.path == "app.lua" then
      found_tracked = true
    elseif f.path == "notes_untracked.txt" and f.untracked then
      found_untracked = true
    end
  end
  assert_eq(found_tracked, true, "stash_details includes tracked modification")
  assert_eq(found_untracked, true, "stash_details includes -u untracked file")

  local squeue, sqerr = git_mod.stash_queue(repo, stashes[1], {}, config.git)
  assert_eq(sqerr, nil, "stash_queue builds cleanly")
  assert_eq(#squeue.entries, 2, "stash_queue contains tracked + untracked entries")
  for idx = 1, #squeue.entries do
    local loaded, lerr = squeue.load(idx)
    assert_eq(lerr, nil, "stash_queue entry " .. idx .. " loads cleanly")
    assert_eq(loaded ~= nil and loaded.right ~= nil, true, "stash_queue entry " .. idx .. " has right source")
  end

  -- 3. Log view: --all toggle, fuzzy filter, connected box-drawing DAG & keyhelp contract
  local log_browser, log_err = diffbandit.git_log({ root = repo })
  assert_eq(log_err, nil, "git_log opens cleanly")
  assert_all_described(log_browser.buf, "Git log buffer")
  local head_count = #log_browser.commits
  assert_eq(head_count, 2, "HEAD log has 2 commits on main")

  log_browser.toggle_all()
  assert_eq(#log_browser.commits, 4, "toggling --all shows all 4 commits across branches")
  local all_log_text = buf_text(log_browser.buf)
  assert_eq(all_log_text:find("all", 1, true) ~= nil, true, "header reflects all scope")
  assert_eq(all_log_text:find("◉", 1, true) ~= nil, true, "Log renders HEAD node glyph in both native and pure-Lua modes")
  local has_rail = all_log_text:find("│", 1, true) ~= nil
    or all_log_text:find("├", 1, true) ~= nil
    or all_log_text:find("─", 1, true) ~= nil
    or all_log_text:find("╯", 1, true) ~= nil
  assert_eq(has_rail, true, "Log renders multi-lane box-drawing rails in both native and pure-Lua modes")

  -- Verify 1:1 parity between pure-Lua DAG and native Rust DAG when native is loaded.
  local lua_gc = graph_overlay._render_cells_lua(log_browser.commits, 0)
  local active_gc = graph_overlay.render_cells(log_browser.commits, 0)
  assert_eq(lua_gc.max_lanes, active_gc.max_lanes, "pure-Lua and active graph max_lanes match")
  assert_eq(#lua_gc.rows, #active_gc.rows, "pure-Lua and active graph row counts match")
  for i = 1, #lua_gc.rows do
    assert_eq(lua_gc.rows[i].text, active_gc.rows[i].text, "graph row " .. i .. " matches native output")
  end

  log_browser.set_filter("oauth")
  assert_eq(#log_browser.commits, 2, "fuzzy filter narrows log to 2 oauth commits")
  assert_eq(buf_text(log_browser.buf):find("/oauth", 1, true) ~= nil, true, "header shows active filter")

  log_browser.set_filter("")
  assert_eq(#log_browser.commits, 4, "clearing filter restores full commit list")
  log_browser.close_home()

  -- 4. Branches workspace: Origin/Divergence, Fork Graph, <CR> diff + return_to, <Space> checkout
  local bview, bverr = diffbandit.git_branches({ root = repo })
  assert_eq(bverr, nil, "git_branches opens cleanly")
  assert_all_described(bview.buf, "Branches list buffer")
  assert_all_described(bview.details_buf, "Branches inspector buffer")
  assert_eq(buf_text(bview.buf):find("Local Branches", 1, true) ~= nil, true, "branches list groups local branches")

  -- Move down to feature/oauth and wait for async inspector to populate.
  buffer_keymap_callback(bview.buf, "n", "j")()
  wait_for(function()
    return buf_text(bview.details_buf):find("Fork Graph", 1, true) ~= nil
  end, 2000, "Branches inspector Fork Graph")
  local insp_text = buf_text(bview.details_buf)
  assert_eq(insp_text:find("[fork]", 1, true) ~= nil, true, "Fork Graph tags merge-base commit with [fork]")
  assert_eq(insp_text:find("+2", 1, true) ~= nil and insp_text:find("-1", 1, true) ~= nil, true,
    "Divergence meter displays +2 and -1 vs main")
  assert_eq(insp_text:find("auth.lua", 1, true) ~= nil, true, "Inspector lists changed files")

  -- Filter works cleanly
  bview.set_filter("oauth")
  assert_eq(buf_text(bview.buf):find("feature/oauth", 1, true) ~= nil, true, "branch filter keeps feature/oauth")
  bview.set_filter("")
  buffer_keymap_callback(bview.buf, "n", "j")()

  -- <CR> opens non-destructive branch comparison with return_to -> Branches workspace
  local btab = bview:tabpage()
  buffer_keymap_callback(bview.buf, "n", "<CR>")()
  local cmp_session = state_mod.sessions[vim.api.nvim_get_current_tabpage()]
  assert_eq(cmp_session ~= nil and not cmp_session.disposed, true, "<CR> in Branches opens DiffBandit comparison")
  assert_eq(cmp_session.return_to ~= nil and cmp_session.return_to.session == bview, true,
    "Comparison carries return_to pointing at Branches workspace")
  cmp_session:close()
  assert_eq(vim.api.nvim_get_current_tabpage(), btab, "Closing comparison returns to Branches tab")

  -- <Space> checks out feature/oauth in-place
  buffer_keymap_callback(bview.buf, "n", " ")()
  assert_eq(git_mod.current_branch(repo), "feature/oauth", "<Space> checks out feature/oauth in-place")
  -- Switch back to main
  buffer_keymap_callback(bview.buf, "n", "j")()
  buffer_keymap_callback(bview.buf, "n", " ")()
  assert_eq(git_mod.current_branch(repo), "main", "<Space> switches back to main")
  bview.close()

  -- 5. Stashes workspace: list, details with untracked file, <CR> diff + return_to
  local sview, sverr = diffbandit.git_stashes({ root = repo })
  assert_eq(sverr, nil, "git_stashes opens cleanly")
  assert_all_described(sview.buf, "Stashes list buffer")
  assert_all_described(sview.details_buf, "Stashes inspector buffer")
  wait_for(function()
    return buf_text(sview.details_buf):find("notes_untracked.txt", 1, true) ~= nil
  end, 2000, "Stashes inspector details")
  local stext = buf_text(sview.details_buf)
  assert_eq(stext:find("[untracked]", 1, true) ~= nil, true, "Stash inspector flags -u untracked files")
  assert_eq(stext:find("app.lua", 1, true) ~= nil, true, "Stash inspector lists tracked files")

  local stab = sview:tabpage()
  buffer_keymap_callback(sview.buf, "n", "<CR>")()
  local stash_session = state_mod.sessions[vim.api.nvim_get_current_tabpage()]
  assert_eq(stash_session ~= nil and not stash_session.disposed, true, "<CR> in Stashes opens DiffBandit stash review")
  assert_eq(stash_session.return_to ~= nil and stash_session.return_to.session == sview, true,
    "Stash review carries return_to pointing at Stashes workspace")
  stash_session:close()
  assert_eq(vim.api.nvim_get_current_tabpage(), stab, "Closing stash review returns to Stashes tab")
  sview.close()

  -- 6. Branch create / delete backend verification
  local cok, cerr = git_mod.create_branch(repo, "temp-branch")
  assert_eq(cok, true, "create_branch succeeds: " .. tostring(cerr))
  assert_eq(git_mod.current_branch(repo), "temp-branch", "create_branch switches to new branch")
  assert_eq((git_mod.checkout_branch(repo, "main")), true, "checkout_branch returns to main")
  local dok, del_err = git_mod.delete_branch(repo, "temp-branch")
  assert_eq(dok, true, "delete_branch succeeds: " .. tostring(del_err))

  -- 7. Panel workspace shortcuts (L/B/S/Z) & single-tab workspace hygiene (no tab sprawl)
  write_repo_file(repo, "app.lua", { "local M = { dirty = true }", "return M" })
  local panel_session, perr = diffbandit.git_panel({ root = repo })
  assert_eq(perr, nil, "git_panel opens cleanly")
  assert_all_described(panel_session.panel.nav_buf, "Panel nav buffer with workspace keys")
  assert_eq(vim.api.nvim_buf_get_name(panel_session.panel.nav_buf):find("diffbandit-changes-", 1, true) ~= nil, true,
    "Panel nav buffer carries a readable name instead of [Scratch]")
  assert_eq(buffer_keymap_callback(panel_session.panel.nav_buf, "n", "B") ~= nil, true, "Panel maps B -> Branches")
  assert_eq(buffer_keymap_callback(panel_session.panel.nav_buf, "n", "S") ~= nil, true, "Panel maps S -> Stashes")
  assert_eq(buffer_keymap_callback(panel_session.panel.nav_buf, "n", "L") ~= nil, true, "Panel maps L -> Log")
  assert_eq(buffer_keymap_callback(panel_session.panel.nav_buf, "n", "Z") ~= nil, true, "Panel maps Z -> Quick Stash")

  local base_tabs = #vim.api.nvim_list_tabpages()
  -- Panel -> B (Branches): +1 workbench tab
  buffer_keymap_callback(panel_session.panel.nav_buf, "n", "B")()
  assert_eq(#vim.api.nvim_list_tabpages(), base_tabs + 1, "Opening Branches adds 1 workbench tab")
  local br_buf = vim.api.nvim_get_current_buf()
  -- Branches -> S (Stashes): replaces Branches tab, tab count unchanged!
  buffer_keymap_callback(br_buf, "n", "S")()
  assert_eq(#vim.api.nvim_list_tabpages(), base_tabs + 1, "Switching Branches -> Stashes reuses single workbench tab")
  local st_buf = vim.api.nvim_get_current_buf()
  -- Stashes -> L (Log): replaces Stashes tab, tab count unchanged!
  buffer_keymap_callback(st_buf, "n", "L")()
  assert_eq(#vim.api.nvim_list_tabpages(), base_tabs + 1, "Switching Stashes -> Log reuses single workbench tab")
  local lg_buf = vim.api.nvim_get_current_buf()
  -- Log -> C (Changes): returns to existing Changes tab and closes workbench tab!
  buffer_keymap_callback(lg_buf, "n", "C")()
  assert_eq(#vim.api.nvim_list_tabpages(), base_tabs, "Returning to Changes closes temporary workbench tab (zero duplicate tabs)")
  assert_eq(vim.api.nvim_get_current_tabpage(), panel_session.tabpage, "C focuses the original Changes panel tab")
  panel_session:close()
end
