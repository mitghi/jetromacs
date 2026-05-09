# jetromacs

Split-pane Jetro client for Emacs. Mirrors the
[`jetrocli`](https://github.com/mitghi/jetrocli) TUI.

```
+------------------+------------------+
|                  | *jetromacs:expr* |
| *jetromacs:json* |                  |
|                  +------------------+
|                  | *jetromacs:result|
+------------------+------------------+
```

Evaluation shells out to `jetrocli` in batch mode (stdin = JSON,
argv = expression). Results stream back asynchronously, so the UI
never blocks.

## Requirements

- Emacs 27.1+
- `jetrocli` on `PATH` (or set `jetromacs-cli-program`)

Install `jetrocli` via Homebrew:

```sh
brew tap mitghi/jetrocli https://github.com/mitghi/homebrew-jetrocli
brew install jetrocli
```

## Install

Clone and add to `load-path`:

```elisp
(add-to-list 'load-path "/path/to/jetromacs")
(require 'jetromacs)
```

Or with `use-package` + `straight`:

```elisp
(use-package jetromacs
  :straight (:host github :repo "mitghi/jetromacs")
  :commands (jetromacs jetromacs-load-json))
```

## Usage

```
M-x jetromacs                  open the 3-pane layout
M-x jetromacs-load-json FILE   load JSON into the input pane
```

Inside any pane:

| Key       | Action                                       |
|-----------|----------------------------------------------|
| `C-c C-c` | evaluate expression against JSON             |
| `C-c C-l` | toggle live mode (debounced re-eval)         |
| `C-c C-f` | pretty-print JSON in current buffer          |
| `C-c C-o` | cycle focus across the three panes           |
| `C-c C-i` | load JSON file into the input pane           |
| `C-c C-q` | tear down the layout, kill jetromacs buffers |

The expression buffer offers `completion-at-point` over all
jetro builtins, with popup metadata:

- **Annotation:** signature shown right of each candidate
  (`filter` → `filter(pred) → array`).
- **Doc buffer:** `company-doc-buffer` / `corfu-info-documentation`
  shows full description plus a usage example.
- **Eldoc:** signature + summary echoed for the symbol under point.

## Customization

```elisp
(setq jetromacs-cli-program "/usr/local/bin/jetrocli")
(setq jetromacs-debounce-seconds 0.3)
(setq jetromacs-pretty-print-on-load t)
```

| Variable                          | Default      | Purpose                          |
|-----------------------------------|--------------|----------------------------------|
| `jetromacs-cli-program`           | `"jetrocli"` | Path to the binary               |
| `jetromacs-debounce-seconds`      | `0.4`        | Idle delay for live re-eval      |
| `jetromacs-pretty-print-on-load`  | `t`          | Format JSON files on load        |

Faces: `jetromacs-error-face`, `jetromacs-sigil-face`,
`jetromacs-builtin-face`.

## Try it

```sh
emacs -Q -L . -l jetromacs.el \
      --eval "(jetromacs)" \
      --eval "(jetromacs-load-json \"examples/sample.json\")"
```

Then in `*jetromacs:expr*` type:

```
$.users.filter(age > 30).pick(name, age)
```

`C-c C-c` to evaluate. `C-c C-l` to keep results live as you edit.

## License

MIT — see [LICENSE](LICENSE).
