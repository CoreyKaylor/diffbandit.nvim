-- Test Suite 16: Snap-to-cursor line mapping and viewport alignment

-- Suite 16a: counterpart_row maps aligned rows across the compact buffers
do
  local function build_view(left, right)
    local hunks, err = diff.compute_hunks(to_text(left), to_text(right), config.diff)
    assert(hunks, err)
    return view.build(left, right, hunks, config)
  end

  -- Add hunk: context rows map exactly, added rows anchor to the line above.
  local v = build_view({ "a", "b", "c", "d" }, { "a", "b", "X", "c", "d" })
  local row, exact = view.counterpart_row(v.line_meta, "left", 4)
  assert_eq(row, 5, "Trailing context after an add should map left 4 to right 5")
  assert_eq(exact, true, "Context rows should map exactly")
  row, exact = view.counterpart_row(v.line_meta, "right", 5)
  assert_eq(row, 4, "Trailing context should map right 5 back to left 4")
  assert_eq(exact, true, "Context rows should map exactly in both directions")
  row, exact = view.counterpart_row(v.line_meta, "right", 3)
  assert_eq(row, 2, "An added row should anchor to the nearest left row above")
  assert_eq(exact, false, "Filler-facing rows should report a non-exact mapping")

  -- Delete hunk: every deleted row anchors to the context line above it.
  v = build_view({ "a", "b", "c", "d" }, { "a", "d" })
  assert_eq((view.counterpart_row(v.line_meta, "left", 2)), 1,
    "First deleted row should anchor to the context row above")
  assert_eq((view.counterpart_row(v.line_meta, "left", 3)), 1,
    "Whole delete blocks should anchor to one target row")

  -- Uneven change: no words match between x/y/z and q, so rows pair
  -- positionally (IntelliJ-style): q pairs with x, and the surplus left
  -- rows y/z face filler and anchor to the paired row above.
  v = build_view({ "a", "x", "y", "z", "b" }, { "a", "q", "b" })
  row, exact = view.counterpart_row(v.line_meta, "left", 2)
  assert_eq(row, 2, "The paired change row should map to its counterpart")
  assert_eq(exact, true, "Paired change rows should map exactly")
  assert_eq((view.counterpart_row(v.line_meta, "left", 3)), 2,
    "Left surplus change rows should anchor to the nearest right row above")
  assert_eq((view.counterpart_row(v.line_meta, "left", 4)), 2,
    "All surplus rows in one block should share the same anchor")

  -- Add at the very top of the file: no row above, fall back to nearest below.
  v = build_view({ "m" }, { "X", "m" })
  row, exact = view.counterpart_row(v.line_meta, "right", 1)
  assert_eq(row, 1, "A top-of-file add should fall back to the nearest row below")
  assert_eq(exact, false, "The top-of-file fallback should report non-exact")

  -- Degenerate and out-of-range input never errors.
  assert_eq((view.counterpart_row({}, "left", 3)), 3,
    "Empty aligned views should return the input row unchanged")
  local far = (view.counterpart_row(v.line_meta, "right", 999))
  assert_eq(far >= 1, true, "Out-of-range rows should clamp to a valid target row")
end

-- Suite 16b: Session snap_to_cursor aligns the opposite pane to the cursor's
-- screen offset without moving the focused pane.
do
  local function win_topline(win)
    return vim.api.nvim_win_call(win, function()
      return vim.fn.line("w0")
    end)
  end
  local left_lines = {}
  for i = 1, 60 do
    left_lines[i] = "line " .. i
  end
  local right_lines = {}
  for i = 1, 10 do
    right_lines[i] = "line " .. i
  end
  for i = 1, 5 do
    right_lines[10 + i] = "inserted " .. i
  end
  for i = 11, 60 do
    right_lines[i + 5] = "line " .. i
  end

  local session = assert((Session.start({
    left = source_mod.from_lines(left_lines, nil, "left"),
    right = source_mod.from_lines(right_lines, nil, "right"),
  }, config, {})))

  assert_eq(type(buffer_keymap_callback(session.left_buf, "n", config.navigation.snap_key)), "function",
    "Session should map the snap key on the left buffer")
  assert_eq(type(buffer_keymap_callback(session.connector_buf, "n", config.navigation.snap_key)), "function",
    "Session should map the snap key on the connector buffer")

  -- Left cursor on line 40 with topline 30 (screen offset 10); right pane at top.
  vim.api.nvim_set_current_win(session.left_win)
  vim.api.nvim_win_set_cursor(session.left_win, { 30, 0 })
  vim.api.nvim_win_call(session.left_win, function()
    vim.cmd("normal! zt")
  end)
  vim.api.nvim_win_set_cursor(session.left_win, { 40, 3 })
  assert_eq(win_topline(session.left_win), 30, "Test setup should leave the left topline at 30")

  session:snap_to_cursor()

  assert_eq(vim.api.nvim_win_get_cursor(session.right_win)[1], 45,
    "Snap should move the right cursor to the row facing the left cursor")
  assert_eq(win_topline(session.right_win), 35,
    "Snap should preserve the cursor's screen offset in the right pane")
  assert_eq(win_topline(session.left_win), 30,
    "Snap should not scroll the focused pane")
  assert_eq(vim.api.nvim_win_get_cursor(session.left_win)[1], 40,
    "Snap should not move the focused pane's cursor row")
  assert_eq(vim.api.nvim_win_get_cursor(session.left_win)[2], 3,
    "Snap should not move the focused pane's cursor column")
  assert_eq(win_topline(session.right_num_win), 35,
    "Snap should carry the right number gutter along")

  -- Snapping from the right pane maps back through the same alignment.
  vim.api.nvim_set_current_win(session.right_win)
  session:snap_to_cursor()
  assert_eq(vim.api.nvim_win_get_cursor(session.left_win)[1], 40,
    "Snap from the right pane should map the cursor back to the left row")

  session:close()
