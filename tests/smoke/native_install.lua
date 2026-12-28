-- Cross-platform live smoke test for `:DiffBanditInstallNative` / `native_install.lua`.
--
-- Downloads the pinned prebuilt `libdiffbandit_ffi` release archive from GitHub
-- Releases, verifies SHA-256 and C ABI v4, exercises core `diffbandit.engine`
-- calls through the loaded native binary, checks idempotent re-install, and
-- verifies `uninstall()` reverts cleanly to pure Lua.
--
-- Usage:
--   nvim --headless -u NONE -i NONE --cmd "set rtp+=." -l tests/smoke/native_install.lua

local uv = vim.uv or vim.loop
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h:h:h")
vim.opt.rtp:prepend(root)

local diffbandit = require("diffbandit")
local native = require("diffbandit.native")
local engine = require("diffbandit.engine")

local function fail(msg)
  io.stderr:write("FAIL: " .. tostring(msg) .. "\n")
  os.exit(1)
end

local function check(cond, msg)
  if not cond then
    fail(msg)
  end
end

local dest = vim.fn.tempname() .. "_diffbandit_native_smoke"
vim.fn.delete(dest, "rf")

local function cleanup()
  pcall(vim.fn.delete, dest, "rf")
end

-- 1. Fresh download + SHA-256 + ABI v4 verification + install.
local res, err = diffbandit.install_native({ dest_dir = dest })
if not res then
  cleanup()
  fail("install_native failed: " .. tostring(err))
end
check(res.skipped == false, "fresh install should not be skipped")
check(uv.fs_stat(res.path) ~= nil, "installed library missing at " .. tostring(res.path))

-- 2. Force native loader to bind specifically to the freshly downloaded binary.
vim.env.DIFFBANDIT_FFI_LIB = res.path
native.reset()
check(native.available(), "native.available() should be true after install")
check(native.backend() == "rust", "expected backend 'rust', got " .. tostring(native.backend()))
check(native.path() == res.path, "expected path " .. tostring(res.path) .. ", got " .. tostring(native.path()))

local st = diffbandit.native_status()
check(st.available == true and st.backend == "rust" and st.abi_version == 4, "native_status mismatch")
check(st.image_native == true, "expected image_native == true")
check(st.moved_native == true, "expected moved_native == true")
check(st.structured_native == true, "expected structured_native == true")
check(st.hex_native == true, "expected hex_native == true")
check(st.folder_native == true, "expected folder_native == true")
check(st.fold_native == true, "expected fold_native == true")
check(st.unified_native == true, "expected unified_native == true")

-- 3. Exercise core engine functions through the native FFI binary.
local ranges = engine.compare_lines({ "alpha", "beta", "gamma" }, { "alpha", "BETA", "gamma", "delta" })
check(type(ranges) == "table" and #ranges == 2, "compare_lines expected 2 ranges, got " .. tostring(ranges and #ranges))

local hunks = engine.compute_hunks("alpha\nbeta\ngamma\n", "alpha\nBETA\ngamma\ndelta\n")
check(type(hunks) == "table" and #hunks == 2, "compute_hunks expected 2 hunks, got " .. tostring(hunks and #hunks))

local resolved = engine.resolve_simple("foo mid bar\n", "foo mid baz\n", "qux mid baz\n")
check(resolved == "qux mid bar\n", "resolve_simple expected 'qux mid bar\\n', got " .. vim.inspect(resolved))

-- 4. Idempotent re-run skips re-download.
local res2, err2 = diffbandit.install_native({ dest_dir = dest })
if not res2 then
  cleanup()
  fail("idempotent install_native failed: " .. tostring(err2))
end
check(res2.skipped == true, "second install should skip re-download")

-- 5. Uninstall removes the managed binary cleanly.
local removed = diffbandit.uninstall_native({ dest_dir = dest })
check(#removed == 1, "uninstall should remove 1 library file, got " .. tostring(#removed))
check(uv.fs_stat(res.path) == nil, "library file should be deleted after uninstall")

vim.env.DIFFBANDIT_FFI_LIB = nil
vim.g.diffbandit_native = false
native.reset()
check(native.backend() == "lua", "fallback backend should be 'lua'")

cleanup()
io.stdout:write(string.format("OK: native install smoke passed (%s %s -> ABI v%d)\n", res.version, res.target, st.abi_version))
