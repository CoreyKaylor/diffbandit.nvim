-- Scroll lock (ui.scroll_lock, on by default): scrolling one source pane
-- scrolls the other through the diff. A user's own 'scrollbind' (e.g.
-- `:windo set scrollbind`) must not pull the number gutters, connector, or
-- overviews away from the panes they belong to.
local child_mod = require("helpers.child")

local child = child_mod.new({ lines = 30, columns = 120 })

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      child:stop()
    end,
  },
})

local ADDS = { [1] = 30, [100] = 4 }

local function left_lines()
  local lines = {}
  for i = 1, 200 do
    lines[i] = "base " .. i
  end
  return lines
end

local function right_lines()
  local lines = {}
  for i = 1, 200 do
    lines[#lines + 1] = "base " .. i
    for _ = 1, ADDS[i] or 0 do
      lines[#lines + 1] = "added " .. (#lines + 1)
    end
  end
  return lines
end

local function right_number(text)
  local added = text:match("^added (%d+)")
  if added then
    return added
  end
  local base = tonumber(text:match("^base (%d+)"))
  if not base then
    return nil
  end
  local shift = 0
  for after, count in pairs(ADDS) do
    if base > after then
      shift = shift + count
    end
  end
  return tostring(base + shift)
end

local function open(dir, config)
  local left, right = dir .. "/left.txt", dir .. "/right.txt"
  vim.fn.writefile(left_lines(), left)
  vim.fn.writefile(right_lines(), right)
  child:start()
  if config then
    child:lua("require('diffbandit').setup(...)", { config })
  end
  child:cmd("DiffBandit " .. left .. " " .. right)
  child:settle()
end

local function assert_gutters_follow(dir, name)
  child:settle()
  local plain = child:capture(dir, name)
  local checked = 0
  for _, row in ipairs(plain) do
    local parts = vim.split(row, "│", { plain = true })
    if #parts == 5 then
      local left = vim.trim(parts[1]):match("^base (%d+)")
      local right = right_number(vim.trim(parts[5]))
      if left then
        checked = checked + 1
        MiniTest.expect.equality(parts[2]:match("(%d+)"), left)
      end
      if right then
        checked = checked + 1
        MiniTest.expect.equality(parts[4]:match("(%d+)"), right)
      end
    end
  end
  if checked == 0 then
    error(name .. ": no tagged rows on screen:\n" .. table.concat(plain, "\n"), 0)
  end
end

local state = require("helpers.state")

-- Each helper window's 'scrollbind', and the topline of every window named.
local function windows(keys)
  return child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local out = {}
    for _, key in ipairs(...) do
      local win = s[key]
      out[key] = {
        top = vim.api.nvim_win_call(win, function() return vim.fn.line("w0") end),
        bound = vim.wo[win].scrollbind or vim.wo[win].cursorbind,
      }
    end
    return out
  ]], { keys })
end

local SIDECARS = {
  "left_num_win", "connector_win", "right_num_win",
  "left_overview_win", "right_overview_win",
  "left_header_win", "center_header_win", "right_header_win",
}

local function source_tops()
  local wins = windows({ "left_win", "right_win" })
  return { wins.left_win.top, wins.right_win.top }
end

-- Right: base 1, added 2..31, base 2 (row 32) onward. Left: base N on row N.
T["the lock holds the other pane at an added block's origin"] = function()
  local dir = child_mod.case_dir("scroll-lock-add")
  open(dir)
  child:cmd("DBViewport 1 1")
  child:cmd("DBFocus right")
  child:settle()
  child:keys("10<C-e>")
  child:settle()
  MiniTest.expect.equality(source_tops(), { 1, 11 })
  -- Past the block, unchanged text moves both panes together.
  child:keys("30<C-e>")
  assert_gutters_follow(dir, "past-block")
  MiniTest.expect.equality(source_tops(), { 11, 41 })
end

T["the lock follows from either pane"] = function()
  local dir = child_mod.case_dir("scroll-lock-left")
  open(dir)
  child:cmd("DBViewport 11 41")
  child:cmd("DBFocus left")
  child:settle()
  child:keys("5<C-e>")
  assert_gutters_follow(dir, "left-down")
  MiniTest.expect.equality(source_tops(), { 16, 46 })
  child:keys("3<C-y>")
  child:settle()
  MiniTest.expect.equality(source_tops(), { 13, 43 })
end

