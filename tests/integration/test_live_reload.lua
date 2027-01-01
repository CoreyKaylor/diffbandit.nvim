-- Live reload in a running Neovim: changes arrive while the user is in a
-- terminal split or in Insert mode.
local child_mod = require("helpers.child")
local state = require("helpers.state")

local child = child_mod.new({ lines = 30, columns = 140 })

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      child:stop()
    end,
  },
})

local function open_repo(name)
  local dir = child_mod.case_dir(name)
  local repo = state.init_repo(dir .. "/repo")
  state.write(repo .. "/a.txt", { "one", "two" })
  state.git(repo, { "add", "a.txt" })
  state.git(repo, { "commit", "-m", "baseline" })
  state.write(repo .. "/a.txt", { "one", "changed" })
  child:start({ lines = 30, cwd = repo })
  child.child.lua([[require("diffbandit").setup({ live_reload = { enabled = true } })]])
  child:cmd("DiffBandit git")
  child:settle()
  return repo
end

local function right_line()
  return child.child.lua_get(
    [[vim.api.nvim_buf_get_lines(DiffBanditTestSession().right_buf, 1, 2, false)[1] ]])
end

local function wait_for(expected)
  local deadline = vim.uv.now() + 10000
  while vim.uv.now() < deadline do
    if right_line() == expected then
      return true
    end
    vim.uv.sleep(50)
  end
  return false
end

T["terminal mode is kept"] = function()
  local repo = open_repo("live-terminal")
  child:cmd("botright 5split | terminal cat")
  child:cmd("startinsert")
  local win = child.child.api.nvim_get_current_win()
  MiniTest.expect.equality(child.child.api.nvim_get_mode().mode, "t")
  state.write(repo .. "/a.txt", { "one", "from an agent" })
  MiniTest.expect.equality(wait_for("from an agent"), true)
  MiniTest.expect.equality(child.child.api.nvim_get_mode().mode, "t")
  MiniTest.expect.equality(child.child.api.nvim_get_current_win(), win)
end

T["insert mode holds the reload"] = function()
  local repo = open_repo("live-insert")
  child.child.lua([[vim.api.nvim_set_current_win(DiffBanditTestSession().right_win)]])
  child.child.type_keys("i")
  state.write(repo .. "/a.txt", { "one", "later" })
  vim.uv.sleep(700)
  MiniTest.expect.equality(right_line(), "changed")
  child.child.type_keys("<Esc>")
  MiniTest.expect.equality(wait_for("later"), true)
end

return T
