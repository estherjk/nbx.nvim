-- Client for the Python helpers in python/: one JSON request per line on
-- stdin, replies ({id, result | error}) and events ({event, ...}) on stdout.

---@class nbx.Rpc
---@field proc? vim.SystemObj
local Rpc = {}
Rpc.__index = Rpc

local M = {}

---@param opts {name: string, cwd?: string, log: fun(text: string), on_event?: fun(msg: table), on_exit?: fun(code: integer)}
---@return nbx.Rpc
function M.new(opts)
  return setmetatable({ opts = opts, pending = {}, seq = 0, partial = "" }, Rpc)
end

--- Where a helper called `name` keeps its log.
---@return string
function M.log_path(name)
  local dir = vim.fn.stdpath("log") .. "/nbx"
  vim.fn.mkdir(dir, "p")
  return dir .. "/" .. name:gsub("[^%w%.%-_]", "_") .. ".log"
end

function M.append(path, text)
  local f = io.open(path, "a")
  if f then
    f:write(text)
    f:close()
  end
end

--- The directory of the scripts.
---@return string
function M.script_dir()
  return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/python"
end

--- The command that runs one of the scripts in python/. uv also provides the
--- packages the script declares; python3 needs them installed.
---@param script string
---@return string[]
function M.script_cmd(script)
  local path = M.script_dir() .. "/" .. script
  if vim.fn.executable("uv") == 1 then
    return { "uv", "run", "--quiet", "--script", path }
  end
  return { "python3", path }
end

function Rpc:alive()
  return self.proc ~= nil and not self.exited
end

---@param cmd string[]
---@return boolean ok, string? err
function Rpc:spawn(cmd)
  if self:alive() then
    return true
  end
  self.exited = false
  self.partial = ""
  self.opts.log(("\n--- %s  %s: %s\n"):format(os.date("%Y-%m-%d %H:%M:%S"), self.opts.name, table.concat(cmd, " ")))
  local ok, proc = pcall(vim.system, cmd, {
    stdin = true,
    text = true,
    cwd = self.opts.cwd,
    stdout = function(_, data)
      if data then
        self:_on_stdout(data)
      end
    end,
    stderr = function(_, data)
      if data then
        self.opts.log(data)
      end
    end,
  }, function(result)
    self.exited = true
    vim.schedule(function()
      for id, cb in pairs(self.pending) do
        self.pending[id] = nil
        cb("the " .. self.opts.name .. " exited")
      end
      if self.opts.on_exit then
        self.opts.on_exit(result.code)
      end
    end)
  end)
  if not ok then
    self.exited = true
    return false, tostring(proc)
  end
  self.proc = proc
  return true
end

function Rpc:_on_stdout(data)
  local text = self.partial .. data
  local start = 1
  while true do
    local nl = text:find("\n", start, true)
    if not nl then
      break
    end
    local line = text:sub(start, nl - 1)
    start = nl + 1
    if line ~= "" then
      vim.schedule(function()
        local ok, msg = pcall(vim.json.decode, line)
        if ok and type(msg) == "table" then
          self:_dispatch(msg)
        else
          self.opts.log("[nbx] unreadable line from " .. self.opts.name .. ": " .. line:sub(1, 200) .. "\n")
        end
      end)
    end
  end
  self.partial = text:sub(start)
end

function Rpc:_dispatch(msg)
  if msg.event then
    if self.opts.on_event then
      self.opts.on_event(msg)
    end
    return
  end
  local cb = msg.id and self.pending[msg.id]
  if cb then
    self.pending[msg.id] = nil
    local err = msg.error
    if err == vim.NIL then
      err = nil
    end
    cb(err, msg.result)
  end
end

---@param method string
---@param params? table
---@param cb? fun(err?: string, result?: any)
function Rpc:request(method, params, cb)
  if not self:alive() then
    if cb then
      cb("the " .. self.opts.name .. " is not running")
    end
    return
  end
  self.seq = self.seq + 1
  self.pending[self.seq] = cb or function() end
  if params == nil or next(params) == nil then
    params = vim.empty_dict()
  end
  self.proc:write(vim.json.encode({ id = self.seq, method = method, params = params }) .. "\n")
end

--- Close stdin, which tells the helper to clean up, and kill it if it lingers.
function Rpc:stop()
  local proc = self.proc
  if not proc or self.exited then
    return
  end
  pcall(proc.write, proc, nil)
  local timer = vim.uv.new_timer()
  if timer then
    timer:start(3000, 0, function()
      timer:close()
      if not self.exited then
        pcall(proc.kill, proc, 15)
      end
    end)
  end
end

return M
