-- Structured Data & Lockfile Diff (pure LuaJIT + Rust ABI v4 parity,
-- auto-Smart lockfiles, opt-in x toggle for JSON/JSONC/TOML/YAML/CSV/TSV,
-- malformed fallback, and Session integration).
do
  local structured = require("diffbandit.structured")
  local native = require("diffbandit.native")
  local diffbandit = require("diffbandit")

  -- ------------------------------------------------------------------
  -- 1. Format detection & default Smart policy
  -- ------------------------------------------------------------------
  do
    for _, name in ipairs({ "Cargo.lock", "uv.lock", "poetry.lock", "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "go.sum" }) do
      local default_smart, fmt = structured.default_smart_for("sub/" .. name, {})
      assert(fmt ~= nil, "lockfile detected: " .. name)
      assert_eq(default_smart, true, "lockfile defaults to Smart View: " .. name)
    end
    for _, name in ipairs({ "package.json", "tsconfig.jsonc", "Cargo.toml", "ci.yml", "data.csv", "metrics.tsv" }) do
      local default_smart, fmt = structured.default_smart_for(name, {})
      assert(fmt ~= nil, "data format detected: " .. name)
      assert_eq(default_smart, false, "data format defaults to raw editable diff: " .. name)
    end
    assert_eq(structured.detect_format("src/main.rs"), nil, "source code not structured")
  end

  -- ------------------------------------------------------------------
  -- 2. Lockfile Dependency Delta Views (all 7 formats)
  -- ------------------------------------------------------------------
  do
    local cl_l = table.concat({
      '[[package]]', 'name = "serde"', 'version = "1.0.215"', 'checksum = "aaa"',
      '[[package]]', 'name = "syn"', 'version = "1.0.109"', 'checksum = "bbb"',
      '[[package]]', 'name = "suspect"', 'version = "0.5.0"', 'checksum = "old"',
      '[[package]]', 'name = "oldpkg"', 'version = "0.1.0"',
    }, "\n")
    local cl_r = table.concat({
      '[[package]]', 'name = "serde"', 'version = "1.0.219"', 'checksum = "aaa2"',
      '[[package]]', 'name = "syn"', 'version = "2.0.90"', 'checksum = "bbb2"',
      '[[package]]', 'name = "suspect"', 'version = "0.5.0"', 'checksum = "new"',
      '[[package]]', 'name = "resvg"', 'version = "0.45.0"',
    }, "\n")
    local p = assert(structured.project("Cargo.lock", cl_l, cl_r, {}))
    assert(p.right_text:find("[MAJOR]", 1, true), "MAJOR upgrade tagged")
    assert(p.right_text:find("[patch]", 1, true), "patch upgrade tagged")
    assert(p.right_text:find("[+new]", 1, true), "new package tagged")
    assert(p.right_text:find("hash/source changed", 1, true), "checksum-only change flagged")
    assert(p.left_text:find("oldpkg", 1, true), "removed package shown on left")

    local npm_l = '{"lockfileVersion":3,"packages":{"":{"name":"app"},"node_modules/chalk":{"version":"4.1.0"}}}'
    local npm_r = '{"lockfileVersion":3,"packages":{"":{"name":"app"},"node_modules/chalk":{"version":"5.3.0"}}}'
    local np = assert(structured.project("package-lock.json", npm_l, npm_r, {}))
    assert(np.right_text:find("[MAJOR]", 1, true), "package-lock major upgrade")

    local pnpm_l = "packages:\n  /zod@3.22.0:\n    integrity: sha512-aaa\n"
    local pnpm_r = "packages:\n  /zod@3.23.8:\n    integrity: sha512-bbb\n"
    local pp = assert(structured.project("pnpm-lock.yaml", pnpm_l, pnpm_r, {}))
    assert(pp.right_text:find("[minor]", 1, true), "pnpm-lock minor upgrade")

    local yarn_l = 'lodash@^4.17.20:\n  version "4.17.20"\n'
    local yarn_r = 'lodash@^4.17.21:\n  version "4.17.21"\n'
    local yp = assert(structured.project("yarn.lock", yarn_l, yarn_r, {}))
    assert(yp.right_text:find("[patch]", 1, true), "yarn.lock patch upgrade")

    local go_l = "github.com/pkg/errors v0.9.0 h1:aaa\ngithub.com/pkg/errors v0.9.0/go.mod h1:mmm\n"
    local go_r = "github.com/pkg/errors v0.9.1 h1:bbb\ngithub.com/pkg/errors v0.9.1/go.mod h1:mmm\n"
    local gp = assert(structured.project("go.sum", go_l, go_r, {}))
    assert(gp.right_text:find("[patch]", 1, true), "go.sum patch upgrade")
  end

  -- ------------------------------------------------------------------
  -- 3. JSON/JSONC, TOML, YAML, CSV + malformed graceful fallback
  -- ------------------------------------------------------------------
  do
    local jl = '{"z": 1, "a": "42", "m": true}'
    local jr = '{"a": 42, "m": true, "z": 1}'
    local jp = assert(structured.project("config.json", jl, jr, {}))
    assert(jp.reordered_hidden >= 1, "reordered keys counted")
    assert(jp.left_text:find("/* string */", 1, true), "left type mismatch annotated")
    assert(jp.right_text:find("/* number */", 1, true), "right type mismatch annotated")
    assert_eq(structured.project("broken.json", "{invalid", "{}", {}), nil, "malformed json bails cleanly")

    local jsonc_l = '// comment\n{"b": 1, "a": 2,}\n'
    local jsonc_r = '/* block */\n{"a": 2, "b": 3,}\n'
    local jcp = assert(structured.project("settings.jsonc", jsonc_l, jsonc_r, {}))
    assert(jcp.right_text:find('"b": 3', 1, true), "jsonc parsed with comments and trailing comma")

    local tl = "[b]\ny = 2\n[a]\nx = 1\n"
    local tr = "[a]\nx = 9\n[b]\ny = 2\n"
    local tp = assert(structured.project("config.toml", tl, tr, {}))
    assert(tp.reordered_hidden >= 1, "toml reordered sections hidden")

    local yl = "b: 2\na: 1\n"
    local yr = "a: 1\nb: 3\n"
    local yp = assert(structured.project("workflow.yml", yl, yr, {}))
    assert(yp.reordered_hidden >= 1, "yaml reordered keys hidden")
    assert_eq(structured.project("anchors.yml", "a: &ref\n  x: 1\n", "a: 1\n", {}), nil, "exotic YAML anchor falls back safely")

    local cl = "id,name,val\n1,alpha,100\n"
    local cr = "id,name,val,extra\n1,alpha,120,ok\n"
    local cp = assert(structured.project("metrics.csv", cl, cr, {}))
    assert(cp.left_text:find("+col:extra", 1, true), "csv schema header shows added col")
    assert(cp.right_text:find("│", 1, true), "csv aligned column separator")
  end

  -- ------------------------------------------------------------------
  -- 4. Headless Session: Cargo.lock auto-Smart + x toggle; JSON raw + x Smart
  -- ------------------------------------------------------------------
  do
    local tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p")
    local lock_l = tmp .. "/old/Cargo.lock"
    local lock_r = tmp .. "/new/Cargo.lock"
    vim.fn.mkdir(tmp .. "/old", "p")
    vim.fn.mkdir(tmp .. "/new", "p")
    vim.fn.writefile({ '[[package]]', 'name = "tokio"', 'version = "1.40.0"' }, lock_l)
    vim.fn.writefile({ '[[package]]', 'name = "tokio"', 'version = "1.44.2"' }, lock_r)

    local s_lock = diffbandit.diff_files(lock_l, lock_r)
    assert(s_lock, "Cargo.lock session opened")
    assert_eq(s_lock.structured_active, true, "Cargo.lock defaults to Smart View")
    assert(s_lock.structured_summary and s_lock.structured_summary:find("↑1", 1, true), "Cargo.lock summary shows ↑1")
    -- Toggle x -> raw
    assert_eq(s_lock:toggle_structured_view(), false, "x toggles Cargo.lock to raw diff")
    assert_eq(s_lock.structured_active, false, "Cargo.lock now raw")
    -- Toggle x -> Smart again
    assert_eq(s_lock:toggle_structured_view(), true, "x toggles Cargo.lock back to Smart View")
    s_lock:close()

    local json_l = tmp .. "/old/config.json"
    local json_r = tmp .. "/new/config.json"
    vim.fn.writefile({ '{"z": 1, "a": 2}' }, json_l)
    vim.fn.writefile({ '{"a": 2, "z": 9}' }, json_r)

    local s_json = diffbandit.diff_files(json_l, json_r)
    assert(s_json, "config.json session opened")
    assert_eq(s_json.structured_available, true, "config.json structured available")
    assert_eq(s_json.structured_active, false, "config.json defaults to raw editable diff")
    assert_eq(s_json:toggle_structured_view(), true, "x switches config.json to Smart View")
    assert_eq(s_json.structured_active, true, "config.json now in Smart View")
    assert_eq(s_json:toggle_structured_view(), false, "x switches config.json back to raw editable diff")
    s_json:close()

    local st = native.status()
    if st.available and st.abi_version >= 4 then
      assert_eq(st.structured_native, true, "status reports structured_native on ABI v4")
    end

    vim.fn.delete(tmp, "rf")
  end
end
