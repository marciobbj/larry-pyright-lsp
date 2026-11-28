# Pyright LSP Plugin for Larry

Python Language Server Protocol integration for **Larry** powered by **Pyright** (or **BasedPyright**).

## Features

- **Live Diagnostics**: Real-time type checking and error/warning reporting with inline underlines, status bar diagnostic messages, and gutter indicators (`●` error, `▲` warning, `ℹ` info).
- **Hover Documentation (`Alt+K`)**: Displays type signatures and docstrings in a floating popup.
- **Go to Definition (`Alt+D`)** & **Go to Type Definition**: Jumps directly to the definition (or opens a picker if multiple targets exist).
- **Find References (`Alt+R`)**: Lists all workspace references with line previews in a fuzzy picker.
- **Document Symbols (`Alt+S`)**: Fuzzy outline of classes, methods, functions, and variables in the active file.
- **Floating Code Completions (`Alt+J` + Auto-Trigger)**: Small cursor-anchored popup right below/above the cursor with live prefix filtering as you type, `↑`/`↓` navigation, `Tab`/`Enter` to accept, and `Esc` to dismiss. Automatically triggers after `.` or 2+ identifier characters (`auto_complete = true`).
- **Signature Help & Diagnostics Picker**: Available via the Command Palette (`Alt+P` / `F1`).
- **Auto Virtualenv & Root Discovery**: Automatically locates `pyproject.toml`, `pyrightconfig.json`, `.git`, and project `.venv` / `venv` interpreters.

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

Verify `pyright-langserver --version` works in your terminal.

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
        "extra_paths": [],
        "show_gutter_signs": true,
        "auto_complete": true,
        "auto_complete_min_chars": 2,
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
