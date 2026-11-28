-- pyright: Python LSP plugin for Larry powered by Pyright (or BasedPyright).
--
-- Features:
--   • Live type checking & diagnostics (inline underlines, status bar counts, gutter signs)
--   • Hover documentation (Alt+K)
--   • Go to definition (Alt+D) & Go to type definition
--   • Find references picker with code previews (Alt+R)
--   • Document symbols outline picker (Alt+S)
--   • Code completions picker with smart prefix replacement (Alt+J)
--   • Signature help & diagnostics picker via Command Palette (Alt+P / F1)
--   • Automatic project root & Python virtualenv (.venv / venv) discovery

local H = require("helpers")

larry.plugin({
  name = "pyright",
  version = "1.0.0",
  description = "Python LSP powered by Pyright (diagnostics, hover, definitions, references, symbols, completions)",
  author = "Larry",
})

local user_cfg = larry.config("pyright")

local NAMESPACE = "pyright"
local BADGE_ID = "pyright"
local CLIENT_NAME = "pyright"

local ROOT_MARKERS = {
  "pyrightconfig.json",
  "pyproject.toml",
  "setup.py",
  "setup.cfg",
  "Pipfile",
  "requirements.txt",
  ".git",
}

local cfg = {
  enabled = (user_cfg.enabled ~= false),
  cmd = user_cfg.cmd or "",
  args = user_cfg.args or { "--stdio" },
  python_path = user_cfg.python_path or "",
  type_checking_mode = user_cfg.type_checking_mode or "basic", -- off | basic | standard | strict
  diagnostic_mode = user_cfg.diagnostic_mode or "openFilesOnly", -- openFilesOnly | workspace
  auto_search_paths = (user_cfg.auto_search_paths ~= false),
  use_library_code_for_types = (user_cfg.use_library_code_for_types ~= false),
  extra_paths = user_cfg.extra_paths or {},
  show_gutter_signs = (user_cfg.show_gutter_signs ~= false),
  auto_complete = (user_cfg.auto_complete ~= false),
  auto_complete_min_chars = tonumber(user_cfg.auto_complete_min_chars) or 2,
  keymaps = type(user_cfg.keymaps) == "table" and user_cfg.keymaps or {},
}

local state = {
  client = nil,
  starting = false,
  initialized = false,
  root = "",
  server_cmd = "",
  python_path = "",
  missing_notified = false,
  stopping = false,
  opened_docs = {},      -- uri -> { path = string, version = int, text = string }
  pending_syncs = {},    -- path -> true (queued while initialize is in-flight)
  diag_counts = {},      -- path -> { errors = int, warnings = int }
  completion_seq = 0,
}

-- ── Environment & Binary Discovery ──

local function find_project_root(filepath)
  if type(filepath) == "string" and filepath ~= "" then
    local dir = larry.fs.dirname(filepath)
    local prev = ""
    while dir and dir ~= "" and dir ~= prev do
      for _, marker in ipairs(ROOT_MARKERS) do
        if larry.fs.exists(larry.fs.join(dir, marker)) then
          return dir
        end
      end
      prev = dir
      dir = larry.fs.dirname(dir)
    end
  end
  local ws = larry.workspace.root()
  if ws and ws ~= "" then
    return ws
  end
  if type(filepath) == "string" and filepath ~= "" then
    return larry.fs.dirname(filepath)
  end
  return "."
end

local function detect_python_interpreter(root)
  if cfg.python_path ~= "" then
    return cfg.python_path
  end
  local venv_dirs = { ".venv", "venv", ".env", "env" }
  for _, vdir in ipairs(venv_dirs) do
    local unix_py = larry.fs.join(root, vdir, "bin", "python")
    if larry.fs.exists(unix_py) then
      return unix_py
    end
    local win_py = larry.fs.join(root, vdir, "Scripts", "python.exe")
    if larry.fs.exists(win_py) then
      return win_py
    end
  end
  if larry.exec.has("python3") then
    local out, _, err = larry.exec.sync("python3", { "-c", "import sys; print(sys.executable)" }, { dir = root, timeout_ms = 2000 })
    local resolved = H.trim(out)
    if not err and resolved ~= "" then
      return resolved
    end
  end
  return ""
end