-- Navigation sets both panes; the lock keeps the offset it leaves.
T["the lock keeps the offset navigation sets"] = function()
  local dir = child_mod.case_dir("scroll-lock-nav")
  open(dir)
  child:cmd("DBViewport 20 45")
  child:cmd("DBFocus right")
  child:settle()
  child:keys("4<C-e>")
  child:settle()
  MiniTest.expect.equality(source_tops(), { 24, 49 })
end

T["scroll_lock = false scrolls each pane on its own"] = function()
  local dir = child_mod.case_dir("scroll-lock-off")
  open(dir, { ui = { scroll_lock = false } })
  child:cmd("DBViewport 1 1")
  child:cmd("DBFocus left")
  child:settle()
  child:keys("10<C-e>")
  assert_gutters_follow(dir, "left-only")
  MiniTest.expect.equality(source_tops(), { 11, 1 })
end

-- Horizontal lock: rows are "base N" padded with digits to 300 columns, so
-- every line is wide enough to scroll sideways. Row 1 of each side is short.
local function open_wide(dir, config)
  local function wide(lines)
    local out = {}
    for i, text in ipairs(lines) do
      out[i] = i == 1 and text or (text .. " " .. string.rep("0123456789", 30))
    end
    return out
  end
  local left, right = dir .. "/left.txt", dir .. "/right.txt"
  vim.fn.writefile(wide(left_lines()), left)
  vim.fn.writefile(wide(right_lines()), right)
  child:start()
  if config then
    child:lua("require('diffbandit').setup(...)", { config })
  end
  child:cmd("DiffBandit " .. left .. " " .. right)
  child:settle()
end

local function source_views()
  return child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local out = {}
    for _, key in ipairs({ "left_win", "right_win" }) do
      local view = vim.api.nvim_win_call(s[key], vim.fn.winsaveview)
      out[#out + 1] = { leftcol = view.leftcol, lnum = view.lnum, topline = view.topline }
    end
    return out
  ]])
end

local function leftcols()
  local views = source_views()
  return { views[1].leftcol, views[2].leftcol }
end

T["the horizontal lock shows the same columns in both panes"] = function()
  local dir = child_mod.case_dir("hscroll-lock")
  open_wide(dir)
  child:cmd("DBViewport 11 41")
  child:cmd("DBFocus left")
  child:keys("15G")
  child:settle()
  child:keys("40zl")
  child:settle()
  MiniTest.expect.equality(leftcols(), { 40, 40 })
  child:cmd("DBFocus right")
  child:keys("15zh")
  child:settle()
  MiniTest.expect.equality(leftcols(), { 25, 25 })
  -- The vertical lock still holds.
  MiniTest.expect.equality(source_tops(), { 11, 41 })
  child:keys("100zh")
  child:settle()
  MiniTest.expect.equality(leftcols(), { 0, 0 })
end

-- The follower's cursor sits on its short first line; it moves to a line
-- long enough to show the new columns instead of snapping the pane back.
T["the horizontal lock moves a follower's cursor off a short line"] = function()
  local dir = child_mod.case_dir("hscroll-lock-short")
  open_wide(dir)
  child:cmd("DBViewport 1 1")
  child:cmd("DBFocus right")
  child:keys("gg")
  child:cmd("DBFocus left")
  child:keys("5G")
  child:settle()
  child:keys("60zl")
  child:settle()
  local views = source_views()
  MiniTest.expect.equality({ views[1].leftcol, views[2].leftcol }, { 60, 60 })
  MiniTest.expect.equality(views[2].lnum, 2)
  MiniTest.expect.equality(views[2].topline, 1)
end

-- A trackpad swipe is wheel input to the pane under the pointer, which need
-- not be the focused pane.
T["the horizontal lock follows a wheel scroll in the unfocused pane"] = function()
  local dir = child_mod.case_dir("hscroll-lock-wheel")
  open_wide(dir)
  child:cmd("DBViewport 11 41")
  child:cmd("DBFocus left")
  child:keys("15G")
  child:settle()
  child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local pos = vim.api.nvim_win_get_position(s.right_win)
    for _ = 1, 5 do
      vim.api.nvim_input_mouse("wheel", "right", "", 0, pos[1] + 5, pos[2] + 10)
    end
  ]])
  child:settle()
  -- 'mousescroll' moves 6 columns per wheel event by default.
  MiniTest.expect.equality(leftcols(), { 30, 30 })
end

