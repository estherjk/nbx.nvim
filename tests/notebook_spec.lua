local h = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helpers.lua")
local nb = require("nbx.notebook")
local ipynb = require("nbx.ipynb")

local function source(cell)
  return ipynb.text(cell.source)
end

describe("ipynb", function()
  it("recognises cell markers", function()
    assert.equals("code", ipynb.parse_marker("# %%"))
    assert.equals("code", ipynb.parse_marker("# %% a title"))
    assert.equals("markdown", ipynb.parse_marker("# %% [markdown]"))
    assert.equals("markdown", ipynb.parse_marker("# %% [md]"))
    assert.equals("raw", ipynb.parse_marker("# %% [raw]"))
    assert.is_nil(ipynb.parse_marker("#%%"))
    assert.is_nil(ipynb.parse_marker("x = 1  # %%"))
  end)

  it("splits lines the way nbformat does", function()
    assert.same({}, ipynb.split_keepends(""))
    assert.same({ "a\n", "b" }, ipynb.split_keepends("a\nb"))
    assert.same({ "a\n", "\n" }, ipynb.split_keepends("a\n\n"))
  end)

  it("comments markdown without losing text", function()
    for _, line in ipairs({ "", "text", "# heading", "  indented", "#" }) do
      assert.equals(line, ipynb.uncomment(ipynb.comment(line)))
    end
  end)
end)

