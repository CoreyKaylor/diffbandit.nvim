-- Unchanged-line folding (Issue #55) in 2-way diff, history view, and 3-way merge:
-- gutters, highlights, paired/tripled fold sync, scroll lock, navigation,
-- editable buffers, and window-option cleanup.
local child_mod = require("helpers.child")
local state = require("helpers.state")

local child = child_mod.new({ lines = 30, columns = 120 })

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      child:stop()
    end,
  },
})

local function make_tagged_file(path, count, prefix, overrides)
  overrides = overrides or {}
  local lines = {}
  for i = 1, count do
    lines[i] = overrides[i] or string.format("%s%d unchanged body content", prefix, i)
  end
  state.write(path, lines)
  return path
end

-- Split a captured row into its five panes: left text, left numbers,
-- connector, right numbers, right text.
local function panes(row)
  local parts = vim.split(row, "│", { plain = true })
  if #parts ~= 5 then
    return nil
  end
  return parts
end

-- Assert every visible unfolded line in a 2-way capture matches its gutter
-- number and every fold banner shows the fold indicator.
local function assert_gutters_aligned(plain, label)
  local errors = {}
  local folded_rows = 0
  local numbered_rows = 0
  for i, row in ipairs(plain) do
    local p = panes(row)
    if p then
      local ltext, lnum = vim.trim(p[1]), vim.trim(p[2])
      local rnum, rtext = vim.trim(p[4]), vim.trim(p[5])
      if ltext:find("unchanged lines", 1, true) then
        folded_rows = folded_rows + 1
        if not lnum:find("·", 1, true) then
          errors[#errors + 1] = string.format("%s row %d: left fold banner missing gutter marker (%q)", label, i, lnum)
        end
        if not rtext:find("unchanged lines", 1, true) then
          errors[#errors + 1] = string.format("%s row %d: right pane not folded alongside left (%q)", label, i, rtext)
        end
        if not rnum:find("·", 1, true) then
          errors[#errors + 1] = string.format("%s row %d: right fold banner missing gutter marker (%q)", label, i, rnum)
        end
      else
        local ltag = ltext:match("^[lc](%d+) ")
        if ltag then
          numbered_rows = numbered_rows + 1
          if lnum:match("(%d+)") ~= ltag then
            errors[#errors + 1] = string.format("%s row %d: left line %s shows gutter %q", label, i, ltag, lnum)
          end
        end
        local rtag = rtext:match("^[rc](%d+) ")
        if rtag then
          numbered_rows = numbered_rows + 1
          if rnum:match("(%d+)") ~= rtag then
            errors[#errors + 1] = string.format("%s row %d: right line %s shows gutter %q", label, i, rtag, rnum)
          end
        end
      end
    end
  end
  if #errors > 0 then
    error(label .. " gutter alignment failed:\n  - " .. table.concat(errors, "\n  - ") .. "\n\n" .. table.concat(plain, "\n"), 0)
  end
  return folded_rows, numbered_rows
end

T["default enabled folds long file so bottom change is immediately visible"] = function()
  local dir = child_mod.case_dir("fold-default-bottom")
  local left = make_tagged_file(dir .. "/left.txt", 80, "c", { [72] = "l72 old value here" })
  local right = make_tagged_file(dir .. "/right.txt", 80, "c", { [72] = "r72 new value here" })

  child:start()
  child:lua([[require("diffbandit").setup({ ui = { fold = { enabled = true, context = 3, min_lines = 3 } } })]])
  child:cmd("DiffBandit diff " .. left .. " " .. right)
  child:settle()

  local plain = child:capture(dir, "folded")
  local folded, numbered = assert_gutters_aligned(plain, "default-folded")
  if folded < 2 then
    error("expected at least 2 fold banners (leading + trailing), got " .. folded .. "\n" .. table.concat(plain, "\n"))
  end
  if numbered == 0 then
    error("expected unfolded hunk/context lines on screen")
  end
  local screen = table.concat(plain, "\n")
  if not screen:find("l72 old value here", 1, true) or not screen:find("r72 new value here", 1, true) then
    error("expected line 72 change immediately visible on screen:\n" .. screen)
  end

  -- Verify line 72 actually received diff highlights despite being at line 72 (screen row 5).
  local marks = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local lm = vim.api.nvim_buf_get_extmarks(s.left_buf, s.extmark_ns, { 71, 0 }, { 71, -1 }, { details = true })
    local rm = vim.api.nvim_buf_get_extmarks(s.right_buf, s.extmark_ns, { 71, 0 }, { 71, -1 }, { details = true })
    return { left = #lm, right = #rm, folded = s.fold_unchanged }
  ]])
  if marks.left == 0 or marks.right == 0 then
    error("expected change extmarks on folded-into-view line 72: " .. vim.inspect(marks))
  end
end

T["toggle gzf, paired za/zR/zM, and :DiffBandit fold"] = function()
  local dir = child_mod.case_dir("fold-toggle-and-sync")
  local left = make_tagged_file(dir .. "/left.txt", 80, "c", { [25] = "l25 old one", [70] = "l70 old two" })
  local right = make_tagged_file(dir .. "/right.txt", 80, "c", { [25] = "r25 new one", [70] = "r70 new two" })

  child:start()
  child:cmd("DiffBandit diff " .. left .. " " .. right)
  child:settle()

  -- Initially unfolded
  local initial = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return { enabled = s.fold_unchanged, lfold = vim.wo[s.left_win].foldenable, rfold = vim.wo[s.right_win].foldenable }
  ]])
  if initial.enabled or initial.lfold or initial.rfold then
    error("expected folding off by default: " .. vim.inspect(initial))
  end

  -- Toggle ON with gzf
  child:keys("gzf")
  child:settle()
  local plain_on = child:capture(dir, "on")
  local folded_on = assert_gutters_aligned(plain_on, "gzf-on")
  if folded_on < 3 then
    error("expected 3 closed folds (leading, middle, trailing), got " .. folded_on)
  end

  -- Open first fold with za in right pane -> left pane mirrors it
  child:keys("gg", "za")
  child:settle()
  local after_za = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local l1 = vim.api.nvim_win_call(s.left_win, function() return vim.fn.foldclosed(1) end)
    local r1 = vim.api.nvim_win_call(s.right_win, function() return vim.fn.foldclosed(1) end)
    return { l1 = l1, r1 = r1 }
  ]])
  if after_za.l1 ~= -1 or after_za.r1 ~= -1 then
    error("za in right pane should open paired fold in left pane too: " .. vim.inspect(after_za))
  end
  assert_gutters_aligned(child:capture(dir, "after-za"), "after-za")

  -- zM closes all folds in both panes; zR opens all in both panes
  child:keys("zM")
  child:settle()
  local after_zm = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local l1 = vim.api.nvim_win_call(s.left_win, function() return vim.fn.foldclosed(1) end)
    local r1 = vim.api.nvim_win_call(s.right_win, function() return vim.fn.foldclosed(1) end)
    return { l1 = l1, r1 = r1 }
  ]])
  if after_zm.l1 ~= 1 or after_zm.r1 ~= 1 then
    error("zM should close paired folds in both panes: " .. vim.inspect(after_zm))
  end

  -- :DiffBandit fold 1 sets context=1
  child:cmd("DiffBandit fold 1")
  child:settle()
  local ctx1 = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return { g1 = s.fold_groups[1] and s.fold_groups[1].left }
  ]])
  if not ctx1.g1 or ctx1.g1.finish ~= 23 then
    error(":DiffBandit fold 1 should fold 1..23 before hunk at 25: " .. vim.inspect(ctx1))
  end

  -- Toggle OFF with gzf
  child:keys("gzf")
  child:settle()
  local off = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return { enabled = s.fold_unchanged, lfold = vim.wo[s.left_win].foldenable, rfold = vim.wo[s.right_win].foldenable }
  ]])
  if off.enabled or off.lfold or off.rfold then
    error("gzf off should disable folds on both panes: " .. vim.inspect(off))
  end
