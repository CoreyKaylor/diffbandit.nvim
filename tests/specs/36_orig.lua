-- :DiffBanditOrig compares a buffer with the file it was read from.
do
  local api = require("diffbandit")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")

  local function write(path, contents)
    local file = assert(io.open(path, "wb"))
    file:write(contents)
    file:close()
  end

  local function lines(buf, n)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, n, false), "|")
  end

  local function edit(path)
    vim.cmd("silent edit " .. vim.fn.fnameescape(path))
    return vim.api.nvim_get_current_buf()
  end

  -- Unsaved edits on the right, the file on disk on the left.
  do
    local path = dir .. "/orig.txt"
    write(path, "one\ntwo\nthree\n")
    local bufnr = edit(path)
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "TWO" })

    local session = assert(api.orig(bufnr))
    assert_eq(session.right_buf, bufnr, "right pane is the user's buffer")
    assert_eq(lines(session.left_buf, 3), "one|two|three", "left pane is the file on disk")
    assert_eq(#session.view.chunks, 1, "one changed hunk")
    assert_eq(session.left.label:find("%(disk%)$") ~= nil, true, "left label names the disk")
    assert_eq(session.right.label:find("%(buffer%)$") ~= nil, true, "right label names the buffer")

    -- Writing the buffer re-reads the disk side: nothing left to compare.
    vim.api.nvim_buf_call(bufnr, function()
      vim.cmd("silent write")
    end)
    vim.wait(1000, function()
      return session.left.lines[2] == "TWO"
    end)
    assert_eq(lines(session.left_buf, 3), "one|TWO|three", "left pane follows :w")
    assert_eq(#session.view.chunks, 0, "no hunks after :w")

    session:close()
    assert_eq(vim.api.nvim_buf_is_valid(bufnr), true, "the buffer survives close")
    vim.cmd("silent! bwipeout! " .. bufnr)
  end

  -- :DiffBanditOrig {N} takes a buffer number, not a name pattern.
  do
    local three = dir .. "/name3.txt"
    write(three, "x\n")
    local decoy = edit(three)
    local path = dir .. "/bynumber.txt"
    write(path, "a\n")
    local bufnr = edit(path)
    if vim.fn.exists(":DiffBanditOrig") ~= 2 then
      dofile(root .. "/plugin/diffbandit.lua")
    end
    vim.cmd("DiffBanditOrig " .. bufnr)
    local session = require("diffbandit.state").sessions[vim.api.nvim_get_current_tabpage()]
    assert_eq(session and session.right_buf, bufnr, "command opens the numbered buffer")
    session:close()
    vim.cmd("silent! bwipeout! " .. bufnr .. " " .. decoy)
  end

  -- A file that was never written compares against nothing.
  do
    local path = dir .. "/new.txt"
    local bufnr = edit(path)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "fresh" })
    local session = assert(api.orig(bufnr))
    assert_eq(session.left.missing_on_disk, true, "missing file is flagged")
    assert_eq(#session.left.lines, 0, "missing file reads as empty")
    session:close()
    vim.cmd("silent! bwipeout! " .. bufnr)
  end

  -- The disk side decodes with the buffer's 'fileencoding'.
  do
    local path = dir .. "/latin1.txt"
    write(path, "caf\233\n")
    vim.cmd("silent edit ++enc=latin1 " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    local session = assert(api.orig(bufnr))
    assert_eq(#session.view.chunks, 0, "latin1 file matches its own buffer")
    session:close()
    vim.cmd("silent! bwipeout! " .. bufnr)
  end

  -- Scratch buffers have no file to compare with.
  do
    local scratch = vim.api.nvim_create_buf(false, true)
    local session, err = api.orig(scratch)
    assert_eq(session, nil, "scratch buffer refused")
    assert_eq(err, "the buffer is not a file", "scratch buffer error")
    vim.api.nvim_buf_delete(scratch, { force = true })
  end
end