end

-- Suite 16c: Merge snap_to_cursor aligns both other panes, pivoting
-- local<->remote through the shared result pane.
do
  local function win_topline(win)
    return vim.api.nvim_win_call(win, function()
      return vim.fn.line("w0")
    end)
  end
  local base = {}
  for i = 1, 80 do
    base[i] = "line " .. i
  end
  local local_lines = {}
  for i = 1, 20 do
    local_lines[i] = "line " .. i
  end
  for i = 1, 3 do
    local_lines[20 + i] = "local extra " .. i
  end
  for i = 21, 80 do
    local_lines[i + 3] = "line " .. i
  end
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  local merge_session = assert((merge_mod.start({
    root = repo,
    path = "merge-snap.txt",
    base_lines = base,
    local_lines = local_lines,
    remote_lines = base,
    result_lines = base,
    conflicts = {},
    non_conflicting = {},
    local_hunks = {},
    remote_hunks = {},
  }, config, {})))

  assert_eq(type(buffer_keymap_callback(merge_session.result_buf, "n", config.merge.keys.snap)), "function",
    "Merge should map the snap key on the result buffer")

  -- Result cursor on line 50 with topline 40 (screen offset 10).
  vim.api.nvim_set_current_win(merge_session.result_win)
  vim.api.nvim_win_set_cursor(merge_session.result_win, { 40, 0 })
  vim.api.nvim_win_call(merge_session.result_win, function()
    vim.cmd("normal! zt")
  end)
  vim.api.nvim_win_set_cursor(merge_session.result_win, { 50, 4 })
  assert_eq(win_topline(merge_session.result_win), 40, "Test setup should leave the result topline at 40")

  merge_session:snap_to_cursor()

  assert_eq(vim.api.nvim_win_get_cursor(merge_session.result_win)[1], 50,
    "Snap should not move the focused result pane's cursor row")
  assert_eq(vim.api.nvim_win_get_cursor(merge_session.result_win)[2], 4,
    "Snap should not move the focused result pane's cursor column")

  assert_eq(vim.api.nvim_win_get_cursor(merge_session.local_win)[1], 53,
    "Snap should offset the local cursor past the local-only insertion")
  assert_eq(win_topline(merge_session.local_win), 43,
    "Snap should preserve the screen offset in the local pane")
  assert_eq(vim.api.nvim_win_get_cursor(merge_session.remote_win)[1], 50,
    "Snap should mirror the result row into the identical remote pane")
  assert_eq(win_topline(merge_session.remote_win), 40,
    "Snap should preserve the screen offset in the remote pane")
  assert_eq(win_topline(merge_session.result_win), 40,
    "Snap should not scroll the focused result pane")
  assert_eq(win_topline(merge_session.local_num_win), 43,
    "Snap should carry the local number gutter along")

  -- Snapping from the local pane pivots through result to reach remote.
  vim.api.nvim_set_current_win(merge_session.local_win)
  vim.api.nvim_win_set_cursor(merge_session.local_win, { 60, 2 })
  merge_session:snap_to_cursor()
  assert_eq(vim.api.nvim_win_get_cursor(merge_session.result_win)[1], 57,
    "Snap from local should map the cursor back through the insertion offset")
  assert_eq(vim.api.nvim_win_get_cursor(merge_session.remote_win)[1], 57,
    "Snap from local should pivot through result to position remote")
  assert_eq(vim.api.nvim_win_get_cursor(merge_session.local_win)[1], 60,
    "Snap from local should not move the focused pane's cursor row")
  assert_eq(vim.api.nvim_win_get_cursor(merge_session.local_win)[2], 2,
    "Snap from local should not move the focused pane's cursor column")

  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = merge_session.result_buf })
  merge_session:close()
end