local function resolve_server_command(root)
  if cfg.cmd ~= "" then
    if larry.fs.exists(cfg.cmd) or larry.exec.has(cfg.cmd) then
      return cfg.cmd
    end
    return nil
  end

  -- Check project-local virtualenvs first
  local venv_dirs = { ".venv", "venv", ".env", "env" }
  local bin_names = { "pyright-langserver", "basedpyright-langserver" }
  for _, vdir in ipairs(venv_dirs) do
    for _, bname in ipairs(bin_names) do
      local candidate = larry.fs.join(root, vdir, "bin", bname)
      if larry.fs.exists(candidate) then
        return candidate
      end
      local win_candidate = larry.fs.join(root, vdir, "Scripts", bname .. ".exe")
      if larry.fs.exists(win_candidate) then
        return win_candidate
      end
    end
  end

  -- Check PATH
  for _, bname in ipairs(bin_names) do
    if larry.exec.has(bname) then
      return bname
    end
  end

  -- Check common macOS/Linux user install paths in case GUI/non-login shell missed them
  local home = os.getenv("HOME") or ""
  local fallback_dirs = {
    "/opt/homebrew/bin",
    "/usr/local/bin",
    home ~= "" and larry.fs.join(home, ".local", "bin") or "",
    home ~= "" and larry.fs.join(home, ".pyenv", "shims") or "",
    home ~= "" and larry.fs.join(home, ".npm-global", "bin") or "",
  }
  for _, dir in ipairs(fallback_dirs) do
    if dir ~= "" then
      for _, bname in ipairs(bin_names) do
        local candidate = larry.fs.join(dir, bname)
        if larry.fs.exists(candidate) then
          return candidate
        end
      end
    end
  end

  return nil
end

local function build_python_settings()
  local analysis = {
    autoSearchPaths = cfg.auto_search_paths,
    useLibraryCodeForTypes = cfg.use_library_code_for_types,
    diagnosticMode = cfg.diagnostic_mode,
    typeCheckingMode = cfg.type_checking_mode,
  }
  if type(cfg.extra_paths) == "table" and #cfg.extra_paths > 0 then
    analysis.extraPaths = cfg.extra_paths
  end

  local python_cfg = {
    analysis = analysis,
  }
  if state.python_path ~= "" then
    python_cfg.pythonPath = state.python_path
  end

  return {
    python = python_cfg,
  }
end

-- ── Diagnostics & UI Helpers ──

local function handle_publish_diagnostics(params)
  if type(params) ~= "table" or type(params.uri) ~= "string" then
    return
  end
  local path = larry.lsp.uri_to_path(params.uri)
  local raw = params.diagnostics
  local diags = {}
  local signs = {}
  local errs, warns = 0, 0

  if type(raw) == "table" then
    for i = 1, #raw do
      local d = raw[i]
      if type(d) == "table" and type(d.range) == "table" then
        local start_line, start_col = H.from_lsp_position(d.range.start)
        local end_line, end_col = H.from_lsp_position(d.range["end"])
        local sev = tonumber(d.severity) or 2
        if sev == 1 then
          errs = errs + 1
        elseif sev == 2 then
          warns = warns + 1
        end

        local item_end_col = nil
        if end_line == start_line and end_col > start_col then
          item_end_col = end_col
        end

        local code_str = ""
        if d.code ~= nil then
          code_str = tostring(d.code)
        end
        local src = (type(d.source) == "string" and d.source ~= "") and d.source or "pyright"

        table.insert(diags, {
          line = start_line,
          col = start_col,
          end_col = item_end_col,
          severity = sev,
          source = src,
          code = code_str,
          message = tostring(d.message or ""),
        })

        if cfg.show_gutter_signs then
          local sign_text = "ℹ"
          local sign_color = "cyan"
          local prio = 30
          if sev == 1 then
            sign_text = "●"
            sign_color = "red"
            prio = 90
          elseif sev == 2 then
            sign_text = "▲"
            sign_color = "yellow"
            prio = 60
          end
          table.insert(signs, {
            line = start_line,
            text = sign_text,
            color = sign_color,
            priority = prio,
          })
        end
      end
    end
  end

  state.diag_counts[path] = { errors = errs, warnings = warns }
  larry.diagnostics.set(path, NAMESPACE, diags)
  if cfg.show_gutter_signs then
    larry.gutter.set(path, NAMESPACE, signs)
  end
end

