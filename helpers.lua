-- helpers.lua: Pure utility functions for the Larry Pyright LSP plugin.
-- Keeps init.lua clean, focused, and easy to maintain.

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
  if type(s) ~= "string" or s == "" then
    return {}
  end
  local normalized = s:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lines = {}
  local pos = 1
  while true do
    local nl = normalized:find("\n", pos, true)
    if not nl then
      table.insert(lines, normalized:sub(pos))
      break
    end
    table.insert(lines, normalized:sub(pos, nl - 1))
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

-- Convert 1-based Larry cursor (line, col) to 0-based LSP position { line, character }.
function M.to_lsp_position(line_1, col_1)
  local l = (tonumber(line_1) or 1) - 1
  local c = (tonumber(col_1) or 1) - 1
  if l < 0 then l = 0 end
  if c < 0 then c = 0 end
  return { line = l, character = c }
end

-- Convert 0-based LSP position to 1-based Larry (line, col).
function M.from_lsp_position(pos)
  if type(pos) ~= "table" then
    return 1, 1
  end
  local l = (tonumber(pos.line) or 0) + 1
  local c = (tonumber(pos.character) or 0) + 1
  if l < 1 then l = 1 end
  if c < 1 then c = 1 end
  return l, c
end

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
        table.insert(chunks, t)
      end
    elseif type(item) == "table" then
      if type(item.value) == "string" then
        local t = M.trim(item.value)
        if t ~= "" then
          table.insert(chunks, t)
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
  -- Strip markdown code fence markers so the hover popup reads cleanly in TUI
  local lines = {}
  for _, line in ipairs(M.split_lines(raw)) do
    local trimmed = M.trim(line)
    if trimmed:match("^```") then
      -- Replace fence boundary with a subtle blank separator if needed
      if #lines > 0 and lines[#lines] ~= "" then
        table.insert(lines, "")
      end
    else
      table.insert(lines, line)
    end
  end

  -- Trim leading/trailing blank lines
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
      table.insert(raw_list, result[i])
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
          table.insert(out, {
            path = path,
            line = line,
            col = col,
          })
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

    table.insert(out, {
      id = string.format("%s:%d:%d", display, line, col),
      label = display,
      detail = detail,
      path = path,
      line = line,
      col = col,
    })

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

-- Extract completion items from either CompletionList or CompletionItem[].
function M.extract_completions(result)
  if type(result) ~= "table" then
    return {}
  end
  local list = result.items
  if type(list) ~= "table" then
    list = result
  end

  local out = {}
  local limit = math.min(#list, 200)
  for i = 1, limit do
    local item = list[i]
    if type(item) == "table" and type(item.label) == "string" and item.label ~= "" then
      local insert_text = item.insertText or item.label
      if type(item.textEdit) == "table" and type(item.textEdit.newText) == "string" and item.textEdit.newText ~= "" then
        insert_text = item.textEdit.newText
      end
      -- Clean snippet placeholders like ${1:arg} or $0 for plain text insertion
      insert_text = insert_text:gsub("%${%d+:([^}]*)}", "%1"):gsub("%$%d+", "")

      local kind = M.COMPLETION_KINDS[tonumber(item.kind) or 0] or ""
      local detail = (type(item.detail) == "string") and M.trim(item.detail) or ""
      local doc = ""
      if type(item.documentation) == "string" then
        doc = M.trim(item.documentation)
      elseif type(item.documentation) == "table" and type(item.documentation.value) == "string" then
        doc = M.trim(item.documentation.value)
      end

      local picker_detail = detail
      if kind ~= "" then
        picker_detail = detail ~= "" and ("[" .. kind .. "] " .. detail) or ("[" .. kind .. "]")
      end

      table.insert(out, {
        id = insert_text,
        insert_text = insert_text,
        label = item.label,
        kind = kind,
        detail = detail,
        picker_detail = picker_detail,
        doc = doc,
      })
    end
  end
  return out
end

-- Find the start column (1-based) of the Python identifier immediately before cursor_col (1-based).
function M.identifier_prefix_start(line_text, cursor_col)
  if type(line_text) ~= "string" then
    return cursor_col
  end
  local before = cursor_col - 1
  if before <= 0 then
    return 1
  end
  if before > #line_text then
    before = #line_text
  end
  local i = before
  while i >= 1 do
    local b = line_text:byte(i)
    local is_ident = (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95
    if not is_ident then
      break
    end
    i = i - 1
  end
  return i + 1
end

-- Format LSP SignatureHelp into hover lines.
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
        table.insert(lines, "")
        table.insert(lines, "Active parameter: " .. p_label)
      end
      if type(active_param.documentation) == "string" and active_param.documentation ~= "" then
        table.insert(lines, M.trim(active_param.documentation))
      elseif type(active_param.documentation) == "table" and type(active_param.documentation.value) == "string" then
        table.insert(lines, M.trim(active_param.documentation.value))
      end
    end
  end

  local doc = sig.documentation
  if type(doc) == "string" and M.trim(doc) ~= "" then
    table.insert(lines, "")
    for _, l in ipairs(M.split_lines(M.trim(doc))) do
      table.insert(lines, l)
    end
  elseif type(doc) == "table" and type(doc.value) == "string" and M.trim(doc.value) ~= "" then
    table.insert(lines, "")
    for _, l in ipairs(M.split_lines(M.trim(doc.value))) do
      table.insert(lines, l)
    end
  end

  return lines
end

-- Read a short trimmed preview line from a file on disk for References picker.
function M.read_line_preview(path, line_num)
  local content, err = larry.fs.read(path)
  if err or not content then
    return ""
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