end

T["scroll lock and navigation stay aligned across closed folds"] = function()
  local dir = child_mod.case_dir("fold-scroll-lock")
  local left = make_tagged_file(dir .. "/left.txt", 120, "c", { [50] = "l50 old one", [105] = "l105 old two" })
  local right = make_tagged_file(dir .. "/right.txt", 120, "c", { [50] = "r50 new one", [105] = "r105 new two" })

  child:start()
  child:lua([[require("diffbandit").setup({ ui = { fold = { enabled = true, context = 3, min_lines = 3 } } })]])
  child:cmd("DiffBandit diff " .. left .. " " .. right)
  child:settle()

  -- Start at top (leading fold 1..46 at screen row 1). One <C-e> skips the
  -- whole fold on BOTH panes instead of shooting 46 rows down the other pane!
  child:keys("gg", "<C-e>")
  child:settle()
  local tops = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return {
      left = vim.api.nvim_win_call(s.left_win, function() return vim.fn.line("w0") end),
      right = vim.api.nvim_win_call(s.right_win, function() return vim.fn.line("w0") end),
    }
  ]])
  if tops.left ~= 47 or tops.right ~= 47 then
    error("expected 1 <C-e> over fold 1..46 to move both panes to line 47, got: " .. vim.inspect(tops))
  end
  assert_gutters_aligned(child:capture(dir, "after-ce"), "after-ce")

  -- ]c jumps to chunk 2 and keeps gutters aligned
  child:keys("]c")
  child:settle()
  assert_gutters_aligned(child:capture(dir, "after-next-chunk"), "after-next-chunk")
