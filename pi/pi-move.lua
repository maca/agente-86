-- The pi sessions running in this server's own terminals: one entry per
-- terminal whose chosen resume record (OSC 7577, reported by pi itself) is a pi
-- command. Calls go to the server -S names; nothing here runs on its host.

local TERMINAL = "com.superlogical.terminal"
local PI_TITLE = "π - "

-- pi titles its terminal "π - <name> - <dir>", or "π - <dir>" when unnamed.
local function pi_name(title)
  if type(title) ~= "string" or title:sub(1, #PI_TITLE) ~= PI_TITLE then return nil end
  local name = title:sub(#PI_TITLE + 1):match("^(.*) %- [^/]*$")
  if name == nil or name:match("^%s*$") then return nil end
  return name
end

local status = rex.call("server.status", {})
local here = status and status.host_id

local all, err = rex.call("session.attach_all", { event_scope = "session" })
if not all then error(err, 0) end

local out = {}
for _, s in ipairs(all.sessions or {}) do
  -- A call names its session, but the stream it travels on has to be attached
  -- to that session first.
  rex.session.attach({ session_id = s.session_id })
  local view = rex.session.view({ session_id = s.session_id })
  for _, w in ipairs((view and view.windows) or {}) do
    for _, layer in ipairs(w.layers or {}) do
      for _, b in ipairs(layer.blocks or {}) do
        if b.host_id == here then
          local creator = b.creator_name or TERMINAL
          local args = { session_id = s.session_id, block_id = b.block_id }
          local r = rex.block.call(creator, "program_resume_records", args)
          for _, rec in ipairs((r and r.records) or {}) do
            if rec.chosen and rec.program == "pi" then
              local t = rex.block.call(creator, "title", args)
              out[#out + 1] = {
                tab = w.label or "",
                window_id = w.window_id,
                focused = b.block_id == w.focused_block_id,
                cwd = rec.cwd,
                command = rec.command,
                name = pi_name(t and t.title),
              }
            end
          end
        end
      end
    end
  end
end
return out
