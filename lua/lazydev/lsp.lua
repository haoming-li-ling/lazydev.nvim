local M = {}
M.sections = { lua_ls = "Lua", emmylua_ls = "emmylua" }

---@param client? vim.lsp.Client
function M.supports(client)
  return client and M.sections[client.name] ~= nil
end

---@param client vim.lsp.Client
function M.attach(client)
  local method = "workspace/configuration"
  if client.handlers[method] == M.on_workspace_configuration then
    return
  end
  -- lspconfig may share the handlers table between clients.
  client.handlers = vim.tbl_extend("force", client.handlers, { [method] = M.on_workspace_configuration })
end

---@param params lsp.ConfigurationParams
function M.on_workspace_configuration(err, params, ctx, cfg)
  local client = vim.lsp.get_client_by_id(ctx.client_id)
  if not client or not params.items or #params.items == 0 then
    return {}
  end

  local Workspace = require("lazydev.workspace")
  local section = M.sections[client.name]
  local folders = client.workspace_folders
  local response = vim.lsp.handlers["workspace/configuration"](err, params, ctx, cfg)
  for i, item in ipairs(params.items) do
    if item.section == section then
      if section == "Lua" and not item.scopeUri and folders and #folders > 0 then
        -- LuaLS also asks for a fallback scope; don't load the libraries twice.
        response[i] = vim.NIL
      else
        local root = Workspace.get_root(client, item.scopeUri or "")
        local ws = Workspace.get(client, root)
        if ws:enabled() and ws.settings[section] then
          response[i] = ws.settings[section]
        end
      end
    end
  end
  return response
end

---@param client vim.lsp.Client
function M.update(client)
  local params = { settings = { [M.sections[client.name]] = {} } }
  if vim.fn.has("nvim-0.11") == 1 then
    client:notify("workspace/didChangeConfiguration", params)
  else
    client.rpc.notify("workspace/didChangeConfiguration", params)
  end
end

return M
