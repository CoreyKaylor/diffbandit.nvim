-- Optional prebuilt installer and source build helper for `libdiffbandit_ffi`.
--
-- Downloads the compact platform-specific `libdiffbandit_ffi-<version>-<target>`
-- archive from GitHub Releases (CoreyKaylor/diffbandit), verifies its SHA-256
-- checksum against `SHA256SUMS.txt`, checks ABI v2..v3 compatibility, and installs
-- it into `<plugin_root>/lib/` (falling back to `stdpath("data")/diffbandit/lib/`
-- when the plugin directory is read-only).
--
-- Pure-Lua fallback in `diffbandit.nvim` always works without this step.

local M = {}

M.DEFAULT_REPO = "CoreyKaylor/diffbandit"
M.DEFAULT_VERSION = "v0.2.0"
M.ABI_VERSION = 3
M.MIN_ABI_VERSION = 2

local uv = vim.uv or vim.loop

local function normalize_os_name(sysname)
  local s = (sysname or ""):lower()
  if s:find("darwin", 1, true) or s:find("mac", 1, true) then
    return "darwin"
  end
  if s:find("windows", 1, true) or s:find("mingw", 1, true) or s:find("msys", 1, true) then
    return "windows"
  end
  if s:find("linux", 1, true) then
    return "linux"
  end
  return s
end

local function normalize_arch(machine)
  local m = (machine or ""):lower()
  if m == "x86_64" or m == "amd64" or m == "x64" then
    return "x86_64"
  end
  if m == "aarch64" or m == "arm64" then
    return "aarch64"
  end
  return m
end

--- Detect the prebuilt release target descriptor for the current (or supplied)
--- OS/architecture.
--- Returns `{ target, lib_name, archive_ext, os, arch }`, or `nil, err`.
function M.detect_target(sysname, machine)
  local uname = (not sysname or not machine) and (uv.os_uname and uv.os_uname() or {}) or {}
  local os_name = normalize_os_name(sysname or uname.sysname)
  local arch = normalize_arch(machine or uname.machine)

  if os_name == "linux" then
    if arch == "x86_64" then
      return {
        target = "x86_64-unknown-linux-gnu",
        lib_name = "libdiffbandit_ffi.so",
        archive_ext = "tar.gz",
        os = "linux",
        arch = "x86_64",
      }
    elseif arch == "aarch64" then
      return {
        target = "aarch64-unknown-linux-gnu",
        lib_name = "libdiffbandit_ffi.so",
        archive_ext = "tar.gz",
        os = "linux",
        arch = "aarch64",
      }
    end
  elseif os_name == "darwin" then
    if arch == "aarch64" then
      return {
        target = "aarch64-apple-darwin",
        lib_name = "libdiffbandit_ffi.dylib",
        archive_ext = "tar.gz",
        os = "darwin",
        arch = "aarch64",
      }
    elseif arch == "x86_64" then
      return {
        target = "x86_64-apple-darwin",
        lib_name = "libdiffbandit_ffi.dylib",
        archive_ext = "tar.gz",
        os = "darwin",
        arch = "x86_64",
      }
    end
  elseif os_name == "windows" then
    if arch == "x86_64" then
      return {
        target = "x86_64-pc-windows-msvc",
        lib_name = "diffbandit_ffi.dll",
        archive_ext = "zip",
        os = "windows",
        arch = "x86_64",
      }
    end
  end

  return nil, string.format("no prebuilt libdiffbandit_ffi binary for %s/%s", os_name ~= "" and os_name or "unknown", arch ~= "" and arch or "unknown")
end

