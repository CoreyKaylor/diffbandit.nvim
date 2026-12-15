-- Commands load the plugin on first use: requiring it here would put every
-- module on the startup path of every nvim, DiffBandit used or not.

vim.api.nvim_create_user_command("DiffBandit", function(opts)
  require("diffbandit.commands").dispatch(opts)
end, {
  nargs = "*",
  range = true,
  bang = true,
  complete = function(arglead, cmdline, cursorpos)
    return require("diffbandit.commands").complete(arglead, cmdline, cursorpos)
  end,
  desc = "DiffBandit unified command (:DiffBandit help)",
})

-- Internal entry point invoked by bin/diffbandit (reads $DIFFBANDIT_ARGV).
vim.api.nvim_create_user_command("DiffBanditLaunch", function()
  require("diffbandit.launcher").main()
end, {
  desc = "Run the bin/diffbandit launcher (reads $DIFFBANDIT_ARGV)",
})

-- Legacy :DiffBandit* commands kept as deprecated shims forwarding to
-- :DiffBandit <subcommand>. Each warns once per session with the exact
-- replacement command and will be removed in v0.6.0.
local deprecated_commands = {
  {
    name = "DiffBanditBuffers",
    target = { "buffers" },
    opts = {
      nargs = "+",
      complete = function(arglead)
        return require("diffbandit.commands").complete_bufnrs(arglead)
      end,
    },
    desc = "Open DiffBandit diff view for two buffers",
  },
  {
    name = "DiffBanditFromDiff",
    target = { "from-diff" },
    desc = "Open the current native diff pair in DiffBandit",
  },
  {
    name = "DiffBanditOrig",
    target = { "orig" },
    opts = { nargs = "?", complete = "buffer" },
    desc = "Compare a buffer with the file on disk",
  },
  {
    name = "DiffBanditFolderDiff",
    target = { "folder" },
    opts = { nargs = "+", complete = "dir" },
    desc = "Open DiffBandit folder diff view",
  },
  {
    name = "DiffBanditGit",
    target = { "git" },
    opts = { nargs = "*", complete = "file" },
    desc = "Open DiffBandit git diff view",
  },
  {
    name = "DiffBanditGitCurrent",
    target = { "current" },
    opts = { nargs = "*", complete = "file" },
    desc = "Open DiffBandit git diff view for the current file",
  },
  {
    name = "DiffBanditCommitPanel",
    target = { "commit" },
    opts = { nargs = "*", complete = "file" },
    desc = "Toggle the DiffBandit Git commit panel",
  },
  {
    name = "DiffBanditGitMenu",
    target = { "menu" },
    opts = { nargs = "*", complete = "file" },
    desc = "Open the DiffBandit Git workflow menu",
  },
  {
    name = "DiffBanditGitLog",
    target = { "log" },
    opts = { nargs = "*", complete = "file" },
    desc = "Open the DiffBandit Git log browser",
  },
  {
    name = "DiffBanditGitBranches",
    target = { "branches" },
    opts = { nargs = "*" },
    desc = "Open the DiffBandit Git branches & divergence workspace",
  },
  {
    name = "DiffBanditGitStashes",
    target = { "stashes" },
    opts = { nargs = "*" },
    desc = "Open the DiffBandit Git stashes workspace",
  },
  {
    name = "DiffBanditGitRebase",
    target = { "rebase" },
    opts = { nargs = "?" },
    desc = "Open the DiffBandit visual interactive rebase planner",
  },
  {
    name = "DiffBanditGitCommit",
    target = { "show" },
    opts = { nargs = "?" },
    desc = "Open a read-only DiffBandit review for a commit",
  },
  {
    name = "DiffBanditGitCompare",
    target = { "compare" },
    opts = { nargs = "*" },
    desc = "Open a read-only DiffBandit comparison between two refs",
  },
  {
    name = "DiffBanditGitCheckout",
    target = { "checkout" },
    opts = { nargs = "?" },
    desc = "Checkout a Git branch with DiffBandit safeguards",
  },
  {
    name = "DiffBanditGitReflog",
    target = { "reflog" },
    desc = "Open DiffBandit Git Reflog Time Machine (or jj Operation Log)",
  },
  {
    name = "DiffBanditJjOps",
    target = { "ops" },
    desc = "Open DiffBandit Jujutsu Operation Log (time machine)",
  },
  {
    name = "DiffBanditMerge",
    target = { "merge" },
    opts = { nargs = "?", complete = "file" },
    desc = "Open DiffBandit merge conflict resolver",
  },
  {
    name = "DiffBanditClose",
    target = { "close" },
    desc = "Close the DiffBandit view in the current tab",
  },
  {
    name = "DiffBanditUndo",
    target = { "undo" },
    desc = "Undo the last DiffBandit action for the current file",
  },
  {
    name = "DiffBanditInstallNative",
    target = { "native", "install" },
    opts = { bang = true, nargs = "*" },
    extra = { bang_as_force = true },
    desc = "Download (or build with --source) the optional libdiffbandit_ffi native Rust core",
  },
  {
    name = "DiffBanditNativeStatus",
    target = { "native", "status" },
    desc = "Show whether DiffBandit is using the native Rust core or pure-Lua fallback",
  },
  {
    name = "DiffBanditToggleStageHunk",
    target = { "hunk", "toggle" },
    desc = "Toggle staged state for the current DiffBandit Git hunk",
  },
  {
    name = "DiffBanditStageHunk",
    target = { "hunk", "stage" },
    desc = "Stage the current DiffBandit Git hunk",
  },
  {
    name = "DiffBanditUnstageHunk",
    target = { "hunk", "unstage" },
    desc = "Unstage the current DiffBandit Git hunk",
  },
  {
    name = "DiffBanditDiscardHunk",
    target = { "hunk", "discard" },
    desc = "Discard the current DiffBandit Git hunk",
  },
  {
    name = "DiffBanditApplyLeftHunk",
    target = { "hunk", "apply-left" },
    opts = { range = true },
    desc = "Apply the left DiffBandit hunk side to the right target",
  },
  {
    name = "DiffBanditApplyRightHunk",
    target = { "hunk", "apply-right" },
    opts = { range = true },
    desc = "Apply the right DiffBandit hunk side to the left target",
  },
  {
    name = "DiffBanditApplyLeftOthers",
    target = { "hunk", "apply-left-others" },
    desc = "Apply the left side to every other hunk, keeping only the current one",
  },
  {
    name = "DiffBanditApplyRightOthers",
    target = { "hunk", "apply-right-others" },
    desc = "Apply the right side to every other hunk, keeping only the current one",
  },
}

for _, spec in ipairs(deprecated_commands) do
  local cmd_opts = vim.tbl_extend("force", {}, spec.opts or {})
  cmd_opts.desc = string.format("[Deprecated -> :DiffBandit %s] %s", table.concat(spec.target, " "), spec.desc)
  vim.api.nvim_create_user_command(spec.name, function(opts)
    require("diffbandit.commands").run_deprecated(spec.name, spec.target, opts, spec.extra)
  end, cmd_opts)
end
