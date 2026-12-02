local Config = require("sidekick.config")
local Util = require("sidekick.util")

---@class sidekick.cli.muxer.Mause: sidekick.cli.Session
---@field mause_pane_id string
---@field mause_pid number
local M = {}
M.__index = M

--- Run a `mause ctl` command and return its decoded JSON output.
---@param args string[]
---@param opts? { notify?:boolean, stdin?:string }
---@return table? result
local function ctl(args, opts)
  opts = opts or {}
  local cmd = { "mause", "ctl" } ---@type string[]
  vim.list_extend(cmd, args)
  local _, out = Util.exec(cmd, { notify = opts.notify == true, stdin = opts.stdin })
  local ok, data = pcall(vim.json.decode, out or "")
  return ok and type(data) == "table" and data or nil
end

--- JSON `null` decodes to `vim.NIL`, which is truthy in Lua
---@param value any
---@return string?
local function str(value)
  return type(value) == "string" and value ~= "" and value or nil
end

---@param pane table
---@return sidekick.mause.Pane?
local function pane_info(pane)
  local pane_id = type(pane) == "table" and str(pane.pane_id) or nil
  if pane_id then
    ---@class sidekick.mause.Pane
    return {
      pane_id = pane_id,
      pid = type(pane.pid) == "number" and pane.pid or nil,
      cwd = str(pane.cwd) or "",
    }
  end
end

--- All panes of every running mause, keyed by pane id
---@return table<string, sidekick.mause.Pane>
function M.panes()
  local ret = {} ---@type table<string, sidekick.mause.Pane>
  local result = ctl({ "list" })
  for _, pane in ipairs(result and result.panes or {}) do
    local info = pane_info(pane)
    if info then
      ret[info.pane_id] = info
    end
  end
  return ret
end

function M:init()
  -- mause tabs are owned by mause and can't be embedded in a
  -- Neovim terminal, so sessions are always external.
  self.external = true
  self.mux_session = self.mux_session or self.sid
  self.priority = 10
end

---@return sidekick.cli.terminal.Cmd?
function M:start()
  -- mause has tabs but no splits, so `split` and `window` both open a tab.
  -- The tool runs as the tab's program, so the tab closes when the tool exits.
  local cmd = { "new-tab", "--no-focus", "--cwd", self.cwd } ---@type string[]
  if vim.env.MAUSE_PANE_ID then
    vim.list_extend(cmd, { "--near", vim.env.MAUSE_PANE_ID })
  end
  for key, value in pairs(self.tool.env or {}) do
    if value == false then
      vim.list_extend(cmd, { "--unset", key })
    else
      vim.list_extend(cmd, { "--env", ("%s=%s"):format(key, tostring(value)) })
    end
  end
  local tool = vim.deepcopy(self.tool.cmd)
  -- tabs inherit the environment of mause, so resolve the tool
  -- with Neovim's `PATH` to run the same binary Neovim would
  local exe = vim.fn.exepath(tool[1])
  tool[1] = exe ~= "" and exe or tool[1]
  cmd[#cmd + 1] = "--"
  vim.list_extend(cmd, tool)

  local result = ctl(cmd, { notify = true })
  local pane = result and pane_info(result.pane)
  if not pane then
    return
  end
  self.id = ("mause %s"):format(pane.pane_id)
  self.mause_pane_id = pane.pane_id
  self.mause_pid = pane.pid
  self.started = true
  Util.info(("Started **%s** in a new mause tab"):format(self.tool.name))
end

function M:is_running()
  return self.mause_pid ~= nil and vim.api.nvim_get_proc(self.mause_pid) ~= nil
end

function M.sessions(_, ctx)
  local panes = M.panes()
  local ret = {} ---@type sidekick.cli.session.State[]
  if vim.tbl_isempty(panes) then
    return ret
  end
  local tools = ctx and ctx.tools or Config.tools()

  local Procs = require("sidekick.cli.procs")
  local procs = ctx and ctx.procs or Procs.new()

  local seen = {} ---@type table<string, boolean>
  -- the pane running this Neovim never hosts one of its own sessions.
  -- without this, tools started in a Neovim terminal would be detected here
  -- as well, since they inherit `MAUSE_PANE_ID` from Neovim.
  seen[vim.env.MAUSE_PANE_ID or ""] = true

  for _, proc in ipairs(procs:list()) do
    for _, tool in pairs(tools) do
      if tool:is_proc(proc) then
        -- tabs export their id, and tools inherit it from the tab's shell
        local pane = panes[(proc.env or {}).MAUSE_PANE_ID or ""]
        if pane and not seen[pane.pane_id] then
          seen[pane.pane_id] = true
          ret[#ret + 1] = {
            id = ("mause %s"):format(pane.pane_id),
            cwd = proc.cwd or pane.cwd,
            tool = tool,
            mause_pane_id = pane.pane_id,
            mause_pid = proc.pid,
            mux_session = pane.pane_id,
            pids = procs:pids(proc.pid),
          }
        end
        break
      end
    end
  end

  return ret
end

---@param pane_id string
---@param text string
local function send_text(pane_id, text)
  -- stdin, since prompts with context can be longer than an argument may be
  Util.exec({ "mause", "ctl", "send-text", pane_id, "-" }, { stdin = text })
end

---Send text to a mause tab
function M:send(text)
  local pane_id = self.mause_pane_id
  if not pane_id then
    return
  end
  if self.tool.mux_focus then
    -- Show the tab first (some TUI apps like qwen ignore input when unfocused).
    Util.exec({ "mause", "ctl", "focus", pane_id }, { notify = false })
    vim.defer_fn(function()
      send_text(pane_id, text)
    end, 50) -- slight delay to ensure the focus event is processed first
  else
    send_text(pane_id, text)
  end
end

---Send Enter to a mause tab
function M:submit()
  if self.mause_pane_id then
    Util.exec({ "mause", "ctl", "send-keys", self.mause_pane_id, "Enter" })
  end
end

function M:dump()
  if not self.mause_pane_id then
    return
  end
  local cmd = { "mause", "ctl", "read", self.mause_pane_id, "--lines", tostring(Config.cli.mux.dump), "--ansi" }
  local _, ret = Util.exec(cmd)
  return ret
end

return M
