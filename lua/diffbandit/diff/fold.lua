-- Unchanged-line folding for 2-way diff sessions and 3-way merge views.
--
-- Pure range computation derives 1:1 matched unchanged gaps (pairs for 2-way,
-- triples for 3-way) outside every hunk plus `context` lines. Window helpers
-- apply/clear manual folds, format `foldtext`, and mirror fold open/close
-- state across sibling panes so every pane keeps identical screen-row height.
local config_mod = require("diffbandit.config")
local layout = require("diffbandit.util.layout")
local native = require("diffbandit.native")
local smooth_scroll = require("diffbandit.util.smooth_scroll")
local ui = require("diffbandit.util.ui")

local M = {}

local DEFAULT_CONTEXT = 3
local DEFAULT_MIN_LINES = 3
local DEFAULT_TOGGLE_KEY = "gzf"

--- Resolved ui.fold settings.
function M.config(cfg)
  local fold = config_mod.section(cfg, "ui", "fold")
  local context = tonumber(fold.context)
  if context == nil then
    context = DEFAULT_CONTEXT
  end
  local min_lines = tonumber(fold.min_lines)
  if min_lines == nil then
    min_lines = DEFAULT_MIN_LINES
  end
  local toggle_key = fold.toggle_key
  if toggle_key == nil then
    toggle_key = DEFAULT_TOGGLE_KEY
  elseif toggle_key == false or toggle_key == "" then
    toggle_key = nil
  end
  return {
    enabled = fold.enabled == true,
    context = math.max(0, math.floor(context)),
    min_lines = math.max(2, math.floor(min_lines)),
    toggle_key = toggle_key,
  }
end

--- Compute paired foldable unchanged spans for a 2-way diff view.
--- Each entry is `{ id, left = { start, finish }, right = { start, finish }, count }`.
--- Files with zero hunks stay unfolded so notices and identical files stay visible.
function M.compute_pairs(view, opts)
  opts = opts or {}
  if not view or #(view.chunks or {}) == 0 then
    return {}
  end
  local context = math.max(0, math.floor(tonumber(opts.context) or DEFAULT_CONTEXT))
  local min_lines = math.max(2, math.floor(tonumber(opts.min_lines) or DEFAULT_MIN_LINES))
  local left_count = tonumber(opts.left_count) or #(view.left or {})
  local right_count = tonumber(opts.right_count) or #(view.right or {})
  if left_count < min_lines or right_count < min_lines then
    return {}
  end

  local n = native.get()
  if n and n.compute_fold_pairs then
    local pairs_res = n.compute_fold_pairs(view.chunks, left_count, right_count, {
      context = context,
      min_lines = min_lines,
    })
    if pairs_res then
      return pairs_res
    end
  end

  local groups = {}
  local run_l_start, run_l_end
  local run_r_start, run_r_end

  local function flush()
    if not run_l_start then
      return
    end
    local has_above = run_l_start > 1 or run_r_start > 1
    local has_below = run_l_end < left_count or run_r_end < right_count
    local trim_top = has_above and context or 0
    local trim_bot = has_below and context or 0
    local fl_s = run_l_start + trim_top
    local fl_e = run_l_end - trim_bot
    local fr_s = run_r_start + trim_top
    local fr_e = run_r_end - trim_bot
    local count = fl_e - fl_s + 1
    if count >= min_lines and (fr_e - fr_s + 1) == count then
      groups[#groups + 1] = {
        id = #groups + 1,
        left = { start = fl_s, finish = fl_e },
        right = { start = fr_s, finish = fr_e },
        count = count,
      }
    end
    run_l_start, run_l_end, run_r_start, run_r_end = nil, nil, nil, nil
  end

  for _, meta in ipairs(view.line_meta or {}) do
    local l = meta.left_index
    local r = meta.right_index
    if meta.kind == "context" and l and r and l <= left_count and r <= right_count then
      if run_l_start and l == run_l_end + 1 and r == run_r_end + 1 then
        run_l_end = l
        run_r_end = r
      else
        flush()
        run_l_start, run_l_end = l, l
        run_r_start, run_r_end = r, r
      end
    else
      flush()
    end
  end
  flush()

  return groups
end

