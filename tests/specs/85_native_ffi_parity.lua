-- Exact Rust FFI ABI v4 <-> Pure LuaJIT fallback parity tests for
-- hex binary diff, recursive folder comparison, unchanged-line fold
-- computation (2-way pairs & 3-way triples), and unified diff parsing.
do
  local native = require("diffbandit.native")
  local hex = require("diffbandit.util.hex")
  local folder_model = require("diffbandit.folder.model")
  local fold = require("diffbandit.diff.fold")
  local diff_view = require("diffbandit.diff.view")
  local unified = require("diffbandit.pager.unified")

  local function with_backend(want_native, fn)
    local prev = vim.g.diffbandit_native
    vim.g.diffbandit_native = want_native
    native.reset()
    local ok, res = pcall(fn)
    vim.g.diffbandit_native = prev
    native.reset()
    if not ok then
      error(res, 0)
    end
    return res
  end

  local has_native_v4 = with_backend(true, function()
    local n = native.get()
    return n ~= nil
      and n.detect_moved_blocks ~= nil
      and n.project_structured ~= nil
      and n.hex_dump ~= nil
      and n.folder_compare ~= nil
      and n.compute_fold_pairs ~= nil
      and n.parse_unified_diff ~= nil
  end)
  if vim.env.DIFFBANDIT_REQUIRE_NATIVE_V4 == "1" then
    assert(has_native_v4, "expected ABI v4 native backend to be loaded and bound")
  end

  -- 1. Binary detection & hex dump parity
  local bin_sample = "Hi!\0\x7f" .. string.rep("ABC", 12)
  local lua_bin = with_backend(false, function()
    return {
      is_bin_true = hex.is_binary(bin_sample),
      is_bin_false = hex.is_binary("plain text\nline 2\n"),
      is_bin_ctrl = hex.is_binary(string.char(1, 2, 3, 4) .. "abcdef"),
      dump_full = hex.dump(bin_sample, { bytes_per_row = 16 }),
      dump_trunc = hex.dump(bin_sample, { bytes_per_row = 8, max_bytes = 16 }),
      dump_empty = hex.dump("", {}),
    }
  end)
  assert_eq(lua_bin.is_bin_true, true, "lua detects NUL binary")
  assert_eq(lua_bin.is_bin_false, false, "lua detects plain text")
  assert_eq(lua_bin.is_bin_ctrl, true, "lua detects >30% control bytes binary")
  assert_eq(lua_bin.dump_trunc.truncated, true, "lua truncates hex dump")
  assert_eq(lua_bin.dump_full.display_numbers[1], "00000000", "lua hex offset starts at 00000000")

  if has_native_v4 then
    local rust_bin = with_backend(true, function()
      return {
        is_bin_true = hex.is_binary(bin_sample),
        is_bin_false = hex.is_binary("plain text\nline 2\n"),
        is_bin_ctrl = hex.is_binary(string.char(1, 2, 3, 4) .. "abcdef"),
        dump_full = hex.dump(bin_sample, { bytes_per_row = 16 }),
        dump_trunc = hex.dump(bin_sample, { bytes_per_row = 8, max_bytes = 16 }),
        dump_empty = hex.dump("", {}),
      }
    end)
    assert_eq(rust_bin, lua_bin, "Rust FFI hex detection & dump match pure Lua bit-for-bit")
  end

  -- 2. Recursive folder comparison parity
  local tmp = vim.fn.tempname()
  local ldir, rdir = tmp .. "/left", tmp .. "/right"
  vim.fn.mkdir(ldir .. "/sub", "p")
  vim.fn.mkdir(rdir .. "/sub", "p")
  vim.fn.writefile({ "equal" }, ldir .. "/same.txt")
  vim.fn.writefile({ "equal" }, rdir .. "/same.txt")
  vim.fn.writefile({ "abcd" }, ldir .. "/diff.txt")
  vim.fn.writefile({ "abce" }, rdir .. "/diff.txt")
  vim.fn.writefile({ "L" }, ldir .. "/left_only.txt")
  vim.fn.writefile({ "R" }, rdir .. "/right_only.txt")
  vim.fn.writefile({ "in1" }, ldir .. "/sub/inner.txt")
  vim.fn.writefile({ "in2" }, rdir .. "/sub/inner.txt")

  if has_native_v4 then
    local f_res = with_backend(true, function()
      return folder_model.compare_native(ldir, rdir, { compare_contents = true })
    end)
    assert(f_res ~= nil, "native folder_compare returned result")
    assert_eq(f_res.by_rel["same.txt"].status, "same", "native folder same")
    assert_eq(f_res.by_rel["diff.txt"].status, "different", "native folder same-size diff")
    assert_eq(f_res.by_rel["left_only.txt"].status, "left_only", "native folder left_only")
    assert_eq(f_res.by_rel["right_only.txt"].status, "right_only", "native folder right_only")
    assert_eq(f_res.by_rel["sub"].status, "different", "native folder parent aggregate")
    assert_eq(f_res.by_rel["sub"].diff_count, 1, "native folder parent diff_count")

    -- Lua pattern metacharacters cleanly fall back to nil so Lua handles them.
    local skipped = with_backend(true, function()
      return folder_model.compare_native(ldir, rdir, { exclude = { "%.txt$" } })
    end)
    assert_eq(skipped, nil, "Lua pattern metacharacters fall back to pure Lua scanner")
  end
  vim.fn.delete(tmp, "rf")

  -- 3. Unchanged-line fold pairs & triples parity
  local base_lines, left_lines, right_lines = {}, {}, {}
  for i = 1, 30 do
    base_lines[i] = "line " .. i
    left_lines[i] = "line " .. i
    right_lines[i] = "line " .. i
  end
  left_lines[2] = "left change"
  right_lines[28] = "right change"

  local v_lr = diff_view.build(left_lines, base_lines)
  local v_rr = diff_view.build(right_lines, base_lines)

  local lua_pairs = with_backend(false, function()
    return fold.compute_pairs(v_lr, { context = 3, min_lines = 3 })
  end)
  local lua_triples = with_backend(false, function()
    return fold.compute_triples(v_lr, v_rr, { context = 3, min_lines = 3 })
  end)
  assert(#lua_pairs == 1, "lua compute_pairs finds 1 foldable span")
  assert(#lua_triples == 1, "lua compute_triples finds 1 foldable span")

  if has_native_v4 then
    local rust_pairs = with_backend(true, function()
      return fold.compute_pairs(v_lr, { context = 3, min_lines = 3 })
    end)
    local rust_triples = with_backend(true, function()
      return fold.compute_triples(v_lr, v_rr, { context = 3, min_lines = 3 })
    end)
    assert_eq(rust_pairs, lua_pairs, "Rust FFI compute_fold_pairs matches pure Lua")
    assert_eq(rust_triples, lua_triples, "Rust FFI compute_fold_triples matches pure Lua")
  end

  -- 4. Unified diff parser parity
  local patch = table.concat({
    "commit 1234567890abcdef",
    "Author: Dev <dev@example.com>",
    "",
    "diff --git a/src/app.lua b/src/app.lua",
    "index 1111111..2222222 100644",
    "--- a/src/app.lua",
    "+++ b/src/app.lua",
    "@@ -1,3 +1,4 @@ local function run()",
    " local a = 1",
    "-local b = 2",
    "+local b = 20",
    "+local c = 30",
    " return a + b",
  }, "\n") .. "\n"

  local lua_blocks = with_backend(false, function()
    return unified.parse(patch)
  end)
  assert_eq(#lua_blocks, 2, "lua unified parser yields preamble + file")
  assert_eq(lua_blocks[2].new_path, "src/app.lua", "lua unified parser extracts path")

  if has_native_v4 then
    local rust_blocks = with_backend(true, function()
      return unified.parse(patch)
    end)
    assert_eq(#rust_blocks, #lua_blocks, "unified block count matches")
    assert_eq(rust_blocks[1], lua_blocks[1], "unified preamble matches")
    assert_eq(rust_blocks[2].old_path, lua_blocks[2].old_path, "unified old_path matches")
    assert_eq(rust_blocks[2].new_path, lua_blocks[2].new_path, "unified new_path matches")
    assert_eq(rust_blocks[2].status, lua_blocks[2].status, "unified status matches")
    assert_eq(rust_blocks[2].hunks, lua_blocks[2].hunks, "unified hunks match")
  end

  -- 5. Layout balance regression when overview sidecars are disabled (e.g. purrview.nvim)
  do
    local api = require("diffbandit")
    local bdir = vim.fn.tempname()
    vim.fn.mkdir(bdir, "p")
    local lp, rp = bdir .. "/l.bin", bdir .. "/r.bin"
    local lf = assert(io.open(lp, "wb"))
    lf:write("\x7fDBN\0\1\0\0DIFFBANDIT_V1\0\0\0PAYLOAD_A\0\0")
    lf:close()
    local rf = assert(io.open(rp, "wb"))
    rf:write("\x7fDBN\0\2\0\0DIFFBANDIT_V2\0\0\0PAYLOAD_B\0\0")
    rf:close()

    local prev_cfg = vim.deepcopy(require("diffbandit.state").get_config())
    api.setup({ ui = { overview = { enabled = false } } })
    local ok_open, sess = pcall(api.open, lp, rp)
    assert(ok_open and sess, "binary hex diff opens with overview disabled")
    local lw = vim.api.nvim_win_get_width(sess.left_win)
    local rw = vim.api.nvim_win_get_width(sess.right_win)
    assert(math.abs(lw - rw) <= 1, string.format("left/right panes balanced (got %d vs %d)", lw, rw))
    assert(#sess:owned_windows() >= 5, "owned_windows populated when overview_win is nil")
    api.close()
    api.setup(prev_cfg)
    vim.fn.delete(bdir, "rf")
  end
end