local function clear_all_ui_state()
  larry.diagnostics.clear("", NAMESPACE)
  larry.gutter.clear("", NAMESPACE)
  larry.ui.clear_badge(BADGE_ID)
  state.diag_counts = {}
end

-- ── Document Sync ──

local function sync_document(path, text, is_save)
  if not state.client or not state.initialized or not state.client:is_running() then
    if path and path ~= "" then
      state.pending_syncs[path] = true
    end
    return
  end
  if not path or path == "" then
    return
  end

  local uri = larry.lsp.path_to_uri(path)
  local doc = state.opened_docs[uri]

  if not doc then
    state.opened_docs[uri] = {
      path = path,
      version = 1,
      text = text,
    }
    state.client:notify("textDocument/didOpen", {
      textDocument = {
        uri = uri,
        languageId = "python",
        version = 1,
        text = text,
      },
    })
  elseif doc.text ~= text then
    doc.version = doc.version + 1
    doc.text = text
    state.client:notify("textDocument/didChange", {
      textDocument = {
        uri = uri,
        version = doc.version,
      },
      contentChanges = {
        { text = text },
      },
    })
  end

  if is_save then
    state.client:notify("textDocument/didSave", {
      textDocument = { uri = uri },
      text = text,
    })
  end
end

local function flush_pending_syncs()
  local cur_path = larry.buf.filepath()
  local cur_ft = larry.buf.filetype()
  if H.is_python_file(cur_ft, cur_path) and cur_path ~= "" then
    sync_document(cur_path, larry.buf.text(), false)
  end
  state.pending_syncs = {}
end

-- ── Server Lifecycle ──

local function stop_server(quiet)
  state.stopping = true
  if state.client then
    pcall(function()
      state.client:stop()
    end)
  end
  state.client = nil
  state.starting = false
  state.initialized = false
  state.opened_docs = {}
  state.pending_syncs = {}
  clear_all_ui_state()
  state.stopping = false
  if not quiet then
    larry.ui.set_status("Pyright stopped")
  end
end

local function ensure_server(filepath, interactive)
  if not cfg.enabled then
    if interactive then
      larry.ui.set_status("Pyright plugin is disabled in config.json")
    end
    return false
  end
  if state.client and state.client:is_running() then
    return true
  end
  if state.starting then
    return true
  end

  local root = find_project_root(filepath)
  local server_cmd = resolve_server_command(root)
  if not server_cmd then
    larry.ui.set_badge(BADGE_ID, "PY?", "yellow", 40)
    if interactive or not state.missing_notified then
      state.missing_notified = true
      larry.log("pyright-langserver not found. Install via: brew install pyright  |  npm i -g pyright  |  pip install pyright")
      larry.ui.set_status("Pyright not found — install: brew install pyright (or npm i -g pyright)")
    end
    return false
  end

  state.starting = true
  state.initialized = false
  state.root = root
  state.server_cmd = server_cmd
  state.python_path = detect_python_interpreter(root)
  state.opened_docs = {}
  larry.ui.set_badge(BADGE_ID, "PY…", "yellow", 40)

  local client, err = larry.lsp.start({
    name = CLIENT_NAME,
    cmd = server_cmd,
    args = cfg.args,
    root = root,
  })
  if err or not client then
    state.starting = false
    larry.ui.set_badge(BADGE_ID, "PY!", "red", 40)
    larry.log("failed to start " .. server_cmd .. ": " .. tostring(err))
    larry.ui.set_status("Pyright start failed: " .. tostring(err))
    return false
  end

  state.client = client
  larry.log("started " .. server_cmd .. " (root=" .. root .. ", python=" .. (state.python_path ~= "" and state.python_path or "auto") .. ")")

  client:on_notification("textDocument/publishDiagnostics", handle_publish_diagnostics)

  client:on_notification("window/logMessage", function(params)
    if type(params) == "table" and type(params.message) == "string" then
      larry.log("[server] " .. params.message)
    end
  end)

  client:on_exit(function(exit_err)
    local was_stopping = state.stopping
    state.client = nil
    state.starting = false
    state.initialized = false
    state.opened_docs = {}
    if not was_stopping then
      larry.ui.set_badge(BADGE_ID, "PY!", "red", 40)
      larry.log("pyright exited unexpectedly: " .. tostring(exit_err or "eof"))
    end
  end)

  local root_uri = larry.lsp.path_to_uri(root)
  local init_params = {
    processId = nil,
    clientInfo = { name = "larry", version = "1.0.0" },
    rootPath = root,
    rootUri = root_uri,
    workspaceFolders = {
      {
        uri = root_uri,
        name = larry.fs.basename(root),
      },
    },
    initializationOptions = build_python_settings(),
    capabilities = {
      workspace = {
        configuration = true,
        didChangeConfiguration = { dynamicRegistration = false },
        workspaceFolders = true,
      },
      textDocument = {
        synchronization = {
          dynamicRegistration = false,
          willSave = false,
          willSaveWaitUntil = false,
          didSave = true,
        },
        publishDiagnostics = {
          relatedInformation = true,
          tagSupport = { valueSet = { 1, 2 } },
        },
        hover = {
          contentFormat = { "markdown", "plaintext" },
        },
        definition = {
          linkSupport = true,
        },
        typeDefinition = {
          linkSupport = true,
        },
        references = {},
        documentSymbol = {
          hierarchicalDocumentSymbolSupport = true,
        },
        completion = {
          completionItem = {
            snippetSupport = false,
            documentationFormat = { "markdown", "plaintext" },
          },
        },
        signatureHelp = {
          signatureInformation = {
            documentationFormat = { "markdown", "plaintext" },
            parameterInformation = { labelOffsetSupport = false },
          },
        },
      },
    },
  }

  local _, req_err = client:request("initialize", init_params, function(result, rpc_err)
    state.starting = false
    if rpc_err then
      larry.ui.set_badge(BADGE_ID, "PY!", "red", 40)
      larry.log("initialize error: " .. tostring(rpc_err.message or rpc_err))
      larry.ui.set_status("Pyright init failed")
      return
    end
    state.initialized = true
    client:notify("initialized", {})
    client:notify("workspace/didChangeConfiguration", {
      settings = build_python_settings(),
    })
    larry.ui.set_badge(BADGE_ID, "PY", "green", 40)
    larry.log("pyright initialized")
    flush_pending_syncs()
  end)

  if req_err then
    state.starting = false
    larry.ui.set_badge(BADGE_ID, "PY!", "red", 40)
    larry.log("initialize request failed: " .. tostring(req_err))
    return false
  end

  return true