--- Compute tripled foldable unchanged spans for a 3-way merge view.
--- `local_result_view` maps left=local, right=result;
--- `result_remote_view` maps left=remote, right=result.
--- Each entry is `{ id, ["local"] = { start, finish }, result = { start, finish }, remote = { start, finish }, count }`.
function M.compute_triples(local_result_view, result_remote_view, opts)
  opts = opts or {}
  if not (local_result_view and result_remote_view) then
    return {}
  end
  if #(local_result_view.chunks or {}) == 0 and #(result_remote_view.chunks or {}) == 0 then
    return {}
  end
  local context = math.max(0, math.floor(tonumber(opts.context) or DEFAULT_CONTEXT))
  local min_lines = math.max(2, math.floor(tonumber(opts.min_lines) or DEFAULT_MIN_LINES))
  local local_count = tonumber(opts.local_count) or #(local_result_view.left or {})
  local result_count = tonumber(opts.result_count) or #(local_result_view.right or {})
  local remote_count = tonumber(opts.remote_count) or #(result_remote_view.left or {})
  if local_count < min_lines or result_count < min_lines or remote_count < min_lines then
    return {}
  end

  local n = native.get()
  if n and n.compute_fold_triples then
    local triples_res = n.compute_fold_triples(
      local_result_view.chunks,
      result_remote_view.chunks,
      local_count,
      result_count,
      remote_count,
      { context = context, min_lines = min_lines }
    )
    if triples_res then
      return triples_res
    end
  end

  local local_ctx = {}
  for _, meta in ipairs(local_result_view.line_meta or {}) do
    if meta.kind == "context" and meta.left_index and meta.right_index
        and meta.left_index <= local_count and meta.right_index <= result_count then
      local_ctx[meta.right_index] = meta.left_index
    end
  end

  local remote_ctx = {}
  for _, meta in ipairs(result_remote_view.line_meta or {}) do
    if meta.kind == "context" and meta.left_index and meta.right_index
        and meta.left_index <= remote_count and meta.right_index <= result_count then
      remote_ctx[meta.right_index] = meta.left_index
    end
  end

  local groups = {}
  local run_l_s, run_l_e
  local run_r_s, run_r_e
  local run_m_s, run_m_e

  local function flush()
    if not run_r_s then
      return
    end
    local has_above = run_r_s > 1 or run_l_s > 1 or run_m_s > 1
    local has_below = run_r_e < result_count or run_l_e < local_count or run_m_e < remote_count
    local trim_top = has_above and context or 0
    local trim_bot = has_below and context or 0
    local fl_s, fl_e = run_l_s + trim_top, run_l_e - trim_bot
    local fr_s, fr_e = run_r_s + trim_top, run_r_e - trim_bot
    local fm_s, fm_e = run_m_s + trim_top, run_m_e - trim_bot
    local count = fr_e - fr_s + 1
    if count >= min_lines and (fl_e - fl_s + 1) == count and (fm_e - fm_s + 1) == count then
      groups[#groups + 1] = {
        id = #groups + 1,
        ["local"] = { start = fl_s, finish = fl_e },
        result = { start = fr_s, finish = fr_e },
        remote = { start = fm_s, finish = fm_e },
        count = count,
      }
    end
    run_l_s, run_l_e, run_r_s, run_r_e, run_m_s, run_m_e = nil, nil, nil, nil, nil, nil
  end

  for r = 1, result_count do
    local l = local_ctx[r]
    local m = remote_ctx[r]
    if l and m then
      if run_r_s and l == run_l_e + 1 and m == run_m_e + 1 then
        run_l_e = l
        run_r_e = r
        run_m_e = m
      else
        flush()
        run_l_s, run_l_e = l, l
        run_r_s, run_r_e = r, r
        run_m_s, run_m_e = m, m
      end
    else
      flush()
    end
  end
  flush()

  return groups
end

--- Clean foldtext for DiffBandit panes (invoked via v:lua).
function M.foldtext()
  local s = vim.v.foldstart
  local e = vim.v.foldend
  local count = math.max(1, e - s + 1)
  return string.format(" ··· %d unchanged %s ···", count, count == 1 and "line" or "lines")
end

local FOLDTEXT_EXPR = "v:lua.require'diffbandit.diff.fold'.foldtext()"

local function bump_fold_version(win)
  if win and vim.api.nvim_win_is_valid(win) then
    vim.w[win].diffbandit_fold_version = (tonumber(vim.w[win].diffbandit_fold_version) or 0) + 1
  end
end

