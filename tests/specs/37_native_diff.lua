-- Opening a native diff borrows both buffers, including their unsaved text.
do
  local api = require("diffbandit")
  vim.cmd.tabnew()
  local native_tab = vim.api.nvim_get_current_tabpage()
  local left_win = vim.api.nvim_get_current_win()
  local left = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(left, 0, -1, false, { "left first", "same", "left last" })
  vim.cmd.diffthis()

  vim.cmd("rightbelow vnew")
  local right_win = vim.api.nvim_get_current_win()
  local right = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(right, 0, -1, false, { "right first", "same", "right last" })
  vim.cmd.diffthis()

  vim.bo[left].bufhidden = "wipe"
  vim.bo[right].bufhidden = ""

  -- The left diff pane starts lower than the right one.
  vim.api.nvim_set_current_win(left_win)
  vim.cmd("leftabove new")
  vim.api.nvim_set_current_win(right_win)

  if vim.fn.exists(":DiffBanditFromDiff") ~= 2 then
    dofile(root .. "/plugin/diffbandit.lua")
  end

  vim.cmd.DiffBanditFromDiff()
  assert_eq(api.owns_buffer(left), true, "native left buffer is attached")
  assert_eq(api.owns_buffer(right), true, "native right buffer is attached")

  local session = assert(api.get_session())
  assert_eq(session.left_buf, left, "the left column stays on the left")
  assert_eq(session.right_buf, right, "the right column stays on the right")

  for _, buf in ipairs({ left, right }) do
    local win = vim.fn.bufwinid(buf)
    assert_eq(vim.wo[win].diff, false, "DiffBandit pane does not use native diff")
    assert_eq(vim.wo[win].scrollbind, false, "DiffBandit pane uses its own scroll sync")
    assert_eq(vim.wo[win].cursorbind, false, "DiffBandit pane does not use native cursor binding")
    assert_eq(vim.wo[win].foldmethod, "manual", "DiffBandit pane does not use native diff folds")
  end

  vim.cmd("1DiffBanditApplyRightHunk")
  vim.cmd("3DiffBanditApplyLeftHunk")
  api.close()

  assert_eq(vim.api.nvim_get_current_tabpage(), native_tab, "close returns to the native diff")
  assert_eq(vim.api.nvim_win_get_buf(left_win), left, "original left window keeps its buffer")
  assert_eq(vim.api.nvim_win_get_buf(right_win), right, "original right window keeps its buffer")
  assert_eq(vim.bo[left].bufhidden, "wipe", "left bufhidden is restored")
  assert_eq(vim.bo[right].bufhidden, "", "right bufhidden is restored")
  for _, win in ipairs({ left_win, right_win }) do
    assert_eq(vim.wo[win].diff, true, "native diff is still active")
    assert_eq(vim.wo[win].scrollbind, true, "native scroll binding is preserved")
    assert_eq(vim.wo[win].cursorbind, true, "native cursor binding is preserved")
    assert_eq(vim.wo[win].foldmethod, "diff", "native diff folding is preserved")
  end
  assert_eq(vim.api.nvim_buf_get_lines(left, 0, 1, false)[1], "right first", "left edit survives")
  assert_eq(vim.api.nvim_buf_get_lines(right, 2, 3, false)[1], "left last", "right edit survives")

  vim.bo[right].readonly = true
  vim.cmd.DiffBanditFromDiff()
  assert_eq(api.owns_buffer(left), true, "editable native buffer is still attached")
  assert_eq(api.owns_buffer(right), false, "read-only native buffer is compared as a snapshot")
  api.close()
  assert_eq(vim.bo[right].readonly, true, "native readonly option survives")

  -- Closing the original tab first still keeps both unsaved buffers alive.
  vim.bo[right].readonly = false
  vim.cmd.DiffBanditFromDiff()
  local diff_tab = assert(api.get_session()).tabpage
  vim.api.nvim_set_current_tabpage(native_tab)
  vim.cmd.tabclose()
  vim.api.nvim_set_current_tabpage(diff_tab)
  api.close()

  assert_eq(vim.wait(1000, function()
    return vim.api.nvim_buf_is_loaded(left) and vim.bo[left].bufhidden == "wipe"
  end), true, "restore wipe only after the last pane closes")
  assert_eq(vim.bo[right].bufhidden, "", "hidden right buffer restores its option")
  assert_eq(vim.api.nvim_buf_get_lines(left, 0, 1, false)[1], "right first", "hidden left keeps its edit")
  assert_eq(vim.api.nvim_buf_get_lines(right, 2, 3, false)[1], "left last", "hidden right keeps its edit")

  vim.api.nvim_buf_delete(left, { force = true })
  vim.api.nvim_buf_delete(right, { force = true })
end
