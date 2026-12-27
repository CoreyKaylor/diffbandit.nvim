-- Visual Image Diffing (Kitty Graphics): format/header parsing, built-in
-- PNG/BMP decoder, YIQ perceptual pixel diff + Image Hunk clustering, 5-mode
-- viewport compositor, LRU cache, Session + Kitty sink integration, non-Kitty
-- Hex fallback, and 3-way binary image merge conflict picker.
do
  local diffbandit = require("diffbandit")
  local config_mod = require("diffbandit.config")
  local detect = require("diffbandit.kitty.detect")
  local format = require("diffbandit.image.format")
  local png = require("diffbandit.image.png")
  local diff_mod = require("diffbandit.image.diff")
  local compose = require("diffbandit.image.compose")
  local cache = require("diffbandit.image.cache")
  local Merge = require("diffbandit.merge")

  local saved_tmux_env = vim.env.TMUX
  vim.env.TMUX = nil

  local sent = {}
  local function reset_kitty(mode)
    detect._reset()
    detect._set_env({
      has_ui_send = true,
      has_tty_ui = true,
      termguicolors = true,
      tmux = false,
    })
    sent = {}
    detect._set_sink(function(data)
      sent[#sent + 1] = data
    end)
    if mode then
      vim.g.diffbandit_connector_renderer = mode
    else
      vim.g.diffbandit_connector_renderer = nil
    end
  end

  local function count_sent(pattern)
    local n = 0
    for _, s in ipairs(sent) do
      if s:find(pattern, 1, true) then
        n = n + 1
      end
    end
    return n
  end

  local function make_solid_rgba(w, h, r, g, b, a)
    local px = string.char(r, g, b, a or 255)
    return string.rep(px, w * h)
  end

  local function make_patch_rgba(w, h, bg, patches)
    local rows = {}
    for y = 0, h - 1 do
      local row = {}
      for x = 0, w - 1 do
        local c = bg
        for _, p in ipairs(patches or {}) do
          if x >= p.x and x < p.x + p.w and y >= p.y and y < p.y + p.h then
            c = p.color
          end
        end
        row[#row + 1] = string.char(c[1], c[2], c[3], c[4] or 255)
      end
      rows[#rows + 1] = table.concat(row)
    end
    return table.concat(rows)
  end

  -- ------------------------------------------------------------------
  -- 1. Format & header sniffing
  -- ------------------------------------------------------------------
  do
    local defaults = config_mod.defaults()
    assert_eq(format.enabled(defaults), true, "image diff enabled by default")
    assert_eq(format.svg_mode(defaults), "auto", "svg defaults to visual auto")
    assert_eq(format.is_image_path("foo/bar.png", defaults), true, "png recognized")
    assert_eq(format.is_image_path("foo/logo.SVG", defaults), true, "svg recognized case-insensitively")
    assert_eq(format.is_image_path("foo/app.lua", defaults), false, "lua not image")

    local rgba = make_solid_rgba(12, 8, 255, 0, 0, 255)
    local png_bytes = png.encode_rgba_png(rgba, 12, 8)
    assert_eq(type(png_bytes), "string", "png encoder produced bytes")
    local meta = format.parse_header(png_bytes, "sample.png", #png_bytes)
    assert_eq(meta.format, "png", "parsed png format")
    assert_eq(meta.width, 12, "parsed png width")
    assert_eq(meta.height, 8, "parsed png height")
    assert_eq(meta.has_alpha, true, "parsed png alpha")

    local svg_text = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 360 240"><rect width="10" height="10"/></svg>'
    local svg_meta = format.parse_header(svg_text, "icon.svg", #svg_text)
    assert_eq(svg_meta.format, "svg", "parsed svg format")
    assert_eq(svg_meta.is_svg, true, "svg flag set")
    assert_eq(svg_meta.width, 360, "parsed svg viewBox width")
    assert_eq(svg_meta.height, 240, "parsed svg viewBox height")

    local gif_hdr = "GIF89a" .. string.char(64, 0, 32, 0)
    local gif_meta = format.parse_header(gif_hdr, "anim.gif", #gif_hdr)
    assert_eq(gif_meta.format, "gif", "parsed gif format")
    assert_eq(gif_meta.width, 64, "parsed gif width")
    assert_eq(gif_meta.height, 32, "parsed gif height")
  end

  -- ------------------------------------------------------------------
  -- 2. Built-in PNG decoder & downsampler
  -- ------------------------------------------------------------------
  do
    local raw = make_patch_rgba(16, 12, { 10, 20, 30, 255 }, {
      { x = 2, y = 3, w = 4, h = 3, color = { 200, 100, 50, 128 } },
    })
    local encoded = png.encode_rgba_png(raw, 16, 12)
    local img, err = png.decode_png(encoded)
    assert_eq(err, nil, "png decode succeeded")
    assert_eq(img.width, 16, "decoded width")
    assert_eq(img.height, 12, "decoded height")
    local r0, g0, b0, a0 = img:pixel_at(0, 0)
    assert_eq(r0, 10, "bg r")
    assert_eq(g0, 20, "bg g")
    assert_eq(b0, 30, "bg b")
    assert_eq(a0, 255, "bg a")
    local r1, g1, b1, a1 = img:pixel_at(3, 4)
    assert_eq(r1, 200, "patch r")
    assert_eq(g1, 100, "patch g")
    assert_eq(b1, 50, "patch b")
    assert_eq(a1, 128, "patch a")

    local small = png.downsample(img, 8)
    assert_eq(small.width, 8, "downsampled width clamped to max_dim")
    assert_eq(small.height, 6, "downsampled height preserves aspect")
    assert_eq(small.orig_width, 16, "orig_width preserved")
    assert_eq(small.orig_height, 12, "orig_height preserved")
  end

  -- ------------------------------------------------------------------
  -- 3. Perceptual Pixel Diff & Connected-Component Image Hunks
  -- ------------------------------------------------------------------
  do
    local base_raw = make_solid_rgba(64, 48, 30, 30, 46, 255)
    local base_img = png.from_rgba_string(base_raw, 64, 48)
    local same_img = png.from_rgba_string(base_raw, 64, 48)
    local d_same = diff_mod.analyze(base_img, same_img, { threshold = 0.05 })
    assert_eq(d_same.identical, true, "identical images report identical=true")
    assert_eq(d_same.changed_pixels, 0, "identical images have 0 changed pixels")
    assert_eq(#d_same.regions, 0, "identical images have 0 regions")

    -- Two distinct changed blocks separated by > cluster_radius_px
    local mod_raw = make_patch_rgba(64, 48, { 30, 30, 46, 255 }, {
      { x = 4, y = 4, w = 6, h = 6, color = { 244, 63, 148, 255 } },
      { x = 48, y = 32, w = 8, h = 8, color = { 166, 227, 161, 255 } },
    })
    local mod_img = png.from_rgba_string(mod_raw, 64, 48)
    local d_mod = diff_mod.analyze(base_img, mod_img, {
      threshold = 0.05,
      ignore_antialiasing = false,
      cluster_radius_px = 8,
    })
    assert_eq(d_mod.identical, false, "modified images are not identical")
    assert_eq(d_mod.changed_pixels, 36 + 64, "exact changed pixel count (6x6 + 8x8)")
    assert_eq(#d_mod.regions, 2, "two distinct visual diff regions (Image Hunks)")
    assert_eq(d_mod.regions[1].x, 4, "first region x")
    assert_eq(d_mod.regions[1].y, 4, "first region y")
    assert_eq(d_mod.regions[2].x, 48, "second region x")
    assert_eq(d_mod.regions[2].y, 32, "second region y")

    -- Dimension mismatch + single-sided (added)
    local big_img = png.from_rgba_string(make_solid_rgba(80, 60, 30, 30, 46, 255), 80, 60)
    local d_dim = diff_mod.analyze(base_img, big_img, { anchor = "top-left" })
    assert_eq(d_dim.size_mismatch, true, "dimension mismatch detected")
    assert_eq(d_dim.canvas_w, 80, "union width")
    assert_eq(d_dim.canvas_h, 60, "union height")

    local d_added = diff_mod.analyze(nil, base_img, {})
    assert_eq(d_added.changed_pixels, 64 * 48, "added image counts all pixels as changed")
  end

  -- ------------------------------------------------------------------
  -- 4. Viewport Compositor (all 5 modes + pixel goldens)
  -- ------------------------------------------------------------------
  do
    local red_img = png.from_rgba_string(make_solid_rgba(40, 40, 240, 20, 20, 255), 40, 40)
    local blue_img = png.from_rgba_string(make_solid_rgba(40, 40, 20, 20, 240, 255), 40, 40)
    local d = diff_mod.analyze(red_img, blue_img, { ignore_antialiasing = false })

    local function px_at(bytes, w, x, y)
      local o = (y * w + x) * 4 + 1
      return bytes:byte(o, o + 3)
    end

    -- Swipe curtain at 50%: left of center is red, right of center is blue
    local sw_bytes, sw_w, sw_h, sw_rects = compose.render_rgba(red_img, blue_img, d, {
      cols = 10, rows = 5, cell_w = 10, cell_h = 20,
      mode = "swipe", split_pos = 0.5, show_boxes = false,
    })
    assert_eq(sw_w, 100, "swipe viewport width")
    assert_eq(sw_h, 100, "swipe viewport height")
    assert_eq(#sw_bytes, 100 * 100 * 4, "swipe RGBA byte length")
    local sr = sw_rects.single
    local lr, _, lb = px_at(sw_bytes, sw_w, sr.x + 4, sr.y + 4)
    local rr, _, rb = px_at(sw_bytes, sw_w, sr.x + sr.w - 5, sr.y + 4)
    assert_eq(lr > 200 and lb < 50, true, "swipe left of curtain shows red (Before)")
    assert_eq(rb > 200 and rr < 50, true, "swipe right of curtain shows blue (After)")

    -- Onion Skin 50% blend & A/B Flicker
    local on_bytes, on_w, _, on_rects = compose.render_rgba(red_img, blue_img, d, {
      cols = 10, rows = 5, cell_w = 10, cell_h = 20,
      mode = "onion", onion_alpha = 0.5, flicker_side = 0, show_boxes = false,
    })
    local or_r, _, or_b = px_at(on_bytes, on_w, on_rects.single.x + 10, on_rects.single.y + 10)
    assert_eq(math.abs(or_r - 130) <= 2 and math.abs(or_b - 130) <= 2, true, "onion 50% blends red+blue equally")

    local fl_bytes, fl_w, _, fl_rects = compose.render_rgba(red_img, blue_img, d, {
      cols = 10, rows = 5, cell_w = 10, cell_h = 20,
      mode = "onion", onion_alpha = 0.5, flicker_side = 2, show_boxes = false,
    })
    local fr, _, fb = px_at(fl_bytes, fl_w, fl_rects.single.x + 10, fl_rects.single.y + 10)
    assert_eq(fb > 200 and fr < 50, true, "flicker_side=2 shows pure After (blue)")

    -- Side-by-Side, Pixel Diff (mask + heatmap), and Subtract Gain
    for _, mode_spec in ipairs({
      { mode = "side-by-side" },
      { mode = "diff", diff_style = "mask", show_boxes = true, active_region = 1 },
      { mode = "diff", diff_style = "heatmap" },
      { mode = "subtract", subtract_gain = 4 },
    }) do
      mode_spec.cols, mode_spec.rows, mode_spec.cell_w, mode_spec.cell_h = 10, 5, 10, 20
      local bytes, w, h = compose.render_rgba(red_img, blue_img, d, mode_spec)
      assert_eq(#bytes, w * h * 4, "mode " .. mode_spec.mode .. " produces valid RGBA")
    end
  end

  -- ------------------------------------------------------------------
  -- 5. LRU Cache eviction calls :free()
  -- ------------------------------------------------------------------
  do
    cache.clear()
    local freed = 0
    local cfg = config_mod.apply({ ui = { image = { cache_mb = 8 } } })
    for i = 1, 5 do
      cache.put_image("k" .. i, {
        width = 1000,
        height = 1000,
        byte_size = 4 * 1024 * 1024,
        free = function()
          freed = freed + 1
        end,
      }, cfg)
    end
    assert_eq(freed > 0, true, "LRU evicted older images and called :free()")
    cache.clear()
  end

  -- ------------------------------------------------------------------
  -- 6. Headless Session + Kitty Sink Integration + Non-Kitty Fallback
  -- ------------------------------------------------------------------
  do
    local tmpdir = vim.fn.tempname()
    vim.fn.mkdir(tmpdir, "p")
    local left_path = tmpdir .. "/left.png"
    local right_path = tmpdir .. "/right.png"
    local left_png = png.encode_rgba_png(make_solid_rgba(32, 32, 40, 60, 180, 255), 32, 32)
    local right_png = png.encode_rgba_png(make_patch_rgba(32, 32, { 40, 60, 180, 255 }, {
      { x = 4, y = 4, w = 8, h = 8, color = { 240, 80, 120, 255 } },
    }), 32, 32)
    local fl = io.open(left_path, "wb"); fl:write(left_png); fl:close()
    local fr = io.open(right_path, "wb"); fr:write(right_png); fr:close()

    -- A) Kitty enabled: activates visual image diff, transmits U=1 image, supports modes & x toggle
    reset_kitty("kitty")
    diffbandit.setup({ ui = { connector_renderer = "kitty", kitty = { transmission = "direct", compress = false } } })
    local session, err = diffbandit.files(left_path, right_path)
    assert_eq(err, nil, "files() opened PNG pair cleanly")
    assert_eq(session.image_diff ~= nil and session.image_diff.active, true, "visual image diff activated under Kitty")
    assert_eq(count_sent("a=T,U=1,f=32") >= 1, true, "transmitted Kitty U=1 image frame")

    -- Mode switching & Image Hunk stepping (]c)
    assert_eq(session:set_image_mode("swipe"), true, "switched to swipe curtain mode")
    assert_eq(session.image_diff.mode, "swipe", "mode updated to swipe")
    session:goto_next_chunk()
    assert_eq(session.image_diff.active_region, 1, "]c navigated to Image Hunk #1")

    -- Command dispatcher :DiffBandit image
    vim.cmd("DiffBandit image onion")
    assert_eq(session.image_diff.mode, "onion", ":DiffBandit image onion switched mode")

    -- Toggle x -> Hex view -> back to Visual
    assert_eq(session:toggle_image_diff(false), false, "toggled to Hex view")
    assert_eq(session.image_diff.active, false, "visual mode inactive in Hex view")
    assert_eq(session:toggle_image_diff(true), true, "toggled back to Visual view")
    assert_eq(session.image_diff.active, true, "visual mode re-activated")

    local deletes_before = count_sent("a=d,d=I")
    session:close()
    assert_eq(count_sent("a=d,d=I") > deletes_before, true, "closing session deletes Kitty image")

    -- A2) Stepping image -> text -> image via replace_sources cleans up and re-activates
    reset_kitty("kitty")
    diffbandit.setup({ ui = { connector_renderer = "kitty", kitty = { transmission = "direct", compress = false } } })
    local txt_left = tmpdir .. "/a.txt"
    local txt_right = tmpdir .. "/b.txt"
    local ftl = io.open(txt_left, "wb"); ftl:write("hello\nworld\n"); ftl:close()
    local ftr = io.open(txt_right, "wb"); ftr:write("hello\ndiffbandit\n"); ftr:close()
    local s_swap = diffbandit.files(left_path, right_path)
    assert_eq(s_swap.image_diff.active, true, "swap test starts in visual image mode")
    local src_mod = require("diffbandit.util.source")
    local cfg = config_mod.apply({ ui = { connector_renderer = "kitty" } })
    local tl = src_mod.from_file(txt_left, "a.txt", cfg)
    local tr = src_mod.from_file(txt_right, "b.txt", cfg)
    s_swap:replace_sources({ left = tl, right = tr })
    assert_eq(s_swap.image_diff.active, false, "switching to text file deactivates visual image mode")
    local il = src_mod.from_file(left_path, "left.png", cfg)
    local ir = src_mod.from_file(right_path, "right.png", cfg)
    s_swap:replace_sources({ left = il, right = ir })
    assert_eq(s_swap.image_diff.active, true, "switching back to PNG re-activates visual image mode")
    s_swap:close()

    -- A3) BMP decoder round-trip (24-bit uncompressed bottom-up BMP)
    local function make_bmp_24(w, h, r, g, b)
      local row_bytes = math.floor((w * 24 + 31) / 32) * 4
      local pad = string.rep("\0", row_bytes - w * 3)
      local pixel_data = string.rep(string.rep(string.char(b, g, r), w) .. pad, h)
      local file_size = 54 + #pixel_data
      local function le16(v) return string.char(v % 256, math.floor(v / 256) % 256) end
      local function le32(v)
        return string.char(v % 256, math.floor(v / 256) % 256, math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
      end
      return "BM" .. le32(file_size) .. le16(0) .. le16(0) .. le32(54)
        .. le32(40) .. le32(w) .. le32(h) .. le16(1) .. le16(24) .. le32(0)
        .. le32(#pixel_data) .. le32(2835) .. le32(2835) .. le32(0) .. le32(0)
        .. pixel_data
    end
    local bmp_bytes = make_bmp_24(5, 3, 12, 34, 56)
    local bmp_img, bmp_err = png.decode_bmp(bmp_bytes)
    assert_eq(bmp_err, nil, "24-bit BMP decoded cleanly")
    assert_eq(bmp_img.width, 5, "BMP width")
    assert_eq(bmp_img.height, 3, "BMP height")
    local br, bg, bb, ba = bmp_img:pixel_at(2, 1)
    assert_eq(br, 12, "BMP r")
    assert_eq(bg, 34, "BMP g")
    assert_eq(bb, 56, "BMP b")
    assert_eq(ba, 255, "BMP a")

    -- B) Non-Kitty ("cells"): falls back cleanly to Hex diff
    reset_kitty("cells")
    diffbandit.setup({ ui = { connector_renderer = "cells" } })
    local s_cells = diffbandit.files(left_path, right_path)
    assert_eq(s_cells.image_diff.active, false, "visual image diff stays off in cells renderer")
    assert_eq(s_cells.left.binary_hex, true, "falls back to binary hex diff")
    s_cells:close()

    -- C) 3-Way Binary Image Merge Conflict Picker (>> Local / << Remote + :w resolve)
    reset_kitty("kitty")
    diffbandit.setup({ ui = { connector_renderer = "kitty", kitty = { transmission = "direct", compress = false } } })
    local base_path = tmpdir .. "/base.png"
    local out_path = tmpdir .. "/merged.png"
    local fb = io.open(base_path, "wb"); fb:write(left_png); fb:close()
    local merge, merr = Merge.start_files({
      base = base_path,
      left = left_path,
      right = right_path,
      output = out_path,
      path = "logo.png",
    })
    assert_eq(merr, nil, "Merge.start_files opened binary image conflict")
    assert_eq(merge.is_binary_image, true, "detected binary image conflict")
    assert_eq(merge.image_diff ~= nil and merge.image_diff.active, true, "visual image conflict picker activated")
    assert_eq(merge:resolve(), false, "refuses :w resolve before choosing Local or Remote")
    assert_eq(merge:accept("remote"), true, "accept remote picks remote image")
    assert_eq(merge:resolve(), true, "resolve writes chosen image bytes")
    local fout = io.open(out_path, "rb")
    local written = fout and fout:read("*a") or ""
    if fout then fout:close() end
    assert_eq(written, right_png, "resolved output matches exact Remote PNG bytes")
    merge:close()

    vim.fn.delete(tmpdir, "rf")
  end

  vim.g.diffbandit_connector_renderer = nil
  vim.env.TMUX = saved_tmux_env
  detect._reset()
  cache.clear()
end