end

-- ── Guard Helper for Interactive Requests ──

local function prepare_python_request()
  local path = larry.buf.filepath()
  local ft = larry.buf.filetype()
  if not H.is_python_file(ft, path) then
    larry.ui.set_status("Pyright: current file is not Python")
    return nil
  end
  if path == "" then
    larry.ui.set_status("Pyright: save file first")
    return nil
  end
  if not ensure_server(path, true) then
    return nil
  end
  if not state.initialized then
    larry.ui.set_status("Pyright is still initializing...")
    return nil
  end

  sync_document(path, larry.buf.text(), false)
  local line, col = larry.cursor.get()
  return {
    path = path,
    uri = larry.lsp.path_to_uri(path),
    line = line,
    col = col,
    position = H.to_lsp_position(line, col),
  }
end

-- ── Interactive LSP Commands ──

local function cmd_hover()
  local req = prepare_python_request()
  if not req then return end

  state.client:request("textDocument/hover", {
    textDocument = { uri = req.uri },
    position = req.position,
  }, function(result, rpc_err)
    if rpc_err then
      larry.ui.set_status("Pyright hover error: " .. tostring(rpc_err.message or rpc_err))
      return
    end
    local lines = H.format_hover(result)
    if not lines then
      larry.ui.set_status("Pyright: no hover info")
      return
    end
    larry.ui.show_hover("Pyright Hover", lines)
  end)
end

local function jump_to_locations(title, result, rpc_err)
  if rpc_err then
    larry.ui.set_status("Pyright error: " .. tostring(rpc_err.message or rpc_err))
    return
  end
  local locs = H.extract_locations(result, larry.lsp.uri_to_path)
  if #locs == 0 then
    larry.ui.set_status("Pyright: no results found")
    return
  end
  if #locs == 1 then
    local target = locs[1]
    local err = larry.workspace.open(target.path, target.line, target.col)
    if err then
      larry.ui.set_status("Open failed: " .. tostring(err))
    else
      larry.ui.set_status(string.format("%s:%d:%d", larry.fs.basename(target.path), target.line, target.col))
    end
    return
  end

  local items = {}
  for i, loc in ipairs(locs) do
    local preview = H.read_line_preview(loc.path, loc.line)
    local label = string.format("%s:%d:%d", larry.fs.basename(loc.path), loc.line, loc.col)
    table.insert(items, {
      id = tostring(i),
      label = label,
      detail = preview ~= "" and preview or loc.path,
      path = loc.path,
      line = loc.line,
      col = loc.col,
    })
  end
  larry.ui.show_picker(title, items)
