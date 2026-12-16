local Config = require("lazydev.config")
local Lsp = require("lazydev.lsp")
local Pkg = require("lazydev.pkg")
local Util = require("lazydev.util")

---@class lazydev.Workspace
---@field root string
---@field client_id number
---@field settings table
---@field library string[]
local M = {}
M.__index = M
M.SINGLE = "single"
M.GLOBAL = "global"

---@type table<string,lazydev.Workspace>
M.workspaces = {}

function M.is_special(root)
  return root == M.SINGLE or root == M.GLOBAL
end

---@param client_id number
---@param root string
function M.new(client_id, root)
  local self = setmetatable({
    root = root,
    client_id = client_id,
    settings = {},
    library = {},
  }, M)
  if not M.is_special(root) then
    self:add(root)
  end
  return self
end

---@param client vim.lsp.Client|number
---@param root string
function M.get(client, root)
  root = M.is_special(root) and root or Util.norm(root)
  local client_id = type(client) == "number" and client or client.id
  local id = client_id .. root
  if not M.workspaces[id] then
    M.workspaces[id] = M.new(client_id, root)
  end
  return M.workspaces[id]
end

function M.global()
  return M.get(-1, M.GLOBAL)
end

---@param client vim.lsp.Client
function M.single(client)
  return M.get(client, M.SINGLE)
end

---@param opts {buf?:number, path?:string}
function M.find(opts)
  if opts.buf then
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = opts.buf })) do
      if Lsp.supports(client) then
        return M.get(client, M.get_root(client, opts.buf))
      end
    end
  elseif opts.path then
    for _, ws in pairs(M.workspaces) do
      if not M.is_special(ws.root) and ws:has(opts.path) then
        return ws
      end
    end
  end
end

--- Returns the effective root directory of the workspace.
--- If a client is already attached, then return its non-normalized root_dir,
--- if it matches the workspace root.
function M:root_dir()
  local client = self:client()
  if client and Util.norm(client.root_dir) == self.root then
    return client.root_dir
  end
  return self.root
end

---@param path string
---@param opts? {library?:boolean}
function M:has(path, opts)
  opts = opts or {}
  path = Util.norm(path)
  local dirs = { self.root } ---@type string[]
  if opts.library ~= false then
    vim.list_extend(dirs, self.library)
    vim.list_extend(dirs, M.global().library)
  end
  for _, dir in ipairs(dirs) do
    if (path .. "/"):sub(1, #dir + 1) == dir .. "/" then
      return true
    end
  end
end

---@param client vim.lsp.Client
---@param source integer|string Buffer number or configuration scope URI
function M.get_root(client, source)
  local folders = client.workspace_folders
  if not folders or #folders == 0 then
    return M.SINGLE
  end
  if #folders == 1 then
    return folders[1].name
  end
  local uri = type(source) == "string" and source or vim.lsp.util.make_text_document_params(source).uri
  local match
  for _, ws in ipairs(folders) do
    if uri == ws.uri then
      return ws.name
    end
    if (not match or #ws.uri > #match.uri) and vim.startswith(uri, ws.uri .. "/") then
      match = ws
    end
  end
  return match and match.name or client.root_dir or folders[1].name
end

---@param path string|string[]
function M:add(path)
  if type(path) == "table" then
    for _, p in ipairs(path) do
      self:add(p)
    end
    return
  end
  ---@cast path string
  -- ignore special workspaces
  if M.is_special(path) then
    return
  end
  -- normalize
  path = Util.norm(path)

  -- try to resolve to a plugin path
  if not Util.is_absolute(path) and not vim.uv.fs_stat(path) then
    local name, extra = path:match("([^/]+)(/?.*)")
    if name then
      local pp = Pkg.get_plugin_path(name)
      path = pp and (pp .. extra) or path
    end
  end

  path = vim.uv.fs_realpath(path) or path
  path = Util.norm(path) -- normalize again
  -- append /lua if it exists
  if Config.lua_root and not path:find("/lua/?$") and vim.uv.fs_stat(path .. "/lua") then
    path = path .. "/lua"
  end
  if path ~= self.root and not vim.tbl_contains(self.library, path) then
    table.insert(self.library, path)
    if self.root ~= M.GLOBAL then
      vim.schedule(function()
        require("lazydev.buf").update()
      end)
    end
  end
end

function M:client()
  return vim.lsp.get_client_by_id(self.client_id)
end

function M:enabled()
  return self.root == M.GLOBAL or Config.is_enabled(self.root)
end

local function library_path(entry)
  return type(entry) == "table" and entry.path or entry
end

local function merge_paths(...)
  local paths, seen = {}, {}
  for _, entries in ipairs({ ... }) do
    for _, entry in ipairs(entries) do
      local path = library_path(entry)
      if not seen[path] then
        seen[path] = true
        paths[#paths + 1] = entry
      end
    end
  end
  return paths
end

function M:update()
  local client = self:client()
  if not client then
    return
  end
  if not self:enabled() then
    return
  end
  local section = Lsp.sections[client.name]
  -- EmmyLuaLS uses Lua as a fallback only when there is no emmylua section.
  local base = client.settings[section] or client.settings.Lua or {}
  local configured = vim.tbl_get(base, "workspace", "library") or {}
  local workspace = { library = merge_paths(configured, M.global().library, self.library) }
  local runtime = { version = "LuaJIT" }
  local paths = Config.lua_root and { "?.lua", "?/init.lua" } or { "lua/?.lua", "lua/?/init.lua" }
  if section == "emmylua" then
    local patterns = vim.tbl_get(base, "runtime", "requirePattern")
    runtime.requirePattern = patterns and merge_paths(patterns, paths) or paths
  else
    runtime.path = paths
    runtime.pathStrict = true
    workspace.checkThirdParty = false
    workspace.ignoreDir = Config.lua_root and { "/lua" } or nil
  end
  local settings = {
    [section] = vim.tbl_deep_extend("force", base, { runtime = runtime, workspace = workspace }),
  }

  if not vim.deep_equal(settings, self.settings) then
    self.settings = settings
    if Config.debug then
      self:debug()
    end
    return true
  end
end

---@param opts? {details: boolean}
function M:debug(opts)
  local section = self.settings.emmylua and "emmylua" or "Lua"
  local configs = section == "emmylua" and { ".emmyrc.json", ".emmyrc.lua", ".luarc.json" } or { ".luarc.json" }
  local rc = not M.is_special(self.root) and vim.fs.find(configs, { upward = true, path = self.root })[1]
  if rc then
    Util.warn("Workspace settings may override **lazydev.nvim**\n- `" .. rc .. "`")
  end
  opts = opts or {}
  local root = M.is_special(self.root) and "[" .. self.root .. "]" or vim.fn.fnamemodify(self.root, ":~")
  local lines = { "## " .. root }
  local library = vim.tbl_get(self.settings, section, "workspace", "library") or {}
  for _, entry in ipairs(library) do
    local lib = vim.fn.fnamemodify(library_path(entry), ":~")
    local plugin = Pkg.get_plugin_name(lib .. "/")
    table.insert(lines, "- " .. (plugin and "**" .. plugin .. "** " or "") .. ("`" .. lib .. "`"))
  end
  if opts.details then
    lines[#lines + 1] = "```lua"
    lines[#lines + 1] = "settings = " .. vim.inspect(self.settings)
    lines[#lines + 1] = "```"
  end
  Util.info(lines)
end

return M
