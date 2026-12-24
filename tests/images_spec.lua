local h = require("tests.helpers")
local config = require("nbx.config")
local image = require("nbx.image")
local nb = require("nbx.notebook")
local render = require("nbx.render")

local PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

describe("images in markdown cells", function()
  local real_place, real_free = image.place, image.free
  local placed, st, dir

  before_each(function()
    config.setup({ images = { enabled = true }, output = { padding = 1 } })
    placed = {}
    image.place = function(owner, name, ...)
      local img = real_place(owner, name, ...)
      placed[#placed + 1] = { path = name, img = img }
      return img
    end
  end)

  after_each(function()
    h.close()
    image.place, image.free = real_place, real_free
    config.setup({ images = { enabled = false } })
  end)

  local function put(name, bytes)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(bytes or vim.base64.decode(PNG))
    f:close()
  end

  --- Open a notebook with one markdown cell, followed by a code cell.
  local function open(lines, names)
    local path
    path, st = h.open()
    dir = vim.fs.dirname(st.path)
    assert.equals("nb.ipynb", vim.fs.basename(path))
    vim.fn.mkdir(dir .. "/sub dir", "p")
    for _, name in ipairs(names or { "a.png" }) do
      put(name)
    end
    local buffer = { "# %% [markdown]" }
    for _, line in ipairs(lines) do
      buffer[#buffer + 1] = "# " .. line
    end
    vim.list_extend(buffer, { "# %%", "x = 1" })
    vim.api.nvim_buf_set_lines(0, 0, -1, false, buffer)
    placed = {}
    nb.sync(st)
  end

  --- Buffer row -> number of virtual lines that hold an image.
  local function shown()
    local rows = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, render.ns_out, 0, -1, { details = true })) do
      for _, line in ipairs(m[4].virt_lines or {}) do
        if type(line[1][2]) == "string" and line[1][2]:find("^NbxImage") then
          rows[m[2]] = (rows[m[2]] or 0) + 1
        end
      end
    end
    return rows
  end

  local function paths()
    return vim.tbl_map(function(p)
      return p.path:sub(#dir + 2)
    end, placed)
  end

  it("shows them below their line, relative to the notebook", function()
    open({ "![Chef (Fig. 6.8)](a.png)", "text", "![last](./a.png)" })
    assert.same({ "a.png", "a.png" }, paths())
    assert.same({ [1] = 1, [3] = 1 }, shown())
    -- The padding stays below the image on the last line.
    local virt = st.layout[1].state.virt
    assert.equals(2, #virt)
    assert.equals("", virt[2][1][1])
  end)

  it("understands the ways to write a link", function()
    open({
      '# Heading ![a](a.png "A title")',
      "![b](<sub dir/b (1).png>) and ![c](sub%20dir/c.png)",
      "[![d](d(1).png)](https://example.com)",
    }, { "a.png", "sub dir/b (1).png", "sub dir/c.png", "d(1).png" })
    assert.same({ "a.png", "sub dir/b (1).png", "sub dir/c.png", "d(1).png" }, paths())
    assert.same({ [1] = 1, [2] = 2, [3] = 1 }, shown())
  end)

  it("skips code, remote, missing and unsuitable files", function()
    open({
      "```",
      "![a](a.png)",
      "```",
      "`![a](a.png)` \\![a](a.png) [a](a.png)",
      "![a](https://example.com/a.png) ![a](file:///a.png) ![a](//host/a.png)",
      "![a](missing.png) ![a](sub%20dir) ![a]()",
      "![a](fake.png)",
    })
    -- ImageMagick would recognise this as SVG whatever its name.
    put("fake.png", '<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>')
    nb.sync(st)
    assert.same({}, placed)
    assert.same({}, shown())
  end)

  it("does nothing where images are not supported", function()
    config.setup({ images = { enabled = false } })
    open({ "![a](a.png)" })
    assert.same({}, placed)
    assert.same({}, shown())
  end)

  it("reads a file again only when it changes", function()
    open({ "![a](a.png)", "text" })
    local open_file, reads = io.open, 0
    io.open = function(...)
      reads = reads + 1
      return open_file(...)
    end
    local ok, err = pcall(function()
      local first = placed[1].img
      vim.api.nvim_buf_set_lines(0, 2, 3, false, { "# more", "# text" })
      nb.sync(st)
      assert.equals(0, reads)
      assert.equals(first, placed[#placed].img)
      vim.uv.fs_utime(dir .. "/a.png", 1, 1)
      nb.sync(st)
      assert.equals(1, reads)
    end)
    io.open = open_file
    assert(ok, err)
  end)

  it("does not try a bad file again until it changes", function()
    open({ "![a](a.png)" })
    assert.same({ [1] = 1 }, shown())
    put("a.png", "\255\216\255 not a JPEG")
    local system, runs = vim.system, 0
    vim.system = function(...)
      runs = runs + 1
      return system(...)
    end
    local ok, err = pcall(function()
      nb.sync(st)
      local first = runs
      nb.sync(st)
      assert.equals(first, runs)
      assert.is_true(first <= 1)
      assert.same({}, shown())
      put("a.png")
      nb.sync(st)
      assert.same({ [1] = 1 }, shown())
    end)
    vim.system = system
    assert(ok, err)
  end)

  it("follows edits and frees what is gone", function()
    if not vim.api.nvim_ui_send then
      return
    end
    open({ "![a](a.png)", "![b](b.png)", "text" }, { "a.png", "b.png" })
    local deleted = 0
    local ui_send = vim.api.nvim_ui_send
    vim.api.nvim_ui_send = function(data)
      deleted = deleted + (data:find("a=d", 1, true) and 1 or 0)
    end
    local ok, err = pcall(function()
      vim.api.nvim_buf_set_lines(0, 1, 1, false, { "# new" })
      nb.sync(st)
      assert.same({ [2] = 1, [3] = 1 }, shown())
      assert.equals(0, deleted)

      vim.api.nvim_buf_set_lines(0, 2, 3, false, {})
      nb.sync(st)
      assert.same({ [2] = 1 }, shown())
      assert.equals(1, deleted)

      -- Delete the cell, then bring it back.
      vim.cmd("let &undolevels = &undolevels")
      vim.api.nvim_buf_set_lines(0, 0, 4, false, {})
      nb.sync(st)
      assert.same({}, shown())
      assert.equals(2, deleted)
      vim.cmd("silent undo")
      nb.sync(st)
      assert.same({ [2] = 1 }, shown())

      -- As code, the same line is a comment.
      vim.api.nvim_buf_set_lines(0, 0, 1, false, { "# %%" })
      nb.sync(st)
      assert.same({}, shown())
      assert.equals(3, deleted)
    end)
    vim.api.nvim_ui_send = ui_send
    assert(ok, err)
  end)

  it("converts other formats", function()
    if vim.fn.executable("magick") == 0 then
      return
    end
    open({ "![a](a.jpg) ![b](b.gif) ![c](c.webp)" }, {})
    for _, name in ipairs({ "a.jpg", "b.gif", "c.webp" }) do
      vim.system({ "magick", "-size", "20x10", "xc:red", "xc:blue", dir .. "/" .. name }):wait()
    end
    -- magick writes a.jpg as one file per frame.
    os.rename(dir .. "/a-0.jpg", dir .. "/a.jpg")
    nb.sync(st)
    assert.same({ "a.jpg", "b.gif", "c.webp" }, paths())
  end)
end)