end

local function cmd_definition()
  local req = prepare_python_request()
  if not req then return end

  state.client:request("textDocument/definition", {
    textDocument = { uri = req.uri },
    position = req.position,
  }, function(result, rpc_err)
    jump_to_locations("Pyright Definitions", result, rpc_err)
  end)
end

local function cmd_type_definition()
  local req = prepare_python_request()
  if not req then return end

  state.client:request("textDocument/typeDefinition", {
    textDocument = { uri = req.uri },
    position = req.position,
  }, function(result, rpc_err)
    jump_to_locations("Pyright Type Definitions", result, rpc_err)
  end)
end

local function cmd_references()
  local req = prepare_python_request()
  if not req then return end

  state.client:request("textDocument/references", {
    textDocument = { uri = req.uri },
    position = req.position,
    context = { includeDeclaration = true },
  }, function(result, rpc_err)
    if rpc_err then
      larry.ui.set_status("Pyright references error: " .. tostring(rpc_err.message or rpc_err))
      return
    end
    local locs = H.extract_locations(result, larry.lsp.uri_to_path)
    if #locs == 0 then
      larry.ui.set_status("Pyright: no references found")
      return
    end
    local items = {}
    for i, loc in ipairs(locs) do
      local preview = H.read_line_preview(loc.path, loc.line)
      table.insert(items, {
        id = tostring(i),
        label = string.format("%s:%d:%d", larry.fs.basename(loc.path), loc.line, loc.col),
        detail = preview ~= "" and preview or loc.path,
        path = loc.path,
        line = loc.line,
        col = loc.col,
      })
    end
    larry.ui.show_picker(string.format("Pyright References (%d)", #items), items)
  end)
end

local function cmd_document_symbols()
  local req = prepare_python_request()
  if not req then return end

  state.client:request("textDocument/documentSymbol", {
    textDocument = { uri = req.uri },
  }, function(result, rpc_err)
    if rpc_err then
      larry.ui.set_status("Pyright symbols error: " .. tostring(rpc_err.message or rpc_err))
      return
    end
    local items = H.flatten_symbols(result, req.path, larry.lsp.uri_to_path)
    if #items == 0 then
      larry.ui.set_status("Pyright: no symbols found")
      return
    end
    larry.ui.show_picker(string.format("Python Symbols — %s", larry.fs.basename(req.path)), items)
  end)
end

local function request_completions(manual)
  local req
  if manual then
    req = prepare_python_request()
  else
    if not cfg.auto_complete or not state.client or not state.initialized or not state.client:is_running() then
      return
    end
    local path = larry.buf.filepath()
    local ft = larry.buf.filetype()
    if not H.is_python_file(ft, path) or path == "" then
      return
    end
    local line, col = larry.cursor.get()
    local line_text = larry.buf.line(line)
    if type(line_text) ~= "string" or col <= 1 then
      return
    end
    -- Skip inside comments
    local before_cursor = line_text:sub(1, col - 1)
    if before_cursor:find("#", 1, true) then
      return
    end
    local prev_char = before_cursor:sub(-1)
    local prefix_start = H.identifier_prefix_start(line_text, col)
    local prefix_len = col - prefix_start
    local is_dot_trigger = (prev_char == ".")
    if not is_dot_trigger and prefix_len < cfg.auto_complete_min_chars then
      return
    end
    req = {
      path = path,
      uri = larry.lsp.path_to_uri(path),
      line = line,
      col = col,
      position = H.to_lsp_position(line, col),
      trigger_kind = is_dot_trigger and 2 or 1,
      trigger_char = is_dot_trigger and "." or nil,
    }
  end
  if not req then return end

  local snapshot_line = req.line
  local snapshot_col = req.col
  local line_text = larry.buf.line(snapshot_line)
  local prefix_start = H.identifier_prefix_start(line_text, snapshot_col)

  state.completion_seq = state.completion_seq + 1
  local seq = state.completion_seq

  local ctx = { triggerKind = req.trigger_kind or 1 }
  if req.trigger_char then
    ctx.triggerCharacter = req.trigger_char
  end

  state.client:request("textDocument/completion", {
    textDocument = { uri = req.uri },
    position = req.position,
    context = ctx,
  }, function(result, rpc_err)
    if seq ~= state.completion_seq then
      return
    end
    if rpc_err then
      if manual then
        larry.ui.set_status("Pyright completion error: " .. tostring(rpc_err.message or rpc_err))
      end
      return
    end

    -- Ensure cursor is still on the same file & line before popping up
    local cur_path = larry.buf.filepath()
    local cur_line, cur_col = larry.cursor.get()
    if cur_path ~= req.path or cur_line ~= snapshot_line or cur_col < prefix_start then
      return
    end

    local items = H.extract_completions(result)
    if #items == 0 then
      if manual then
        larry.ui.set_status("Pyright: no completions")
      end
      return
    end

    -- Prefer Larry's native cursor-anchored floating completion popup
    if type(larry.ui.show_completions) == "function" then
      larry.ui.show_completions(items, {
        line = snapshot_line,
        start_col = prefix_start,
      })
      return
    end

    -- Fallback to full picker on older Larry binaries (manual trigger only)
    if not manual then
      return
    end
    local picker_items = {}
    for _, it in ipairs(items) do
      table.insert(picker_items, {
        id = it.insert_text,
        label = it.label,
        detail = it.picker_detail or it.detail,
      })
    end
    larry.ui.show_picker("Pyright Completions", picker_items, function(chosen)
      if not chosen or not chosen.id or chosen.id == "" then
        return
      end
      if cur_col > prefix_start then
        larry.buf.delete_range(snapshot_line, prefix_start, snapshot_line, cur_col)
      end
      larry.buf.insert(snapshot_line, prefix_start, chosen.id)
    end)
  end)
end

local function cmd_complete()
  request_completions(true)
end

local function cmd_signature_help()
  local req = prepare_python_request()
  if not req then return end

  state.client:request("textDocument/signatureHelp", {
    textDocument = { uri = req.uri },
    position = req.position,
  }, function(result, rpc_err)
    if rpc_err then
      larry.ui.set_status("Pyright signature error: " .. tostring(rpc_err.message or rpc_err))
      return
    end
    local lines = H.format_signature_help(result)
    if not lines then
      larry.ui.set_status("Pyright: no signature help here")
      return
    end
    larry.ui.show_hover("Pyright Signature Help", lines)
  end)
end

local function cmd_diagnostics_picker()
  local path = larry.buf.filepath()
  if path == "" then
    larry.ui.set_status("Pyright: no active file")
    return
  end
  local diags = larry.diagnostics.get(path)
  if type(diags) ~= "table" or #diags == 0 then
    larry.ui.set_status("Pyright: no diagnostics in current file")
    return
  end
  local items = {}
  for i, d in ipairs(diags) do
    local sev = (d.severity_name or "warn"):upper()
    local code = (d.code and d.code ~= "") and (" [" .. d.code .. "]") or ""
    table.insert(items, {
      id = tostring(i),
      label = string.format("[%s] %s", sev, d.message or ""),
      detail = string.format("L%d:%d%s", d.line or 1, d.col or 1, code),
      path = path,
      line = d.line or 1,
      col = d.col or 1,
    })
  end
  larry.ui.show_picker(string.format("Pyright Diagnostics (%d)", #items), items)
end

local function cmd_status()
  local running = state.client ~= nil and state.client:is_running()
  local status_label = "Stopped"
  if running and state.initialized then
    status_label = "Running (initialized)"
  elseif running or state.starting then
    status_label = "Starting..."
  end

  local open_count = 0
  for _ in pairs(state.opened_docs) do
    open_count = open_count + 1
  end

  local total_errs, total_warns = 0, 0
  for _, c in pairs(state.diag_counts) do
    total_errs = total_errs + (c.errors or 0)
    total_warns = total_warns + (c.warnings or 0)
  end

  local lines = {
    "Status:         " .. status_label,
    "Server binary:  " .. (state.server_cmd ~= "" and state.server_cmd or "(not started)"),
    "Project root:   " .. (state.root ~= "" and state.root or "(none)"),
    "Python path:    " .. (state.python_path ~= "" and state.python_path or "(auto)"),
    "Type checking:  " .. cfg.type_checking_mode,
    "Diagnostic mode:" .. " " .. cfg.diagnostic_mode,
    "Synced files:   " .. tostring(open_count),
    string.format("Diagnostics:    %d errors, %d warnings", total_errs, total_warns),
    "",
    "Shortcuts:",
    "  Alt+K  Hover docs          Alt+D  Go to definition",
    "  Alt+R  Find references     Alt+S  Document symbols",
    "  Alt+J  Code completions    Alt+P  All Pyright commands",
  }
  larry.ui.show_panel("Pyright LSP Status", lines)
end

local function cmd_restart()
  stop_server(true)
  state.missing_notified = false
  local path = larry.buf.filepath()
  if ensure_server(path, true) then
    if H.is_python_file(larry.buf.filetype(), path) and path ~= "" then
      state.pending_syncs[path] = true
    end
    larry.ui.set_status("Pyright restarting...")
  end
end

-- ── Lifecycle Hooks ──

local function on_python_buffer(is_save)
  if not cfg.enabled then
    return
  end
  local path = larry.buf.filepath()
  local ft = larry.buf.filetype()
  if not H.is_python_file(ft, path) or path == "" then
    return
  end
  if ensure_server(path) then
    sync_document(path, larry.buf.text(), is_save)
  end
end

larry.on("init", function()
  on_python_buffer(false)
end)

larry.on("file_open", function()
  on_python_buffer(false)
end)

larry.on("tab_switch", function()
  on_python_buffer(false)
end)

larry.on("buffer_change", function()
  on_python_buffer(false)
  request_completions(false)
end)

larry.on("after_save", function()
  on_python_buffer(true)
end)

larry.on("quit", function()
  stop_server(true)
end)

-- ── Commands & Keymaps ──

local function km(name, default_key)
  local v = cfg.keymaps[name]
  if v == false or v == "" then
    return ""
  end
  if type(v) == "string" then
    return v
  end
  return default_key
end

larry.cmd.register("pyright.hover", {
  title = "Hover Documentation",
  description = "Show Python type info and docstring at cursor",
  category = "Python LSP",
  key = km("hover", "alt+k"),
}, cmd_hover)

larry.cmd.register("pyright.definition", {
  title = "Go to Definition",
  description = "Jump to Python symbol definition",
  category = "Python LSP",
  key = km("definition", "alt+d"),
}, cmd_definition)

larry.cmd.register("pyright.type_definition", {
  title = "Go to Type Definition",
  description = "Jump to Python type definition",
  category = "Python LSP",
  key = km("type_definition", ""),
}, cmd_type_definition)

larry.cmd.register("pyright.references", {
  title = "Find References",
  description = "List all workspace references to symbol at cursor",
  category = "Python LSP",
  key = km("references", "alt+r"),
}, cmd_references)

larry.cmd.register("pyright.symbols", {
  title = "Document Symbols",
  description = "Outline classes, methods, functions, and variables",
  category = "Python LSP",
  key = km("symbols", "alt+s"),
}, cmd_document_symbols)

larry.cmd.register("pyright.complete", {
  title = "Code Completions",
  description = "Show Pyright completions and insert at cursor",
  category = "Python LSP",
  key = km("complete", "alt+j"),
}, cmd_complete)

larry.cmd.register("pyright.signature", {
  title = "Signature Help",
  description = "Show active function call signature and parameters",
  category = "Python LSP",
  key = km("signature", ""),
}, cmd_signature_help)

larry.cmd.register("pyright.diagnostics", {
  title = "Show Python Diagnostics",
  description = "Open picker with Pyright errors and warnings in current file",
  category = "Python LSP",
  key = km("diagnostics", ""),
}, cmd_diagnostics_picker)

larry.cmd.register("pyright.status", {
  title = "Pyright LSP Status",
  description = "Show Pyright server state, Python interpreter, and diagnostics summary",
  category = "Python LSP",
}, cmd_status)

larry.cmd.register("pyright.restart", {
  title = "Restart Pyright Server",
  description = "Restart pyright-langserver and resync open Python files",
  category = "Python LSP",
}, cmd_restart)

larry.cmd.register("pyright.stop", {
  title = "Stop Pyright Server",
  description = "Shut down pyright-langserver and clear diagnostics",
  category = "Python LSP",
}, function()
  stop_server(false)
end)
