-- Splits Markdown or LaTeX output into styled lines and math. Pure text in,
-- tables out; render.lua decides how each piece is drawn.
local M = {}

---@class nbx.Math
---@field tex string without delimiters
---@field source string as written
---@field display boolean

---@class nbx.RichSpan
---@field text? string
---@field math? nbx.Math
---@field hl string[] highlight groups on top of the default

---@class nbx.RichBlock
---@field math? nbx.Math a formula on lines of its own
---@field spans? nbx.RichSpan[] one line of text

local ENVIRONMENTS = {}
for name in
  ("equation align alignat flalign gather multline eqnarray aligned alignedat gathered split cases dcases"):gmatch(
    "%a+"
  )
do
  ENVIRONMENTS[name] = true
end

-- While lines are styled, a formula is stood in for by \1<index>\2. Control
-- characters are removed from the input first, so these cannot clash.
local SLOT = "\1(%d+)\2"

--- End of inline math that starts after `from`; it may not span paragraphs.
local function closing(text, from, delimiter)
  local s, e = text:find(delimiter, from, true)
  if s and s > from and not text:sub(from, s - 1):find("\n[ ]*\n") then
    return s, e
  end
end

--- `$` is also a currency sign. Same rules as pandoc: no space just inside
--- the delimiters and no digit after the closing one.
local function closing_dollar(text, from)
  if text:find("^[%s$]", from) then
    return nil
  end
  local at = from
  while true do
    local s = text:find("[\\$]", at)
    if not s then
      return nil
    elseif text:sub(s, s) == "\\" then
      at = s + 2
    elseif text:find("^%s", s - 1) or text:find("^%d", s + 1) or text:sub(from, s):find("\n[ ]*\n") then
      return nil
    else
      return s, s
    end
  end
end

