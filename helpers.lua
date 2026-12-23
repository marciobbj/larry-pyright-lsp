-- helpers.lua: Pure utility functions for the Larry Pyright LSP plugin.
-- Lua 5.1 compatible (gopher-lua). Keeps init.lua clean, fast, and maintainable.

local M = {}

M.SYMBOL_KINDS = {
  [1] = "File",
  [2] = "Module",
  [3] = "Namespace",
  [4] = "Package",
  [5] = "Class",
  [6] = "Method",
  [7] = "Property",
  [8] = "Field",
  [9] = "Constructor",
  [10] = "Enum",
  [11] = "Interface",
  [12] = "Function",
  [13] = "Variable",
  [14] = "Constant",
  [15] = "String",
  [16] = "Number",
  [17] = "Boolean",
  [18] = "Array",
  [19] = "Object",
  [20] = "Key",
  [21] = "Null",
  [22] = "EnumMember",
  [23] = "Struct",
  [24] = "Event",
  [25] = "Operator",
  [26] = "TypeParam",
}

M.COMPLETION_KINDS = {
  [1] = "Text",
  [2] = "Method",
  [3] = "Function",
  [4] = "Constructor",
  [5] = "Field",
  [6] = "Variable",
  [7] = "Class",
  [8] = "Interface",
  [9] = "Module",
  [10] = "Property",
  [11] = "Unit",
  [12] = "Value",
  [13] = "Enum",
  [14] = "Keyword",
  [15] = "Snippet",
  [16] = "Color",
  [17] = "File",
  [18] = "Reference",
  [19] = "Folder",
  [20] = "EnumMember",
  [21] = "Constant",
  [22] = "Struct",
  [23] = "Event",
  [24] = "Operator",
  [25] = "TypeParam",
}

