-- Moved-block detection (pure LuaJIT + Rust ABI v4 parity), Kitty moved
-- cross-ribbons, highlights, and Session gm / gM / gzm interactions.
do
  local diff_mod = require("diffbandit.diff")
  local moved = require("diffbandit.diff.moved")
  local curves = require("diffbandit.connector.curves")
  local raster = require("diffbandit.kitty.raster")
  local native = require("diffbandit.native")
  local diffbandit = require("diffbandit")

  local function lines_of(s)
    return vim.split(s, "\n", { plain = true })
  end

  -- ------------------------------------------------------------------
  -- 1. Pure-LuaJIT exact, indent-only, fuzzy move-with-edits, and noise guard
  -- ------------------------------------------------------------------
  do
    local left_txt = table.concat({
      "fn render_card(title: &str) {",
      "    let padding = 16;",
      "    let border = 2;",
      "    let header = title;",
      "    draw_box(padding, border);",
      "    draw_text(header);",
      "}",
      "",
      "fn anchor_block() {",
      "    stay_one();",
      "    stay_two();",
      "    stay_three();",
      "    stay_four();",
      "    stay_five();",
      "    stay_six();",
      "    stay_seven();",
      "}",
    }, "\n")
    local right_txt = table.concat({
      "fn anchor_block() {",
      "    stay_one();",
      "    stay_two();",
      "    stay_three();",
      "    stay_four();",
      "    stay_five();",
      "    stay_six();",
      "    stay_seven();",
      "}",
      "",
      "fn render_card(title: &str) {",
      "    let padding = 24;",
      "    let border = 2;",
      "    let header = title;",
      "    draw_box(padding, border);",
      "    draw_text(header);",
      "}",
    }, "\n")

    local ll, rl = lines_of(left_txt), lines_of(right_txt)
    local hunks = diff_mod.compute_hunks_from_lines(ll, rl, {})

    -- Pure Lua path (omit raw_texts so Lua engine runs directly)
    local lua_moves = moved.detect(ll, rl, hunks, {})
    assert_eq(#lua_moves, 1, "pure Lua detects 1 fuzzy moved block")
    local m = lua_moves[1]
    assert_eq(m.exact, false, "move-with-edits marked non-exact")
    assert_eq(m.edit_count, 1, "1 edited line inside move")
    assert(m.similarity >= 0.80, "similarity >= 0.80")
    assert(m.inner_spans and m.inner_spans.left[2], "left line 2 edited span recorded")
    assert(m.inner_spans and m.inner_spans.right[12], "right line 12 edited span recorded")

    -- Rust ABI v4 parity check (when native library is loaded)
    local api = native.get()
    if api and api.detect_moved_blocks then
      local rust_moves = moved.detect(ll, rl, hunks, {}, {
        left_text = left_txt .. "\n",
        right_text = right_txt .. "\n",
        ignore_whitespace = false,
      })
      assert_eq(#rust_moves, #lua_moves, "Rust and Lua detect same move count")
      assert_eq(rust_moves[1].left.start, lua_moves[1].left.start, "same left start")
      assert_eq(rust_moves[1].right.start, lua_moves[1].right.start, "same right start")
      assert_eq(rust_moves[1].edit_count, lua_moves[1].edit_count, "same edit count")
    end

    -- Exact + indent-only move
    local ind_l = table.concat({
      "function helper()",
      "  local a = compute_alpha(1)",
      "  local b = compute_beta(a)",
      "  return a + b",
      "end",
      "",
      "function keep()",
      "  line_one()",
      "  line_two()",
      "  line_three()",
      "  line_four()",
      "  line_five()",
      "end",
    }, "\n")
    local ind_r = table.concat({
      "function keep()",
      "  line_one()",
      "  line_two()",
      "  line_three()",
      "  line_four()",
      "  line_five()",
      "end",
      "",
      "    function helper()",
      "      local a = compute_alpha(1)",
      "      local b = compute_beta(a)",
      "      return a + b",
      "    end",
    }, "\n")
    local il, ir = lines_of(ind_l), lines_of(ind_r)
    local ih = diff_mod.compute_hunks_from_lines(il, ir, {})
    local im = moved.detect(il, ir, ih, {})
    assert_eq(#im, 1, "detects reindented exact move")
    assert_eq(im[1].exact, true, "reindented move is exact")
    assert_eq(im[1].indent_only, true, "indent_only flag set")

    -- Trivial closing-brace noise rejected
    local nl = { "}", "}", "}", "function keep()", "  work()", "end" }
    local nr = { "function keep()", "  work()", "end", "}", "}", "}" }
    local nh = diff_mod.compute_hunks_from_lines(nl, nr, {})
    local nm = moved.detect(nl, nr, nh, {})
    assert_eq(#nm, 0, "brace noise does not false-positive")
  end

  -- ------------------------------------------------------------------
  -- 2. Kitty Bezier moved cross-ribbon geometry & alpha rasterization
  -- ------------------------------------------------------------------
  do
    local moves = {
      { id = 1, left_hunk = 1, right_hunk = 2, left = { start = 2, count = 4 }, right = { start = 10, count = 4 } },
    }
    local paths = {
      { kind = "delete", chunk = 1, target_start_index = 2, target_end_index = 5, origin_right_index = 1 },
      { kind = "add", chunk = 2, target_start_index = 10, target_end_index = 13, origin_left_index = 8 },
    }
    local inactive = curves.ribbons(paths, {
      left_topline = 1, right_topline = 1, rows = 20, active_chunk = 0,
      moves = moves, active_move_id = nil, inactive_move_alpha = 0.24,
    })
    assert_eq(#inactive, 1, "wholly-moved delete/add paths yield slot to 1 move ribbon")
    assert_eq(inactive[1].kind, "move", "ribbon kind is move")
    assert_eq(inactive[1].active, false, "inactive move ribbon")
    assert(math.abs(inactive[1].alpha - 0.24) < 1e-3, "inactive move ribbon translucent")

    local active = curves.ribbons(paths, {
      left_topline = 1, right_topline = 1, rows = 20, active_chunk = 1,
      moves = moves, active_move_id = 1, inactive_move_alpha = 0.24,
    })
    assert_eq(active[1].active, true, "active move ribbon")
    assert_eq(active[1].alpha, 1.0, "active move ribbon full opacity")

    local bytes, w, h = raster.render(inactive, {
      cols = 4, rows = 15, cell_w = 8, cell_h = 16,
      palette = {
        add = { fill = { 43, 89, 66 } },
        delete = { fill = { 94, 46, 61 } },
        change = { fill = { 42, 67, 101 } },
        move = { fill = { 75, 59, 107 }, border = { 167, 139, 250 } },
      },
      use_ffi = false,
    })
    assert_eq(w, 32, "raster width")
    assert_eq(h, 240, "raster height")
    assert_eq(#bytes, w * h * 4, "valid RGBA length")
  end

  -- ------------------------------------------------------------------
  -- 3. Headless Session: highlights, badges, gm jump, gM align, gzm toggle
  -- ------------------------------------------------------------------
  do
    local tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p")
    local lp = tmp .. "/left.lua"
    local rp = tmp .. "/right.lua"
    vim.fn.writefile({
      "local function render_badge(label)",
      "  local width = 16",
      "  local color = '#a78bfa'",
      "  draw_pill(label, width, color)",
      "  flush_canvas()",
      "end",
      "",
      "local function anchor_one()",
      "  step_a()",
      "  step_b()",
      "  step_c()",
      "  step_d()",
      "  step_e()",
      "  step_f()",
      "  step_g()",
      "end",
    }, lp)
    vim.fn.writefile({
      "local function anchor_one()",
      "  step_a()",
      "  step_b()",
      "  step_c()",
      "  step_d()",
      "  step_e()",
      "  step_f()",
      "  step_g()",
      "end",
      "",
      "local function render_badge(label)",
      "  local width = 24",
      "  local color = '#a78bfa'",
      "  draw_pill(label, width, color)",
      "  flush_canvas()",
      "end",
    }, rp)

    local session = diffbandit.diff_files(lp, rp)
    assert(session and session.moves and #session.moves == 1, "session detected 1 moved block")

    -- Check DiffBanditMove + DiffBanditMoveBadge extmarks painted on left pane
    local marks = vim.api.nvim_buf_get_extmarks(session.left_buf, session.extmark_ns, 0, -1, { details = true })
    local saw_move_hl, saw_badge = false, false
    for _, mk in ipairs(marks) do
      local d = mk[4] or {}
      if d.hl_group == "DiffBanditMove" then saw_move_hl = true end
      if d.virt_text and d.virt_text[1] and d.virt_text[1][2] == "DiffBanditMoveBadge" then
        saw_badge = true
      end
    end
    assert_eq(saw_move_hl, true, "DiffBanditMove extmark applied")
    assert_eq(saw_badge, true, "DiffBanditMoveBadge virtual text applied")

    -- Put cursor on left moved line 1, jump to right via gm
    vim.api.nvim_set_current_win(session.left_win)
    vim.api.nvim_win_set_cursor(session.left_win, { 1, 0 })
    assert_eq(session:jump_moved_peer(), true, "gm jumps to destination")
    assert_eq(vim.api.nvim_get_current_win(), session.right_win, "focus moved to right pane")
    assert_eq(vim.api.nvim_win_get_cursor(session.right_win)[1], 11, "cursor landed at moved destination L11")

    -- Jump back to origin via gm
    assert_eq(session:jump_moved_peer(), true, "gm jumps back to origin")
    assert_eq(vim.api.nvim_get_current_win(), session.left_win, "focus returned to left pane")
    assert_eq(vim.api.nvim_win_get_cursor(session.left_win)[1], 1, "cursor landed at moved origin L1")

    -- Temporary side-by-side align via gM
    assert_eq(session:toggle_align_moved(), true, "gM activates temporary move alignment")
    assert_eq(session.aligned_move, 1, "aligned_move records move #1")
    assert_eq(session:toggle_align_moved(), false, "second gM restores normal alignment")
    assert_eq(session.aligned_move, nil, "aligned_move cleared")

    -- Toggle off & on via gzm
    assert_eq(session:toggle_moved_blocks(), false, "gzm disables moved-block detection")
    assert_eq(session:toggle_moved_blocks(), true, "gzm re-enables moved-block detection")

    session:close()
    vim.fn.delete(tmp, "rf")
  end
end
