-- Commands load the plugin on first use: requiring it here would put every
-- module on the startup path of every nvim, DiffBandit used or not.
local diffbandit = setmetatable({}, {
  __index = function(_, key)
    return require("diffbandit")[key]
  end,
})
local nvim = require("diffbandit.util.nvim")

local function report(result, err)
  if not result and err then
    nvim.notify_error(err)
  end
end

local function parse_git_args(args, defaults)
  local opts = vim.tbl_extend("force", {}, defaults or {})
  opts.pathspecs = {}

  local i = 1
  while i <= #args do
    local arg = args[i]
    if arg == "--current" then
      opts.scope = "current"
    elseif arg == "--staged" or arg == "--cached" then
      opts.mode = "staged"
    elseif arg == "--all" then
      opts.mode = "all"
    elseif arg == "--no-untracked" then
      opts.include_untracked = false
    elseif arg == "--base" then
      opts.mode = "all"
      opts.base = args[i + 1]
      i = i + 1
    elseif arg == "--rev" then
      opts.mode = "rev"
      local spec = args[i + 1]
      if spec and spec:find("%.%.") then
        local left, dots, right = spec:match("^(.-)(%.%.%.?)(.*)$")
        opts.base = left ~= "" and left or "HEAD"
        opts.target = right ~= "" and right or "HEAD"
        opts.merge_base = dots == "..." or nil
        i = i + 1
      else
        opts.base = args[i + 1]
        opts.target = args[i + 2]
        i = i + 2
      end
    elseif arg == "--" then
      for j = i + 1, #args do
        opts.pathspecs[#opts.pathspecs + 1] = args[j]
      end
      break
    else
      opts.pathspecs[#opts.pathspecs + 1] = arg
    end
    i = i + 1
  end

  return opts
end

local function parse_log_args(args)
  local opts = { pathspecs = {} }
  local i = 1
  while i <= #args do
    local arg = args[i]
    if arg == "--all" then
      opts.all = true
    elseif arg == "--max-count" then
      opts.max_count = tonumber(args[i + 1])
      i = i + 1
    elseif arg == "--" then
      for j = i + 1, #args do
        opts.pathspecs[#opts.pathspecs + 1] = args[j]
      end
      break
    else
      opts.pathspecs[#opts.pathspecs + 1] = arg
    end
    i = i + 1
  end
  return opts
end

local function parse_compare_args(args)
  local opts = {}
  local refs = {}
  for _, arg in ipairs(args) do
    if arg == "--direct" then
      opts.direct = true
    else
      refs[#refs + 1] = arg
    end
  end
  return refs[1], refs[2], opts
end

vim.api.nvim_create_user_command("DiffBandit", function(opts)
  local args = opts.fargs
  if #args < 2 then
    nvim.notify_error("provide two file paths")
    return
  end

  local left = vim.fn.expand(args[1])
  local right = vim.fn.expand(args[2])

  report(diffbandit.files(left, right))
end, {
  nargs = "+",
  complete = "file",
  desc = "Open DiffBandit diff view for two files",
})

vim.api.nvim_create_user_command("DiffBanditBuffers", function(opts)
  local args = opts.fargs
  if #args < 2 then
    nvim.notify_error("provide two buffer numbers", "DiffBanditBuffers")
    return
  end

  local bufnr_a = tonumber(args[1])
  local bufnr_b = tonumber(args[2])
  if not bufnr_a or not vim.api.nvim_buf_is_valid(bufnr_a) then
    nvim.notify_error("invalid first buffer", "DiffBanditBuffers")
    return
  end
  if not bufnr_b or not vim.api.nvim_buf_is_valid(bufnr_b) then
    nvim.notify_error("invalid second buffer", "DiffBanditBuffers")
    return
  end

  report(diffbandit.buffers(bufnr_a, bufnr_b))
end, {
  nargs = "+",
  complete = function()
    local items = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) then
        table.insert(items, tostring(buf))
      end
    end
    return items
  end,
  desc = "Open DiffBandit diff view for two buffers",
})

vim.api.nvim_create_user_command("DiffBanditFromDiff", function()
  local windows = vim.tbl_filter(function(win)
    return vim.wo[win].diff
  end, vim.api.nvim_tabpage_list_wins(0))

  if #windows ~= 2 then
    nvim.notify_error("expected exactly two native diff windows in this tab", "DiffBanditFromDiff")
    return
  end

  local first = vim.api.nvim_win_get_position(windows[1])
  local second = vim.api.nvim_win_get_position(windows[2])
  -- Keep side-by-side windows in column order even if their tops differ.
  if first[2] > second[2] or (first[2] == second[2] and first[1] > second[1]) then
    windows[1], windows[2] = windows[2], windows[1]
  end

  local left = vim.api.nvim_win_get_buf(windows[1])
  local right = vim.api.nvim_win_get_buf(windows[2])
  if left == right then
    nvim.notify_error("expected two distinct buffers", "DiffBanditFromDiff")
    return
  end
  if diffbandit.owns_buffer(left) or diffbandit.owns_buffer(right) then
    nvim.notify_error("a buffer is already open in DiffBandit", "DiffBanditFromDiff")
    return
  end

  local function can_edit(buf)
    return vim.bo[buf].modifiable and not vim.bo[buf].readonly
  end

  report(diffbandit.buffers(left, right, {
    editable_left = can_edit(left),
    editable_right = can_edit(right),
  }))
end, {
  desc = "Open the current native diff pair in DiffBandit",
})

vim.api.nvim_create_user_command("DiffBanditOrig", function(opts)
  local bufnr = 0
  if opts.fargs[1] then
    -- A number names the buffer; bufnr("3") would match names containing 3.
    bufnr = tonumber(opts.fargs[1]) or vim.fn.bufnr(opts.fargs[1])
    if bufnr < 0 or not vim.api.nvim_buf_is_valid(bufnr) then
      nvim.notify_error("no buffer matches " .. opts.fargs[1], "DiffBanditOrig")
      return
    end
  end
  report(diffbandit.orig(bufnr))
end, {
  nargs = "?",
  complete = "buffer",
  desc = "Compare a buffer with the file on disk",
})

vim.api.nvim_create_user_command("DiffBanditGit", function(opts)
  local git_opts = parse_git_args(opts.fargs, {})
  report(diffbandit.git(git_opts))
end, {
  nargs = "*",
  complete = "file",
  desc = "Open DiffBandit git diff view",
})

vim.api.nvim_create_user_command("DiffBanditGitCurrent", function(opts)
  local git_opts = parse_git_args(opts.fargs, { scope = "current" })
  local path
  if #git_opts.pathspecs > 0 then
    path = git_opts.pathspecs[1]
    git_opts.pathspecs = {}
  end
  report(diffbandit.git_file(path, git_opts))
end, {
  nargs = "*",
  complete = "file",
  desc = "Open DiffBandit git diff view for the current file",
})

vim.api.nvim_create_user_command("DiffBanditCommitPanel", function(opts)
  local git_opts = parse_git_args(opts.fargs, {})
  report(diffbandit.commit_panel(git_opts))
end, {
  nargs = "*",
  complete = "file",
  desc = "Toggle the DiffBandit Git commit panel",
})

vim.api.nvim_create_user_command("DiffBanditGitMenu", function(opts)
  local git_opts = parse_git_args(opts.fargs, {})
  report(diffbandit.git_menu(git_opts))
end, {
  nargs = "*",
  complete = "file",
  desc = "Open the DiffBandit Git workflow menu",
})

vim.api.nvim_create_user_command("DiffBanditGitLog", function(opts)
  local log_opts = parse_log_args(opts.fargs)
  report(diffbandit.git_log(log_opts))
end, {
  nargs = "*",
  complete = "file",
  desc = "Open the DiffBandit Git log browser",
})

vim.api.nvim_create_user_command("DiffBanditGitBranches", function(opts)
  local git_opts = parse_git_args(opts.fargs, {})
  report(diffbandit.git_branches(git_opts))
end, {
  nargs = "*",
  desc = "Open the DiffBandit Git branches & divergence workspace",
})

vim.api.nvim_create_user_command("DiffBanditGitStashes", function(opts)
  local git_opts = parse_git_args(opts.fargs, {})
  report(diffbandit.git_stashes(git_opts))
end, {
  nargs = "*",
  desc = "Open the DiffBandit Git stashes workspace",
})

vim.api.nvim_create_user_command("DiffBanditGitRebase", function(opts)
  report(diffbandit.git_rebase(opts.fargs[1]))
end, {
  nargs = "?",
  desc = "Open the DiffBandit visual interactive rebase planner",
})

vim.api.nvim_create_user_command("DiffBanditGitCommit", function(opts)
  report(diffbandit.git_commit(opts.fargs[1]))
end, {
  nargs = "?",
  desc = "Open a read-only DiffBandit review for a commit",
})

vim.api.nvim_create_user_command("DiffBanditGitCompare", function(opts)
  local base, target, compare_opts = parse_compare_args(opts.fargs)
  if not base or not target then
    report(diffbandit.git_compare_branches(compare_opts))
    return
  end
  report(diffbandit.git_compare(base, target, compare_opts))
end, {
  nargs = "*",
  desc = "Open a read-only DiffBandit comparison between two refs",
})

vim.api.nvim_create_user_command("DiffBanditGitCheckout", function(opts)
  report(diffbandit.git_checkout(opts.fargs[1]))
end, {
  nargs = "?",
  desc = "Checkout a Git branch with DiffBandit safeguards",
})

vim.api.nvim_create_user_command("DiffBanditMerge", function(opts)
  local path = opts.fargs[1]
  report(diffbandit.merge(path))
end, {
  nargs = "?",
  complete = "file",
  desc = "Open DiffBandit merge conflict resolver",
})

vim.api.nvim_create_user_command("DiffBanditFolderDiff", function(opts)
  local args = opts.fargs
  if #args < 2 then
    nvim.notify_error("provide two folder paths", "DiffBanditFolderDiff")
    return
  end

  local left = vim.fn.expand(args[1])
  local right = vim.fn.expand(args[2])
  report(diffbandit.folder_diff(left, right))
end, {
  nargs = "+",
  complete = "dir",
  desc = "Open DiffBandit folder diff view",
})

vim.api.nvim_create_user_command("DiffBanditGitReflog", function()
  report(diffbandit.git_reflog())
end, {
  desc = "Open DiffBandit Git Reflog Time Machine (or jj Operation Log)",
})

vim.api.nvim_create_user_command("DiffBanditJjOps", function()
  report(diffbandit.jj_ops())
end, {
  desc = "Open DiffBandit Jujutsu Operation Log (time machine)",
})

vim.api.nvim_create_user_command("DiffBanditClose", function()
  diffbandit.close()
end, {
  desc = "Close the DiffBandit view in the current tab",
})

vim.api.nvim_create_user_command("DiffBanditLaunch", function()
  require("diffbandit.launcher").main()
end, {
  desc = "Run the bin/diffbandit launcher (reads $DIFFBANDIT_ARGV)",
})

vim.api.nvim_create_user_command("DiffBanditInstallNative", function(opts)
  local install_opts = { force = opts.bang }
  for _, arg in ipairs(opts.fargs) do
    if arg == "--source" then
      install_opts.from_source = true
    elseif arg:sub(1, 13) == "--source-dir=" then
      install_opts.from_source = true
      install_opts.source_dir = arg:sub(14)
    elseif not arg:match("^%-") then
      install_opts.version = arg
    end
  end
  local res, err = diffbandit.install_native(install_opts)
  if not res then
    nvim.notify_error(
      string.format("native install failed (%s); DiffBandit will continue using pure Lua", tostring(err)),
      "DiffBanditInstallNative"
    )
    return
  end
  if res.skipped then
    nvim.notify_info(
      string.format("native core %s already installed (%s)", res.version, res.path),
      "DiffBanditInstallNative"
    )
  else
    nvim.notify_info(
      string.format("installed native core %s (%s) -> %s", res.version, res.target, res.path),
      "DiffBanditInstallNative"
    )
  end
end, {
  bang = true,
  nargs = "*",
  desc = "Download (or build with --source) the optional libdiffbandit_ffi native Rust core",
})

vim.api.nvim_create_user_command("DiffBanditNativeStatus", function()
  local st = diffbandit.native_status()
  if st.available then
    nvim.notify_info(
      string.format("backend: rust (ABI v%d) | %s", st.abi_version, tostring(st.path)),
      "DiffBanditNativeStatus"
    )
  elseif st.disabled then
    nvim.notify_info(
      "backend: lua (native disabled via DIFFBANDIT_NATIVE=0 / g:diffbandit_native=false)",
      "DiffBanditNativeStatus"
    )
  else
    nvim.notify_info(
      string.format(
        "backend: lua (pure fallback; run :DiffBanditInstallNative for %s %s)",
        st.default_version,
        st.target or "this platform"
      ),
      "DiffBanditNativeStatus"
    )
  end
end, {
  desc = "Show whether DiffBandit is using the native Rust core or pure-Lua fallback",
})

local hunk_commands = {
  { "DiffBanditToggleStageHunk", "toggle_stage_hunk", "Toggle staged state for the current DiffBandit Git hunk" },
  { "DiffBanditStageHunk", "stage_hunk", "Stage the current DiffBandit Git hunk" },
  { "DiffBanditUnstageHunk", "unstage_hunk", "Unstage the current DiffBandit Git hunk" },
  { "DiffBanditDiscardHunk", "discard_hunk", "Discard the current DiffBandit Git hunk" },
  { "DiffBanditApplyLeftHunk", "apply_left_hunk", "Apply the left DiffBandit hunk side to the right target" },
  { "DiffBanditApplyRightHunk", "apply_right_hunk", "Apply the right DiffBandit hunk side to the left target" },
  { "DiffBanditApplyLeftOthers", "apply_left_others", "Apply the left side to every other hunk, keeping only the current one" },
  { "DiffBanditApplyRightOthers", "apply_right_others", "Apply the right side to every other hunk, keeping only the current one" },
  { "DiffBanditUndo", "undo", "Undo the last DiffBandit action for the current file" },
}

-- With a range (:'<,'>), the apply commands take every hunk it touches.
local range_methods = {
  apply_left_hunk = "apply_left_range",
  apply_right_hunk = "apply_right_range",
}

for _, command in ipairs(hunk_commands) do
  local name, method, desc = command[1], command[2], command[3]
  local range_method = range_methods[method]
  vim.api.nvim_create_user_command(name, function(opts)
    if range_method and opts.range > 0 then
      diffbandit[range_method](opts.line1, opts.line2)
    else
      diffbandit[method]()
    end
  end, { desc = desc, range = range_method ~= nil or nil })
end