--- Record currently open fold intervals on `side` so a live-edit re-diff can
--- keep manually expanded regions open instead of slamming them shut.
function M.capture_open_intervals(win, groups, side)
  if not (win and vim.api.nvim_win_is_valid(win) and groups and #groups > 0) then
    return nil
  end
  local open = {}
  pcall(vim.api.nvim_win_call, win, function()
    for _, g in ipairs(groups) do
      local r = g[side]
      if r and vim.fn.foldclosed(r.start) == -1 then
        open[#open + 1] = { start = r.start, finish = r.finish }
      end
    end
  end)
  return open
end

--- Build initial closed-state map `{ [group.id] = true|false }` for `groups`.
--- Any group overlapping `opts.open_intervals` (on `opts.side`) or containing
--- `opts.keep_unfolded_line` starts open (`false`).
function M.initial_states(groups, opts)
  opts = opts or {}
  local states = {}
  local side = opts.side
  local open_intervals = opts.open_intervals or {}
  local keep_line = tonumber(opts.keep_unfolded_line)

  for _, g in ipairs(groups or {}) do
    local closed = true
    local r = side and g[side] or nil
    if r then
      if keep_line and keep_line >= r.start and keep_line <= r.finish then
        closed = false
      else
        for _, iv in ipairs(open_intervals) do
          if r.start <= iv.finish and iv.start <= r.finish then
            closed = false
            break
          end
        end
      end
    end
    states[g.id] = closed
  end
  return states
end

--- Apply manual folds to a single source window for `side`.
function M.apply_window(win, groups, side, states, opts)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  opts = opts or {}
  local buf = vim.api.nvim_win_get_buf(win)
  local line_count = vim.api.nvim_buf_line_count(buf)
  local ranges = {}
  states = states or {}

  vim.api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = win })
  vim.api.nvim_set_option_value("foldminlines", 1, { scope = "local", win = win })
  vim.api.nvim_set_option_value("foldtext", FOLDTEXT_EXPR, { scope = "local", win = win })
  vim.api.nvim_set_option_value("foldenable", true, { scope = "local", win = win })
  vim.api.nvim_set_option_value("fillchars", layout.fold_fillchars(opts.hide_vert), { scope = "local", win = win })

  smooth_scroll.sync_scroll(win, function()
    pcall(vim.api.nvim_win_call, win, function()
      local view = vim.fn.winsaveview()
      vim.cmd("silent! normal! zE")
      for _, g in ipairs(groups or {}) do
        local r = g[side]
        if r and r.start >= 1 and r.finish <= line_count and r.finish > r.start then
          ranges[#ranges + 1] = { start = r.start, finish = r.finish }
          vim.cmd(string.format("silent %d,%dfold", r.start, r.finish))
          if states[g.id] == false then
            vim.cmd(string.format("silent %d,%dfoldopen!", r.start, r.finish))
          end
        end
      end
      pcall(vim.fn.winrestview, view)
    end)
  end)

  vim.w[win].diffbandit_fold_ranges = ranges
  bump_fold_version(win)
end

--- Clear DiffBandit folds on a single source window.
function M.clear_window(win, opts)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  opts = opts or {}
  smooth_scroll.sync_scroll(win, function()
    pcall(vim.api.nvim_win_call, win, function()
      local view = vim.fn.winsaveview()
      vim.cmd("silent! normal! zE")
      pcall(vim.fn.winrestview, view)
    end)
  end)
  vim.api.nvim_set_option_value("foldenable", false, { scope = "local", win = win })
  vim.api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = win })
  if opts.hide_vert then
    vim.api.nvim_set_option_value("fillchars", layout.hidden_separator_fillchars(), { scope = "local", win = win })
  else
    pcall(vim.api.nvim_win_call, win, function()
      vim.cmd("setlocal fillchars<")
    end)
  end
  vim.w[win].diffbandit_fold_ranges = nil
  bump_fold_version(win)
end