-- Merge visibility toggles: the commit panel and the local/remote panes can
-- each be hidden and re-shown; show_all restores everything. Buffers, pair
-- models, and navigation survive while windows are closed.
do
  assert_eq(config.merge.keys.toggle_panel, "gzp", "Merge panel toggle should default to gzp")
  assert_eq(config.merge.keys.toggle_local, "gzh", "Merge local-pane toggle should default to gzh")
  assert_eq(config.merge.keys.toggle_remote, "gzl", "Merge remote-pane toggle should default to gzl")
  assert_eq(config.merge.keys.show_all, "gza", "Merge show-all should default to gza")

  local original_columns = vim.o.columns
  vim.o.columns = 220
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  local merge_session = assert((merge_mod.start({
    root = repo,
    path = "merge-toggles.txt",
    base_lines = { "one", "two", "three" },
    local_lines = { "one", "TWO", "three" },
    remote_lines = { "one", "two", "THREE" },
    result_lines = { "one", "two", "three" },
    conflicts = {},
    non_conflicting = {},
    local_hunks = {},
    remote_hunks = {},
  }, config, {
    panel = true,
    queue = { entries = {} },
  })))

  local function win_valid(win)
    return win ~= nil and vim.api.nvim_win_is_valid(win)
  end
  local function win_col(win)
    return vim.api.nvim_win_get_position(win)[2]
  end

  -- Panel toggle: closes only the two panel windows and returns their width
  -- to the content panes; toggling back reopens a full-height left column.
  assert_eq(panel_mod.is_open(merge_session), true, "Merge should start with the commit panel open")
  local result_width_with_panel = vim.api.nvim_win_get_width(merge_session.result_win)
  local startup_nav_row = vim.api.nvim_win_get_position(merge_session.panel.nav_win)[1]
  local startup_nav_height = vim.api.nvim_win_get_height(merge_session.panel.nav_win)
  local startup_commit_height = vim.api.nvim_win_get_height(merge_session.panel.commit_win)
  merge_session:toggle_panel_visibility()
  assert_eq(panel_mod.is_open(merge_session), false, "Panel toggle should close the panel windows")
  assert_eq(merge_session.hidden.panel, true, "Panel toggle should record the hidden state")
  assert_eq(win_valid(merge_session.local_win) and win_valid(merge_session.result_win) and win_valid(merge_session.remote_win),
    true, "Hiding the panel should keep all three content panes")
  assert_eq(vim.api.nvim_win_get_width(merge_session.result_win) > result_width_with_panel, true,
    "Hiding the panel should widen the content panes")
  merge_session:toggle_panel_visibility()
  assert_eq(panel_mod.is_open(merge_session), true, "Panel toggle should reopen the panel windows")
  assert_eq(merge_session.hidden.panel, false, "Reopening the panel should clear the hidden state")
  assert_eq(win_col(merge_session.panel.nav_win), 0, "Reopened panel should be the leftmost column")
  assert_eq(vim.api.nvim_win_get_position(merge_session.panel.nav_win)[1], startup_nav_row,
    "Reopened panel nav should start at the same row as at startup (above the header row)")
  assert_eq(vim.api.nvim_win_get_height(merge_session.panel.nav_win), startup_nav_height,
    "Reopened panel nav should restore its startup height")
  assert_eq(vim.api.nvim_win_get_height(merge_session.panel.commit_win), startup_commit_height,
    "Reopened panel commit window should restore its startup height")

  -- Local pane toggle: the pane and its gutters close, the pair model and
  -- buffer survive, and re-showing restores the column order.
  local local_buf = merge_session.local_buf
  merge_session:toggle_pane("local")
  assert_eq(merge_session.hidden.local_pane, true, "Local toggle should record the hidden state")
  assert_eq(merge_session.local_win, nil, "Hiding local should drop the pane window")
  assert_eq(merge_session.local_num_win, nil, "Hiding local should drop its number gutter")
  assert_eq(merge_session.local_result_connector_win, nil, "Hiding local should drop its connector")
  assert_eq(merge_session.result_left_num_win, nil, "Hiding local should drop the result-left number gutter")
  assert_eq(merge_session.local_result_session, nil, "Hiding local should drop its renderer session")
  assert_eq(merge_session.local_result_pair ~= nil, true, "Hiding local should keep the diff pair model")
  assert_eq(vim.api.nvim_buf_is_valid(local_buf), true, "Hiding local should keep the local buffer alive")
  merge_session:toggle_pane("local")
  assert_eq(merge_session.hidden.local_pane, false, "Local toggle should re-show the pane")
  assert_eq(win_valid(merge_session.local_win), true, "Re-shown local pane should have a window")
  assert_eq(merge_session.local_result_session ~= nil, true, "Re-shown local pane should rebuild its renderer")
  assert_eq(win_col(merge_session.local_win) < win_col(merge_session.local_num_win)
      and win_col(merge_session.local_num_win) < win_col(merge_session.local_result_connector_win)
      and win_col(merge_session.local_result_connector_win) < win_col(merge_session.result_left_num_win)
      and win_col(merge_session.result_left_num_win) < win_col(merge_session.result_win),
    true, "Re-shown local group should restore the left-to-right column order")

  -- Hiding a focused pane must bounce focus to the result pane.
  vim.api.nvim_set_current_win(merge_session.local_win)
  merge_session:toggle_pane("local")
  assert_eq(vim.api.nvim_get_current_win(), merge_session.result_win,
    "Hiding the focused pane should move focus to the result pane")

  -- Remote toggle plus everything hidden: result keeps working alone.
  merge_session:toggle_pane("remote")
  merge_session:toggle_panel_visibility()
  assert_eq(merge_session.hidden.remote_pane, true, "Remote toggle should record the hidden state")
  assert_eq(merge_session.remote_win, nil, "Hiding remote should drop the pane window")
  assert_eq(merge_session.result_remote_session, nil, "Hiding remote should drop its renderer session")
  assert_eq(win_valid(merge_session.result_win), true, "Result pane must survive all toggles")
  merge_session:render({ force_pair_rebuild = true })
  assert_eq(win_valid(merge_session.result_win), true, "Render with everything hidden should keep the result pane")

  -- show_all restores the panel and both panes in one step, idempotently.
  merge_session:show_all()
  assert_eq(panel_mod.is_open(merge_session), true, "show_all should reopen the commit panel")
  assert_eq(merge_session.hidden.local_pane, false, "show_all should re-show the local pane")
  assert_eq(merge_session.hidden.remote_pane, false, "show_all should re-show the remote pane")
  for _, win in ipairs({
    merge_session.panel.nav_win,
    merge_session.local_win,
    merge_session.local_num_win,
    merge_session.local_result_connector_win,
    merge_session.result_left_num_win,
    merge_session.result_win,
    merge_session.result_right_num_win,
    merge_session.result_remote_connector_win,
    merge_session.remote_num_win,
    merge_session.remote_win,
  }) do
    assert_eq(win_valid(win), true, "show_all should leave every window valid")
  end
  local restored_order = {
    merge_session.panel.nav_win,
    merge_session.local_win,
    merge_session.local_num_win,
    merge_session.local_result_connector_win,
    merge_session.result_left_num_win,
    merge_session.result_win,
    merge_session.result_right_num_win,
    merge_session.result_remote_connector_win,
    merge_session.remote_num_win,
    merge_session.remote_win,
  }
  for index = 2, #restored_order do
    assert_eq(win_col(restored_order[index - 1]) < win_col(restored_order[index]), true,
      "show_all should restore the full left-to-right column order")
  end
  local window_count = #vim.api.nvim_tabpage_list_wins(merge_session.tabpage)
  merge_session:show_all()
  assert_eq(#vim.api.nvim_tabpage_list_wins(merge_session.tabpage), window_count,
    "show_all with nothing hidden should be a no-op")

  -- Navigation and accept still work against the pair models while hidden.
  merge_session:toggle_pane("local")
  vim.api.nvim_set_current_win(merge_session.result_win)
  merge_session:goto_next_chunk()
  merge_session:accept("local")
  assert_eq(vim.api.nvim_buf_get_lines(merge_session.result_buf, 0, -1, false)[2], "TWO",
    "Accept local should edit the result while the local pane is hidden")
  merge_session:show_pane("local")

  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = merge_session.result_buf })
  merge_session:close()
  vim.o.columns = original_columns
