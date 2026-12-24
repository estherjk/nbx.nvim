# nbx.nvim

Jupyter notebooks in Neovim, without the browser. Open an `.ipynb` file, edit
cells, run them, and see the output (plots included) under each cell.

The name is "notebook" + [Rex](https://www.superlogical.com/rex): notebook
commands are also exposed as Rex actions, so you can run cells, edit them or
restart a kernel from Rex's command palette or a Rex shortcut. Rex is optional; the
plugin works in any terminal.

https://github.com/user-attachments/assets/08108fea-8a8f-4cb5-bedd-4b908be2b226

## Features

- **Edits the `.ipynb` file itself.** No conversion step and no paired file.
  Outputs, metadata and cell ids are kept, and the file is written the way
  Jupyter writes it, so a notebook you did not change produces no git diff.
- **One Python buffer.** Your language server, completion, treesitter and
  motions work across cells. Markdown cells are stored as comments with the
  `# ` hidden and markdown styling applied. Linked images are shown below their
  line.
- **Output under each cell**: streamed stdout/stderr, results, coloured
  tracebacks, progress bars, `input()` prompts, and inline images in terminals
  that speak the kitty graphics protocol (Rex, Ghostty, kitty).
- **Math and Markdown in outputs.** `display(Latex(...))`, `Markdown(...)` and
  SymPy results are typeset, with no TeX installation.
- **Kernels without setup.** Uses the project's `.venv` or uv project, offers
  to install `ipykernel` if it is missing, and can fall back to a temporary
  environment through `uv`. Installed kernelspecs work too.
- **Rex actions** for every notebook command, in the command palette and on keys.

Scope: Python kernels, local only. No ipywidgets, no remote Jupyter servers.

## Requirements

- Neovim 0.10+ (0.11+ recommended)
- [uv](https://docs.astral.sh/uv/) (recommended), or Python 3.9+ with
  `jupyter_client` installed
- Optional: ImageMagick for typeset math and for images other than PNG
- Optional: `curl` for remote images in markdown cells

Run `:checkhealth nbx` to see what was found.

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "estherjk/nbx.nvim",
  lazy = false, -- only registers the *.ipynb handlers; the rest loads on demand
  opts = {},
}
```

To show the kernel in lualine:

```lua
{
  "nvim-lualine/lualine.nvim",
  opts = function(_, opts)
    table.insert(opts.sections.lualine_x, 1, {
      function() return require("nbx").status() end,
      cond = function() return package.loaded["nbx.notebook"] ~= nil and require("nbx").is_notebook() end,
    })
  end,
}
```

## Usage

Open any `.ipynb` file. A new file name gives you an empty notebook.

| Key | Action |
| --- | --- |
| `<S-CR>` | Run cell and move to the next (adds one at the end) |
| `<C-CR>` | Run cell |
| `<localleader>rr` / `ra` / `rk` / `rj` | Run cell / all / above / this and below |
| `<localleader>a` / `A` | Add code cell below / above |
| `<localleader>M` | Add markdown cell below |
| `<localleader>m` | Toggle cell between code and markdown |
| `<localleader>d` | Delete cell |
| `<localleader>J` / `K` | Move cell down / up |
| `<localleader>s` / `j` | Split cell at cursor / merge with the cell below |
| `<localleader>e` | Expand long output in place / fold it again |
| `<localleader>o` | Open the full output in a split |
| `<localleader>c` / `C` | Clear output of cell / all cells |
| `<localleader>i` | Interrupt kernel |
| `<localleader>R` | Restart kernel |
| `<localleader>k` | Select kernel |
| `<localleader>l` | Show kernel log |
| `<localleader>w` | Toggle line wrapping |
| `]c` / `[c` | Next / previous cell |
| `ic` / `ac` | Text objects: cell contents / whole cell |

Everything is also available as `:Nbx <action>` (`:Nbx <Tab>` lists them),
including `restart_run_all`, `shutdown` and `redraw`.

Cells are separated by marker lines, drawn as borders:

```python
# %%                 code cell
# %% [markdown]      markdown cell
# %% [raw]           raw cell
```

You can type a marker yourself to start a new cell, and ordinary edits (`dd`,
`p`, undo, visual moves) work on cells like on any text. The cell commands
above keep a cell's outputs attached when moving it.

`:w` saves source and outputs. If the file changes on disk (a `git checkout`,
say) it is reloaded when the buffer has no unsaved changes.

Long output is folded after `max_lines`. `<localleader>e` expands it in place
(up to 5000 lines); scroll through it with `<C-e>` / `<C-y>` or `<C-d>` / `<C-u>`.
Neovim cannot scroll past the last line of a buffer, so to read tall output of
the last cell, add a cell below it or use `<localleader>o`.

### Images in markdown

Where inline images work, `![alt](path)` in a markdown cell shows the image below
that line. Paths are relative to the notebook. Only PNG, JPEG, GIF and WebP
images up to 20 MB are shown. A file that changed on disk is picked up at the next
edit or `:Nbx redraw`.

Images on the web are fetched only with `images.remote = true`, as opening a
notebook then tells the servers it names that you did. This needs `curl`, and
covers `https://` addresses only. `:Nbx toggle_remote_images`, also in Rex's
command palette, turns them on or off for the current notebook until it is closed.
`:Nbx redraw` tries failed downloads again.

### Kernels

The first time you run a cell, nbx picks, in order:

1. the kernel you chose earlier for this notebook
2. the notebook's project environment: the nearest `.venv` or `venv`, or the
   nearest uv project (`pyproject.toml` or `uv.lock`), which uv then sets up.
   The search goes up from the notebook and stops at the repository root.
3. the kernelspec named in the notebook, if it is installed
4. a temporary `uv` environment
5. `python3`

`<localleader>k` lists all of them.

The kernel's working directory is the notebook's directory. The kernel stops
when the buffer is closed or Neovim exits.

### Math

LaTeX and Markdown outputs may mix prose, Markdown and math written as
`\(…\)`, `\[…\]`, `$…$`, `$$…$$` or `\begin{align}…\end{align}` and the like.

- Math on lines of its own is typeset as an image where inline images work, and
  written in Unicode elsewhere. It counts as one line towards `max_lines`.
- Math within a line is written in Unicode: `a² + b²`, `(a + b)/c`.
- What cannot be converted stays LaTeX source. `:Nbx redraw` tries again.

`<localleader>o` shows the source. Formulas are converted by
[ziamath](https://ziamath.readthedocs.io), which covers common math but not
every LaTeX package. uv downloads it the first time a formula is shown; without
uv, run `python3 -m pip install ziamath`.

## Rex

Add to `~/.config/rex/init.lua`, then run `rex config reload`:

```lua
local nbx = dofile(os.getenv("HOME") .. "/.local/share/nvim/lazy/nbx.nvim/rex/nbx.lua")
nbx.setup({
  prefix = "ctrl+alt+n",
  keys = {
    ["ctrl+alt+r"] = "restart",
    ["ctrl+alt+shift+r"] = "restart_run_all",
    ["ctrl+alt+i"] = "interrupt",
    ["ctrl+alt+k"] = "kernel",
    ["ctrl+alt+l"] = "log",
  },
})
```

This adds a "Notebook: …" action to the command palette for every notebook
command. They act on the Neovim in the focused pane. The kernel log opens in a
Rex split below the editor.

`prefix` (off by default) binds key sequences that match the default
`<localleader>` mappings: with the value above, `ctrl+alt+n` then `a` adds a
code cell below, `shift+m` adds a markdown cell, and `r` `a` runs all cells.
Use `keys` to bind any action to a key of its own.

The same actions work from a shell through `bin/nbx`:

```sh
nbx restart            # the Neovim in this Rex pane, or the most recent one
nbx interrupt --block "$REX_BLOCK"
nbx status
```

## Configuration

Defaults:

```lua
require("nbx").setup({
  kernel = {
    sidecar_cmd = nil, -- e.g. { "python3", "/path/to/nbx_kernel.py" }
    timeout = 60,      -- seconds to wait for a kernel to start
    autostart = false, -- start a kernel when a notebook is opened
  },
  wrap = true,         -- soft-wrap long lines (code too); false leaves 'wrap' alone
  output = {
    max_lines = 30,    -- text lines shown per cell; expand a cell to see the rest
    wrap = true,       -- wrap long lines; wrapped rows count towards max_lines
    padding = 1,       -- blank rows after each cell and above its output
  },
  images = {
    enabled = "auto",  -- true / false / "auto"
    max_width = 120,   -- columns
    max_height = 50,   -- rows
    remote = false,    -- true downloads https:// images in markdown cells
  },
  math = {
    enabled = true,    -- false shows LaTeX source
    scale = 1,         -- size of typeset math relative to the text
    cmd = nil,         -- e.g. { "python3", "/path/to/nbx_math.py" }
  },
  keys = {
    run_and_next = { "<S-CR>", mode = { "n", "i" } },
    run = { "<C-CR>", mode = { "n", "i" } },
    restart = "<localleader>R",
    -- ... one entry per action; set an entry to false to drop it,
    -- or `keys = false` to define none.
  },
})
```

Highlight groups start with `Nbx` (`NbxCellBorder`, `NbxCellLabel`,
`NbxOutput`, `NbxStderr`, `NbxMath`, `NbxMarkdown`, `NbxMdH1`, …) and link to standard
groups by default.

## Good to know

- Formatting on save is turned off for notebook buffers, because formatters
  see the `.ipynb` name and expect JSON.
- Linters do not know the buffer is a notebook, so expect notes such as
  "useless expression" on a cell's last line.
- A code line that starts with `# %%` begins a new cell.
- Images are sent to the terminal directly. They do not work inside tmux or
  over ssh. After the terminal loses them (a detach, for example), run
  `:Nbx redraw`.
- Whole-number floats inside JSON outputs or metadata (`1.0`) are written back
  as integers (`1`).

## Development

```sh
make test     # needs plenary.nvim (cloned into .deps if not found) and uv
make lint     # stylua + ruff
```

Layout: `lua/nbx/` is the plugin, `python/nbx_kernel.py` is the kernel sidecar
(JSON lines over stdio, run through `uv run --script`), `python/nbx_math.py`
converts math the same way, `rex/nbx.lua` defines the Rex actions and `bin/nbx` is the CLI they call.

## License

MIT
