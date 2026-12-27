local text = require("diffbandit.util.text")
local hex = require("diffbandit.util.hex")
local config_mod = require("diffbandit.config")
local image_format = require("diffbandit.image.format")

local M = {}

function M.detect_filetype(path)
  if not path or path == "" then
    return nil
  end
  return vim.filetype.match({ filename = path })
end

-- `format` ({ eol, line_ending }, see util/text) says how the lines are
-- stored; `text` is then the exact stored bytes.
function M.from_lines(lines, path, label, metadata, format)
  format = format or {}
  local source = {
    path = path,
    label = label or path,
    lines = lines or {},
    text = text.encode(lines or {}, format),
    eol = format.eol ~= false,
    line_ending = format.line_ending,
    bom = format.bom == true,
    filetype = M.detect_filetype(path),
  }
  for key, value in pairs(metadata or {}) do
    source[key] = value
  end
  return source
end

function M.from_text(value, path, label, metadata)
  local lines, format = text.decode(value or "")
  local source = M.from_lines(lines, path, label, metadata, format)
  source.text = value or ""
  return source
end

local function read_file_raw(path, binary_limit)
  local uv = vim.uv or vim.loop
  local stat = uv.fs_stat(path)
  if not stat then
    return nil, string.format("Unable to read file: %s", path)
  end
  local fd, open_err = uv.fs_open(path, "r", 438)
  if not fd then
    return nil, tostring(open_err or ("Unable to open file: " .. path))
  end
  if binary_limit and stat.size > binary_limit then
    local head, head_err = uv.fs_read(fd, binary_limit, 0)
    if head == nil then
      uv.fs_close(fd)
      return nil, tostring(head_err or ("Unable to read file: " .. path))
    end
    if hex.is_binary(head) then
      uv.fs_close(fd)
      return head, nil, stat.size
    end
    local tail, tail_err = uv.fs_read(fd, stat.size - binary_limit, binary_limit)
    uv.fs_close(fd)
    if tail == nil then
      return nil, tostring(tail_err or ("Unable to read file: " .. path))
    end
    return head .. tail, nil, stat.size
  end
  local data, read_err = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if data == nil then
    return nil, tostring(read_err or ("Unable to read file: " .. path))
  end
  return data, nil, stat.size
end

local function from_hex_file(path, label, text, config, total_bytes)
  local hex_opts = config_mod.section(config, "ui", "hex")
  if total_bytes then
    hex_opts = vim.tbl_extend("force", {}, hex_opts, { total_bytes = total_bytes })
  end
  local dump = hex.dump(text or "", hex_opts)
  return {
    path = path,
    label = label or path,
    lines = dump.lines,
    text = dump.text,
    filetype = "diffbandit-hex",
    display_numbers = dump.display_numbers,
    display_number_width = dump.display_number_width,
    binary_hex = true,
    hex_total_bytes = dump.total_bytes,
    hex_visible_bytes = dump.visible_bytes,
    hex_truncated = dump.truncated,
  }
end

-- encoding: the 'fileencoding' the text is stored in; it is converted to
-- UTF-8 like nvim does when it reads the file into a buffer.
function M.from_file(path, label, config, encoding)
  local hex_config = config_mod.section(config, "ui", "hex")
  local read_limit = hex.binary_read_limit(hex_config)
  if image_format.enabled(config) and image_format.is_image_path(path, config) then
    read_limit = math.max(read_limit or 0, image_format.max_file_bytes(config))
  end
  local raw, raw_err, total_bytes = read_file_raw(path, read_limit)
  if not raw then
    return nil, raw_err
  end
  if hex.is_binary(raw) then
    local img_meta = image_format.enabled(config) and image_format.parse_header(raw, path, total_bytes) or nil
    local src
    if hex_config.enabled ~= false then
      src = from_hex_file(path, label, raw, config, total_bytes)
    else
      src = {
        path = path,
        label = label or path,
        lines = { "[DiffBandit: binary file hidden]" },
        text = "[DiffBandit: binary file hidden]\n",
        filetype = nil,
        binary_hidden = true,
      }
    end
    if img_meta then
      src.image_meta = img_meta
      src.image_path = path
      src.image_bytes = raw
    end
    return src
  end

  if encoding and encoding ~= "" and encoding ~= "utf-8" then
    raw = vim.iconv(raw, encoding, "utf-8") or raw
  end
  local src = M.from_text(raw, path, label)
  if image_format.enabled(config) and image_format.svg_mode(config) ~= "off"
      and (image_format.is_svg_path(path) or image_format.detect_bytes(raw) == "svg") then
    local img_meta = image_format.parse_header(raw, path, total_bytes)
    if img_meta and img_meta.is_svg then
      src.image_meta = img_meta
      src.image_path = path
      src.image_bytes = raw
    end
  end
  return src, nil
end

-- The file as stored on disk; a file not written yet reads as empty.
function M.from_disk(path, label, config, encoding)
  local uv = vim.uv or vim.loop
  if not uv.fs_stat(path) then
    return M.from_lines({}, path, label, { missing_on_disk = true }), nil
  end
  return M.from_file(path, label, config, encoding)
end

function M.from_buffer(bufnr, label)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local path = vim.api.nvim_buf_get_name(bufnr)
  local filetype = vim.api.nvim_get_option_value("filetype", { buf = bufnr })
  local source = M.from_lines(lines, path ~= "" and path or nil,
    label or path or string.format("buffer:%d", bufnr), nil, text.buffer_format(bufnr, lines))
  source.filetype = filetype ~= "" and filetype or M.detect_filetype(path)
  return source
end

return M
