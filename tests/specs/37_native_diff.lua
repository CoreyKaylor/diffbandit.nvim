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

  if vim.fn.exists(":DiffBanditFromDiff") ~= 2 then
    dofile(root .. "/plugin/diffbandit.lua")
  end

  vim.cmd.DiffBanditFromDiff()
  assert_eq(api.owns_buffer(left), true, "native left buffer is attached")
  assert_eq(api.owns_buffer(right), true, "native right buffer is attached")

  vim.cmd("1DiffBanditApplyRightHunk")
  vim.cmd("3DiffBanditApplyLeftHunk")
  api.close()

  assert_eq(vim.api.nvim_get_current_tabpage(), native_tab, "close returns to the native diff")
  assert_eq(vim.api.nvim_win_get_buf(left_win), left, "original left window keeps its buffer")
  assert_eq(vim.api.nvim_win_get_buf(right_win), right, "original right window keeps its buffer")
  assert_eq(vim.wo[left_win].diff and vim.wo[right_win].diff, true, "native diff is still active")
  assert_eq(vim.api.nvim_buf_get_lines(left, 0, 1, false)[1], "right first", "left edit survives")
  assert_eq(vim.api.nvim_buf_get_lines(right, 2, 3, false)[1], "left last", "right edit survives")

  vim.bo[right].readonly = true
  vim.cmd.DiffBanditFromDiff()
  assert_eq(api.owns_buffer(left), true, "editable native buffer is still attached")
  assert_eq(api.owns_buffer(right), false, "read-only native buffer is compared as a snapshot")
  api.close()
  assert_eq(vim.bo[right].readonly, true, "native readonly option survives")

  vim.cmd("tabclose!")
  vim.api.nvim_buf_delete(left, { force = true })
  vim.api.nvim_buf_delete(right, { force = true })
end