end

T["editable buffer keeps cursor unfolded on edit and does not leak fold options"] = function()
  local dir = child_mod.case_dir("fold-editable-hygiene")
  local left = make_tagged_file(dir .. "/left.txt", 60, "c", { [50] = "l50 old" })
  local right = make_tagged_file(dir .. "/right.txt", 60, "c", { [50] = "r50 new" })

  child:start()
  child:lua([[require("diffbandit").setup({ ui = { fold = { enabled = true, context = 3, min_lines = 3 } } })]])
  child:cmd("DiffBandit diff " .. left .. " " .. right)
  child:settle()

  -- Open leading fold, edit line 10, wait for re-diff debounce: line 10 stays unfolded!
  child:keys("gg", "za", "10G", "o", "extra edited line", "<Esc>")
  child:settle()
  local edited = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local cur = vim.api.nvim_win_get_cursor(s.right_win)[1]
    local fc = vim.api.nvim_win_call(s.right_win, function() return vim.fn.foldclosed(cur) end)
    return { cur = cur, foldclosed = fc, buf = s.right_buf }
  ]])
  if edited.foldclosed ~= -1 then
    error("editing should not collapse a fold over the cursor: " .. vim.inspect(edited))
  end

  -- Close diff and open the borrowed buffer in a normal window: no leaked foldtext/foldenable.
  child:keys("q")
  child:settle()
  local leaked = child:lua(string.format([[
    vim.cmd("buffer %d")
    local win = vim.api.nvim_get_current_win()
    return {
      foldenable = vim.wo[win].foldenable,
      foldtext = vim.wo[win].foldtext,
    }
  ]], edited.buf))
  if leaked.foldtext:find("diffbandit", 1, true) then
    error("DiffBandit foldtext leaked outside DiffBandit window: " .. vim.inspect(leaked))
  end
end

