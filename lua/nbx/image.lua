-- Inline images over the kitty graphics protocol, using unicode placeholders
-- so that an image can live inside virtual lines and scroll with the buffer.
-- https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders
local config = require("nbx.config")

local M = {}

local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
-- Row/column diacritics from the protocol specification.
local DIACRITICS = vim.split(
  "0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1",
  ","
)
local MAX_CELLS = #DIACRITICS

local diacritic = setmetatable({}, {
  __index = function(t, i)
    t[i] = vim.fn.nr2char(tonumber(DIACRITICS[i], 16))
    return t[i]
  end,
})

-- Ids are carried in a 24-bit foreground colour. Start high to stay clear of
-- other plugins that count up from one.
local next_id = 0x6e0000 + (vim.uv.os_getpid() % 0x4000) * 4
local free_ids = {}
-- owner -> name -> image, or false if it could not be converted
local cache = setmetatable({}, { __mode = "k" })
-- owner -> path or URL -> { key, png, width, height }; png is false if unusable.
-- Entries of URLs are shared with the table below, and have no key.
local files = setmetatable({}, { __mode = "k" })
-- URL -> entry, for as long as an owner or a download holds on to it. Until it
-- is loaded, an entry has {waiting = {owner -> callback}}.
local remote = setmetatable({}, { __mode = "v" })
-- Larger files are not worth pushing through the terminal.
local MAX_FILE = 20 * 1024 * 1024
-- Downloads at the same time; the rest wait in line.
local MAX_DOWNLOADS = 4
-- Milliseconds a link has to stay before it is fetched, so that a URL being
-- typed is not requested at every keystroke.
local FETCH_DELAY = 500
local queue, active = {}, 0
local cell_size

local function write(data)
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(data)
  else
    io.stdout:write(data)
  end
end

---@return boolean
function M.supported()
  local enabled = config.options.images.enabled
  if enabled == true or enabled == false then
    return enabled
  end
  if #vim.api.nvim_list_uis() == 0 or vim.env.TMUX or vim.env.SSH_CONNECTION then
    return false
  end
  local program = (vim.env.TERM_PROGRAM or ""):lower()
  local term = (vim.env.TERM or ""):lower()
  return program == "rex"
    or program == "ghostty"
    or program == "kitty"
    or vim.env.KITTY_WINDOW_ID ~= nil
    or term:find("kitty", 1, true) ~= nil
    or term:find("ghostty", 1, true) ~= nil
    or term:find("rex", 1, true) ~= nil
end

--- Pixel size of one terminal cell.
---@return number width, number height
function M.cell_size()
  if cell_size then
    return cell_size[1], cell_size[2]
  end
  cell_size = { 9, 18 }
  pcall(function()
    local ffi = require("ffi")
    pcall(
      ffi.cdef,
      [[
      typedef struct { unsigned short row, col, xpixel, ypixel; } nbx_winsize;
      int ioctl(int, unsigned long, ...);
    ]]
    )
    local request = vim.fn.has("linux") == 1 and 0x5413 or 0x40087468
    local size = ffi.new("nbx_winsize")
    for fd = 0, 2 do
      if ffi.C.ioctl(fd, request, size) == 0 and size.col > 0 and size.xpixel > 0 then
        cell_size = { size.xpixel / size.col, size.ypixel / size.row }
        return
      end
    end
  end)
  return cell_size[1], cell_size[2]
end

function M.reset_cell_size()
  cell_size = nil
end

