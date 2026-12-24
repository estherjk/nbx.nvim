-- Everything drawn on top of the buffer: cell borders, markdown styling and
-- cell outputs (as virtual lines below each code cell).
local ansi = require("nbx.ansi")
local config = require("nbx.config")
local image = require("nbx.image")
local ipynb = require("nbx.ipynb")
local math_worker = require("nbx.math")
local rich = require("nbx.rich")

local api = vim.api
local M = {}

M.ns_ui = api.nvim_create_namespace("nbx.ui")
M.ns_out = api.nvim_create_namespace("nbx.out")

local RULE = string.rep("─", 400)
local has_overflow = vim.fn.has("nvim-0.11") == 1

function M.setup_hl()
  local function def(name, opts)
    opts.default = true
    api.nvim_set_hl(0, name, opts)
  end
  def("NbxCellBorder", { link = "LineNr" })
  def("NbxCellLabel", { link = "Special" })
  def("NbxCellType", { link = "Comment" })
  def("NbxRunning", { link = "DiagnosticWarn" })
  def("NbxQueued", { link = "DiagnosticInfo" })
  def("NbxOk", { link = "DiagnosticOk" })
  def("NbxError", { link = "DiagnosticError" })
  def("NbxOutput", { link = "Normal" })
  def("NbxMath", { link = "NbxOutput" })
  def("NbxStderr", { link = "WarningMsg" })
  def("NbxOutputBorder", { link = "NonText" })
  def("NbxOutputMore", { link = "Comment" })
  for level = 1, 6 do
    def("NbxMdH" .. level, { link = "@markup.heading." .. level .. ".markdown" })
  end
  def("NbxMdBold", { bold = true })
  def("NbxMdItalic", { italic = true })
  def("NbxMdCode", { link = "@markup.raw.markdown_inline" })
  def("NbxMdFence", { link = "@markup.raw.block.markdown" })
  def("NbxMdLink", { link = "@markup.link.url" })
  def("NbxMdBullet", { link = "@markup.list" })
  def("NbxMdQuote", { link = "@markup.quote" })
  -- Markdown text sits in Python comments; paint it like ordinary text.
  local normal = api.nvim_get_hl(0, { name = "Normal", link = false })
  api.nvim_set_hl(0, "NbxMarkdown", { fg = normal.fg, nocombine = true, default = true })
end

-- Cell chrome ----------------------------------------------------------------

local function format_duration(seconds)
  if seconds < 1 then
    return ("%dms"):format(math.floor(seconds * 1000 + 0.5))
  elseif seconds < 60 then
    return ("%.1fs"):format(seconds)
  end
  return ("%dm %ds"):format(math.floor(seconds / 60), math.floor(seconds % 60))
end

