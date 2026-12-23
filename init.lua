-- pyright: Python LSP plugin for Larry powered by Pyright (or BasedPyright).
--
-- Features:
--   • Live type checking & diagnostics (inline underlines, status bar counts, gutter signs)
--   • Incremental document sync & LRU open-document management for low latency
--   • Auto-import completions (applies additionalTextEdits & completionItem/resolve)
--   • Hover documentation (Alt+K)
--   • Go to definition (Alt+D) & Go to type definition
--   • Find references picker with cached code previews (Alt+R)
--   • Document symbols outline picker (Alt+S)
--   • Smart debounced floating completions with request cancellation (Alt+J)
--   • Signature help & diagnostics picker via Command Palette (Alt+P / F1)
--   • Non-blocking project root & Python virtualenv (.venv / venv) discovery

local H = require("helpers")

larry.plugin({
  name = "pyright",
  version = "1.1.0",
  description = "Python LSP powered by Pyright (diagnostics, hover, definitions, references, symbols, completions & auto-import)",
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
  auto_import_completions = (user_cfg.auto_import_completions ~= false),
  indexing = (user_cfg.indexing ~= false),
  extra_paths = user_cfg.extra_paths or {},
  show_gutter_signs = (user_cfg.show_gutter_signs ~= false),
  auto_complete = (user_cfg.auto_complete ~= false),
  auto_complete_min_chars = tonumber(user_cfg.auto_complete_min_chars) or 2,
  auto_complete_debounce_ms = tonumber(user_cfg.auto_complete_debounce_ms) or 120,
  max_completion_items = tonumber(user_cfg.max_completion_items) or 60,
  max_diagnostics = tonumber(user_cfg.max_diagnostics) or 500,
  max_open_docs = tonumber(user_cfg.max_open_docs) or 12,
  debug = (user_cfg.debug == true),
  keymaps = type(user_cfg.keymaps) == "table" and user_cfg.keymaps or {},
}

local state = {
  client = nil,
  starting = false,
  initialized = false,
  sync_kind = 1,            -- 1 = Full, 2 = Incremental (detected from server capabilities)
  resolve_provider = false, -- true when server supports completionItem/resolve
  root = "",
  server_cmd = "",
  python_path = "",
  missing_notified = false,
  stopping = false,
  access_seq = 0,
  opened_docs = {},         -- uri -> { path, version, text, last_used }
  pending_syncs = {},       -- path -> true (queued while initialize is in-flight)
  diag_counts = {},         -- path -> { errors, warnings, total }
  root_cache = {},          -- dir -> root
  cmd_cache = {},           -- root -> cmd or false
  completion_seq = 0,
  completion_timer = nil,
  inflight_completion_id = nil,
  last_completion = nil,    -- { path, line, start_col, prefix, is_incomplete }
  just_accepted = nil,      -- { path, line, col, line_text }
  last_line_lens = {},      -- "path:line" -> #line_text
}

-- ── Environment & Binary Discovery (Cached, Non-Blocking) ──

local function find_project_root(filepath)
  if type(filepath) == "string" and filepath ~= "" then
    local start_dir = larry.fs.dirname(filepath)
    if start_dir and start_dir ~= "" then
      local cached = state.root_cache[start_dir]
      if cached then
        return cached
      end
      local dir = start_dir
      local prev = ""
      while dir and dir ~= "" and dir ~= prev do
        for _, marker in ipairs(ROOT_MARKERS) do
          if larry.fs.exists(larry.fs.join(dir, marker)) then
            state.root_cache[start_dir] = dir
            return dir
          end
        end
        prev = dir
        dir = larry.fs.dirname(dir)
      end
      local ws = larry.workspace.root()
      local fallback = (ws and ws ~= "") and ws or start_dir
      state.root_cache[start_dir] = fallback
      return fallback
    end
  end
  local ws = larry.workspace.root()
  if ws and ws ~= "" then
    return ws
  end
  return "."
end

-- Fast, non-blocking virtualenv / interpreter detection.
-- Never invokes synchronous subprocesses on the UI thread; if no local venv is
-- found, Pyright discovers the system Python asynchronously on its own.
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

  local active_venv = os.getenv("VIRTUAL_ENV")
  if type(active_venv) == "string" and active_venv ~= "" then
    local unix_py = larry.fs.join(active_venv, "bin", "python")
    if larry.fs.exists(unix_py) then
      return unix_py
    end
    local win_py = larry.fs.join(active_venv, "Scripts", "python.exe")
    if larry.fs.exists(win_py) then
      return win_py
    end
  end

  local conda_prefix = os.getenv("CONDA_PREFIX")
  if type(conda_prefix) == "string" and conda_prefix ~= "" then
    local unix_py = larry.fs.join(conda_prefix, "bin", "python")
    if larry.fs.exists(unix_py) then
      return unix_py
    end
    local win_py = larry.fs.join(conda_prefix, "python.exe")
    if larry.fs.exists(win_py) then
      return win_py
    end
  end

  return ""
end

local function resolve_server_command(root)
  local cached = state.cmd_cache[root]
  if cached ~= nil then
    return cached or nil
  end

  local found = nil

  if cfg.cmd ~= "" then
    if larry.fs.exists(cfg.cmd) or larry.exec.has(cfg.cmd) then
      found = cfg.cmd
    end
    state.cmd_cache[root] = found or false
    return found
  end

  -- Check project-local virtualenvs first
  local venv_dirs = { ".venv", "venv", ".env", "env" }
  local bin_names = { "pyright-langserver", "basedpyright-langserver" }
  for _, vdir in ipairs(venv_dirs) do
    for _, bname in ipairs(bin_names) do
      local candidate = larry.fs.join(root, vdir, "bin", bname)
      if larry.fs.exists(candidate) then
        state.cmd_cache[root] = candidate
        return candidate
      end
      local win_candidate = larry.fs.join(root, vdir, "Scripts", bname .. ".exe")
      if larry.fs.exists(win_candidate) then
        state.cmd_cache[root] = win_candidate
        return win_candidate
      end
    end
  end

  -- Check PATH
  for _, bname in ipairs(bin_names) do
    if larry.exec.has(bname) then
      state.cmd_cache[root] = bname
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
          state.cmd_cache[root] = candidate
          return candidate
        end
      end
    end
  end

  state.cmd_cache[root] = false
  return nil
end

local function build_python_settings()
  local analysis = {
    autoSearchPaths = cfg.auto_search_paths,
    useLibraryCodeForTypes = cfg.use_library_code_for_types,
    autoImportCompletions = cfg.auto_import_completions,
    indexing = cfg.indexing,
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
  local raw_count = (type(raw) == "table") and #raw or 0

  -- Fast no-op when server publishes empty diagnostics for an already-clean file
  local prev = state.diag_counts[path]
  if raw_count == 0 and prev and prev.total == 0 then
    return
  end

  local diags = {}
  local errs, warns = 0, 0
  local limit = math.min(raw_count, cfg.max_diagnostics)

  for i = 1, limit do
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

      diags[#diags + 1] = {
        line = start_line,
        col = start_col,
        end_col = item_end_col,
        severity = sev,
        source = src,
        code = code_str,
        message = tostring(d.message or ""),
      }
    end
  end

  state.diag_counts[path] = { errors = errs, warnings = warns, total = #diags }
  -- Note: Larry automatically synthesizes diagnostic gutter signs (●, ▲, ℹ) from
  -- larry.diagnostics.set(), so we avoid a redundant larry.gutter.set() pass.
  larry.diagnostics.set(path, NAMESPACE, diags)
end

local function clear_all_ui_state()
  larry.diagnostics.clear("", NAMESPACE)
  larry.gutter.clear("", NAMESPACE)
  larry.ui.clear_badge(BADGE_ID)
  state.diag_counts = {}
end

-- ── Completion Cancellation Helper ──

local function cancel_pending_completion()
  if state.completion_timer ~= nil then
    larry.timer.cancel(state.completion_timer)
    state.completion_timer = nil
  end
  if state.inflight_completion_id ~= nil and state.client and state.client:is_running() then
    pcall(function()
      state.client:notify("$/cancelRequest", { id = state.inflight_completion_id })
    end)
    state.inflight_completion_id = nil
  end
end

-- ── Document Sync (Incremental + LRU Eviction) ──

local function evict_lru_docs(keep_uri)
  local max_docs = cfg.max_open_docs
  if max_docs <= 0 or not state.client or not state.client:is_running() then
    return
  end

  local count = 0
  for _ in pairs(state.opened_docs) do
    count = count + 1
  end

  while count > max_docs do
    local oldest_uri = nil
    local oldest_seq = nil
    for u, d in pairs(state.opened_docs) do
      if u ~= keep_uri then
        if oldest_seq == nil or (d.last_used or 0) < oldest_seq then
          oldest_uri = u
          oldest_seq = d.last_used or 0
        end
      end
    end
    if not oldest_uri then
      break
    end
    state.opened_docs[oldest_uri] = nil
    count = count - 1
    pcall(function()
      state.client:notify("textDocument/didClose", {
        textDocument = { uri = oldest_uri },
      })
    end)
  end
end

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

  state.access_seq = state.access_seq + 1

  if not doc then
    if text == nil then
      text = larry.buf.text()
    end
    state.opened_docs[uri] = {
      path = path,
      version = 1,
      text = text,
      last_used = state.access_seq,
    }
    state.client:notify("textDocument/didOpen", {
      textDocument = {
        uri = uri,
        languageId = "python",
        version = 1,
        text = text,
      },
    })
    evict_lru_docs(uri)
  else
    doc.last_used = state.access_seq
    if text ~= nil and doc.text ~= text then
      local change
      if state.sync_kind == 2 then
        change = H.compute_incremental_change(doc.text, text)
      else
        change = { text = text }
      end
      if change ~= nil then
        doc.version = doc.version + 1
        doc.text = text
        state.client:notify("textDocument/didChange", {
          textDocument = {
            uri = uri,
            version = doc.version,
          },
          contentChanges = { change },
        })
      end
    end
  end

  if is_save then
    state.client:notify("textDocument/didSave", {
      textDocument = { uri = uri },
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
  cancel_pending_completion()
  if state.client then
    pcall(function()
      state.client:stop()
    end)
  end
  state.client = nil
  state.starting = false
  state.initialized = false
  state.sync_kind = 1
  state.resolve_provider = false
  state.opened_docs = {}
  state.pending_syncs = {}
  state.last_completion = nil
  state.just_accepted = nil
  state.last_line_lens = {}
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
  state.sync_kind = 1
  state.resolve_provider = false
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

  -- Only subscribe to window/logMessage in debug mode so server log bursts
  -- never wake Bubble Tea's UI loop or trigger unnecessary screen redraws.
  if cfg.debug then
    client:on_notification("window/logMessage", function(params)
      if type(params) == "table" and type(params.message) == "string" then
        larry.log("[server] " .. params.message)
      end
    end)
  end

  client:on_exit(function(exit_err)
    local was_stopping = state.stopping
    cancel_pending_completion()
    state.client = nil
    state.starting = false
    state.initialized = false
    state.sync_kind = 1
    state.resolve_provider = false
    state.opened_docs = {}
    if not was_stopping then
      larry.ui.set_badge(BADGE_ID, "PY!", "red", 40)
      larry.log("pyright exited unexpectedly: " .. tostring(exit_err or "eof"))
    end
  end)

  local root_uri = larry.lsp.path_to_uri(root)
  local init_params = {
    processId = nil,
    clientInfo = { name = "larry", version = "1.1.0" },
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
        -- IMPORTANT: Keep configuration = false so Pyright consumes settings from
        -- workspace/didChangeConfiguration instead of issuing server->client
        -- workspace/configuration requests (which Larry's LSPClient replies null to).
        configuration = false,
        applyEdit = false,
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
            labelDetailsSupport = true,
            documentationFormat = { "markdown", "plaintext" },
            resolveSupport = {
              properties = { "documentation", "detail", "additionalTextEdits" },
            },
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

    if type(result) == "table" and type(result.capabilities) == "table" then
      local caps = result.capabilities
      local tds = caps.textDocumentSync
      if type(tds) == "number" then
        state.sync_kind = tds
      elseif type(tds) == "table" then
        state.sync_kind = tonumber(tds.change) or 1
      end
      if type(caps.completionProvider) == "table" then
        state.resolve_provider = (caps.completionProvider.resolveProvider == true)
      end
    end

    state.initialized = true
    client:notify("initialized", {})
    client:notify("workspace/didChangeConfiguration", {
      settings = build_python_settings(),
    })
    larry.ui.set_badge(BADGE_ID, "PY", "green", 40)
    larry.log(string.format("pyright initialized (sync=%s, resolve=%s)", state.sync_kind == 2 and "incremental" or "full", tostring(state.resolve_provider)))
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
  local line_text = larry.buf.line(line)
  return {
    path = path,
    uri = larry.lsp.path_to_uri(path),
    line = line,
    col = col,
    line_text = line_text,
    position = H.to_lsp_position(line, col, line_text),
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

  local file_cache = {}
  local items = {}
  for i, loc in ipairs(locs) do
    local preview = H.read_line_preview(loc.path, loc.line, file_cache)
    local label = string.format("%s:%d:%d", larry.fs.basename(loc.path), loc.line, loc.col)
    items[#items + 1] = {
      id = tostring(i),
      label = label,
      detail = preview ~= "" and preview or loc.path,
      path = loc.path,
      line = loc.line,
      col = loc.col,
    }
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
    local file_cache = {}
    local items = {}
    for i, loc in ipairs(locs) do
      local preview = H.read_line_preview(loc.path, loc.line, file_cache)
      items[#items + 1] = {
        id = tostring(i),
        label = string.format("%s:%d:%d", larry.fs.basename(loc.path), loc.line, loc.col),
        detail = preview ~= "" and preview or loc.path,
        path = loc.path,
        line = loc.line,
        col = loc.col,
      }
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

-- ── Completions & Auto-Import Application ──

local function record_just_accepted(path)
  local l, c = larry.cursor.get()
  local lt = larry.buf.line(l)
  state.just_accepted = {
    path = path,
    line = l,
    col = c,
    line_text = lt,
  }
  state.last_completion = nil
  state.last_line_lens[path .. ":" .. tostring(l)] = #lt
end

local function find_matching_entry(entries, chosen)
  if type(entries) ~= "table" or type(chosen) ~= "table" then
    return nil
  end
  local c_label = chosen.label or ""
  local c_detail = chosen.detail or ""
  local c_insert = chosen.insert_text or chosen.id or ""
  local c_kind = chosen.kind or ""

  -- 1. Exact match on label + detail + insert_text + kind
  for i = 1, #entries do
    local e = entries[i]
    if e.label == c_label and e.detail == c_detail and e.insert_text == c_insert and (c_kind == "" or e.kind == c_kind) then
      return e
    end
  end
  -- 2. Fallback match on label + insert_text
  for i = 1, #entries do
    local e = entries[i]
    if e.label == c_label and e.insert_text == c_insert then
      return e
    end
  end
  -- 3. Fallback match on label
  for i = 1, #entries do
    local e = entries[i]
    if e.label == c_label then
      return e
    end
  end
  return nil
end

local function format_auto_import_status(entry)
  if type(entry.raw) == "table" and type(entry.raw.data) == "table" and type(entry.raw.data.autoImportText) == "string" then
    local clean = H.trim(entry.raw.data.autoImportText:gsub("`+", ""))
    if clean ~= "" then
      return "Auto-imported: " .. clean
    end
  end
  if entry.detail and entry.detail ~= "" then
    return "Auto-imported " .. entry.label .. " (" .. entry.detail .. ")"
  end
  return "Auto-imported " .. entry.label
end

local function apply_additional_edits_only(expected_path, additional_edits, entry)
  if type(additional_edits) ~= "table" or #additional_edits == 0 then
    return
  end
  if larry.buf.filepath() ~= expected_path then
    return
  end
  local cur_l, cur_c = larry.cursor.get()
  local cur_text = larry.buf.text()
  local new_text, new_l, new_c = H.apply_text_edits(cur_text, additional_edits, cur_l, cur_c)
  if new_text ~= cur_text then
    larry.buf.set_text(new_text)
    larry.cursor.set(new_l, new_c)
    record_just_accepted(expected_path)
    sync_document(expected_path, new_text, false)
    larry.ui.set_status(format_auto_import_status(entry))
  end
end

local function apply_completion_entry(entry, expected_path, prefix_start)
  if not entry or larry.buf.filepath() ~= expected_path then
    return
  end

  cancel_pending_completion()

  local cur_line, cur_col = larry.cursor.get()
  local line_text = larry.buf.line(cur_line)
  local rep_start_col = prefix_start
  local rep_end_col = cur_col

  local raw = entry.raw
  if type(raw) == "table" and type(raw.textEdit) == "table" and type(raw.textEdit.range) == "table" then
    local te_range = raw.textEdit.range
    if type(te_range.start) == "table" and type(te_range["end"]) == "table" then
      local te_s_line = (tonumber(te_range.start.line) or -1) + 1
      local te_e_line = (tonumber(te_range["end"].line) or -1) + 1
      if te_s_line == cur_line and te_e_line == cur_line then
        local te_start_col = H.utf16_to_rune_col(line_text, te_range.start.character)
        local te_end_col = H.utf16_to_rune_col(line_text, te_range["end"].character)
        if te_start_col < rep_start_col then
          rep_start_col = te_start_col
        end
        if te_start_col <= cur_col then
          rep_start_col = te_start_col
        end
        if te_end_col > rep_end_col then
          rep_end_col = te_end_col
        end
      end
    end
  end

  if rep_start_col < 1 then rep_start_col = 1 end
  if rep_end_col < rep_start_col then rep_end_col = rep_start_col end

  local insert_text = entry.insert_text or entry.label or ""

  -- Case 1: Inline additionalTextEdits (e.g. Pyright auto-import) -> single atomic buffer update
  if entry.has_additional_edits and type(raw) == "table" and type(raw.additionalTextEdits) == "table" and #raw.additionalTextEdits > 0 then
    local main_edit = {
      range = {
        start = H.to_lsp_position(cur_line, rep_start_col, line_text),
        ["end"] = H.to_lsp_position(cur_line, rep_end_col, line_text),
      },
      newText = insert_text,
    }
    local all_edits = { main_edit }
    for i = 1, #raw.additionalTextEdits do
      all_edits[#all_edits + 1] = raw.additionalTextEdits[i]
    end

    local cur_text = larry.buf.text()
    local new_text, new_l, new_c = H.apply_text_edits(cur_text, all_edits, cur_line, cur_col)
    larry.buf.set_text(new_text)
    larry.cursor.set(new_l, new_c)
    record_just_accepted(expected_path)
    sync_document(expected_path, new_text, false)
    larry.ui.set_status(format_auto_import_status(entry))
    return
  end

  -- Case 2: Standard completion (fast O(1) in-place edit, no full-buffer copy)
  if rep_end_col > rep_start_col then
    larry.buf.delete_range(cur_line, rep_start_col, cur_line, rep_end_col)
  end
  if insert_text ~= "" then
    larry.buf.insert(cur_line, rep_start_col, insert_text)
  end
  record_just_accepted(expected_path)
  sync_document(expected_path, larry.buf.text(), false)

  -- Case 3: Deferred auto-import via completionItem/resolve (e.g. BasedPyright / lazy servers)
  -- Only resolve when additionalTextEdits is nil (an explicit empty {} means no import needed).
  if state.resolve_provider and entry.is_auto_import and type(raw) == "table" and raw.additionalTextEdits == nil
     and state.client and state.client:is_running() then
    state.client:request("completionItem/resolve", raw, function(resolved, rpc_err)
      if rpc_err or type(resolved) ~= "table" then
        return
      end
      if type(resolved.additionalTextEdits) == "table" and #resolved.additionalTextEdits > 0 then
        apply_additional_edits_only(expected_path, resolved.additionalTextEdits, entry)
      end
    end)
  end
end

local function send_completion_request(req, manual)
  if not req or not state.client or not state.initialized or not state.client:is_running() then
    return
  end

  cancel_pending_completion()

  local snapshot_line = req.line
  local prefix_start = req.prefix_start_col or H.identifier_prefix_start(req.line_text, req.col)

  state.completion_seq = state.completion_seq + 1
  local seq = state.completion_seq

  local ctx = { triggerKind = req.trigger_kind or 1 }
  if req.trigger_char then
    ctx.triggerCharacter = req.trigger_char
  end

  local req_id = state.client:request("textDocument/completion", {
    textDocument = { uri = req.uri },
    position = req.position,
    context = ctx,
  }, function(result, rpc_err)
    if state.inflight_completion_id == req_id then
      state.inflight_completion_id = nil
    end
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

    local cur_line_text = larry.buf.line(cur_line)
    local cur_prefix = ""
    if cur_col > prefix_start then
      local s_byte = H.rune_to_byte_offset(cur_line_text, prefix_start)
      local e_byte = H.rune_to_byte_offset(cur_line_text, cur_col) - 1
      if e_byte >= s_byte then
        cur_prefix = cur_line_text:sub(s_byte, e_byte)
      end
    end

    local ui_items, entries, is_incomplete = H.extract_completions(result, cur_prefix, cfg.max_completion_items)
    state.last_completion = {
      path = req.path,
      line = snapshot_line,
      start_col = prefix_start,
      prefix = cur_prefix,
      is_incomplete = is_incomplete,
    }

    if #ui_items == 0 then
      if manual then
        larry.ui.set_status("Pyright: no completions")
      end
      return
    end

    -- Workaround for Larry binaries that invoke show_completions / show_picker
    -- callbacks outside plugin.Manager.withAPI (where m.activeAPI is nil and
    -- larry.buf.* calls become no-ops). Deferring 1ms runs inside HandleAsyncEvent
    -- with a live EditorAPI bound.
    local function run_with_editor_api(fn)
      if larry.buf.filepath() ~= "" then
        fn()
      else
        larry.timer.after(1, fn)
      end
    end

    local function on_select(chosen)
      local matched = find_matching_entry(entries, chosen)
      if matched then
        run_with_editor_api(function()
          apply_completion_entry(matched, req.path, prefix_start)
        end)
      end
    end

    -- Prefer Larry's native cursor-anchored floating completion popup with custom accept callback
    if type(larry.ui.show_completions) == "function" then
      larry.ui.show_completions(ui_items, {
        line = snapshot_line,
        start_col = prefix_start,
      }, on_select)
      return
    end

    -- Fallback to full picker on older Larry binaries (manual trigger only)
    if not manual then
      return
    end
    local picker_items = {}
    for i = 1, #entries do
      local e = entries[i]
      picker_items[i] = {
        id = tostring(i),
        label = e.label,
        detail = e.picker_detail or e.detail,
      }
    end
    larry.ui.show_picker("Pyright Completions", picker_items, function(chosen)
      if not chosen or not chosen.id then
        return
      end
      local idx = tonumber(chosen.id)
      local matched = idx and entries[idx] or find_matching_entry(entries, chosen)
      if matched then
        run_with_editor_api(function()
          apply_completion_entry(matched, req.path, prefix_start)
        end)
      end
    end)
  end)

  if req_id then
    state.inflight_completion_id = req_id
  end
end

local function schedule_auto_completions()
  cancel_pending_completion()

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

  -- Do not immediately re-open completions on the token we just accepted
  if state.just_accepted then
    local ja = state.just_accepted
    state.just_accepted = nil
    if ja.path == path and ja.line == line and ja.col == col and ja.line_text == line_text then
      return
    end
  end

  -- Track line length so backspacing / deleting text doesn't spam completions
  local len_key = path .. ":" .. tostring(line)
  local prev_len = state.last_line_lens[len_key]
  local cur_len = #line_text
  state.last_line_lens[len_key] = cur_len
  if prev_len ~= nil and cur_len < prev_len then
    state.last_completion = nil
    return
  end

  local ctx = H.analyze_completion_context(line_text, col, cfg.auto_complete_min_chars)
  if not ctx then
    state.last_completion = nil
    return
  end

  -- If we already have a complete (non-incomplete) completion result for this
  -- exact prefix start and the user simply typed more characters, let Larry's
  -- native Go prefix filter handle it without round-tripping to Pyright.
  local lc = state.last_completion
  if lc and not lc.is_incomplete
     and lc.path == path and lc.line == line and lc.start_col == ctx.prefix_start_col
     and ctx.trigger_char == nil
     and #ctx.prefix >= #lc.prefix
     and ctx.prefix:sub(1, #lc.prefix) == lc.prefix then
    return
  end

  local delay = cfg.auto_complete_debounce_ms
  if ctx.trigger_char == "." then
    delay = math.min(delay, 30)
  end

  local function fire()
    state.completion_timer = nil
    if not state.client or not state.initialized or not state.client:is_running() then
      return
    end
    local cur_path = larry.buf.filepath()
    if cur_path ~= path then
      return
    end
    local cur_line, cur_col = larry.cursor.get()
    if cur_line ~= line then
      return
    end
    local cur_line_text = larry.buf.line(cur_line)
    local fresh_ctx = H.analyze_completion_context(cur_line_text, cur_col, cfg.auto_complete_min_chars)
    if not fresh_ctx then
      return
    end
    send_completion_request({
      path = cur_path,
      uri = larry.lsp.path_to_uri(cur_path),
      line = cur_line,
      col = cur_col,
      line_text = cur_line_text,
      position = H.to_lsp_position(cur_line, cur_col, cur_line_text),
      trigger_kind = fresh_ctx.trigger_kind,
      trigger_char = fresh_ctx.trigger_char,
      prefix_start_col = fresh_ctx.prefix_start_col,
    }, false)
  end

  if delay <= 0 then
    fire()
  else
    state.completion_timer = larry.timer.after(delay, fire)
  end
end

local function cmd_complete()
  local req = prepare_python_request()
  if not req then return end
  req.trigger_kind = 1
  req.prefix_start_col = H.identifier_prefix_start(req.line_text, req.col)
  state.last_completion = nil
  send_completion_request(req, true)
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
    items[#items + 1] = {
      id = tostring(i),
      label = string.format("[%s] %s", sev, d.message or ""),
      detail = string.format("L%d:%d%s", d.line or 1, d.col or 1, code),
      path = path,
      line = d.line or 1,
      col = d.col or 1,
    }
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
    "Sync mode:      " .. (state.sync_kind == 2 and "incremental" or "full"),
    "Auto-imports:   " .. (cfg.auto_import_completions and "enabled" or "disabled"),
    "Type checking:  " .. cfg.type_checking_mode,
    "Diagnostic mode:" .. " " .. cfg.diagnostic_mode,
    "Synced files:   " .. tostring(open_count) .. " / " .. tostring(cfg.max_open_docs),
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
  state.root_cache = {}
  state.cmd_cache = {}
  local path = larry.buf.filepath()
  if ensure_server(path, true) then
    if H.is_python_file(larry.buf.filetype(), path) and path ~= "" then
      state.pending_syncs[path] = true
    end
    larry.ui.set_status("Pyright restarting...")
  end
end

-- ── Lifecycle Hooks ──

local function on_python_buffer(is_save, skip_if_clean_open)
  if not cfg.enabled then
    return
  end
  local path = larry.buf.filepath()
  local ft = larry.buf.filetype()
  if not H.is_python_file(ft, path) or path == "" then
    return
  end
  if not ensure_server(path) then
    return
  end

  -- Fast path on tab_switch/file_open: avoid copying the whole buffer when
  -- this document is already open in Pyright and unmodified.
  if skip_if_clean_open and not is_save and state.initialized then
    local uri = larry.lsp.path_to_uri(path)
    local doc = state.opened_docs[uri]
    if doc and not larry.buf.modified() then
      state.access_seq = state.access_seq + 1
      doc.last_used = state.access_seq
      return
    end
  end

  sync_document(path, larry.buf.text(), is_save)
end

larry.on("init", function()
  on_python_buffer(false, true)
end)

larry.on("file_open", function()
  cancel_pending_completion()
  state.last_completion = nil
  state.just_accepted = nil
  on_python_buffer(false, true)
end)

larry.on("tab_switch", function()
  cancel_pending_completion()
  state.last_completion = nil
  state.just_accepted = nil
  on_python_buffer(false, true)
end)

larry.on("buffer_change", function()
  on_python_buffer(false, false)
  schedule_auto_completions()
end)

larry.on("after_save", function()
  on_python_buffer(true, false)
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
  description = "Show Pyright completions and auto-imports at cursor",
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