local function png_size(b64)
  local ok, head = pcall(vim.base64.decode, b64:sub(1, 32))
  if not ok or #head < 24 or head:sub(2, 4) ~= "PNG" then
    return nil
  end
  local function u32(offset)
    local a, b, c, d = head:byte(offset, offset + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

--- Convert anything ImageMagick understands into base64 PNG.
local function to_png(bytes, ext)
  local magick = vim.fn.executable("magick") == 1 and "magick" or (vim.fn.executable("convert") == 1 and "convert")
  if not magick then
    return nil
  end
  -- "gif[0]" is the first frame of a .gif file.
  local suffix, frame = ext:match("^(%w+)(.*)$")
  local src = vim.fn.tempname() .. "." .. suffix
  local f = io.open(src, "wb")
  if not f then
    return nil
  end
  f:write(bytes)
  f:close()
  local result = vim
    .system({ magick, "-limit", "width", "16KP", "-limit", "height", "16KP", src .. frame, "png:-" }, { text = false })
    :wait(10000)
  os.remove(src)
  if result.code ~= 0 or not result.stdout or result.stdout == "" then
    return nil
  end
  return vim.base64.encode(result.stdout)
end

local function fit(width, height, max_cols)
  local cw, ch = M.cell_size()
  -- Treat an image pixel as one point on a hi-dpi display, like snacks.image.
  local scale = math.max(1, cw / 8)
  local cols = math.ceil(width * scale / cw)
  local opts = config.options.images
  local limit = math.max(4, math.min(opts.max_width, max_cols or opts.max_width, MAX_CELLS))
  cols = math.max(1, math.min(cols, limit))
  local rows = math.max(1, math.ceil(cols * cw * height / width / ch))
  local max_rows = math.min(opts.max_height, MAX_CELLS)
  if rows > max_rows then
    rows = max_rows
    cols = math.max(1, math.floor(rows * ch * width / height / cw))
  end
  return cols, rows
end

local function transmit(image)
  local data = image.png
  local first = true
  local pos = 1
  while pos <= #data do
    local chunk = data:sub(pos, pos + 4095)
    pos = pos + 4096
    local more = pos <= #data and 1 or 0
    if first then
      write(
        ("\27_Ga=T,U=1,q=2,f=100,t=d,i=%d,c=%d,r=%d,m=%d;%s\27\\"):format(image.id, image.cols, image.rows, more, chunk)
      )
      first = false
    else
      write(("\27_Gm=%d;%s\27\\"):format(more, chunk))
    end
  end
end

--- Find the best image in a mime bundle.
---@param data table<string, any>
---@return string? mime
function M.pick(data)
  for _, mime in ipairs({ "image/png", "image/jpeg", "image/gif", "image/svg+xml" }) do
    if data[mime] ~= nil then
      return mime
    end
  end
end

local function release(image)
  if image then
    write(("\27_Ga=d,d=I,q=2,i=%d\27\\"):format(image.id))
    -- Neovim cannot delete highlight groups, so ids are used again.
    free_ids[#free_ids + 1] = image.id
  end
end

--- Send a PNG to the terminal at a given size, unless it is there already.
---@param owner table table that owns the image, see M.free
---@param name string|integer tells the images of one owner apart
---@param png string base64
---@param cols integer
---@param rows integer
---@return {id: integer, cols: integer, rows: integer, hl: string}
function M.place(owner, name, png, cols, rows)
  local images = cache[owner] or {}
  cache[owner] = images
  local old = images[name]
  if old and old.png == png and old.cols == cols and old.rows == rows then
    return old
  end
  release(old)
  local id = table.remove(free_ids, 1)
  if not id then
    next_id = next_id + 1
    id = next_id
  end
  local image = { id = id, cols = cols, rows = rows, png = png, hl = "NbxImage" .. id }
  vim.api.nvim_set_hl(0, image.hl, { fg = image.id, nocombine = true })
  transmit(image)
  images[name] = image
  return image
end

--- Place an image from a mime bundle; the result is cached on its owner.
---@param owner table
---@param mime string
---@param value string|string[]
---@param max_cols? integer
---@return {id: integer, cols: integer, rows: integer, hl: string}?
function M.get(owner, mime, value, max_cols)
  local images = cache[owner] or {}
  cache[owner] = images
  if images[mime] ~= nil then
    return images[mime] or nil
  end
  images[mime] = false
  local text = type(value) == "table" and table.concat(value) or value
  local png
  if mime == "image/png" then
    -- Notebooks come from anywhere, and this is written to the terminal: a
    -- stray escape character would end the image and start a command.
    png = text:gsub("%s+", "")
    png = png:find("^[%w+/]+=*$") and png or nil
  elseif mime == "image/svg+xml" then
    png = to_png(text, "svg")
  else
    local ok, bytes = pcall(vim.base64.decode, (text:gsub("%s+", "")))
    png = ok and to_png(bytes, mime == "image/gif" and "gif[0]" or "jpg") or nil
  end
  if not png then
    return nil
  end
  local width, height = png_size(png)
  if not width or width == 0 or height == 0 then
    return nil
  end
  return M.place(owner, mime, png, fit(width, height, max_cols))
end

--- The type of an image file, by content. Names cannot be trusted, and
--- ImageMagick would run its SVG or script readers on whatever it recognises.
local function sniff(bytes)
  if bytes:sub(1, 8) == "\137PNG\r\n\26\n" then
    return "png"
  elseif bytes:sub(1, 3) == "\255\216\255" then
    return "jpg"
  elseif bytes:find("^GIF8[79]a") then
    return "gif[0]"
  elseif bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
    return "webp"
  end
end

--- @return string? png base64
local function decode_image(bytes)
  local ext = #bytes <= MAX_FILE and sniff(bytes)
  if not ext then
    return nil
  end
  return ext == "png" and vim.base64.encode(bytes) or to_png(bytes, ext)
end

--- Set the image of an entry, or false if there is none to show.
local function fill(entry, png)
  entry.png = png or false
  if entry.png then
    entry.width, entry.height = png_size(entry.png)
    if not entry.width or entry.width == 0 or entry.height == 0 then
      entry.png = false
    end
  end
end

local function read_image(path, size)
  -- Checked before opening: reading a pipe or device could block.
  if size > MAX_FILE then
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  -- The size may be wrong (/proc) or out of date, so limit the read as well.
  local head = f:read(12) or ""
  local bytes = sniff(head) and head .. (f:read(MAX_FILE) or "")
  f:close()
  return bytes and decode_image(bytes)
end

--- Place the image of an entry, or free the old one if it has none.
local function show(owner, name, entry, max_cols)
  if not entry.png then
    -- It may have been fine before it changed.
    local images = cache[owner]
    if images and images[name] then
      release(images[name])
      images[name] = nil
    end
    return nil
  end
  return M.place(owner, name, entry.png, fit(entry.width, entry.height, max_cols))
end

--- Place an image file. It is read again only when it changes on disk.
---@param owner table
---@param path string absolute path
---@param max_cols? integer
---@return {id: integer, cols: integer, rows: integer, hl: string}? image nil if it cannot be shown
function M.file(owner, path, max_cols)
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.type ~= "file" then
    return nil
  end
  files[owner] = files[owner] or {}
  local key = ("%d.%d.%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size)
  local entry = files[owner][path]
  if not entry or entry.key ~= key then
    entry = { key = key }
    fill(entry, read_image(path, stat.size))
    files[owner][path] = entry
  end
  return show(owner, path, entry, max_cols)
end

--- Download a URL. The callback runs on the main loop.
---@param url string
---@param callback fun(bytes: string?)
local function download(url, callback)
  local chunks, size = {}, 0
  local process
  local ok
  ok, process = pcall(vim.system, {
    "curl",
    "-q", -- no ~/.curlrc, which could add credentials
    "--silent",
    "--fail",
    "--location",
    "--globoff",
    -- Also for redirects: plain http would reach services on this machine and
    -- the local network.
    "--proto",
    "=https",
    "--proto-redir",
    "=https",
    "--max-redirs",
    "5",
    "--connect-timeout",
    "10",
    "--max-time",
    "30",
    "--max-filesize",
    tostring(MAX_FILE),
    "--url",
    url,
  }, {
    text = false,
    stdout = function(_, data)
      if not data or size > MAX_FILE then
        return
      end
      size = size + #data
      chunks[#chunks + 1] = data
      -- Older versions of curl only check a size that the server announces.
      if size > MAX_FILE then
        chunks = {}
        process:kill("sigterm")
      end
    end,
  }, function(result)
    vim.schedule(function()
      callback(result.code == 0 and size <= MAX_FILE and table.concat(chunks) or nil)
    end)
  end)
  if not ok then
    vim.schedule(callback)
  end
end

local function next_download()
  while active < MAX_DOWNLOADS and #queue > 0 do
    local item = table.remove(queue, 1)
    local url, entry = item.url, item.entry
    if next(entry.waiting) == nil then
      -- The link is gone. If it comes back, it starts over.
      remote[url] = nil
    else
      active = active + 1
      download(url, function(bytes)
        active = active - 1
        local ok, png = pcall(decode_image, bytes or "")
        fill(entry, ok and png)
        local waiting = entry.waiting
        entry.waiting = nil
        for _, on_ready in pairs(waiting) do
          on_ready()
        end
        next_download()
      end)
    end
  end
end

--- Place an image from the web. It is downloaded once, in the background, and
--- kept while a link to it exists.
---@param owner table
---@param url string https only
---@param max_cols? integer
---@param on_ready fun() called when a download has ended, to try again
---@return {id: integer, cols: integer, rows: integer, hl: string}? image nil if it cannot be shown (yet)
function M.remote(owner, url, max_cols, on_ready)
  files[owner] = files[owner] or {}
  local entry = files[owner][url] or remote[url]
  if not entry then
    entry = { waiting = {} }
    remote[url] = entry
    vim.defer_fn(function()
      queue[#queue + 1] = { url = url, entry = entry }
      next_download()
    end, FETCH_DELAY)
  end
  files[owner][url] = entry
  if entry.waiting then
    entry.waiting[owner] = on_ready
    return nil
  end
  return show(owner, url, entry, max_cols)
end

--- Forget failed downloads, so that they are tried again.
function M.retry_remote()
  for url, entry in pairs(remote) do
    if entry.png == false then
      remote[url] = nil
      for _, entries in pairs(files) do
        if entries[url] == entry then
          entries[url] = nil
        end
      end
    end
  end
end

--- Drop an entry of an owner, who no longer waits for it either.
local function forget(owner, name)
  local entry = files[owner][name]
  if entry.waiting then
    entry.waiting[owner] = nil
  end
  files[owner][name] = nil
end

--- Shrink a size in cells to what fits. Taller images than fit() allows are
--- fine here, but the protocol has a hard limit.
---@return integer? cols, integer? rows nil if it would become unreadable
function M.shrink(cols, rows, max_cols)
  local factor = math.min(1, math.min(max_cols, MAX_CELLS) / cols, MAX_CELLS / rows)
  if factor < 0.5 then
    return nil
  end
  return math.max(1, math.floor(cols * factor)), math.max(1, math.ceil(rows * factor))
end

--- Virtual-text chunks, one per row of the image.
---@param image table
---@return string[] rows
function M.rows(image)
  local rows = {}
  for r = 1, image.rows do
    local cells = {}
    for c = 1, image.cols do
      cells[c] = PLACEHOLDER .. diacritic[r] .. diacritic[c]
    end
    rows[r] = table.concat(cells)
  end
  return rows
end

--- Free the terminal's copy of every image of an owner.
---@param owner table
function M.free(owner)
  for _, image in pairs(cache[owner] or {}) do
    release(image)
  end
  cache[owner] = nil
  for name in pairs(files[owner] or {}) do
    forget(owner, name)
  end
  files[owner] = nil
end

--- Free the images of an owner that are no longer used.
---@param owner table
---@param used table<string|integer, any> keyed by the names to keep
function M.keep(owner, used)
  for name, image in pairs(cache[owner] or {}) do
    if not used[name] then
      release(image)
      cache[owner][name] = nil
    end
  end
  for name in pairs(files[owner] or {}) do
    if not used[name] then
      forget(owner, name)
    end
  end
end

--- Send every live image again, for when the terminal has lost them.
function M.retransmit()
  for _, images in pairs(cache) do
    for _, image in pairs(images) do
      if image then
        vim.api.nvim_set_hl(0, image.hl, { fg = image.id, nocombine = true })
        transmit(image)
      end
    end
  end
end

return M