--- Read closed/open states of `groups` in `source_win` (`source_side`) and
--- mirror any changes to sibling windows in `windows_by_side`.
--- Returns `changed, foldenable_turned_off`.
function M.sync_from_window(source_win, source_side, windows_by_side, groups, states)
  if not (source_win and vim.api.nvim_win_is_valid(source_win)) then
    return false, false
  end
  if not vim.wo[source_win].foldenable then
    return true, true
  end
  if not (groups and #groups > 0) then
    return false, false
  end

  local changed_groups = {}
  pcall(vim.api.nvim_win_call, source_win, function()
    for _, g in ipairs(groups) do
      local r = g[source_side]
      if r then
        local closed = vim.fn.foldclosed(r.start) ~= -1
        if states[g.id] ~= closed then
          states[g.id] = closed
          changed_groups[#changed_groups + 1] = { group = g, closed = closed }
        end
      end
    end
  end)

  if #changed_groups == 0 then
    return false, false
  end

  bump_fold_version(source_win)
  for side, win in pairs(windows_by_side) do
    if side ~= source_side and win and vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      local line_count = vim.api.nvim_buf_line_count(buf)
      smooth_scroll.sync_scroll(win, function()
        pcall(vim.api.nvim_win_call, win, function()
          local view = vim.fn.winsaveview()
          for _, item in ipairs(changed_groups) do
            local r = item.group[side]
            if r and r.start >= 1 and r.finish <= line_count and r.finish > r.start then
              local is_closed = vim.fn.foldclosed(r.start) ~= -1
              if item.closed and not is_closed then
                -- Re-create if the user deleted it, else close the existing fold.
                if vim.fn.foldlevel(r.start) == 0 then
                  pcall(vim.cmd, string.format("silent %d,%dfold", r.start, r.finish))
                else
                  pcall(vim.cmd, string.format("silent %d,%dfoldclose", r.start, r.finish))
                end
              elseif not item.closed and is_closed then
                pcall(vim.cmd, string.format("silent %d,%dfoldopen!", r.start, r.finish))
              end
            end
          end
          pcall(vim.fn.winrestview, view)
        end)
      end)
      bump_fold_version(win)
    end
  end

  return true, false
end

--- Number of currently closed groups in `states`.
function M.closed_count(groups, states)
  local n = 0
  for _, g in ipairs(groups or {}) do
    if states and states[g.id] ~= false then
      n = n + 1
    end
  end
  return n
end

-- --- Decoration-provider fold watcher ------------------------------------
--
-- Neovim has no FoldChanged autocmd, and zo/zc/za/zR/zM/search do not fire
-- WinScrolled when topline stays fixed. on_win runs on every redraw of a
-- watched source window; checking O(F) foldclosed() values is microseconds
-- and mirrors any fold change (native keys, /search, :foldopen, mouse, …)
-- to sibling panes and gutters.

local watch_ns = nil
local watched_hosts = {} -- host -> true
local watched_wins = {}  -- win -> { host = host, side = side }

local function check_win_folds(win, entry)
  local host = entry.host
  if not host or host.disposed or host.syncing_folds or not host.fold_unchanged then
    return
  end
  if not vim.wo[win].foldenable then
    ui.schedule_once(host, "fold_sync_scheduled", function()
      if not host.disposed and type(host.sync_folds_from) == "function" then
        host:sync_folds_from(win)
      end
    end, 0)
    return
  end
  local groups = host.fold_groups
  local states = host.fold_group_states
  if not (groups and #groups > 0 and states) then
    return
  end
  local side = entry.side
  local dirty = false
  pcall(vim.api.nvim_win_call, win, function()
    for _, g in ipairs(groups) do
      local r = g[side]
      if r then
        local closed = vim.fn.foldclosed(r.start) ~= -1
        if states[g.id] ~= closed then
          dirty = true
          return
        end
      end
    end
  end)
  if dirty then
    ui.schedule_once(host, "fold_sync_scheduled", function()
      if not host.disposed and type(host.sync_folds_from) == "function" then
        host:sync_folds_from(win)
      end
    end, 0)
  end
end

local function ensure_watcher()
  if watch_ns then
    return
  end
  watch_ns = vim.api.nvim_create_namespace("DiffBanditFoldWatch")
  vim.api.nvim_set_decoration_provider(watch_ns, {
    on_win = function(_, win)
      local entry = watched_wins[win]
      if entry then
        check_win_folds(win, entry)
      end
      return false
    end,
  })
end

--- Register `host`'s active source windows for fold-change watching.
--- `windows_by_side` maps side name -> win handle.
function M.watch(host, windows_by_side)
  M.unwatch(host)
  if not (host and not host.disposed and host.fold_unchanged) then
    return
  end
  ensure_watcher()
  watched_hosts[host] = true
  for side, win in pairs(windows_by_side or {}) do
    if win and vim.api.nvim_win_is_valid(win) then
      watched_wins[win] = { host = host, side = side }
    end
  end
end

function M.unwatch(host)
  if not host then
    return
  end
  watched_hosts[host] = nil
  for win, entry in pairs(watched_wins) do
    if entry.host == host then
      watched_wins[win] = nil
    end
  end
end

return M
