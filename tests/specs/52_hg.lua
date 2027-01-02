-- Suite: Mercurial (hg) scoped VCS backend + capability-driven UI gating.
-- Part 1 runs hermetically via DIFFBANDIT_HG_BIN so it always executes even
-- when `hg` is not installed locally. Part 2 exercises real `hg` commands
-- whenever `hg` is available on PATH (e.g. in CI).

do
  local vcs = require("diffbandit.vcs")
  local hg = require("diffbandit.hg")
  local diffbandit = require("diffbandit")
  local config_mod = require("diffbandit.config")
  local state_mod = require("diffbandit.state")
  local Session = require("diffbandit.session")
  local actions = require("diffbandit.session.actions")
  local merge_mod = require("diffbandit.merge")
  local log_view = require("diffbandit.util.log_view")
  local branches_view = require("diffbandit.util.branches_view")

  -- 1. Capability table invariants across git, jj, and hg.
  local git_caps = vcs.capabilities("git")
  local jj_caps = vcs.capabilities("jj")
  local hg_caps = vcs.capabilities("hg")
  assert_eq(git_caps.hunk_stage, true, "git supports hunk staging")
  assert_eq(jj_caps.hunk_stage, true, "jj supports hunk staging")
  assert_eq(hg_caps.hunk_stage, false, "hg does not claim hunk staging")
  assert_eq(hg_caps.hunk_discard, true, "hg supports hunk discard to working tree")
  assert_eq(hg_caps.file_stage, true, "hg supports file-level commit panel selection")
  assert_eq(hg_caps.stashes, false, "hg v1 disables stashes")
  assert_eq(hg_caps.reflog, false, "hg v1 disables reflog")
  assert_eq(hg_caps.interactive_rebase, false, "hg v1 disables interactive rebase")
  assert_eq(hg_caps.cherry_pick, true, "hg supports graft (cherry-pick)")
  assert_eq(hg_caps.revert, true, "hg supports backout (revert)")
  assert_eq(vcs.is_no_changes("no hg changes"), true, "vcs.is_no_changes recognizes hg sentinel")

  -- 2. Hermetic hg backend + UI tests via a fake `hg` shim.
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/.hg", "p")
  vim.fn.mkdir(dir .. "/sub", "p")
  vim.fn.writefile({ "line one", "line TWO modified", "line three" }, dir .. "/app.lua")
  vim.fn.writefile({ "renamed content" }, dir .. "/renamed.lua")
  vim.fn.writefile({ "brand new untracked" }, dir .. "/new_file.txt")
  vim.fn.writefile({ "<<<<<<< local", "ours", "=======", "theirs", ">>>>>>> other" }, dir .. "/conflict.txt")

  local call_log = dir .. "/hg_calls.log"
  local state_file = dir .. "/hg_state.txt"
  vim.fn.writefile({ "unresolved" }, state_file)

  local fake_hg = dir .. "/fake_hg.sh"
  local c1 = "1111111111111111111111111111111111111111"
  local c2 = "2222222222222222222222222222222222222222"
  local c3 = "3333333333333333333333333333333333333333"
  local null_node = "0000000000000000000000000000000000000000"

  local script = string.format([=[#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> %q
# Strip leading --noninteractive
if [[ "${1:-}" == "--noninteractive" ]]; then
  shift
fi
sub="${1:-}"
shift || true
case "$sub" in
  root)
    echo %q
    ;;
  branch)
    echo "default"
    ;;
  status)
    if [[ "$*" == *"--change"* ]]; then
      printf 'M app.lua\n'
    elif [[ "$*" == *"--rev"* ]]; then
      printf 'M app.lua\nA renamed.lua\n  old_name.lua\nR old_name.lua\n'
    else
      printf 'M app.lua\nA renamed.lua\n  old_name.lua\nR old_name.lua\n'
      if [[ "$*" == *"-mardu"* ]]; then
        printf '? new_file.txt\n'
      fi
    fi
    ;;
  resolve)
    if [[ "$*" == *"--list"* ]]; then
      if [[ "$(cat %q)" == "unresolved" ]]; then
        printf 'U conflict.txt\n'
      else
        printf 'R conflict.txt\n'
      fi
    elif [[ "$*" == *"-m"* ]]; then
      echo "resolved" > %q
    fi
    ;;
  cat)
    rev=""
    path=""
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == "-r" ]]; then
        rev="$2"; shift 2
      elif [[ "$1" == "--" ]]; then
        path="$2"; shift 2
      else
        path="$1"; shift
      fi
    done
    case "$rev:$path" in
      .:app.lua|%s:app.lua)
        printf 'line one\nline two\nline three\n'
        ;;
      .:old_name.lua|%s:old_name.lua|%s:old_name.lua)
        printf 'original content\n'
        ;;
      "ancestor(p1(), p2()):conflict.txt")
        printf 'base line\n'
        ;;
      "p1():conflict.txt")
        printf 'local line\n'
        ;;
      "p2():conflict.txt")
        printf 'remote line\n'
        ;;
      *)
        exit 1
        ;;
    esac
    ;;
  log)
    if [[ "$*" == *"-r p2() -T {node}"* ]]; then
      : # not merging
    elif [[ "$*" == *"{node}\n"* ]]; then
      if [[ "$*" == *"only("* ]]; then
        echo %q
      elif [[ "$*" == *"ancestor("* ]]; then
        echo %q
      else
        echo %q
      fi
    elif [[ "$*" == *"{desc}"* && "$*" != *"\\x1f"* ]]; then
      printf 'second commit\n'
    elif [[ "$*" == *"{branch} ({node|short})"* ]]; then
      if [[ "$*" == *"p2()"* ]]; then
        echo "feat (333333333333)"
      else
        echo "default (222222222222)"
      fi
    elif [[ "$*" == *"{count(files)}"* ]]; then
      printf '%s\x1f2\x1e%s\x1f1\x1e'
    elif [[ "$*" == *"{author|email}"* ]]; then
      printf '%s\x1fAlice\x1falice@example.com\x1f2026-12-16 10:00 +0000\x1fdefault\x1fmain\x1f\x1f%s %s\x1fsecond commit\nbody line'
    else
      if [[ "$*" == *"-r %s"* || "$*" == *"-r ."* ]]; then
        printf '%s\x1f222222222222\x1f%s %s\x1fAlice\x1f2026-12-16\x1fsecond commit\x1fdefault\x1fmain\x1f\x1fdraft\x1fsecond commit\x1e'
      elif [[ "$*" == *"-r %s"* ]]; then
        printf '%s\x1f111111111111\x1f%s %s\x1fAlice\x1f2026-12-15\x1finitial commit\x1fdefault\x1f\x1f\x1fpublic\x1finitial commit\x1e'
      else
        printf '%s\x1f222222222222\x1f%s %s\x1fAlice\x1f2026-12-16\x1fsecond commit\x1fdefault\x1fmain\x1f\x1fdraft\x1fsecond commit\x1e'
        printf '%s\x1f111111111111\x1f%s %s\x1fAlice\x1f2026-12-15\x1finitial commit\x1fdefault\x1f\x1f\x1fpublic\x1finitial commit\x1e'
      fi
    fi
    ;;
  bookmarks)
    if [[ "$*" == *"-T"* ]]; then
      printf 'main\x1f222222222222\x1fTrue\nfeat\x1f333333333333\x1fFalse\n'
    fi
    ;;
  branches)
    printf 'default\x1f222222222222\n'
    ;;
  add|commit|revert|update|bookmark|merge|graft|backout|pull|push|rm)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
]=],
    call_log, dir, state_file, state_file,
    c2, c2, c1,
    c3, c1, c2,
    c2, c1,
    c2, c1, null_node,
    c2, c2, c1, null_node,
    c1, c1, null_node, null_node,
    c2, c1, null_node,
    c1, null_node, null_node
  )

  vim.fn.writefile(vim.split(script, "\n", { plain = true }), fake_hg)
  vim.fn.setfperm(fake_hg, "rwxr-xr-x")

  local prev_hg = vim.env.DIFFBANDIT_HG_BIN
  vim.env.DIFFBANDIT_HG_BIN = fake_hg

  local ok, err = pcall(function()
    -- Detection of .hg directory & subdirectory.
    assert_eq(vcs.kind_for_path(dir), "hg", "detects .hg root as hg")
    assert_eq(vcs.kind_for_path(dir .. "/sub"), "hg", "detects subdirectory under .hg as hg")
    assert_eq(vcs.root({ root = dir .. "/sub" }), dir, "vcs.root resolves hg root")

    -- Queue builds modified, renamed, untracked, and conflicted entries.
    local queue, qerr = vcs.queue({ root = dir }, config_mod.defaults().git)
    assert_eq(qerr, nil, "hg queue opens cleanly")
    assert_eq(queue.vcs, "hg", "queue tagged with vcs = hg")
    local by_path = {}
    for idx, e in ipairs(queue.entries) do
      by_path[e.path] = { idx = idx, entry = e }
    end
    assert_eq(by_path["app.lua"].entry.status, "M", "modified file detected")
    assert_eq(by_path["renamed.lua"].entry.status, "R", "A + copy source + R folded into rename")
    assert_eq(by_path["renamed.lua"].entry.old_path, "old_name.lua", "rename preserves old_path")
    assert_eq(by_path["new_file.txt"].entry.untracked, true, "untracked file detected")
    assert_eq(by_path["conflict.txt"].entry.unmerged, true, "unresolved merge file detected")

    -- Sources load cleanly and diff session blocks hunk staging while allowing hunk discard.
    local loaded, lerr = queue.load(by_path["app.lua"].idx)
    assert_eq(lerr, nil, "sources_for_entry loads app.lua")
    assert_eq(loaded.left.lines[2], "line two", "left reads parent `.` blob via hg cat")
    assert_eq(loaded.right.lines[2], "line TWO modified", "right reads working tree")

    queue.index = by_path["app.lua"].idx
    local cfg = config_mod.defaults()
    local session = assert(Session.start({ left = loaded.left, right = loaded.right }, cfg, {
      queue = queue,
      panel = true,
      panel_initial_selection = by_path["app.lua"].idx,
    }))
    state_mod.register(session)
    assert_eq(vim.tbl_isempty(actions.staged_chunk_states(session)), true, "staged_chunk_states is empty for hg")

    local stage_ok, stage_err = actions.toggle_stage(session)
    assert_eq(stage_ok, false, "hunk toggle_stage is rejected in hg")
    assert_eq(stage_err:find("Mercurial", 1, true) ~= nil, true, "hunk stage error explains Mercurial unsupported")

    -- Panel hides git-only stash/reflog bindings for hg.
    local function has_buf_map(buf, lhs)
      local found = false
      vim.api.nvim_buf_call(buf, function()
        local m = vim.fn.maparg(lhs, "n", false, true)
        found = m.buffer == 1
      end)
      return found
    end
    assert_eq(has_buf_map(session.panel.nav_buf, "S"), false, "panel omits Stashes keymap in hg")
    assert_eq(has_buf_map(session.panel.nav_buf, "O"), false, "panel omits Reflog keymap in hg")
    assert_eq(has_buf_map(session.panel.nav_buf, "Z"), false, "panel omits quick-stash keymap in hg")
    assert_eq(has_buf_map(session.panel.nav_buf, "L"), true, "panel keeps Log keymap in hg")
    assert_eq(has_buf_map(session.panel.nav_buf, "B"), true, "panel keeps Branches keymap in hg")

    -- Hunk discard STILL works in hg (writes directly to working-tree file).
    session:goto_next_chunk()
    local disc_ok, disc_err = actions.discard(session)
    assert_eq(disc_ok, true, "hunk discard works in hg: " .. tostring(disc_err))
    assert_eq(vim.fn.readfile(dir .. "/app.lua")[2], "line two", "hunk discard restored line in working tree")
    session:close()

    -- 3-way merge conflict_stages + merge_host resolve marks file resolved.
    local stages, serr = vcs.conflict_stages(dir, "conflict.txt")
    assert_eq(serr, nil, "conflict_stages reads ancestor/p1/p2")
    assert_eq(stages.base, "base line\n", "merge base text loaded")
    assert_eq(stages.local_text, "local line\n", "merge p1 text loaded")
    assert_eq(stages.remote, "remote line\n", "merge p2 text loaded")

    local mhost = hg.merge_host()
    local mctx = mhost.context(dir)
    assert_eq(mctx.operation, "hg merge", "merge context reports hg merge")
    assert_eq(mctx.current, "default (222222222222)", "merge current label from p1()")
    assert_eq(mctx.incoming, "feat (333333333333)", "merge incoming label from p2()")

    local res_ok, res_err = mhost.resolve({ root = dir, path = "conflict.txt" }, "merged line\n")
    assert_eq(res_ok, true, "hg merge_host.resolve succeeds: " .. tostring(res_err))
    assert_eq(vim.fn.readfile(dir .. "/conflict.txt")[1], "merged line", "resolved content written to disk")
    assert_eq(vcs.has_unmerged(dir), false, "hg resolve -m cleared unmerged state")

    -- File-level commit panel selection + commit (adds selected untracked file).
    assert_eq((vcs.stage_file(dir, by_path["app.lua"].entry)), true, "stage_file selects app.lua")
    assert_eq((vcs.stage_file(dir, by_path["new_file.txt"].entry)), true, "stage_file selects untracked file")
    assert_eq(vcs.file_stage_state(dir, by_path["app.lua"].entry), "staged", "selected file reports staged")
    assert_eq(vcs.file_stage_state(dir, by_path["renamed.lua"].entry), "unstaged", "unselected file reports unstaged")

    local commit_ok, commit_err = vcs.commit(dir, "feat: test hg commit")
    assert_eq(commit_ok, true, "hg commit succeeds: " .. tostring(commit_err))
    assert_eq(vcs.file_stage_state(dir, by_path["app.lua"].entry), "unstaged", "selection cleared after commit")
    local logged = table.concat(vim.fn.readfile(call_log), "\n")
    assert_eq(logged:find("add -- new_file.txt", 1, true) ~= nil, true, "commit runs hg add on selected untracked files")
    assert_eq(logged:find("commit -m feat: test hg commit -- app.lua new_file.txt", 1, true) ~= nil, true,
      "commit passes selected files to hg commit")

    -- Amend base & last commit message.
    assert_eq(vcs.last_commit_message(dir), "second commit", "last_commit_message reads .")
    assert_eq((vcs.amend_base(dir)), c1, "amend_base returns p1 of draft commit")

    -- .hgignore append adds syntax: glob header once.
    assert_eq((vcs.append_gitignore(dir, "*.tmp")), true, "append_gitignore writes .hgignore")
    local ign = vim.fn.readfile(dir .. "/.hgignore")
    assert_eq(ign[1], "syntax: glob", ".hgignore gets syntax: glob header")
    assert_eq(ign[2], "*.tmp", ".hgignore contains appended pattern")

    -- Log view & branches view honor hg capabilities (no reset/rebase/stashes/reflog keys).
    local lview, lv_err = log_view.open(cfg, { root = dir, tab = true })
    assert_eq(lv_err, nil, "log_view opens for hg")
    assert_eq(has_buf_map(lview.buf, "y"), true, "hg log binds y (graft)")
    assert_eq(has_buf_map(lview.buf, "v"), true, "hg log binds v (backout)")
    assert_eq(has_buf_map(lview.buf, "X"), false, "hg log omits X (git reset)")
    assert_eq(has_buf_map(lview.buf, "i"), false, "hg log omits i (interactive rebase)")
    assert_eq(has_buf_map(lview.buf, "S"), false, "hg log omits S (stashes)")
    assert_eq(has_buf_map(lview.buf, "O"), false, "hg log omits O (reflog)")
    lview.close_home()

    local bview, bv_err = branches_view.open(cfg, { root = dir })
    assert_eq(bv_err, nil, "branches_view opens for hg")
    assert_eq(has_buf_map(bview.buf, "d"), true, "hg branches binds d (delete bookmark)")
    assert_eq(has_buf_map(bview.buf, "D"), false, "hg branches omits D (force delete)")
    assert_eq(has_buf_map(bview.buf, "m"), true, "hg branches binds m (merge)")
    assert_eq(has_buf_map(bview.buf, "r"), false, "hg branches omits r (git rebase)")
    bview.close()

    -- :DiffBandit menu opens cleanly and filters to hg-supported entries.
    local orig_select = vim.ui.select
    local menu_items, menu_prompt
    vim.ui.select = function(items, sel_opts)
      menu_items = items
      menu_prompt = sel_opts and sel_opts.prompt
    end
    local menu_ok, menu_err = pcall(function()
      diffbandit.git_menu({ root = dir })
    end)
    vim.ui.select = orig_select
    assert_eq(menu_ok, true, "git_menu opens cleanly in hg: " .. tostring(menu_err))
    assert_eq(menu_prompt, "DiffBandit Mercurial", "menu prompt uses Mercurial label")
    local menu_ids = {}
    for _, item in ipairs(menu_items or {}) do
      menu_ids[item.id] = true
    end
    assert_eq(menu_ids.changes, true, "hg menu includes changes")
    assert_eq(menu_ids.log, true, "hg menu includes log")
    assert_eq(menu_ids.branches, true, "hg menu includes branches")
    assert_eq(menu_ids.stashes, nil, "hg menu omits stashes")
    assert_eq(menu_ids.reflog, nil, "hg menu omits reflog")
    assert_eq(menu_ids.rebase, nil, "hg menu omits interactive rebase")

    -- Unsupported workspaces fail cleanly with descriptive messages.
    local _, reflog_err = diffbandit.git_reflog({ root = dir })
    assert_eq(reflog_err ~= nil and reflog_err:find("Mercurial", 1, true) ~= nil, true, "reflog reports unsupported for hg")
    local _, stash_err = diffbandit.git_stashes({ root = dir })
    assert_eq(stash_err ~= nil and stash_err:find("Mercurial", 1, true) ~= nil, true, "stashes reports unsupported for hg")
    local _, rebase_err = diffbandit.git_rebase(nil, { root = dir })
    assert_eq(rebase_err ~= nil and rebase_err:find("Mercurial", 1, true) ~= nil, true, "rebase reports unsupported for hg")

    -- Commit review & compare queues work cleanly.
    local cqueue, cq_err = vcs.commit_queue(dir, c2, {}, cfg.git)
    assert_eq(cq_err, nil, "commit_queue works for hg")
    assert_eq(cqueue.vcs, "hg", "commit_queue preserves vcs = hg")
    local cmp_queue, cmp_err = vcs.compare_queue(dir, c1, c2, {}, cfg.git)
    assert_eq(cmp_err, nil, "compare_queue works for hg")
    assert_eq(cmp_queue.vcs, "hg", "compare_queue preserves vcs = hg")

    -- Async VCS callbacks (log_stats_async, commit_details_async, branch_details_async, remotes, toggle_file_stage_async).
    local stats_res
    vcs.log_stats_async(dir, { all = true }, function(s) stats_res = s end)
    assert_eq(vim.wait(2000, function() return stats_res ~= nil end, 15), true, "log_stats_async completes")
    assert_eq(stats_res[c2] and stats_res[c2].files, 2, "log_stats_async parses file count")
    stats_res = nil
    vcs.log_stats_async(dir, { hashes = { c2, c1 } }, function(s) stats_res = s end)
    assert_eq(vim.wait(2000, function() return stats_res ~= nil end, 15), true, "log_stats_async measures named commits")
    assert_eq(vim.tbl_count(stats_res), 2, "log_stats_async measures only the named commits")
    local page_res
    local whole = assert(vcs.log(dir, { all = true }))
    vcs.log_async(dir, { all = true, skip = 1, max_count = 1 }, function(p) page_res = p end)
    assert_eq(vim.wait(2000, function() return page_res ~= nil end, 15), true, "log_async completes")
    assert_eq(#page_res, 1, "log_async reads one page")
    assert_eq(vim.deep_equal(page_res[1], whole[2]), true, "log_async skips the newest commits")

    local det_res
    vcs.commit_details_async(dir, c2, nil, function(d) det_res = d end)
    assert_eq(vim.wait(2000, function() return det_res ~= nil end, 15), true, "commit_details_async completes")
    assert_eq(det_res.author, "Alice", "commit_details_async parses author")
    assert_eq(#(det_res.files or {}), 1, "commit_details_async loads changed files")

    local bdet_res
    vcs.branch_details_async(dir, "feat", function(d) bdet_res = d end)
    assert_eq(vim.wait(2000, function() return bdet_res ~= nil end, 15), true, "branch_details_async completes")
    assert_eq(bdet_res.name, "feat", "branch_details_async returns details")

    local fetch_ok, pull_ok, push_ok
    vcs.fetch_async(dir, function(res) fetch_ok = res end)
    vcs.pull_async(dir, function(res) pull_ok = res end)
    vcs.push_async(dir, {}, function(res) push_ok = res end)
    assert_eq(vim.wait(2000, function() return fetch_ok ~= nil and pull_ok ~= nil and push_ok ~= nil end, 15), true,
      "remote async helpers complete")
    assert_eq(fetch_ok and pull_ok and push_ok, true, "remote async helpers succeed")

    local toggle_done
    vcs.toggle_file_stage_async(dir, by_path["app.lua"].entry, {}, "unstaged", function(res) toggle_done = res end)
    assert_eq(vim.wait(2000, function() return toggle_done ~= nil end, 15), true, "toggle_file_stage_async completes")
    assert_eq(toggle_done, true, "toggle_file_stage_async succeeds")
    vcs.unstage_file(dir, by_path["app.lua"].entry)

    -- Graft & backout wrappers invoke hg graft / hg backout.
    assert_eq((vcs.cherry_pick(dir, c3)), true, "hg graft wrapper succeeds")
    assert_eq((vcs.revert_commit(dir, c2, { no_commit = true })), true, "hg backout wrapper succeeds")
  end)

  vim.env.DIFFBANDIT_HG_BIN = prev_hg
  vim.fn.delete(dir, "rf")
  if not ok then
    error(err)
  end

  do
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    local shim = root .. "/hg.sh"
    vim.fn.writefile({
      "#!/usr/bin/env bash",
      "dir=" .. vim.fn.shellescape(root),
      "shift # --noninteractive",
      'echo "$*" >> "$dir/calls"',
      'if [[ -e "$dir/fail_$1" ]]; then echo "$1 failed" >&2; exit 1; fi',
      'case "$1" in',
      '  status) cat "$dir/status" ;;',
      '  log) cat "$dir/p2" ;;',
      "esac",
    }, shim)
    vim.fn.setfperm(shim, "rwxr-xr-x")
    local saved_hg = vim.env.DIFFBANDIT_HG_BIN
    vim.env.DIFFBANDIT_HG_BIN = shim

    local function given(status, p2)
      for _, path in ipairs({ "a", "b", "gone", "copy", "src" }) do
        hg.unstage_file(root, { path = path })
      end
      vim.fn.writefile(status, root .. "/status")
      vim.fn.writefile({ p2 or "" }, root .. "/p2", "b")
      vim.fn.delete(root .. "/calls")
    end
    local function select_files(...)
      for _, path in ipairs({ ... }) do
        hg.stage_file(root, { path = path })
      end
    end
    local function calls(command)
      local found = {}
      local lines = vim.fn.filereadable(root .. "/calls") == 1 and vim.fn.readfile(root .. "/calls") or {}
      for _, line in ipairs(lines) do
        if vim.split(line, " ")[1] == command then
          found[#found + 1] = line
        end
      end
      return table.concat(found, "; ")
    end

    local shim_ok, shim_err = pcall(function()
      given({ "M a" })
      local ok, err = hg.commit(root, "msg")
      assert_eq(ok, false, "commit with nothing selected is refused")
      assert_eq(err:find("no files selected", 1, true) ~= nil, true, "refusal explains how to select")
      assert_eq(calls("commit"), "", "nothing selected never runs hg commit")

      given({ "! gone" })
      select_files("gone")
      assert_eq((hg.commit(root, "msg")), true, "selected missing file commits")
      assert_eq(calls("remove"), "remove --after -- gone", "missing file is recorded as removed")

      given({ "M a" })
      assert_eq((hg.commit(root, "msg", { amend = true })), true, "amend with nothing selected succeeds")
      assert_eq(calls("commit"), "commit -m msg --amend -X glob:**", "amend with nothing selected is message only")

      given({ "M a", "M b" }, "3333333333333333333333333333333333333333")
      select_files("a")
      local partial_ok, partial_err = hg.commit(root, "msg")
      assert_eq(partial_ok, false, "partial merge commit is refused")
      assert_eq(partial_err:find("merge", 1, true) ~= nil, true, "refusal mentions the merge")
      assert_eq(calls("commit"), "", "partial merge never runs hg commit")
      select_files("b")
      assert_eq((hg.commit(root, "msg")), true, "full merge commit succeeds")
      assert_eq(calls("commit"), "commit -m msg", "merge commit names no files")

      given({ "M src", "A copy", "  src" })
      select_files("copy")
      assert_eq((hg.commit(root, "msg")), true, "copy commits on its own")
      assert_eq(calls("commit"), "commit -m msg -- copy", "unselected copy source stays out")

      given({ "M a" })
      select_files("a", "b")
      hg.file_stage_states(root, { { path = "a" } })
      assert_eq(hg.file_stage_state(root, { path = "b" }), "staged", "selection survives a subset view")
      assert_eq(hg.has_staged_changes(root, "b"), true, "has_staged_changes reads the selection")
      assert_eq(hg.has_any_staged_changes(root), true, "has_any_staged_changes reads the selection")
      local conflict = { path = "a", unmerged = true }
      assert_eq(hg.file_stage_states(root, { conflict })[1], "unstaged", "unmerged entry is unstaged in lists")
      assert_eq(hg.file_stage_state(root, conflict), "unstaged", "unmerged entry is unstaged on its own")

      for _, command in ipairs({ "status", "log" }) do
        given({ "M a" })
        select_files("a")
        vim.fn.writefile({}, root .. "/fail_" .. command)
        local failed_ok, failed_err = hg.commit(root, "msg")
        vim.fn.delete(root .. "/fail_" .. command)
        assert_eq(failed_ok, false, "commit fails when hg " .. command .. " fails")
        assert_eq(failed_err, command .. " failed", "hg " .. command .. " error is reported")
        assert_eq(calls("commit"), "", "failed hg " .. command .. " never commits")
      end
    end)

    vim.env.DIFFBANDIT_HG_BIN = saved_hg
    vim.fn.delete(root, "rf")
    if not shim_ok then
      error(shim_err)
    end
  end

  -- 3. Real Mercurial CLI end-to-end tests (runs automatically when `hg` is on PATH, e.g. CI).
  if vim.fn.executable("hg") == 1 then
    local real_dir = vim.fn.tempname()
    vim.fn.mkdir(real_dir, "p")
    local function hg_run(...)
      local res = vim.system({ "hg", "--noninteractive", "--cwd", real_dir, ... }, {
        text = true,
        env = { HGPLAIN = "1", HGUSER = "Test User <test@example.com>" },
      }):wait()
      return res
    end

    local rok, rerr = pcall(function()
      assert_eq(hg_run("init").code, 0, "hg init succeeds")
      vim.fn.writefile({ "[ui]", "username = Test User <test@example.com>" }, real_dir .. "/.hg/hgrc")
      vim.fn.writefile({ "alpha", "beta", "gamma" }, real_dir .. "/a.txt")
      vim.fn.writefile({ "keep" }, real_dir .. "/b.txt")
      assert_eq(hg_run("add", "a.txt", "b.txt").code, 0, "hg add succeeds")
      assert_eq(hg_run("commit", "-m", "initial hg commit").code, 0, "initial hg commit succeeds")

      -- Modify a.txt and add an untracked c.txt.
      vim.fn.writefile({ "alpha", "BETA", "gamma" }, real_dir .. "/a.txt")
      vim.fn.writefile({ "untracked" }, real_dir .. "/c.txt")

      local q, qerr = vcs.queue({ root = real_dir }, config_mod.defaults().git)
      assert_eq(qerr, nil, "real hg queue succeeds")
      assert_eq(q.vcs, "hg", "real queue is hg")
      assert_eq(#q.entries, 2, "real hg queue sees modified + untracked file")

      local none_ok, none_err = vcs.commit(real_dir, "nothing selected")
      assert_eq(none_ok, false, "real hg commit refuses when nothing is selected")
      assert_eq(none_err:find("no files selected", 1, true) ~= nil, true, "refusal explains how to select")

      -- File-level commit of a.txt only (leaving c.txt untracked).
      assert_eq((vcs.stage_file(real_dir, { path = "a.txt" })), true, "select a.txt")
      local cok, cerr = vcs.commit(real_dir, "update a.txt")
      assert_eq(cok, true, "real hg commit succeeds: " .. tostring(cerr))
      assert_eq(vcs.last_commit_message(real_dir), "update a.txt", "real hg last_commit_message matches")

      -- Log & commit_queue against real hg.
      local commits, lerr = vcs.log(real_dir, { all = true })
      assert_eq(lerr, nil, "real hg log succeeds")
      assert_eq(#commits, 2, "real hg log returns 2 commits")
      assert_eq(commits[1].subject, "update a.txt", "latest commit first")

      local cq, cqerr = vcs.commit_queue(real_dir, commits[1].hash, {}, config_mod.defaults().git)
      assert_eq(cqerr, nil, "real hg commit_queue succeeds")
      assert_eq(#cq.entries, 1, "commit_queue sees 1 changed file")
      assert_eq(cq.entries[1].path, "a.txt", "commit_queue entry is a.txt")

      -- Bookmarks + branch details + 3-way merge conflict + resolve.
      assert_eq((vcs.create_branch(real_dir, "main", commits[1].hash)), true, "create main bookmark at tip")
      assert_eq((vcs.create_branch(real_dir, "feature", commits[2].hash)), true, "create feature bookmark at parent")
      assert_eq((vcs.checkout_branch(real_dir, "feature")), true, "update to feature bookmark")
      vim.fn.writefile({ "alpha", "FEATURE", "gamma" }, real_dir .. "/a.txt")
      assert_eq(hg_run("commit", "-m", "feature edit").code, 0, "commit on feature bookmark")

      local branches, berr = vcs.list_branches(real_dir)
      assert_eq(berr, nil, "real hg list_branches succeeds")
      assert_eq(#branches >= 2, true, "real hg lists bookmarks and default branch")
      local bdet, bderr = vcs.branch_details(real_dir, "feature")
      assert_eq(bderr, nil, "real hg branch_details succeeds")
      assert_eq(bdet.base_ref, "main", "real hg branch_details uses main bookmark as base_ref")
      assert_eq(bdet.ahead_base, 1, "real hg feature bookmark is 1 ahead of main")
      assert_eq(bdet.behind_base, 1, "real hg feature bookmark is 1 behind main")

      local merge_res = hg_run("merge", "--tool", "internal:merge", "-r", commits[1].hash)
      assert_eq(merge_res.code ~= 0, true, "conflicting merge exits non-zero")
      assert_eq(vcs.has_unmerged(real_dir), true, "real hg detects unresolved conflict")

      local stages, serr = vcs.conflict_stages(real_dir, "a.txt")
      assert_eq(serr, nil, "real hg conflict_stages succeeds")
      assert_eq(stages.base:find("beta", 1, true) ~= nil, true, "real base has beta")
      assert_eq(stages.local_text:find("FEATURE", 1, true) ~= nil, true, "real local has FEATURE")
      assert_eq(stages.remote:find("BETA", 1, true) ~= nil, true, "real remote has BETA")

      local mhost = hg.merge_host()
      local mres_ok, mres_err = mhost.resolve({ root = real_dir, path = "a.txt" }, "alpha\nBOTH\ngamma\n")
      assert_eq(mres_ok, true, "real hg merge_host.resolve succeeds: " .. tostring(mres_err))
      assert_eq(vcs.has_unmerged(real_dir), false, "real hg conflict marked resolved")

      for _, entry in ipairs(assert(vcs.queue({ root = real_dir }, config_mod.defaults().git)).entries) do
        if not entry.untracked then
          vcs.stage_file(real_dir, entry)
        end
      end
      local merged_ok, merged_err = vcs.commit(real_dir, "merge commit")
      assert_eq(merged_ok, true, "real hg merge commit succeeds: " .. tostring(merged_err))
      assert_eq(vim.trim(hg_run("log", "-r", "p2(.)", "-T", "x").stdout), "x", "real hg commit has two parents")

      vim.fn.writefile({ "dirty" }, real_dir .. "/a.txt")
      local amend_ok, amend_err = vcs.commit(real_dir, "reworded", { amend = true })
      assert_eq(amend_ok, true, "real hg message-only amend succeeds: " .. tostring(amend_err))
      assert_eq(vcs.last_commit_message(real_dir), "reworded", "real hg amend changed the message")
      assert_eq(vim.trim(hg_run("status", "-mard").stdout), "M a.txt", "real hg amend left the edit uncommitted")
    end)

    vim.fn.delete(real_dir, "rf")
    if not rok then
      error(rerr)
    end
  end
end
