-- Math and Markdown in outputs. The last block runs the real worker, which
-- needs uv.
local h = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helpers.lua")
local config = require("nbx.config")
local image = require("nbx.image")
local render = require("nbx.render")
local rich = require("nbx.rich")
local worker = require("nbx.math")

local has_uv = vim.fn.executable("uv") == 1
local run = (has_uv and vim.env.NBX_SKIP_KERNEL ~= "1") and it or pending

--- One string per block; formulas as <display> or {inline}.
local function outline(text)
  return vim.tbl_map(function(block)
    if block.math then
      return "<" .. block.math.tex .. ">"
    end
    return table.concat(vim.tbl_map(function(span)
      return span.math and "{" .. span.math.tex .. "}" or span.text
    end, block.spans))
  end, (rich.parse(text)))
end

local function display(data)
  return { outputs = { { output_type = "display_data", data = data } } }
end

local function texts(virt_lines)
  return vim.tbl_map(function(line)
    local parts = {}
    for i = 2, #line do
      parts[#parts + 1] = line[i][1]
    end
    return table.concat(parts)
  end, virt_lines)
end

describe("rich text", function()
  it("finds math in every delimiter", function()
    assert.same({ "a {x} b {y}" }, outline("a \\(x\\) b $y$"))
    assert.same({ "a", "<x>", "b", "<y>" }, outline("a\n\n\\[\nx\n\\]\n\nb $$y$$"))
    assert.same({ "<\\begin{align*}a\\\\[2pt]b\\end{align*}>" }, outline("\\begin{align*}a\\\\[2pt]b\\end{align*}"))
    assert.same({ "<\\displaystyle x>" }, outline("$\\displaystyle x$"))
  end)

  it("leaves everything else alone", function()
    for _, text in ipairs({
      "costs $5 and $6",
      "between $5-$6",
      "open \\[ x",
      "a \\( b\n\nc \\)",
      "\\begin{tabular}{l}a\\end{tabular}",
      "snake_case_name and 2 * 3 * 4",
    }) do
      assert.equals(text, table.concat(outline(text), "\n"))
    end
    assert.same({ "a $x$ b" }, outline("a `$x$` b"))
    assert.same({ "```", "$x$ **b**", "", "```", "{y} z" }, outline("```\n$x$ **b**\n\n```\n$y$ z"))
    assert.same({ "$5 {x}" }, outline("\\$5 $x$"))
  end)

  it("styles markdown, also around math", function()
    local spans = rich.parse("## Step **one: \\(x\\)** `a*b*c`")[1].spans
    assert.same(
      { "Step ", "one: ", "x", " ", "a*b*c" },
      vim.tbl_map(function(s)
        return s.text or s.math.tex
      end, spans)
    )
    assert.same({ "NbxMdH2", "NbxMdBold" }, spans[3].hl)
    assert.same({ "NbxMdH2", "NbxMdCode" }, spans[5].hl)
    assert.same({ "NbxMdBullet" }, rich.parse("- *a*")[1].spans[1].hl)
  end)
end)

describe("math output", function()
  local real_get, real_available, real_supported, real_place =
    worker.get, worker.available, image.supported, image.place

  after_each(function()
    worker.get, worker.available, image.supported, image.place = real_get, real_available, real_supported, real_place
    config.setup({ images = { enabled = false } })
  end)

  local function stub(results)
    worker.available = function()
      return true
    end
    worker.get = function(formula)
      return results[formula.tex]
    end
  end

  it("shows source until the math is ready or if it cannot be shown", function()
    stub({ x = { text = "X" }, bad = false })
    local state = display({ ["text/latex"] = "a $x$ $bad$ $later$\n$$bad$$" })
    assert.same({ "a X $bad$ $later$", "$$bad$$" }, texts(render.build(state, 80)))
  end)

  it("keeps useful plain text unless all the math can be shown", function()
    local data = { ["text/latex"] = "$x$", ["text/plain"] = "plain" }
    stub({ x = { text = "X" } })
    assert.same({ "X" }, texts(render.build(display(data), 80)))
    stub({ x = false })
    assert.same({ "plain" }, texts(render.build(display(data), 80)))
    stub({})
    assert.same({ "plain" }, texts(render.build(display(data), 80)))
    -- A LaTeX table is not math.
    data["text/latex"] = "\\begin{tabular}{l}a\\end{tabular}"
    assert.same({ "plain" }, texts(render.build(display(data), 80)))
  end)

  it("counts an image as one line and never cuts it", function()
    config.setup({ images = { enabled = true }, output = { max_lines = 2 } })
    local placed = {}
    image.place = function(_, name, _, cols, rows)
      placed[#placed + 1] = { name, cols, rows }
      return { id = 1, cols = cols, rows = rows, hl = "NbxImage1" }
    end
    stub({ x = { png = "", cols = 30, rows = 4 }, y = { png = "", cols = 100, rows = 2, text = "Y" } })
    local state = display({ ["text/latex"] = "a\n$$x$$\nb\n$$x$$" })
    local lines = texts(render.build(state, 20))
    assert.same({ { 2, 20, 3 } }, placed)
    assert.equals(1 + 3 + 1, #lines)
    assert.truthy(lines[5]:find("… 2 more lines", 1, true))
    -- Too wide to stay readable: text instead.
    assert.same({ "Y" }, texts(render.build(display({ ["text/latex"] = "$$y$$" }), 20)))
  end)

  it("does not convert what is not shown", function()
    config.setup({ images = { enabled = false }, output = { max_lines = 1 } })
    local asked = {}
    stub({})
    worker.get = function(formula)
      asked[#asked + 1] = formula.tex
    end
    render.build(display({ ["text/latex"] = "$a$ b\n$$c$$\n$d$ e" }), 80)
    assert.same({ "a" }, asked)

    config.setup({ images = { enabled = false } })
    asked = {}
    render.build(display({ ["text/latex"] = ("$a$ "):rep(600) }), 80)
    assert.equals(500, #asked)
  end)

  it("sends only base64 to the terminal", function()
    local place, sent = image.place, nil
    image.place = function(_, _, png)
      sent = png
      return {}
    end
    local head = vim.base64.encode("\137PNG\r\n\26\n\0\0\0\rIHDR\0\0\0\1\0\0\0\1\8\6\0")
    image.get({}, "image/png", head .. "\27\\\27]0;title\7", 10)
    assert.is_nil(sent)
    image.get({}, "image/png", { head .. "\n", "AAAA\n" }, 10)
    assert.equals(head .. "AAAA", sent)
    image.place = place
  end)

  it("replaces and frees the images of an output", function()
    local sent = {}
    local ui_send, write = vim.api.nvim_ui_send, io.stdout.write
    if not ui_send then
      return
    end
    vim.api.nvim_ui_send = function(data)
      sent[#sent + 1] = data
    end
    local owner = {}
    local ok, err = pcall(function()
      local a = image.place(owner, 1, "QQ==", 4, 2)
      assert.equals(a, image.place(owner, 1, "QQ==", 4, 2))
      assert.equals(1, #sent)
      local b = image.place(owner, 1, "QQ==", 3, 2)
      assert.equals(a.id, b.id)
      image.place(owner, 2, "QQ==", 4, 2)
      sent = {}
      image.free(owner)
      assert.equals(2, #sent)
    end)
    vim.api.nvim_ui_send = ui_send
    assert(ok, err)
  end)
end)

describe("math worker", function()
  local real_supported = image.supported

  after_each(function()
    image.supported = real_supported
    config.setup({ images = { enabled = false } })
    worker.stop()
    worker.reset()
    h.close()
  end)

  local function get(formula)
    local done, result = false, nil
    result = worker.get(formula, {}, function()
      done = true
    end)
    if result == nil then
      assert(
        vim.wait(120000, function()
          return done
        end, 20),
        "timed out waiting for the math worker"
      )
      result = worker.get(formula, {}, function() end)
    end
    return result
  end

  local function text(tex)
    local result = get({ tex = tex, display = false, source = tex })
    return result and result.text
  end

  run("writes formulas as unambiguous Unicode", function()
    for tex, expected in pairs({
      ["a^2 + b^2"] = "a² + b²",
      ["\\frac{1}{1+x}"] = "1/(1 + x)",
      ["\\frac{1}{2}x"] = "(1/2)x",
      ["\\frac{1}{2a}"] = "1/(2a)",
      ["\\log\\frac{a}{b}"] = "log (a/b)",
      ["{a+b}^2"] = "(a + b)²",
      ["\\sum_{i=1}^{n} x_i"] = "∑ᵢ₌₁ⁿ xᵢ",
      ["x \\in \\mathbb{R}^{d}"] = "x ∈ ℝᵈ",
      ["e^{-x^2}"] = "e^(−x²)",
      ["a<b \\text{ & <c}"] = "a < b & <c",
      ["\\frac{\\partial L}{\\partial w}"] = "∂L/∂w",
    }) do
      assert.equals(expected, text(tex))
    end
  end)

  run("refuses what it would get wrong", function()
    assert.is_false(text("\\nosuchcommand{x}"))
    assert.is_false(text("\\begin{nosuchenv}x\\end{nosuchenv}"))
    assert.is_false(text("\\begin{pmatrix}1&2\\end{pmatrix}"))
  end)

  run("typesets display math", function()
    if vim.fn.executable("magick") ~= 1 and vim.fn.executable("convert") ~= 1 then
      return
    end
    image.supported = function()
      return true
    end
    local result = get({ tex = "\\begin{cases}1 & x<0\\\\2\\end{cases}", display = true })
    assert.equals("\137PNG", vim.base64.decode(result.png):sub(1, 4))
    assert.is_true(result.rows >= 2 and result.cols >= 4)
  end)

  run("keeps paths and URLs in formulas away from ImageMagick", function()
    if vim.fn.executable("magick") ~= 1 and vim.fn.executable("convert") ~= 1 then
      return
    end
    image.supported = function()
      return true
    end
    local function png(tex)
      return get({ tex = tex, display = true }).png
    end
    local plain, red = png("x"), png("\\color{red} x")
    assert.is_string(plain)
    assert.are_not.equal(plain, red)
    -- Such colors are dropped, so the formula has the default one.
    assert.equals(plain, png("\\color{/etc/passwd} x"))
    assert.equals(plain, png("\\color{somefile} x"))
    assert.equals(plain, png("\\textcolor{url(http://127.0.0.1/)}{x}"))
    assert.equals(plain, png("\\style{fill:url(http://127.0.0.1/)}{x}"))
  end)

  run("does not draw huge images", function()
    image.supported = function()
      return true
    end
    local result = get({ tex = ("x+"):rep(3000) .. "x", display = true })
    assert.is_nil(result and result.png)
  end)

  run("ignores uv settings of the project", function()
    local dir, cwd = vim.fn.tempname(), vim.fn.getcwd()
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ "not toml" }, dir .. "/uv.toml")
    vim.cmd.cd(dir)
    local ok, result = pcall(text, "a^2")
    vim.cmd.cd(cwd)
    assert(ok, result)
    assert.equals("a²", result)
  end)

  run("updates the notebook when the math is ready", function()
    local _, st = h.open()
    local state = st.layout[2].state
    state.outputs = display({ ["text/latex"] = "so \\(a^2\\)" }).outputs
    state.dirty = true
    require("nbx.notebook").sync(st)
    local function shown()
      return table.concat(texts(state.virt), "\n")
    end
    assert.truthy(shown():find("so \\(a^2\\)", 1, true))
    assert(
      vim.wait(120000, function()
        return shown():find("so a²", 1, true) ~= nil
      end, 20),
      shown()
    )
  end)

  it("logs what the worker prints", function()
    local marker = "stderr " .. vim.uv.hrtime()
    config.setup({
      images = { enabled = false },
      math = { cmd = { "sh", "-c", 'echo "$0" >&2; exec cat >/dev/null', marker } },
    })
    worker.get({ tex = "x", display = false, source = "x" }, {}, function() end)
    local path = require("nbx.rpc").log_path("math")
    assert.is_true(vim.wait(5000, function()
      -- The command line is logged too, so look for a line of its own.
      return h.read(path):find("\n" .. marker .. "\n", 1, true) ~= nil
    end, 20))
  end)

  it("falls back to source when it cannot run", function()
    config.setup({ images = { enabled = false }, math = { cmd = { "false" } } })
    local notify, message = vim.notify, nil
    vim.notify = function(text_)
      message = text_
    end
    local result = get({ tex = "x", display = false })
    vim.wait(2000, function()
      return message ~= nil
    end, 10)
    vim.notify = notify
    assert.is_false(result)
    assert.truthy(message:find("math worker", 1, true))
    assert.is_false(worker.available())
  end)
end)