--- Compute release archive filename, archive URL, and SHA256SUMS URL.
function M.release_urls(target_info, opts)
  opts = opts or {}
  local version = opts.version or M.DEFAULT_VERSION
  local repo = opts.repo or M.DEFAULT_REPO
  local base_url = opts.base_url
  if not base_url then
    base_url = string.format("https://github.com/%s/releases/download/%s", repo, version)
  else
    base_url = base_url:gsub("/+$", "")
  end
  local archive_name = string.format(
    "libdiffbandit_ffi-%s-%s.%s",
    version,
    target_info.target,
    target_info.archive_ext
  )
  return {
    version = version,
    archive_name = archive_name,
    archive_url = base_url .. "/" .. archive_name,
    checksums_url = base_url .. "/SHA256SUMS.txt",
  }
end

--- Parse a `sha256sum` formatted `SHA256SUMS.txt` file and return the lowercase
--- 64-hex digest for `filename`, or `nil` if not found.
function M.parse_checksum(checksums_text, filename)
  if type(checksums_text) ~= "string" or type(filename) ~= "string" then
    return nil
  end
  for line in checksums_text:gmatch("[^\r\n]+") do
    local hash, name = line:match("^%s*([0-9a-fA-F]+)%s+%*?(.+)%s*$")
    if hash and #hash == 64 and name then
      name = name:gsub("^%./", "")
      if name == filename then
        return hash:lower()
      end
    end
  end
  return nil
end

local function plugin_root()
  local source = debug.getinfo(1, "S").source
  if type(source) ~= "string" or source:sub(1, 1) ~= "@" then
    return nil
  end
  local path = source:sub(2)
  if uv and uv.fs_realpath then
    path = uv.fs_realpath(path) or path
  end
  -- .../lua/diffbandit/native_install.lua -> plugin root
  return vim.fn.fnamemodify(path, ":p:h:h:h")
end

function M.data_lib_dir()
  return vim.fn.stdpath("data") .. "/diffbandit/lib"
end

function M.plugin_lib_dir()
  local root = plugin_root()
  if not root then
    return nil
  end
  return root .. "/lib"
end

local function is_writable_dir(dir)
  if not dir or dir == "" then
    return false
  end
  local ok_mkdir = pcall(vim.fn.mkdir, dir, "p")
  if not ok_mkdir or vim.fn.isdirectory(dir) ~= 1 then
    return false
  end
  local probe = dir .. "/.diffbandit_write_probe_" .. tostring(vim.fn.getpid())
  local fd = uv.fs_open(probe, "w", 384) -- 0600
  if not fd then
    return false
  end
  uv.fs_close(fd)
  uv.fs_unlink(probe)
  return true
end

--- Resolve the default install directory: `<plugin_root>/lib` when writable,
--- otherwise `stdpath("data")/diffbandit/lib` (e.g. Nix / read-only stores).
function M.default_dest_dir()
  local pdir = M.plugin_lib_dir()
  if pdir and is_writable_dir(pdir) then
    return pdir
  end
  return M.data_lib_dir()
end

local function run_cmd(cmd, opts)
  opts = opts or {}
  local res = vim.system(cmd, { text = true, cwd = opts.cwd }):wait()
  if res.code ~= 0 then
    local msg = (res.stderr and res.stderr ~= "" and res.stderr)
      or (res.stdout and res.stdout ~= "" and res.stdout)
      or ("exit code " .. tostring(res.code))
    return nil, msg:gsub("%s+$", "")
  end
  return res.stdout or "", nil
end

local function download_file(url, dest_path, is_windows)
  if url:match("^file://") then
    local src = url:sub(8)
    local ok, err = uv.fs_copyfile(src, dest_path)
    if not ok then
      return false, "failed to copy local file " .. src .. ": " .. tostring(err)
    end
    return true, nil
  end

  if vim.fn.executable("curl") == 1 then
    local _, err = run_cmd({ "curl", "-fsSL", "--retry", "2", "-o", dest_path, url })
    if err then
      return false, "curl failed for " .. url .. ": " .. err
    end
    return true, nil
  end

  if is_windows and (vim.fn.executable("pwsh") == 1 or vim.fn.executable("powershell") == 1) then
    local ps = vim.fn.executable("pwsh") == 1 and "pwsh" or "powershell"
    local script = string.format(
      "Invoke-WebRequest -UseBasicParsing -Uri '%s' -OutFile '%s'",
      url:gsub("'", "''"),
      dest_path:gsub("'", "''")
    )
    local _, err = run_cmd({ ps, "-NoProfile", "-Command", script })
    if err then
      return false, ps .. " download failed for " .. url .. ": " .. err
    end
    return true, nil
  end

  return false, "curl is required to download prebuilt libdiffbandit_ffi binaries"