T["horizontal_scroll_lock = false scrolls each pane on its own"] = function()
  local dir = child_mod.case_dir("hscroll-lock-off")
  open_wide(dir, { ui = { horizontal_scroll_lock = false } })
  child:cmd("DBViewport 11 41")
  child:cmd("DBFocus left")
  child:keys("15G")
  child:settle()
  child:keys("40zl")
  child:settle()
  MiniTest.expect.equality(leftcols(), { 40, 0 })
end

T["scroll_lock = false keeps the horizontal lock"] = function()
  local dir = child_mod.case_dir("hscroll-lock-vertical-off")
  open_wide(dir, { ui = { scroll_lock = false } })
  child:cmd("DBViewport 11 41")
  child:cmd("DBFocus left")
  child:keys("15G")
  child:settle()
  child:keys("40zl")
  child:settle()
  MiniTest.expect.equality(leftcols(), { 40, 40 })
end

T["windo scrollbind binds the panes, not DiffBandit's sidecars"] = function()
  local dir = child_mod.case_dir("scrollbind-windo")
  open(dir)
  child:cmd("windo set scrollbind")
  child:settle()
  local wins = windows(vim.list_extend({ "left_win", "right_win" }, SIDECARS))
  MiniTest.expect.equality(wins.left_win.bound, true)
  MiniTest.expect.equality(wins.right_win.bound, true)
  for _, key in ipairs(SIDECARS) do
    MiniTest.expect.equality({ key, wins[key].bound }, { key, false })
  end
end

-- One bound scroll is one WinScrolled for every window it moved; <amatch> is
-- the first of them, which can be an overview. The connector (and its kitty
-- curves) must still repaint for the new toplines.
T["a bound scroll repaints and keeps gutters with their panes"] = function()
  local dir = child_mod.case_dir("scrollbind-scroll")
  open(dir)
  child:cmd("windo set scrollbind")
  child:cmd("DBFocus right")
  child:keys("gg")
  child:settle()
  local function requests()
    return child:lua("return _G.DiffBanditTestSession().test_viewport_request_count or 0")
  end
  local before = requests()
  child:keys("10<C-e>")
  assert_gutters_follow(dir, "right-scroll")
  MiniTest.expect.equality(requests() > before, true)
  local wins = windows({ "left_win", "right_win", "left_overview_win", "right_overview_win" })
  MiniTest.expect.equality(wins.left_win.top, 11)
  MiniTest.expect.equality(wins.right_win.top, 11)
  MiniTest.expect.equality(wins.left_overview_win.top, 1)
  MiniTest.expect.equality(wins.right_overview_win.top, 1)

  child:cmd("DBFocus left")
  before = requests()
  child:keys("15<C-e>")
  assert_gutters_follow(dir, "left-scroll")
  MiniTest.expect.equality(requests() > before, true)
end

T["merge: windo scrollbind leaves gutters to DiffBandit"] = function()
  local dir = child_mod.case_dir("scrollbind-merge")
  local repo = state.init_repo(dir .. "/repo")
  local function body(middle)
    local lines = {}
    for i = 1, 120 do
      lines[i] = i == 60 and middle or ("line " .. i)
    end
    return lines
  end
  state.write(repo .. "/conflict.txt", body("base"))
  state.git(repo, { "add", "conflict.txt" })
  state.git(repo, { "commit", "-m", "baseline" })
  local main = vim.trim(state.git(repo, { "rev-parse", "--abbrev-ref", "HEAD" }))
  state.git(repo, { "checkout", "-b", "feature" })
  state.write(repo .. "/conflict.txt", body("remote"))
  state.git(repo, { "commit", "-am", "remote change" })
  state.git(repo, { "checkout", main })
  state.write(repo .. "/conflict.txt", body("local"))
  state.git(repo, { "commit", "-am", "local change" })
  state.git(repo, { "merge", "feature" }, { allow_fail = true })

  child:start({ cwd = repo })
  child:cmd("DiffBanditMerge conflict.txt")
  child:settle()
  child:lua([[
    local m = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local original = m.request_render
    m.request_render = function(self, ...)
      self.test_render_requests = (self.test_render_requests or 0) + 1
      return original(self, ...)
    end
  ]])
  child:cmd("windo set scrollbind")
  child:settle()
  local gutters = {
    "local_num_win", "local_result_connector_win", "result_left_num_win",
    "result_right_num_win", "result_remote_connector_win", "remote_num_win",
    "local_header_win", "result_header_win", "remote_header_win",
  }
  local wins = windows(gutters)
  for _, key in ipairs(gutters) do
    MiniTest.expect.equality({ key, wins[key].bound }, { key, false })
  end
  local function requests()
    return child:lua([[return require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()].test_render_requests or 0]])
  end
  child:lua([[
    local m = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    vim.api.nvim_set_current_win(m.result_win)
  ]])
  child:keys("gg")
  child:settle()
  local before = requests()
  child:keys("10<C-e>")
  child:settle()
  MiniTest.expect.equality(requests() > before, true)
  wins = windows({ "local_win", "result_win", "remote_win", "local_num_win", "result_left_num_win", "remote_num_win" })
  MiniTest.expect.equality(wins.result_win.top, 11)
  MiniTest.expect.equality(wins.local_num_win.top, wins.local_win.top)
  MiniTest.expect.equality(wins.result_left_num_win.top, wins.result_win.top)
  MiniTest.expect.equality(wins.remote_num_win.top, wins.remote_win.top)