describe("notebook buffer", function()
  after_each(h.close)

  it("shows cells as a python buffer", function()
    local _, st = h.open()
    assert.equals("python", vim.bo.filetype)
    assert.is_false(vim.bo.modified)
    assert.equals(6, #st.layout)
    local lines = h.lines()
    assert.equals("# %% [markdown]", lines[1])
    assert.equals("# # Title", lines[2])
    assert.equals("#", lines[3])
    assert.equals("import math", lines[7])
    assert.same(
      { "markdown", "code", "code", "code", "raw", "code" },
      vim.tbl_map(function(c)
        return c.type
      end, st.layout)
    )
  end)

  it("wraps lines in the notebook window only", function()
    local options = require("nbx.config").options
    vim.go.wrap = false
    vim.cmd("enew")
    vim.wo.wrap = false
    h.open()
    local on = { vim.wo.wrap, vim.wo.linebreak, vim.wo.breakindent }
    vim.cmd("enew")
    local other = vim.wo.wrap
    options.wrap = false
    h.open()
    local off = vim.wo.wrap
    options.wrap = true
    vim.go.wrap = true
    assert.same({ true, true, true }, on)
    assert.is_false(other)
    assert.is_false(off)
  end)

  it("toggles wrapping and remembers it for the notebook", function()
    local _, st = h.open()
    assert.is_true(vim.wo.wrap)
    assert.matches("^ok:", require("nbx.remote").call("toggle_wrap"))
    vim.wait(1000, function()
      return not vim.wo.wrap
    end)
    assert.is_false(vim.wo.wrap)
    vim.cmd("new | buffer " .. st.buf)
    local shown_again = vim.wo.wrap
    vim.cmd("close")
    assert.is_false(shown_again)
    require("nbx").run("toggle_wrap")
    assert.is_true(vim.wo.wrap)
  end)

  it("writes back exactly what Jupyter wrote", function()
    local path = h.open()
    vim.bo.modified = true
    vim.cmd("silent write")
    assert.is_false(vim.bo.modified)
    assert.equals(h.read(h.fixture), h.read(path))
  end)

  it("keeps outputs and metadata when source is edited", function()
    local path = h.open()
    vim.api.nvim_buf_set_lines(0, 7, 8, false, { "print('hello')", "# a comment" })
    vim.cmd("silent write")
    local doc = h.load(path)
    assert.equals("import math\nprint('hello')\n# a comment\nmath.pi", source(doc.cells[2]))
    assert.equals(2, #doc.cells[2].outputs)
    assert.same({ "keep" }, doc.cells[2].metadata.tags)
    assert.equals("cell0001", doc.cells[2].id)
    assert.equals("# Title\n\nSome *text* with `code` and **bold**.\n- item ünïcode ✓", source(doc.cells[1]))
  end)

  it("picks up cells typed by hand", function()
    local path, st = h.open()
    vim.api.nvim_buf_set_lines(0, -1, -1, false, { "# %%", "y = 2", "# %% [markdown]", "# note" })
    nb.sync(st)
    assert.equals(8, #st.layout)
    vim.cmd("silent write")
    local doc = h.load(path)
    assert.equals("y = 2", source(doc.cells[7]))
    assert.equals("code", doc.cells[7].cell_type)
    assert.same({}, doc.cells[7].outputs)
    assert.is_string(doc.cells[7].id)
    assert.equals("note", source(doc.cells[8]))
    assert.equals("markdown", doc.cells[8].cell_type)
    assert.is_nil(doc.cells[8].outputs)
  end)

  it("restores a deleted cell on undo, outputs included", function()
    local path, st = h.open()
    vim.o.undolevels = 1000
    vim.api.nvim_win_set_cursor(0, { 7, 0 })
    vim.cmd("normal! i ")
    vim.cmd("normal! x")
    nb.delete_cell(st)
    assert.equals(5, #st.layout)
    vim.cmd("silent undo")
    nb.sync(st)
    assert.equals(6, #st.layout)
    vim.cmd("silent write")
    assert.equals(2, #h.load(path).cells[2].outputs)
  end)

  it("moves cells with their outputs", function()
    local path, st = h.open()
    vim.api.nvim_win_set_cursor(0, { 8, 0 }) -- in the `import math` cell
    nb.move_cell(st, -1)
    assert.equals("# %%", h.lines()[1])
    assert.equals(3, vim.api.nvim_win_get_cursor(0)[1])
    nb.move_cell(st, 1)
    nb.move_cell(st, 1)
    vim.cmd("silent write")
    local doc = h.load(path)
    assert.equals("markdown", doc.cells[1].cell_type)
    assert.equals("", source(doc.cells[2]))
    assert.equals("cell0001", doc.cells[3].id)
    assert.equals(2, #doc.cells[3].outputs)
  end)

  it("adds, splits, merges and deletes cells", function()
    local path, st = h.open()
    vim.api.nvim_win_set_cursor(0, { 8, 0 })
    nb.split_cell(st) -- before print('hi')
    assert.equals(7, #st.layout)
    assert.equals("# %%", h.lines()[8])
    vim.api.nvim_win_set_cursor(0, { 7, 0 })
    nb.merge_cell(st)
    assert.equals(6, #st.layout)
    nb.add_cell(st, "below", "markdown")
    assert.equals(7, #st.layout)
    assert.equals("# %% [markdown]", h.lines()[10])
    assert.equals(11, vim.api.nvim_win_get_cursor(0)[1])
    nb.delete_cell(st)
    assert.equals(6, #st.layout)
    vim.cmd("silent write")
    assert.equals(h.read(h.fixture), h.read(path))
  end)

  it("toggles a cell between code and markdown", function()
    local path, st = h.open()
    vim.api.nvim_win_set_cursor(0, { 13, 0 }) -- the `1/0` cell
    nb.set_type(st)
    assert.equals("# %% [markdown]", h.lines()[12])
    assert.equals("# 1/0", h.lines()[13])
    vim.cmd("silent write")
    local doc = h.load(path)
    assert.equals("markdown", doc.cells[4].cell_type)
    assert.equals("1/0", source(doc.cells[4]))
    assert.is_nil(doc.cells[4].outputs)
    assert.equals("cell0003", doc.cells[4].id)
    nb.set_type(st)
    assert.equals("1/0", h.lines()[13])
  end)

  it("treats text above the first marker as a cell", function()
    local path, st = h.open()
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { "first = 1" })
    nb.sync(st)
    assert.equals(7, #st.layout)
    vim.cmd("silent write")
    assert.equals("first = 1", source(h.load(path).cells[1]))
  end)

  it("creates an empty notebook for a new file", function()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.cmd("silent edit " .. vim.fn.fnameescape(path))
    assert.same({ "# %%", "" }, h.lines())
    vim.api.nvim_buf_set_lines(0, 1, 2, false, { "print(1)" })
    vim.cmd("silent write")
    local doc = h.load(path)
    assert.equals(4, doc.nbformat)
    assert.equals("print(1)", source(doc.cells[1]))
    assert.equals("python3", doc.metadata.kernelspec.name)
  end)

  it("falls back to JSON for files it cannot read as a notebook", function()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile({ '{"nbformat": 3, "worksheets": []}' }, path)
    vim.cmd("silent edit " .. vim.fn.fnameescape(path))
    assert.equals("json", vim.bo.filetype)
    assert.is_nil(nb.get())
  end)

  it("reloads when the file changes on disk", function()
    local path, st = h.open()
    local doc = h.load(path)
    doc.cells = { doc.cells[2] }
    vim.fn.writefile({ vim.json.encode(doc) }, path)
    nb.check_disk(st)
    assert.equals(1, #nb.get().layout)
    assert.equals("import math", h.lines()[2])
  end)
end)

describe("rendering", function()
  after_each(h.close)

  it("draws outputs under their cells", function()
    local _, st = h.open()
    local render = require("nbx.render")
    local marks = vim.api.nvim_buf_get_extmarks(0, render.ns_out, 0, -1, { details = true })
    assert.equals(#st.layout, #marks) -- cells without output are padded too
    assert.equals(8, marks[2][2]) -- last line of the `import math` cell
    local text = {}
    for _, line in ipairs(marks[2][4].virt_lines) do
      local row = {}
      for _, chunk in ipairs(line) do
        row[#row + 1] = chunk[1]
      end
      text[#text + 1] = table.concat(row)
    end
    assert.same({ "", "│ hi", "│ 3.141592653589793", "" }, text)
    assert.equals("hi\n3.141592653589793", render.plain(st.layout[2].state))
  end)

  it("pads cells by the configured number of rows", function()
    local _, st = h.open()
    local render = require("nbx.render")
    local output = require("nbx.config").options.output
    local state = st.layout[2].state
    local function rows(padding)
      output.padding = padding
      state.dirty = true
      render.outputs(st)
      return #state.virt
    end
    local none, two = rows(0), rows(2)
    state.outputs = {}
    local empty, off = rows(2), rows(0)
    local markdown = #st.layout[1].state.virt
    rows(1)
    assert.equals(2, none)
    assert.equals(6, two)
    assert.equals(2, empty)
    assert.equals(0, off)
    assert.equals(1, markdown)
  end)

  it("folds long output", function()
    local render = require("nbx.render")
    local rows = {}
    for i = 1, 100 do
      rows[i] = "line " .. i
    end
    local state = { outputs = { { output_type = "stream", name = "stdout", text = table.concat(rows, "\n") .. "\n" } } }
    local lines = render.build(state, 80)
    assert.equals(31, #lines)
    assert.truthy(lines[31][2][1]:find("70 more lines", 1, true))
  end)

  it("expands folded output in place", function()
    local _, st = h.open()
    local nb = require("nbx.notebook")
    local rows = {}
    for i = 1, 100 do
      rows[i] = "line " .. i
    end
    local state = st.layout[2].state
    state.outputs = { { output_type = "stream", name = "stdout", text = table.concat(rows, "\n") } }
    state.dirty = true
    nb.sync(st)
    local folded = #state.virt
    vim.api.nvim_win_set_cursor(0, { st.layout[2].start + 1, 0 })
    nb.toggle_output(st)
    assert.equals(folded + 69, #state.virt)
    assert.equals(0, state.hidden)
    nb.toggle_output(st)
    assert.equals(folded, #state.virt)
    -- Nothing to expand.
    state.outputs[1].text = "short"
    state.dirty = true
    nb.toggle_output(st)
    assert.falsy(state.expanded)
  end)

  local function stream(text)
    return { outputs = { { output_type = "stream", name = "stdout", text = text } } }
  end

  --- Text of each virtual line, borders checked and removed.
  local function texts(virt_lines)
    return vim.tbl_map(function(line)
      assert.equals("│ ", line[1][1])
      local text = ""
      for i = 2, #line do
        text = text .. line[i][1]
      end
      return text
    end, virt_lines)
  end

  it("wraps long lines between words", function()
    local render = require("nbx.render")
    assert.same({ "one two ", "three four", "five" }, texts(render.build(stream("one two three four five\n"), 10)))
    assert.same({ "aaaaaaaaaa", "aaaaa" }, texts(render.build(stream(("a"):rep(15)), 10)))
    assert.same({ "    aaaaaa", "aaaa" }, texts(render.build(stream("    " .. ("a"):rep(10)), 10)))
    assert.same({ "a", "", "b" }, texts(render.build(stream("a\n\nb"), 10)))
  end)

  it("wraps by display width and keeps colours", function()
    local render = require("nbx.render")
    assert.same({ "日本語日本", "語" }, texts(render.build(stream("日本語日本語"), 11)))
    local accented = ("e\204\129"):rep(12)
    assert.same({ ("e\204\129"):rep(10), ("e\204\129"):rep(2) }, texts(render.build(stream(accented), 10)))
    local lines = render.build(stream("ab\27[31m" .. ("c"):rep(12) .. "\27[0mde"), 10)
    assert.same({ "abcccccccc", "ccccde" }, texts(lines))
    assert.same(lines[1][3][2], lines[2][2][2])
    assert.equals("NbxOutput", lines[2][3][2])
  end)

  it("counts wrapped rows towards max_lines", function()
    local lines = texts(require("nbx.render").build(stream(("a"):rep(10 * 35) .. "\nlast\n"), 10))
    assert.equals(31, #lines)
    assert.truthy(lines[31]:find("about 6 more lines", 1, true))
  end)

  it("does not split text past max_lines", function()
    local split, bytes = vim.fn.split, 0
    vim.fn.split = function(text, ...)
      bytes = bytes + #text
      return split(text, ...)
    end
    local text = ("日本 "):rep(100000) .. "\n" .. ("日本 "):rep(100000)
    local ok, lines = pcall(require("nbx.render").build, stream(text), 10)
    vim.fn.split = split
    assert.is_true(ok)
    assert.equals(31, #lines)
    assert.is_true(bytes < 10000)
  end)

  it("leaves long lines alone when wrap is off", function()
    local output = require("nbx.config").options.output
    output.wrap = false
    local ok, lines = pcall(require("nbx.render").build, stream(("a"):rep(500)), 10)
    output.wrap = true
    assert.is_true(ok)
    assert.same({ ("a"):rep(500) }, texts(lines))
  end)

  it("wraps again when the window width changes", function()
    local _, st = h.open()
    local render = require("nbx.render")
    local state = st.layout[2].state
    state.outputs = stream(("a"):rep(500)).outputs
    state.dirty = true
    render.outputs(st)
    local before = #state.virt
    assert.is_true(before > 1)
    vim.cmd("vsplit | enew | wincmd p")
    -- Headless Neovim may not fire WinResized on its own.
    vim.cmd("doautocmd WinResized")
    vim.wait(1000, function()
      return #state.virt > before
    end)
    local after = #state.virt
    vim.cmd("only")
    assert.is_true(after > before)
  end)

  it("sizes the output split for wrapped lines", function()
    local _, st = h.open()
    st.layout[2].state.outputs = stream(("a"):rep(vim.o.columns * 4)).outputs
    vim.api.nvim_win_set_cursor(0, { st.layout[2].start + 1, 0 })
    require("nbx.notebook").open_output(st)
    local height = vim.api.nvim_win_get_height(0)
    vim.cmd("close")
    assert.equals(5, height)
  end)

  it("shows markdown and latex source instead of a placeholder repr", function()
    local function plain(data)
      return require("nbx.render").plain({ outputs = { { output_type = "display_data", data = data } } })
    end
    local latex = { ["text/latex"] = { "$$\n", "x^2\n", "$$" }, ["text/plain"] = "<IPython.core.display.Latex object>" }
    assert.equals("$$\nx^2\n$$", plain(latex))
    local markdown = { ["text/markdown"] = "**hi**", ["text/plain"] = "<IPython.core.display.Markdown object>" }
    assert.equals("**hi**", plain(markdown))
    assert.equals("$x$", plain({ ["text/latex"] = "$x$", ["text/plain"] = "<__main__.Foo at 0x10a2b3c40>" }))
    assert.equals("x**2/2", plain({ ["text/latex"] = "$\\frac{x^{2}}{2}$", ["text/plain"] = "x**2/2" }))
    assert.equals("<__main__.Foo object>", plain({ ["text/plain"] = "<__main__.Foo object>" }))
  end)

  it("resolves carriage returns and colours", function()
    local ansi = require("nbx.ansi")
    assert.same({ "50%", "100%", "" }, ansi.lines("10%\r50%\n100%\r\n"))
    assert.equals("red plain", ansi.strip("\27[31mred\27[0m plain"))
    local chunks = ansi.new("Base"):feed("a\27[1;32mb\27[0mc")
    assert.equals(3, #chunks)
    assert.equals("Base", chunks[1][2])
    assert.equals("Base", chunks[2][2][1])
  end)
end)

describe("kernel discovery", function()
  local kernel = require("nbx.kernel")

  local function tree(files)
    local root = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/nbx-" .. vim.uv.hrtime()
    for _, file in ipairs(files) do
      local path = root .. "/" .. file
      vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
      vim.fn.writefile({ "#!/bin/sh" }, path)
      vim.fn.setfperm(path, "rwxr-xr-x")
    end
    return root
  end

  it("uses the nearest virtualenv", function()
    local root = tree({ ".venv/bin/python", "pkg/notebooks/x" })
    local env = kernel.find_env(root .. "/pkg/notebooks")
    assert.equals("venv", env.kind)
    assert.equals(root .. "/.venv/bin/python", env.python)
  end)

  it("stops at the repository root", function()
    local root = tree({ ".venv/bin/python", "repo/.git/HEAD", "repo/notebooks/x" })
    assert.is_nil(kernel.find_env(root .. "/repo/notebooks"))
  end)

  it("prefers a closer uv project over a virtualenv further up", function()
    if vim.fn.executable("uv") ~= 1 then
      return
    end
    local root = tree({ ".venv/bin/python", "project/pyproject.toml", "project/sub/x" })
    local env = kernel.find_env(root .. "/project/sub")
    assert.equals("uv", env.kind)
    assert.equals(root .. "/project", env.cwd)
    local params = kernel.start_params(env, root .. "/project/sub")
    assert.equals(root .. "/project/sub", params.cwd)
    assert.same({ "uv", "run", "--project", root .. "/project" }, vim.list_slice(params.argv, 1, 4))
  end)
end)
