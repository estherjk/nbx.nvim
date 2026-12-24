-- Rex actions for nbx.nvim.
--
-- Adds the notebook commands (run, edit cells, control the kernel) to Rex's
-- command palette and lets you bind keys to them. Each action talks to the
-- Neovim running in the focused pane through the `nbx` CLI.
--
-- In ~/.config/rex/init.lua:
--
--   local nbx = dofile(os.getenv("HOME") .. "/.local/share/nvim/lazy/nbx.nvim/rex/nbx.lua")
--   nbx.setup{
--     prefix = "ctrl+alt+n", -- then a, d, shift+m, ... as after <localleader>
--     keys = {
--       ["ctrl+alt+r"] = "restart",
--       ["ctrl+alt+i"] = "interrupt",
--     },
--   }
--
-- Then run `rex config reload`.
local M = {}

local here = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/[^/]*$")

-- { action, title, key }. The key follows `prefix` and mirrors the
-- <localleader> mapping in lua/nbx/config.lua.
M.actions = {
  { "restart", "Restart Kernel", "shift+r" },
  { "restart_run_all", "Restart Kernel and Run All Cells" },
  { "interrupt", "Interrupt Kernel", "i" },
  { "run_all", "Run All Cells", "r>a" },
  { "run", "Run Cell", "r>r" },
  { "run_and_next", "Run Cell and Move to Next" },
  { "run_above", "Run Cells Above", "r>k" },
  { "run_below", "Run This Cell and Those Below", "r>j" },
  { "add_below", "Add Code Cell Below", "a" },
  { "add_above", "Add Code Cell Above", "shift+a" },
  { "add_markdown", "Add Markdown Cell Below", "shift+m" },
  { "toggle_type", "Toggle Cell Between Code and Markdown", "m" },
  { "delete", "Delete Cell", "d" },
  { "move_down", "Move Cell Down", "shift+j" },
  { "move_up", "Move Cell Up", "shift+k" },
  { "split", "Split Cell at Cursor", "s" },
  { "merge", "Merge with Cell Below", "j" },
  { "next_cell", "Next Cell" },
  { "prev_cell", "Previous Cell" },
  { "toggle_output", "Expand or Fold Cell Output", "e" },
  { "open_output", "Open Full Cell Output", "o" },
  { "clear", "Clear Cell Output", "c" },
  { "clear_all", "Clear All Outputs", "shift+c" },
  { "kernel", "Select Kernel…", "k" },
  { "log", "Show Kernel Log", "l" },
  { "shutdown", "Shut Down Kernel" },
  { "redraw", "Redraw Outputs and Images" },
  { "toggle_wrap", "Toggle Line Wrapping", "w" },
  { "toggle_remote_images", "Toggle Images from the Web" },
  { "status", "Kernel Status" },
}

---@param opts? { bin?: string, prefix?: string, keys?: table<string, string>, path?: string }
---  bin   path to the `nbx` script (default: ../bin/nbx next to this file)
---  prefix  key that starts a sequence for each action, e.g. "ctrl+alt+n" makes
---        ctrl+alt+n>a add a cell (default: none)
---  keys  map of Rex key -> action name, e.g. { ["ctrl+alt+r"] = "restart" }
---  path  PATH used to find `nvim`, if Rex's own environment lacks it
function M.setup(opts)
  opts = opts or {}
  local bin = opts.bin or (here and (here .. "/../bin/nbx")) or "nbx"
  local known = {}

  for _, spec in ipairs(M.actions) do
    local name, title = spec[1], spec[2]
    known[name] = true
    rex.action({
      name = "nbx_" .. name,
      title = "Notebook: " .. title,
      category = "Notebook",
      keywords = "jupyter nbx kernel ipynb",
      run = function(ctx)
        -- The pane lives on another Rex server (a remote host): the Neovim and
        -- its kernel are over there, so hand the action to that server's copy.
        if ctx.server then
          local r, err = rex.server(ctx.server).call("client.action", {
            action = "nbx_" .. name,
            session_id = ctx.session_id,
            block_id = ctx.block_id,
            origin = ctx.origin == "key" and "key" or ctx.origin == "palette" and "palette" or nil,
          })
          if r == nil then
            error(("nbx on %s: %s"):format(ctx.server, tostring(err)), 0)
          end
          return r.result
        end
        local argv = { bin, name }
        if ctx.block_id then
          argv[#argv + 1] = "--block"
          argv[#argv + 1] = ctx.block_id
        end
        local r, err = rex.exec(argv, { timeout = 10, env = opts.path and { PATH = opts.path } or nil })
        if r == nil then
          error(err, 0)
        end
        local out = ((r.ok and r.stdout or r.stderr) or ""):gsub("%s+$", "")
        if not r.ok then
          error(out ~= "" and out or "nbx failed", 0)
        end
        return out
      end,
    })
  end

  if opts.prefix then
    for _, spec in ipairs(M.actions) do
      if spec[3] then
        rex.bind(opts.prefix .. ">" .. spec[3], "nbx_" .. spec[1])
      end
    end
  end

  -- After the prefix bindings: the newest binding for a key wins.
  for key, name in pairs(opts.keys or {}) do
    name = name:gsub("-", "_")
    if not known[name] then
      error("nbx: unknown action in keys: " .. name, 0)
    end
    rex.bind(key, "nbx_" .. name)
  end
end

return M