end

-- Issue #60: DiffBandit keeps smooth scrolling (e.g. snacks.scroll) working on
-- the user-scrolled pane while preventing competing rewind/animations on the
-- scroll-locked follower pane, gutters, or programmatic hunk jumps.
T["scroll lock works smoothly alongside snacks.scroll"] = function()
  local dir = child_mod.case_dir("scroll-lock-snacks")
  local left, right = dir .. "/left.txt", dir .. "/right.txt"
  vim.fn.writefile(left_lines(), left)
  vim.fn.writefile(right_lines(), right)
  child:start()
  -- Faithful snacks.scroll harness: hooks WinScrolled, rewinds topline to
  -- state.current, animates step-by-step via timer + <C-e>/<C-y>, and checks
  -- vim.b[buf].snacks_scroll ~= false.
  child:lua([[
    local M = { enabled = true, anim_starts = {}, anim_frames = {} }
    local states = {}
    function M.is_animating()
      for _, st in pairs(states) do
        if st.timer then
          return true
        end
      end
      return false
    end
    local SCROLL_DOWN = vim.keycode("<C-e>")
    local SCROLL_UP = vim.keycode("<C-y>")
    local function is_enabled(buf)
      return M.enabled
        and buf
        and vim.g.snacks_scroll ~= false
        and vim.b[buf].snacks_scroll ~= false
        and vim.bo[buf].buftype ~= "terminal"
    end
    local State = {}
    State.__index = State
    function State:valid()
      return M.enabled
        and states[self.win] == self
        and vim.api.nvim_win_is_valid(self.win)
        and vim.api.nvim_buf_is_valid(self.buf)
        and vim.api.nvim_win_get_buf(self.win) == self.buf
    end
    function State:wo(opts)
      if not opts then
        if vim.api.nvim_win_is_valid(self.win) then
          for k, v in pairs(self._wo) do vim.wo[self.win][k] = v end
        end
        self._wo = {}
      else
        for k, v in pairs(opts) do
          self._wo[k] = self._wo[k] or vim.wo[self.win][k]
          vim.wo[self.win][k] = v
        end
      end
    end
    function State:stop()
      self:wo()
      if self.timer then
        self.timer:stop()
        self.timer:close()
        self.timer = nil
      end
    end
    function State:update()
      if vim.api.nvim_win_is_valid(self.win) then
        self.current = vim.api.nvim_win_call(self.win, vim.fn.winsaveview)
      end
    end
    function State.get(win)
      local buf = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win)
      if not buf or not is_enabled(buf) then
        states[win] = nil
        return nil
      end
      local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
      local ret = states[win]
      if not (ret and ret:valid()) then
        if ret then ret:stop() end
        ret = setmetatable({
          win = win,
          buf = buf,
          _wo = {},
          current = vim.deepcopy(view),
          target = vim.deepcopy(view),
        }, State)
      end
      ret.view = view
      states[win] = ret
      return ret
    end
    function M.check(win)
      local state = State.get(win)
      if not state then return end
      local dist = math.abs(state.view.topline - state.current.topline)
      if dist <= 1 then
        state.current = vim.deepcopy(state.view)
        return
      end
      state.target = vim.deepcopy(state.view)
      state:stop()
      state:wo({ virtualedit = "all", scrolloff = 0 })
      local move_from, move_to = 0, 0
      vim.api.nvim_win_call(win, function()
        move_to = vim.fn.winline()
        vim.fn.winrestview(state.current)
        move_from = vim.fn.winline()
        state:update()
      end)
      local down = state.target.topline > state.current.topline
      local scrolls = math.abs(state.target.topline - state.current.topline)
      local key = tostring(win)
      M.anim_starts[key] = (M.anim_starts[key] or 0) + 1
      local step, steps, scrolled = 0, 5, 0
      local timer = vim.uv.new_timer()
      state.timer = timer
      timer:start(10, 10, vim.schedule_wrap(function()
        if not state:valid() then
          state:stop()
          return
        end
        step = step + 1
        vim.api.nvim_win_call(win, function()
          if step >= steps then
            state:stop()
            vim.fn.winrestview(state.target)
            state:update()
            return
          end
          local target_val = math.floor(scrolls * step / steps)
          local delta = target_val - scrolled
          if delta > 0 then
            scrolled = scrolled + delta
            local move = math.floor(target_val * math.abs(move_to - move_from) / scrolls)
            local move_target = move_from + ((move_to < move_from) and -1 or 1) * move
            vim.cmd(("keepjumps normal! %d%s%dH"):format(delta, down and SCROLL_DOWN or SCROLL_UP, move_target))
          end
          M.anim_frames[key] = (M.anim_frames[key] or 0) + 1
          state:update()
        end)
      end))
    end
    local grp = vim.api.nvim_create_augroup("snacks_scroll", { clear = true })
    vim.api.nvim_create_autocmd("BufWinEnter", {
      group = grp,
      callback = vim.schedule_wrap(function(ev)
        for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do State.get(w) end
      end),
    })
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
      group = grp,
      callback = vim.schedule_wrap(function(ev)
        for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
          if states[w] then states[w]:update() end
        end
      end),
    })
    vim.api.nvim_create_autocmd("WinScrolled", {
      group = grp,
      callback = function()
        for w, ch in pairs(vim.v.event) do
          w = tonumber(w)
          if w and ch.topline ~= 0 then M.check(w) end
        end
      end,
    })
    package.loaded["snacks.scroll"] = M
  ]])

  child:cmd("DiffBandit " .. left .. " " .. right)
  child:settle()
  child:cmd("DBViewport 11 41")
  child:cmd("DBFocus right")
  child:settle()

  local function read_stats()
    return child:lua([[
      local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
      local ss = package.loaded["snacks.scroll"]
      local out = {
        left_id = tostring(s.left_win),
        right_id = tostring(s.right_win),
        starts = vim.deepcopy(ss.anim_starts),
        left_flag = vim.b[s.left_buf].snacks_scroll,
        right_flag = vim.b[s.right_buf].snacks_scroll,
        gutter_flag = vim.b[s.left_num_buf].snacks_scroll,
      }
      ss.anim_starts = {}
      ss.anim_frames = {}
      return out
    ]])
  end

  local function wait_snacks()
    child:lua([[
      vim.wait(1000, function()
        return not package.loaded["snacks.scroll"].is_animating()
      end, 10)
    ]])
    child:settle()
  end

  read_stats() -- reset counters after initial DBViewport
  child:keys("<C-d>")
  wait_snacks()
  local st = read_stats()
  -- Right pane animated smoothly; follower left pane and gutters did not fight it.
  MiniTest.expect.equality(st.starts[st.right_id], 1)
  MiniTest.expect.equality(st.starts[st.left_id], nil)
  MiniTest.expect.equality(st.left_flag, nil)
  MiniTest.expect.equality(st.right_flag, nil)
  MiniTest.expect.equality(st.gutter_flag, false)
  local tops_down = source_tops()
  MiniTest.expect.equality(tops_down[2] - tops_down[1], 30)
  assert_gutters_follow(dir, "snacks-down")

  -- Switch to left pane and scroll back up: left pane animates smoothly on the
  -- very first scroll and right pane follows in lockstep.
  child:keys("<C-w>h")
  child:settle()
  child:keys("<C-u>")
  wait_snacks()
  st = read_stats()
  MiniTest.expect.equality(st.starts[st.left_id], 1)
  MiniTest.expect.equality(st.starts[st.right_id], nil)
  MiniTest.expect.equality(source_tops(), { 11, 41 })
  assert_gutters_follow(dir, "snacks-up")

  -- Programmatic hunk jump (]c) aligns both panes without triggering competing
  -- animations, and a subsequent user scroll still animates smoothly.
  child:keys("]c")
  wait_snacks()
  st = read_stats()
  MiniTest.expect.equality(st.starts, {})
  child:keys("<C-u>")
  wait_snacks()
  st = read_stats()
  MiniTest.expect.equality(st.starts[st.left_id], 1)
  MiniTest.expect.equality(st.starts[st.right_id], nil)
  assert_gutters_follow(dir, "snacks-after-jump")
end

return T
