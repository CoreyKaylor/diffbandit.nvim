-- Suite: IDE-like Git history tools — Visual Interactive Rebase Planner,
-- Cherry-Pick, Revert, Safe Reset, and Guided Conflict Recovery Banner.
-- Runs under both DIFFBANDIT_NATIVE=1 and DIFFBANDIT_NATIVE=0.

do
  local diffbandit = require("diffbandit")
  local git_mod = require("diffbandit.git")
  local keyhelp = require("diffbandit.util.keyhelp")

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

  local repo = make_git_repo()
  local function git_run(...)
    local cmd = { "git", "-C", repo, ... }
    local res = vim.system(cmd, { text = true }):wait()
    if res.code ~= 0 then
      error("git failed (" .. table.concat(cmd, " ") .. "): " .. tostring(res.stderr))
    end
    return vim.trim(res.stdout or "")
  end

  -- Base commit on main
  write_repo_file(repo, "base.txt", { "base line" })
  git_run("add", "base.txt")
  git_run("commit", "-m", "chore: initial base")
  git_run("branch", "-M", "main")
  local base_sha = git_run("rev-parse", "HEAD")

  -- Create 4 commits on top of base for interactive rebase testing
  write_repo_file(repo, "f1.txt", { "one" })
  git_run("add", "f1.txt")
  git_run("commit", "-m", "feat: commit one")

  write_repo_file(repo, "f2.txt", { "two" })
  git_run("add", "f2.txt")
  git_run("commit", "-m", "feat: commit two")

  write_repo_file(repo, "f3.txt", { "three" })
  git_run("add", "f3.txt")
  git_run("commit", "-m", "wip: fixup three")

  write_repo_file(repo, "f4.txt", { "four (to drop)" })
  git_run("add", "f4.txt")
  git_run("commit", "-m", "temp: commit four to drop")

  write_repo_file(repo, "f5.txt", { "five" })
  git_run("add", "f5.txt")
  git_run("commit", "-m", "feat: commit five")

  -- 1. Visual Interactive Rebase Planner: guardrails, preview, <CR> diff return, and execution
  local rview, rerr = diffbandit.git_rebase(base_sha, { root = repo })
  assert_eq(rerr, nil, "git_rebase opens cleanly")
  assert_all_described(rview.buf, "Rebase planner buffer")
  assert_all_described(rview.details_buf, "Rebase preview/inspector buffer")
  assert_eq(#rview.plan, 5, "rebase plan lists all 5 commits oldest -> newest")
  assert_eq(rview.plan[1].subject, "feat: commit one", "first commit in plan is oldest")
  assert_eq(rview.plan[5].subject, "feat: commit five", "last commit in plan is newest")

  -- Guardrail: first active commit cannot be squashed or fixup'd
  local bad_sq = rview.set_action(1, "squash")
  assert_eq(bad_sq, false, "guardrail prevents squashing the first active commit")
  local bad_fx = rview.set_action(1, "fixup")
  assert_eq(bad_fx, false, "guardrail prevents fixup'ing the first active commit")

  -- Build a rich plan: reword #1, squash #2 with custom message, fixup #3, drop #4, keep #5
  assert_eq((rview.set_action(1, "reword", "feat: unified core")), true, "reword #1 succeeds")
  assert_eq((rview.set_action(2, "squash", "feat: unified core (1+2)")), true, "squash #2 with custom message succeeds")
  assert_eq((rview.set_action(3, "fixup")), true, "fixup #3 succeeds")
  assert_eq((rview.set_action(4, "drop")), true, "drop #4 succeeds")

  local preview, counts = rview.preview_history()
  assert_eq(counts.total, 5, "preview tracks total commits")
  assert_eq(counts.kept, 2, "preview computes 5 -> 2 resulting commits")
  assert_eq(counts.squashed, 1, "preview counts 1 squash")
  assert_eq(counts.fixups, 1, "preview counts 1 fixup")
  assert_eq(counts.dropped, 1, "preview counts 1 drop")
  assert_eq(#preview, 2, "resulting history has 2 commits")
  assert_eq(preview[1].subject, "feat: unified core (1+2)", "preview shows custom squashed subject")
  assert_eq(preview[2].subject, "feat: commit five", "preview keeps commit five")

  local plan_text = buf_text(rview.buf)
  assert_eq(plan_text:find("5 → 2", 1, true) ~= nil, true, "plan header displays Before -> After count")
  assert_eq(plan_text:find("╰─▲", 1, true) ~= nil, true, "plan renders visual squash/fixup fold connector")
  local det_text = buf_text(rview.details_buf)
  assert_eq(det_text:find("Resulting History (5 → 2 commits)", 1, true) ~= nil, true, "right pane displays live Resulting History")

  -- <CR> inspects commit diff and returns cleanly to Rebase Planner on close
  local rtab = rview:tabpage()
  buffer_keymap_callback(rview.buf, "n", "<CR>")()
  local inspect_session = state_mod.sessions[vim.api.nvim_get_current_tabpage()]
  assert_eq(inspect_session ~= nil and not inspect_session.disposed, true, "<CR> in Rebase Planner opens commit diff")
  assert_eq(inspect_session.return_to ~= nil and inspect_session.return_to.session == rview, true,
    "Commit diff carries return_to pointing at Rebase Planner")
  inspect_session:close()
  assert_eq(vim.api.nvim_get_current_tabpage(), rtab, "Closing commit diff returns to Rebase Planner")

  -- Execute rebase non-interactively!
  local exec_ok, exec_msg, exec_conflicted = rview.execute({ skip_confirm = true })
  assert_eq(exec_ok, true, "interactive rebase executed cleanly: " .. tostring(exec_msg))
  assert_eq(exec_conflicted, false, "interactive rebase had no conflicts")

  local after_commits = git_mod.rebase_commits(repo, base_sha)
  assert_eq(#after_commits, 2, "history now has exactly 2 commits above base")
  assert_eq(after_commits[1].subject, "feat: unified core (1+2)", "squashed+reworded commit message applied")
  assert_eq(after_commits[2].subject, "feat: commit five", "fifth commit preserved")
  assert_eq(vim.fn.filereadable(repo .. "/f1.txt"), 1, "f1.txt preserved")
  assert_eq(vim.fn.filereadable(repo .. "/f2.txt"), 1, "f2.txt squashed in")
  assert_eq(vim.fn.filereadable(repo .. "/f3.txt"), 1, "f3.txt fixup'd in")
  assert_eq(vim.fn.filereadable(repo .. "/f4.txt"), 0, "dropped commit's f4.txt removed")
  assert_eq(vim.fn.filereadable(repo .. "/f5.txt"), 1, "f5.txt preserved")

  -- 2. Cherry-pick (commit & --no-commit), Revert, and Safe Reset (soft / mixed / hard)
  git_run("switch", "-c", "side-branch", base_sha)
  write_repo_file(repo, "side.txt", { "from side branch" })
  git_run("add", "side.txt")
  git_run("commit", "-m", "feat: add side file")
  local side_sha = git_run("rev-parse", "HEAD")

  -- Also create a conflicting commit on side-branch touching base.txt
  write_repo_file(repo, "base.txt", { "side branch conflicting line" })
  git_run("add", "base.txt")
  git_run("commit", "-m", "feat: conflicting base edit")
  local conflict_sha = git_run("rev-parse", "HEAD")

  git_run("switch", "main")
  local cp_ok, cp_msg, cp_conf = git_mod.cherry_pick(repo, side_sha)
  assert_eq(cp_ok, true, "cherry-pick succeeds: " .. tostring(cp_msg))
  assert_eq(cp_conf, false, "clean cherry-pick has no conflicts")
  assert_eq(vim.fn.filereadable(repo .. "/side.txt"), 1, "cherry-picked file exists on main")

  -- Revert that cherry-picked commit
  local head_before_revert = git_run("rev-parse", "HEAD")
  local rev_ok, rev_msg, rev_conf = git_mod.revert_commit(repo, head_before_revert)
  assert_eq(rev_ok, true, "revert succeeds: " .. tostring(rev_msg))
  assert_eq(rev_conf, false, "clean revert has no conflicts")
  assert_eq(vim.fn.filereadable(repo .. "/side.txt"), 0, "reverted file removed")

  -- Safe reset: soft keeps changes staged, mixed keeps unstaged, hard discards
  local r_soft_ok = git_mod.reset_branch(repo, head_before_revert, "soft")
  assert_eq(r_soft_ok, true, "reset --soft succeeds")
  assert_eq(git_mod.has_any_staged_changes(repo), true, "reset --soft keeps changes staged")

  local r_hard_ok = git_mod.reset_branch(repo, head_before_revert, "hard")
  assert_eq(r_hard_ok, true, "reset --hard succeeds")
  assert_eq(git_mod.is_worktree_dirty(repo), false, "reset --hard leaves clean worktree")

  -- 3. Guided Conflict Recovery Banner + Continue & Abort
  write_repo_file(repo, "base.txt", { "main branch conflicting line" })
  git_run("add", "base.txt")
  git_run("commit", "-m", "feat: main base edit")

  local c_ok, _, c_conf = git_mod.cherry_pick(repo, conflict_sha)
  assert_eq(c_ok, true, "conflicting cherry-pick returns handled conflict result")
  assert_eq(c_conf, true, "conflicting cherry-pick flags conflicted=true")

  local op = git_mod.in_progress_operation(repo)
  assert_eq(op ~= nil and op.kind == "cherry-pick", true, "in_progress_operation detects cherry-pick")
  assert_eq(op.conflicts, 1, "in_progress_operation counts 1 conflict")

  local panel_session, perr = diffbandit.git_panel({ root = repo })
  assert_eq(perr, nil, "git_panel opens during cherry-pick conflict")
  assert_all_described(panel_session.panel.nav_buf, "Panel nav buffer during conflict recovery")
  local banner_text = buf_text(panel_session.panel.nav_buf)
  assert_eq(banner_text:find("CHERRY-PICK", 1, true) ~= nil, true, "Panel renders CHERRY-PICK recovery banner")
  assert_eq(banner_text:find("[gc] Continue", 1, true) ~= nil, true, "Panel banner shows [gc] Continue guidance")
  assert_eq(banner_text:find("[ga] Abort", 1, true) ~= nil, true, "Panel banner shows [ga] Abort guidance")

  -- Resolve conflict, stage it, and verify Continue completes cherry-pick cleanly!
  write_repo_file(repo, "base.txt", { "resolved both lines" })
  git_run("add", "base.txt")
  local op_ready = git_mod.in_progress_operation(repo)
  assert_eq(op_ready ~= nil and op_ready.conflicts == 0, true, "in_progress_operation sees 0 remaining conflicts")

  local cont_ok, cont_msg, cont_conf = git_mod.operation_continue(repo)
  assert_eq(cont_ok, true, "operation_continue finishes cherry-pick: " .. tostring(cont_msg))
  assert_eq(cont_conf, false, "no further conflicts after continue")
  assert_eq(git_mod.in_progress_operation(repo), nil, "in_progress_operation is nil after completion")
  panel_session:close()

  -- Verify Abort restores cleanly after a rebase conflict
  git_run("switch", "side-branch")
  local rb_ok, _, rb_conf = git_mod.rebase_onto(repo, "main")
  assert_eq(rb_ok, true, "conflicting rebase_onto returns handled conflict")
  assert_eq(rb_conf, true, "conflicting rebase_onto flags conflicted=true")
  local rb_op = git_mod.in_progress_operation(repo)
  assert_eq(rb_op ~= nil and rb_op.kind == "rebase", true, "in_progress_operation detects active rebase")
  local ab_ok, ab_msg = git_mod.operation_abort(repo)
  assert_eq(ab_ok, true, "operation_abort restores cleanly: " .. tostring(ab_msg))
  assert_eq(git_mod.in_progress_operation(repo), nil, "in_progress_operation cleared after abort")

  -- 4. Git Reflog Time Machine (`list_reflog`, `reflog_details`, `create_branch_at`, `:DiffBanditGitReflog`)
  git_run("switch", "main")
  write_repo_file(repo, "treasure.txt", { "never lose this" })
  git_run("add", "treasure.txt")
  git_run("commit", "-m", "feat: treasure commit")
  local lost_sha = git_run("rev-parse", "HEAD")
  git_run("reset", "--hard", "HEAD~1")
  assert_eq(vim.fn.filereadable(repo .. "/treasure.txt"), 0, "treasure.txt dropped by reset --hard")

  local reflog = assert((git_mod.list_reflog(repo, 20)))
  assert_eq(#reflog >= 3, true, "reflog lists recent history movements")
  assert_eq(reflog[1].action_kind, "reset", "top reflog entry classified as reset")
  local lost_entry = nil
  for _, e in ipairs(reflog) do
    if e.hash == lost_sha then
      lost_entry = e
      break
    end
  end
  assert_eq(lost_entry ~= nil, true, "dropped commit appears in reflog")
  local rdet = assert((git_mod.reflog_details(repo, lost_entry)))
  assert_eq(rdet.is_same_as_head, false, "dropped commit differs from current HEAD")
  local saw_treasure = false
  for _, f in ipairs(rdet.delta_vs_head) do
    if f.path == "treasure.txt" then
      saw_treasure = true
    end
  end
  assert_eq(saw_treasure, true, "delta_vs_head highlights treasure.txt recovery")

  -- Non-destructive rescue branch creates branch at lost commit without moving HEAD
  local rb_create_ok, rb_create_msg = git_mod.create_branch_at(repo, "rescue/treasure", lost_sha)
  assert_eq(rb_create_ok, true, "create_branch_at succeeds: " .. tostring(rb_create_msg))
  assert_eq(vim.fn.filereadable(repo .. "/treasure.txt"), 0, "rescue branch does not alter HEAD/worktree")

  -- Open Reflog Time Machine view, verify buffer contents & fuzzy filter
  local rview, rverr = diffbandit.git_reflog({ root = repo })
  assert_eq(rverr, nil, "git_reflog opens Reflog Time Machine cleanly")
  assert_eq(rview and rview.view_kind, "reflog", "view_kind is reflog")
  assert_all_described(rview.list_buf, "Reflog Time Machine list buffer")
  local rtext = buf_text(rview.list_buf)
  assert_eq(rtext:find("[RESET   ]", 1, true) ~= nil, true, "Reflog view shows [RESET   ] pill")
  assert_eq(rtext:find("treasure commit", 1, true) ~= nil, true, "Reflog view lists dropped commit")
  rview.set_filter("treasure")
  local filtered_text = buf_text(rview.list_buf)
  assert_eq(filtered_text:find("treasure commit", 1, true) ~= nil, true, "Reflog fuzzy filter finds dropped commit")
  rview:close()
end
