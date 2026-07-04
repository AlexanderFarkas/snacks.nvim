---@class snacks.rename
local M = {}

M.meta = {
  desc = "LSP-integrated file renaming with support for plugins like [neo-tree.nvim](https://github.com/nvim-neo-tree/neo-tree.nvim) and [mini.files](https://github.com/nvim-mini/mini.files).",
}

-- Renames the provided file, or the current buffer's file.
-- Prompt for the new filename if `to` is not provided.
-- do the rename, and trigger LSP handlers
---@param opts? {from?: string, to?:string, on_rename?: fun(to:string, from:string, ok:boolean)}
function M.rename_file(opts)
  opts = opts or {}
  local from = vim.fn.fnamemodify(opts.from or opts.file or vim.api.nvim_buf_get_name(0), ":p")
  local to = opts.to and vim.fn.fnamemodify(opts.to, ":p") or nil

  from, to = svim.fs.normalize(from), to and svim.fs.normalize(to) or nil

  local function rename()
    assert(to, "to is required")
    M.on_rename_file(from, to, function()
      local ok = M._rename(from, to)
      if opts.on_rename then
        opts.on_rename(to, from, ok)
      end
    end)
  end

  if to then
    return rename()
  end

  local root = svim.fs.normalize(vim.fn.getcwd(0))

  if from:find(root, 1, true) ~= 1 then
    -- file is outside cwd, use its parent dir as root
    root = vim.fs.dirname(from)
  end

  local extra = from:sub(#root + 2)

  vim.ui.input({
    prompt = "New File Name: ",
    default = extra,
    completion = "file",
  }, function(value)
    if not value or value == "" or value == extra then
      return
    end
    to = svim.fs.normalize(root .. "/" .. value)
    rename()
  end)
end

--- Rename a file and update buffers
---@param from string
---@param to string
---@return boolean ok
function M._rename(from, to)
  from = vim.fn.fnamemodify(from, ":p")
  to = vim.fn.fnamemodify(to, ":p")
  vim.fn.mkdir(vim.fs.dirname(to), "p") -- ensure target directory exists
  -- rename the file
  local ret = vim.fn.rename(from, to)
  if ret ~= 0 then
    Snacks.notify.error("Failed to rename file: `" .. from .. "`")
    return false
  end

  -- replace buffer in all windows
  local from_buf = vim.fn.bufnr(from)
  if from_buf >= 0 then
    local to_buf = vim.fn.bufadd(to)
    vim.bo[to_buf].buflisted = true
    for _, win in ipairs(vim.fn.win_findbuf(from_buf)) do
      vim.api.nvim_win_call(win, function()
        vim.cmd("buffer " .. to_buf)
      end)
    end
    vim.api.nvim_buf_delete(from_buf, { force = true })
  end
  return true
end

---@param text string
---@param position lsp.Position
---@param position_encoding 'utf-8'|'utf-16'|'utf-32'
---@return integer
local function position_to_byte(text, position, position_encoding)
  local line_start = 1
  for _ = 1, position.line do
    local newline = text:find("\n", line_start, true)
    if not newline then
      return #text
    end
    line_start = newline + 1
  end

  local line_end = text:find("\n", line_start, true) or (#text + 1)
  local line = text:sub(line_start, line_end - 1)
  local ok, byte = pcall(vim.str_byteindex, line, position.character, position_encoding == "utf-16")
  if not ok then
    byte = #line
  end
  return line_start + byte - 1
end

---@param path string
---@param edits lsp.TextEdit[]
---@param position_encoding 'utf-8'|'utf-16'|'utf-32'
local function apply_text_edits_to_file(path, edits, position_encoding)
  local file = assert(io.open(path, "rb"))
  local text = file:read("*a")
  file:close()

  local ranges = vim.tbl_map(function(edit)
    return {
      start = position_to_byte(text, edit.range.start, position_encoding),
      finish = position_to_byte(text, edit.range["end"], position_encoding),
      new_text = edit.newText:gsub("\r\n?", "\n"),
    }
  end, edits)

  table.sort(ranges, function(a, b)
    if a.start ~= b.start then
      return a.start > b.start
    end
    return a.finish > b.finish
  end)

  for _, range in ipairs(ranges) do
    text = text:sub(1, range.start) .. range.new_text .. text:sub(range.finish + 1)
  end

  file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

---@param uri string
---@param edits lsp.TextEdit[]
---@param position_encoding 'utf-8'|'utf-16'|'utf-32'
local function apply_text_edits(uri, edits, position_encoding)
  local path = vim.uri_to_fname(uri)
  local existing = vim.fn.bufnr(path)
  if existing >= 0 and vim.api.nvim_buf_is_loaded(existing) then
    vim.lsp.util.apply_text_edits(edits, existing, position_encoding)
    if vim.bo[existing].modified and vim.bo[existing].buftype == "" then
      vim.api.nvim_buf_call(existing, function()
        vim.cmd("silent keepalt write!")
      end)
    end
  else
    apply_text_edits_to_file(path, edits, position_encoding)
  end
end

---@param edit lsp.WorkspaceEdit
---@param position_encoding 'utf-8'|'utf-16'|'utf-32'
local function apply_workspace_edit_for_rename(edit, position_encoding)
  if edit.changes then
    for uri, edits in pairs(edit.changes) do
      apply_text_edits(uri, edits, position_encoding)
    end
  end

  if edit.documentChanges then
    for _, change in ipairs(edit.documentChanges) do
      if change.textDocument and change.textDocument.uri and change.edits then
        apply_text_edits(change.textDocument.uri, change.edits, position_encoding)
      else
        vim.lsp.util.apply_workspace_edit({ documentChanges = { change } }, position_encoding)
      end
    end
  end
end

--- Lets LSP clients know that a file has been renamed
---@param from string
---@param to string
---@param rename? fun()
function M.on_rename_file(from, to, rename)
  local changes = { files = { {
    oldUri = vim.uri_from_fname(from),
    newUri = vim.uri_from_fname(to),
  } } }

  local clients = (vim.lsp.get_clients or vim.lsp.get_active_clients)()
  for _, client in ipairs(clients) do
    if client.supports_method("workspace/willRenameFiles") then
      local resp = client.request_sync("workspace/willRenameFiles", changes, 1000, 0)
      if resp and resp.result ~= nil then
        apply_workspace_edit_for_rename(resp.result, client.offset_encoding)
      end
    end
  end

  if rename then
    rename()
  end

  for _, client in ipairs(clients) do
    if client.supports_method("workspace/didRenameFiles") then
      client.notify("workspace/didRenameFiles", changes)
    end
  end
end

return M