T["fold state persists across commit log stepping and file queue"] = function()
  local dir = child_mod.case_dir("fold-history-persist")
  local repo = state.init_repo(dir .. "/repo")
  local base = {}
  for i = 1, 70 do base[i] = "c" .. i .. " body line" end
  state.write(repo .. "/a.txt", base)
  state.write(repo .. "/b.txt", base)
  state.git(repo, { "add", "a.txt", "b.txt" })
  state.git(repo, { "commit", "-m", "initial" })

  local c1a = vim.deepcopy(base)
  c1a[62] = "r62 commit 1 a"
  local c1b = vim.deepcopy(base)
  c1b[58] = "r58 commit 1 b"
  state.write(repo .. "/a.txt", c1a)
  state.write(repo .. "/b.txt", c1b)
  state.git(repo, { "commit", "-am", "commit 1" })

  local c2a = vim.deepcopy(c1a)
  c2a[65] = "r65 commit 2 a"
  state.write(repo .. "/a.txt", c2a)
  state.git(repo, { "commit", "-am", "commit 2" })

  child:start({ cwd = repo })
  child:cmd("DiffBandit log")
  child:settle()
  -- Open top commit (commit 2) from log; cursor stays in docked log.
  child:keys("<CR>")
  child:settle()
  -- Toggle folding right from the docked log!
  child:keys("gzf")
  child:settle()
  local st1 = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return { folded = s and s.fold_unchanged, groups = s and #(s.fold_groups or {}) or 0 }
  ]])
  if not st1.folded or st1.groups < 1 then
    error("gzf from docked log should fold the commit review: " .. vim.inspect(st1))
  end

  -- Step to older commit (commit 1) via ]r -> fold state persists!
  child:keys("]r")
  child:settle()
  local st2 = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return { folded = s and s.fold_unchanged, groups = s and #(s.fold_groups or {}) or 0 }
  ]])
  if not st2.folded or st2.groups < 1 then
    error("fold state should persist across ]r commit stepping: " .. vim.inspect(st2))
  end

  -- Step to next file in commit 1 via ]f -> fold state persists!
  child:keys("]f")
  child:settle()
  local st3 = child:lua([[
    local s = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return { folded = s and s.fold_unchanged, groups = s and #(s.fold_groups or {}) or 0 }
  ]])
  if not st3.folded or st3.groups < 1 then
    error("fold state should persist across ]f file switching: " .. vim.inspect(st3))
  end
end

T["3-way merge folds unchanged lines across all three panes in lockstep"] = function()
  local dir = child_mod.case_dir("fold-merge-3way")
  local repo = state.init_repo(dir .. "/repo")
  local base = {}
  for i = 1, 75 do base[i] = "c" .. i .. " merge line" end
  state.write(repo .. "/conflict.txt", base)
  state.git(repo, { "add", "conflict.txt" })
  state.git(repo, { "commit", "-m", "baseline" })
  local main = vim.trim(state.git(repo, { "rev-parse", "--abbrev-ref", "HEAD" }))

  state.git(repo, { "checkout", "-b", "feature" })
  local remote = vim.deepcopy(base)
  remote[66] = "remote 66 change"
  state.write(repo .. "/conflict.txt", remote)
  state.git(repo, { "commit", "-am", "remote change" })

  state.git(repo, { "checkout", main })
  local loc = vim.deepcopy(base)
  loc[66] = "local 66 change"
  state.write(repo .. "/conflict.txt", loc)
  state.git(repo, { "commit", "-am", "local change" })
  state.git(repo, { "merge", "feature" }, { allow_fail = true })

  child:start({ cwd = repo })
  child:cmd("DiffBandit merge conflict.txt")
  child:settle()

  -- Toggle folding ON with gzf
  child:keys("gzf")
  child:settle()
  local st = child:lua([[
    local m = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local function fc(win)
      return vim.api.nvim_win_call(win, function() return vim.fn.foldclosed(1) end)
    end
    return {
      folded = m.fold_unchanged,
      groups = #(m.fold_groups or {}),
      l1 = fc(m.local_win),
      r1 = fc(m.result_win),
      m1 = fc(m.remote_win),
      local_num_1 = vim.api.nvim_buf_get_lines(m.local_num_buf, 0, 1, false)[1],
      result_lnum_1 = vim.api.nvim_buf_get_lines(m.result_left_num_buf, 0, 1, false)[1],
      result_rnum_1 = vim.api.nvim_buf_get_lines(m.result_right_num_buf, 0, 1, false)[1],
      remote_num_1 = vim.api.nvim_buf_get_lines(m.remote_num_buf, 0, 1, false)[1],
      status = m:status_text(),
    }
  ]])
  if not st.folded or st.groups < 2 or st.l1 ~= 1 or st.r1 ~= 1 or st.m1 ~= 1 then
    error("expected all three merge panes folded at line 1: " .. vim.inspect(st))
  end
  if not (st.local_num_1:find("·", 1, true) and st.result_lnum_1:find("·", 1, true)
      and st.result_rnum_1:find("·", 1, true) and st.remote_num_1:find("·", 1, true)) then
    error("expected fold indicator in all 4 merge number gutters: " .. vim.inspect(st))
  end
  if not st.status:find("folded", 1, true) then
    error("expected 'folded' indicator in merge status: " .. vim.inspect(st))
  end

  -- Opening the leading fold with za in result opens local and remote too!
  child:keys("gg", "za")
  child:settle()
  local after_za = child:lua([[
    local m = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    local function fc(win)
      return vim.api.nvim_win_call(win, function() return vim.fn.foldclosed(1) end)
    end
    return { l1 = fc(m.local_win), r1 = fc(m.result_win), m1 = fc(m.remote_win) }
  ]])
  if after_za.l1 ~= -1 or after_za.r1 ~= -1 or after_za.m1 ~= -1 then
    error("za in result pane should open paired folds in local and remote too: " .. vim.inspect(after_za))
  end

  -- Toggle OFF with gzf
  child:keys("gzf")
  child:settle()
  local off = child:lua([[
    local m = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    return {
      folded = m.fold_unchanged,
      lf = vim.wo[m.local_win].foldenable,
      rf = vim.wo[m.result_win].foldenable,
      mf = vim.wo[m.remote_win].foldenable,
    }
  ]])
  if off.folded or off.lf or off.rf or off.mf then
    error("gzf off should clear folding on all three merge panes: " .. vim.inspect(off))
  end
end

return T