--- Replace the math in text by slots.
---@return string text, nbx.Math[] formulas
local function extract(text)
  local out, formulas = {}, {}
  local pos, plain = 1, 1

  local function formula(s, e, tex, display)
    out[#out + 1] = text:sub(plain, s - 1)
    formulas[#formulas + 1] = { tex = vim.trim(tex), source = text:sub(s, e), display = display }
    local slot = "\1" .. #formulas .. "\2"
    out[#out + 1] = display and ("\n" .. slot .. "\n") or slot
    pos, plain = e + 1, e + 1
  end

  while true do
    local at = text:find("[\\$`~]", pos)
    if not at then
      break
    end
    local char = text:sub(at, at)
    local s, e
    if char == "`" or char == "~" then
      -- Skip code spans and fenced blocks.
      local run = text:match("^" .. char .. "+", at)
      local line_start = text:sub(1, at - 1):match("[^\n]*$")
      if #run >= 3 and line_start:find("^%s*$") then
        s, e = text:find("\n[ ]*" .. run, at + #run)
        e = e or #text
      elseif char == "`" then
        s, e = closing(text, at + #run, run)
      end
      pos = (e or at + #run - 1) + 1
    elseif char == "$" then
      if text:sub(at + 1, at + 1) == "$" then
        s, e = closing(text, at + 2, "$$")
        if s then
          formula(at, e, text:sub(at + 2, s - 1), true)
        else
          pos = at + 2
        end
      else
        s, e = closing_dollar(text, at + 1)
        if s then
          formula(at, e, text:sub(at + 1, s - 1), false)
        else
          pos = at + 1
        end
      end
    else
      local after = text:sub(at + 1, at + 1)
      local env = text:match("^begin{(%a+)%*?}", at + 1)
      if after == "(" then
        s, e = closing(text, at + 2, "\\)")
      elseif after == "[" then
        s, e = closing(text, at + 2, "\\]")
      elseif env and ENVIRONMENTS[env] then
        local name = text:match("^begin(%b{})", at + 1)
        s, e = text:find("\\end" .. name, at, true)
      end
      if not s then
        pos = at + 2
      elseif env then
        formula(at, e, text:sub(at, e), true)
      else
        formula(at, e, text:sub(at + 2, s - 1), after == "[")
      end
    end
  end
  out[#out + 1] = text:sub(plain)
  return table.concat(out), formulas
end

local function with(hl, group)
  local copy = vim.list_slice(hl)
  copy[#copy + 1] = group
  return copy
end

local INLINE = {
  { "`([^`]+)`", "NbxMdCode", literal = true },
  { "%*%*([^%s*][^*]*)%*%*", "NbxMdBold" },
  { "%*([^%s*][^*]*)%*", "NbxMdItalic" },
  { "(%[[^%]]+%]%([^)%s]+%))", "NbxMdLink", literal = true },
}

--- Append the spans of a piece of text, without its inline markers.
local function style(spans, text, hl, formulas, literal)
  local first, last, inner, rule
  if not literal then
    for _, r in ipairs(INLINE) do
      local s, e, body = text:find(r[1])
      if s and not body:find("%s$") and (not first or s < first) then
        first, last, inner, rule = s, e, body, r
      end
    end
  end
  if first then
    style(spans, text:sub(1, first - 1), hl, formulas, true)
    style(spans, inner, with(hl, rule[2]), formulas, rule.literal)
    return style(spans, text:sub(last + 1), hl, formulas)
  end
  local pos = 1
  while true do
    local s, e, index = text:find(SLOT, pos)
    local piece = text:sub(pos, (s or 0) - 1)
    if piece ~= "" then
      spans[#spans + 1] = { text = (piece:gsub("\\%$", "$")), hl = hl }
    end
    if not s then
      return
    end
    spans[#spans + 1] = { math = formulas[tonumber(index)], hl = hl }
    pos = e + 1
  end
end

---@param text string
---@return nbx.RichBlock[] blocks, nbx.Math[] formulas
function M.parse(text)
  text = text:gsub("\r\n?", "\n"):gsub("\t", "    "):gsub("[%z\1-\9\11-\31\127]", "")
  local body, formulas = extract(text)
  local blocks = {}
  local blank = true -- drop leading blank lines and runs of them
  local fence

  local function add(block)
    blocks[#blocks + 1] = block
    blank = false
  end

  for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
    local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    local alone = line:match("^%s*" .. SLOT .. "%s*$")
    if fence then
      add({ spans = { { text = line, hl = { "NbxMdFence" } } } })
      if mark and mark:sub(1, #fence) == fence then
        fence = nil
      end
    elseif mark then
      fence = mark
      add({ spans = { { text = line, hl = { "NbxMdFence" } } } })
    elseif alone then
      -- A formula alone on its line has the room of display math, however it
      -- was delimited. SymPy, for one, writes its results as `$...$`. It has
      -- its own spacing, so blank lines around it go.
      local formula = formulas[tonumber(alone)]
      formula.display = true
      if #blocks > 0 and blocks[#blocks].spans and #blocks[#blocks].spans == 0 then
        blocks[#blocks] = nil
      end
      add({ math = formula })
      blank = true
    elseif line:find("^%s*$") then
      if not blank then
        blocks[#blocks + 1] = { spans = {} }
      end
      blank = true
    else
      local spans = {}
      line = line:gsub("%s+$", "")
      local hashes, title = line:match("^(#+)%s+(.*)$")
      if hashes and #hashes <= 6 then
        style(spans, title, { "NbxMdH" .. #hashes }, formulas)
      else
        local bullet = line:match("^%s*[-*+]%s+") or line:match("^%s*%d+[.)]%s+")
        if bullet then
          spans[1] = { text = bullet, hl = { "NbxMdBullet" } }
          line = line:sub(#bullet + 1)
        end
        style(spans, line, line:find("^%s*>") and { "NbxMdQuote" } or {}, formulas)
      end
      add({ spans = spans })
    end
  end
  if #blocks > 0 and blocks[#blocks].spans and #blocks[#blocks].spans == 0 then
    blocks[#blocks] = nil
  end
  return blocks, formulas
end

return M
