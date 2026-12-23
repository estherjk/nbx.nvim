local h = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helpers.lua")
local nbx = require("nbx")
local remote = require("nbx.remote")

--- Load rex/nbx.lua against a stand-in for Rex's Lua API.
local function setup(opts)
  local actions, binds = {}, {}
  _G.rex = {
    action = function(spec)
      actions[spec.name] = spec
    end,
    bind = function(key, name)
      binds[key] = name
    end,
  }
  dofile(h.root .. "/rex/nbx.lua").setup(opts)
  _G.rex = nil
  return actions, binds
end

describe("rex actions", function()
  it("cover every notebook command", function()
    local actions = setup()
    -- Text objects make no sense outside Neovim; run_cell is an alias of run.
    local skip = { inner_cell = true, around_cell = true, run_cell = true }
    for name in pairs(nbx.actions()) do
      assert.equals(not skip[name], actions["nbx_" .. name] ~= nil, name)
    end
    for name in pairs(actions) do
      name = name:gsub("^nbx_", "")
      assert.is_true(name == "status" or nbx.actions()[name] ~= nil, name)
    end
  end)

  it("bind the localleader keys behind the prefix", function()
    local expected = {}
    for name, lhs in pairs(require("nbx.config").defaults.keys) do
      local keys = type(lhs) == "string" and lhs:match("^<localleader>(.+)$")
      if keys then
        local seq = keys:gsub(".", function(c)
          return ">" .. (c:match("%u") and "shift+" .. c:lower() or c)
        end)
        expected["ctrl+alt+n" .. seq] = "nbx_" .. (name == "run_cell" and "run" or name)
      end
    end
    local _, binds = setup({ prefix = "ctrl+alt+n" })
    assert.same(expected, binds)
  end)

  it("bind nothing by default", function()
    local _, binds = setup()
    assert.same({}, binds)
  end)
end)

describe("remote calls", function()
  after_each(function()
    vim.cmd("silent! only!")
    h.close()
  end)

  it("edit the notebook when another window has focus", function()
    local _, st = h.open()
    local count = #st.layout
    vim.cmd("new")
    local other = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(other, 0, -1, false, { "one", "two", "three" })
    vim.bo[other].modified = false
    assert.matches("^ok:", remote.call("delete"))
    vim.wait(1000, function()
      return #st.layout == count - 1
    end)
    assert.equals(count - 1, #st.layout)
    assert.same({ "one", "two", "three" }, vim.api.nvim_buf_get_lines(other, 0, -1, false))
    assert.equals(st.buf, vim.api.nvim_get_current_buf())
  end)

  it("refuse cell actions when the notebook is hidden", function()
    h.open()
    vim.cmd("tabnew")
    assert.matches("^error: .*not visible", remote.call("delete"))
    vim.cmd("tabclose")
  end)
end)
