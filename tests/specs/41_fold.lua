-- diff/fold: unchanged-line fold range computation (2-way & 3-way) and config.

do
  local diff_fold = require("diffbandit.diff.fold")
  local diff_pair = require("diffbandit.diff.pair")
  local commands = require("diffbandit.commands")

  -- Default config resolution
  local cfg = diff_fold.config(config)
  assert_eq(cfg.enabled, false, "fold config: disabled by default")
  assert_eq(cfg.context, 3, "fold config: default context is 3")
  assert_eq(cfg.min_lines, 3, "fold config: default min_lines is 3")
  assert_eq(cfg.toggle_key, "gzf", "fold config: default toggle key is gzf")

  local custom = diff_fold.config({ ui = { fold = { enabled = true, context = 0, min_lines = 2, toggle_key = false } } })
  assert_eq(custom.enabled, true, "fold config: enabled override")
  assert_eq(custom.context, 0, "fold config: context=0 preserved")
  assert_eq(custom.min_lines, 2, "fold config: min_lines=2 preserved")
  assert_eq(custom.toggle_key, nil, "fold config: toggle_key=false disables")

  -- Helper to build a 2-way view from line arrays
  local function build_view(left, right)
    local hunks, err = diff.compute_hunks(
      table.concat(left, "\n") .. "\n",
      table.concat(right, "\n") .. "\n",
      config.diff
    )
    assert_eq(err, nil, "fold spec: diff error")
    return view.build(left, right, hunks, config)
  end

  -- 1. Single change near bottom of 100-line file (line 90)
  do
    local left, right = {}, {}
    for i = 1, 100 do
      left[i] = "line " .. i
      right[i] = i == 90 and "CHANGED 90" or ("line " .. i)
    end
    local v = build_view(left, right)
    local groups = diff_fold.compute_pairs(v, { context = 3, min_lines = 3 })
    assert_eq(#groups, 2, "fold 2-way: leading and trailing folds")
    assert_eq(groups[1].left.start .. ":" .. groups[1].left.finish, "1:86", "fold 2-way: leading fold leaves 3 context lines before 90")
    assert_eq(groups[1].right.start .. ":" .. groups[1].right.finish, "1:86", "fold 2-way: leading right matches left")
    assert_eq(groups[1].count, 86, "fold 2-way: leading fold count")
    assert_eq(groups[2].left.start .. ":" .. groups[2].left.finish, "94:100", "fold 2-way: trailing fold starts after 3 context lines")
    assert_eq(groups[2].count, 7, "fold 2-way: trailing fold count")

    -- context = 0 folds right up to the hunk
    local zero = diff_fold.compute_pairs(v, { context = 0, min_lines = 3 })
    assert_eq(zero[1].left.start .. ":" .. zero[1].left.finish, "1:89", "fold 2-way context=0: leading up to 89")
    assert_eq(zero[2].left.start .. ":" .. zero[2].left.finish, "91:100", "fold 2-way context=0: trailing from 91")
  end

  -- 2. Gap too small for min_lines is NOT folded; gap >= min_lines IS folded
  do
    local left, right = {}, {}
    for i = 1, 30 do
      left[i] = "line " .. i
      right[i] = (i == 2 or i == 10 or i == 25) and ("CHANGED " .. i) or ("line " .. i)
    end
    -- Gap between 2 and 10 is lines 3..9 (7 lines): minus 3+3 context = 1 line (< min_lines=3) -> skip!
    -- Gap between 10 and 25 is lines 11..24 (14 lines): minus 3+3 context = 8 lines (14..21) -> fold!
    -- Trailing 26..30 (5 lines): minus 3 context = 2 lines (< min_lines=3) -> skip!
    local v = build_view(left, right)
    local groups = diff_fold.compute_pairs(v, { context = 3, min_lines = 3 })
    assert_eq(#groups, 1, "fold 2-way: only gaps >= min_lines fold")
    assert_eq(groups[1].left.start .. ":" .. groups[1].left.finish, "14:21", "fold 2-way: middle fold 14..21")
  end

  -- 3. Asymmetric addition shifts right line numbers while keeping paired counts equal
  do
    local left, right = {}, {}
    for i = 1, 40 do
      left[#left + 1] = "line " .. i
      right[#right + 1] = "line " .. i
      if i == 10 then
        for k = 1, 5 do
          right[#right + 1] = "added " .. k
        end
      end
    end
    local v = build_view(left, right)
    local groups = diff_fold.compute_pairs(v, { context = 3, min_lines = 3 })
    assert_eq(#groups, 2, "fold 2-way add: leading and trailing folds")
    assert_eq(groups[1].left.start .. ":" .. groups[1].left.finish, "1:7", "fold 2-way add: leading left")
    assert_eq(groups[1].right.start .. ":" .. groups[1].right.finish, "1:7", "fold 2-way add: leading right")
    assert_eq(groups[2].left.start .. ":" .. groups[2].left.finish, "14:40", "fold 2-way add: trailing left")
    assert_eq(groups[2].right.start .. ":" .. groups[2].right.finish, "19:45", "fold 2-way add: trailing right shifted by +5")
    assert_eq(groups[2].count, 27, "fold 2-way add: identical count on both sides")
  end

  -- 4. Identical files (0 hunks) produce no folds
  do
    local lines = {}
    for i = 1, 50 do lines[i] = "same " .. i end
    local v = build_view(lines, lines)
    assert_eq(#diff_fold.compute_pairs(v, { context = 3, min_lines = 3 }), 0, "fold 2-way: identical files stay unfolded")
  end

  -- 5. 3-way merge triples with divergent insertions/changes in local and remote
  do
    local base_lines, local_lines, remote_lines = {}, {}, {}
    for i = 1, 80 do
      base_lines[#base_lines + 1] = "base " .. i
      if i == 20 then
        local_lines[#local_lines + 1] = "LOCAL 20a"
        local_lines[#local_lines + 1] = "LOCAL 20b"
        local_lines[#local_lines + 1] = "LOCAL 20c"
      elseif i == 65 then
        local_lines[#local_lines + 1] = "LOCAL 65"
      else
        local_lines[#local_lines + 1] = "base " .. i
      end

      if i == 45 then
        remote_lines[#remote_lines + 1] = "REMOTE 45"
      elseif i == 65 then
        remote_lines[#remote_lines + 1] = "REMOTE 65"
      else
        remote_lines[#remote_lines + 1] = "base " .. i
      end
    end
    local lp = diff_pair.build(local_lines, base_lines, config)
    local rp = diff_pair.build(remote_lines, base_lines, config)
    local triples = diff_fold.compute_triples(lp.view, rp.view, { context = 3, min_lines = 3 })
    -- Hunks at result lines 20 (local), 45 (remote), 65 (both):
    -- Fold 1: result 1..16 (local 1..16, remote 1..16)
    -- Fold 2: result 24..41 (local 26..43 because local inserted +2 lines at 20, remote 24..41)
    -- Fold 3: result 49..61 (local 51..63, remote 49..61)
    -- Fold 4: result 69..80 (local 71..82, remote 69..80)
    assert_eq(#triples, 4, "fold 3-way: 4 unchanged triples around local/remote/conflict hunks")
    assert_eq(triples[1].result.start .. ":" .. triples[1].result.finish, "1:16", "fold 3-way: triple 1 result")
    assert_eq(triples[2].result.start .. ":" .. triples[2].result.finish, "24:41", "fold 3-way: triple 2 result")
    assert_eq(triples[2]["local"].start .. ":" .. triples[2]["local"].finish, "26:43", "fold 3-way: triple 2 local shifted by +2")
    assert_eq(triples[2].remote.start .. ":" .. triples[2].remote.finish, "24:41", "fold 3-way: triple 2 remote")
    assert_eq(triples[4].result.start .. ":" .. triples[4].result.finish, "69:80", "fold 3-way: triple 4 result")
    assert_eq(triples[4]["local"].start .. ":" .. triples[4]["local"].finish, "71:82", "fold 3-way: triple 4 local")
    for _, t in ipairs(triples) do
      assert_eq(t["local"].finish - t["local"].start + 1, t.count, "fold 3-way: local count matches")
      assert_eq(t.result.finish - t.result.start + 1, t.count, "fold 3-way: result count matches")
      assert_eq(t.remote.finish - t.remote.start + 1, t.count, "fold 3-way: remote count matches")
    end
  end

  -- 6. :DiffBandit fold subcommand completion
  local top = commands.complete("fo", "DiffBandit fo", #"DiffBandit fo")
  assert_eq(vim.tbl_contains(top, "fold"), true, "commands: :DiffBandit completes fold")
  local sub = commands.complete("", "DiffBandit fold ", #"DiffBandit fold ")
  assert_eq(vim.tbl_contains(sub, "on"), true, "commands: :DiffBandit fold completes on")
  assert_eq(vim.tbl_contains(sub, "off"), true, "commands: :DiffBandit fold completes off")
  assert_eq(vim.tbl_contains(sub, "toggle"), true, "commands: :DiffBandit fold completes toggle")
end
