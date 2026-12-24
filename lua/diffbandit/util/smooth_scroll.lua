-- Cooperation with WinScrolled-driven smooth-scrolling plugins (such as
-- snacks.scroll and mini.animate).
--
-- User scrolling in a diff/merge pane stays animated by the smooth-scrolling
-- plugin as usual. When DiffBandit programmatically moves a follower pane
-- (scroll_lock) or places panes together (hunk jumps, snaps, fold sync), the
-- target buffer is guarded across the resulting WinScrolled event so the
-- smooth-scrolling plugin does not rewind and fight DiffBandit's sync. Once
-- WinScrolled has been dispatched, the buffer's prior flags are restored and
-- snacks.scroll (if active) is primed at the new viewport so the next user
-- scroll in that pane still animates smoothly.
--
-- Non-scrollable UI chrome buffers (number gutters, connectors, overviews,
-- headers) opt out permanently because they must stay locked 1:1 to their
-- owning pane on every animation frame.
local nvim = require("diffbandit.util.nvim")

local M = {}

local guards = {} -- buf -> { prev_snacks, prev_mini, gen, wins, pending_wins }
local win_to_buf = {} -- win -> buf
local installed = false

local FALLBACK_RESTORE_MS = 80

local function win_top_state(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil, nil
  end
  local ok, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
  if not (ok and view) then
    return nil, nil
  end
  return view.topline, view.topfill or 0
end

local function prime_snacks(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  local snacks_scroll = package.loaded["snacks.scroll"]
  if type(snacks_scroll) == "table" and snacks_scroll.enabled and type(snacks_scroll.check) == "function" then
    pcall(snacks_scroll.check, win)
  end
end

local function restore_buf(buf, expected_gen, prime)
  local entry = guards[buf]
  if not entry then
    return
  end
  if expected_gen ~= nil and entry.gen ~= expected_gen then
    return
  end
  guards[buf] = nil
  local wins = entry.wins
  for win in pairs(wins) do
    if win_to_buf[win] == buf then
      win_to_buf[win] = nil
    end
  end
  if vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].snacks_scroll = entry.prev_snacks
    vim.b[buf].minianimate_disable = entry.prev_mini
  end
  if prime then
    for win in pairs(wins) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        prime_snacks(win)
      end
    end
  end
end

local function install()
  if installed then
    return
  end
  installed = true
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = vim.api.nvim_create_augroup("DiffBanditSmoothScrollSync", { clear = true }),
    callback = function(event)
      if not next(guards) then
        return
      end
      local to_schedule
      for _, win in ipairs(nvim.scrolled_wins(event)) do
        local buf = win_to_buf[win]
        local entry = buf and guards[buf]
        if entry then
          entry.pending_wins[win] = nil
          if not next(entry.pending_wins) then
            to_schedule = to_schedule or {}
            to_schedule[buf] = entry.gen
          end
        end
      end
      if to_schedule then
        -- Restore after every WinScrolled callback for this event has run,
        -- regardless of autocmd registration order.
        vim.schedule(function()
          for buf, gen in pairs(to_schedule) do
            restore_buf(buf, gen, true)
          end
        end)
      end
    end,
  })
end

--- Opt a non-scrollable DiffBandit chrome buffer (gutter, connector, overview,
--- header) out of smooth-scrolling plugins permanently.
function M.disable_chrome(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].snacks_scroll = false
    vim.b[buf].minianimate_disable = true
  end
end

--- Immediately restore any pending programmatic scroll guard on `buf`.
function M.flush(buf)
  if buf then
    restore_buf(buf, nil, false)
  end
end

--- Run `fn()` while guarding programmatic scrolls of `wins` against being
--- intercepted and rewound by WinScrolled smooth-scrolling plugins.
function M.sync_scroll_wins(wins, fn)
  install()
  local tracked = {}
  local touched_bufs = {}
  for _, win in ipairs(wins or {}) do
    if win and vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      if buf and vim.api.nvim_buf_is_valid(buf) then
        local top, fill = win_top_state(win)
        local entry = guards[buf]
        local fresh = false
        if not entry then
          entry = {
            prev_snacks = vim.b[buf].snacks_scroll,
            prev_mini = vim.b[buf].minianimate_disable,
            gen = 0,
            wins = {},
            pending_wins = {},
          }
          guards[buf] = entry
          fresh = true
        end
        if not touched_bufs[buf] then
          entry.gen = entry.gen + 1
          touched_bufs[buf] = { entry = entry, fresh = fresh, moved = false }
        end
        entry.wins[win] = true
        win_to_buf[win] = buf
        vim.b[buf].snacks_scroll = false
        vim.b[buf].minianimate_disable = true
        tracked[#tracked + 1] = { win = win, buf = buf, top = top, fill = fill }
      end
    end
  end

  local ok, result = pcall(fn)

  for _, item in ipairs(tracked) do
    local top_after, fill_after = win_top_state(item.win)
    if top_after ~= item.top or fill_after ~= item.fill then
      local info = touched_bufs[item.buf]
      if info then
        info.moved = true
        info.entry.pending_wins[item.win] = true
      end
    end
  end

  for buf, info in pairs(touched_bufs) do
    local entry = info.entry
    if info.moved then
      local gen = entry.gen
      -- Fallback when WinScrolled does not fire (e.g. headless without a UI).
      vim.defer_fn(function()
        restore_buf(buf, gen, false)
      end, FALLBACK_RESTORE_MS)
    elseif info.fresh and not next(entry.pending_wins) then
      restore_buf(buf, entry.gen, false)
    end
  end

  if not ok then
    error(result, 0)
  end
  return result
end

function M.sync_scroll(win, fn)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return fn()
  end
  return M.sync_scroll_wins({ win }, fn)
end

return M
