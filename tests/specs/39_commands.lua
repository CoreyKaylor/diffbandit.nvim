-- Unified :DiffBandit command chain, completion, help popup, and deprecation shims.
do
  local function assert_contains(haystack, needle, label)
    if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
      error(string.format("%s: expected %q to contain %q", label or "assert_contains", tostring(haystack), tostring(needle)))
    end
  end

  if vim.fn.exists(":DiffBandit") ~= 2 then
    dofile(root .. "/plugin/diffbandit.lua")
  end

  local commands = require("diffbandit.commands")
  local diffbandit = require("diffbandit")
  local state = require("diffbandit.state")

  -- Capture vim.notify calls during command tests.
  local notifications = {}
  local orig_notify = vim.notify
  vim.notify = function(msg, level, opts)
    notifications[#notifications + 1] = { msg = msg, level = level, opts = opts }
  end

  -- Stub diffbandit methods temporarily to verify command dispatch arguments cleanly.
  local calls = {}
  local stub_methods = {
    "files",
    "buffers",
    "orig",
    "folder_diff",
    "git",
    "git_file",
    "commit_panel",
    "git_menu",
    "git_log",
    "git_branches",
    "git_stashes",
    "git_rebase",
    "git_commit",
    "git_compare",
    "git_compare_branches",
    "git_checkout",
    "git_reflog",
    "jj_ops",
    "merge",
    "close",
    "copy_reference",
    "undo",
    "toggle_stage_hunk",
    "stage_hunk",
    "unstage_hunk",
    "discard_hunk",
    "apply_left_hunk",
    "apply_right_hunk",
    "apply_left_range",
    "apply_right_range",
    "apply_left_others",
    "apply_right_others",
    "install_native",
    "native_status",
  }
  local orig_methods = {}
  for _, name in ipairs(stub_methods) do
    orig_methods[name] = diffbandit[name]
    diffbandit[name] = function(...)
      calls[#calls + 1] = { name = name, args = { ... } }
      if name == "native_status" then
        return { available = false, disabled = false, default_version = "v0.1.0", target = "linux-x86_64" }
      elseif name == "install_native" then
        return { skipped = true, version = "v0.1.0", path = "/tmp/libdiffbandit_ffi.so" }
      end
      return true
    end
  end

  local function reset()
    calls = {}
    notifications = {}
    commands.reset_deprecation_warnings()
  end

  local ok, err = pcall(function()
    -- 1. Bare :DiffBandit opens the Git workflow menu.
    reset()
    vim.cmd("DiffBandit")
    assert_eq(#calls, 1, "bare :DiffBandit dispatches once")
    assert_eq(calls[1].name, "git_menu", "bare :DiffBandit opens git_menu")
    assert_eq(#notifications, 0, "bare :DiffBandit emits no warnings")

    -- 2. Core subcommands dispatch cleanly with zero deprecation warnings.
    reset()
    vim.cmd("DiffBandit commit --staged")
    assert_eq(calls[1].name, "commit_panel", ":DiffBandit commit calls commit_panel")
    assert_eq(calls[1].args[1].mode, "staged", ":DiffBandit commit forwards --staged")

    vim.cmd("DiffBandit show HEAD~1")
    assert_eq(calls[2].name, "git_commit", ":DiffBandit show calls git_commit")
    assert_eq(calls[2].args[1], "HEAD~1", ":DiffBandit show forwards rev")

    vim.cmd("DiffBandit log --all --max-count 25")
    assert_eq(calls[3].name, "git_log", ":DiffBandit log calls git_log")
    assert_eq(calls[3].args[1].all, true, ":DiffBandit log forwards --all")
    assert_eq(calls[3].args[1].max_count, 25, ":DiffBandit log forwards --max-count")

    vim.cmd("DiffBandit compare main feature --direct")
    assert_eq(calls[4].name, "git_compare", ":DiffBandit compare calls git_compare")
    assert_eq(calls[4].args[1], "main", "compare base")
    assert_eq(calls[4].args[2], "feature", "compare target")
    assert_eq(calls[4].args[3].direct, true, "compare --direct")

    vim.cmd("DiffBandit branches")
    assert_eq(calls[5].name, "git_branches", ":DiffBandit branches calls git_branches")

    vim.cmd("DiffBandit stashes")
    assert_eq(calls[6].name, "git_stashes", ":DiffBandit stashes calls git_stashes")

    vim.cmd("DiffBandit rebase main")
    assert_eq(calls[7].name, "git_rebase", ":DiffBandit rebase calls git_rebase")
    assert_eq(calls[7].args[1], "main", ":DiffBandit rebase forwards base")

    vim.cmd("DiffBandit reflog")
    assert_eq(calls[8].name, "git_reflog", ":DiffBandit reflog calls git_reflog")

    vim.cmd("DiffBandit ops")
    assert_eq(calls[9].name, "jj_ops", ":DiffBandit ops calls jj_ops")

    vim.cmd("DiffBandit close")
    assert_eq(calls[10].name, "close", ":DiffBandit close calls close")

    vim.cmd("DiffBandit undo")
    assert_eq(calls[11].name, "undo", ":DiffBandit undo calls undo")

    vim.cmd("DiffBandit diff a.lua b.lua")
    assert_eq(calls[12].name, "files", ":DiffBandit diff calls files")
    assert_eq(calls[12].args[1], "a.lua", ":DiffBandit diff left")
    assert_eq(calls[12].args[2], "b.lua", ":DiffBandit diff right")

    assert_eq(#notifications, 0, "new subcommands emit zero deprecation warnings")

    -- 3. Grouped hunk subcommands (including range forwarding).
    reset()
    vim.cmd("DiffBandit hunk toggle")
    assert_eq(calls[1].name, "toggle_stage_hunk", "hunk toggle")
    vim.cmd("DiffBandit hunk stage")
    assert_eq(calls[2].name, "stage_hunk", "hunk stage")
    vim.cmd("DiffBandit hunk unstage")
    assert_eq(calls[3].name, "unstage_hunk", "hunk unstage")
    vim.cmd("DiffBandit hunk discard")
    assert_eq(calls[4].name, "discard_hunk", "hunk discard")
    vim.cmd("DiffBandit hunk apply-left")
    assert_eq(calls[5].name, "apply_left_hunk", "hunk apply-left without range")
    vim.cmd("DiffBandit hunk apply-right-others")
    assert_eq(calls[6].name, "apply_right_others", "hunk apply-right-others")

    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "1", "2", "3", "4", "5", "6", "7", "8" })
    vim.api.nvim_set_current_buf(buf)
    vim.cmd("2,5DiffBandit hunk apply-left")
    assert_eq(calls[7].name, "apply_left_range", "ranged hunk apply-left calls apply_left_range")
    assert_eq(calls[7].args[1], 2, "range start")
    assert_eq(calls[7].args[2], 5, "range end")
    vim.cmd("3DiffBandit hunk apply-right")
    assert_eq(calls[8].name, "apply_right_range", "single-line ranged hunk apply-right")
    assert_eq(calls[8].args[1], 3, "single range line1")
    assert_eq(calls[8].args[2], 3, "single range line2")

    reset()
    vim.cmd("2,5DiffBandit copy-reference a")
    assert_eq(calls[1].name, "copy_reference", "copy-reference dispatches to the Lua API")
    assert_eq(calls[1].args[1], 2, "copy-reference range start")
    assert_eq(calls[1].args[2], 5, "copy-reference range end")
    assert_eq(calls[1].args[3], "a", "copy-reference forwards the register")
    vim.cmd("DiffBandit copy-reference a b")
    assert_eq(#calls, 1, "too many register arguments are rejected before dispatch")
    assert_contains(notifications[1].msg, "expected a single writable register", "extra register arguments")
    diffbandit.copy_reference = orig_methods.copy_reference
    reset()
    vim.cmd("DiffBandit copy-reference invalid")
    assert_contains(notifications[1].msg, "expected a single writable register", "invalid register name")

    -- 4. Grouped native subcommands (--force and bang support).
    reset()
    vim.cmd("DiffBandit native")
    assert_eq(calls[1].name, "native_status", ":DiffBandit native defaults to status")
    vim.cmd("DiffBandit native status")
    assert_eq(calls[2].name, "native_status", ":DiffBandit native status")
    vim.cmd("DiffBandit native install --force --source v0.1.0")
    assert_eq(calls[3].name, "install_native", ":DiffBandit native install")
    assert_eq(calls[3].args[1].force, true, "native install --force")
    assert_eq(calls[3].args[1].from_source, true, "native install --source")
    assert_eq(calls[3].args[1].version, "v0.1.0", "native install version")
    vim.cmd("DiffBandit! native install")
    assert_eq(calls[4].args[1].force, true, ":DiffBandit! native install sets force")

    -- 5. Deprecated commands forward cleanly and emit helpful once-per-session warnings.
    reset()
    vim.cmd("DiffBanditCommitPanel --staged")
    assert_eq(calls[1].name, "commit_panel", "deprecated CommitPanel still calls commit_panel")
    assert_eq(calls[1].args[1].mode, "staged", "deprecated CommitPanel forwards --staged")
    assert_eq(#notifications, 1, "emits one deprecation warning")
    assert_eq(notifications[1].level, vim.log.levels.WARN, "deprecation warning uses WARN level")
    assert_contains(notifications[1].msg, ":DiffBanditCommitPanel is deprecated", "mentions old command")
    assert_contains(notifications[1].msg, "removed in v0.6.0", "mentions v0.6.0 removal version")
    assert_contains(notifications[1].msg, "Use :DiffBandit commit --staged instead.", "shows exact replacement with args")

    -- Second invocation in the same session does NOT spam another warning.
    vim.cmd("DiffBanditCommitPanel")
    assert_eq(#calls, 2, "second CommitPanel invocation still executes")
    assert_eq(#notifications, 1, "does not warn a second time in the same session")

    -- Deprecated bang command maps ! to --force in the replacement suggestion.
    reset()
    vim.cmd("DiffBanditInstallNative! --source")
    assert_eq(calls[1].name, "install_native", "deprecated InstallNative! works")
    assert_eq(calls[1].args[1].force, true, "deprecated InstallNative! forwards force")
    assert_eq(calls[1].args[1].from_source, true, "deprecated InstallNative! forwards --source")
    assert_contains(
      notifications[1].msg,
      "Use :DiffBandit native install --force --source instead.",
      "bang translates to --force in migration hint"
    )

    -- Deprecated ranged hunk command preserves range in both dispatch and replacement hint.
    reset()
    vim.cmd("2,4DiffBanditApplyLeftHunk")
    assert_eq(calls[1].name, "apply_left_range", "deprecated ranged ApplyLeftHunk works")
    assert_eq(calls[1].args[1], 2, "deprecated range start")
    assert_eq(calls[1].args[2], 4, "deprecated range end")
    assert_contains(
      notifications[1].msg,
      "Use :2,4DiffBandit hunk apply-left instead.",
      "ranged deprecation includes range in suggestion"
    )

    -- Legacy 2-file :DiffBandit <left> <right> still works and warns.
    reset()
    vim.cmd("DiffBandit path/left.lua path/right.lua")
    assert_eq(calls[1].name, "files", "legacy 2-file form still calls files")
    assert_eq(calls[1].args[1], "path/left.lua", "legacy left path")
    assert_eq(calls[1].args[2], "path/right.lua", "legacy right path")
    assert_eq(#notifications, 1, "legacy 2-file emits warning")
    assert_contains(
      notifications[1].msg,
      "Use :DiffBandit diff path/left.lua path/right.lua instead.",
      "legacy 2-file hints :DiffBandit diff"
    )

    -- 6. Silencing deprecation warnings via config or vim.g.
    reset()
    local prev_cfg = state.get_config()
    state.set_config({ deprecation_warnings = false })
    vim.cmd("DiffBanditGitLog")
    assert_eq(calls[1].name, "git_log", "deprecated command still works when warnings disabled")
    assert_eq(#notifications, 0, "deprecation_warnings = false silences warning")
    state.set_config(prev_cfg)

    reset()
    vim.g.diffbandit_deprecation_warnings = false
    vim.cmd("DiffBanditGitBranches")
    assert_eq(calls[1].name, "git_branches", "deprecated command works with vim.g silence")
    assert_eq(#notifications, 0, "vim.g.diffbandit_deprecation_warnings = false silences warning")
    vim.g.diffbandit_deprecation_warnings = nil

    -- 7. Unknown subcommand provides helpful typo suggestions.
    reset()
    vim.cmd("DiffBandit comit")
    assert_eq(#calls, 0, "unknown subcommand does not dispatch")
    assert_eq(notifications[1].level, vim.log.levels.ERROR, "unknown subcommand reports error")
    assert_contains(notifications[1].msg, "Did you mean ':DiffBandit commit'?", "suggests closest subcommand")

    reset()
    vim.cmd("DiffBandit hunk stge")
    assert_contains(notifications[1].msg, "Did you mean ':DiffBandit hunk stage'?", "suggests closest hunk action")

    reset()
    vim.cmd("DiffBandit native stat")
    assert_contains(notifications[1].msg, "Did you mean ':DiffBandit native status'?", "suggests closest native action")

    -- 8. Context-aware tab completion.
    local top = commands.complete("co", "DiffBandit co", #"DiffBandit co")
    assert_eq(vim.tbl_contains(top, "commit"), true, "completes commit")
    assert_eq(vim.tbl_contains(top, "compare"), true, "completes compare")
    assert_eq(vim.tbl_contains(top, "close"), false, "filters non-matching subcommands")

    local hunk_comp = commands.complete("apply-", "DiffBandit hunk apply-", #"DiffBandit hunk apply-")
    assert_eq(vim.tbl_contains(hunk_comp, "apply-left"), true, "completes hunk apply-left")
    assert_eq(vim.tbl_contains(hunk_comp, "apply-right-others"), true, "completes hunk apply-right-others")

    local native_comp = commands.complete("", "DiffBandit native ", #"DiffBandit native ")
    assert_eq(vim.deep_equal(native_comp, { "install", "status" }), true, "completes native sub-actions")

    local native_flags = commands.complete("--", "DiffBandit native install --", #"DiffBandit native install --")
    assert_eq(vim.tbl_contains(native_flags, "--force"), true, "completes --force on native install")
    assert_eq(vim.tbl_contains(native_flags, "--source"), true, "completes --source on native install")

    local git_flags = commands.complete("--st", "DiffBandit commit --st", #"DiffBandit commit --st")
    assert_eq(vim.deep_equal(git_flags, { "--staged" }), true, "completes git flags on commit")

    -- 9. Commands exist and deprecated commands expose migration info.
    assert_eq(vim.fn.exists(":DiffBanditCommitPanel"), 2, "DiffBanditCommitPanel exists")
    assert_eq(vim.fn.exists(":DiffBandit"), 2, "DiffBandit exists")
    assert_eq(vim.fn.exists(":DiffBanditLaunch"), 2, "DiffBanditLaunch exists")

    -- 10. :DiffBandit help opens and toggles cleanly.
    reset()
    vim.cmd("DiffBandit help")
    local help_win = vim.api.nvim_get_current_win()
    assert_eq(vim.bo[vim.api.nvim_win_get_buf(help_win)].filetype, "diffbandit-help", ":DiffBandit help opens help float")
    vim.cmd("DiffBandit help")
    assert_eq(vim.api.nvim_win_is_valid(help_win), false, "second :DiffBandit help closes float")

    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  vim.notify = orig_notify
  for name, fn in pairs(orig_methods) do
    diffbandit[name] = fn
  end
  commands.reset_deprecation_warnings()

  if not ok then
    error(err)
  end
end