end

-- Suite 16d: viewport repaints reuse number/connector buffer text (document
-- model); only content/metrics changes rewrite those buffers.
do
  local left_lines, right_lines = {}, {}
  for i = 1, 40 do
    left_lines[i] = "L" .. i
    right_lines[i] = (i == 10 or i == 20) and ("R" .. i .. " changed") or ("L" .. i)
  end
  local session = assert((Session.start({
    left = source_mod.from_lines(left_lines, nil, "left"),
    right = source_mod.from_lines(right_lines, nil, "right"),
  }, config)))
  assert(session.structural_buffer_key, "first render should set a structural buffer key")

  local num_tick = vim.api.nvim_buf_get_changedtick(session.left_num_buf)
  local conn_tick = vim.api.nvim_buf_get_changedtick(session.connector_buf)
  local struct_key = session.structural_buffer_key

  session:set_viewport_toplines(5, 5)
  assert_eq(session.structural_buffer_key, struct_key,
    "scroll should keep the same structural buffer key")
  assert_eq(vim.api.nvim_buf_get_changedtick(session.left_num_buf), num_tick,
    "scroll should not rewrite left number buffer text")
  assert_eq(vim.api.nvim_buf_get_changedtick(session.connector_buf), conn_tick,
    "scroll should not rewrite connector buffer text")

  session:invalidate_render_caches()
  session:render()
  assert_eq(vim.api.nvim_buf_get_changedtick(session.left_num_buf) > num_tick, true,
    "invalidate + render should rewrite number buffer text")
  assert_eq(vim.api.nvim_buf_get_changedtick(session.connector_buf) > conn_tick, true,
    "invalidate + render should rewrite connector buffer text")

  session:close()
end

