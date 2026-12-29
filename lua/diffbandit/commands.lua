-- Unified :DiffBandit command dispatcher, tab completion, help popup, and
-- deprecation shim for legacy :DiffBandit* commands.
local config_mod = require("diffbandit.config")
local nvim = require("diffbandit.util.nvim")
local state = require("diffbandit.state")

local diffbandit = setmetatable({}, {
  __index = function(_, key)
    return require("diffbandit")[key]
  end,
})

local M = {}

M.DEPRECATION_REMOVAL_VERSION = "v0.6.0"

local warned = {}

local function report(result, err)
  if not result and err then
    nvim.notify_error(err)
  end
end

local function warnings_enabled()
  if vim.g.diffbandit_deprecation_warnings == false then
    return false
  end
  local cfg = state.get_config()
  return cfg.deprecation_warnings ~= false
end

function M.reset_deprecation_warnings()
  warned = {}
end

local function format_arg(arg)
  if arg:find("[%s\"'\\]") then
    return vim.fn.fnameescape(arg)
  end
  return arg
end

local function format_range(opts)
  if not opts or not opts.range or opts.range == 0 then
    return ""
  end
  if opts.range == 1 then
    return tostring(opts.line1)
  end
  return string.format("%d,%d", opts.line1, opts.line2)
end

function M.warn_deprecated(key, old_display, new_display, compact_new_display)
  if not warnings_enabled() then
    return false
  end
  if warned[key] then
    return false
  end
  warned[key] = true
  local function emit(target)
    local msg = string.format(
      ":%s is deprecated (removed in %s). Use :%s instead.",
      old_display,
      M.DEPRECATION_REMOVAL_VERSION,
      target
    )
    -- In a real TUI with default cmdheight=1, a message wider than the screen
    -- triggers a blocking "Press ENTER" prompt; fall back to the compact form.
    if compact_new_display and #vim.api.nvim_list_uis() > 0 and (#msg + 14) >= vim.o.columns then
      msg = string.format(
        ":%s is deprecated (removed in %s). Use :%s instead.",
        old_display,
        M.DEPRECATION_REMOVAL_VERSION,
        compact_new_display
      )
    end
    nvim.notify_warn(msg)
  end
  if #vim.api.nvim_list_uis() > 0 then
    vim.schedule(function()
      emit(new_display)
    end)
  else
    emit(new_display)
  end
  return true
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