end

function M.sha256_file(path, is_windows)
  if vim.fn.executable("sha256sum") == 1 then
    local out, err = run_cmd({ "sha256sum", path })
    if not out then
      return nil, "sha256sum failed: " .. tostring(err)
    end
    local digest = out:match("^%s*([0-9a-fA-F]+)")
    if digest and #digest == 64 then
      return digest:lower(), nil
    end
  elseif vim.fn.executable("shasum") == 1 then
    local out, err = run_cmd({ "shasum", "-a", "256", path })
    if not out then
      return nil, "shasum failed: " .. tostring(err)
    end
    local digest = out:match("^%s*([0-9a-fA-F]+)")
    if digest and #digest == 64 then
      return digest:lower(), nil
    end
  elseif is_windows and (vim.fn.executable("pwsh") == 1 or vim.fn.executable("powershell") == 1) then
    local ps = vim.fn.executable("pwsh") == 1 and "pwsh" or "powershell"
    local script = string.format("(Get-FileHash -Algorithm SHA256 -Path '%s').Hash", path:gsub("'", "''"))
    local out, err = run_cmd({ ps, "-NoProfile", "-Command", script })
    if not out then
      return nil, "Get-FileHash failed: " .. tostring(err)
    end
    local digest = out:match("([0-9a-fA-F]+)")
    if digest and #digest == 64 then
      return digest:lower(), nil
    end
  end
  return nil, "no SHA-256 verification tool found (sha256sum, shasum, or PowerShell)"
end

local function extract_archive(archive_path, out_dir, archive_ext, is_windows)
  vim.fn.mkdir(out_dir, "p")
  if archive_ext == "tar.gz" then
    if vim.fn.executable("tar") ~= 1 then
      return false, "tar is required to extract " .. archive_path
    end
    local _, err = run_cmd({ "tar", "-xzf", archive_path, "-C", out_dir })
    if err then
      return false, "tar extraction failed: " .. err
    end
    return true, nil
  elseif archive_ext == "zip" then
    if is_windows and (vim.fn.executable("pwsh") == 1 or vim.fn.executable("powershell") == 1) then
      local ps = vim.fn.executable("pwsh") == 1 and "pwsh" or "powershell"
      local script = string.format(
        "Expand-Archive -Force -Path '%s' -DestinationPath '%s'",
        archive_path:gsub("'", "''"),
        out_dir:gsub("'", "''")
      )
      local _, err = run_cmd({ ps, "-NoProfile", "-Command", script })
      if err then
        return false, "Expand-Archive failed: " .. err
      end
      return true, nil
    elseif vim.fn.executable("unzip") == 1 then
      local _, err = run_cmd({ "unzip", "-oq", archive_path, "-d", out_dir })
      if err then
        return false, "unzip failed: " .. err
      end
      return true, nil
    end
    return false, "no unzip tool available to extract " .. archive_path
  end
  return false, "unsupported archive format: " .. tostring(archive_ext)
end

local function verify_library_abi(lib_path)
  local ok_ffi, ffi = pcall(require, "ffi")
  if not ok_ffi then
    return false, "LuaJIT FFI is unavailable in this Neovim build"
  end
  pcall(ffi.cdef, "uint32_t db_abi_version(void);")
  local ok_load, lib = pcall(ffi.load, lib_path)
  if not ok_load or not lib then
    return false, "failed to load native library " .. lib_path .. ": " .. tostring(lib)
  end
  local ok_abi, abi = pcall(function()
    return tonumber(lib.db_abi_version())
  end)
  if not ok_abi or not abi or abi < M.MIN_ABI_VERSION or abi > M.ABI_VERSION then
    return false, string.format(
      "native library ABI mismatch: expected v%d..v%d, got %s",
      M.MIN_ABI_VERSION,
      M.ABI_VERSION,
      tostring(abi)
    )
  end
  return true, nil