local function border(cell)
  local state = cell.state
  local chunks = { { "── ", "NbxCellBorder" } }
  if cell.type ~= "code" then
    chunks[#chunks + 1] = { cell.type, "NbxCellType" }
  else
    local count = state.execution_count
    local label = type(count) == "number" and tostring(count) or " "
    if state.status == "running" then
      label = "*"
    end
    chunks[#chunks + 1] = { "[" .. label .. "]", "NbxCellLabel" }
    if state.status == "running" then
      chunks[#chunks + 1] = { " ● running", "NbxRunning" }
    elseif state.status == "queued" then
      chunks[#chunks + 1] = { " ◌ queued", "NbxQueued" }
    elseif state.result == "ok" then
      local took = state.duration and (" " .. format_duration(state.duration)) or ""
      chunks[#chunks + 1] = { " ✓" .. took, "NbxOk" }
    elseif state.result == "error" then
      chunks[#chunks + 1] = { " ✗ error", "NbxError" }
    elseif state.result == "aborted" then
      chunks[#chunks + 1] = { " ◌ skipped", "NbxQueued" }
    end
  end
  chunks[#chunks + 1] = { " " .. RULE, "NbxCellBorder" }
  return chunks
end

local function mark(buf, row, col, opts)
  opts.strict = false
  pcall(api.nvim_buf_set_extmark, buf, M.ns_ui, row, col, opts)
end

local INLINE = {
  { "()`[^`]+`()", "NbxMdCode" },
  { "()%*%*[^*]+%*%*()", "NbxMdBold" },
  { "()__[^_]+__()", "NbxMdBold" },
  { "()%[[^%]]+%]%([^)]+%)()", "NbxMdLink" },
}

--- Whether a notebook may show images from the web.
---@return boolean
function M.remote_images(st)
  if st.remote_images ~= nil then
    return st.remote_images
  end
  return config.options.images.remote
end

--- What an image link points to: a local file, or a web address if the user
--- allows those. Notebooks are not trusted, so nothing else that could reach the
--- network is accepted.
---@param target string what is between the parentheses
---@param dir string directory of the notebook
---@param allow_remote boolean
---@return string? path file or URL
---@return boolean? remote
local function image_path(target, dir, allow_remote)
  target = vim.trim(target)
  local path = target:match("^<([^>]*)>")
  if not path then
    path = target:gsub('%s+"[^"]*"$', ""):gsub("%s+'[^']*'$", "")
  end
  if path:find("^[Hh][Tt][Tt][Pp][Ss]://[^%s%c]+$") then
    if allow_remote then
      return path, true
    end
    return nil
  end
  path = vim.uri_decode(path)
  if path == "" or path:find("^%a[%w+.-]+:") or path:find("^[/\\][/\\]") then
    return nil
  end
  if not path:find("^/") and not path:find("^%a:[/\\]") then
    path = dir .. "/" .. path
  end
  return vim.fs.normalize(path, { expand_env = false })
end

-- Images shown per markdown cell; each may have to be converted.
local MAX_IMAGES = 50

--- Collect the image links of a line of markdown.
local function find_images(text, row, ctx)
  if not text:find("![", 1, true) then
    return
  end
  -- Blank out code spans and escapes.
  text = text:gsub("(`+)(.-)%1", function(ticks, code)
    return (" "):rep(2 * #ticks + #code)
  end)
  text = text:gsub("\\!", "  ")
  for target in text:gmatch("!%b[](%b())") do
    local path, remote = image_path(target:sub(2, -2), ctx.dir, ctx.remote)
    if path and #ctx.images < MAX_IMAGES then
      ctx.images[#ctx.images + 1] = { row = row, path = path, remote = remote }
    end
  end
end

local function markdown_line(buf, row, line, ctx, styled)
  local prefix = (line:sub(1, 2) == "# " and 2) or (line == "#" and 1) or 0
  if prefix > 0 then
    mark(buf, row, 0, { end_col = prefix, conceal = "" })
  end
  if #line > prefix then
    mark(buf, row, prefix, { end_col = #line, hl_group = "NbxMarkdown", priority = 150 })
  end
  if not styled then
    return
  end
  local text = line:sub(prefix + 1)
  local function hl(s, e, group)
    mark(buf, row, prefix + s - 1, { end_col = prefix + e - 1, hl_group = group, priority = 160 })
  end
  if text:find("^%s*```") or text:find("^%s*~~~") then
    ctx.fence = not ctx.fence
    hl(1, #text + 1, "NbxMdFence")
    return
  end
  if ctx.fence then
    hl(1, #text + 1, "NbxMdFence")
    return
  end
  find_images(text, row, ctx)
  local hashes = text:match("^(#+)%s")
  if hashes and #hashes <= 6 then
    hl(1, #text + 1, "NbxMdH" .. #hashes)
    return
  end
  if text:find("^%s*>") then
    hl(1, #text + 1, "NbxMdQuote")
  end
  local bs, be = text:find("^%s*[-*+]%s")
  if not bs then
    bs, be = text:find("^%s*%d+[.)]%s")
  end
  if bs then
    hl(bs, be, "NbxMdBullet")
  end
  for _, rule in ipairs(INLINE) do
    for s, e in text:gmatch(rule[1]) do
      hl(s, e, rule[2])
    end
  end
  for s, e in text:gmatch("()%*[^*%s][^*]-%*()") do
    if text:sub(s - 1, s - 1) ~= "*" and text:sub(e, e) ~= "*" then
      hl(s, e, "NbxMdItalic")
    end
  end
end

--- Redraw cell borders and markdown styling, and note the images to show.
function M.decorate(st)
  local buf = st.buf
  api.nvim_buf_clear_namespace(buf, M.ns_ui, 0, -1)
  for _, cell in ipairs(st.layout) do
    if cell.start >= 0 then
      mark(buf, cell.start, 0, {
        virt_text = border(cell),
        virt_text_pos = "overlay",
        hl_mode = "combine",
        priority = 200,
      })
    end
    if cell.type ~= "code" then
      local ctx = { images = {}, dir = vim.fs.dirname(st.path), remote = M.remote_images(st) }
      for row = cell.start + 1, cell.stop do
        markdown_line(buf, row, st.lines[row + 1], ctx, cell.type == "markdown")
      end
      cell.images = ctx.images
    end
  end
end

-- Outputs --------------------------------------------------------------------

-- Formulas converted per cell; the rest stay source. Has to be well below the
-- size of the cache in math.lua, or a cell could push out its own formulas.
local MAX_FORMULAS = 500
-- Lines of text shown for an expanded cell, which is redrawn as output arrives.
local MAX_EXPANDED = 5000

local PAD = { "│ ", "NbxOutputBorder" }

local function strip_html(html)
  local text = html:gsub("<style.->.-</style>", ""):gsub("<script.->.-</script>", ""):gsub("<br%s*/?>", "\n")
  text = text:gsub("</t[dh]>", "\t"):gsub("</tr>", "\n"):gsub("</p>", "\n"):gsub("<[^>]+>", "")
  text = text:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&nbsp;", " "):gsub("&amp;", "&")
  return (text:gsub("\n%s*\n+", "\n"))
end

--- Whether text is a default repr that says nothing about the content, such as
--- "<IPython.core.display.Latex object>" or "<__main__.Foo at 0x10a>".
local function is_placeholder(text)
  text = vim.trim(text)
  return text:find("^<[^\n]+ object>$") ~= nil or text:find("^<[^\n]+ at 0x%x+>$") ~= nil
end

--- Whether a bundle has plain text worth reading.
local function has_plain(data)
  return data["text/plain"] ~= nil and not is_placeholder(ipynb.text(data["text/plain"]))
end

--- The text to show for a mime bundle that has no usable image.
local function bundle_text(data)
  local order = { "text/plain", "text/markdown", "text/latex" }
  if not has_plain(data) then
    order = { "text/markdown", "text/latex", "text/plain" }
  end
  for _, mime in ipairs(order) do
    if data[mime] ~= nil then
      return ipynb.text(data[mime])
    end
  end
  if data["text/html"] ~= nil then
    return strip_html(ipynb.text(data["text/html"]))
  end
  if data["application/json"] ~= nil then
    return vim.inspect(data["application/json"])
  end
  local mimes = vim.tbl_keys(data)
  table.sort(mimes)
  return #mimes > 0 and ("[" .. table.concat(mimes, ", ") .. "]") or ""
end

--- The Markdown or LaTeX of a bundle, parsed, if it should be drawn as such.
--- Otherwise the bundle is shown as text.
---@param get fun(formula: nbx.Math): nbx.MathResult|false|nil
---@return nbx.RichBlock[]?
local function rich_blocks(data, get)
  local source = data["text/markdown"] or data["text/latex"]
  if source == nil then
    return nil
  end
  local plain = has_plain(data)
  if plain and not math_worker.available() then
    return nil
  end
  local blocks, formulas = rich.parse(ipynb.text(source))
  if plain then
    -- Plain text beats LaTeX source, so keep it until all the math is there.
    if #formulas == 0 and data["text/markdown"] == nil then
      return nil
    end
    local ready = true
    for _, formula in ipairs(formulas) do
      ready = get(formula) and ready
    end
    if not ready then
      return nil
    end
  end
  return blocks
end

--- Walk the outputs of a cell, calling back for each block of text or image.
---@param state table
---@param on_text fun(text: string, hl: string)
---@param on_image? fun(output: table, mime: string, data: table): boolean?
---@param on_rich? fun(output: table, data: table): boolean?
local function each_output(state, on_text, on_image, on_rich)
  for _, output in ipairs(state.outputs or {}) do
    local kind = output.output_type
    if kind == "stream" then
      on_text(ipynb.text(output.text), output.name == "stderr" and "NbxStderr" or "NbxOutput")
    elseif kind == "error" then
      local trace = type(output.traceback) == "table" and table.concat(output.traceback, "\n") or ""
      if trace == "" then
        trace = tostring(output.ename or "Error") .. ": " .. tostring(output.evalue or "")
      end
      on_text(trace, "NbxOutput")
    elseif kind == "display_data" or kind == "execute_result" then
      local data = type(output.data) == "table" and output.data or {}
      local mime = image.pick(data)
      local shown = mime and on_image and on_image(output, mime, data)
      if not shown and not mime and on_rich then
        shown = on_rich(output, data)
      end
      if not shown then
        local text = bundle_text(data)
        if mime and data["text/plain"] == nil then
          text = "[" .. mime .. "]"
        end
        on_text(text, "NbxOutput")
      end
    end
  end
end

--- Rows a text fills at `width` cells. Ignores word breaks, so it may be low.
local function estimate_rows(text, width)
  return math.max(1, math.ceil(api.nvim_strwidth(text) / width))
end

--- Break a row of chunks into rows of at most `width` cells, between words
--- where possible. Highlights carry over; a space at a break may be dropped.
---@param chunks table[]
---@param width integer
---@param limit integer stop after this many rows
---@return table[][] rows
---@return integer rest estimated number of rows left out
local function wrap(chunks, width, limit)
  local parts = {}
  for i, chunk in ipairs(chunks) do
    parts[i] = chunk[1]
  end
  local text = table.concat(parts)
  local plain = not text:find("[^\32-\126]")
  if plain and #text <= width then
    return { chunks }, 0
  end

  -- Only look at as much text as the rows can hold, with room for wide
  -- characters and combining marks.
  local head = text
  local max_bytes = limit * width * 16
  if #text > max_bytes then
    head = text:sub(1, max_bytes + vim.str_utf_start(text, max_bytes + 1))
  end

  -- Byte ranges of the rows. Characters keep their combining marks.
  local ranges = {}
  local first, byte, cells = 1, 1, 0
  local space, space_cells -- just past the last space that follows a word
  local in_word = false
  for _, char in ipairs(vim.fn.split(head, [[\zs]])) do
    local w = char:find("^[\32-\126]$") and 1 or api.nvim_strwidth(char)
    local skip = false
    if cells + w > width and byte > first then
      if char == " " then
        ranges[#ranges + 1] = { first, byte - 1 }
        first, cells, skip = byte + 1, 0, true
      elseif space and cells - space_cells + w <= width then
        ranges[#ranges + 1] = { first, space - 1 }
        first, cells = space, cells - space_cells
      else
        ranges[#ranges + 1] = { first, byte - 1 }
        first, cells = byte, 0
      end
      if #ranges == limit then
        break
      end
      space, in_word = nil, cells > 0
    end
    byte = byte + #char
    if not skip then
      cells = cells + w
      if char ~= " " then
        in_word = true
      elseif in_word then
        space, space_cells = byte, cells
      end
    end
  end
  if #ranges < limit then
    if first <= #head or #ranges == 0 then
      ranges[#ranges + 1] = { first, #head }
    end
    first = #head + 1
  end
  local rest = first <= #text and estimate_rows(text:sub(first), width) or 0

  local rows = {}
  local i, offset = 1, 0 -- offset: bytes before chunk i
  for r, range in ipairs(ranges) do
    local row = {}
    while chunks[i] and offset < range[2] do
      local piece = chunks[i][1]:sub(math.max(range[1] - offset, 1), range[2] - offset)
      if piece ~= "" then
        row[#row + 1] = { piece, chunks[i][2] }
      end
      if offset + #chunks[i][1] > range[2] then
        break
      end
      offset = offset + #chunks[i][1]
      i = i + 1
    end
    rows[r] = row
  end
  return rows, rest
end

--- Virtual lines for the outputs of one cell.
---@param state table cell state
---@param max_cols integer cells available to the right of the border
---@param on_change? fun() called when math that is not ready yet can be drawn
---@return table[] virt_lines
function M.build(state, max_cols, on_change)
  local max_lines = config.options.output.max_lines
  if state.expanded then
    max_lines = math.max(max_lines, MAX_EXPANDED)
  end
  local wrapped = config.options.output.wrap
  local lines, shown, hidden = {}, 0, 0
  local estimated = false
  local show_images = image.supported()

  local function hide(rows)
    hidden = hidden + rows
    estimated = estimated or rows > 1
  end

  -- Add one line of text while there is room.
  local function add_line(chunks)
    local fitted, rest = { chunks }, 0
    if wrapped then
      fitted, rest = wrap(chunks, max_cols, max_lines - shown)
    end
    for _, line in ipairs(fitted) do
      table.insert(line, 1, PAD)
      lines[#lines + 1] = line
      shown = shown + 1
    end
    hide(rest)
  end

  local function add_image(img)
    for _, row in ipairs(image.rows(img)) do
      lines[#lines + 1] = { PAD, { row, img.hl } }
    end
  end

  local requested = {}
  local count = 0
  local function get_math(formula)
    if not requested[formula] then
      if count >= MAX_FORMULAS then
        return false
      end
      requested[formula] = true
      count = count + 1
    end
    return math_worker.get(formula, state, on_change or function() end)
  end

  -- A formula on lines of its own: typeset, else in Unicode, else as source.
  -- An image counts as one line, and is never cut.
  local function add_math(output, index, formula)
    if shown >= max_lines then
      return hide(1)
    end
    local result = get_math(formula)
    if result and result.png and show_images then
      local cols, rows = image.shrink(result.cols, result.rows, max_cols)
      if cols then
        add_image(image.place(output, index, result.png, cols, rows))
        shown = shown + 1
        return
      end
    end
    local text = result and result.text or formula.source
    for _, row in ipairs(vim.split(text, "\n", { plain = true })) do
      if shown < max_lines then
        add_line({ { row, "NbxMath" } })
      else
        hide(1)
      end
    end
  end

  local function add_spans(spans)
    local chunks = {}
    for _, span in ipairs(spans) do
      local text, hl = span.text, { "NbxOutput" }
      if span.math then
        local result = shown < max_lines and get_math(span.math)
        text = result and result.text or span.math.source:gsub("%s*\n%s*", " ")
        hl = { "NbxMath" }
      end
      chunks[#chunks + 1] = { text, vim.list_extend(hl, span.hl) }
    end
    if #chunks == 0 then
      chunks[1] = { "", "NbxOutput" }
    end
    if shown < max_lines then
      return add_line(chunks)
    end
    local text = table.concat(vim.tbl_map(function(chunk)
      return chunk[1]
    end, chunks))
    hide(wrapped and estimate_rows(text, max_cols) or 1)
  end

  each_output(state, function(text, hl)
    local parser = ansi.new(hl)
    local rows = ansi.lines(text)
    if rows[#rows] == "" then
      rows[#rows] = nil
    end
    for _, row in ipairs(rows) do
      if shown < max_lines then
        add_line(parser:feed((row:gsub("%z", ""):gsub("\t", "    "))))
      else
        hide(wrapped and #row > max_cols and estimate_rows(ansi.strip(row), max_cols) or 1)
      end
    end
  end, function(output, mime, data)
    local img = show_images and image.get(output, mime, data[mime], max_cols)
    if img then
      add_image(img)
    end
    return img ~= nil and img ~= false
  end, function(output, data)
    local blocks = rich_blocks(data, get_math)
    for index, block in ipairs(blocks or {}) do
      if block.math then
        add_math(output, index, block.math)
      else
        add_spans(block.spans)
      end
    end
    return blocks ~= nil
  end)

  state.hidden = hidden
  if hidden > 0 then
    lines[#lines + 1] = {
      PAD,
      {
        ("… %s%d more line%s (%s the full output to see them)"):format(
          estimated and "about " or "",
          hidden,
          hidden == 1 and "" or "s",
          state.expanded and "open" or "expand or open"
        ),
        "NbxOutputMore",
      },
    }
  end
  return lines
end

--- The complete output of a cell as text, ANSI colours included.
---@param state table
---@return string
function M.plain(state)
  local parts = {}
  each_output(state, function(text)
    local rows = ansi.lines(text)
    if rows[#rows] == "" then
      rows[#rows] = nil
    end
    parts[#parts + 1] = table.concat(rows, "\n")
  end)
  return table.concat(parts, "\n")
end

local function text_width(buf)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    -- Maybe shown in another tab page.
    win = vim.fn.win_findbuf(buf)[1]
  end
  if not win then
    return 80
  end
  local info = vim.fn.getwininfo(win)[1]
  return math.max(20, info.width - info.textoff)
end

--- Put blank rows below a cell, and above its output lines if there are any.
local function pad(lines)
  local has_output = #lines > 0
  for _ = 1, config.options.output.padding do
    if has_output then
      table.insert(lines, 1, { { "" } })
    end
    lines[#lines + 1] = { { "" } }
  end
  return lines
end

local function drop(buf, state)
  if state.out_mark then
    pcall(api.nvim_buf_del_extmark, buf, M.ns_out, state.out_mark)
    state.out_mark = nil
  end
  for _, m in ipairs(state.image_marks or {}) do
    pcall(api.nvim_buf_del_extmark, buf, M.ns_out, m.id)
  end
  state.image_marks = nil
end

--- Show the images linked in a markdown cell below their lines.
---@return table[] virt_lines for the last line of the cell, which has the
--- padding below it too: the order of two marks on one line is not defined
---@return string key changes when these lines do
local function previews(st, cell, width)
  local buf = st.buf
  local state = cell.state
  local rows, used = {}, {}
  if cell.images and #cell.images > 0 and image.supported() then
    for _, link in ipairs(cell.images) do
      -- Also if it cannot be shown, so that it is not converted every time.
      used[link.path] = true
      local img
      if link.remote then
        img = image.remote(state, link.path, width, function()
          require("nbx.notebook").refresh(st, 20)
        end)
      else
        img = image.file(state, link.path, width)
      end
      if img then
        local last = rows[#rows]
        if not last or last.row ~= link.row then
          last = { row = link.row, lines = {}, key = "" }
          rows[#rows + 1] = last
        end
        for _, text in ipairs(image.rows(img)) do
          last.lines[#last.lines + 1] = { { text, img.hl } }
        end
        last.key = last.key .. ("%d:%dx%d "):format(img.id, img.cols, img.rows)
      end
    end
  end
  image.keep(state, used)

  local tail = rows[#rows]
  if tail and tail.row == cell.stop then
    rows[#rows] = nil
  else
    tail = { lines = {}, key = "" }
  end
  local marks = state.image_marks or {}
  for i, item in ipairs(rows) do
    local old = marks[i]
    local pos = old and api.nvim_buf_get_extmark_by_id(buf, M.ns_out, old.id, {})
    if not pos or pos[1] ~= item.row or old.key ~= item.key then
      local id = api.nvim_buf_set_extmark(buf, M.ns_out, item.row, 0, {
        id = old and old.id,
        virt_lines = item.lines,
        virt_lines_overflow = has_overflow and "scroll" or nil,
      })
      marks[i] = { id = id, key = item.key }
    end
  end
  for i = #marks, #rows + 1, -1 do
    pcall(api.nvim_buf_del_extmark, buf, M.ns_out, marks[i].id)
    marks[i] = nil
  end
  state.image_marks = marks
  return tail.lines, tail.key
end

--- Place the outputs and padding of every cell under its last line, and the
--- images of markdown cells under their links.
function M.outputs(st)
  local buf = st.buf
  local width = text_width(buf)
  local seen = {}
  for _, cell in ipairs(st.layout) do
    local state = cell.state
    seen[state] = true
    local rebuilt = false
    local tail, tail_key = previews(st, cell, width)
    if
      state.dirty
      or not state.virt
      or state.virt_width ~= width
      or state.virt_type ~= cell.type
      or state.virt_images ~= tail_key
    then
      local lines = cell.type == "code"
          and M.build(state, width - vim.fn.strwidth(PAD[1]), function()
            state.dirty = true
            require("nbx.notebook").refresh(st, 20)
          end)
        or {}
      state.virt = vim.list_extend(tail, pad(lines))
      state.virt_images = tail_key
      state.virt_width = width
      state.virt_type = cell.type
      state.dirty = false
      rebuilt = true
    end
    if #state.virt == 0 then
      drop(buf, state)
    else
      local pos = state.out_mark and api.nvim_buf_get_extmark_by_id(buf, M.ns_out, state.out_mark, {})
      if rebuilt or not pos or pos[1] ~= cell.stop then
        local row = math.max(cell.stop, 0)
        state.out_mark = api.nvim_buf_set_extmark(buf, M.ns_out, row, 0, {
          id = state.out_mark,
          virt_lines = state.virt,
          virt_lines_overflow = has_overflow and "scroll" or nil,
        })
      end
    end
  end
  for _, state in pairs(st.cells) do
    if not seen[state] then
      drop(buf, state)
      -- Read again if undo brings the cell back.
      image.free(state)
    end
  end
  if st.head and not seen[st.head] then
    drop(buf, st.head)
  end
end

return M
