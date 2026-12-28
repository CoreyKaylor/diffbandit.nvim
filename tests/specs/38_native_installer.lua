-- Prebuilt native FFI installer: target detection, URL/checksum logic,
-- SHA-256 verification, atomic install, idempotent skip, and uninstall.
do
  local installer = require("diffbandit.native_install")
  local native = require("diffbandit.native")
  local uv = vim.uv or vim.loop

  -- 1. Target triple detection across all supported release platforms.
  local t_lx = assert(installer.detect_target("Linux", "x86_64"))
  assert_eq(t_lx.target, "x86_64-unknown-linux-gnu", "linux x86_64 target")
  assert_eq(t_lx.lib_name, "libdiffbandit_ffi.so", "linux lib name")
  assert_eq(t_lx.archive_ext, "tar.gz", "linux archive ext")

  local t_la = assert(installer.detect_target("Linux", "aarch64"))
  assert_eq(t_la.target, "aarch64-unknown-linux-gnu", "linux aarch64 target")

  local t_ma = assert(installer.detect_target("Darwin", "arm64"))
  assert_eq(t_ma.target, "aarch64-apple-darwin", "macos arm64 target")
  assert_eq(t_ma.lib_name, "libdiffbandit_ffi.dylib", "macos lib name")

  local t_mx = assert(installer.detect_target("Darwin", "x86_64"))
  assert_eq(t_mx.target, "x86_64-apple-darwin", "macos x86_64 target")

  local t_win = assert(installer.detect_target("Windows_NT", "AMD64"))
  assert_eq(t_win.target, "x86_64-pc-windows-msvc", "windows x86_64 target")
  assert_eq(t_win.lib_name, "diffbandit_ffi.dll", "windows dll name")
  assert_eq(t_win.archive_ext, "zip", "windows archive ext")

  local t_bad, t_err = installer.detect_target("FreeBSD", "riscv64")
  assert_eq(t_bad, nil, "unsupported platform returns nil")
  assert(type(t_err) == "string" and t_err:find("freebsd/riscv64", 1, true), "clear unsupported error")

  -- 2. Release URL formatting matches .github/workflows/release.yml naming.
  local urls = installer.release_urls(t_lx, { version = "v0.1.0" })
  assert_eq(
    urls.archive_name,
    "libdiffbandit_ffi-v0.1.0-x86_64-unknown-linux-gnu.tar.gz",
    "archive filename"
  )
  assert_eq(
    urls.archive_url,
    "https://github.com/CoreyKaylor/diffbandit/releases/download/v0.1.0/libdiffbandit_ffi-v0.1.0-x86_64-unknown-linux-gnu.tar.gz",
    "GitHub release archive URL"
  )
  assert_eq(
    urls.checksums_url,
    "https://github.com/CoreyKaylor/diffbandit/releases/download/v0.1.0/SHA256SUMS.txt",
    "GitHub release checksums URL"
  )

  -- 3. SHA256SUMS.txt parsing.
  local h1 = string.rep("a", 64)
  local h2 = string.rep("B", 64)
  local sums = table.concat({
    h1 .. "  libdiffbandit_ffi-v0.1.0-x86_64-unknown-linux-gnu.tar.gz",
    h2 .. " *./libdiffbandit_ffi-v0.1.0-aarch64-apple-darwin.tar.gz",
    "short  broken.tar.gz",
  }, "\n")
  assert_eq(
    installer.parse_checksum(sums, "libdiffbandit_ffi-v0.1.0-x86_64-unknown-linux-gnu.tar.gz"),
    h1,
    "parses standard sha256sum line"
  )
  assert_eq(
    installer.parse_checksum(sums, "libdiffbandit_ffi-v0.1.0-aarch64-apple-darwin.tar.gz"),
    h2:lower(),
    "parses binary/dot-slash sha256sum line and lowercases"
  )
  assert_eq(installer.parse_checksum(sums, "missing.tar.gz"), nil, "missing entry returns nil")
  assert_eq(installer.parse_checksum(sums, "broken.tar.gz"), nil, "invalid digest length rejected")

  -- 4. Offline end-to-end archive install, checksum enforcement, idempotent skip & uninstall.
  local host_target = installer.detect_target()
  if host_target and host_target.archive_ext == "tar.gz" and vim.fn.executable("tar") == 1 then
    local work = vim.fn.tempname()
    local stage = work .. "/stage"
    local server_dir = work .. "/release"
    local dest_dir = work .. "/dest"
    vim.fn.mkdir(stage, "p")
    vim.fn.mkdir(server_dir, "p")

    -- Use a real libdiffbandit_ffi if already present on this machine so we also test ABI v2 check.
    local real_lib = native.path()
    local test_abi = real_lib ~= nil and uv.fs_stat(real_lib) ~= nil
    if test_abi then
      assert(uv.fs_copyfile(real_lib, stage .. "/" .. host_target.lib_name))
    else
      vim.fn.writefile({ "stub-lib" }, stage .. "/" .. host_target.lib_name)
    end
    vim.fn.writefile({ "/* test header */" }, stage .. "/diffbandit.h")

    local ver = "v0.1.0-test"
    local archive_name = string.format("libdiffbandit_ffi-%s-%s.tar.gz", ver, host_target.target)
    local archive_path = server_dir .. "/" .. archive_name
    local tar_res = vim.system({ "tar", "-C", stage, "-czf", archive_path, "." }, { text = true }):wait()
    assert_eq(tar_res.code, 0, "create local test archive")

    local digest = assert(installer.sha256_file(archive_path, false))
    assert_eq(#digest, 64, "computed 64-char sha256 digest")

    -- 4a. Mismatched SHA-256 must fail before installing anything.
    vim.fn.writefile({ string.rep("0", 64) .. "  " .. archive_name }, server_dir .. "/SHA256SUMS.txt")
    local bad_res, bad_err = installer.install({
      version = ver,
      base_url = "file://" .. server_dir,
      dest_dir = dest_dir,
      verify_abi = test_abi,
    })
    assert_eq(bad_res, nil, "bad checksum must fail")
    assert(type(bad_err) == "string" and bad_err:find("SHA-256 mismatch", 1, true), "mismatch error reported")
    assert_eq(uv.fs_stat(dest_dir .. "/" .. host_target.lib_name), nil, "nothing installed on checksum mismatch")

    -- 4b. Valid SHA-256 installs cleanly and writes .version + diffbandit.h.
    vim.fn.writefile({ digest .. "  " .. archive_name }, server_dir .. "/SHA256SUMS.txt")
    local dl_count = 0
    local function counting_download(url, out_path)
      dl_count = dl_count + 1
      local src = url:gsub("^file://", "")
      local ok, err = uv.fs_copyfile(src, out_path)
      return ok and true or false, err
    end

    local ok_res, ok_err = installer.install({
      version = ver,
      base_url = "file://" .. server_dir,
      dest_dir = dest_dir,
      verify_abi = test_abi,
      download_fn = counting_download,
    })
    assert(ok_res, "valid install succeeds: " .. tostring(ok_err))
    assert_eq(ok_res.skipped, false, "first install downloads archive")
    assert_eq(ok_res.version, ver, "records installed version")
    assert_eq(dl_count, 2, "downloaded archive + SHA256SUMS.txt")
    assert(uv.fs_stat(dest_dir .. "/" .. host_target.lib_name) ~= nil, "shared lib installed")
    assert(uv.fs_stat(dest_dir .. "/diffbandit.h") ~= nil, "header copied")

    -- 4c. Second install of same version is idempotent and makes zero downloads.
    local skip_res, skip_err = installer.install({
      version = ver,
      base_url = "file://" .. server_dir,
      dest_dir = dest_dir,
      verify_abi = test_abi,
      download_fn = counting_download,
    })
    assert(skip_res, "idempotent install succeeds: " .. tostring(skip_err))
    assert_eq(skip_res.skipped, true, "second install skips re-download")
    assert_eq(dl_count, 2, "zero extra downloads on idempotent run")

    -- 4d. `force = true` re-downloads cleanly.
    local force_res, force_err = installer.install({
      version = ver,
      base_url = "file://" .. server_dir,
      dest_dir = dest_dir,
      verify_abi = test_abi,
      force = true,
      download_fn = counting_download,
    })
    assert(force_res, "forced reinstall succeeds: " .. tostring(force_err))
    assert_eq(force_res.skipped, false, "force reinstall runs download")
    assert_eq(dl_count, 4, "force downloaded archive + checksums again")

    -- 4e. Uninstall removes managed library, header, and .version marker.
    local removed = installer.uninstall({ dest_dir = dest_dir })
    assert_eq(#removed, 1, "uninstall removed installed library")
    assert_eq(uv.fs_stat(dest_dir .. "/" .. host_target.lib_name), nil, "library deleted")
    assert_eq(uv.fs_stat(dest_dir .. "/.version"), nil, "version marker deleted")

    vim.fn.delete(work, "rf")
  end

  -- 5. User commands and status API are wired cleanly.
  if vim.fn.exists(":DiffBanditInstallNative") ~= 2 then
    dofile(root .. "/plugin/diffbandit.lua")
  end
  assert_eq(vim.fn.exists(":DiffBanditInstallNative"), 2, ":DiffBanditInstallNative command exists")
  assert_eq(vim.fn.exists(":DiffBanditNativeStatus"), 2, ":DiffBanditNativeStatus command exists")

  local st = native.status()
  assert(st.backend == "rust" or st.backend == "lua", "status backend is rust or lua")
  assert(st.abi_version >= 2 and st.abi_version <= 4, "status reports ABI v2..v4")
  assert_eq(st.default_version, installer.DEFAULT_VERSION, "status reports pinned default version")
end