end

local function read_text(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  local data = stat and uv.fs_read(fd, stat.size, 0) or nil
  uv.fs_close(fd)
  return data
end

local function write_text(path, content)
  local fd = uv.fs_open(path, "w", 420) -- 0644
  if not fd then
    return false
  end
  uv.fs_write(fd, content, 0)
  uv.fs_close(fd)
  return true
end

local function read_installed_version(dest_dir)
  local txt = read_text(dest_dir .. "/.version")
  if not txt then
    return nil
  end
  local v = txt:gsub("%s+", "")
  return v ~= "" and v or nil
end

local function sweep_stale_backups(dir)
  local handle = uv.fs_scandir(dir)
  if not handle then
    return
  end
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:find("%.old%.", 1) then
      pcall(uv.fs_unlink, dir .. "/" .. name)
    end
  end
end

local function install_file_atomic(src_path, dest_path)
  local dir = vim.fn.fnamemodify(dest_path, ":h")
  sweep_stale_backups(dir)
  local tmp_dest = dest_path .. ".tmp." .. tostring(vim.fn.getpid())
  local ok_cp, cp_err = uv.fs_copyfile(src_path, tmp_dest)
  if not ok_cp then
    return false, "failed to copy library to " .. dest_path .. ": " .. tostring(cp_err)
  end
  local ok_mv, mv_err = uv.fs_rename(tmp_dest, dest_path)
  if not ok_mv and uv.fs_stat(dest_path) then
    -- On Windows, a loaded DLL cannot be overwritten in-place, but it can be
    -- renamed aside within the same directory so the new binary takes its name.
    local backup = dest_path .. ".old." .. tostring(vim.fn.getpid())
    if uv.fs_rename(dest_path, backup) then
      ok_mv, mv_err = uv.fs_rename(tmp_dest, dest_path)
    end
  end
  if not ok_mv then
    uv.fs_unlink(tmp_dest)
    return false, "failed to move library into " .. dest_path .. ": " .. tostring(mv_err)
  end
  return true, nil
end

local function find_source_dir(explicit)
  if type(explicit) == "string" and explicit ~= "" then
    if vim.fn.filereadable(explicit .. "/Cargo.toml") == 1 then
      return explicit
    end
    return nil, "no Cargo.toml found in " .. explicit
  end
  local root = plugin_root()
  if root then
    local sibling = vim.fn.fnamemodify(root .. "/../diffbandit", ":p")
    sibling = sibling:gsub("/+$", "")
    if vim.fn.filereadable(sibling .. "/Cargo.toml") == 1 then
      return sibling
    end
  end
  return nil, "local diffbandit source checkout not found (pass opts.source_dir = '/path/to/diffbandit')"
end

--- Build `libdiffbandit_ffi` from a local/sibling `diffbandit` Cargo workspace
--- and install it into `dest_dir`.
function M.install_from_source(opts)
  opts = opts or {}
  if vim.fn.executable("cargo") ~= 1 then
    return nil, "cargo is not installed; install Rust or omit --source to download a prebuilt binary"
  end
  local src_dir, src_err = find_source_dir(opts.source_dir)
  if not src_dir then
    return nil, src_err
  end
  local target_info = opts.target_info
  if not target_info then
    local uname = uv.os_uname and uv.os_uname() or {}
    local os_name = normalize_os_name(uname.sysname)
    local lib_name = os_name == "darwin" and "libdiffbandit_ffi.dylib"
      or (os_name == "windows" and "diffbandit_ffi.dll" or "libdiffbandit_ffi.so")
    target_info = { lib_name = lib_name, target = os_name .. "-source" }
  end

  local _, build_err = run_cmd({ "cargo", "build", "--release", "-p", "diffbandit-ffi" }, { cwd = src_dir })
  if build_err then
    return nil, "cargo build --release -p diffbandit-ffi failed: " .. build_err
  end

  local built_lib = src_dir .. "/target/release/" .. target_info.lib_name
  if not uv.fs_stat(built_lib) then
    return nil, "expected built library not found at " .. built_lib
  end

  if opts.verify_abi ~= false then
    local ok_abi, abi_err = verify_library_abi(built_lib)
    if not ok_abi then
      return nil, abi_err
    end
  end

  local dest_dir = opts.dest_dir or M.default_dest_dir()
  vim.fn.mkdir(dest_dir, "p")
  local dest_lib = dest_dir .. "/" .. target_info.lib_name
  local ok_mv, mv_err = install_file_atomic(built_lib, dest_lib)
  if not ok_mv then
    return nil, mv_err
  end
  write_text(dest_dir .. "/.version", "source\n")

  local native = require("diffbandit.native")
  native.reset()
  return {
    path = dest_lib,
    version = "source",
    target = target_info.target,
    source = "cargo",
    skipped = false,
  }, nil
end

--- Download, verify (SHA-256 + ABI v2..v3), and install prebuilt `libdiffbandit_ffi`.
---
--- `opts`:
---   version         string?  release tag (default `M.DEFAULT_VERSION`, e.g. `"v0.2.0"`)
---   repo            string?  GitHub repo `"owner/name"` (default `"CoreyKaylor/diffbandit"`)
---   base_url        string?  override download base URL (useful for mirrors/tests)
---   dest_dir        string?  destination directory (default `<plugin_root>/lib` or `stdpath("data")/diffbandit/lib`)
---   force           boolean? re-download even if `version` is already installed
---   from_source     boolean? build from local/sibling `diffbandit` repo via `cargo`
---   source_dir      string?  path to local `diffbandit` repo when `from_source = true`
---   verify_checksum boolean? verify against `SHA256SUMS.txt` (default `true`)
---   verify_abi      boolean? load and check `db_abi_version()` in `v2..v3` before installing (default `true`)
---   download_fn     function? custom `function(url, dest_path) -> ok, err` (for tests)
---
--- Returns `result_table, nil` on success or `nil, err_message` on failure.
function M.install(opts)
  opts = opts or {}
  if opts.from_source then
    return M.install_from_source(opts)
  end

  local target_info, target_err = opts.target_info or M.detect_target()
  if not target_info then
    return nil, target_err
  end

  local urls = M.release_urls(target_info, opts)
  local dest_dir = opts.dest_dir or M.default_dest_dir()
  local dest_lib = dest_dir .. "/" .. target_info.lib_name

  -- Idempotent fast path: skip download if requested version is already installed and valid.
  if not opts.force and uv.fs_stat(dest_lib) and read_installed_version(dest_dir) == urls.version then
    local ok_existing = opts.verify_abi == false or verify_library_abi(dest_lib)
    if ok_existing then
      local native = require("diffbandit.native")
      native.reset()
      return {
        path = dest_lib,
        version = urls.version,
        target = target_info.target,
        source = "prebuilt",
        skipped = true,
      }, nil
    end
  end

  local tmp_dir = vim.fn.tempname()
  vim.fn.mkdir(tmp_dir, "p")

  local function finish(res, err)
    pcall(vim.fn.delete, tmp_dir, "rf")
    return res, err
  end

  local is_windows = target_info.os == "windows"
  local downloader = opts.download_fn or function(url, out_path)
    return download_file(url, out_path, is_windows)
  end

  local archive_path = tmp_dir .. "/" .. urls.archive_name
  local ok_dl, dl_err = downloader(urls.archive_url, archive_path)
  if not ok_dl then
    return finish(nil, dl_err or ("failed to download " .. urls.archive_url))
  end

  if opts.verify_checksum ~= false then
    local sums_path = tmp_dir .. "/SHA256SUMS.txt"
    local ok_sums, sums_err = downloader(urls.checksums_url, sums_path)
    if not ok_sums then
      return finish(nil, sums_err or ("failed to download " .. urls.checksums_url))
    end
    local sums_text = read_text(sums_path)
    local expected = M.parse_checksum(sums_text, urls.archive_name)
    if not expected then
      return finish(nil, "checksum entry missing in SHA256SUMS.txt for " .. urls.archive_name)
    end
    local actual, hash_err = M.sha256_file(archive_path, is_windows)
    if not actual then
      return finish(nil, hash_err)
    end
    if actual ~= expected then
      return finish(
        nil,
        string.format(
          "SHA-256 mismatch for %s: expected %s, got %s",
          urls.archive_name,
          expected,
          actual
        )
      )
    end
  end

  local extract_dir = tmp_dir .. "/extracted"
  local ok_ex, ex_err = extract_archive(archive_path, extract_dir, target_info.archive_ext, is_windows)
  if not ok_ex then
    return finish(nil, ex_err)
  end

  local extracted_lib = extract_dir .. "/" .. target_info.lib_name
  if not uv.fs_stat(extracted_lib) then
    return finish(nil, "extracted archive did not contain " .. target_info.lib_name)
  end

  if opts.verify_abi ~= false then
    local ok_abi, abi_err = verify_library_abi(extracted_lib)
    if not ok_abi then
      return finish(nil, abi_err)
    end
  end

  vim.fn.mkdir(dest_dir, "p")
  local ok_mv, mv_err = install_file_atomic(extracted_lib, dest_lib)
  if not ok_mv then
    return finish(nil, mv_err)
  end

  local extracted_header = extract_dir .. "/diffbandit.h"
  if uv.fs_stat(extracted_header) then
    pcall(uv.fs_copyfile, extracted_header, dest_dir .. "/diffbandit.h")
  end
  write_text(dest_dir .. "/.version", urls.version .. "\n")

  local native = require("diffbandit.native")
  native.reset()
  return finish({
    path = dest_lib,
    version = urls.version,
    target = target_info.target,
    source = "prebuilt",
    skipped = false,
  }, nil)
end

--- Remove any managed `libdiffbandit_ffi` installed in `dest_dir` (or both default
--- managed locations when `dest_dir` is omitted) and reset the native loader so
--- DiffBandit immediately falls back to pure Lua.
function M.uninstall(opts)
  opts = opts or {}
  local target_info = M.detect_target()
  local lib_names = target_info and { target_info.lib_name }
    or { "libdiffbandit_ffi.so", "libdiffbandit_ffi.dylib", "diffbandit_ffi.dll" }

  local dirs = {}
  if opts.dest_dir then
    dirs[1] = opts.dest_dir
  else
    local pdir = M.plugin_lib_dir()
    if pdir then
      dirs[#dirs + 1] = pdir
    end
    dirs[#dirs + 1] = M.data_lib_dir()
  end

  local removed = {}
  for _, dir in ipairs(dirs) do
    sweep_stale_backups(dir)
    for _, name in ipairs(lib_names) do
      local p = dir .. "/" .. name
      if uv.fs_stat(p) then
        local ok_rm = uv.fs_unlink(p)
        if not ok_rm then
          -- On Windows, a DLL loaded in the current process cannot be unlinked
          -- directly; rename it aside so future Neovim sessions will not load it.
          local backup = p .. ".old." .. tostring(vim.fn.getpid())
          ok_rm = uv.fs_rename(p, backup) ~= nil
        end
        if ok_rm then
          removed[#removed + 1] = p
        end
      end
    end
    for _, extra in ipairs({ "diffbandit.h", ".version" }) do
      local p = dir .. "/" .. extra
      if uv.fs_stat(p) then
        uv.fs_unlink(p)
      end
    end
  end

  local native = require("diffbandit.native")
  native.reset()
  return removed
end

return M
