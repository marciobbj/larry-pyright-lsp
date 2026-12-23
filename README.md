# Pyright LSP Plugin for Larry

Python Language Server Protocol integration for **Larry** powered by **Pyright** (or **BasedPyright**).

## Features

- **Live Diagnostics**: Real-time type checking and error/warning reporting with inline underlines, status bar diagnostic messages, and gutter indicators (`●` error, `▲` warning, `ℹ` info).
- **Hover Documentation (`Alt+K`)**: Displays type signatures and docstrings in a floating popup.
- **Go to Definition (`Alt+D`)** & **Go to Type Definition**: Jumps directly to the definition (or opens a picker if multiple targets exist).
- **Find References (`Alt+R`)**: Lists all workspace references with cached line previews in a fuzzy picker.
- **Document Symbols (`Alt+S`)**: Fuzzy outline of classes, methods, functions, and variables in the active file.
- **Floating Code Completions & Auto-Import (`Alt+J` + Auto-Trigger)**: Small cursor-anchored popup right below/above the cursor with live prefix filtering, `↑`/`↓` navigation, `Tab`/`Enter` to accept, and `Esc` to dismiss. Automatically inserts or merges `import` / `from ... import ...` statements when accepting auto-import completions (via `additionalTextEdits` and `completionItem/resolve`).
- **Low-Latency Sync**: Uses incremental `textDocument/didChange` diffs, LRU `didClose` eviction, debounced auto-completions with `$/cancelRequest`, and non-blocking virtualenv discovery.
- **Signature Help & Diagnostics Picker**: Available via the Command Palette (`Alt+P` / `F1`).
- **Auto Virtualenv & Root Discovery**: Automatically locates `pyproject.toml`, `pyrightconfig.json`, `.git`, active `VIRTUAL_ENV` / `CONDA_PREFIX`, and project `.venv` / `venv` interpreters.

## Prerequisites

Install **Pyright** (or **BasedPyright**):

```bash
# Via npm (official Node.js distribution)
npm install -g pyright

# Or via pip / pipx / uv
pip install pyright
# or: uv tool install basedpyright

# Or via Homebrew (macOS)
brew install pyright
```

> **Tip for broader auto-imports:** Vanilla `pyright` in `"openFilesOnly"` mode suggests auto-imports from open files and modules imported by them. For auto-imports across unopened project files, set `"diagnostic_mode": "workspace"` (heavier on large repos) or use **BasedPyright** (`basedpyright-langserver`), which indexes the workspace, stdlib, and installed packages in the background even in `"openFilesOnly"` mode.

## Configuration (`~/.config/larry/config.json`)

All settings are optional:

```json
{
  "plugins": {
    "settings": {
      "pyright": {
        "enabled": true,
        "cmd": "",
        "python_path": "",
        "type_checking_mode": "basic",
        "diagnostic_mode": "openFilesOnly",
        "auto_search_paths": true,
        "use_library_code_for_types": true,
        "auto_import_completions": true,
        "indexing": true,
        "extra_paths": [],
        "show_gutter_signs": true,
        "auto_complete": true,
        "auto_complete_min_chars": 2,
        "auto_complete_debounce_ms": 120,
        "max_completion_items": 60,
        "max_diagnostics": 500,
        "max_open_docs": 12,
        "debug": false,
        "keymaps": {
          "hover": "alt+k",
          "definition": "alt+d",
          "references": "alt+r",
          "symbols": "alt+s",
          "complete": "alt+j"
        }
      }
    }
  }
}
```

Set any keymap entry to `""` or `false` to disable its shortcut (all commands remain accessible via the Command Palette `Alt+P` / `F1`).