local function filter_prefix(candidates, prefix)
  local out = {}
  for _, item in ipairs(candidates) do
    if prefix == "" or vim.startswith(item, prefix) then
      out[#out + 1] = item
    end
  end
  return out
end

local function edit_distance(a, b)
  local la, lb = #a, #b
  if la == 0 then
    return lb
  end
  if lb == 0 then
    return la
  end
  local prev = {}
  for j = 0, lb do
    prev[j] = j
  end
  for i = 1, la do
    local curr = { [0] = i }
    local ca = a:byte(i)
    for j = 1, lb do
      local cost = (ca == b:byte(j)) and 0 or 1
      curr[j] = math.min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
    end
    prev = curr
  end
  return prev[lb]
end

local function closest_match(input, candidates)
  if not input or input == "" then
    return nil
  end
  local lower = input:lower()
  local best, best_dist = nil, math.huge
  for _, cand in ipairs(candidates) do
    local dist = edit_distance(lower, cand)
    if vim.startswith(cand, lower) or vim.startswith(lower, cand) then
      dist = math.min(dist, 1)
    end
    if dist < best_dist then
      best, best_dist = cand, dist
    end
  end
  local max_dist = math.max(2, math.floor(#lower / 2))
  if best and best_dist <= max_dist then
    return best
  end
  return nil
end

local function complete_files(arglead)
  return vim.fn.getcompletion(arglead, "file")
end

local function complete_dirs(arglead)
  return vim.fn.getcompletion(arglead, "dir")
end

local function complete_buffers(arglead)
  return vim.fn.getcompletion(arglead, "buffer")
end

local function complete_bufnrs(arglead)
  local items = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local s = tostring(buf)
      if arglead == "" or vim.startswith(s, arglead) then
        items[#items + 1] = s
      end
    end
  end
  return items
end

local GIT_FLAGS = { "--all", "--base", "--cached", "--current", "--no-untracked", "--rev", "--staged" }
local LOG_FLAGS = { "--all", "--max-count" }
local COMPARE_FLAGS = { "--direct" }
local NATIVE_INSTALL_FLAGS = { "--force", "--source", "--source-dir=" }

local function complete_git_args(sub_args, arglead)
  if arglead:sub(1, 1) == "-" then
    return filter_prefix(GIT_FLAGS, arglead)
  end
  local prev = sub_args[#sub_args - 1]
  if prev == "--base" or prev == "--rev" then
    return {}
  end
  return complete_files(arglead)
end

local HUNK_ACTIONS = {
  toggle = { method = "toggle_stage_hunk", desc = "Toggle staged state for the current Git hunk" },
  stage = { method = "stage_hunk", desc = "Stage the current Git hunk" },
  unstage = { method = "unstage_hunk", desc = "Unstage the current Git hunk" },
  discard = { method = "discard_hunk", desc = "Discard the current Git hunk" },
  ["apply-left"] = { method = "apply_left_hunk", range_method = "apply_left_range", desc = "Apply left hunk (or range) to right target" },
  ["apply-right"] = { method = "apply_right_hunk", range_method = "apply_right_range", desc = "Apply right hunk (or range) to left target" },
  ["apply-left-others"] = { method = "apply_left_others", desc = "Apply left side to every other hunk" },
  ["apply-right-others"] = { method = "apply_right_others", desc = "Apply right side to every other hunk" },
}

local HUNK_ACTION_NAMES = vim.tbl_keys(HUNK_ACTIONS)
table.sort(HUNK_ACTION_NAMES)

local NATIVE_ACTION_NAMES = { "install", "status" }

local function run_native_install(args, opts)
  local install_opts = { force = opts.bang == true }
  for _, arg in ipairs(args) do
    if arg == "--force" or arg == "-f" then
      install_opts.force = true
    elseif arg == "--source" then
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
      "DiffBandit native install"
    )
    return
  end
  if res.skipped then
    nvim.notify_info(
      string.format("native core %s already installed (%s)", res.version, res.path),
      "DiffBandit native install"
    )
  else
    nvim.notify_info(
      string.format("installed native core %s (%s) -> %s", res.version, res.target, res.path),
      "DiffBandit native install"
    )
  end
end

local function run_native_status()
  local st = diffbandit.native_status()
  if st.available then
    nvim.notify_info(
      string.format("backend: rust (ABI v%d) | %s", st.abi_version, tostring(st.path)),
      "DiffBandit native status"
    )
  elseif st.disabled then
    nvim.notify_info(
      "backend: lua (native disabled via DIFFBANDIT_NATIVE=0 / g:diffbandit_native=false)",
      "DiffBandit native status"
    )
  else
    nvim.notify_info(
      string.format(
        "backend: lua (pure fallback; run :DiffBandit native install for %s %s)",
        st.default_version,
        st.target or "this platform"
      ),
      "DiffBandit native status"
    )
  end
end

local help_ns = vim.api.nvim_create_namespace("DiffBanditCommandHelp")
local open_help = nil

local function close_help()
  if open_help and open_help.win and vim.api.nvim_win_is_valid(open_help.win) then
    pcall(vim.api.nvim_win_close, open_help.win, true)
  end
  open_help = nil
end

local HELP_SECTIONS = {
  {
    name = "Git / Jujutsu",
    rows = {
      { ":DiffBandit", "Open the Git workflow menu (same as :DiffBandit menu)" },
      { ":DiffBandit git [flags] [paths]", "Open Git diff view (--staged, --all, --base, --rev)" },
      { ":DiffBandit current [flags] [path]", "Open Git diff view for the current file" },
      { ":DiffBandit commit [flags] [paths]", "Toggle the Git commit panel" },
      { ":DiffBandit menu [flags] [paths]", "Open the Git workflow menu" },
      { ":DiffBandit log [--all] [--max-count N]", "Open the Git / jj log browser" },
      { ":DiffBandit branches", "Open the branches & divergence workspace" },
      { ":DiffBandit stashes", "Open the Git stashes workspace" },
      { ":DiffBandit rebase [base]", "Open the visual interactive rebase planner" },
      { ":DiffBandit show [rev]", "Open a read-only review for a commit" },
      { ":DiffBandit compare [base] [target]", "Compare two refs (--direct skips merge-base)" },
      { ":DiffBandit checkout [branch]", "Checkout a Git branch with safeguards" },
      { ":DiffBandit reflog", "Open Git Reflog Time Machine (or jj ops)" },
      { ":DiffBandit ops", "Open Jujutsu Operation Log (time machine)" },
      { ":DiffBandit pr [number]", "Open GitHub PR browser or review PR #number (via gh)" },
      { ":DiffBandit merge [path]", "Open three-pane merge conflict resolver" },
    },
  },
  {
    name = "Diff & Files",
    rows = {
      { ":DiffBandit diff <left> <right>", "Compare two files" },
      { ":DiffBandit buffers <a> <b>", "Compare two loaded buffers by buffer number" },
      { ":DiffBandit from-diff", "Open two native diff windows in DiffBandit" },
      { ":DiffBandit orig [buffer]", "Compare a buffer with the file on disk" },
      { ":DiffBandit folder <left> <right>", "Open recursive folder comparison" },
    },
  },
  {
    name = "Hunks & Actions",
    rows = {
      { ":DiffBandit hunk toggle|stage|unstage|discard", "Stage, unstage, toggle, or discard current hunk" },
      { ":[range]DiffBandit hunk apply-left|apply-right", "Apply hunk (or range) to opposite side" },
      { ":DiffBandit hunk apply-left-others|apply-right-others", "Apply to every hunk except the current one" },
      { ":DiffBandit fold [on|off|toggle|N]", "Toggle or configure unchanged-line folding (N context lines)" },
      { ":DiffBandit review [comment|suggest|inbox|export|copy|clear]", "Leave and export local diff review comments (Markdown/Compact/JSON)" },
      { ":DiffBandit image [mode|toggle|on|off]", "Toggle visual image diff or switch mode (side-by-side, swipe, onion, diff, subtract)" },
      { ":DiffBandit undo", "Undo the last DiffBandit action for the current file" },
    },
  },
  {
    name = "Native Core & General",
    rows = {
      { ":DiffBandit native status", "Show native Rust core vs pure-Lua status" },
      { ":DiffBandit native install [--force] [--source]", "Download or build libdiffbandit_ffi" },
      { ":DiffBandit close", "Close the DiffBandit view in the current tab" },
      { ":DiffBandit help", "Show this command summary (:help diffbandit-commands)" },
    },
  },
}

local function build_help_lines()
  local max_lhs = 0
  for _, section in ipairs(HELP_SECTIONS) do
    for _, row in ipairs(section.rows) do
      max_lhs = math.max(max_lhs, vim.fn.strdisplaywidth(row[1]))
    end
  end

  local lines = {}
  local marks = {}
  local function add(text, hl)
    lines[#lines + 1] = text
    if hl then
      marks[#marks + 1] = { row = #lines - 1, col = 0, end_col = #text, hl = hl }
    end
  end

  for idx, section in ipairs(HELP_SECTIONS) do
    if idx > 1 then
      add("")
    end
    add(" " .. section.name, "DiffBanditStatusAccent")
    for _, row in ipairs(section.rows) do
      local lhs, rhs = row[1], row[2]
      local pad = string.rep(" ", max_lhs - vim.fn.strdisplaywidth(lhs) + 2)
      local line = "   " .. lhs .. pad .. rhs
      local row_idx = #lines
      lines[#lines + 1] = line
      marks[#marks + 1] = { row = row_idx, col = 3, end_col = 3 + #lhs, hl = "DiffBanditAccentText" }
      marks[#marks + 1] = { row = row_idx, col = 3 + #lhs + #pad, end_col = #line, hl = "DiffBanditStatus" }
    end
  end
  local close_key = config_mod.close_key(state.get_config())
  local close_tip = close_key and (close_key .. " or <Esc>") or "<Esc>"
  add("")
  add(" Tip: " .. close_tip .. " closes this window. Full docs: :help diffbandit-commands", "DiffBanditMutedText")
  return lines, marks, close_key
end

function M.show_help()
  if open_help and open_help.win and vim.api.nvim_win_is_valid(open_help.win) then
    close_help()
    return nil
  end
  if not state.highlights_ready then
    require("diffbandit.highlights").apply(state.get_config())
    state.highlights_ready = true
  end
  local lines, marks, close_key = build_help_lines()
  local width = 0
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  width = math.max(40, math.min(width + 2, vim.o.columns - 4))
  local height = math.max(1, math.min(#lines, vim.o.lines - 4))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for _, mark in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, help_ns, mark.row, mark.col, {
      end_col = mark.end_col,
      hl_group = mark.hl,
    })
  end
  for name, value in pairs({ modifiable = false, bufhidden = "wipe", filetype = "diffbandit-help" }) do
    pcall(vim.api.nvim_set_option_value, name, value, { buf = buf })
  end

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " DiffBandit commands ",
    title_pos = "center",
    zindex = 250,
  })
  pcall(vim.api.nvim_set_option_value, "cursorline", true, { win = win })
  pcall(vim.api.nvim_set_option_value, "wrap", false, { win = win })
  open_help = { win = win, buf = buf }

  local map_opts = { buffer = buf, nowait = true, noremap = true, silent = true }
  for _, lhs in ipairs({ "<Esc>", close_key or "" }) do
    if lhs ~= "" then
      vim.keymap.set("n", lhs, close_help, map_opts)
    end
  end
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(close_help)
    end,
  })
  return win
end

local SUBCOMMANDS = {
  diff = {
    desc = "Open DiffBandit diff view for two files",
    run = function(args)
      if #args < 2 then
        nvim.notify_error("provide two file paths", "DiffBandit diff")
        return
      end
      local left = vim.fn.expand(args[1])
      local right = vim.fn.expand(args[2])
      report(diffbandit.files(left, right))
    end,
    complete = function(_, arglead)
      return complete_files(arglead)
    end,
  },
  buffers = {
    desc = "Open DiffBandit diff view for two buffers",
    run = function(args)
      if #args < 2 then
        nvim.notify_error("provide two buffer numbers", "DiffBandit buffers")
        return
      end
      local bufnr_a = tonumber(args[1])
      local bufnr_b = tonumber(args[2])
      if not bufnr_a or not vim.api.nvim_buf_is_valid(bufnr_a) then
        nvim.notify_error("invalid first buffer", "DiffBandit buffers")
        return
      end
      if not bufnr_b or not vim.api.nvim_buf_is_valid(bufnr_b) then
        nvim.notify_error("invalid second buffer", "DiffBandit buffers")
        return
      end
      report(diffbandit.buffers(bufnr_a, bufnr_b))
    end,
    complete = function(_, arglead)
      return complete_bufnrs(arglead)
    end,
  },
  ["from-diff"] = {
    desc = "Open the current native diff pair in DiffBandit",
    run = function()
      local windows = vim.tbl_filter(function(win)
        return vim.wo[win].diff
      end, vim.api.nvim_tabpage_list_wins(0))

      if #windows ~= 2 then
        nvim.notify_error("expected exactly two native diff windows in this tab", "DiffBandit from-diff")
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
        nvim.notify_error("expected two distinct buffers", "DiffBandit from-diff")
        return
      end
      if diffbandit.owns_buffer(left) or diffbandit.owns_buffer(right) then
        nvim.notify_error("a buffer is already open in DiffBandit", "DiffBandit from-diff")
        return
      end

      local function can_edit(buf)
        return vim.bo[buf].modifiable and not vim.bo[buf].readonly
      end

      report(diffbandit.buffers(left, right, {
        editable_left = can_edit(left),
        editable_right = can_edit(right),
      }))
    end,
  },
  orig = {
    desc = "Compare a buffer with the file on disk",
    run = function(args)
      local bufnr = 0
      if args[1] then
        -- A number names the buffer; bufnr("3") would match names containing 3.
        bufnr = tonumber(args[1]) or vim.fn.bufnr(args[1])
        if bufnr < 0 or not vim.api.nvim_buf_is_valid(bufnr) then
          nvim.notify_error("no buffer matches " .. args[1], "DiffBandit orig")
          return
        end
      end
      report(diffbandit.orig(bufnr))
    end,
    complete = function(_, arglead)
      return complete_buffers(arglead)
    end,
  },
  folder = {
    desc = "Open DiffBandit folder diff view",
    run = function(args)
      if #args < 2 then
        nvim.notify_error("provide two folder paths", "DiffBandit folder")
        return
      end
      local left = vim.fn.expand(args[1])
      local right = vim.fn.expand(args[2])
      report(diffbandit.folder_diff(left, right))
    end,
    complete = function(_, arglead)
      return complete_dirs(arglead)
    end,
  },
  git = {
    desc = "Open DiffBandit git diff view",
    run = function(args)
      report(diffbandit.git(parse_git_args(args, {})))
    end,
    complete = complete_git_args,
  },
  current = {
    desc = "Open DiffBandit git diff view for the current file",
    run = function(args)
      local git_opts = parse_git_args(args, { scope = "current" })
      local path
      if #git_opts.pathspecs > 0 then
        path = git_opts.pathspecs[1]
        git_opts.pathspecs = {}
      end
      report(diffbandit.git_file(path, git_opts))
    end,
    complete = complete_git_args,
  },
  commit = {
    desc = "Toggle the DiffBandit Git commit panel",
    run = function(args)
      report(diffbandit.commit_panel(parse_git_args(args, {})))
    end,
    complete = complete_git_args,
  },
  menu = {
    desc = "Open the DiffBandit Git workflow menu",
    run = function(args)
      report(diffbandit.git_menu(parse_git_args(args, {})))
    end,
    complete = complete_git_args,
  },
  log = {
    desc = "Open the DiffBandit Git log browser",
    run = function(args)
      report(diffbandit.git_log(parse_log_args(args)))
    end,
    complete = function(sub_args, arglead)
      if arglead:sub(1, 1) == "-" then
        return filter_prefix(LOG_FLAGS, arglead)
      end
      if sub_args[#sub_args - 1] == "--max-count" then
        return {}
      end
      return complete_files(arglead)
    end,
  },
  branches = {
    desc = "Open the DiffBandit Git branches & divergence workspace",
    run = function(args)
      report(diffbandit.git_branches(parse_git_args(args, {})))
    end,
  },
  stashes = {
    desc = "Open the DiffBandit Git stashes workspace",
    run = function(args)
      report(diffbandit.git_stashes(parse_git_args(args, {})))
    end,
  },
  rebase = {
    desc = "Open the DiffBandit visual interactive rebase planner",
    run = function(args)
      report(diffbandit.git_rebase(args[1]))
    end,
  },
  show = {
    desc = "Open a read-only DiffBandit review for a commit",
    run = function(args)
      report(diffbandit.git_commit(args[1]))
    end,
  },
  compare = {
    desc = "Open a read-only DiffBandit comparison between two refs",
    run = function(args)
      local base, target, compare_opts = parse_compare_args(args)
      if not base or not target then
        report(diffbandit.git_compare_branches(compare_opts))
        return
      end
      report(diffbandit.git_compare(base, target, compare_opts))
    end,
    complete = function(_, arglead)
      if arglead:sub(1, 1) == "-" then
        return filter_prefix(COMPARE_FLAGS, arglead)
      end
      return {}
    end,
  },
  checkout = {
    desc = "Checkout a Git branch with DiffBandit safeguards",
    run = function(args)
      report(diffbandit.git_checkout(args[1]))
    end,
  },
  reflog = {
    desc = "Open DiffBandit Git Reflog Time Machine (or jj Operation Log)",
    run = function()
      report(diffbandit.git_reflog())
    end,
  },
  ops = {
    desc = "Open DiffBandit Jujutsu Operation Log (time machine)",
    run = function()
      report(diffbandit.jj_ops())
    end,
  },
  pr = {
    desc = "Open GitHub PR browser or review PR #number (via gh CLI)",
    run = function(args)
      local first = args[1]
      if not first or first == "" then
        report(diffbandit.git_prs({}))
        return
      end
      if first:match("^%-%-") then
        local filter = first:sub(3):gsub("%-", "_")
        report(diffbandit.git_prs({ filter = filter }))
        return
      end
      report(diffbandit.git_pr(first, {}))
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix({ "--review-requested", "--open", "--mine", "--drafts", "--closed" }, arglead)
      end
      return {}
    end,
  },
  merge = {
    desc = "Open DiffBandit merge conflict resolver",
    run = function(args)
      report(diffbandit.merge(args[1]))
    end,
    complete = function(_, arglead)
      return complete_files(arglead)
    end,
  },
  close = {
    desc = "Close the DiffBandit view in the current tab",
    run = function()
      diffbandit.close()
    end,
  },
  undo = {
    desc = "Undo the last DiffBandit action for the current file",
    run = function()
      diffbandit.undo()
    end,
  },
  fold = {
    desc = "Toggle or configure folding of unchanged lines (on|off|toggle|N)",
    run = function(args)
      local arg = args[1]
      if not arg or arg == "" or arg == "toggle" then
        diffbandit.toggle_fold()
        return
      end
      if arg == "on" or arg == "enable" then
        local ctx = tonumber(args[2])
        diffbandit.set_fold(true, ctx and { context = ctx } or nil)
        return
      end
      if arg == "off" or arg == "disable" then
        diffbandit.set_fold(false)
        return
      end
      local ctx = tonumber(arg)
      if ctx and ctx >= 0 then
        diffbandit.set_fold(true, { context = ctx })
        return
      end
      nvim.notify_error(
        string.format("expected on, off, toggle, or a non-negative context line count (got %q)", arg),
        "DiffBandit fold"
      )
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix({ "on", "off", "toggle" }, arglead)
      end
      return {}
    end,
  },
  review = {
    desc = "Add, inspect, or export local diff review comments",
    run = function(args, opts)
      local action = args[1] or "export"
      local range = (opts and opts.range and opts.range > 0) and { opts.line1, opts.line2 } or nil
      if action == "comment" then
        diffbandit.review_comment(range)
      elseif action == "suggest" then
        diffbandit.review_suggest(range)
      elseif action == "inbox" then
        diffbandit.review_inbox()
      elseif action == "export" then
        diffbandit.review_export()
      elseif action == "copy" then
        diffbandit.review_copy(args[2])
      elseif action == "clear" then
        diffbandit.review_clear()
      else
        nvim.notify_error(
          string.format("unknown review action %q (expected comment, suggest, inbox, export, copy, or clear)", action),
          "DiffBandit review"
        )
      end
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix({ "comment", "suggest", "inbox", "export", "copy", "clear" }, arglead)
      elseif sub_args[1] == "copy" and #sub_args == 2 then
        return filter_prefix({ "markdown", "compact", "json" }, arglead)
      end
      return {}
    end,
  },
  image = {
    desc = "Toggle visual image diff or switch comparison mode",
    run = function(args)
      local arg = args[1]
      if not arg or arg == "" or arg == "toggle" then
        diffbandit.toggle_image_diff()
        return
      end
      if arg == "on" then
        diffbandit.toggle_image_diff(true)
        return
      end
      if arg == "off" or arg == "hex" or arg == "xml" then
        diffbandit.toggle_image_diff(false)
        return
      end
      if not diffbandit.set_image_mode(arg) then
        nvim.notify_error(
          string.format("unknown image mode %q (expected side-by-side, swipe, onion, diff, subtract, on, off, or toggle)", arg),
          "DiffBandit image"
        )
      end
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix({ "toggle", "on", "off", "side-by-side", "swipe", "onion", "diff", "subtract" }, arglead)
      end
      return {}
    end,
  },
  hunk = {
    desc = "Run a DiffBandit hunk action (stage, unstage, toggle, discard, apply-*)",
    run = function(args, opts)
      local action_name = args[1]
      if not action_name or action_name == "" then
        nvim.notify_error(
          "specify a hunk action: " .. table.concat(HUNK_ACTION_NAMES, ", "),
          "DiffBandit hunk"
        )
        return
      end
      local action = HUNK_ACTIONS[action_name]
      if not action then
        local hint = closest_match(action_name, HUNK_ACTION_NAMES)
        local msg = string.format("unknown hunk action %q", action_name)
        if hint then
          msg = msg .. string.format(". Did you mean ':DiffBandit hunk %s'?", hint)
        else
          msg = msg .. ". Valid actions: " .. table.concat(HUNK_ACTION_NAMES, ", ")
        end
        nvim.notify_error(msg, "DiffBandit hunk")
        return
      end
      if action.range_method and opts and opts.range and opts.range > 0 then
        diffbandit[action.range_method](opts.line1, opts.line2)
      else
        diffbandit[action.method]()
      end
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix(HUNK_ACTION_NAMES, arglead)
      end
      return {}
    end,
  },
  native = {
    desc = "Manage the optional libdiffbandit_ffi native Rust core (status, install)",
    run = function(args, opts)
      local action = args[1]
      if not action or action == "" or action == "status" then
        run_native_status()
        return
      end
      if action == "install" then
        run_native_install(vim.list_slice(args, 2), opts or {})
        return
      end
      local hint = closest_match(action, NATIVE_ACTION_NAMES)
      local msg = string.format("unknown native action %q", action)
      if hint then
        msg = msg .. string.format(". Did you mean ':DiffBandit native %s'?", hint)
      else
        msg = msg .. ". Valid actions: install, status"
      end
      nvim.notify_error(msg, "DiffBandit native")
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix(NATIVE_ACTION_NAMES, arglead)
      end
      if sub_args[1] == "install" then
        return filter_prefix(NATIVE_INSTALL_FLAGS, arglead)
      end
      return {}
    end,
  },
  move = {
    desc = "Control moved-block detection (on, off, toggle, jump, align)",
    run = function(args)
      local session = diffbandit.active_session and diffbandit.active_session() or nil
      if not session then
        nvim.notify_error("no active DiffBandit diff session", "DiffBandit move")
        return
      end
      local action = (args[1] or "toggle"):lower()
      if action == "on" then
        session:set_moved_blocks(true)
      elseif action == "off" then
        session:set_moved_blocks(false)
      elseif action == "toggle" then
        session:toggle_moved_blocks()
      elseif action == "jump" then
        session:jump_moved_peer()
      elseif action == "align" then
        session:toggle_align_moved()
      else
        nvim.notify_error("unknown move action " .. tostring(action) .. " (expected on|off|toggle|jump|align)", "DiffBandit move")
      end
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix({ "on", "off", "toggle", "jump", "align" }, arglead)
      end
      return {}
    end,
  },
  structured = {
    desc = "Toggle Smart structured / lockfile diff view (on, off, toggle)",
    run = function(args)
      local session = diffbandit.active_session and diffbandit.active_session() or nil
      if not session then
        nvim.notify_error("no active DiffBandit diff session", "DiffBandit structured")
        return
      end
      local action = (args[1] or "toggle"):lower()
      if action == "on" then
        session:set_structured_view(true)
      elseif action == "off" then
        session:set_structured_view(false)
      elseif action == "toggle" then
        session:toggle_structured_view()
      else
        nvim.notify_error("unknown structured action " .. tostring(action) .. " (expected on|off|toggle)", "DiffBandit structured")
      end
    end,
    complete = function(sub_args, arglead)
      if #sub_args <= 1 then
        return filter_prefix({ "on", "off", "toggle" }, arglead)
      end
      return {}
    end,
  },
  help = {
    desc = "Show DiffBandit command summary",
    run = function()
      M.show_help()
    end,
  },
}

local SUBCOMMAND_NAMES = vim.tbl_keys(SUBCOMMANDS)
table.sort(SUBCOMMAND_NAMES)

M.SUBCOMMAND_NAMES = SUBCOMMAND_NAMES

local function looks_like_legacy_two_files(args)
  if #args ~= 2 then
    return false
  end
  local a, b = args[1], args[2]
  if a:sub(1, 1) == "-" or b:sub(1, 1) == "-" then
    return false
  end
  local exp_a = vim.fn.expand(a)
  local exp_b = vim.fn.expand(b)
  if vim.fn.filereadable(exp_a) == 1 or vim.fn.filereadable(exp_b) == 1 then
    return true
  end
  if a:find("[/%.~]") or b:find("[/%.~]") then
    return true
  end
  return closest_match(a, SUBCOMMAND_NAMES) == nil
end

function M.dispatch(opts)
  opts = opts or {}
  local args = opts.fargs or {}

  -- Bare :DiffBandit opens the Git workflow menu.
  if #args == 0 then
    SUBCOMMANDS.menu.run({}, opts)
    return
  end

  local sub = args[1]
  local entry = SUBCOMMANDS[sub]
  if entry then
    entry.run(vim.list_slice(args, 2), opts)
    return
  end

  -- Backward compatibility for legacy :DiffBandit <left> <right>.
  if looks_like_legacy_two_files(args) then
    M.warn_deprecated(
      "DiffBandit <left> <right>",
      "DiffBandit <left> <right>",
      string.format("DiffBandit diff %s %s", format_arg(args[1]), format_arg(args[2])),
      "DiffBandit diff <left> <right>"
    )
    SUBCOMMANDS.diff.run(args, opts)
    return
  end

  local hint = closest_match(sub, SUBCOMMAND_NAMES)
  local msg = string.format("unknown subcommand %q", sub)
  if hint then
    msg = msg .. string.format(". Did you mean ':DiffBandit %s'?", hint)
  end
  msg = msg .. " Run ':DiffBandit help' for available subcommands."
  nvim.notify_error(msg)
end

-- Execute a deprecated legacy :DiffBandit* command by warning once per session
-- with the exact equivalent :DiffBandit command and forwarding to M.dispatch.
function M.run_deprecated(old_name, target_tokens, opts, extra)
  opts = opts or {}
  extra = extra or {}
  local fargs = opts.fargs or {}

  local range_prefix = format_range(opts)
  local old_display = range_prefix .. old_name .. (opts.bang and "!" or "")

  local new_parts = { "DiffBandit" }
  for _, tok in ipairs(target_tokens) do
    new_parts[#new_parts + 1] = tok
  end
  if extra.bang_as_force and opts.bang then
    new_parts[#new_parts + 1] = "--force"
  end
  for _, arg in ipairs(fargs) do
    new_parts[#new_parts + 1] = format_arg(arg)
  end
  local new_display = range_prefix .. table.concat(new_parts, " ")

  local compact_display = range_prefix .. "DiffBandit " .. table.concat(target_tokens, " ")
  M.warn_deprecated(old_name, old_display, new_display, compact_display)

  local forwarded_fargs = {}
  for _, tok in ipairs(target_tokens) do
    forwarded_fargs[#forwarded_fargs + 1] = tok
  end
  for _, arg in ipairs(fargs) do
    forwarded_fargs[#forwarded_fargs + 1] = arg
  end

  M.dispatch({
    fargs = forwarded_fargs,
    range = opts.range or 0,
    line1 = opts.line1,
    line2 = opts.line2,
    bang = opts.bang == true,
  })
end

function M.complete(arglead, cmdline, cursorpos)
  local before = cmdline:sub(1, cursorpos or #cmdline)
  -- Strip optional range/modifiers and the :DiffBandit[!] command prefix.
  local rest = before:match("DiffBandit!?%s+(.*)$")
  if not rest then
    return {}
  end

  local trailing_space = rest:match("%s$") ~= nil
  local tokens = {}
  for tok in rest:gmatch("%S+") do
    tokens[#tokens + 1] = tok
  end

  if #tokens == 0 or (#tokens == 1 and not trailing_space) then
    return filter_prefix(SUBCOMMAND_NAMES, arglead)
  end

  local sub = tokens[1]
  local entry = SUBCOMMANDS[sub]
  if not entry or not entry.complete then
    return {}
  end

  local sub_args = vim.list_slice(tokens, 2)
  if trailing_space then
    sub_args[#sub_args + 1] = ""
  end
  return entry.complete(sub_args, arglead)
end

-- Legacy completion helper used by deprecated :DiffBanditBuffers so it keeps
-- working cleanly while deprecated.
M.complete_bufnrs = complete_bufnrs

return M