-- Suite 16e: closing a session that reuses an editable right buffer must
-- clear DiffBandit paint namespaces so band/intraline highlights do not
-- remain on the original buffer after q (GitHub issue #5).
do
  local user_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(user_buf, 0, -1, false, {
    "alpha",
    "beta",
    "gamma",
  })
  local left = source_mod.from_lines({ "alpha", "gamma" }, nil, "left")
  local right = source_mod.from_lines({ "alpha", "beta", "gamma" }, nil, "right")
  right.editable = {
    target = "buffer",
    bufnr = user_buf,
  }

  local session = assert((Session.start({ left = left, right = right }, config)))
  assert_eq(session.right_buf, user_buf, "Session should reuse the editable right buffer")

  local namespaces = {
    session.ns,
    session.active_ns,
    session.extmark_ns,
  }
  local function mark_count()
    local total = 0
    for _, ns in ipairs(namespaces) do
      if ns then
        total = total + #vim.api.nvim_buf_get_extmarks(user_buf, ns, 0, -1, {})
      end
    end
    return total
  end

  assert_eq(mark_count() > 0, true,
    "Editable right should receive DiffBandit paint marks while the session is open")

  session:close()
  assert_eq(vim.api.nvim_buf_is_valid(user_buf), true,
    "Editable right buffer should survive session close")
  assert_eq(mark_count(), 0,
    "Closing the session should clear DiffBandit marks from the reusable buffer")

  pcall(vim.api.nvim_buf_delete, user_buf, { force = true })
end

-- Suite 16f: ]c alignment holds under the user's scrolloff, including after
-- replace_sources (the ]f file-queue path). Add hunks put the right cursor one
-- row below the navigation origin; a topline inside the margin would shift the
-- panes independently (GitHub issue #9), so jumps sit 'scrolloff' rows down.
do
  local function win_topline(win)
    return vim.api.nvim_win_call(win, function()
      return vim.fn.line("w0")
    end)
  end
  local function lines_with_inserts(n, inserts)
    local out = {}
    for i = 1, n do
      for _, ins in ipairs(inserts or {}) do
        if ins.at == i then
          for k = 1, ins.count do
            out[#out + 1] = (ins.prefix or "ADD") .. k
          end
        end
      end
      out[#out + 1] = "base " .. i
    end
    return out
  end
  local function assert_jump_aligned(session, label)
    local chunk = session.view.chunks[session.current_chunk]
    assert(chunk, label .. ": expected an active chunk")
    local left_anchor, right_anchor = session:chunk_navigation_anchors(chunk)
    assert_eq(vim.wo[session.left_win].scrolloff, 8, label .. ": left pane should use the user's scrolloff")
    assert_eq(vim.wo[session.right_win].scrolloff, 8, label .. ": right pane should use the user's scrolloff")
    assert_eq(vim.wo[session.left_num_win].scrolloff, 0, label .. ": gutters stay slaved to the panes")
    local context = 8
    assert_eq(win_topline(session.left_win), math.max(1, left_anchor - context),
      label .. ": left topline should keep the scrolloff margin above the anchor")
    assert_eq(win_topline(session.right_win), math.max(1, right_anchor - context),
      label .. ": right topline should keep the scrolloff margin above the anchor")
  end

  local previous_scrolloff = vim.o.scrolloff
  vim.o.scrolloff = 8
  local left1 = lines_with_inserts(80, {})
  local right1 = lines_with_inserts(80, {
    { at = 5, count = 12, prefix = "A1-" },
    { at = 40, count = 8, prefix = "A2-" },
  })
  local session = assert((Session.start({
    left = source_mod.from_lines(left1, nil, "left"),
    right = source_mod.from_lines(right1, nil, "right"),
  }, config, { chunk_position = "top" })))

  session:goto_next_chunk()
  session:goto_next_chunk()
  assert_jump_aligned(session, "Second ]c with scrolloff=8")

  local left2 = lines_with_inserts(90, {})
  local right2 = lines_with_inserts(90, {
    { at = 8, count = 15, prefix = "B1-" },
    { at = 55, count = 10, prefix = "B2-" },
  })
  assert((session:replace_sources({
    left = source_mod.from_lines(left2, nil, "left"),
    right = source_mod.from_lines(right2, nil, "right"),
  }, { chunk_position = "top" })))
  session:goto_next_chunk()
  session:goto_next_chunk()
  assert_jump_aligned(session, "]c after replace_sources (]f path) with scrolloff=8")

  session:close()
  vim.o.scrolloff = previous_scrolloff
end

-- Suite 16f2: merge jumps keep every pane aligned under the user's scrolloff,
-- and a larger jump_context still wins over the margin.
do
  local previous_scrolloff = vim.o.scrolloff
  vim.o.scrolloff = 8
  local repo = make_git_repo()
  local base = {}
  for i = 1, 120 do
    base[i] = "line " .. i
  end
  local merge_session = assert((merge_mod.start({
    root = repo,
    path = "merge-scrolloff.txt",
    base_lines = base,
    local_lines = base,
    remote_lines = base,
    result_lines = base,
    conflicts = {},
    non_conflicting = {},
    local_hunks = {},
    remote_hunks = {},
  }, config, {})))
  local function assert_toplines(expected, label)
    assert_eq(win_screen_topline(merge_session.local_win), expected, label .. ": local")
    assert_eq(win_screen_topline(merge_session.result_win), expected, label .. ": result")
    assert_eq(win_screen_topline(merge_session.remote_win), expected, label .. ": remote")
  end
  merge_session:align_hunk_item_viewports({ result_start = 60 })
  assert_toplines(52, "Merge jump under scrolloff=8")
  local previous_context = merge_session.config.navigation.jump_context
  merge_session.config.navigation.jump_context = 10
  merge_session:align_hunk_item_viewports({ result_start = 60 })
  assert_toplines(50, "jump_context above scrolloff")
  merge_session.config.navigation.jump_context = previous_context
  merge_session:close()
  vim.o.scrolloff = previous_scrolloff
end

-- Suite 16g: after an editable right-buffer swap, BufEnter re-asserts ]c so a
-- gitsigns-style map cannot steal hunk navigation (GitHub issue #9).
do
  local function write_temp(lines)
    local path = vim.fn.tempname() .. ".txt"
    vim.fn.writefile(lines, path)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    pcall(vim.api.nvim_set_option_value, "swapfile", false, { buf = buf })
    return path, buf
  end
  local path1, buf1 = write_temp({ "one", "TWO", "three" })
  local path2, buf2 = write_temp({ "alpha", "BETA", "gamma" })
  local session = assert((Session.start({
    left = source_mod.from_lines({ "one", "two", "three" }, nil, "left"),
    right = source_mod.from_lines({ "one", "TWO", "three" }, path1, "right", {
      editable = { target = "buffer", bufnr = buf1, path = path1 },
    }),
  }, config, { chunk_position = "top" })))
  local session_cb = buffer_keymap_callback(session.right_buf, "n", "]c")
  assert_eq(type(session_cb), "function",
    "Session should map ]c on the first editable right buffer")

  assert((session:replace_sources({
    left = source_mod.from_lines({ "alpha", "beta", "gamma" }, nil, "left"),
    right = source_mod.from_lines({ "alpha", "BETA", "gamma" }, path2, "right", {
      editable = { target = "buffer", bufnr = buf2, path = path2 },
    }),
  }, { chunk_position = "top" })))
  assert_eq(session.right_buf, buf2, "replace_sources should swap in the next editable buffer")
  session_cb = buffer_keymap_callback(session.right_buf, "n", "]c")
  assert_eq(type(session_cb), "function",
    "Session should map ]c on the swapped right buffer")

  local foreign = function() end
  vim.keymap.set("n", "]c", foreign, { buffer = session.right_buf })
  assert_eq(buffer_keymap_callback(session.right_buf, "n", "]c"), foreign,
    "A gitsigns-style buffer map should shadow session ]c")

  vim.api.nvim_exec_autocmds("BufEnter", { buffer = session.right_buf })
  vim.wait(500, function()
    return buffer_keymap_callback(session.right_buf, "n", "]c") == session_cb
  end, 10)
  assert_eq(buffer_keymap_callback(session.right_buf, "n", "]c"), session_cb,
    "BufEnter should re-assert the session ]c map after a file-queue buffer swap")

  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = buf1 })
  pcall(vim.api.nvim_set_option_value, "modified", false, { buf = buf2 })
  session:close()
  pcall(vim.api.nvim_buf_delete, buf1, { force = true })
  pcall(vim.api.nvim_buf_delete, buf2, { force = true })
end


-- Suite 16g: winbar keeps content panes and gutters on the same rows
-- (GitHub issue #14). A breadcrumb plugin's bar on one source pane, or a
-- global 'winbar', must shift every aligned window's text by the same row.
do
  local winbar = require("diffbandit.util.winbar")
  local session_layout_mod = require("diffbandit.session.layout")
  local function text_row(win)
    return vim.fn.win_screenpos(win)[1] + winbar.rows(win)
  end
  local function aligned_windows(session)
    return {
      session.left_overview_win, session.left_win, session.left_num_win, session.connector_win,
      session.right_num_win, session.right_win, session.right_overview_win,
    }
  end
  local function assert_rows_aligned(session, label)
    vim.cmd("redraw")
    local want_row, want_height = text_row(session.left_win), vim.fn.winheight(session.left_win)
    for _, win in ipairs(aligned_windows(session)) do
      if win then
        assert_eq(text_row(win), want_row, label .. ": text starts on the same row in win " .. win)
        assert_eq(vim.fn.winheight(win), want_height, label .. ": same text height in win " .. win)
      end
    end
  end
  local function start()
    return assert((Session.start({
      left = source_mod.from_lines({ "a", "b", "c" }, nil, "left"),
      right = source_mod.from_lines({ "a", "B", "c", "d" }, nil, "right"),
    }, config)))
  end

  -- Per-window bar on one pane (LspSaga breadcrumbs).
  local session = start()
  assert_rows_aligned(session, "no winbar")
  vim.wo[session.right_win].winbar = "crumbs"
  assert_eq(winbar.align(session_layout_mod.winbar_spec(session)), true, "a new pane bar realigns")
  assert_rows_aligned(session, "pane winbar")
  assert_eq(vim.wo[session.right_win].winbar, "crumbs", "the user's bar is kept")
  assert_eq(vim.wo[session.connector_win].winbar, winbar.BLANK, "gutters get a blank bar")
  assert_eq(winbar.align(session_layout_mod.winbar_spec(session)), false, "aligning is idempotent")
  vim.wo[session.right_win].winbar = ""
  winbar.align(session_layout_mod.winbar_spec(session))
  assert_rows_aligned(session, "bar removed")
  assert_eq(vim.wo[session.connector_win].winbar, "", "blank bars are withdrawn with the last real one")

  -- The reported case (PR #16 feedback): a plugin sets the bar from inside
  -- its own autocmd after the session rendered, so no OptionSet fires and
  -- nothing calls align. The next redraw must catch it on its own.
  local group = vim.api.nvim_create_augroup("DiffBanditWinbarSpec", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "WinbarSpecCrumbs",
    callback = function(args)
      vim.wo[session.right_win].winbar = args.data
    end,
  })
  local function nested_set(value)
    vim.api.nvim_exec_autocmds("User", { pattern = "WinbarSpecCrumbs", data = value })
    vim.cmd("redraw")
    return vim.wait(1000, function()
      vim.cmd("redraw")
      return winbar.aligned(session_layout_mod.winbar_spec(session))
    end, 10)
  end
  assert_eq(nested_set("lazy crumbs"), true, "a bar set inside another autocmd is caught on redraw")
  assert_rows_aligned(session, "lazily set pane winbar")
  assert_eq(nested_set(""), true, "clearing the bar inside an autocmd is caught on redraw")
  assert_rows_aligned(session, "lazily cleared pane winbar")
  assert_eq(vim.wo[session.connector_win].winbar, "", "blank bars withdrawn after a lazy clear")
  vim.api.nvim_del_augroup_by_id(group)
  session:close()

  -- Global bar: kept on the panes, blanked on gutters and headers.
  local saved = vim.go.winbar
  vim.go.winbar = "%f"
  session = start()
  assert_rows_aligned(session, "global winbar")
  assert_eq(vim.wo[session.connector_win].winbar, winbar.BLANK, "gutters blank the global bar")
  if session.center_header_win then
    assert_eq(vim.wo[session.center_header_win].winbar, winbar.BLANK, "headers blank the global bar")
  end
  session:close()
  vim.go.winbar = saved
end

-- Suite 16x: ]c/[c step from the cursor once it has moved off the last jump
-- (issue #43), and navigation.hunk_keys remaps them.
do
  local function lines_with_inserts(n, inserts)
    local out = {}
    for i = 1, n do
      for _, ins in ipairs(inserts) do
        if ins.at == i then
          for k = 1, ins.count do
            out[#out + 1] = ins.prefix .. k
          end
        end
      end
      out[#out + 1] = "base " .. i
    end
    return out
  end
  local left = lines_with_inserts(120, {})
  local right = lines_with_inserts(120, {
    { at = 10, count = 3, prefix = "A-" },
    { at = 50, count = 6, prefix = "B-" },
    { at = 90, count = 3, prefix = "C-" },
  })
  local session = assert((Session.start({
    left = source_mod.from_lines(left, nil, "left"),
    right = source_mod.from_lines(right, nil, "right"),
  }, config, { chunk_position = "top" })))
  assert_eq(#session.view.chunks, 3, "Fixture should have three hunks")
  local saved_select = vim.ui.select
  local prompted = false
  vim.ui.select = function()
    prompted = true
  end
  local function chunk_right_row(index)
    local _, right_row = session:chunk_cursor_rows(session.view.chunks[index])
    return right_row
  end

  vim.api.nvim_set_current_win(session.right_win)
  session:goto_next_chunk()
  assert_eq(session.current_chunk, 1, "]c from the top reaches the first hunk")

  -- G then [c: the hunk above the cursor is the last one, not hunk 0.
  vim.api.nvim_win_set_cursor(session.right_win, { #right, 0 })
  session:goto_prev_chunk()
  assert_eq(session.current_chunk, 3, "[c after G jumps to the last hunk above the cursor")

  -- A search lands between hunks 1 and 2: ]c goes to hunk 2.
  vim.api.nvim_win_set_cursor(session.right_win, { 30, 0 })
  session:goto_next_chunk()
  assert_eq(session.current_chunk, 2, "]c from between hunks 1 and 2 jumps to hunk 2")

  -- Unmoved after a jump: keep stepping from the active hunk.
  session:goto_next_chunk()
  assert_eq(session.current_chunk, 3, "]c with the cursor where the jump left it steps on")
  session:goto_prev_chunk()
  assert_eq(session.current_chunk, 2, "[c with the cursor where the jump left it steps back")

  -- Deeper inside hunk 2: [c returns to its top, like Vim.
  vim.api.nvim_win_set_cursor(session.right_win, { chunk_right_row(2) + 3, 0 })
  session:goto_prev_chunk()
  assert_eq(session.current_chunk, 2, "[c inside a hunk returns to that hunk")
  assert_eq(vim.api.nvim_win_get_cursor(session.right_win)[1], chunk_right_row(2),
    "[c inside a hunk puts the cursor on its top")

  -- Pure adds park the left cursor on the line above the hunk; an unmoved
  -- ]c from the left pane must not land on the same hunk again.
  vim.api.nvim_set_current_win(session.left_win)
  session:goto_chunk(1)
  session:goto_next_chunk()
  assert_eq(session.current_chunk, 2, "]c from the left pane's origin row moves past the add hunk")

  -- Past the last hunk, ]c reports the end instead of jumping backwards.
  assert_eq(prompted, false, "No jump before the last hunk should offer the next file")
  vim.api.nvim_set_current_win(session.right_win)
  vim.api.nvim_win_set_cursor(session.right_win, { #right, 0 })
  session:goto_next_chunk()
  vim.ui.select = saved_select
  assert_eq(session.current_chunk, 2, "]c below the last hunk stays put")
  assert_eq(prompted, true, "]c below the last hunk offers the next file")
  session:close()

  local custom = vim.tbl_deep_extend("force", config, {
    navigation = { hunk_keys = { next = "]h", prev = false } },
  })
  session = assert((Session.start({
    left = source_mod.from_lines(left, nil, "left"),
    right = source_mod.from_lines(right, nil, "right"),
  }, custom, { chunk_position = "top" })))
  assert(buffer_keymap_callback(session.right_buf, "n", "]h"), "hunk_keys.next should map ]h")
  assert_eq(buffer_keymap_callback(session.right_buf, "n", "]c"), nil, "Remapped ]c should not be mapped")
  assert_eq(buffer_keymap_callback(session.right_buf, "n", "[c"), nil, "hunk_keys.prev = false disables [c")
  session:close()
end

-- Issue #61: directional <C-w>hjkl navigation crosses overview/header/gutter
-- helpers cleanly instead of bouncing focus back to the opposite diff pane.
do
  local diffbandit = require("diffbandit")
  local repo = make_git_repo()
  write_repo_file(repo, "a.txt", { "one", "two", "three", "four" })
  commit_baseline(repo)
  write_repo_file(repo, "a.txt", { "one", "TWO", "three", "four" })

  local session = assert(diffbandit.git({ root = repo }))
  assert(session:show_commit_panel(), "git session opens commit panel")
  assert(session.panel and session.panel.nav_win, "git session opens with panel")
  assert(session.left_overview_win, "session has left overview sidecar between panel and left pane")

  local function move_dir(dir)
    vim.cmd("wincmd " .. dir)
    vim.wait(100, function()
      local w = vim.api.nvim_get_current_win()
      return w == session.left_win
        or w == session.right_win
        or w == session.panel.nav_win
        or w == session.panel.commit_win
    end, 5)
    return vim.api.nvim_get_current_win()
  end

  -- From left diff pane, <C-w>h crosses left_overview_win into the panel.
  vim.api.nvim_set_current_win(session.left_win)
  vim.api.nvim_win_set_cursor(session.left_win, { 1, 0 })
  assert_eq(move_dir("h"), session.panel.nav_win,
    "wincmd h from left_win crosses left_overview_win into panel.nav_win")

  -- From row 1 of panel.nav_win, <C-w>l crosses left_header_win / left_overview_win into left_win.
  vim.api.nvim_win_set_cursor(session.panel.nav_win, { 1, 0 })
  assert_eq(move_dir("l"), session.left_win,
    "wincmd l from panel.nav_win enters left_win instead of right_win")

  -- From left_win, <C-w>l crosses gutters into right_win; <C-w>h crosses back.
  assert_eq(move_dir("l"), session.right_win, "wincmd l from left_win crosses gutters into right_win")
  assert_eq(move_dir("h"), session.left_win, "wincmd h from right_win crosses gutters into left_win")

  -- At the top/right edges, <C-w>k and <C-w>l stay in the current pane rather
  -- than bouncing sideways to the other diff pane.
  assert_eq(move_dir("k"), session.left_win, "wincmd k from left_win over header stays in left_win")
  vim.api.nvim_set_current_win(session.right_win)
  assert_eq(move_dir("l"), session.right_win, "wincmd l at right edge over right_overview_win stays in right_win")
  assert_eq(move_dir("k"), session.right_win, "wincmd k from right_win over header stays in right_win")

  -- With a foreign split on the right, <C-w>l crosses right_overview_win into it.
  vim.cmd("botright vnew")
  local foreign = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(session.right_win)
  vim.cmd("wincmd l")
  vim.wait(100, function()
    return vim.api.nvim_get_current_win() == foreign
  end, 5)
  assert_eq(vim.api.nvim_get_current_win(), foreign,
    "wincmd l from right_win crosses right_overview_win into a foreign right split")
  vim.cmd("wincmd h")
  vim.wait(100, function()
    return vim.api.nvim_get_current_win() == session.right_win
  end, 5)
  assert_eq(vim.api.nvim_get_current_win(), session.right_win,
    "wincmd h from foreign right split crosses right_overview_win back into right_win")
  pcall(vim.api.nvim_win_close, foreign, true)

  session:close()
  vim.fn.delete(repo, "rf")
end