function M.trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.split_lines(s)
  if type(s) ~= "string" then
    return {}
  end
  if s == "" then
    return { "" }
  end
  local normalized = s:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lines = {}
  local pos = 1
  while true do
    local nl = normalized:find("\n", pos, true)
    if not nl then
      lines[#lines + 1] = normalized:sub(pos)
      break
    end
    lines[#lines + 1] = normalized:sub(pos, nl - 1)
    pos = nl + 1
  end
  return lines
end

function M.is_python_file(filetype, filepath)
  if filetype == "python" then
    return true
  end
  if type(filepath) ~= "string" or filepath == "" then
    return false
  end
  local lower = filepath:lower()
  return lower:sub(-3) == ".py" or lower:sub(-4) == ".pyi" or lower:sub(-4) == ".pyw"
end

-- ── UTF-8 / Rune / UTF-16 Position Helpers (ASCII fast-path) ──

local function utf8_char_step(b)
  if b < 128 then
    return 1, 1
  elseif b < 224 then
    return 2, 1
  elseif b < 240 then
    return 3, 1
  else
    return 4, 2 -- astral plane: 1 rune = 2 UTF-16 code units
  end
end

function M.is_ascii(s)
  return type(s) == "string" and s:find("[\128-\255]") == nil
end

function M.utf16_len(s)
  if type(s) ~= "string" or s == "" then
    return 0
  end
  if M.is_ascii(s) then
    return #s
  end
  local len = #s
  local i = 1
  local units = 0
  while i <= len do
    local bstep, ustep = utf8_char_step(s:byte(i))
    units = units + ustep
    i = i + bstep
  end
  return units
end

function M.rune_len(s)
  if type(s) ~= "string" or s == "" then
    return 0
  end
  if M.is_ascii(s) then
    return #s
  end
  local len = #s
  local i = 1
  local runes = 0
  while i <= len do
    local bstep = utf8_char_step(s:byte(i))
    runes = runes + 1
    i = i + bstep
  end
  return runes
end

-- Convert 1-based rune column to 0-based UTF-16 code unit offset.
function M.rune_to_utf16_col(line, rune_col_1)
  local target = (tonumber(rune_col_1) or 1) - 1
  if target <= 0 then
    return 0
  end
  if type(line) ~= "string" or line == "" then
    return target
  end
  if M.is_ascii(line) then
    if target > #line then
      return #line
    end
    return target
  end
  local len = #line
  local i = 1
  local runes = 0
  local units = 0
  while i <= len and runes < target do
    local bstep, ustep = utf8_char_step(line:byte(i))
    runes = runes + 1
    units = units + ustep
    i = i + bstep
  end
  return units
end

-- Convert 0-based UTF-16 code unit offset to 1-based rune column.
function M.utf16_to_rune_col(line, utf16_col_0)
  local target = tonumber(utf16_col_0) or 0
  if target <= 0 then
    return 1
  end
  if type(line) ~= "string" or line == "" then
    return target + 1
  end
  if M.is_ascii(line) then
    if target > #line then
      return #line + 1
    end
    return target + 1
  end
  local len = #line
  local i = 1
  local runes = 0
  local units = 0
  while i <= len and units < target do
    local bstep, ustep = utf8_char_step(line:byte(i))
    runes = runes + 1
    units = units + ustep
    i = i + bstep
  end
  return runes + 1
end

-- Convert 0-based UTF-16 offset to 1-based Lua byte index (1 .. #line + 1).
function M.utf16_to_byte_offset(line, utf16_col_0)
  local target = tonumber(utf16_col_0) or 0
  if target <= 0 or type(line) ~= "string" or line == "" then
    return 1
  end
  local len = #line
  if M.is_ascii(line) then
    if target >= len then
      return len + 1
    end
    return target + 1
  end
  local i = 1
  local units = 0
  while i <= len and units < target do
    local bstep, ustep = utf8_char_step(line:byte(i))
    units = units + ustep
    i = i + bstep
  end
  if i > len + 1 then
    return len + 1
  end
  return i
end

-- Convert 1-based rune column to 1-based Lua byte index (1 .. #line + 1).
function M.rune_to_byte_offset(line, rune_col_1)
  local target = (tonumber(rune_col_1) or 1) - 1
  if target <= 0 or type(line) ~= "string" or line == "" then
    return 1
  end
  local len = #line
  if M.is_ascii(line) then
    if target >= len then
      return len + 1
    end
    return target + 1
  end
  local i = 1
  local runes = 0
  while i <= len and runes < target do
    local bstep = utf8_char_step(line:byte(i))
    runes = runes + 1
    i = i + bstep
  end
  if i > len + 1 then
    return len + 1
  end
  return i
end

-- Convert 1-based Lua byte index to 1-based rune column.
function M.byte_to_rune_col(line, byte_idx_1)
  local target = tonumber(byte_idx_1) or 1
  if target <= 1 or type(line) ~= "string" or line == "" then
    return 1
  end
  local len = #line
  if target > len + 1 then
    target = len + 1
  end
  if M.is_ascii(line) then
    return target
  end
  local i = 1
  local runes = 0
  while i < target and i <= len do
    local bstep = utf8_char_step(line:byte(i))
    runes = runes + 1
    i = i + bstep
  end
  return runes + 1
end

-- Convert 1-based Larry cursor (line, col) to 0-based LSP position { line, character }.
function M.to_lsp_position(line_1, col_1, line_text)
  local l = (tonumber(line_1) or 1) - 1
  if l < 0 then l = 0 end
  local c
  if type(line_text) == "string" then
    c = M.rune_to_utf16_col(line_text, col_1)
  else
    c = (tonumber(col_1) or 1) - 1
    if c < 0 then c = 0 end
  end
  return { line = l, character = c }
end

-- Convert 0-based LSP position to 1-based Larry (line, col).
function M.from_lsp_position(pos, line_text)
  if type(pos) ~= "table" then
    return 1, 1
  end
  local l = (tonumber(pos.line) or 0) + 1
  if l < 1 then l = 1 end
  local c
  if type(line_text) == "string" then
    c = M.utf16_to_rune_col(line_text, pos.character)
  else
    c = (tonumber(pos.character) or 0) + 1
    if c < 1 then c = 1 end
  end
  return l, c
end

-- ── Fast Line-Aligned Incremental Sync Diff ──

local DIFF_CHUNK = 4096

local function count_newlines(s, from_idx, to_idx)
  if to_idx < from_idx then
    return 0
  end
  local n = 0
  local pos = from_idx
  while pos <= to_idx do
    local nl = s:find("\n", pos, true)
    if not nl or nl > to_idx then
      break
    end
    n = n + 1
    pos = nl + 1
  end
  return n
end

local function find_last_newline(s, from_idx, to_idx)
  if to_idx < from_idx then
    return nil
  end
  local last = nil
  local pos = from_idx
  while pos <= to_idx do
    local nl = s:find("\n", pos, true)
    if not nl or nl > to_idx then
      break
    end
    last = nl
    pos = nl + 1
  end
  return last
end

-- Compute a minimal line-aligned LSP TextDocumentContentChangeEvent between
-- old_text and new_text. Returns nil if texts are identical.
function M.compute_incremental_change(old_text, new_text)
  if old_text == new_text then
    return nil
  end
  local old_len = #old_text
  local new_len = #new_text
  if old_len == 0 then
    return {
      range = {
        start = { line = 0, character = 0 },
        ["end"] = { line = 0, character = 0 },
      },
      text = new_text,
    }
  end

  local min_len = math.min(old_len, new_len)

  -- 1. Find common byte prefix via 4KB chunk scan + binary search inside differing chunk
  local chunk_start = 0
  while chunk_start + DIFF_CHUNK <= min_len do
    local a = chunk_start + 1
    local b = chunk_start + DIFF_CHUNK
    if old_text:sub(a, b) ~= new_text:sub(a, b) then
      break
    end
    chunk_start = b
  end
  local lo = chunk_start
  local hi = math.min(chunk_start + DIFF_CHUNK, min_len)
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if old_text:sub(chunk_start + 1, mid) == new_text:sub(chunk_start + 1, mid) then
      lo = mid
    else
      hi = mid - 1
    end
  end
  local prefix = lo

  -- Snap start_byte backwards to start of the line (immediately after previous '\n' or 1)
  local start_byte = 1
  if prefix > 0 then
    local last_nl = find_last_newline(old_text, 1, prefix)
    if last_nl then
      start_byte = last_nl + 1
    end
  end

  -- 2. Find common byte suffix after start_byte using 4KB chunk scan + binary search
  local max_suffix = math.min(old_len - start_byte + 1, new_len - start_byte + 1)
  local suf_chunk = 0
  while suf_chunk + DIFF_CHUNK <= max_suffix do
    local next_suf = suf_chunk + DIFF_CHUNK
    if old_text:sub(old_len - next_suf + 1, old_len - suf_chunk) ~=
       new_text:sub(new_len - next_suf + 1, new_len - suf_chunk) then
      break
    end
    suf_chunk = next_suf
  end
  local slo = suf_chunk
  local shi = math.min(suf_chunk + DIFF_CHUNK, max_suffix)
  while slo < shi do
    local mid = math.floor((slo + shi + 1) / 2)
    if old_text:sub(old_len - mid + 1, old_len - suf_chunk) ==
       new_text:sub(new_len - mid + 1, new_len - suf_chunk) then
      slo = mid
    else
      shi = mid - 1
    end
  end
  local suffix = slo

  local old_stop = old_len - suffix
  local new_stop = new_len - suffix

  -- Snap stop forward to end of line ('\n' boundary or EOF) so suffix begins at col 0
  if old_stop < old_len then
    local old_at_nl = (old_stop == start_byte - 1) or (old_text:byte(old_stop) == 10)
    local new_at_nl = (new_stop == start_byte - 1) or (new_text:byte(new_stop) == 10)
    if not (old_at_nl and new_at_nl) then
      local next_nl = old_text:find("\n", old_stop + 1, true)
      local advance = next_nl and (next_nl - old_stop) or (old_len - old_stop)
      old_stop = old_stop + advance
      new_stop = new_stop + advance
    end
  end

  local replacement_len = new_stop - start_byte + 1
  if replacement_len < 0 then
    replacement_len = 0
  end

  -- If most of a large file changed (e.g., whole-file format), full text is cleaner
  if new_len > 256 and replacement_len > math.floor(new_len * 0.7) then
    return { text = new_text }
  end

  local start_line = count_newlines(old_text, 1, start_byte - 1)
  local old_slice_len = old_stop - start_byte + 1

  local end_line = start_line
  local end_char = 0
  if old_slice_len > 0 then
    local nl_count = count_newlines(old_text, start_byte, old_stop)
    end_line = start_line + nl_count
    if old_text:byte(old_stop) == 10 then
      end_char = 0
    else
      local last_nl = find_last_newline(old_text, start_byte, old_stop)
      local tail_start = last_nl and (last_nl + 1) or start_byte
      end_char = M.utf16_len(old_text:sub(tail_start, old_stop))
    end
  end

  local replacement = replacement_len > 0 and new_text:sub(start_byte, new_stop) or ""
  return {
    range = {
      start = { line = start_line, character = 0 },
      ["end"] = { line = end_line, character = end_char },
    },
    text = replacement,
  }
end

-- ── Generic LSP TextEdit[] Applier with Cursor Tracking ──

local function clamp_num(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

-- Apply a list of LSP TextEdit objects to `text` in reverse document order.
-- Tracks and updates 1-based Larry cursor (cursor_line_1, cursor_col_1 in runes).
-- Returns: new_text, new_cursor_line_1, new_cursor_col_1
function M.apply_text_edits(text, edits, cursor_line_1, cursor_col_1)
  local cur_l = (tonumber(cursor_line_1) or 1) - 1
  local cur_c = (tonumber(cursor_col_1) or 1) - 1
  if cur_l < 0 then cur_l = 0 end
  if cur_c < 0 then cur_c = 0 end

  if type(edits) ~= "table" or #edits == 0 then
    return text or "", cur_l + 1, cur_c + 1
  end

  local lines = M.split_lines(text or "")
  if #lines == 0 then
    lines = { "" }
  end

  -- Normalize and tag edits with original index for deterministic reverse sorting
  local norm = {}
  for idx = 1, #edits do
    local ed = edits[idx]
    if type(ed) == "table" and type(ed.range) == "table" then
      local s = ed.range.start or {}
      local e = ed.range["end"] or {}
      local sl = tonumber(s.line) or 0
      local sc = tonumber(s.character) or 0
      local el = tonumber(e.line) or sl
      local ec = tonumber(e.character) or sc
      if sl < 0 then sl = 0 end
      if sc < 0 then sc = 0 end
      if el < sl or (el == sl and ec < sc) then
        el, ec = sl, sc
      end
      norm[#norm + 1] = {
        sl = sl,
        sc = sc,
        el = el,
        ec = ec,
        new_text = tostring(ed.newText or ""):gsub("\r\n", "\n"):gsub("\r", "\n"),
        idx = idx,
      }
    end
  end

  if #norm == 0 then
    return text or "", cur_l + 1, cur_c + 1
  end

  -- Sort descending (bottom-to-top, right-to-left) so edits never invalidate earlier positions.
  -- When two edits share the same start (e.g., an import insertion at 0:0..0:0 and a main edit
  -- at 0:0..0:6), apply the wider/later-ending edit first so cursor tracking stays exact.
  table.sort(norm, function(a, b)
    if a.sl ~= b.sl then return a.sl > b.sl end
    if a.sc ~= b.sc then return a.sc > b.sc end
    if a.el ~= b.el then return a.el > b.el end
    if a.ec ~= b.ec then return a.ec > b.ec end
    return a.idx > b.idx
  end)

  for i = 1, #norm do
    local ed = norm[i]
    local line_count = #lines

    -- Handle edits targeting past EOF (e.g., appending a line at line == line_count)
    local sl = ed.sl
    local el = ed.el
    if sl >= line_count then
      while #lines <= sl do
        lines[#lines + 1] = ""
      end
      line_count = #lines
    end
    if el >= line_count then
      while #lines <= el do
        lines[#lines + 1] = ""
      end
      line_count = #lines
    end

    local start_line_str = lines[sl + 1]
    local end_line_str = lines[el + 1]

    local s_byte = M.utf16_to_byte_offset(start_line_str, ed.sc)
    local e_byte = M.utf16_to_byte_offset(end_line_str, ed.ec)
    local s_rune = M.utf16_to_rune_col(start_line_str, ed.sc) - 1
    local e_rune = M.utf16_to_rune_col(end_line_str, ed.ec) - 1

    local prefix = start_line_str:sub(1, s_byte - 1)
    local suffix = end_line_str:sub(e_byte)

    local new_parts = M.split_lines(ed.new_text)
    if #new_parts == 0 then
      new_parts = { "" }
    end

    local first_new_runes = M.rune_len(new_parts[1])
    local last_new_runes = M.rune_len(new_parts[#new_parts])
    local replaced_line_span = el - sl
    local added_line_span = #new_parts - 1
    local delta_lines = added_line_span - replaced_line_span

    -- Splice replacement lines into `lines`
    local merged = {}
    if #new_parts == 1 then
      merged[1] = prefix .. new_parts[1] .. suffix
    else
      merged[1] = prefix .. new_parts[1]
      for k = 2, #new_parts - 1 do
        merged[k] = new_parts[k]
      end
      merged[#new_parts] = new_parts[#new_parts] .. suffix
    end

    -- Build updated lines array efficiently
    local new_lines = {}
    for k = 1, sl do
      new_lines[#new_lines + 1] = lines[k]
    end
    for k = 1, #merged do
      new_lines[#new_lines + 1] = merged[k]
    end
    for k = el + 2, line_count do
      new_lines[#new_lines + 1] = lines[k]
    end
    lines = new_lines

    -- Adjust tracked cursor position
    if cur_l > el then
      cur_l = cur_l + delta_lines
    elseif cur_l == el and cur_c >= e_rune then
      cur_l = cur_l + delta_lines
      if added_line_span == 0 then
        cur_c = s_rune + first_new_runes + (cur_c - e_rune)
      else
        cur_c = last_new_runes + (cur_c - e_rune)
      end
    elseif cur_l > sl or (cur_l == sl and cur_c > s_rune) then
      -- Cursor was inside the replaced range: place at end of inserted text
      cur_l = sl + added_line_span
      if added_line_span == 0 then
        cur_c = s_rune + first_new_runes
      else
        cur_c = last_new_runes
      end
    end
  end

  cur_l = clamp_num(cur_l, 0, #lines - 1)
  cur_c = clamp_num(cur_c, 0, M.rune_len(lines[cur_l + 1]))

  return table.concat(lines, "\n"), cur_l + 1, cur_c + 1
end

-- ── Hover, Locations & Symbols ──

-- Normalize all LSP Hover.contents representations into clean display lines.
function M.format_hover(hover_result)
  if type(hover_result) ~= "table" then
    return nil
  end
  local contents = hover_result.contents
  if contents == nil then
    return nil
  end

  local chunks = {}
  local function append_item(item)
    if type(item) == "string" then
      local t = M.trim(item)
      if t ~= "" then
        chunks[#chunks + 1] = t
      end
    elseif type(item) == "table" then
      if type(item.value) == "string" then
        local t = M.trim(item.value)
        if t ~= "" then
          chunks[#chunks + 1] = t
        end
      end
    end
  end

  if type(contents) == "string" or (type(contents) == "table" and contents.value ~= nil) then
    append_item(contents)
  elseif type(contents) == "table" then
    for i = 1, #contents do
      append_item(contents[i])
    end
  end

  if #chunks == 0 then
    return nil
  end

  local raw = table.concat(chunks, "\n\n")
  local lines = {}
  for _, line in ipairs(M.split_lines(raw)) do
    local trimmed = M.trim(line)
    if trimmed:match("^```") then
      if #lines > 0 and lines[#lines] ~= "" then
        lines[#lines + 1] = ""
      end
    else
      lines[#lines + 1] = line
    end
  end

  while #lines > 0 and M.trim(lines[1]) == "" do
    table.remove(lines, 1)
  end
  while #lines > 0 and M.trim(lines[#lines]) == "" do
    table.remove(lines, #lines)
  end

  if #lines == 0 then
    return nil
  end
  return lines
end

-- Normalize LSP definition / typeDefinition / references responses into a list of
-- { path = "...", line = 1-based, col = 1-based }.
function M.extract_locations(result, uri_to_path)
  if type(result) ~= "table" then
    return {}
  end

  local raw_list = {}
  if result.uri ~= nil or result.targetUri ~= nil then
    raw_list = { result }
  else
    for i = 1, #result do
      raw_list[#raw_list + 1] = result[i]
    end
  end

  local out = {}
  local seen = {}
  for _, item in ipairs(raw_list) do
    if type(item) == "table" then
      local uri = item.uri or item.targetUri
      local range = item.range or item.targetSelectionRange or item.targetRange
      if type(uri) == "string" and uri ~= "" then
        local path = uri_to_path(uri)
        local line, col = 1, 1
        if type(range) == "table" and type(range.start) == "table" then
          line, col = M.from_lsp_position(range.start)
        end
        local key = string.format("%s:%d:%d", path, line, col)
        if not seen[key] then
          seen[key] = true
          out[#out + 1] = {
            path = path,
            line = line,
            col = col,
          }
        end
      end
    end
  end
  return out
end

-- Flatten both hierarchical DocumentSymbol[] and flat SymbolInformation[] into picker items.
function M.flatten_symbols(result, current_path, uri_to_path)
  if type(result) ~= "table" then
    return {}
  end
  local out = {}

  local function walk(sym, parent_prefix)
    if type(sym) ~= "table" or type(sym.name) ~= "string" then
      return
    end
    local kind = M.SYMBOL_KINDS[tonumber(sym.kind) or 0] or "Symbol"
    local display = sym.name
    if parent_prefix and parent_prefix ~= "" then
      display = parent_prefix .. "." .. sym.name
    end

    local path = current_path
    local line, col = 1, 1
    if type(sym.selectionRange) == "table" and type(sym.selectionRange.start) == "table" then
      line, col = M.from_lsp_position(sym.selectionRange.start)
    elseif type(sym.range) == "table" and type(sym.range.start) == "table" then
      line, col = M.from_lsp_position(sym.range.start)
    elseif type(sym.location) == "table" then
      if type(sym.location.uri) == "string" then
        path = uri_to_path(sym.location.uri)
      end
      if type(sym.location.range) == "table" and type(sym.location.range.start) == "table" then
        line, col = M.from_lsp_position(sym.location.range.start)
      end
    end

    local detail = string.format("[%s] L%d", kind, line)
    if type(sym.detail) == "string" and sym.detail ~= "" then
      detail = string.format("[%s] %s · L%d", kind, sym.detail, line)
    end

    out[#out + 1] = {
      id = string.format("%s:%d:%d", display, line, col),
      label = display,
      detail = detail,
      path = path,
      line = line,
      col = col,
    }

    if type(sym.children) == "table" then
      for i = 1, #sym.children do
        walk(sym.children[i], display)
      end
    end
  end

  for i = 1, #result do
    walk(result[i], "")
  end
  return out
end

-- ── Completions & Auto-Import Formatting ──

function M.clean_insert_text(text)
  if type(text) ~= "string" then
    return ""
  end
  -- Clean snippet placeholders like ${1:arg} or $0 for plain text insertion
  return (text:gsub("%${%d+:([^}]*)}", "%1"):gsub("%$%d+", ""))
end

function M.is_auto_import_item(item)
  if type(item) ~= "table" then
    return false
  end
  if type(item.additionalTextEdits) == "table" and #item.additionalTextEdits > 0 then
    return true
  end
  if type(item.data) == "table" and type(item.data.autoImportText) == "string" and item.data.autoImportText ~= "" then
    return true
  end
  if type(item.detail) == "string" and item.detail:lower():find("auto%-import") then
    return true
  end
  return false
end

function M.format_auto_import_detail(item)
  if type(item) ~= "table" then
    return ""
  end
  local auto_text = type(item.data) == "table" and type(item.data.autoImportText) == "string" and M.trim(item.data.autoImportText) or ""
  local desc = type(item.labelDetails) == "table" and type(item.labelDetails.description) == "string" and M.trim(item.labelDetails.description) or ""

  if desc ~= "" then
    if desc:sub(1, 5) == "from " or desc:sub(1, 7) == "import " then
      return desc
    end
    if auto_text:sub(1, 7) == "import " then
      return "import " .. desc
    end
    return "from " .. desc
  end

  if auto_text ~= "" then
    -- Strip markdown fences if Pyright formatted autoImportText with markdown
    local clean = M.trim(auto_text:gsub("`+", ""))
    local from_mod = clean:match("^from%s+([%w_%.]+)%s+import")
    if from_mod then
      return "from " .. from_mod
    end
    local imp_mod = clean:match("^import%s+([%w_%.]+)")
    if imp_mod then
      return "import " .. imp_mod
    end
    return clean
  end

  if type(item.detail) == "string" then
    return M.trim(item.detail)
  end
  return ""
end

-- Extract, filter, rank, and cap completion items from CompletionList or CompletionItem[].
-- Returns: ui_items (lightweight list for Larry popup), entries (full metadata incl. raw LSP item), is_incomplete (bool)
function M.extract_completions(result, prefix, max_items)
  if type(result) ~= "table" then
    return {}, {}, false
  end
  local is_incomplete = (result.isIncomplete == true)
  local list = result.items
  if type(list) ~= "table" then
    list = result
  end

  local limit = tonumber(max_items) or 60
  if limit < 1 then
    limit = 60
  end

  local q = type(prefix) == "string" and prefix:lower() or ""
  local has_q = (q ~= "")

  local candidates = {}
  local raw_count = #list
  -- Cap raw scan to prevent pathological stalls on giant 10k-item responses
  local scan_limit = math.min(raw_count, 2000)

  for i = 1, scan_limit do
    local item = list[i]
    if type(item) == "table" and type(item.label) == "string" and item.label ~= "" then
      local rank = 0
      if has_q then
        local filter_key = (type(item.filterText) == "string" and item.filterText ~= "") and item.filterText or item.label
        local low = filter_key:lower()
        if low:sub(1, #q) == q then
          rank = 1
        elseif low:find(q, 1, true) then
          rank = 2
        else
          -- Also check label if filterText differed
          local label_low = item.label:lower()
          if label_low:sub(1, #q) == q then
            rank = 1
          elseif label_low:find(q, 1, true) then
            rank = 2
          else
            rank = 0
          end
        end
      else
        rank = 1
      end

      if rank > 0 then
        local sort_key = (type(item.sortText) == "string" and item.sortText ~= "") and item.sortText or item.label
        candidates[#candidates + 1] = {
          rank = rank,
          sort_key = sort_key,
          idx = i,
          item = item,
        }
      end
    end
  end

  -- Sort prefix matches ahead of substring matches, preserving LSP sortText order within each bucket
  table.sort(candidates, function(a, b)
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    if a.sort_key ~= b.sort_key then
      return a.sort_key < b.sort_key
    end
    return a.idx < b.idx
  end)

  local out_count = math.min(#candidates, limit)
  local ui_items = {}
  local entries = {}

  for i = 1, out_count do
    local item = candidates[i].item
    local insert_text = item.insertText or item.label
    if type(item.textEdit) == "table" and type(item.textEdit.newText) == "string" and item.textEdit.newText ~= "" then
      insert_text = item.textEdit.newText
    end
    insert_text = M.clean_insert_text(insert_text)

    local kind = M.COMPLETION_KINDS[tonumber(item.kind) or 0] or ""
    local is_auto = M.is_auto_import_item(item)
    local detail
    if is_auto then
      detail = M.format_auto_import_detail(item)
    else
      detail = (type(item.detail) == "string") and M.trim(item.detail) or ""
      if detail == "" and type(item.labelDetails) == "table" and type(item.labelDetails.description) == "string" then
        detail = M.trim(item.labelDetails.description)
      end
    end

    local picker_detail = detail
    if kind ~= "" then
      picker_detail = detail ~= "" and ("[" .. kind .. "] " .. detail) or ("[" .. kind .. "]")
    end

    -- Keep UI payload lean (Larry's floating CompletionPopup renders label, kind, detail; not doc)
    ui_items[i] = {
      id = insert_text,
      insert_text = insert_text,
      label = item.label,
      kind = kind,
      detail = detail,
    }

    entries[i] = {
      id = insert_text,
      insert_text = insert_text,
      label = item.label,
      kind = kind,
      detail = detail,
      picker_detail = picker_detail,
      is_auto_import = is_auto,
      has_additional_edits = (type(item.additionalTextEdits) == "table" and #item.additionalTextEdits > 0),
      raw = item,
    }
  end

  return ui_items, entries, is_incomplete
end

-- Find the start column (1-based rune col) of the Python identifier immediately
-- before cursor_col (1-based rune col).
function M.identifier_prefix_start(line_text, cursor_col)
  if type(line_text) ~= "string" or line_text == "" then
    return cursor_col or 1
  end
  local col = tonumber(cursor_col) or 1
  if col <= 1 then
    return 1
  end
  local byte_after = M.rune_to_byte_offset(line_text, col)
  local i = byte_after - 1
  while i >= 1 do
    local b = line_text:byte(i)
    local is_ident = (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95
    if not is_ident then
      break
    end
    i = i - 1
  end
  return M.byte_to_rune_col(line_text, i + 1)
end

-- Check whether cursor_col (1-based rune col) on line_text is in a valid auto-complete context.
-- Skips comments, string literals, pure numeric literals, mid-identifier edits,
-- float dots (e.g., "3."), and new symbol declaration names ("def foo", "class Bar").
function M.analyze_completion_context(line_text, cursor_col_1, min_chars)
  if type(line_text) ~= "string" or line_text == "" then
    return nil
  end
  local col = tonumber(cursor_col_1) or 1
  if col <= 1 then
    return nil
  end

  local byte_after = M.rune_to_byte_offset(line_text, col)
  local before_end = byte_after - 1
  if before_end <= 0 then
    return nil
  end

  -- Skip if cursor is right in the middle of an identifier (next char is identifier char)
  if byte_after <= #line_text then
    local nb = line_text:byte(byte_after)
    if (nb >= 65 and nb <= 90) or (nb >= 97 and nb <= 122) or (nb >= 48 and nb <= 57) or nb == 95 then
      return nil
    end
  end

  -- Scan before_cursor to detect comments and open single/double/triple quotes
  local in_quote = nil -- "'" | '"' | "'''" | '"""'
  local idx = 1
  while idx <= before_end do
    local b = line_text:byte(idx)
    if in_quote then
      if b == 92 then -- backslash escape
        idx = idx + 2
      elseif #in_quote == 3 then
        if line_text:sub(idx, idx + 2) == in_quote then
          in_quote = nil
          idx = idx + 3
        else
          idx = idx + 1
        end
      else
        if b == in_quote:byte(1) then
          in_quote = nil
        end
        idx = idx + 1
      end
    else
      if b == 35 then -- '#' outside quotes -> comment
        return nil
      elseif b == 39 or b == 34 then -- ' or "
        local q = string.char(b)
        if line_text:sub(idx, idx + 2) == q .. q .. q then
          in_quote = q .. q .. q
          idx = idx + 3
        else
          in_quote = q
          idx = idx + 1
        end
      else
        idx = idx + 1
      end
    end
  end

  if in_quote ~= nil then
    return nil
  end

  local before_cursor = line_text:sub(1, before_end)
  local prev_char = before_cursor:sub(-1)

  -- Dot trigger (attribute/module access)
  if prev_char == "." then
    -- Skip ".." / "..." ellipsis and numeric float literals like "3." or " 42."
    if before_cursor:sub(-2) == ".." then
      return nil
    end
    local before_dot = before_cursor:sub(1, -2)
    if before_dot:match("^%d+$") or before_dot:match("[^A-Za-z0-9_%.]%d+$") then
      return nil
    end
    return {
      trigger_kind = 2,
      trigger_char = ".",
      prefix = "",
      prefix_start_col = col,
    }
  end

  -- Identifier trigger
  local i = before_end
  while i >= 1 do
    local b = line_text:byte(i)
    local is_ident = (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95
    if not is_ident then
      break
    end
    i = i - 1
  end
  local ident_start_byte = i + 1
  local prefix = line_text:sub(ident_start_byte, before_end)
  local min_c = tonumber(min_chars) or 2
  if #prefix < min_c then
    return nil
  end

  -- Skip pure numeric literals (e.g. "123")
  if prefix:match("^%d+$") then
    return nil
  end

  -- Skip when naming a brand new function or class ("def foo", "async def foo", "class Bar")
  local head = line_text:sub(1, ident_start_byte - 1)
  if head:match("^%s*def%s+$") or head:match("^%s*async%s+def%s+$") or head:match("^%s*class%s+$") then
    return nil
  end

  local prefix_start_col = M.byte_to_rune_col(line_text, ident_start_byte)
  return {
    trigger_kind = 1,
    trigger_char = nil,
    prefix = prefix,
    prefix_start_col = prefix_start_col,
  }
end

-- ── Signature Help & Preview ──

function M.format_signature_help(result)
  if type(result) ~= "table" or type(result.signatures) ~= "table" or #result.signatures == 0 then
    return nil
  end
  local idx = (tonumber(result.activeSignature) or 0) + 1
  if idx < 1 or idx > #result.signatures then
    idx = 1
  end
  local sig = result.signatures[idx]
  if type(sig) ~= "table" or type(sig.label) ~= "string" then
    return nil
  end

  local lines = { sig.label }
  if type(sig.parameters) == "table" and #sig.parameters > 0 then
    local p_idx = (tonumber(result.activeParameter) or 0) + 1
    local active_param = sig.parameters[p_idx]
    if type(active_param) == "table" and active_param.label ~= nil then
      local p_label = type(active_param.label) == "string" and active_param.label or nil
      if p_label and p_label ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "Active parameter: " .. p_label
      end
      if type(active_param.documentation) == "string" and active_param.documentation ~= "" then
        lines[#lines + 1] = M.trim(active_param.documentation)
      elseif type(active_param.documentation) == "table" and type(active_param.documentation.value) == "string" then
        lines[#lines + 1] = M.trim(active_param.documentation.value)
      end
    end
  end

  local doc = sig.documentation
  if type(doc) == "string" and M.trim(doc) ~= "" then
    lines[#lines + 1] = ""
    for _, l in ipairs(M.split_lines(M.trim(doc))) do
      lines[#lines + 1] = l
    end
  elseif type(doc) == "table" and type(doc.value) == "string" and M.trim(doc.value) ~= "" then
    lines[#lines + 1] = ""
    for _, l in ipairs(M.split_lines(M.trim(doc.value))) do
      lines[#lines + 1] = l
    end
  end

  return lines
end

-- Read a short trimmed preview line from a file on disk for References/Definitions picker.
-- Optional `file_cache` avoids re-reading the same file dozens of times in one picker build.
function M.read_line_preview(path, line_num, file_cache)
  local content
  if type(file_cache) == "table" then
    local cached = file_cache[path]
    if cached == false then
      return ""
    elseif type(cached) == "string" then
      content = cached
    else
      local data, err = larry.fs.read(path)
      if err or not data then
        file_cache[path] = false
        return ""
      end
      file_cache[path] = data
      content = data
    end
  else
    local data, err = larry.fs.read(path)
    if err or not data then
      return ""
    end
    content = data
  end

  local cur = 1
  local pos = 1
  while true do
    local nl = content:find("\n", pos, true)
    if cur == line_num then
      local slice = nl and content:sub(pos, nl - 1) or content:sub(pos)
      return M.trim(slice:gsub("\r", ""))
    end
    if not nl then
      break
    end
    cur = cur + 1
    pos = nl + 1
  end
  return ""
end

return M
