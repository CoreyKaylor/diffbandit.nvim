-- Suite: Lazygit / CLI ANSI diff renderer (diffbandit pager & ext-diff)

do
  local pager = require("diffbandit.pager")
  local unified = require("diffbandit.pager.unified")

  -- 1. Argument parsing
  local p = assert(pager.parse_args("pager", {}, {}))
  assert_eq(p.opts.theme, "dark", "Default theme is dark")
  assert_eq(p.opts.width, 120, "Default width is 120 without COLUMNS")
  assert_eq(p.opts.color, true, "Default color is enabled")
  assert_eq(p.opts.syntax, true, "Default syntax is enabled")
  assert_eq(p.opts.moves, true, "Default moved-block detection is enabled")
  assert_eq(p.opts.smart, "auto", "Default structured diff is auto (lockfiles)")
  assert_eq(p.opts.context, 3, "Default context is 3")

  p = assert(pager.parse_args("pager", {
    "--light", "--width=96", "--no-syntax", "--kitty", "--smart", "--no-moves",
    "--tab-width=2", "--paging=never", "--side-by-side", "-b",
  }, {}))
  assert_eq(p.opts.theme, "light", "--light selects light theme")
  assert_eq(p.opts.renderer, "kitty", "--kitty forces Kitty ribbon renderer")
  assert_eq(p.opts.width, 96, "--width=N sets width")
  assert_eq(p.opts.syntax, false, "--no-syntax disables syntax highlighting")
  assert_eq(p.opts.smart, "force", "--smart forces structured diff")
  assert_eq(p.opts.moves, false, "--no-moves disables moved-block detection")
  assert_eq(p.opts.tab_width, 2, "--tab-width sets tab width")
  assert_eq(p.opts.ignore_whitespace, true, "-b enables ignore_whitespace")

  p = assert(pager.parse_args("pager", { "--cells", "--no-smart" }, {}))
  assert_eq(p.opts.renderer, "cells", "--cells selects cell connector renderer")
  assert_eq(p.opts.smart, "off", "--no-smart disables structured diff")

  p = assert(pager.parse_args("pager", {}, { COLUMNS = "88", NO_COLOR = "1", DIFFBANDIT_CONNECTOR_RENDERER = "cells" }))
  assert_eq(p.opts.width, 88, "COLUMNS env provides fallback width")
  assert_eq(p.opts.color, false, "NO_COLOR env disables color by default")
  assert_eq(p.opts.renderer, "cells", "DIFFBANDIT_CONNECTOR_RENDERER env configures renderer")

  p = assert(pager.parse_args("pager", { "--color=always" }, { NO_COLOR = "1" }))
  assert_eq(p.opts.color, true, "--color=always overrides NO_COLOR")

  p = assert(pager.parse_args("ext-diff", {
    "--dark", "-w", "110", "--context=5",
    "foo.lua", "/tmp/old", "abc", "100644", "-weird-new", "def", "100644",
  }, {}))
  assert_eq(p.opts.width, 110, "-w N sets width")
  assert_eq(p.opts.context, 5, "--context=N sets context")
  assert_eq(#p.positionals, 7, "ext-diff consumes all git args verbatim after first positional")
  assert_eq(p.positionals[5], "-weird-new", "ext-diff preserves dash-prefixed positional")

  assert_eq(pager.parse_args("pager", { "--unknown-flag" }, {}), nil, "Unknown flag is rejected")
  assert_eq(pager.parse_args("pager", { "--width=abc" }, {}), nil, "Non-numeric width is rejected")
  assert_eq(pager.parse_args("pager", { "--color=rainbow" }, {}), nil, "Invalid --color is rejected")

  -- 2. Unified diff parsing: incoming ANSI, commit preamble, deleted `--- ` inside hunk, quoted paths
  local sample_diff = table.concat({
    "\27[33mcommit 1234567890abcdef1234567890abcdef12345678 (HEAD -> main)\27[m",
    "Author: Test User <test@example.com>",
    "Date:   Thu Dec 24 09:00:00 2026 -0500",
    "",
    "    feat: test pager parsing",
    "",
    'diff --git "a/dir with spaces/a.lua" "b/dir with spaces/a.lua"',
    "index 1111111..2222222 100644",
    '--- "a/dir with spaces/a.lua"',
    '+++ "b/dir with spaces/a.lua"',
    "\27[36m@@ -1,3 +1,3 @@\27[m local function demo()",
    " local x = 1",
    "\27[31m---- comment header that starts with three dashes\27[m",
    "\27[32m+local y = 2\27[m",
    " return x",
    "\\ No newline at end of file",
    "diff --git a/old.txt b/new.txt",
    "similarity index 100%",
    "rename from old.txt",
    "rename to new.txt",
    "diff --git a/img.bin b/img.bin",
    "index 0000000..1111111 100644",
    "Binary files /dev/null and b/img.bin differ",
    "diff --cc merged.lua",
    "index aaa,bbb..ccc",
    "--- a/merged.lua",
    "+++ b/merged.lua",
    "@@@ -1,1 -1,1 +1,2 @@@",
    "+ local both = true",
  }, "\n")

  local blocks = unified.parse(sample_diff)
  assert_eq(#blocks, 5, "Parsed preamble + 3 files + 1 raw combined file")
  assert_eq(blocks[1].kind, "preamble", "First block is commit preamble")
  assert_eq(blocks[2].kind, "file", "Second block is 2-way diff file")
  assert_eq(blocks[2].old_path, "dir with spaces/a.lua", "Unquotes C-quoted old path")
  assert_eq(blocks[2].new_path, "dir with spaces/a.lua", "Unquotes C-quoted new path")
  assert_eq(#blocks[2].hunks, 1, "Deleted line starting with --- did not split hunk")
  assert_eq(blocks[2].hunks[1].left_lines[2], "--- comment header that starts with three dashes", "Preserves deleted --- line")
  assert_eq(blocks[2].hunks[1].left_eol, false, "Tracks trailing no-newline on context")
  assert_eq(blocks[2].hunks[1].right_eol, false, "Tracks trailing no-newline on both sides")
  assert_eq(blocks[3].status, "renamed", "Detects pure rename")
  assert_eq(blocks[3].similarity, 100, "Captures rename similarity")
  assert_eq(blocks[4].binary, true, "Detects binary file diff")
  assert_eq(blocks[5].kind, "raw_file", "Preserves diff --cc combined diff")

  -- 3. ANSI rendering invariants: exact display width, safe SGR codes
  local function assert_safe_ansi_and_width(rendered, expected_width, label)
    assert(rendered ~= "", label .. ": output is non-empty")
    local allowed_sgr = { [0] = true, [1] = true, [2] = true, [3] = true, [4] = true }
    for esc in rendered:gmatch("\27%[[^m]*m") do
      assert_eq(esc:find(":", 1, true), nil, label .. ": no colon SGR subparams (" .. esc .. ")")
      local nums = {}
      for tok in esc:sub(3, -2):gmatch("[^;]+") do
        nums[#nums + 1] = tonumber(tok)
      end
      local k = 1
      while k <= #nums do
        local code = nums[k]
        if code == 38 or code == 48 then
          assert_eq(nums[k + 1], 2, label .. ": 24-bit color uses ;2;R;G;B (" .. esc .. ")")
          assert(nums[k + 2] and nums[k + 3] and nums[k + 4], label .. ": complete RGB triple (" .. esc .. ")")
          k = k + 5
        else
          assert(allowed_sgr[code], label .. ": only standard SGR codes allowed, got " .. tostring(code) .. " in " .. esc)
          k = k + 1
        end
      end
    end
    for line in (rendered .. "\n"):gmatch("(.-)\n") do
      local plain = unified.strip_ansi(line)
      if plain ~= "" and not plain:match("^commit ") and not plain:match("^Author:")
          and not plain:match("^Date:") and not plain:match("^    ")
          and not plain:match("^  ⏎") and not plain:match("^  Binary")
          and not plain:match("^  Image diff:") and not plain:match("^  File ") then
        local dw = vim.fn.strdisplaywidth(plain)
        assert(dw <= expected_width,
          string.format("%s: display width %d exceeds %d on line %q", label, dw, expected_width, plain))
      end
    end
  end

  local theme_mod = require("diffbandit.pager.theme")
  local dark_defaults = theme_mod.DEFAULTS.dark
  local light_defaults = theme_mod.DEFAULTS.light

  for _, width in ipairs({ 28, 44, 80, 100, 120 }) do
    local out = pager.render_unified(sample_diff, {
      theme = "dark",
      theme_table = dark_defaults,
      renderer = "cells",
      width = width,
      color = true,
      syntax = true,
    })
    assert_safe_ansi_and_width(out, width, string.format("unified w=%d", width))
  end

  -- Verify shared connector glyphs and word emphasis colors on mixed diff
  local mixed_left = vim.fn.readfile(root .. "/tests/files/left_mixed.txt")
  local mixed_right = vim.fn.readfile(root .. "/tests/files/right_mixed.txt")
  local render_mod = require("diffbandit.pager.render")

  local compact_plain = render_mod.render_file_pair({
    path = "mixed.txt",
    left_lines = mixed_left,
    right_lines = mixed_right,
  }, { width = 100, color = false, full = true, renderer = "cells", theme_table = dark_defaults })
  assert(compact_plain:find("◤", 1, true) ~= nil, "Compact mode draws delete wedge")
  assert(compact_plain:find("◥", 1, true) ~= nil, "Compact mode draws add wedge")
  assert(compact_plain:find("▁", 1, true) ~= nil, "Compact mode draws origin bridge")

  local compact_color = render_mod.render_file_pair({
    path = "mixed.txt",
    left_lines = mixed_left,
    right_lines = mixed_right,
  }, { width = 100, color = true, full = true, theme = "dark", renderer = "cells", theme_table = dark_defaults })
  local function bg_seq(rgb)
    return string.format("48;2;%d;%d;%d", rgb[1], rgb[2], rgb[3])
  end
  assert(compact_color:find(bg_seq(dark_defaults.change_bg), 1, true) ~= nil, "Dark theme paints change band")
  assert(compact_color:find(bg_seq(dark_defaults.change_emph_bg), 1, true) ~= nil, "Word-level emphasis paints brighter span")
  assert(compact_color:find(bg_seq(dark_defaults.add_bg), 1, true) ~= nil, "Dark theme paints add band")
  assert(compact_color:find(bg_seq(dark_defaults.delete_bg), 1, true) ~= nil, "Dark theme paints delete band")

  local light_color = render_mod.render_file_pair({
    path = "mixed.txt",
    left_lines = mixed_left,
    right_lines = mixed_right,
  }, { width = 100, color = true, full = true, theme = "light", renderer = "cells", theme_table = light_defaults })
  assert(light_color:find(bg_seq(light_defaults.add_bg), 1, true) ~= nil, "Light theme paints light add band")
  assert(light_color:find(bg_seq(light_defaults.change_bg), 1, true) ~= nil, "Light theme paints light change band")
  assert_safe_ansi_and_width(light_color, 100, "light compact")

  -- Kitty graphics Bezier ribbon mode transmits APC wire bytes to host TTY sink
  -- and emits U+10EEEE placeholders to stdout.
  do
    local transmitted = {}
    local kitty_out = render_mod.render_file_pair({
      path = "mixed.txt",
      left_lines = mixed_left,
      right_lines = mixed_right,
    }, {
      width = 100,
      color = true,
      full = true,
      theme = "dark",
      theme_table = dark_defaults,
      renderer = "kitty",
      kitty_cell = { w = 10, h = 20 },
      kitty_tmux = false,
      kitty_sink = function(wire)
        transmitted[#transmitted + 1] = wire
      end,
    })
    local wire = table.concat(transmitted)
    assert(wire:find("\27_Ga=d,d=I,i=", 1, true) ~= nil, "Kitty deletes prior slot before transmit")
    assert(wire:find("\27_Ga=T,U=1,f=32", 1, true) ~= nil, "Kitty transmits virtual placement image")
    assert(kitty_out:find("\244\142\187\174", 1, true) ~= nil, "Kitty emits U+10EEEE placeholders")
    assert_eq(kitty_out:find("\27_G", 1, true), nil, "Kitty never leaks APC escapes into stdout")
    local del_ul = string.format("\27[0;4;38;2;%d;%d;%dm",
      dark_defaults.delete_bg[1], dark_defaults.delete_bg[2], dark_defaults.delete_bg[3])
    assert(kitty_out:find(del_ul, 1, true) ~= nil, "Kitty underlines delete-origin right row")
    assert_safe_ansi_and_width(kitty_out, 100, "kitty compact")
  end

  -- Moved-block detection paints violet move_bg and [1 moved] header badge + Kitty move ribbon
  do
    local moved_left = {
      "local function alpha(x)",
      "  local v = x * 2",
      "  return v + 1",
      "end",
      "local keep_one = 1",
      "local keep_two = 2",
      "local keep_three = 3",
    }
    local moved_right = {
      "local keep_one = 1",
      "local keep_two = 2",
      "local keep_three = 3",
      "local function alpha(x)",
      "  local v = x * 2",
      "  return v + 1",
      "end",
    }
    local transmitted = {}
    local moved_out = render_mod.render_file_pair({
      path = "moved.lua",
      left_lines = moved_left,
      right_lines = moved_right,
    }, {
      width = 100,
      color = true,
      full = true,
      theme = "dark",
      theme_table = dark_defaults,
      renderer = "kitty",
      kitty_cell = { w = 10, h = 20 },
      kitty_tmux = false,
      kitty_sink = function(wire) transmitted[#transmitted + 1] = wire end,
    })
    assert(moved_out:find("[1 moved]", 1, true) ~= nil, "Header displays moved-block count badge")
    assert(moved_out:find(bg_seq(dark_defaults.move_bg), 1, true) ~= nil, "Moved rows paint violet move_bg")
    assert(#transmitted > 0, "Moved block transmits Kitty ribbon")
    assert_safe_ansi_and_width(moved_out, 100, "moved block kitty")
  end

  -- Cross-hunk moved block across two separate unified @@ hunks
  do
    local cross_hunk_diff = table.concat({
      "diff --git a/cross.lua b/cross.lua",
      "--- a/cross.lua",
      "+++ b/cross.lua",
      "@@ -1,6 +1,2 @@",
      " local top = 1",
      "-local function moved_fn(a)",
      "-  local b = a + 1",
      "-  return b * 2",
      "-end",
      " local mid = 2",
      "@@ -40,2 +36,6 @@",
      " local bot = 3",
      "+local function moved_fn(a)",
      "+  local b = a + 1",
      "+  return b * 2",
      "+end",
      " return bot",
    }, "\n")
    local cross_out = pager.render_unified(cross_hunk_diff, {
      width = 100, color = true, renderer = "cells", theme_table = dark_defaults,
    })
    assert(unified.strip_ansi(cross_out):find("[1 moved]", 1, true) ~= nil, "Unified pager detects cross-hunk moved block")
    assert(cross_out:find(bg_seq(dark_defaults.move_bg), 1, true) ~= nil, "Cross-hunk moved rows paint violet move_bg")
  end

  -- Structured / Lockfile Smart Diff automatically projects Cargo.lock in ext-diff
  do
    local lock_left = {
      "[[package]]",
      'name = "serde"',
      'version = "1.0.200"',
      'checksum = "aaaa"',
    }
    local lock_right = {
      "[[package]]",
      'name = "serde"',
      'version = "1.0.210"',
      'checksum = "bbbb"',
    }
    local lock_out = render_mod.render_file_pair({
      path = "Cargo.lock",
      left_lines = lock_left,
      right_lines = lock_right,
    }, { width = 100, color = true, full = true, renderer = "cells", theme_table = dark_defaults })
    local lock_plain = unified.strip_ansi(lock_out)
    assert(lock_plain:find("[smart: Cargo.lock]", 1, true) ~= nil, "Lockfile auto-enables Smart Diff badge")
    assert(lock_plain:find("1.0.200", 1, true) ~= nil and lock_plain:find("1.0.210", 1, true) ~= nil, "Lockfile shows version delta")
    assert_eq(lock_plain:find("checksum", 1, true), nil, "Lockfile strips noisy checksum hashes")
    assert_safe_ansi_and_width(lock_out, 100, "structured lockfile")
  end

  -- Visual image diff in ext-diff with Kitty graphics enabled (1x1 BMP fixtures)
  do
    local function make_bmp_1x1(r, g, b)
      local header = "BM" .. string.char(
        58, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0,
        40, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0,
        1, 0, 24, 0, 0, 0, 0, 0, 4, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
      )
      return header .. string.char(b, g, r, 0)
    end
    local transmitted = {}
    local img_out = render_mod.render_file_pair({
      path = "icon.bmp",
      binary = true,
      image = true,
      binary_notice = "Binary files differ",
      left_bytes = make_bmp_1x1(255, 0, 0),
      right_bytes = make_bmp_1x1(0, 255, 0),
    }, {
      width = 80,
      color = true,
      theme = "dark",
      theme_table = dark_defaults,
      renderer = "kitty",
      kitty_cell = { w = 10, h = 20 },
      kitty_tmux = false,
      kitty_sink = function(wire) transmitted[#transmitted + 1] = wire end,
    })
    assert(img_out:find("[image]", 1, true) ~= nil, "Image header displays [image] badge")
    assert(img_out:find("Image diff: 1×1 → 1×1 · 100.00% changed", 1, true) ~= nil, "Image diff renders dimension and percent telemetry")
    assert(img_out:find("\244\142\187\174", 1, true) ~= nil, "Image diff emits Kitty placeholders")
    local img_wire = table.concat(transmitted)
    assert(img_wire:find("\27_Ga=T,U=1,f=32", 1, true) ~= nil, "Image diff transmits Kitty image")
    assert(img_wire:find(",c=80,r=", 1, true) ~= nil, "Image diff transmits full-width grid (not 1x1)")
  end

  -- Theme capture from live Neovim highlights produces complete palette including move
  local captured = theme_mod.capture_from_nvim()
  assert(captured.add_bg and captured.delete_bg and captured.change_bg and captured.move_bg, "capture_from_nvim exports diff + move bands")
  assert(captured.syntax and captured.syntax.keyword and captured.syntax.str, "capture_from_nvim exports syntax colors")

  -- Dense multi-rail routing emits vertical connector rails (`│`)
  local dense_left = vim.fn.readfile(root .. "/tests/files/left_dense_mixed.txt")
  local dense_right = vim.fn.readfile(root .. "/tests/files/right_dense_mixed.txt")
  local dense_out = render_mod.render_file_pair({
    path = "dense.txt",
    left_lines = dense_left,
    right_lines = dense_right,
  }, { width = 100, color = false, full = true, renderer = "cells" })
  assert(dense_out:find("│", 1, true) ~= nil, "Dense compact diff routes vertical connector rails")
  assert_safe_ansi_and_width(dense_out, 100, "dense compact")

  -- Folding in render_file_pair
  local long_left, long_right = {}, {}
  for idx = 1, 40 do
    local line = string.format("local line_%02d = %d", idx, idx)
    long_left[idx] = line
    long_right[idx] = idx == 20 and "local line_20 = 999" or line
  end
  local folded = render_mod.render_file_pair({
    path = "long.lua",
    left_lines = long_left,
    right_lines = long_right,
  }, { width = 100, color = false, context = 2, renderer = "cells" })
  assert(folded:find("unchanged lines", 1, true) ~= nil, "ext-diff folds unchanged context by default")
  local unfolded = render_mod.render_file_pair({
    path = "long.lua",
    left_lines = long_left,
    right_lines = long_right,
  }, { width = 100, color = false, full = true, renderer = "cells" })
  assert_eq(unfolded:find("unchanged lines", 1, true), nil, "--full disables unchanged folding")

  -- Tabs and multi-byte UTF-8 characters stay strictly within width
  local utf8_out = render_mod.render_file_pair({
    path = "utf8.txt",
    left_lines = { "\t日本語テストと長い文字列が切り詰められることを確認するテスト行" },
    right_lines = { "\t日本語テストと別の長い文字列が切り詰められることを確認するテスト行" },
  }, { width = 60, color = true, full = true, renderer = "cells" })
  assert_safe_ansi_and_width(utf8_out, 60, "utf8 wide chars")

  -- 4. End-to-end CLI tests via bin/diffbandit (pager + GIT_EXTERNAL_DIFF)
  -- Also verifies auto mode NEVER leaks Kitty APC sequences when piped!
  local repo = make_git_repo()
  write_repo_file(repo, "app.lua", {
    "local M = {}",
    "function M.greet(name)",
    '  return "hello " .. name',
    "end",
    "return M",
  })
  write_repo_file(repo, "gone.txt", { "bye" })
  commit_baseline(repo)

  write_repo_file(repo, "app.lua", {
    "local M = {}",
    "function M.greet(name, loud)",
    '  local msg = "hi " .. name',
    '  return loud and msg:upper() or msg',
    "end",
    "return M",
  })
  write_repo_file(repo, "added.lua", { "return 42" })
  os.remove(repo .. "/gone.txt")
  local bin_file = assert(io.open(repo .. "/data.bin", "wb"))
  bin_file:write("\0\1\2\3binary")
  bin_file:close()
  local add_res = vim.system({ "git", "add", "added.lua", "data.bin" }, { cwd = repo, text = true }):wait()
  assert_eq(add_res.code, 0, "git add test files")

  local bin = root .. "/bin/diffbandit"
  local git_diff = vim.system({ "git", "diff", "HEAD" }, { cwd = repo, text = true }):wait()
  assert_eq(git_diff.code, 0, "git diff HEAD succeeded")

  local pager_res = vim.system(
    { bin, "pager", "--dark", "--width=100" },
    { cwd = repo, stdin = git_diff.stdout, text = true }
  ):wait()
  assert_eq(pager_res.code, 0, "bin/diffbandit pager exited 0: " .. tostring(pager_res.stderr))
  assert_eq(pager_res.stdout:find("\27_G", 1, true), nil, "Piped pager never leaks Kitty APC to stdout")
  assert(pager_res.stdout:find("app.lua", 1, true) ~= nil, "pager output includes modified file")
  assert(pager_res.stdout:find("added.lua", 1, true) ~= nil, "pager output includes new file")
  assert(pager_res.stdout:find("gone.txt", 1, true) ~= nil, "pager output includes deleted file")
  assert(pager_res.stdout:find("data.bin", 1, true) ~= nil, "pager output includes binary file")
  assert_safe_ansi_and_width(pager_res.stdout, 100, "CLI pager e2e")

  local ext_res = vim.system(
    { "git", "-c", "diff.external=" .. bin .. " ext-diff --dark --width=100 --context=2", "diff", "HEAD" },
    { cwd = repo, text = true }
  ):wait()
  assert_eq(ext_res.code, 0, "git -c diff.external=... exited 0: " .. tostring(ext_res.stderr))
  assert(ext_res.stdout:find("app.lua", 1, true) ~= nil, "ext-diff output includes modified file")
  assert(ext_res.stdout:find("added.lua", 1, true) ~= nil, "ext-diff output includes new file")
  assert(ext_res.stdout:find("gone.txt", 1, true) ~= nil, "ext-diff output includes deleted file")
  assert(ext_res.stdout:find("Binary", 1, true) ~= nil, "ext-diff detects binary file")
  assert_safe_ansi_and_width(ext_res.stdout, 100, "CLI ext-diff e2e")

  local unmerged_res = vim.system({ bin, "ext-diff", "conflict.lua" }, { cwd = repo, text = true }):wait()
  assert_eq(unmerged_res.code, 0, "ext-diff unmerged path exits 0")
  assert(unmerged_res.stdout:find("conflict.lua", 1, true) ~= nil, "ext-diff unmerged prints path")
end
