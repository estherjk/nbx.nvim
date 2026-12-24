-- Client for the math worker (python/nbx_math.py), with a cache of what it
-- returned. The worker belongs to no kernel, so saved notebooks can show math
-- before any code runs. It starts with the first formula.
local config = require("nbx.config")
local image = require("nbx.image")
local rpc = require("nbx.rpc")

local M = {}

---@class nbx.MathResult
---@field text? string one line of Unicode
---@field png? string base64
---@field cols? integer
---@field rows? integer

local LOG = "math"
local MAX_CACHE = 2000

local worker ---@type nbx.Rpc?
local broken = false
-- key -> result, false if it cannot be shown, or {waiting = {owner -> callback}}
local cache = {}
local done = {} -- keys of finished entries, oldest first

---@return string[]
function M.cmd()
  return config.options.math.cmd or rpc.script_cmd("nbx_math.py")
end

--- Whether formulas can be converted, as far as is known.
function M.available()
  return config.options.math.enabled and not broken and vim.fn.executable(M.cmd()[1]) == 1
end

local log_path

local function log(text)
  -- Worker output arrives in a fast event, where log_path() is not allowed. The
  -- first entry is written on the main loop, before the worker starts.
  log_path = log_path or rpc.log_path(LOG)
  rpc.append(log_path, text)
end

local function fail(reason)
  if broken then
    return
  end
  broken = true
  log("[nbx] " .. reason .. "\n")
  vim.notify("nbx: math is shown as source: " .. reason .. ". See :checkhealth nbx.", vim.log.levels.WARN)
end

local function start()
  if worker and worker:alive() then
    return true
  end
  local this
  this = rpc.new({
    name = "math worker",
    -- Older versions of uv (0.8, say) read settings, such as the package index,
    -- from the working directory. The worker starts when a
    -- notebook is opened, so a project must not get to say what it installs.
    cwd = rpc.script_dir(),
    log = log,
    on_exit = function(code)
      if worker == this then
        worker = nil
        fail("the math worker exited with code " .. code)
      end
    end,
  })
  local ok, err = this:spawn(M.cmd())
  if not ok then
    fail("could not start the math worker: " .. tostring(err))
    return false
  end
  worker = this
  return true
end

local function color()
  local hl = vim.api.nvim_get_hl(0, { name = "NbxMath", link = false })
  local fg = hl.fg or vim.api.nvim_get_hl(0, { name = "Normal", link = false }).fg
  return fg and ("#%06x"):format(fg) or (vim.o.background == "dark" and "#ffffff" or "#000000")
end

--- Look up a formula, converting it if need be.
---@param formula nbx.Math
---@param owner any calls again for the same owner replace its callback
---@param on_ready fun() called once if the result was not there yet
---@return nbx.MathResult|false|nil result nil while it is being converted
function M.get(formula, owner, on_ready)
  if not M.available() then
    return false
  end
  local params = { tex = formula.tex, display = formula.display, image = formula.display and image.supported() }
  if params.image then
    params.cell_width, params.cell_height = image.cell_size()
    params.color = color()
    params.scale = config.options.math.scale
  end
  local key = vim.json.encode({
    params.tex,
    params.display,
    params.image,
    params.cell_width or 0,
    params.cell_height or 0,
    params.color or "",
    params.scale or 0,
  })
  local entry = cache[key]
  if entry == nil then
    if not start() then
      return false
    end
    entry = { waiting = {} }
    cache[key] = entry
    worker:request("render", params, function(err, result)
      if err then
        log(("[nbx] %s: %s\n"):format(err, formula.tex:sub(1, 200)))
      end
      if cache[key] == entry then
        cache[key] = not err and vim.tbl_map(function(v)
          return v ~= vim.NIL and v or nil
        end, result) or false
        done[#done + 1] = key
        if #done > MAX_CACHE then
          cache[table.remove(done, 1)] = nil
        end
      end
      for _, callback in pairs(entry.waiting) do
        callback()
      end
    end)
  end
  if entry and entry.waiting then
    entry.waiting[owner] = on_ready
    return nil
  end
  return entry
end

--- Forget all results and try the worker again if it had failed.
function M.reset()
  broken = false
  cache, done = {}, {}
end

function M.stop()
  local this = worker
  worker = nil
  if this then
    this:stop()
  end
end

return M
