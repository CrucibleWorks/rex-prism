-- module_logic.lua: logic cases for lua/pane-theme.lua, run headless.
--
-- Rex has no standalone Lua, but `rex config check` loads a file in a Lua 5.1 VM
-- without talking to a server, prints what the file prints, and exits 1 when the file
-- raises an error. module_logic.sh loads this file that way, once per case (PT_CASE),
-- because a load must finish within about 5 s.
--
-- Each case replaces the rex functions the module uses with a fake server: sessions
-- and blocks in tables, timers on a virtual clock run by run_timers, and tty writes
-- recorded instead of made. Fake processes have pids above 99999 (not a real pid on
-- macOS) and fake ttys named /dev/ttys4NNNNNN (no such device), so a write that slips
-- past the fakes fails instead of reaching a real terminal. The two tty cases use a
-- real pseudo-terminal that module_pty.py holds.
--
-- The store is a folder (pane-themes.d beside REX_PANE_THEME_STORE). write_store seeds
-- it directly and read_store reads it back, both by the file layout in the module's
-- header, so a case does not depend on the module to set up or inspect it.
-- write_legacy writes the old single JSON file, for the migration cases.
--
-- Environment (set by module_logic.sh): PT_CASE, PT_MODULE_DIR (folder of
-- pane-theme.lua), PT_SCRATCH (scratch folder), REX_PANE_THEME_STORE (the legacy store
-- path the module must use), PT_REX (the rex binary), PT_SELF (this file),
-- PT_XOFF_PID, PT_READ_PID, PT_READ_CAPTURE (tty cases only).

local CASE = os.getenv("PT_CASE") or ""
local MODULE_DIR = os.getenv("PT_MODULE_DIR")
local SCRATCH = os.getenv("PT_SCRATCH")
local STORE = os.getenv("REX_PANE_THEME_STORE")
assert(MODULE_DIR and SCRATCH and STORE, "run me through module_logic.sh")
local function dir_of(store) return (store:match("^(.*)%.json$") or store) .. ".d" end
local DIR = dir_of(STORE)
package.path = MODULE_DIR .. "/?.lua;" .. package.path

local TERMINAL = "com.superlogical.terminal"
local real = { exec = rex.exec, open = io.open, getenv = os.getenv, encode = rex.json.encode, rename = os.rename,
  time = os.time }

local function fail(msg) error("FAIL " .. CASE .. ": " .. msg, 0) end
local function check(cond, msg) if not cond then fail(msg) end end

local function sh(cmd) return real.exec({ "sh", "-c", cmd }) end
local function is_dir(path) local r = real.exec({ "test", "-d", path }) return r and r.ok end
local function file_exists(path) local f = real.open(path, "rb") if f then f:close() end return f ~= nil end
local function dead_pid() return (sh("echo $$").stdout:match("%d+")) end
local function has(list, value)
  for _, v in ipairs(list or {}) do if v == value then return true end end
  return false
end
local function read_text(path)
  local f = real.open(path, "rb")
  if not f then return nil end
  local t = f:read("*a") f:close()
  return t
end

-- Fixtures and the store ----------------------------------------------------------

local function ansi(c) local t = {} for i = 1, 16 do t[i] = c end return t end
local function write(path, text) local f = assert(real.open(path, "wb")) f:write(text) f:close() end

local THEMES_A = SCRATCH .. "/themes-a.json"
local THEMES_B = SCRATCH .. "/themes-b.json"
local GHOSTTY = SCRATCH .. "/ghostty"
local function fixtures()
  write(THEMES_A, real.encode({
    { id = "t1", name = "T1", appearance = "dark",
      source = { background = "#101010", foreground = "#e0e0e0", cursor = "#ff0000", ansi = ansi("#202020") } },
    { id = "t2", name = "T2", appearance = "light",
      source = { background = "#f0f0f0", foreground = "#101010", ansi = ansi("#303030") } },
  }))
  write(THEMES_B, real.encode({
    { id = "t3", name = "T3", appearance = "dark", source = { background = "#000033", ansi = ansi("#404040") } },
  }))
  real.exec({ "mkdir", "-p", GHOSTTY })
  local lines = { "background = #000000", "foreground = #ffffff" }
  for i = 0, 255 do lines[#lines + 1] = "palette = " .. i .. "=#123456" end
  write(GHOSTTY .. "/Big", table.concat(lines, "\n") .. "\n") -- about 3 KB of OSC 4
end

local function sources(rex_themes) return { rex_themes = rex_themes or THEMES_A, ghostty_themes = GHOSTTY } end

-- The key encoding of the store: every byte outside [a-z0-9_-] becomes %XX (so keys
-- that differ only in case stay apart on a case-insensitive filesystem).
local function enc(key)
  return (key:gsub("[^a-z0-9_%-]", function(c) return string.format("%%%02X", c:byte()) end))
end
local function dec(name)
  return (name:gsub("%%([0-9A-Fa-f][0-9A-Fa-f])", function(h) return string.char(tonumber(h, 16)) end))
end
-- A store file's value: its text without one trailing newline (and a \r before it).
local function trim(t) return t and (t:match("^(.-)\r?\n$") or t) or nil end
local function ls(dir)
  local r = real.exec({ "ls", "-1", dir })
  local names = {}
  if r and r.ok then for n in r.stdout:gmatch("[^\n]+") do names[#names + 1] = n end end
  return names
end
local SUBDIR = { panes = "panes", session_ids = "session-ids", sessions = "sessions" }

-- Seeds the store folder from a table in the old JSON shape. Favorites get times
-- far in the past, newest first, so a favorite added by a case comes before them.
local function write_store(doc, dir)
  dir = dir or DIR
  real.exec({ "mkdir", "-p", dir .. "/panes", dir .. "/session-ids", dir .. "/sessions", dir .. "/favorites" })
  for map, sub in pairs(SUBDIR) do
    for k, v in pairs(doc[map] or {}) do write(dir .. "/" .. sub .. "/" .. enc(k), v .. "\n") end
  end
  for session, tabs in pairs(doc.tabs or {}) do
    real.exec({ "mkdir", "-p", dir .. "/tabs/" .. enc(session) })
    for tab, v in pairs(tabs) do write(dir .. "/tabs/" .. enc(session) .. "/" .. enc(tab), v .. "\n") end
  end
  for i, id in ipairs(doc.favorites or {}) do write(dir .. "/favorites/" .. enc(id), tostring(1000000 - i) .. "\n") end
  if doc.server_instance then write(dir .. "/server-instance", doc.server_instance .. "\n") end
  if doc.sources ~= nil then write(dir .. "/sources.json", real.encode(doc.sources) .. "\n") end
end

-- Reads the store folder back in the old JSON shape; favorites newest first (by the
-- stored time, ties by key), each with its raw time in favorite_times. tabs is always
-- there: tabs[session label][tab label], a session with no entry left out.
local function read_store(dir)
  dir = dir or DIR
  local d = {}
  for map, sub in pairs(SUBDIR) do
    for _, n in ipairs(ls(dir .. "/" .. sub)) do
      d[map] = d[map] or {}
      d[map][dec(n)] = trim(read_text(dir .. "/" .. sub .. "/" .. n))
    end
  end
  d.tabs = {}
  for _, s in ipairs(ls(dir .. "/tabs")) do
    for _, n in ipairs(ls(dir .. "/tabs/" .. s)) do
      d.tabs[dec(s)] = d.tabs[dec(s)] or {}
      d.tabs[dec(s)][dec(n)] = trim(read_text(dir .. "/tabs/" .. s .. "/" .. n))
    end
  end
  local favs = {}
  for _, n in ipairs(ls(dir .. "/favorites")) do
    local v = trim(read_text(dir .. "/favorites/" .. n)) or ""
    favs[#favs + 1] = { id = dec(n), key = n, t = tonumber(v:match("^(%d+)$")) or 0, raw = v }
  end
  table.sort(favs, function(a, b)
    if a.t ~= b.t then return a.t > b.t end
    return a.key < b.key
  end)
  d.favorites, d.favorite_times = {}, {}
  for _, f in ipairs(favs) do d.favorites[#d.favorites + 1] = f.id d.favorite_times[f.id] = f.raw end
  d.server_instance = trim(read_text(dir .. "/server-instance"))
  local src = read_text(dir .. "/sources.json")
  d.sources = src and rex.json.decode(src) or nil
  return d
end

-- Writes the old single-file store (a table, or raw text).
local function write_legacy(doc)
  write(STORE, type(doc) == "string" and doc or (real.encode(doc) .. "\n"))
end

-- The siblings of the store folder and the legacy file whose names start with prefix.
local function siblings(prefix)
  local parent, base = prefix:match("^(.*)/([^/]*)$")
  local out = {}
  for _, n in ipairs(ls(parent)) do
    if n:sub(1, #base) == base then out[#out + 1] = parent .. "/" .. n end
  end
  return out
end

-- The fake server -----------------------------------------------------------------

local fake = {
  instance = "inst-1",
  sessions = {},      -- { { session_id, label, blocks = { { block_id, creator_name } }, windows } } (see tabbed)
  list_blocks = {},   -- [session_id] = function(call number) -> result, err (replaces the table)
  fail_lists = {},    -- [session_id] = number of session.list_blocks calls still to fail
  fail_session_list = false,
  process = {},       -- [block_id] = function(call number) -> info, err
  stall = {},         -- [block_id] = number of tty writes still to time out (output stopped)
  fail_view = {},     -- [session_id] = number of session.view calls still to fail
  fail_open = {},     -- [path] = number of io.open calls on it still to fail (permission denied)
  fail_remove = {},   -- [path] = number of os.remove calls on it still to fail
  fail_rename = {},   -- [destination path] = number of os.rename calls onto it still to fail
  on_status = nil,    -- function() run inside server.status (an event dispatched meanwhile)
  on_view = nil,      -- function(session_id) run inside session.view
  fail_ln = 0,        -- number of ln commands still to fail
  calls = {},         -- call counters
  writes = {},        -- { { path, data } }
  timers = {}, now = 0, seq = 0,
  logs = {}, handlers = {}, actions = {},
  execs = {},         -- argv of faked restart commands (see rex.exec below)
  in_action = 0,      -- above 0 while an action runs (run_action)
  pick_why = "cancelled", -- what the fake picker answers
}

local fake_pid_of, fake_tty_of = {}, {}
local next_pid = 4000000
local function pid_for(block_id)
  if not fake_pid_of[block_id] then
    next_pid = next_pid + 1
    fake_pid_of[block_id] = tostring(next_pid)
    fake_tty_of[tostring(next_pid)] = "ttys" .. next_pid
  end
  return fake_pid_of[block_id]
end
local function writes_to(block_id)
  local n, path = 0, "/dev/" .. fake_tty_of[pid_for(block_id)]
  for _, w in ipairs(fake.writes) do if w.path == path then n = n + 1 end end
  return n
end

-- The data of the last write to a block's tty, or nil.
local function last_write_to(block_id)
  local path, data = "/dev/" .. fake_tty_of[pid_for(block_id)], nil
  for _, w in ipairs(fake.writes) do if w.path == path then data = w.data end end
  return data
end

local function count(name) fake.calls[name] = (fake.calls[name] or 0) + 1 return fake.calls[name] end
local function find_session(id) for _, s in ipairs(fake.sessions) do if s.session_id == id then return s end end end

-- A deep copy: a view is what the server held when it was asked, not a live table.
local function copy(v)
  if type(v) ~= "table" then return v end
  local t = {}
  for k, x in pairs(v) do t[k] = copy(x) end
  return t
end

-- The blocks a listing of the session shows: those of its windows, then its blocks
-- (all of them for a session without windows; for one with windows, the detached ones).
local function listed_blocks(s)
  local out = {}
  for _, w in ipairs(type(s.windows) == "table" and s.windows or {}) do
    for _, layer in ipairs(type(w) == "table" and type(w.layers) == "table" and w.layers or {}) do
      for _, b in ipairs(type(layer) == "table" and type(layer.blocks) == "table" and layer.blocks or {}) do out[#out + 1] = b end
    end
  end
  for _, b in ipairs(s.blocks or {}) do out[#out + 1] = b end
  return out
end

rex.call = function(method, params)
  -- A call made by an action running as a coroutine (start_action) can yield, as a
  -- server call may in Rex: fake.yield_next makes the next session.list_blocks do so.
  if method == "session.list_blocks" and fake.yield_next and coroutine.running() then
    fake.yield_next = false
    coroutine.yield()
  end
  if method == "server.status" then
    if fake.on_status then fake.on_status() end
    return { instance_id = fake.instance }
  end
  if method == "session.list" then
    if fake.fail_session_list then return nil, "code=unavailable: fake listing failure" end
    local out = {}
    for _, s in ipairs(fake.sessions) do out[#out + 1] = { session_id = s.session_id, label = s.label } end
    return { sessions = out }
  end
  if method == "session.list_blocks" then
    local id = params.session_id
    local n = count("list_blocks:" .. id)
    if (fake.fail_lists[id] or 0) > 0 then
      fake.fail_lists[id] = fake.fail_lists[id] - 1
      return nil, "code=conflict: fake transient failure"
    end
    if fake.list_blocks[id] then return fake.list_blocks[id](n) end
    local s = find_session(id)
    if not s then return nil, "code=not_found: no such session" end
    return { blocks = listed_blocks(s) }
  end
  return nil, "code=unknown_method: " .. tostring(method)
end
rex.session = { view = function(p)
  local id = p.session_id
  count("view:" .. tostring(id))
  if fake.on_view then fake.on_view(id) end
  if (fake.fail_view[id] or 0) > 0 then
    fake.fail_view[id] = fake.fail_view[id] - 1
    return nil, "code=unavailable: fake view failure"
  end
  local s = find_session(id)
  if not s then return nil, "code=session_not_found: no such session" end
  return { label = s.label, windows = copy(s.windows) }
end }
rex.block = { call = function(creator, method, params)
  local id = params.block_id
  local n = count("process:" .. id)
  if fake.process[id] then return fake.process[id](n) end
  return { child = { pid = tonumber(pid_for(id)) } }
end }
rex.after = function(delay, fn)
  fake.seq = fake.seq + 1
  fake.timers[#fake.timers + 1] = { due = fake.now + delay, seq = fake.seq, fn = fn }
end
-- Like Rex: rex.log does nothing while an action runs (Rex's "Where Each Function
-- Works"); the watcher's log records. A condition the user must act on has to reach
-- the action's result, so a case cannot find it in fake.logs.
rex.log = function(level, msg)
  if fake.in_action > 0 then return end
  fake.logs[#fake.logs + 1] = level .. ": " .. msg
end
rex.stop = function(code) error("rex.stop(" .. tostring(code) .. ")", 0) end
rex.on = function(name, fn) fake.handlers[name] = fn end
rex.action = function(def) fake.actions[def.name] = def end
rex.ui = { pick = function(p) fake.picked = p.items return nil, fake.pick_why end }

-- One-shot hooks: on_rename(from, to) is called before a rename and returns true to stay
-- armed; before_ln and after_ln around an ln; after_remove[path] after an os.remove of it
-- (also of a missing file); before_open[path] before an io.open of it;
-- before_take[path] before it is removed or moved away.
local hooks = { after_remove = {}, before_open = {}, before_take = {} }
local function run_hook(name)
  local h = hooks[name]
  hooks[name] = nil
  if h then h() end
end

-- A fake pid's tty for `ps`, and a recorded write for anything that writes to a fake
-- tty (the module's tty writer gets the path, the pid and the data on stdin).
rex.exec = setmetatable({ start = real.exec.start, session = real.exec.session }, { __call = function(_, argv, opts)
  -- Restart commands never reach the machine. A case with an exec handler
  -- intercepts every command its action attempts, including unexpected ones.
  if (fake.in_action > 0 and fake.exec_handler) or argv[1] == "launchctl" or argv[1] == "/usr/sbin/service"
      or (argv[1] == "id" and argv[2] == "-u") then
    fake.execs[#fake.execs + 1] = argv
    if not fake.exec_handler then error("the case tried to run " .. argv[1], 0) end
    return fake.exec_handler(argv, opts)
  end
  if argv[1] == "ps" and argv[2] == "-o" and argv[3] == "tty=" and fake_tty_of[argv[5]] then
    return { ok = true, code = 0, stdout = fake_tty_of[argv[5]] .. "\n", stderr = "" }
  end
  for _, a in ipairs(argv) do
    if fake_tty_of[a] then
      local path
      for _, b in ipairs(argv) do if type(b) == "string" and b:match("^/dev/ttys4%d+$") then path = b end end
      for block_id, left in pairs(fake.stall) do
        if left > 0 and path == "/dev/" .. fake_tty_of[pid_for(block_id)] then
          fake.stall[block_id] = left - 1
          return { ok = false, timed_out = true, stdout = "", stderr = "" } -- nothing recorded
        end
      end
      fake.writes[#fake.writes + 1] = { path = path, data = opts and opts.stdin, opts = opts }
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end
  end
  if argv[1] == "ln" then
    if fake.fail_ln > 0 then
      fake.fail_ln = fake.fail_ln - 1
      return { ok = false, code = 1, stdout = "", stderr = "ln: Operation not permitted\n" }
    end
    run_hook("before_ln")
    local r = real.exec(argv, opts)
    run_hook("after_ln")
    return r
  end
  return real.exec(argv, opts)
end })
io.open = function(path, mode)
  local h = type(path) == "string" and hooks.before_open[path]
  if h then
    hooks.before_open[path] = nil
    h()
  end
  if type(path) == "string" and (fake.fail_open[path] or 0) > 0 then
    fake.fail_open[path] = fake.fail_open[path] - 1
    return nil, path .. ": Permission denied"
  end
  if type(path) == "string" and path:match("^/dev/ttys4%d+$") then
    local buf = {}
    return {
      write = function(_, s) buf[#buf + 1] = s return true end,
      close = function() fake.writes[#fake.writes + 1] = { path = path, data = table.concat(buf) } return true end,
    }
  end
  return real.open(path, mode)
end

local real_remove = os.remove
local function before_take(path)
  local h = hooks.before_take[path]
  hooks.before_take[path] = nil
  if h then h() end
end
os.remove = function(path)
  before_take(path)
  if type(path) == "string" and (fake.fail_remove[path] or 0) > 0 then
    fake.fail_remove[path] = fake.fail_remove[path] - 1
    return nil, path .. ": Operation not permitted"
  end
  local ok, err = real_remove(path)
  local h = hooks.after_remove[path]
  hooks.after_remove[path] = nil
  if h then h() end
  return ok, err
end

os.rename = function(from, to)
  before_take(from)
  if type(to) == "string" and (fake.fail_rename[to] or 0) > 0 then
    fake.fail_rename[to] = fake.fail_rename[to] - 1
    return nil, to .. ": Operation not permitted"
  end
  local h = hooks.on_rename
  if h then
    hooks.on_rename = nil
    if h(from, to) then hooks.on_rename = h end
  end
  return real.rename(from, to)
end

-- Runs the timers that fall due up to virtual time `limit`, in order.
local function run_timers(limit)
  for _ = 1, 100000 do
    local best
    for i, t in ipairs(fake.timers) do
      if t.due <= limit and (not best or t.due < fake.timers[best].due
          or (t.due == fake.timers[best].due and t.seq < fake.timers[best].seq)) then
        best = i
      end
    end
    if not best then fake.now = math.max(fake.now, limit) return end
    local t = table.remove(fake.timers, best)
    fake.now = t.due
    t.fn()
  end
  fail("timers never settled")
end

local function load_module()
  package.loaded["pane-theme"] = nil
  return require("pane-theme")
end

local function term(id) return { block_id = id, creator_name = TERMINAL } end

-- A session with tabs: each is { label, block, ... }, a block being a terminal's id or a
-- block table. Its windows are named w1, w2, ... in order, each with one layer.
local function window(id, tab)
  local blocks = {}
  for i = 2, #tab do blocks[#blocks + 1] = type(tab[i]) == "table" and tab[i] or term(tab[i]) end
  return { window_id = id, label = tab[1], layers = { { kind = "tiled", blocks = blocks } } }
end
local function tabbed(session_id, label, ...)
  local s = { session_id = session_id, label = label, windows = {}, blocks = {} }
  for i, tab in ipairs{ ... } do s.windows[i] = window("w" .. i, tab) end
  return s
end
local function tab_path(session, tab) return DIR .. "/tabs/" .. enc(session) .. "/" .. enc(tab) end

local function logged(text)
  for _, l in ipairs(fake.logs) do if l:find(text, 1, true) then return true end end
  return false
end
local function count_logged(text)
  local n = 0
  for _, l in ipairs(fake.logs) do if l:find(text, 1, true) then n = n + 1 end end
  return n
end

-- Runs an action; returns ok, result or error message.
local function run_action(name, ctx, args)
  local def = fake.actions[name]
  check(def, "no action " .. name)
  fake.in_action = fake.in_action + 1
  local ok, res = pcall(def.run, ctx, args)
  fake.in_action = fake.in_action - 1
  return ok, res
end

-- Starts an action as a coroutine, which Rex may suspend while it waits for the server
-- (see fake.yield_next). step() runs it until it yields or ends; done, ok and res are
-- set when it has ended (not through pcall, which cannot be yielded across in Lua 5.1).
local function start_action(name, ctx, args)
  local def = fake.actions[name]
  check(def, "no action " .. name)
  local h = { co = coroutine.create(def.run), started = false }
  function h.step()
    fake.in_action = fake.in_action + 1
    local ok, res
    if h.started then ok, res = coroutine.resume(h.co) else h.started = true ok, res = coroutine.resume(h.co, ctx, args) end
    fake.in_action = fake.in_action - 1
    if coroutine.status(h.co) == "dead" then h.done, h.ok, h.res = true, ok, res end
    return h
  end
  return h.step()
end

-- Opens an action's picker (no theme given) and returns its items; the fake picker
-- cancels. The warning the cancelled action returned is left in fake.warning (nil when
-- it returned none).
local function picker(name, ctx)
  fake.picked, fake.warning = nil, nil
  local ok, res = run_action(name, ctx, {})
  check(ok, name .. " failed: " .. tostring(res))
  fake.warning = type(res) == "table" and res.warning or nil
  return fake.picked or {}
end
local function nonempty(w) return type(w) == "string" and w ~= "" end
local function ids_of(items) local t = {} for i, it in ipairs(items) do t[i] = it.id end return table.concat(t, " ") end

-- Cases ---------------------------------------------------------------------------

local cases = {}

-- the watcher reads the pane's theme again just before it writes, so a
-- theme set (or forgotten) while it was looking up the pane's process wins.
cases.watcher_apply_race = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b0") } } }
  local m = load_module()
  m.setup()
  m.watch()
  run_timers(1)
  local T1, T2 = "\027]11;#101010\007", "\027]11;#f0f0f0\007" -- rex:t1 and rex:t2 backgrounds
  -- Pane: Set Theme on b1 while the watcher looks up b1's process.
  table.insert(fake.sessions[1].blocks, term("b1"))
  fake.process.b1 = function(n)
    if n == 1 then
      local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t2" })
      check(ok and res.remembered == "b1", "the action failed: " .. tostring(ok and res.note or res))
    end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b1" })
  run_timers(fake.now + 10)
  local last = last_write_to("b1")
  check(last and last:find(T2, 1, true), "b1 shows " .. (last and last:find(T1, 1, true) and "the session's theme the watcher read"
    .. " before the pane's was set" or "something else") .. ", not the pane's rex:t2")
  check(read_store().panes.b1 == "rex:t2", "the pane's entry changed")
  -- Session: Set Theme to default while the watcher looks up b2's process.
  table.insert(fake.sessions[1].blocks, term("b2"))
  fake.process.b2 = function(n)
    if n == 1 then
      local ok, res = run_action("session_theme", { session_id = "s1", block_id = "b2" }, { theme = "default" })
      check(ok and res.forgotten == "work", "the action failed: " .. tostring(ok and res.note or res))
    end
    return { child = { pid = tonumber(pid_for("b2")) } }
  end
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  run_timers(fake.now + 10)
  last = last_write_to("b2")
  check(last and not last:find("\027]11;", 1, true), "b2 got a theme forgotten while the watcher looked up its process")
end

-- Session: Set Theme reads each pane's own entry again right before it
-- writes the pane, so a Pane: Set Theme made while it looked up that pane's process
-- (after the session action forgot the pane's entry) is not overwritten on screen.
cases.session_loop_race = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b2") } } }
  load_module().setup()
  local T1, T2 = "\027]11;#101010\007", "\027]11;#f0f0f0\007" -- rex:t1 and rex:t2 backgrounds
  local acted
  fake.process.b1 = function(n)
    if n == 1 then
      local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t2" })
      acted = ok and res.remembered == "b1"
    end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  local ok, res = run_action("session_theme", { session_id = "s1", block_id = "b2" }, { theme = "rex:t1" })
  check(acted, "the pane action did not run, or failed")
  check(ok and res.remembered == "work", "Session: Set Theme failed: " .. tostring(ok and res.note or res))
  local last = last_write_to("b1")
  check(last and last:find(T2, 1, true), "b1 shows " .. (last and last:find(T1, 1, true) and "the session's theme"
    or "something else") .. ", not the pane's rex:t2")
  check(last_write_to("b2") and last_write_to("b2"):find(T1, 1, true), "b2 did not get the session's theme")
  check(has(res.skipped, "b1") and #res.skipped == 1, "the result does not list b1 as skipped")
  check(has(res.blocks, "b2") and not has(res.blocks, "b1"), "the result lists the skipped pane as done")
  local d = read_store()
  check(d.panes.b1 == "rex:t2" and d.session_ids.s1 == "rex:t1" and d.sessions.work == "rex:t1", "the entries changed")
end

-- The watcher writes the theme its last read found, itself: here the store changes
-- during its process lookup with no action painting the pane.
cases.watcher_writes_changed_policy = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b0") } } }
  load_module().watch()
  run_timers(1)
  table.insert(fake.sessions[1].blocks, term("b1"))
  fake.process.b1 = function(n)
    if n == 1 then write(DIR .. "/panes/b1", "rex:t2\n") end -- a newer choice, not painted
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b1" })
  run_timers(fake.now + 10)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1 (the watcher's)")
  check(last_write_to("b1"):find("\027]11;#f0f0f0\007", 1, true), "the watcher did not write the changed theme")
end

-- When the entry the first read found is gone by the second, the second read asks the
-- server for the session's name (once), then reads the files again, so an entry saved
-- during that call wins.
cases.watcher_label_after_lookup = function()
  write_store({ server_instance = "inst-1", sources = sources(), panes = { b1 = "rex:t1" },
    sessions = { work = "ghostty:Big" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b0") } } }
  load_module().watch()
  run_timers(1)
  table.insert(fake.sessions[1].blocks, term("b1"))
  local views_at_lookup
  fake.process.b1 = function(n)
    if n == 1 then
      views_at_lookup = fake.calls["view:s1"] or 0
      os.remove(DIR .. "/panes/b1")
      fake.on_view = function()
        fake.on_view = nil
        write(DIR .. "/panes/b1", "rex:t2\n")
      end
    end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b1" })
  run_timers(fake.now + 10)
  check(views_at_lookup == 0, "the first read asked for the session's name")
  check((fake.calls["view:s1"] or 0) == 1, "the session's name was asked " .. tostring(fake.calls["view:s1"]) .. " times, want 1")
  local last = last_write_to("b1")
  check(writes_to("b1") == 1 and last:find("\027]11;#f0f0f0\007", 1, true),
    "the watcher did not read the files again after asking the server")
end

-- Action against action: A (older) waits in a pane's process lookup while B (newer)
-- runs whole; A then writes only while the store still holds its own choice for that
-- pane. race() runs one such pair on a fresh store and returns A's and B's results.
local RACE_T1, RACE_T2 = "\027]11;#101010\007", "\027]11;#f0f0f0\007" -- rex:t1, rex:t2 backgrounds
local function shows(block_id, bg) -- bg nil: the reset (no background set)
  local w = last_write_to(block_id)
  if not w then return false end
  if bg == nil then return not w:find("\027]11;", 1, true) end
  return w:find(bg, 1, true) ~= nil
end
local function race_setup()
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b2") } } }
  load_module().setup()
end

-- The action-against-action matrix, one case per cell (race_<cell>). A (older) runs on
-- b1; B (newer) runs whole inside A's first process lookup of b1. Each cell states:
--   store   entries before (sources are added), setup() injections, a and b as
--           { action, theme[, block] };
--   show    what each pane shows last: a background, RESET, or false (never written);
--   a_writes  how many writes A itself made to each pane (B's are told apart by order);
--   after   the deciding entries afterwards: p1, p2 (panes), sid (session-ids/s1),
--           label (sessions/work); absent when nil;
--   a_res, b_res  the results (want_result), or a_err(error) when A must fail.
local RESET = "reset"
local RACE_T1_ID, RACE_T2_ID, RACE_BIG = "rex:t1", "rex:t2", "ghostty:Big"

local function sorted(list) local t = {} for i, v in ipairs(list or {}) do t[i] = v end table.sort(t) return table.concat(t, ",") end

-- Pane: Set Theme's result when it wrote (P) or left the pane (P_skip).
local function P(id)
  return { applied = id, block_id = "b1", note = false,
    remembered = id ~= "default" and "b1" or nil, forgotten = id == "default" and "b1" or nil }
end
local function P_skip(note) return { block_id = "b1", skipped = { "b1" }, note = note or false } end
-- Session: Set Theme's result: blocks written, skipped, whether it claims the session
-- (remembered or forgotten), whether it carries a note.
local function S(id, blocks, skipped, claim, note)
  return { applied = id, blocks = blocks, skipped = skipped, note = note or false,
    remembered = (claim and id ~= "default") and "work" or nil, forgotten = (claim and id == "default") and "work" or nil }
end

local function want_result(res, want, who)
  check(type(res) == "table", who .. ": no result table")
  for _, k in ipairs{ "applied", "block_id", "remembered", "forgotten" } do
    check(res[k] == want[k], who .. "'s " .. k .. " is " .. tostring(res[k]) .. ", want " .. tostring(want[k]))
  end
  -- Session: Set Theme's blocks is always a list of the panes it wrote, empty when none
  -- (sorted treats nil and {} alike, so the type is checked); Pane: Set Theme has none.
  if want.blocks then
    check(type(res.blocks) == "table", who .. "'s blocks is " .. type(res.blocks) .. ", want a list")
    check(sorted(res.blocks) == sorted(want.blocks), who .. "'s blocks: " .. sorted(res.blocks))
  else
    check(res.blocks == nil, who .. " has a blocks list: " .. sorted(res.blocks))
  end
  check(sorted(res.skipped) == sorted(want.skipped), who .. "'s skipped: " .. sorted(res.skipped))
  check((res.note ~= nil) == want.note, who .. "'s note: " .. tostring(res.note))
end

local function run_cell(spec)
  race_setup()
  local store = { sources = sources() }
  for k, v in pairs(spec.store or {}) do store[k] = v end
  write_store(store)
  if spec.setup then spec.setup() end
  local fired, b_ok, b_res, b_from, b_to
  local inner = fake.process.b1
  fake.process.b1 = function(n)
    if not fired then
      fired = true
      b_from = #fake.writes
      b_ok, b_res = run_action(spec.b[1], { session_id = "s1", block_id = spec.b[3] or "b1" }, { theme = spec.b[2] })
      b_to = #fake.writes
    end
    if inner then return inner(n) end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  local ok, res = run_action(spec.a[1], { session_id = "s1", block_id = "b1" }, { theme = spec.a[2] })
  local a_wrote, b_wrote = {}, {} -- the panes each action wrote to, by the recorded tty writes
  for _, block in ipairs{ "b1", "b2" } do
    local path, mine, theirs = "/dev/" .. fake_tty_of[pid_for(block)], 0, 0
    for i, w in ipairs(fake.writes) do
      if w.path == path then
        if i <= b_from or i > b_to then mine = mine + 1 else theirs = theirs + 1 end
      end
    end
    if mine > 0 then a_wrote[#a_wrote + 1] = block end
    if theirs > 0 then b_wrote[#b_wrote + 1] = block end
    check(mine == spec.a_writes[block], "A wrote " .. mine .. " time(s) to " .. block .. ", want " .. spec.a_writes[block])
    local want, last = spec.show[block], last_write_to(block)
    if want == false then
      check(last == nil, block .. " was written")
    elseif want == RESET then
      check(last and not last:find("\027]11;", 1, true), block .. " does not show the reset")
    else
      check(last and last:find(want, 1, true), block .. " does not show " .. (want == RACE_T1 and "rex:t1" or "rex:t2"))
    end
  end
  local d, after = read_store(), spec.after
  local got = { p1 = d.panes and d.panes.b1, p2 = d.panes and d.panes.b2, sid = d.session_ids and d.session_ids.s1,
    label = d.sessions and d.sessions.work }
  for _, k in ipairs{ "p1", "p2", "sid", "label" } do
    check(got[k] == after[k], "after: " .. k .. " is " .. tostring(got[k]) .. ", want " .. tostring(after[k]))
  end
  check(fired, "B did not run inside A's lookup")
  check(b_ok, "B failed: " .. tostring(b_res))
  want_result(b_res, spec.b_res, "B")
  -- A session action's blocks are exactly the panes it wrote, not what the cell expects.
  if spec.b[1] == "session_theme" then check(sorted(b_res.blocks) == sorted(b_wrote), "B's blocks are not the panes it wrote") end
  if spec.a[1] == "session_theme" and not spec.a_err then
    check(sorted(res.blocks) == sorted(a_wrote), "A's blocks are " .. sorted(res.blocks) .. ", it wrote " .. sorted(a_wrote))
  end
  if spec.a_err then
    check(not ok, "A did not fail: " .. tostring(res))
    spec.a_err(tostring(res))
  else
    check(ok, "A failed: " .. tostring(res))
    want_result(res, spec.a_res, "A")
  end
end

local T1, T2, BIG = RACE_T1_ID, RACE_T2_ID, RACE_BIG
local RACE_CELLS = {
  -- Pane: Set Theme as A.
  c01 = { a = { "pane_theme", T1 }, b = { "pane_theme", T2 }, show = { b1 = RACE_T2, b2 = false },
    a_writes = { b1 = 0, b2 = 0 }, after = { p1 = T2 }, a_res = P_skip(), b_res = P(T2) },
  c02 = { a = { "pane_theme", T1 }, b = { "pane_theme", "default" }, show = { b1 = RESET, b2 = false },
    a_writes = { b1 = 0, b2 = 0 }, after = {}, a_res = P_skip(), b_res = P("default") },
  c03 = { a = { "pane_theme", "default" }, b = { "pane_theme", T2 }, show = { b1 = RACE_T2, b2 = false },
    a_writes = { b1 = 0, b2 = 0 }, after = { p1 = T2 }, a_res = P_skip(), b_res = P(T2) },
  c04 = { a = { "pane_theme", T2 }, b = { "session_theme", T1 }, show = { b1 = RACE_T1, b2 = RACE_T1 },
    a_writes = { b1 = 0, b2 = 0 }, after = { sid = T1, label = T1 }, a_res = P_skip(), b_res = S(T1, { "b1", "b2" }, nil, true) },
  c05 = { a = { "pane_theme", "default" }, b = { "session_theme", T1 }, show = { b1 = RACE_T1, b2 = RACE_T1 },
    a_writes = { b1 = 0, b2 = 0 }, after = { sid = T1, label = T1 }, a_res = P_skip(), b_res = S(T1, { "b1", "b2" }, nil, true) },
  c06 = { a = { "pane_theme", T1 }, b = { "session_theme", "default" }, show = { b1 = RESET, b2 = RESET },
    a_writes = { b1 = 0, b2 = 0 }, after = {}, a_res = P_skip(), b_res = S("default", { "b1", "b2" }, nil, true) },
  -- Session: Set Theme as A.
  c07 = { a = { "session_theme", T1 }, b = { "pane_theme", T2 }, show = { b1 = RACE_T2, b2 = RACE_T1 },
    a_writes = { b1 = 0, b2 = 1 }, after = { p1 = T2, sid = T1, label = T1 },
    a_res = S(T1, { "b2" }, { "b1" }, true), b_res = P(T2) },
  c08 = { a = { "session_theme", T1 }, b = { "session_theme", T2 }, show = { b1 = RACE_T2, b2 = RACE_T2 },
    a_writes = { b1 = 0, b2 = 0 }, after = { sid = T2, label = T2 },
    a_res = S(T1, {}, { "b1", "b2" }, false), b_res = S(T2, { "b1", "b2" }, nil, true) },
  c09 = { a = { "session_theme", T1 }, b = { "session_theme", "default" }, show = { b1 = RESET, b2 = RESET },
    a_writes = { b1 = 0, b2 = 0 }, after = {},
    a_res = S(T1, {}, { "b1", "b2" }, false), b_res = S("default", { "b1", "b2" }, nil, true) },
  c10 = { a = { "session_theme", "default" }, b = { "session_theme", T2 }, show = { b1 = RACE_T2, b2 = RACE_T2 },
    a_writes = { b1 = 0, b2 = 0 }, after = { sid = T2, label = T2 },
    a_res = S("default", {}, { "b1", "b2" }, false), b_res = S(T2, { "b1", "b2" }, nil, true) },
  -- Control: "default" is not durable; the older session theme still holds and lands.
  c11 = { a = { "session_theme", T1 }, b = { "pane_theme", "default" }, show = { b1 = RACE_T1, b2 = RACE_T1 },
    a_writes = { b1 = 1, b2 = 1 }, after = { sid = T1, label = T1 },
    a_res = S(T1, { "b1", "b2" }, nil, true), b_res = P("default") },
  -- A's forget of panes/b2 fails: b1 (forgotten) is still guarded; b2 keeps its entry,
  -- is painted with the session theme, and the failure is reported.
  c12 = { store = { panes = { b1 = BIG, b2 = BIG } }, setup = function() fake.fail_remove[DIR .. "/panes/b2"] = 1 end,
    a = { "session_theme", T1 }, b = { "pane_theme", T2 }, show = { b1 = RACE_T2, b2 = RACE_T1 },
    a_writes = { b1 = 0, b2 = 1 }, after = { p1 = T2, p2 = BIG, sid = T1, label = T1 },
    a_res = S(T1, { "b2" }, { "b1" }, false, true), b_res = P(T2) },
  -- Both session actions fail to forget panes/b1 (so b1 and b2 keep their entries):
  -- the older one paints through an override it did not make, so the session id it
  -- left must still hold; the newer one replaced it.
  c13 = { store = { panes = { b1 = BIG, b2 = BIG } }, setup = function() fake.fail_remove[DIR .. "/panes/b1"] = 2 end,
    a = { "session_theme", T1 }, b = { "session_theme", T2 }, show = { b1 = RACE_T2, b2 = RACE_T2 },
    a_writes = { b1 = 0, b2 = 0 }, after = { p1 = BIG, p2 = BIG, sid = T2, label = T2 },
    a_res = S(T1, {}, { "b1", "b2" }, false, true), b_res = S(T2, { "b1", "b2" }, nil, false, true) },
  -- A Pane action whose own save failed is left to the newer choice, and still says
  -- its save failed: a reset that could not forget, and a theme that could not be saved.
  c14 = { store = { panes = { b1 = T2 } }, setup = function() fake.fail_remove[DIR .. "/panes/b1"] = 1 end,
    a = { "pane_theme", "default" }, b = { "pane_theme", T1 }, show = { b1 = RACE_T1, b2 = false },
    a_writes = { b1 = 0, b2 = 0 }, after = { p1 = T1 }, a_res = P_skip(true), b_res = P(T1) },
  c15 = { setup = function() fake.fail_rename[DIR .. "/panes/b1"] = 1 end,
    a = { "pane_theme", T1 }, b = { "pane_theme", T2 }, show = { b1 = RACE_T2, b2 = false },
    a_writes = { b1 = 0, b2 = 0 }, after = { p1 = T2 }, a_res = P_skip(true), b_res = P(T2) },
  -- A session action overtaken at b1 whose b2 then fails: its error does not claim the
  -- session theme it no longer holds (set, and reset).
  c16 = { setup = function()
      fake.process.b2 = function(n)
        if n == 2 then return nil, "code=unavailable: injected lookup failure" end -- A's lookup, after B's
        return { child = { pid = tonumber(pid_for("b2")) } }
      end
    end,
    a = { "session_theme", T1 }, b = { "session_theme", T2 }, show = { b1 = RACE_T2, b2 = RACE_T2 },
    a_writes = { b1 = 0, b2 = 0 }, after = { sid = T2, label = T2 }, b_res = S(T2, { "b1", "b2" }, nil, true),
    a_err = function(e)
      check(e:find("injected lookup failure", 1, true) and e:find("b1", 1, true), "A's error lacks its failure or skip: " .. e)
      check(not e:find("remembered for", 1, true), "A's error claims the session theme it lost: " .. e)
    end },
  c17 = { setup = function()
      fake.process.b2 = function(n)
        if n == 2 then return nil, "code=unavailable: injected lookup failure" end
        return { child = { pid = tonumber(pid_for("b2")) } }
      end
    end,
    a = { "session_theme", "default" }, b = { "session_theme", T2 }, show = { b1 = RACE_T2, b2 = RACE_T2 },
    a_writes = { b1 = 0, b2 = 0 }, after = { sid = T2, label = T2 }, b_res = S(T2, { "b1", "b2" }, nil, true),
    a_err = function(e)
      check(e:find("injected lookup failure", 1, true), "A's error lacks its failure: " .. e)
      check(not e:find("forgotten for", 1, true), "A's error claims the reset it lost: " .. e)
    end },
}
for name, spec in pairs(RACE_CELLS) do cases["race_" .. name] = function() run_cell(spec) end end

-- A session with no terminal block (none at all, or only blocks of another kind) can
-- still remember and forget its theme: the result says so, blocks is an empty list, and
-- no tty is written.
cases.session_no_terminals = function()
  local other = { block_id = "n1", creator_name = "com.example.other" }
  local lists = { ["no blocks"] = {}, ["a block of another kind"] = { other } }
  for what, blocks in pairs(lists) do
    real.exec({ "rm", "-rf", DIR })
    write_store({ sources = sources() })
    fake.sessions = { { session_id = "s1", label = "work", blocks = blocks } }
    fake.writes = {}
    load_module().setup()
    local ctx = { session_id = "s1", block_id = "n1" }
    local ok, res = run_action("session_theme", ctx, { theme = "rex:t1" })
    check(ok and type(res) == "table", what .. ": Session: Set Theme failed: " .. tostring(res))
    check(res.applied == "rex:t1" and res.remembered == "work" and res.forgotten == nil,
      what .. ": the result does not say what was remembered: " .. tostring(res.applied) .. "/" .. tostring(res.remembered))
    check(type(res.blocks) == "table" and #res.blocks == 0, what .. ": blocks is not an empty list: " .. tostring(res.blocks))
    check(res.skipped == nil and res.note == nil and res.warning == nil, what .. ": unexpected skipped, note or warning")
    local d = read_store()
    check(d.session_ids and d.session_ids.s1 == "rex:t1" and d.sessions and d.sessions.work == "rex:t1",
      what .. ": the session policy was not stored")
    -- The reset forgets it.
    ok, res = run_action("session_theme", ctx, { theme = "default" })
    check(ok and type(res) == "table", what .. ": the reset failed: " .. tostring(res))
    check(res.applied == "default" and res.forgotten == "work" and res.remembered == nil,
      what .. ": the reset result does not say what was forgotten")
    check(type(res.blocks) == "table" and #res.blocks == 0, what .. ": the reset's blocks is not an empty list")
    check(res.skipped == nil and res.note == nil and res.warning == nil, what .. ": the reset has a skipped, note or warning")
    d = read_store()
    check(d.session_ids == nil and d.sessions == nil, what .. ": the session policy was not forgotten")
    check(#fake.writes == 0, what .. ": a tty was written: " .. #fake.writes .. " write(s)")
  end
end

-- An entry an action cannot read when it checks whether its choice still holds is
-- "cannot tell": the pane is not written and the action fails with the read error; it
-- is never reported as a newer choice. Pane, then session.
cases.guard_unreadable = function()
  race_setup()
  write_store({ sources = sources() })
  fake.process.b1 = function() -- each lookup of b1: its entry's next read fails
    fake.fail_open[DIR .. "/panes/b1"] = 1
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  local ok, err = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  check(not ok, "Pane: Set Theme did not fail on the unreadable entry: " .. tostring(err and err.warning or err))
  check(tostring(err):find("Permission denied", 1, true) and not tostring(err):find("another theme", 1, true),
    "the pane error is not the read error: " .. tostring(err))
  check(writes_to("b1") == 0 and read_store().panes.b1 == "rex:t1", "b1 was written, or its entry changed")
  -- Session: Set Theme: b1's entry cannot be read after its lookup; b2 is written.
  ok, err = run_action("session_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t2" })
  check(not ok, "Session: Set Theme did not fail on the unreadable entry")
  check(tostring(err):find("Permission denied", 1, true) and not tostring(err):find("newer choice", 1, true),
    "the session error is not the read error: " .. tostring(err))
  check(writes_to("b1") == 0, "b1 was written")
  check(last_write_to("b2") and last_write_to("b2"):find(RACE_T2, 1, true), "b2 was not written")
end

-- A pane's own entry outranks its session's: a Session: Set Theme that runs whole
-- just before Pane: Set Theme saves (between its reads and its save) does not make
-- the pane action skip, since the pane entry it then saves is what decides the pane.
cases.pane_action_race_before_save = function()
  race_setup()
  real.exec({ "rm", "-rf", DIR })
  write_store({ sources = sources() })
  fake.writes, fake.process = {}, {}
  local fired, b_ok, b_res
  hooks.on_rename = function(_, to)
    if to ~= DIR .. "/panes/b1" then return true end
    fired = true
    b_ok, b_res = run_action("session_theme", { session_id = "s1", block_id = "b2" }, { theme = "rex:t1" })
    return false
  end
  local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t2" })
  check(fired and b_ok, "the session action did not run before the pane's save: " .. tostring(b_res))
  check(ok and res.remembered == "b1", "the pane action did not report its theme: " .. tostring(ok and res.note or res))
  local d = read_store()
  check(d.panes.b1 == "rex:t2" and d.session_ids.s1 == "rex:t1", "the entries are not what the two actions left")
  check(shows("b1", RACE_T2), "b1 does not show the pane entry that decides it")
end

-- a watcher restart on the same server must not delete entries of panes or
-- sessions it did not see in its listing.
cases.no_prune_partial_listing = function()
  write_store({ server_instance = "inst-1", sources = sources(),
    panes = { b1 = "rex:t1", b_unseen = "rex:t2" },
    session_ids = { s1 = "rex:t1", s_unseen = "rex:t2" },
    sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(60)
  local d = read_store()
  check(d.panes and d.panes.b_unseen == "rex:t2", "panes entry of an unlisted block was dropped")
  check(d.session_ids and d.session_ids.s_unseen == "rex:t2", "session_ids entry of an unlisted session was dropped")
  check(d.panes.b1 == "rex:t1" and d.session_ids.s1 == "rex:t1", "listed entries changed")
  check(#fake.writes == 0, "a watcher restart recolored an existing pane")
end

cases.no_prune_empty_listing = function()
  write_store({ server_instance = "inst-1", sources = sources(),
    panes = { b1 = "rex:t1" }, session_ids = { s1 = "rex:t1" } })
  fake.sessions = {} -- the listing came back empty (the 2026-12-12 loss)
  load_module().watch()
  run_timers(60)
  local d = read_store()
  check(d.panes and d.panes.b1 == "rex:t1", "panes entry dropped on an empty listing")
  check(d.session_ids and d.session_ids.s1 == "rex:t1", "session_ids entry dropped on an empty listing")
end

-- a block_created whose first listing fails must still be themed.
cases.block_created_list_error = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(1)
  table.insert(fake.sessions[1].blocks, term("b2"))
  fake.fail_lists.s1 = 1
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  run_timers(60)
  check(writes_to("b2") == 1, "new pane b2 got " .. writes_to("b2") .. " theme write(s), want 1")
  check(writes_to("b1") == 0, "existing pane b1 was recolored")
end

-- a restored session whose panes show up over several listings gets all of them.
cases.session_created_late_panes = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  load_module().watch()
  run_timers(1)
  fake.sessions = { { session_id = "s2", label = "work", blocks = {} } }
  fake.list_blocks.s2 = function(n)
    if n == 1 then return { blocks = { term("b3") } } end
    return { blocks = { term("b3"), term("b4") } }
  end
  fake.handlers.session_created({}, { session = { session_id = "s2", label = "work" } })
  run_timers(60)
  check(writes_to("b3") == 1, "b3 got " .. writes_to("b3") .. " write(s), want 1")
  check(writes_to("b4") == 1, "b4 got " .. writes_to("b4") .. " write(s), want 1")
end

-- after a server restart, server_instance is saved only once recovery is done,
-- so a watcher stopped half way recovers again at its next start.
cases.recovery_commits_last = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.process.b1 = function(n)
    if n <= 3 then return nil, "the terminal has no process yet" end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  load_module().watch()
  run_timers(0.3) -- retries still pending, sweeps not run
  check(read_store().server_instance == "old", "server_instance saved while recovery was still pending")
  run_timers(60)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  check(read_store().server_instance == "new", "server_instance not saved after recovery finished")
end

-- a pane that stays unready through every retry is unfinished work, so the
-- restart is handled again at the next watcher start.
cases.recovery_unready_pane = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.process.b1 = function() return nil, "the terminal has no process yet" end
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 0, "b1 was written")
  check(read_store().server_instance == "old", "server_instance saved although b1 was never themed")
end

-- a pane confirmed gone does not hold recovery back.
cases.recovery_pane_gone = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.process.b1 = function() return nil, "code=not_found: no such block" end
  load_module().watch()
  run_timers(60)
  check(read_store().server_instance == "new", "a closed pane kept recovery from finishing")
end

-- a recovery left open (a pane never ready) does not recolor, at the
-- next watcher start, the panes it already recovered for that server instance; the
-- progress goes away once the instance is saved, and a new instance starts over.
cases.recovery_progress = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b2") } } }
  local function unready() return nil, "the terminal has no process yet" end
  fake.process.b2 = unready
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 1 and writes_to("b2") == 0, "first start: b1 " .. writes_to("b1") .. ", b2 " .. writes_to("b2"))
  check(read_store().server_instance == "old", "server_instance saved although b2 was never themed")
  -- The watcher restarts on the same server; b2 is still not ready.
  load_module().watch()
  run_timers(120)
  check(writes_to("b1") == 1, "b1, recovered for this server instance, was recolored by the next watcher start")
  check(read_store().server_instance == "old", "server_instance saved although b2 was never themed")
  -- b2 is ready now: the next start applies b2 only and saves the instance.
  fake.process.b2 = nil
  load_module().watch()
  run_timers(180)
  check(writes_to("b1") == 1 and writes_to("b2") == 1, "third start: b1 " .. writes_to("b1") .. ", b2 " .. writes_to("b2"))
  check(read_store().server_instance == "new", "server_instance not saved once every pane was recovered")
  check(not file_exists(DIR .. "/recovered"), "the recovery progress was kept after the instance was saved")
  -- A new server instance starts over, and the progress of one does not carry into the next.
  fake.instance = "new2"
  fake.process.b2 = unready
  load_module().watch()
  run_timers(240)
  check(writes_to("b1") == 2, "a new server instance did not recover b1")
  fake.instance = "new3"
  load_module().watch()
  run_timers(300)
  check(writes_to("b1") == 3, "the progress of another server instance kept b1 from being recovered")
end

-- An event that arrives while the watcher is still starting (here, during its
-- server.status call) is handled once startup is done, so a restart recovery counts
-- it: its failure keeps recovery open, and the next watcher start applies it.
cases.recovery_event_before_status = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.on_status = function()
    fake.on_status = nil
    table.insert(fake.sessions[1].blocks, term("b2"))
    fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  end
  fake.stall.b2 = 1
  load_module().watch()
  run_timers(60)
  check(writes_to("b2") == 0, "b2 was written although its write timed out")
  check(read_store().server_instance == "old", "server_instance saved although b2 was never themed")
  load_module().watch()
  run_timers(120)
  check(writes_to("b2") == 1, "after the restart b2 got " .. writes_to("b2") .. " write(s), want 1")
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- Control: such an event is handled once, not lost and not twice.
cases.event_before_status_applied = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.on_status = function()
    fake.on_status = nil
    table.insert(fake.sessions[1].blocks, term("b2"))
    fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  end
  load_module().watch()
  run_timers(60)
  check(writes_to("b2") == 1, "b2 got " .. writes_to("b2") .. " write(s), want 1")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- Control: events queued while the store cannot be used at start are still handled
-- once the watcher gives the restart check up.
cases.queued_event_after_startup_failure = function()
  write_legacy({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.fail_open[STORE] = 20
  fake.on_status = function()
    fake.on_status = nil
    table.insert(fake.sessions[1].blocks, term("b2"))
    fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  end
  load_module().watch()
  run_timers(60)
  check(writes_to("b2") == 1, "b2 got " .. writes_to("b2") .. " write(s), want 1")
  check(writes_to("b1") == 0, "b1 was written")
end

-- A restored session announced just before the last late check, whose listings fail
-- from then on, is unfinished work: recovery stays open and the next start themes it.
cases.recovery_session_poll_exhausted = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  local failing = true
  fake.list_blocks.s2 = function(n)
    if n <= 2 then return { blocks = {} } end -- its first poll and the 10 s late check
    if failing then return nil, "code=conflict: fake transient failure" end
    return { blocks = { term("b2") } }
  end
  load_module().watch()
  run_timers(9.9)
  table.insert(fake.sessions, { session_id = "s2", label = "work", blocks = {} })
  fake.handlers.session_created({}, { session = { session_id = "s2", label = "work" } })
  run_timers(60)
  check((fake.calls["list_blocks:s2"] or 0) >= 20, "s2 was not polled to the end")
  check(read_store().server_instance == "old", "server_instance saved although s2 was never listed")
  failing = false
  load_module().watch()
  run_timers(120)
  check(writes_to("b2") == 1, "after the restart b2 got " .. writes_to("b2") .. " write(s), want 1")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- The same for a block_created whose listings fail to the end.
cases.recovery_block_poll_exhausted = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  local failing = true
  fake.list_blocks.s1 = function(n)
    if n <= 4 then return { blocks = { term("b1") } } end -- start, 3 s check, first poll, 10 s check
    if failing then return nil, "code=conflict: fake transient failure" end
    return { blocks = { term("b1"), term("b3") } }
  end
  load_module().watch()
  run_timers(9.9)
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b3" })
  run_timers(60)
  check(read_store().server_instance == "old", "server_instance saved although b3 was never listed")
  failing = false
  load_module().watch()
  run_timers(120)
  check(writes_to("b3") == 1, "after the restart b3 got " .. writes_to("b3") .. " write(s), want 1")
end

-- Control: a new session that is closed (its listing says so) is not polled on, and
-- does not hold recovery back.
cases.recovery_new_session_gone = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(1)
  fake.handlers.session_created({}, { session = { session_id = "s3", label = "work" } }) -- not listed: closed
  run_timers(60)
  local n = fake.calls["list_blocks:s3"] or 0
  check(n == 1, "a closed session was listed " .. n .. " times, want 1")
  check(read_store().server_instance == "new", "a closed session kept recovery open")
end

-- Events that arrive while the watcher lists the server at start (here, inside the
-- first listing of a session, which then already shows the new block) are new: the
-- block being in that listing does not mean it was handled. Same server: only the
-- new block is painted, and a known block announced after the start is not.
local function created_during_seed(extra)
  fake.list_blocks.s1 = function(n)
    local s1 = fake.sessions[1]
    if n == 1 then
      table.insert(s1.blocks, term("b2"))
      fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
      if extra then return extra() end
    end
    return { blocks = s1.blocks }
  end
end

cases.queued_in_seed_block = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  created_during_seed()
  load_module().watch()
  run_timers(30)
  check(writes_to("b1") == 0, "the existing b1 was painted")
  check(writes_to("b2") == 1 and last_write_to("b2"):find("\027]11;#101010\007", 1, true),
    "b2, created while the watcher started, got " .. writes_to("b2") .. " write(s), want 1 with the session theme")
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b1" }) -- b1 moved, after the start
  run_timers(60)
  check(writes_to("b1") == 0 and writes_to("b2") == 1, "a known block was painted again")
end

-- The same for a session_created that arrives during the listing of its session.
cases.queued_in_seed_session = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } },
    { session_id = "s2", label = "work", blocks = { term("b3") } } }
  fake.list_blocks.s2 = function(n)
    if n == 1 then fake.handlers.session_created({}, { session = { session_id = "s2", label = "work" } }) end
    return { blocks = fake.sessions[2].blocks }
  end
  load_module().watch()
  run_timers(30)
  check(writes_to("b3") == 1, "b3, in a session created while the watcher started, got " .. writes_to("b3") .. " write(s), want 1")
  check(writes_to("b1") == 0, "the existing b1 was painted")
end

-- Controls in a server restart: the recovery paints the queued block once (not again
-- for its event), and a block an earlier watcher already recovered for this server is
-- not painted at all.
cases.queued_in_seed_recovery = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  created_during_seed()
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 1 and writes_to("b2") == 1, "b1 " .. writes_to("b1") .. ", b2 " .. writes_to("b2") .. " write(s), want 1 each")
  check(read_store().server_instance == "new", "server_instance not saved")
  real.exec({ "rm", "-rf", DIR })
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  write(DIR .. "/recovered", "new\nb2\n")
  fake.writes, fake.calls = {}, {}
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  created_during_seed()
  load_module().watch()
  run_timers(120)
  check(writes_to("b2") == 0, "b2, recovered by an earlier watcher for this server, was painted again")
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
end

-- A start whose first listing fails after the event arrived, and is tried again.
cases.queued_in_seed_retry = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  created_during_seed(function() return nil, "code=conflict: fake transient failure" end)
  load_module().watch()
  run_timers(30)
  check(writes_to("b2") == 1, "b2 got " .. writes_to("b2") .. " write(s) after the start was retried, want 1")
  check(writes_to("b1") == 0, "the existing b1 was painted")
end

-- A start whose store cannot be read: the restart check is given up, and the queued
-- event is still handled.
cases.queued_in_seed_store_failure = function()
  write_legacy({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.fail_open[STORE] = 20
  created_during_seed()
  load_module().watch()
  run_timers(60)
  check(writes_to("b2") == 1, "b2 got " .. writes_to("b2") .. " write(s), want 1")
  check(writes_to("b1") == 0, "the existing b1 was painted")
end

-- A pane entry that exists but cannot be read is not "nothing remembered": the
-- watcher does not fall back to the session's theme, it retries, and the pane's own
-- theme is written once the entry reads.
cases.recovery_unreadable_override = function()
  write_store({ server_instance = "old", sources = sources(), panes = { b1 = "rex:t2" }, session_ids = { s1 = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.fail_open[DIR .. "/panes/b1"] = 2
  load_module().watch()
  run_timers(60)
  for _, w in ipairs(fake.writes) do
    check(not (w.data or ""):find("\027]11;#101010\007", 1, true), "the session's theme was written over b1's own")
  end
  local last = last_write_to("b1")
  check(last and last:find("\027]11;#f0f0f0\007", 1, true), "b1 does not show its own theme")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- An entry that never reads keeps recovery open, and nothing is written meanwhile.
cases.recovery_unreadable_override_persists = function()
  write_store({ server_instance = "old", sources = sources(), panes = { b1 = "rex:t2" }, session_ids = { s1 = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.fail_open[DIR .. "/panes/b1"] = 100000
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 0, "b1 got " .. writes_to("b1") .. " write(s) while its entry could not be read")
  check(read_store().server_instance == "old", "server_instance saved although b1's entry never read")
end

-- A store that cannot be read when the watcher starts (here the legacy file it must
-- import) is tried again for about 5 s before the restart check is given up.
cases.recovery_store_startup_retry = function()
  write_legacy({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.fail_open[STORE] = 1
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- The retry is bounded; when the store never reads, nothing is written, no folder is
-- made, the legacy file is untouched and the marker stays as it was.
cases.recovery_store_startup_bounded = function()
  write_legacy({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  local legacy = read_text(STORE)
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  local budget = 100000
  fake.fail_open[STORE] = budget
  load_module().watch()
  run_timers(60)
  local tries = budget - fake.fail_open[STORE]
  fake.fail_open[STORE] = 0
  check(tries == 20, "the store was tried " .. tries .. " times, want 20")
  check(writes_to("b1") == 0, "b1 was written")
  check(not is_dir(DIR), "a store folder was made")
  check(read_text(STORE) == legacy, "the legacy file was changed")
end

-- The recovered file is removed after the instance is saved; when that removal
-- fails, a later watcher start on the same server finds it (its instance is the saved
-- one, so it is obsolete) and removes it, without painting anything. A file naming
-- another instance is not this watcher's to remove on that path.
cases.stale_progress_after_commit = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  local progress = DIR .. "/recovered"
  fake.fail_remove[progress] = 1
  load_module().watch()
  run_timers(60)
  check(read_store().server_instance == "new", "server_instance not saved")
  check(file_exists(progress), "the injected removal failure did not leave the recovered file")
  load_module().watch() -- same server
  run_timers(120)
  check(not file_exists(progress), "the obsolete recovered file of the saved instance was left")
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  -- Control: a file naming another instance stays on the equal-marker path.
  write(progress, "other\nb9\n")
  load_module().watch()
  run_timers(180)
  check(read_text(progress) == "other\nb9\n", "another instance's recovered file was changed")
  check(writes_to("b1") == 1, "b1 was painted again")
end

-- A block that is gone when recovery looks it up (its session closed) was never
-- themed: it is not recorded as recovered, so when Rex brings it back with the same
-- id (undo) a later watcher start for the same server instance applies it.
cases.recovery_restored_after_gone = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1", other = "rex:t2" } })
  fake.instance = "new"
  local s1 = { session_id = "s1", label = "work", blocks = { term("b1") } }
  fake.sessions = { s1, { session_id = "s2", label = "other", blocks = { term("b2") } } }
  fake.process.b1 = function(n)
    if n == 1 then
      table.remove(fake.sessions, 1) -- s1 closes while its pane is looked up
      return nil, "code=session_not_found: no such session"
    end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  fake.stall.b2 = 1 -- keeps recovery open
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 0 and read_store().server_instance == "old", "first start: b1 written or marker saved")
  table.insert(fake.sessions, 1, s1) -- undo: s1 is back with its ids
  load_module().watch()
  run_timers(120)
  check(writes_to("b1") == 1, "b1, gone during the first start and back since, got " .. writes_to("b1") .. " write(s), want 1")
  check(writes_to("b2") == 1, "b2 got " .. writes_to("b2") .. " write(s), want 1")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- The same within one watcher: a block gone during recovery stays eligible, so its
-- session coming back (session_created, the late checks) themes it, once.
cases.recovery_gone_then_restored = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  local s1 = { session_id = "s1", label = "work", blocks = { term("b1") } }
  fake.sessions = { s1 }
  fake.process.b1 = function(n)
    if n == 1 then
      fake.sessions = {}
      return nil, "code=session_not_found: no such session"
    end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  load_module().watch()
  run_timers(2)
  fake.sessions = { s1 } -- undo
  fake.handlers.session_created({}, { session = { session_id = "s1", label = "work" } })
  run_timers(60)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s) after its session came back, want 1")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- Control: a block recovered once is not painted again when it is announced again
-- with the same id (a moved window sends block_closed, then block_created).
cases.recovery_moved_window_once = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } },
    { session_id = "s2", label = "work", blocks = {} } }
  load_module().watch()
  run_timers(1)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  fake.sessions[1].blocks = {}
  fake.sessions[2].blocks = { term("b1") } -- moved to s2
  fake.handlers.block_created({ session_id = "s2" }, { block_id = "b1" })
  run_timers(60)
  check(writes_to("b1") == 1, "a moved block was painted again: " .. writes_to("b1") .. " write(s)")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- a pane of the first listing whose write times out (its output is
-- stopped) keeps recovery open, so the next watcher start applies it.
cases.recovery_stalled_pane = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.stall.b1 = 1
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 0, "b1 got " .. writes_to("b1") .. " write(s), want 0")
  check(read_store().server_instance == "old", "server_instance saved although b1's write timed out")
  load_module().watch() -- output resumed; the watcher restarts
  run_timers(120)
  check(writes_to("b1") == 1, "after the restart b1 got " .. writes_to("b1") .. " write(s), want 1")
  check(read_store().server_instance == "new", "server_instance not saved after b1 was applied")
end

-- a session name that cannot be read is not "nothing remembered": the
-- lookup is tried again, in restart recovery and for a new pane; a pane with nothing
-- remembered still lets recovery finish.
cases.recovery_label_retry = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } },
    { session_id = "s2", label = "other", blocks = { term("b2") } } } -- b2: nothing remembered
  fake.fail_view.s1 = 1
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  check(writes_to("b2") == 0, "b2, with nothing remembered, was written")
  check(read_store().server_instance == "new", "server_instance not saved after the lookup worked on a retry")
  table.insert(fake.sessions[1].blocks, term("b3"))
  fake.fail_view.s1 = 1
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b3" })
  run_timers(120)
  check(writes_to("b3") == 1, "new pane b3 got " .. writes_to("b3") .. " write(s), want 1")
end

-- a session name that never reads keeps recovery open.
cases.recovery_label_fails = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.fail_view.s1 = 1000
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 0, "b1 was written")
  check((fake.calls["view:s1"] or 0) > 1, "the session name was not looked up again")
  check(read_store().server_instance == "old", "server_instance saved although b1's theme could not be read")
end

-- a remembered theme that cannot be resolved is not "nothing remembered"
-- either: recovery stays open.
cases.recovery_unresolved_theme = function()
  write_store({ server_instance = "old", sources = sources(), panes = { b1 = "rex:gone" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 0, "b1 was written")
  check(read_store().server_instance == "old", "server_instance saved although b1's theme could not be resolved")
end

-- a pane whose session is gone (session_not_found) is gone too: it is
-- not retried and does not hold recovery back.
cases.recovery_session_gone = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.process.b1 = function()
    fake.sessions = {} -- the session is closed: no listing shows it any more
    return nil, "code=session_not_found: no such session"
  end
  load_module().watch()
  run_timers(60)
  local n = fake.calls["process:b1"] or 0
  check(n == 1, "a pane of a closed session was looked up " .. n .. " times, want 1")
  check(read_store().server_instance == "new", "a closed session kept recovery from finishing")
end

-- Only a server call's code field says a pane is gone, never other text: a theme
-- that does not resolve is not a closed pane, even when its name is not_found.
cases.not_found_in_theme_name = function()
  write_store({ server_instance = "old", sources = sources(), panes = { b1 = "ghostty:not_found" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(60)
  check(writes_to("b1") == 0, "b1 was written")
  check(read_store().server_instance == "old", "a theme that does not resolve was taken for a closed pane")
end

-- The same for a server error whose code is another one and whose text mentions
-- not_found: it is retried like any failure, and keeps recovery open.
cases.not_found_in_rpc_text = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.process.b1 = function() return nil, "code=unavailable: upstream returned not_found" end
  load_module().watch()
  run_timers(60)
  local n = fake.calls["process:b1"] or 0
  check(n == 20, "the pane was looked up " .. n .. " times, want 20")
  check(read_store().server_instance == "old", "an unavailable error was taken for a closed pane")
end

-- Which server errors say a pane is closed: only a code in an established place, the
-- known prefix ("code=<code>" alone or before ":") or the CLI's envelope at the end
-- ("(status=<n> code=<code>)"), and only a complete code. Any other text is a
-- failure: retried, and the restart stays open. One case per form (rpc_code_<form>).
local RPC_FORMS = {
  prefix = { "code=session_not_found: no such session", true },
  prefix_alone = { "code=not_found", true },
  envelope = { "no such block (status=404 code=not_found)", true },
  prose = { "upstream diagnostic (expected code=not_found from an earlier request)", false },
  leading = { "rpc failed: code=not_found: no such block", false },
  suffix = { "code=not_found_yet: try again", false },
  wrong_code = { "code=unavailable: upstream returned code=not_found", false },
  envelope_inside = { "(status=404 code=not_found) while reading the block list", false },
}
for form, spec in pairs(RPC_FORMS) do
  cases["rpc_code_" .. form] = function()
    write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
    fake.instance = "new"
    fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
    fake.process.b1 = function() return nil, spec[1] end
    load_module().watch()
    run_timers(60)
    local marker = read_store().server_instance
    if spec[2] then
      check(marker == "new", "\"" .. spec[1] .. "\" was not taken for a closed pane")
    else
      check(marker == "old", "\"" .. spec[1] .. "\" was taken for a closed pane")
      local n = fake.calls["process:b1"] or 0
      check(n == 20, "the pane was looked up " .. n .. " times, want 20")
    end
  end
end

-- the not-found codes are matched as whole words, the same way at every
-- site: a listing that fails with another code ending in not_found (method_not_found)
-- is a failed late check, not a session gone.
cases.recovery_other_not_found = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(1)
  fake.list_blocks.s1 = function() return nil, "code=method_not_found: fake" end -- the late checks
  run_timers(60)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  check(read_store().server_instance == "old", "a method_not_found listing was taken for a session gone")
end

cases.recovery_failed_sweep = function()
  write_store({ server_instance = "old", sources = sources(), sessions = { work = "rex:t1" } })
  fake.instance = "new"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(1)
  fake.fail_session_list = true -- the late checks cannot list the server
  run_timers(60)
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
  check(read_store().server_instance == "old", "server_instance saved although a late check failed")
end

-- a foreground command that exits between the two lookups must not fail the apply.
cases.apply_short_lived_foreground = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  local gone = dead_pid()
  fake.process.b1 = function()
    return { foreground = { pid = tonumber(gone) }, child = { pid = tonumber(pid_for("b1")) } }
  end
  load_module().setup()
  local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  check(ok, "apply failed: " .. tostring(res))
  check(writes_to("b1") == 1, "b1 got " .. writes_to("b1") .. " write(s), want 1")
end

-- a pane whose program has exited has no terminal to wait for; the watcher
-- must not retry it.
cases.apply_program_exited = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().watch()
  run_timers(1)
  table.insert(fake.sessions[1].blocks, term("b2"))
  fake.process.b2 = function() return { exit = { exit_code = 0 } } end
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  run_timers(60)
  local n = fake.calls["process:b2"] or 0
  check(n == 1, "an exited pane was looked up " .. n .. " times, want 1")
end

-- a pane whose output is stopped (Ctrl-S) must not hang the writer.
cases.apply_stopped_tty = function()
  local pid = os.getenv("PT_XOFF_PID")
  check(pid, "PT_XOFF_PID not set")
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.process.b1 = function() return { child = { pid = tonumber(pid) } } end
  load_module().setup()
  local t0 = os.time()
  local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "ghostty:Big" })
  local took = os.time() - t0
  check(not ok, "writing to a stopped pane reported success")
  check(tostring(res):find("not taking output", 1, true), "expected the stalled-pane error, got: " .. tostring(res))
  check(took <= 4, "the write took " .. took .. " s")
  print("  note: stopped pane: " .. tostring(res) .. " (" .. took .. " s)")
end

-- the writer still delivers the sequence to a real terminal.
cases.apply_real_tty = function()
  local pid, capture = os.getenv("PT_READ_PID"), os.getenv("PT_READ_CAPTURE")
  check(pid and capture, "PT_READ_PID or PT_READ_CAPTURE not set")
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  fake.process.b1 = function() return { child = { pid = tonumber(pid) } } end
  load_module().setup()
  local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  check(ok, "apply failed: " .. tostring(res))
  local got = ""
  for _ = 1, 20 do
    local f = real.open(capture, "rb")
    got = f and f:read("*a") or "" if f then f:close() end
    if got:find("\027]11;#101010\007", 1, true) then break end
    real.exec({ "sleep", "0.1" })
  end
  check(got:find("\027]11;#101010\007", 1, true), "the background sequence did not reach the terminal")
  check(got:find("\027]104\007", 1, true), "the palette reset did not reach the terminal")
end

-- the store lives in Rex's configuration folder, never beside the module;
-- the folder is the legacy path with .json replaced by .d (or .d appended).
cases.store_path = function()
  local function with_env(env)
    os.getenv = function(k) if env[k] ~= nil then return env[k] or nil end return real.getenv(k) end
  end
  local beside = MODULE_DIR .. "/pane-themes.d"
  local had_beside = is_dir(beside)
  local tries = {
    { env = { HOME = SCRATCH .. "/home", XDG_CONFIG_HOME = false, REX_PANE_THEME_STORE = false },
      dir = SCRATCH .. "/home/.config/rex/pane-themes.d" },
    { env = { HOME = SCRATCH .. "/home", XDG_CONFIG_HOME = SCRATCH .. "/xdg", REX_PANE_THEME_STORE = false },
      dir = SCRATCH .. "/xdg/rex/pane-themes.d" },
    { env = { HOME = SCRATCH .. "/home", XDG_CONFIG_HOME = "relative/dir", REX_PANE_THEME_STORE = false },
      dir = SCRATCH .. "/home/.config/rex/pane-themes.d" },
    { env = { HOME = SCRATCH .. "/home", REX_PANE_THEME_STORE = SCRATCH .. "/custom.json" },
      dir = SCRATCH .. "/custom.d" },
    { env = { HOME = SCRATCH .. "/home", REX_PANE_THEME_STORE = SCRATCH .. "/plain" },
      dir = SCRATCH .. "/plain.d" },
  }
  local problem
  for i, t in ipairs(tries) do
    write_store({ sources = sources() }, t.dir)
    with_env(t.env)
    fake.actions = {}
    pcall(function()
      load_module().setup()
      return run_action("pane_theme_favorite", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
    end)
    os.getenv = real.getenv
    if not had_beside and is_dir(beside) then
      real.exec({ "rm", "-rf", beside }) -- never leave a store in the module's folder
      problem = problem or ("try " .. i .. " made a store beside the module")
    end
    if not has(read_store(t.dir).favorites, "rex:t1") then problem = problem or ("try " .. i .. ": favorite not in " .. t.dir) end
    real.exec({ "rm", "-rf", t.dir })
  end
  check(not problem, tostring(problem))
end

-- an action called without an args table behaves as with an empty one.
cases.args_nil = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  for _, name in ipairs{ "pane_theme", "session_theme", "pane_theme_favorite", "pane_theme_unfavorite" } do
    local ok_nil, res_nil = run_action(name, { session_id = "s1", block_id = "b1" }, nil)
    local ok_empty, res_empty = run_action(name, { session_id = "s1", block_id = "b1" }, {})
    check(ok_nil == ok_empty and tostring(res_nil) == tostring(res_empty),
      name .. ": no args gave " .. tostring(ok_nil) .. " " .. tostring(res_nil)
      .. ", {} gave " .. tostring(ok_empty) .. " " .. tostring(res_empty))
  end
end

-- changing "sources" takes effect without restarting Rex or the watcher.
cases.cache_follows_sources = function()
  write_store({ sources = sources(THEMES_A) })
  load_module().setup()
  local ok, res = run_action("pane_theme_favorite", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  check(ok, "first favorite failed: " .. tostring(res))
  write(DIR .. "/sources.json", real.encode(sources(THEMES_B)) .. "\n")
  ok, res = run_action("pane_theme_favorite", { session_id = "s1", block_id = "b1" }, { theme = "rex:t3" })
  check(ok, "a theme from the new sources was not found: " .. tostring(res))
end

-- a "sources" entry that is not a path is reported in the
-- action's result (rex.log does nothing there), by every action, not only the one that
-- read the sources first; good sources report nothing.
cases.sources_warning = function()
  write_store({ sources = sources() })
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  local ok, res = run_action("pane_theme_favorite", ctx, { theme = "rex:t1" })
  check(ok and res.added and res.warning == nil, "good sources gave a warning: " .. tostring(ok and tostring(res.warning) or res))
  write(DIR .. "/sources.json", real.encode({ rex_themes = 5, ghostty_themes = GHOSTTY }) .. "\n")
  for i = 1, 2 do -- the second time the theme list comes from the cache
    ok, res = run_action("pane_theme_favorite", ctx, { theme = "ghostty:Big" })
    check(ok and nonempty(res.warning), "run " .. i .. ": no warning about the bad rex_themes entry: " .. tostring(ok and tostring(res.warning) or res))
    picker("pane_theme", ctx)
    check(nonempty(fake.warning), "run " .. i .. ": the picker returned no warning about the bad rex_themes entry")
  end
end

-- sources that are missing or unusable are reported in the result: a
-- configured folder that does not exist, and a themes.json that does not parse.
cases.sources_problems = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  picker("pane_theme", ctx)
  check(fake.warning == nil, "good sources gave a warning: " .. tostring(fake.warning))
  write(DIR .. "/sources.json", real.encode({ rex_themes = SCRATCH .. "/no-such.json", ghostty_themes = GHOSTTY }) .. "\n")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a configured themes.json that does not exist was not reported")
  write(SCRATCH .. "/themes-bad.json", "not json")
  write(DIR .. "/sources.json", real.encode({ rex_themes = SCRATCH .. "/themes-bad.json", ghostty_themes = GHOSTTY }) .. "\n")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a themes.json that does not parse was not reported")
  write(DIR .. "/sources.json", real.encode({ rex_themes = THEMES_A, ghostty_themes = SCRATCH .. "/no-such-dir" }) .. "\n")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a configured Ghostty folder that does not exist was not reported")
  -- A failure the source explains carries the problem: the error names the folder.
  local ok, res = run_action("pane_theme", ctx, { theme = "ghostty:No Such Theme" })
  check(not ok and tostring(res):find(SCRATCH .. "/no-such-dir", 1, true), "the failure does not name the missing folder: " .. tostring(res))
  write(DIR .. "/sources.json", "not json\n")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a sources.json that does not parse was not reported")
end

-- what is wrong in the store reaches the result: an empty entry file (each
-- time it is read), a favorite with no valid time, a favorite or a current theme whose
-- theme is gone, and a store that cannot be used at all.
cases.store_warnings = function()
  write_store({ sources = sources(), favorites = { "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  picker("pane_theme", ctx)
  check(fake.warning == nil, "a clean store gave a warning: " .. tostring(fake.warning))
  write(DIR .. "/panes/b1", "")
  for i = 1, 2 do
    picker("pane_theme", ctx)
    check(nonempty(fake.warning), "run " .. i .. ": an empty entry was not reported")
  end
  os.remove(DIR .. "/panes/b1")
  write(DIR .. "/panes/b1", "rex:gone\n")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a current theme that is gone was not reported")
  os.remove(DIR .. "/panes/b1")
  write(DIR .. "/favorites/" .. enc("rex:t1"), "soon\n")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a favorite with no valid time was not reported")
  write(DIR .. "/favorites/" .. enc("rex:t1"), "1000000\n")
  write(DIR .. "/favorites/" .. enc("rex:gone"), "1000001\n")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a favorite whose theme is gone was not reported")
  os.remove(DIR .. "/favorites/" .. enc("rex:gone"))
  picker("pane_theme", ctx)
  check(fake.warning == nil, "a repaired store still gave a warning: " .. tostring(fake.warning))
  -- A store that cannot be used (a legacy file that does not parse): the picker says so.
  real.exec({ "rm", "-rf", DIR })
  write_legacy("{\"panes\": {not json")
  load_module().setup()
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "a store that cannot be used was not reported by the picker")
end

-- a picker that fails (not a cancel) is reported in the result; a cancel
-- is not.
cases.pick_failure = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  for _, name in ipairs{ "pane_theme", "session_theme" } do
    fake.pick_why = "cancelled"
    local ok, res = run_action(name, ctx, {})
    check(ok and res == nil, name .. ": a cancel returned " .. tostring(ok and res or res))
    fake.pick_why = "no client to show the picker"
    ok, res = run_action(name, ctx, {})
    check(ok and type(res) == "table" and nonempty(res.warning), name .. ": a failed picker was not reported")
  end
  write_store({ favorites = { "rex:t1" } })
  fake.pick_why = "cancelled"
  local ok, res = run_action("pane_theme_unfavorite", ctx, {})
  check(ok and res == nil, "a cancel returned something")
  fake.pick_why = "no client to show the picker"
  ok, res = run_action("pane_theme_unfavorite", ctx, {})
  check(ok and type(res) == "table" and nonempty(res.warning), "a failed picker was not reported")
end


-- an action on a session of another server (ctx.server set) is handed to
-- the same-named action there, with the session id, the block id and the args, and
-- does no local work first.
cases.remote_handoff = function()
  local sent, labels, reply = {}, {}, { handed = true }
  rex.server = function(label)
    labels[#labels + 1] = label
    return { call = function(method, params) sent[#sent + 1] = { method = method, params = params } return reply end }
  end
  load_module().setup()
  local function nothing_local(what)
    check(next(fake.calls) == nil and #fake.writes == 0 and #fake.execs == 0 and fake.picked == nil,
      what .. " did local work")
    check(not is_dir(DIR) and not file_exists(STORE), what .. " touched the store")
  end
  local names = { "pane_theme", "session_theme", "pane_theme_favorite", "pane_theme_unfavorite", "pane_theme_watch_restart" }
  for _, name in ipairs(names) do
    sent, labels = {}, {}
    local ctx = { server = "mac2", origin = "palette", session_id = "s1", block_id = "b1" }
    local ok, res = run_action(name, ctx, { theme = "rex:t1" })
    check(ok and res == reply, name .. " did not return the remote result: " .. tostring(res))
    check(#sent == 1 and sent[1].method == "client.action", name .. " made " .. #sent .. " call(s), want one client.action")
    local p = sent[1].params
    check(p.action == name and p.session_id == "s1" and p.block_id == "b1" and p.origin == "palette"
      and type(p.args) == "table" and p.args.theme == "rex:t1", name .. " sent the wrong payload")
    check(#labels == 1 and labels[1] == "mac2", name .. " asked for the wrong server: " .. tostring(labels[1]))
    nothing_local(name)
  end
  -- No args: none sent. The origin is key or palette, else api. A server given as a table.
  local function send(ctx, args)
    sent, labels = {}, {}
    local ok, res = run_action("pane_theme", ctx, args)
    check(ok and #sent == 1, "the hand-off failed: " .. tostring(res))
    return sent[1].params
  end
  check(send({ server = "mac2", session_id = "s1", block_id = "b1" }, nil).args == nil, "args were sent when there were none")
  check(send({ server = "mac2", session_id = "s1", block_id = "b1" }, {}).args == nil, "empty args were sent")
  check(send({ server = "mac2", origin = "key" }, {}).origin == "key", "the key origin was not kept")
  check(send({ server = "mac2", origin = "other" }, {}).origin == "api", "an unknown origin was not api")
  check(send({ server = "mac2" }, {}).origin == "api", "no origin was not api")
  send({ server = { label = "mac3" } }, {})
  check(labels[1] == "mac3", "a server table was not named by its label: " .. tostring(labels[1]))
  nothing_local("the hand-off")
end

-- a hand-off that fails becomes an error that names the server; nothing is
-- done locally.
cases.remote_handoff_fails = function()
  load_module().setup()
  local ctx = { server = "mac2", session_id = "s1", block_id = "b1" }
  local function fails(label, setup)
    setup()
    local ok, res = run_action("pane_theme", ctx, { theme = "rex:t1" })
    check(not ok, label .. ": the action reported success")
    check(tostring(res):find("mac2", 1, true) and tostring(res):find("could not hand", 1, true),
      label .. ": the error does not name the server: " .. tostring(res))
    return tostring(res)
  end
  check(fails("the server answers with an error", function()
    rex.server = function() return { call = function() return nil, "connection refused" end } end
  end):find("connection refused", 1, true), "the server's reason was dropped")
  check(fails("the call raises", function()
    rex.server = function() return { call = function() error("boom", 0) end } end
  end):find("boom", 1, true), "the call's error was dropped")
  fails("the server is unknown", function() rex.server = function() return nil end end)
  check(fails("looking the server up raises", function()
    rex.server = function() error("no such server", 0) end
  end):find("no such server", 1, true), "the lookup's error was dropped")
  check(next(fake.calls) == nil and #fake.writes == 0 and not is_dir(DIR), "a failed hand-off did local work")
end

-- Restart Auto-Apply kicks the watcher's launchd job, and only that.
cases.watch_restart = function()
  load_module().setup()
  local uid = { ok = true, code = 0, stdout = "501\n", stderr = "" }
  local kick = { ok = true, code = 0, stdout = "", stderr = "" }
  fake.exec_handler = function(argv)
    if argv[1] == "id" then return uid end
    return kick
  end
  local target = "gui/501/local.rex.pane-theme-watch"
  local ok, res = run_action("pane_theme_watch_restart", {}, {})
  check(ok and res.restarted == target, "the result does not name the job: " .. tostring(ok and res.restarted or res))
  local k = fake.execs[#fake.execs]
  check(#fake.execs == 2 and fake.execs[1][1] == "id" and fake.execs[1][2] == "-u" and #fake.execs[1] == 2,
    "the user id was not looked up with id -u")
  check(#k == 4 and k[1] == "launchctl" and k[2] == "kickstart" and k[3] == "-k" and k[4] == target,
    "launchctl was run as: " .. table.concat(k, " "))
  -- A launchctl that fails: the error names the job and says how to install it.
  kick = { ok = false, code = 113, stdout = "", stderr = "Could not find service\n" }
  ok, res = run_action("pane_theme_watch_restart", {}, {})
  check(not ok and tostring(res):find(target, 1, true) and tostring(res):find("bootstrap", 1, true)
    and tostring(res):find("Could not find service", 1, true), "a failed kickstart: " .. tostring(res))
  -- launchctl that cannot run, and a user id that cannot be found.
  fake.exec_handler = function(argv)
    if argv[1] == "id" then return uid end
    return nil, "no such file"
  end
  ok, res = run_action("pane_theme_watch_restart", {}, {})
  check(not ok and tostring(res):find("cannot run launchctl", 1, true), "launchctl that cannot run: " .. tostring(res))
  fake.exec_handler = function(argv) return { ok = false, code = 1, stdout = "", stderr = "id failed" } end
  fake.execs = {}
  ok, res = run_action("pane_theme_watch_restart", {}, {})
  check(not ok and tostring(res):find("cannot find the user id", 1, true), "an id that fails: " .. tostring(res))
  check(#fake.execs == 1, "launchctl ran although the user id was not found")

  -- The installer supplies {}, and setup previously ignored non-table arguments.
  fake.exec_handler = function(argv) return argv[1] == "id" and uid or { ok = true, code = 0, stdout = "", stderr = "" } end
  for _, opts in ipairs{ {}, "freebsd", true, 1, function() end } do
    fake.execs = {}
    load_module().setup(opts)
    ok, res = run_action("pane_theme_watch_restart", {}, {})
    check(ok and res.restarted == target and #fake.execs == 2 and fake.execs[2][1] == "launchctl",
      "setup with " .. type(opts) .. " did not preserve the Mac restart: " .. tostring(res))
  end
end

local function try_freebsd_restart(result, launch_err)
  fake.exec_handler = function() return result, launch_err end
  load_module().setup{ watcher = "freebsd" }
  local ok, res = run_action("pane_theme_watch_restart", {}, {})
  local k = fake.execs[1]
  check(#fake.execs == 1 and #k == 3 and k[1] == "/usr/sbin/service" and k[2] == "rex_pane_theme" and k[3] == "restart",
    "expected only /usr/sbin/service rex_pane_theme restart; first command: " .. (k and table.concat(k, " ") or "none"))
  return ok, res
end

cases.watch_restart_freebsd = function()
  local ok, res = try_freebsd_restart({ ok = true, code = 0, stdout = "", stderr = "" })
  check(ok and res.restarted == "rex_pane_theme", "the result did not name the service: " .. tostring(res))
end

cases.watch_restart_freebsd_launch_failure = function()
  local ok, res = try_freebsd_restart(nil, "no such file")
  check(not ok and tostring(res):find("/usr/sbin/service", 1, true) and tostring(res):find("no such file", 1, true),
    "the launch error did not name the command and reason: " .. tostring(res))
end

cases.watch_restart_freebsd_exit_failure = function()
  local ok, res = try_freebsd_restart({ ok = false, code = 7, stdout = "", stderr = "permission denied\n" })
  check(not ok and tostring(res):find("rex_pane_theme", 1, true) and tostring(res):find("exit 7", 1, true)
    and tostring(res):find("permission denied", 1, true), "the failure did not report the service, exit status and reason: " .. tostring(res))
end

cases.watch_restart_freebsd_forward = function()
  local reply, sent = { restarted = "remote-watcher" }, 0
  rex.server = function(label)
    check(label == "remote", "wrong restart destination: " .. tostring(label))
    return { call = function(method, params)
      check(#fake.execs == 0, "a local command ran before forwarding")
      sent = sent + 1
      check(method == "client.action" and params.action == "pane_theme_watch_restart" and params.origin == "palette"
        and params.session_id == "s1" and params.block_id == "b1" and params.args == nil, "wrong restart hand-off payload")
      return reply
    end }
  end
  fake.exec_handler = function() fail("a remote restart tried to run a local command") end
  load_module().setup{ watcher = "freebsd" }
  local ok, res = run_action("pane_theme_watch_restart", { server = "remote", origin = "palette", session_id = "s1", block_id = "b1" }, {})
  check(ok and res == reply and sent == 1 and #fake.execs == 0, "restart was not only forwarded: " .. tostring(res))
end

-- Store (0.10.0) ------------------------------------------------------------------

-- Keys are file names: every byte outside [a-z0-9_-] is %XX, and an encoded key
-- longer than 240 bytes is refused with nothing written.
cases.key_encoding = function()
  write_store({ sources = sources() })
  local odd = { "a:b c", "50%", ".hidden", "x.y", "\195\169t\195\169", "Up" }
  for _, n in ipairs(odd) do write(GHOSTTY .. "/" .. n, "background = #010203\n") end
  fake.sessions = { { session_id = "s1", label = "work", blocks = {} } }
  load_module().setup()
  local want = {
    ["ghostty:a:b c"] = "ghostty%3Aa%3Ab%20c", ["ghostty:50%"] = "ghostty%3A50%25",
    ["ghostty:.hidden"] = "ghostty%3A%2Ehidden", ["ghostty:x.y"] = "ghostty%3Ax%2Ey",
    ["ghostty:\195\169t\195\169"] = "ghostty%3A%C3%A9t%C3%A9", ["ghostty:Up"] = "ghostty%3A%55p",
  }
  for _, n in ipairs(odd) do
    local id = "ghostty:" .. n
    local ok, res = run_action("pane_theme_favorite", { session_id = "s1", block_id = "b1" }, { theme = id })
    check(ok and res.added, "favorite " .. id .. " not added: " .. tostring(ok and res.added or res))
    check(file_exists(DIR .. "/favorites/" .. want[id]), "no file favorites/" .. want[id])
  end
  local listed = {}
  for _, it in ipairs(picker("pane_theme_unfavorite", { session_id = "s1", block_id = "b1" })) do listed[it.id] = true end
  for id in pairs(want) do check(listed[id], "favorite " .. id .. " did not come back from its file name") end
  -- Block ids as keys, read back through the picker's Current marker.
  check(enc(".") == "%2E" and enc("..") == "%2E%2E", "the harness encoder is wrong")
  for _, b in ipairs{ "blk:1/2 3", ".b", ".", "..", "%", ("b"):rep(240), ("%"):rep(80) } do
    fake.sessions[1].blocks = { term(b) }
    local ok, res = run_action("pane_theme", { session_id = "s1", block_id = b }, { theme = "rex:t1" })
    check(ok and res.remembered == b and not res.note, "pane " .. b:sub(1, 20) .. " not remembered: "
      .. tostring(ok and res.note or res))
    check(file_exists(DIR .. "/panes/" .. enc(b)), "no file for pane " .. b:sub(1, 20))
    local items = picker("pane_theme", { session_id = "s1", block_id = b })
    check(items[1] and items[1].id == "rex:t1" and items[1].subtitle == "Current · pane",
      "pane " .. b:sub(1, 20) .. " did not read back")
  end
  for _, b in ipairs{ ("b"):rep(241), ("%"):rep(81), ("B"):rep(81) } do
    fake.sessions[1].blocks = { term(b) }
    local ok, res = run_action("pane_theme", { session_id = "s1", block_id = b }, { theme = "rex:t1" })
    check(ok and res.note and res.note:find("more than 240", 1, true),
      "a " .. #enc(b) .. "-byte key was not refused: " .. tostring(ok and (res.note or "no note") or res))
    check(not file_exists(DIR .. "/panes/" .. enc(b)), "a refused key was written")
  end
  check(#ls(DIR .. "/.tmp") == 0, "temp files left in .tmp")
end

-- Each kind of entry: set, read, forget, forget again (a missing entry is fine).
cases.entry_kinds = function()
  write_store({ sources = sources(), favorites = { "ghostty:Big" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b2") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  local ok, res = run_action("pane_theme", ctx, { theme = "rex:t1" })
  check(ok and res.remembered == "b1", "pane not remembered: " .. tostring(ok and res.note or res))
  check(read_store().panes.b1 == "rex:t1", "panes/b1 does not hold rex:t1")
  check(read_text(DIR .. "/panes/b1") == "rex:t1\n", "an entry file is not the value on one line")
  check(picker("pane_theme", ctx)[1].subtitle == "Current · pane", "the pane entry was not read")
  for _ = 1, 2 do
    ok, res = run_action("pane_theme", ctx, { theme = "default" })
    check(ok and res.forgotten == "b1" and not res.note, "pane not forgotten: " .. tostring(ok and res.note or res))
    check(not file_exists(DIR .. "/panes/b1"), "panes/b1 still there")
  end
  -- Session: id and label; its blocks' entries are forgotten.
  run_action("pane_theme", { session_id = "s1", block_id = "b2" }, { theme = "rex:t1" })
  ok, res = run_action("session_theme", ctx, { theme = "rex:t2" })
  check(ok and res.remembered == "work" and not res.note, "session not remembered: " .. tostring(ok and res.note or res))
  local d = read_store()
  check(d.session_ids and d.session_ids.s1 == "rex:t2", "session-ids/s1 does not hold rex:t2")
  check(d.sessions and d.sessions.work == "rex:t2", "sessions/work does not hold rex:t2")
  check(not (d.panes and d.panes.b2), "the session's block entry was not forgotten")
  check(picker("session_theme", ctx)[1].subtitle == "Current · session", "the session id entry was not read")
  os.remove(DIR .. "/session-ids/s1")
  check(picker("session_theme", ctx)[1].subtitle == "Current · session name", "the session name entry was not read")
  for _ = 1, 2 do
    ok, res = run_action("session_theme", ctx, { theme = "default" })
    check(ok and res.forgotten == "work" and not res.note, "session not forgotten: " .. tostring(ok and res.note or res))
    d = read_store()
    check(not (d.sessions and d.sessions.work) and not (d.session_ids and d.session_ids.s1), "session entries still there")
  end
  -- Favorites: newest first; adding one again keeps its place; removing, twice.
  for _, id in ipairs{ "rex:t1", "rex:t2", "rex:t1" } do
    ok, res = run_action("pane_theme_favorite", ctx, { theme = id })
    check(ok, "favorite " .. id .. " failed: " .. tostring(res))
  end
  check(ids_of(picker("pane_theme_unfavorite", ctx)) == "rex:t2 rex:t1 ghostty:Big",
    "favorites order: " .. ids_of(picker("pane_theme_unfavorite", ctx)))
  check(table.concat(read_store().favorites, " ") == "rex:t2 rex:t1 ghostty:Big", "stored favorite times out of order")
  ok = run_action("pane_theme_unfavorite", ctx, { theme = "rex:t1" })
  check(ok and not file_exists(DIR .. "/favorites/rex%3At1"), "favorite not removed")
  ok, res = run_action("pane_theme_unfavorite", ctx, { theme = "rex:t1" })
  check(not ok and tostring(res):find("not in the favorites", 1, true), "removing a missing favorite: " .. tostring(res))
  -- An empty entry file counts as absent, and the action's result says so.
  write(DIR .. "/panes/b2", "")
  for i = 1, 2 do
    picker("pane_theme", { session_id = "s1", block_id = "b2" })
    check(nonempty(fake.warning), "read " .. i .. ": an empty entry was not reported")
  end
end

-- The watcher's log has the empty entry once: it logs there, and each condition once.
cases.empty_entry_logged_once = function()
  write_store({ server_instance = "inst-1", sources = sources(), panes = { b1 = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b0") } } }
  write(DIR .. "/panes/b1", "")
  local m = load_module()
  m.watch()
  run_timers(1)
  table.insert(fake.sessions[1].blocks, term("b1"))
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b1" })
  run_timers(60)
  check(count_logged(DIR .. "/panes/b1") == 1, "an empty entry was logged " .. count_logged(DIR .. "/panes/b1") .. " times, want 1")
end

-- Precedence for a pane: its own entry, then its session's id, then its label. The
-- picker and the watcher both follow it.
cases.precedence = function()
  write_store({ server_instance = "inst-1", sources = sources(),
    panes = { b1 = "rex:t1", new1 = "rex:t1" }, session_ids = { s1 = "rex:t2" }, sessions = { work = "ghostty:Big" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b0") } } }
  local m = load_module()
  m.setup()
  m.watch()
  run_timers(1)
  local ctx = { session_id = "s1", block_id = "b1" }
  local steps = {
    { "rex:t1", "Current · pane", "\027]11;#101010\007" },
    { "rex:t2", "Current · session", "\027]11;#f0f0f0\007" },
    { "ghostty:Big", "Current · session name", "\027]11;#000000\007" },
  }
  for i, st in ipairs(steps) do
    local items = picker("pane_theme", ctx)
    check(items[1] and items[1].id == st[1] and items[1].subtitle == st[2],
      "step " .. i .. ": picker current " .. tostring(items[1] and items[1].id))
    local b = "new" .. i -- new1 has its own entry; new2's is empty (absent)
    table.insert(fake.sessions[1].blocks, term(b))
    fake.handlers.block_created({ session_id = "s1" }, { block_id = b })
    run_timers(fake.now + 5)
    local w = fake.writes[#fake.writes]
    check(w and w.data and w.data:find(st[3], 1, true), "step " .. i .. ": the watcher applied another theme to " .. b)
    if i == 1 then
      os.remove(DIR .. "/panes/b1")
      write(DIR .. "/panes/new2", "")
    elseif i == 2 then
      os.remove(DIR .. "/session-ids/s1")
    end
  end
end

-- Migration: the legacy file with every key becomes the folder; the legacy file stays
-- where it is, byte for byte, and the folder holds legacy-imported.json, an exact
-- copy; favorites keep their order.
cases.migrate_all_keys = function()
  write_legacy({ server_instance = "inst-9", sources = sources(),
    panes = { ["b:1"] = "rex:t1" }, session_ids = { s1 = "rex:t2" }, sessions = { ["my work"] = "rex:t1" },
    favorites = { "rex:t2", "ghostty:Big", "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "my work", blocks = { term("b:1") } } }
  local legacy = read_text(STORE)
  load_module().setup()
  local items = picker("pane_theme", { session_id = "s1", block_id = "b:1" })
  check(is_dir(DIR), "no store folder after the first access")
  check(read_text(STORE) == legacy, "the legacy file was moved or changed")
  check(read_text(DIR .. "/legacy-imported.json") == legacy, "no exact copy at legacy-imported.json")
  check(#siblings(STORE .. ".") == 0, "something was made beside the legacy file")
  check(fake.warning == nil, "an unchanged legacy file was warned about: " .. tostring(fake.warning))
  check(#siblings(DIR .. ".migrating-") == 0, "a migrating folder was left")
  local d = read_store()
  check(d.panes and d.panes["b:1"] == "rex:t1", "panes not moved")
  check(d.session_ids and d.session_ids.s1 == "rex:t2", "session_ids not moved")
  check(d.sessions and d.sessions["my work"] == "rex:t1", "sessions not moved")
  check(d.server_instance == "inst-9", "server_instance not moved")
  check(type(d.sources) == "table" and d.sources.rex_themes == THEMES_A, "sources not moved")
  check(table.concat(d.favorites, " ") == "rex:t2 ghostty:Big rex:t1", "favorites order: " .. table.concat(d.favorites, " "))
  check(items[1].id == "rex:t1" and items[1].subtitle == "Current · pane", "the picker did not read the moved pane")
  check(ids_of(picker("pane_theme_unfavorite", {})) == "rex:t2 ghostty:Big rex:t1", "the module lists favorites out of order")
  local ok = run_action("pane_theme_favorite", {}, { theme = "rex:t1" })
  check(ok and ids_of(picker("pane_theme_unfavorite", {})) == "rex:t2 ghostty:Big rex:t1", "re-adding a moved favorite moved it")
end

-- An unparsable legacy file: corrupt copy, error, no folder, the file left in place.
cases.migrate_corrupt = function()
  local bad = "{\"panes\": {not json"
  write_legacy(bad)
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  local ok, res = run_action("pane_theme", ctx, { theme = "default" }) -- resolves without the store
  check(ok and res.note and res.note:find("a copy was saved to", 1, true), "no corrupt-copy error: " .. tostring(ok and res.note or res))
  ok, res = run_action("pane_theme_favorite", ctx, {})
  check(not ok and tostring(res):find("not a valid pane-themes file", 1, true), "favorites ignored the bad file: " .. tostring(res))
  check(not is_dir(DIR), "a store folder was made from an unparsable file")
  check(#siblings(DIR) == 0, "something named like the store folder was made")
  check(read_text(STORE) == bad, "the legacy file was changed")
  local copies = siblings(STORE .. ".corrupt-")
  check(#copies == 1 and read_text(copies[1]) == bad, "want one exact corrupt copy, got " .. #copies)
end

-- No legacy file: reading makes nothing; the first write makes the folder.
cases.migrate_none = function()
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  local m = load_module()
  m.setup()
  picker("pane_theme", { session_id = "s1", block_id = "b1" })
  local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "default" })
  check(ok and not res.note, "forgetting with no store failed: " .. tostring(ok and res.note or res))
  check(not is_dir(DIR), "a read or a forget made the store folder")
  m.watch() -- saves the server instance: the first write
  run_timers(60)
  check(read_store().server_instance == "inst-1", "the first write did not make the folder")
  check(not file_exists(DIR .. "/legacy-imported.json"), "a legacy copy appeared with no legacy file")
end

-- Two migrations racing: another process's folder appears before this one's rename.
-- One folder is left (the other's), and this process's migrating folder is removed.
cases.migrate_race = function()
  write_legacy({ sources = sources(), panes = { b1 = "rex:t1" } })
  local legacy = read_text(STORE)
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b9") } } }
  local mine
  hooks.on_rename = function(from, to)
    if to ~= DIR then return true end
    mine = from
    write_store({ sources = sources(), panes = { b9 = "rex:t2" } }) -- the winner
    write(DIR .. "/legacy-imported.json", legacy)
    return false
  end
  load_module().setup()
  local items = picker("pane_theme", { session_id = "s1", block_id = "b9" })
  check(mine and mine:find(".migrating-", 1, true), "the module never renamed a migrating folder onto the store")
  check(not is_dir(mine), "the losing migrating folder was not removed: " .. tostring(mine))
  check(#siblings(DIR .. ".migrating-") == 0, "a migrating folder was left")
  check(items[1] and items[1].id == "rex:t2", "the winner's folder is not the one in use")
  check(read_store().panes.b9 == "rex:t2" and not read_store().panes.b1, "the winner's folder was changed")
  check(read_text(STORE) == legacy, "the legacy file was touched")
  check(#siblings(STORE .. ".") == 0, "something was made beside the legacy file")
  check(fake.warning == nil, "the loser warned about an unchanged legacy file: " .. tostring(fake.warning))
end

-- A legacy file whose bytes differ from the imported copy (an older pane-theme wrote
-- it after the move) is never read: each process warns once, the migrator included;
-- an identical one is not warned about.
cases.legacy_changed = function()
  write_legacy({ sources = sources(), panes = { b1 = "rex:t1" } })
  local legacy = read_text(STORE)
  local changed = real.encode({ sources = sources(), panes = { b1 = "rex:t2" } }) .. "\n"
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  -- Process 1 migrates; an old writer changes the file before the folder is published.
  hooks.on_rename = function(_, to)
    if to ~= DIR then return true end
    write(STORE, changed)
    return false
  end
  load_module().setup()
  for i = 1, 2 do
    local items = picker("pane_theme", { session_id = "s1", block_id = "b1" })
    check(items[1] and items[1].id == "rex:t1", "the changed legacy file was read")
    check(nonempty(fake.warning) == (i == 1), "the migrator's use " .. i .. (i == 1 and " did not warn" or " warned again"))
  end
  check(read_text(DIR .. "/legacy-imported.json") == legacy, "the copy is not what was imported")
  -- Process 2: warns once too, and never reads it.
  load_module().setup()
  for i = 1, 2 do
    local items = picker("pane_theme", { session_id = "s1", block_id = "b1" })
    check(items[1].id == "rex:t1", "the changed legacy file was read")
    check(nonempty(fake.warning) == (i == 1), "process 2's use " .. i .. (i == 1 and " did not warn" or " warned again"))
  end
  local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "ghostty:Big" })
  check(ok and res.warning == nil, "process 2 warned again after its first use")
  check(read_text(STORE) == changed, "the legacy file was changed by the module")
  -- Process 3: the file is back to what was imported; no warning.
  write(STORE, legacy)
  load_module().setup()
  picker("pane_theme", { session_id = "s1", block_id = "b1" })
  check(fake.warning == nil, "an unchanged legacy file was warned about: " .. tostring(fake.warning))
end

-- A migration killed before its folder rename leaves no folder (and the legacy file
-- as it was); the next process migrates.
cases.migrate_killed = function()
  write_legacy({ sources = sources(), panes = { b1 = "rex:t1" } })
  local legacy = read_text(STORE)
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  hooks.on_rename = function(_, to)
    if to ~= DIR then return true end
    error("killed", 0)
  end
  load_module().setup()
  local ok = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, {})
  check(not ok, "the simulated kill did not stop the action")
  check(not is_dir(DIR), "a folder was published by a killed migration")
  check(read_text(STORE) == legacy, "the legacy file was touched")
  load_module().setup()
  local items = picker("pane_theme", { session_id = "s1", block_id = "b1" })
  check(is_dir(DIR) and items[1] and items[1].id == "rex:t1", "the next process did not migrate")
end

-- Keys that differ only in case are separate entries (macOS file systems ignore case).
cases.case_distinct = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "Work", blocks = { term("b1") } },
    { session_id = "s2", label = "work", blocks = { term("b2") } } }
  load_module().setup()
  run_action("session_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  run_action("session_theme", { session_id = "s2", block_id = "b2" }, { theme = "rex:t2" })
  os.remove(DIR .. "/session-ids/s1")
  os.remove(DIR .. "/session-ids/s2")
  local d = read_store()
  check(d.sessions and d.sessions.Work == "rex:t1" and d.sessions.work == "rex:t2", "Work and work share an entry")
  check(picker("session_theme", { session_id = "s1" })[1].id == "rex:t1", "Work reads work's theme")
  run_action("session_theme", { session_id = "s2", block_id = "b2" }, { theme = "default" })
  check(read_store().sessions.Work == "rex:t1", "forgetting work forgot Work")
  -- Two theme ids that differ only in case (Rex ids; one folder cannot hold Ghostty
  -- files named so on this file system).
  local themes = SCRATCH .. "/themes-case.json"
  write(themes, real.encode({ { id = "Aa", name = "Aa", source = { background = "#111111" } },
    { id = "aa", name = "aa", source = { background = "#222222" } } }))
  write(DIR .. "/sources.json", real.encode(sources(themes)) .. "\n")
  for _, id in ipairs{ "rex:Aa", "rex:aa" } do
    local fok, fres = run_action("pane_theme_favorite", {}, { theme = id })
    check(fok and fres.added, "favorite " .. id .. " not added: " .. tostring(fok and fres.added or fres))
  end
  check(#read_store().favorites == 2, "favorites rex:Aa and rex:aa collapsed")
end

-- A label too long to store: Session: Set Theme still saves the session id and forgets
-- the panes, skipping only the label; a migration imports the rest and logs the skip.
cases.long_label = function()
  local long = ("\195\169"):rep(50) -- 100 bytes, 300 encoded
  write_store({ sources = sources(), panes = { b1 = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = long, blocks = { term("b1") } } }
  load_module().setup()
  local ok, res = run_action("session_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t2" })
  check(ok and not res.note, "the session theme was not remembered: " .. tostring(ok and res.note or res))
  check(res.remembered == "s1", "the result names the label although it was not saved: " .. tostring(res.remembered))
  check(type(res.warning) == "string" and res.warning:find("too long", 1, true) and res.warning:find(long, 1, true)
    and res.warning:find("reopened", 1, true), "the result does not tell the user the label was skipped: " .. tostring(res.warning))
  local d = read_store()
  check(d.session_ids and d.session_ids.s1 == "rex:t2", "the session id was not saved")
  check(not (d.panes and d.panes.b1), "the pane entry was not forgotten")
  check(not d.sessions, "a label entry was written")
  -- Migration of the same label: the entry is skipped, and the first action says so.
  real.exec({ "rm", "-rf", DIR })
  write_legacy({ sources = sources(), sessions = { [long] = "rex:t1", work = "rex:t2" } })
  local legacy = read_text(STORE)
  load_module().setup()
  picker("pane_theme", { session_id = "s1", block_id = "b1" })
  d = read_store()
  check(d.sessions and d.sessions.work == "rex:t2", "the storable label was not imported")
  check(nonempty(fake.warning) and fake.warning:find("session name", 1, true), "the skipped label was not reported by kind: " .. tostring(fake.warning))
  check(read_text(STORE) == legacy, "the legacy file (the only copy of the skipped label) was changed")
end

-- a session name that cannot be read is not "no name": Session: Set
-- Theme says it remembered (or forgot) the theme by the session id only, and the
-- picker says it cannot show a theme remembered by the name.
cases.session_label_unread = function()
  write_store({ sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  local ok, res = run_action("session_theme", ctx, { theme = "rex:t2" })
  check(ok and res.remembered == "work" and res.warning == nil, "a readable name gave: " .. tostring(ok and res.warning or res))
  fake.fail_view.s1 = 1000
  ok, res = run_action("session_theme", ctx, { theme = "rex:t2" })
  check(ok and res.remembered == "s1", "the result does not say it was remembered by the id: " .. tostring(ok and res.remembered or res))
  check(nonempty(res.warning), "Session: Set Theme did not warn that the name was not read")
  check(read_store().session_ids.s1 == "rex:t2", "the session id was not saved")
  write_store({ sessions = { work = "rex:t1" } })
  ok, res = run_action("session_theme", ctx, { theme = "default" })
  check(ok and res.forgotten == "s1" and nonempty(res.warning), "forgetting with an unread name did not warn: " .. tostring(ok and res.warning or res))
  check(read_store().sessions.work == "rex:t1", "the name's entry was forgotten without the name")
  picker("pane_theme", ctx)
  check(nonempty(fake.warning), "the picker did not warn that the name was not read")
  fake.fail_view.s1 = 0
  picker("pane_theme", ctx)
  check(fake.warning == nil, "a readable name still warned: " .. tostring(fake.warning))
end

-- what an action must report goes to its own result, also when
-- another action runs while it waits for the server. A waits in a server call; B runs to
-- completion meanwhile and finds a problem of its own; A resumes and finds one of its own.
cases.notices_interleaved = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } },
    { session_id = "s2", label = "other", blocks = { term("b2") } } }
  load_module().setup()
  fake.fail_view.s1 = 1000 -- A will find that its session's name cannot be read
  write(DIR .. "/panes/b2", "") -- B will find an empty entry
  fake.yield_next = true
  local a = start_action("session_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t2" })
  check(not a.done, "A did not wait in the server call")
  local b = start_action("pane_theme", { session_id = "s2", block_id = "b2" }, {})
  check(b.done and b.ok, "B did not run to completion: " .. tostring(b.res))
  a.step()
  check(a.done and a.ok, "A failed: " .. tostring(a.res))
  local wa, wb = type(a.res) == "table" and a.res.warning, type(b.res) == "table" and b.res.warning
  check(nonempty(wa), "A's result has no warning for what it found")
  check(nonempty(wb), "B's result has no warning for what it found")
  check(wa:find("fake view failure", 1, true), "A's warning is not about its own problem: " .. wa)
  check(not wa:find(DIR .. "/panes/b2", 1, true), "A's warning carries B's problem: " .. wa)
  check(wb:find(DIR .. "/panes/b2", 1, true), "B's warning is not about its own problem: " .. wb)
  check(not wb:find("fake view failure", 1, true), "B's warning carries A's problem: " .. wb)
end

-- A theme id with a trailing space survives a round trip; a value ending in \r\n
-- reads without the \r.
cases.value_bytes = function()
  write_store({ sources = sources() })
  write(GHOSTTY .. "/Sp ", "background = #020202\n")
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b2") } } }
  load_module().setup()
  local ok, res = run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "ghostty:Sp " })
  check(ok and not res.note, "ghostty:Sp  not remembered: " .. tostring(ok and res.note or res))
  check(read_text(DIR .. "/panes/b1") == "ghostty:Sp \n", "the stored value is not the id on one line")
  local items = picker("pane_theme", { session_id = "s1", block_id = "b1" })
  check(items[1] and items[1].id == "ghostty:Sp " and items[1].subtitle == "Current · pane", "the trailing space was lost")
  write(DIR .. "/panes/b2", "rex:t2\r\n")
  items = picker("pane_theme", { session_id = "s1", block_id = "b2" })
  check(items[1] and items[1].id == "rex:t2", "a value ending in \\r\\n did not read back")
end

-- Favorites stay newest first when the clock does not help: two adds in the same
-- second across a reload, and a clock that went back.
cases.favorites_clock = function()
  write_store({ sources = sources() })
  local clock = 2000000000
  os.time = function(t) if t then return real.time(t) end return clock end
  load_module().setup()
  run_action("pane_theme_favorite", {}, { theme = "rex:t2" })
  load_module().setup() -- a config reload, same second
  run_action("pane_theme_favorite", {}, { theme = "rex:t1" })
  clock = clock - 1000
  load_module().setup()
  run_action("pane_theme_favorite", {}, { theme = "ghostty:Big" })
  os.time = real.time
  local order = ids_of(picker("pane_theme_unfavorite", {}))
  check(order == "ghostty:Big rex:t1 rex:t2", "favorites order: " .. order)
  local t = read_store().favorite_times
  check(t["rex:t2"] == "2000000000" and t["rex:t1"] == "2000000001" and t["ghostty:Big"] == "2000000002",
    "stamps are not max(now, newest + 1): " .. tostring(t["rex:t2"]) .. " " .. tostring(t["rex:t1"]) .. " " .. tostring(t["ghostty:Big"]))
end

-- A process's first write removes temp files and migrating folders older than 600 s,
-- each by its exact path; newer ones and anything else stay.
cases.stale_cleanup = function()
  write_store({ sources = sources() })
  real.exec({ "mkdir", "-p", DIR .. "/.tmp", DIR .. ".migrating-old/panes", DIR .. ".migrating-new", DIR .. ".other-old" })
  write(DIR .. "/.tmp/old", "x") write(DIR .. "/.tmp/new", "x")
  write(DIR .. ".migrating-old/panes/b1", "rex:t1\n")
  write(DIR .. ".migrating-file", "x")
  real.exec({ "touch", "-t", "200001010000", DIR .. "/.tmp/old", DIR .. ".migrating-old", DIR .. ".other-old",
    DIR .. ".migrating-file" })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  picker("pane_theme", { session_id = "s1", block_id = "b1" })
  check(file_exists(DIR .. "/.tmp/old") and is_dir(DIR .. ".migrating-old"), "a read cleaned up")
  run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  check(not file_exists(DIR .. "/.tmp/old"), "an old temp file was left")
  check(not is_dir(DIR .. ".migrating-old"), "an old migrating folder was left")
  check(file_exists(DIR .. "/.tmp/new") and is_dir(DIR .. ".migrating-new"), "a new leftover was removed")
  check(is_dir(DIR .. ".other-old") and file_exists(DIR .. ".migrating-file"), "something else was removed")
  local r = real.exec({ "ls", "-A", DIR .. "/.tmp" })
  check(r.stdout == "new\n", "the write left a temp file: " .. r.stdout)
end

-- The cleanup deletes exactly what find selects: an aged name holding a newline never
-- takes a fresh sibling named by the part before the newline.
cases.stale_cleanup_newline = function()
  write_store({ sources = sources() })
  real.exec({ "mkdir", "-p", DIR .. "/.tmp", DIR .. ".migrating-a\nb", DIR .. ".migrating-a" })
  write(DIR .. "/.tmp/x\nold", "x") write(DIR .. "/.tmp/x", "x")
  real.exec({ "touch", "-t", "200001010000", DIR .. "/.tmp/x\nold", DIR .. ".migrating-a\nb" })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  run_action("pane_theme", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  check(file_exists(DIR .. "/.tmp/x"), "a fresh temp file was removed")
  check(is_dir(DIR .. ".migrating-a"), "a fresh migrating folder was removed")
  check(not file_exists(DIR .. "/.tmp/x\nold"), "the aged temp file with a newline was left")
  check(not is_dir(DIR .. ".migrating-a\nb"), "the aged migrating folder with a newline was left")
end

-- A stored stamp that is not a plain integer from 0 to 4102444800 (2100-01-01) never
-- sets the next one: an overflowing stamp does not carry into later adds.
cases.favorites_overflow = function()
  write_store({ sources = sources() })
  write(DIR .. "/favorites/" .. enc("rex:t1"), "99999999999999999999\n")
  write(DIR .. "/favorites/" .. enc("ghostty:Big"), "4102444801\n")
  local clock = 2000000000
  os.time = function(t) if t then return real.time(t) end return clock end
  load_module().setup()
  run_action("pane_theme_favorite", {}, { theme = "rex:t2" })
  real.exec({ "rm", "-f", DIR .. "/favorites/" .. enc("rex:t1") })
  run_action("pane_theme_favorite", {}, { theme = "rex:t1" })
  os.time = real.time
  local t = read_store().favorite_times
  check(t["rex:t2"] == "2000000000" and t["rex:t1"] == "2000000001",
    "an out-of-range stamp set the next one: " .. tostring(t["rex:t2"]) .. " " .. tostring(t["rex:t1"]))
  local order = ids_of(picker("pane_theme_unfavorite", {}))
  check(order == "rex:t1 rex:t2 ghostty:Big", "favorites order: " .. order)
end

-- a favorite stamped at the upper bound (4102444800, valid) does not make
-- the next add write 4102444801, which readers ignore: no stamp is written outside the
-- range. At the bound stamps tie, and ties are ordered by key.
cases.favorites_bound = function()
  write_store({ sources = sources() })
  write(DIR .. "/favorites/" .. enc("rex:t2"), "4102444800\n")
  local clock = 2000000000
  os.time = function(t) if t then return real.time(t) end return clock end
  load_module().setup()
  local ok, res = run_action("pane_theme_favorite", {}, { theme = "ghostty:Big" })
  check(ok and res.added, "the favorite was not added: " .. tostring(res))
  load_module().setup() -- a reload; the stamps are the same
  ok, res = run_action("pane_theme_favorite", {}, { theme = "rex:t1" })
  os.time = real.time
  check(ok and res.added, "the second favorite was not added: " .. tostring(res))
  for id, raw in pairs(read_store().favorite_times) do
    check(raw:match("^%d+$") and tonumber(raw) <= 4102444800, id .. " was stamped " .. raw .. ", outside 0 to 4102444800")
  end
  local order = ids_of(picker("pane_theme_unfavorite", {}))
  check(order == "ghostty:Big rex:t1 rex:t2", "favorites order at the bound: " .. order)
  check(fake.warning == nil, "a stamp written by the module was reported as invalid: " .. tostring(fake.warning))
  -- One below the bound, a new favorite takes the bound and is first.
  real.exec({ "rm", "-f", DIR .. "/favorites/" .. enc("ghostty:Big"), DIR .. "/favorites/" .. enc("rex:t1") })
  write(DIR .. "/favorites/" .. enc("rex:t2"), "4102444799\n")
  os.time = function(t) if t then return real.time(t) end return clock end
  ok = run_action("pane_theme_favorite", {}, { theme = "rex:t1" })
  os.time = real.time
  check(ok and read_store().favorite_times["rex:t1"] == "4102444800", "a favorite after 4102444799 was not stamped 4102444800")
  order = ids_of(picker("pane_theme_unfavorite", {}))
  check(order == "rex:t1 rex:t2", "favorites order below the bound: " .. order)
end

-- A folder made without an import (no legacy-imported.json) and a legacy file written
-- later: the warning says nothing was imported from it, never that it differs.
cases.legacy_no_copy = function()
  write_store({ sources = sources() })
  write_legacy({ sources = sources(), panes = { b1 = "rex:t2" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  picker("pane_theme", { session_id = "s1", block_id = "b1" })
  check(nonempty(fake.warning), "the legacy file was not reported")
  check(not fake.warning:find("differs", 1, true), "the warning claims an import that never happened")
  check(fake.warning:find("nothing was imported", 1, true), "the warning does not say nothing was imported")
end

-- Importing the legacy favorites writes stamps from 0 to 4102444800 that keep the
-- legacy order, whatever the clock says (past the bound, or near 0), and a favorite
-- added afterwards still comes first.
cases.migrated_stamp_bound = function()
  local function import_at(clock)
    real.exec({ "rm", "-rf", DIR })
    write_legacy({ sources = sources(), favorites = { "rex:t2", "ghostty:Big", "rex:t1" } })
    os.time = function(t) if t then return real.time(t) end return clock end
    load_module().setup()
    local order = ids_of(picker("pane_theme_unfavorite", {}))
    local warned = fake.warning
    os.time = real.time
    local times = read_store().favorite_times
    for id, raw in pairs(times) do
      local t = tonumber(raw:match("^(%d+)$"))
      check(t and t <= 4102444800, "clock " .. clock .. ": " .. id .. " imported with stamp " .. raw)
    end
    check(order == "rex:t2 ghostty:Big rex:t1", "clock " .. clock .. ": favorites order " .. order)
    check(warned == nil, "clock " .. clock .. ": the import left a warning: " .. tostring(warned))
  end
  import_at(4102444900)
  local ok = run_action("pane_theme_unfavorite", {}, { theme = "rex:t1" })
  ok = ok and run_action("pane_theme_favorite", {}, { theme = "rex:t1" })
  check(ok and ids_of(picker("pane_theme_unfavorite", {})) == "rex:t1 rex:t2 ghostty:Big", "a favorite added after the import is not first")
  import_at(1)
end

-- What an action found (its warnings) stays with it when it ends in an error: the
-- error carries it, including a one-time notice the next action would not repeat,
-- and a session error names the panes left to a newer choice.
cases.warnings_on_action_failure = function()
  write_store({ sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b2") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  -- Add to Favorites: the pane's theme is known only by the session's name, which
  -- cannot be read.
  fake.fail_view.s1 = 1
  local ok, err = run_action("pane_theme_favorite", ctx, {})
  check(not ok and tostring(err):find("fake view failure", 1, true), "favorite: the unread name is not in the error: " .. tostring(err))
  -- Session: Set Theme whose name cannot be read and whose first pane does not take output.
  fake.fail_view.s1 = 1
  fake.stall.b1 = 1
  ok, err = run_action("session_theme", ctx, { theme = "rex:t1" })
  check(not ok and tostring(err):find("fake view failure", 1, true), "session: the unread name is not in the error: " .. tostring(err))
  -- Session: Set Theme with one pane failing and one left to a newer pane choice.
  fake.stall.b1 = 1
  local fired
  fake.process.b2 = function()
    if not fired then
      fired = true
      run_action("pane_theme", { session_id = "s1", block_id = "b2" }, { theme = "rex:t2" })
    end
    return { child = { pid = tonumber(pid_for("b2")) } }
  end
  ok, err = run_action("session_theme", ctx, { theme = "rex:t1" })
  check(fired, "the pane action did not run")
  check(not ok and tostring(err):find("b2", 1, true), "session: the skipped pane is not in the error: " .. tostring(err))
  -- A changed legacy file is reported once per process; the first action fails.
  real.exec({ "rm", "-rf", DIR })
  write_store({ sources = sources() })
  write_legacy({ sources = sources(), panes = { b1 = "rex:t2" } })
  load_module().setup()
  ok, err = run_action("pane_theme", { session_id = "s1" }, { theme = "rex:t1" }) -- no block
  check(not ok and tostring(err):find(STORE, 1, true), "the legacy file notice is not in the error: " .. tostring(err))
end

-- A store that could not be used when the theme list was built is not reported again
-- once it is fixed, although sources.json is absent both times (same cache key).
cases.cache_store_repaired = function()
  write_legacy("{\"panes\": {not json")
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  picker("pane_theme", ctx)
  check(nonempty(fake.warning) and fake.warning:find("not a valid pane-themes file", 1, true),
    "the broken store was not reported")
  write_legacy({ panes = { b1 = "ghostty:Big" } }) -- fixed; still no sources
  picker("pane_theme", ctx)
  check(is_dir(DIR) and read_store().panes.b1 == "ghostty:Big", "the fixed file was not imported")
  check(not (fake.warning or ""):find("not a valid pane-themes file", 1, true), "the fixed store is still reported broken")
end

-- Writers never coordinate: two writers on different entries both land, and on the
-- same entry the later rename wins. B runs whole between A's temp write and rename.
cases.two_writers = function()
  write_store({ sources = sources() })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1"), term("b2") } } }
  load_module().setup()
  local function interleave(a_block, b_block, a_theme, b_theme)
    local b_res
    hooks.on_rename = function(from, to)
      if to ~= DIR .. "/panes/" .. a_block then return true end
      local ok, res = run_action("pane_theme", { session_id = "s1", block_id = b_block }, { theme = b_theme })
      b_res = ok and res or { note = tostring(res) }
      return false
    end
    local ok, res = run_action("pane_theme", { session_id = "s1", block_id = a_block }, { theme = a_theme })
    hooks.on_rename = nil
    check(b_res and not b_res.note, "B did not run between A's steps: " .. tostring(b_res and b_res.note))
    check(ok and not res.note, "A failed: " .. tostring(ok and res.note or res))
  end
  interleave("b1", "b2", "rex:t1", "rex:t2")
  local d = read_store()
  check(d.panes.b1 == "rex:t1" and d.panes.b2 == "rex:t2", "a writer's entry was lost")
  interleave("b1", "b1", "ghostty:Big", "rex:t2")
  check(read_store().panes.b1 == "ghostty:Big", "the later rename did not win")
  check(#ls(DIR .. "/.tmp") == 0, "temp files left in .tmp")
end

-- a process that does not use the ordinary store (the default folder) says so,
-- naming the variable that chose it, never the path or the home. The server's actions
-- return it as store_notice; the watcher logs it once per start. Neither claims the other
-- process differs: it cannot know.
-- Synthetic values, all holding CANARY: the home, the user name and every store path a case
-- gives the module. The notice must show none of them (nor the scratch folder).
local CANARY = "canary-9c2e"
local HOME_S = SCRATCH .. "/home-" .. CANARY
local USER_S = "user-" .. CANARY
local DEFAULT_DIR = HOME_S .. "/.config/rex/pane-themes.d"
local ENV_VAR, XDG_VAR = "REX_PANE_THEME_STORE", "XDG_CONFIG_HOME"

-- Loads the module as a process whose environment is env (false: unset), then restores
-- os.getenv: the module reads the environment once, when it loads.
local function load_as(env)
  os.getenv = function(k) if env[k] ~= nil then return env[k] or nil end return real.getenv(k) end
  fake.actions = {}
  local ok, m = pcall(load_module)
  os.getenv = real.getenv
  check(ok, "the module did not load: " .. tostring(m))
  return m
end
local function env_of(o)
  return { HOME = HOME_S, USER = USER_S, LOGNAME = USER_S, XDG_CONFIG_HOME = o.xdg or false,
    REX_PANE_THEME_STORE = o.store or false }
end

-- Checks a notice (a string, or nil when the process should be quiet) against the variable
-- that should be named; returns a problem or nil.
local function notice_problem(text, via, relative)
  if via == nil then return text ~= nil and ("a quiet process said: " .. tostring(text)) or nil end
  if type(text) ~= "string" then return "no notice for " .. via end
  local other = via == ENV_VAR and XDG_VAR or ENV_VAR
  if not text:find(via, 1, true) then return "the notice does not name " .. via .. ": " .. text end
  if text:find(other, 1, true) then return "the notice names " .. other .. " too: " .. text end
  if text:find(SCRATCH, 1, true) or text:find(CANARY, 1, true) then
    return "the notice shows a path, the home or the user: " .. text
  end
  if text:find("default", 1, true) then return "the notice claims a location: " .. text end
  if not text:find(via .. " selects this process's store", 1, true) then
    return "the notice does not say which variable selects the store: " .. text
  end
  if not text:find("same store", 1, true) then return "the notice does not say both need the same store: " .. text end
  if text:find("mismatch", 1, true) then return "the notice claims a mismatch: " .. text end
  if (text:find("relative", 1, true) ~= nil) ~= (relative == true) then
    return "the relative-path note is " .. (relative and "missing" or "there without a relative path") .. ": " .. text
  end
  return nil
end

-- The server's side: which store a process with this environment writes to, and what its
-- Add Theme to Favorites result says.
local function favorite_as(o, dir)
  write_store({ sources = sources() }, dir)
  local m = load_as(env_of(o))
  m.setup()
  local ok, res = run_action("pane_theme_favorite", { session_id = "s1", block_id = "b1" }, { theme = "rex:t1" })
  check(ok, "the action failed: " .. tostring(res))
  return res
end

cases.store_notice_selection = function()
  local rows = {
    { "default", {}, DEFAULT_DIR, nil },
    { "empty override", { store = "" }, DEFAULT_DIR, nil },
    { "explicit default", { store = HOME_S .. "/.config/rex/pane-themes.json" }, DEFAULT_DIR, nil },
    { "xdg that is the default", { xdg = HOME_S .. "/.config" }, DEFAULT_DIR, nil },
    { "relative xdg is ignored", { xdg = "relative/dir" }, DEFAULT_DIR, nil },
    { "absolute xdg", { xdg = SCRATCH .. "/xdg-" .. CANARY }, SCRATCH .. "/xdg-" .. CANARY .. "/rex/pane-themes.d", XDG_VAR },
    { "override", { store = SCRATCH .. "/custom-" .. CANARY .. ".json" }, SCRATCH .. "/custom-" .. CANARY .. ".d", ENV_VAR },
    { "extensionless override", { store = SCRATCH .. "/plain-" .. CANARY }, SCRATCH .. "/plain-" .. CANARY .. ".d", ENV_VAR },
    { "same folder, other legacy input", { store = HOME_S .. "/.config/rex/pane-themes" }, DEFAULT_DIR, ENV_VAR },
    { "override beats xdg", { store = SCRATCH .. "/custom-" .. CANARY .. ".json", xdg = SCRATCH .. "/xdg-" .. CANARY }, SCRATCH .. "/custom-" .. CANARY .. ".d", ENV_VAR },
  }
  -- The checks must be able to fail. A text that is valid on its own is accepted; the same
  -- text with only a synthetic home, a user name or a scratch path added is refused, so
  -- each refusal comes from the leak check and not from the wording checks.
  local valid = "REX_PANE_THEME_STORE selects this process's store. Auto-apply works only when the Rex server and"
    .. " the watcher select the same store, so the process settings that choose it must match in both"
  check(notice_problem(valid, ENV_VAR, false) == nil, "the control text is refused: " .. tostring(notice_problem(valid, ENV_VAR, false)))
  for what, leak in pairs({ home = HOME_S, user = USER_S, scratch = SCRATCH .. "/elsewhere" }) do
    local p = notice_problem(valid .. " (" .. leak .. ")", ENV_VAR, false)
    check(p and p:find("shows a path, the home or the user", 1, true), "a " .. what .. " in the notice is not refused as a leak: " .. tostring(p))
  end
  local problems = {}
  for _, row in ipairs(rows) do
    local name, o, dir, via = row[1], row[2], row[3], row[4]
    local res = favorite_as(o, dir)
    if not has(read_store(dir).favorites, "rex:t1") then problems[#problems + 1] = name .. ": nothing stored in the selected folder" end
    if dir ~= DEFAULT_DIR and is_dir(DEFAULT_DIR) then problems[#problems + 1] = name .. ": the default folder was used" end
    if res.warning ~= nil then problems[#problems + 1] = name .. ": unexpected warning " .. tostring(res.warning) end
    local p = notice_problem(res.store_notice, via, false)
    if p then problems[#problems + 1] = name .. ": " .. p end
    real.exec({ "rm", "-rf", dir })
  end
  check(#problems == 0, table.concat(problems, " | "))
end

-- A relative override depends on the process's working directory: the notice says so. The
-- case runs from the scratch folder (module_logic.sh), and refuses to go on elsewhere.
cases.store_notice_relative = function()
  local cwd = real.exec({ "pwd", "-P" }).stdout:gsub("%s+$", "")
  local scratch = real.exec({ "sh", "-c", 'cd "$1" && pwd -P', "sh", SCRATCH }).stdout:gsub("%s+$", "")
  check(cwd == scratch, "the case does not run from the scratch folder, so a relative store could land outside it")
  local res = favorite_as({ store = "relstore-" .. CANARY .. "/pane-themes.json" }, SCRATCH .. "/relstore-" .. CANARY .. "/pane-themes.d")
  check(has(read_store(SCRATCH .. "/relstore-" .. CANARY .. "/pane-themes.d").favorites, "rex:t1"), "the relative store was not used")
  local text = res.store_notice
  check(type(text) == "string" and text:find(ENV_VAR, 1, true) and text:find("relative", 1, true)
    and text:find("working directory", 1, true), "the notice does not explain a relative store: " .. tostring(text))
  check(not text:find("relstore", 1, true) and not text:find(CANARY, 1, true), "the notice shows the path")
end

-- The server and the watcher read their own environment: the process that uses a custom
-- store says so, and the files show where each of them wrote.
cases.store_notice_pair = function()
  local A = SCRATCH .. "/pair-a-" .. CANARY
  local function server(o)
    return favorite_as(o, o.store and (A .. ".d") or DEFAULT_DIR)
  end
  local function watcher(o, dir)
    write_store({ sources = sources() }, dir)
    fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
    fake.logs = {}
    local m = load_as(env_of(o))
    m.watch()
    run_timers(fake.now + 60)
    check(read_text(dir .. "/server-instance") ~= nil, "the watcher did not save the server instance in " .. dir)
  end
  local function noticed() return count_logged("same store") end
  local function clean() real.exec({ "rm", "-rf", A .. ".d", DEFAULT_DIR }) end
  -- Only the server has an override: the watcher, on the default store, stays quiet.
  local res = server({ store = A .. ".json" })
  check(notice_problem(res.store_notice, ENV_VAR, false) == nil, "server-only override: " .. tostring(notice_problem(res.store_notice, ENV_VAR, false)))
  watcher({}, DEFAULT_DIR)
  check(noticed() == 0, "server-only override: the default watcher logged a notice")
  check(not file_exists(A .. ".d/server-instance"), "server-only override: the watcher wrote in the server's store")
  clean()
  -- Only the watcher has one: the server stays quiet, the watcher logs it.
  res = server({})
  check(res.store_notice == nil, "watcher-only override: the default server said " .. tostring(res.store_notice))
  watcher({ store = A .. ".json" }, A .. ".d")
  check(noticed() == 1, "watcher-only override: " .. noticed() .. " notice(s) logged, want 1")
  check(not file_exists(DEFAULT_DIR .. "/server-instance"), "watcher-only override: the watcher wrote in the default store")
  clean()
  -- The same custom store on both: both say so, and it is not an error.
  res = server({ store = A .. ".json" })
  check(res.warning == nil and notice_problem(res.store_notice, ENV_VAR, false) == nil, "matching pair: the server's result")
  watcher({ store = A .. ".json" }, A .. ".d")
  check(noticed() == 1, "matching pair: " .. noticed() .. " notice(s) logged, want 1")
  for _, l in ipairs(fake.logs) do
    if l:find("same store", 1, true) then
      check(l:sub(1, 6) == "info: ", "matching pair: the notice is not logged at info level: " .. l)
    end
  end
  check(has(read_store(A .. ".d").favorites, "rex:t1") and file_exists(A .. ".d/server-instance"),
    "matching pair: the two did not share the folder")
  clean()
end

-- The watcher logs its notice once per start: not when the module loads or the actions are
-- set up, and not again for events.
cases.store_notice_watch_once = function()
  write_store({ server_instance = "inst-1", sources = sources(), sessions = { work = "rex:t1" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b0") } } }
  local m = load_module() -- the harness gives it an override
  m.setup()
  check(count_logged("same store") == 0, "the notice was logged at load")
  m.watch()
  run_timers(1)
  check(count_logged("same store") == 1, "the notice was logged " .. count_logged("same store") .. " time(s) at start")
  for i = 1, 3 do
    local id = "b" .. i
    table.insert(fake.sessions[1].blocks, term(id))
    fake.handlers.block_created({ session_id = "s1" }, { block_id = id })
  end
  table.insert(fake.sessions, { session_id = "s2", label = "other", blocks = { term("c1") } })
  fake.handlers.session_created({ session_id = "s2" }, { session = { session_id = "s2" } })
  run_timers(fake.now + 60)
  check(count_logged("same store") == 1, "the notice was logged " .. count_logged("same store") .. " time(s) after events")
end

-- The four store actions add store_notice to a successful local result, and nothing else
-- changes: a cancelled action still returns nothing, a hand-off returns the remote table
-- untouched, an error is not extended, a warning stays apart, Restart Auto-Apply has none.
cases.store_notice_results = function()
  write_store({ sources = sources(), favorites = { "rex:t2" } })
  fake.sessions = { { session_id = "s1", label = "work", blocks = { term("b1") } } }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  local function noticed(name, args, field)
    local ok, res = run_action(name, ctx, args)
    check(ok and type(res) == "table", name .. " failed: " .. tostring(res))
    check(res[field] ~= nil, name .. " lost its " .. field)
    check(notice_problem(res.store_notice, ENV_VAR, false) == nil, name .. ": " .. tostring(notice_problem(res.store_notice, ENV_VAR, false)))
    check(res.warning == nil and res.note == nil, name .. " has a warning or a note")
    return res
  end
  noticed("pane_theme", { theme = "rex:t1" }, "remembered")
  noticed("session_theme", { theme = "rex:t1" }, "remembered")
  noticed("pane_theme_favorite", { theme = "rex:t1" }, "favorite")
  noticed("pane_theme_unfavorite", { theme = "rex:t1" }, "unfavorited")
  -- Cancelled: nothing returned, not a table.
  for _, name in ipairs{ "pane_theme", "session_theme", "pane_theme_unfavorite" } do
    local ok, res = run_action(name, ctx, {})
    check(ok and res == nil, name .. " cancelled returned " .. tostring(res))
  end
  -- An error is the module's own, with no notice added.
  local ok, res = run_action("pane_theme_favorite", ctx, { theme = "rex:nothing" })
  check(not ok and not tostring(res):find("same store", 1, true), "an error carries the notice: " .. tostring(res))
  -- Restart Auto-Apply is not a store action.
  fake.exec_handler = function(argv)
    if argv[1] == "id" then return { ok = true, code = 0, stdout = "501\n", stderr = "" } end
    return { ok = true, code = 0, stdout = "", stderr = "" }
  end
  ok, res = run_action("pane_theme_watch_restart", ctx, {})
  check(ok and res.restarted and res.store_notice == nil, "Restart Auto-Apply has a store_notice")
  -- A hand-off returns the remote result itself, unchanged.
  local reply = { handed = true }
  rex.server = function() return { call = function() return reply end } end
  for _, name in ipairs{ "pane_theme", "session_theme", "pane_theme_favorite", "pane_theme_unfavorite" } do
    ok, res = run_action(name, { server = "mac2", session_id = "s1", block_id = "b1" }, {})
    check(ok and res == reply and next(reply) == "handed" and reply.store_notice == nil, name .. " changed the forwarded result")
  end
  check(next(reply, "handed") == nil, "the forwarded result was extended")
  -- A warning stays in warning, the notice in store_notice.
  write_store({ sources = { rex_themes = SCRATCH .. "/no-such-themes.json", ghostty_themes = GHOSTTY } })
  load_module().setup()
  ok, res = run_action("pane_theme_favorite", ctx, { theme = "ghostty:Big" })
  check(ok and nonempty(res.warning), "no warning for a missing theme source: " .. tostring(ok and res.warning or res))
  check(not res.warning:find("same store", 1, true) and not res.store_notice:find(res.warning, 1, true),
    "the warning and the notice were mixed")
  check(notice_problem(res.store_notice, ENV_VAR, false) == nil, "with a warning: " .. tostring(notice_problem(res.store_notice, ENV_VAR, false)))
end

-- Tab themes -----------------------------------------------------------------------

local NOTE = { block_id = "n1", creator_name = "com.example.other" } -- a block that is no terminal
local BIG_BG = "\027]11;#000000\007" -- ghostty:Big's background

-- The tabs entries of a store as "session/tab=theme" words, sorted; "" when there are none.
local function tabs_of(d)
  local out = {}
  for s, tabs in pairs(d.tabs) do for t, v in pairs(tabs) do out[#out + 1] = s .. "/" .. t .. "=" .. v end end
  table.sort(out)
  return table.concat(out, " ")
end
local function want_tabs(want, what)
  local got = tabs_of(read_store())
  check(got == want, (what or "tabs") .. ": \"" .. got .. "\", want \"" .. want .. "\"")
end
local function set(name, session_id, block_id, theme)
  local ok, res = run_action(name, { session_id = session_id, block_id = block_id }, { theme = theme })
  check(ok, name .. " " .. theme .. " on " .. tostring(block_id) .. " failed: " .. tostring(res))
  return res
end

-- Pane: Set Theme in a tab with a name and one terminal saves the theme by the names too,
-- and default forgets both; the other tabs' entries are not touched.
cases.tab_save_forget = function()
  write_store({ sources = sources(), tabs = { work = { b = BIG } } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }, { "b", "b2" }) }
  load_module().setup()
  local res = set("pane_theme", "s1", "b1", T1)
  check(res.remembered == "b1" and res.tab == "a" and res.warning == nil, "the result: " .. tostring(res.tab) .. ", " .. tostring(res.warning))
  want_tabs("work/a=rex:t1 work/b=ghostty:Big", "after the theme")
  check(read_store().panes.b1 == T1, "the pane entry was not saved")
  check(read_text(tab_path("work", "a")) == "rex:t1\n", "the tab entry is not the id on one line")
  for i = 1, 2 do -- the second time there is nothing left to forget
    res = set("pane_theme", "s1", "b1", "default")
    check(res.forgotten == "b1" and res.tab == "a" and res.warning == nil, "default " .. i .. ": " .. tostring(res.tab) .. ", " .. tostring(res.warning))
    want_tabs("work/b=ghostty:Big", "after default " .. i)
    check(not (read_store().panes or {}).b1, "the pane entry was not forgotten")
  end
end

-- Puts a floating terminal over a tab of a session (rex-workspaces' window is one).
local function float_over(session, w, id)
  local layers = session.windows[w].layers
  layers[#layers + 1] = { kind = "floating", blocks = { term(id) } }
  return session
end

-- A tab that cannot be told apart by name, or holds more than one terminal, is not
-- remembered by name, and a floating terminal has no tab. An entry under the tab's name is
-- not changed; only default in a split tab forgets it, since a split tab should have none.
cases.tab_not_usable = function()
  local no_kind = tabbed("s1", "work", { "a", "b1" })
  no_kind.windows[1].layers[2] = { blocks = { term("b2") } }
  local function broken(windows) return { session_id = "s1", label = "work", windows = windows, blocks = { term("b1") } } end
  local rows = {
    ["a split tab"] = tabbed("s1", "work", { "a", "b1", "b2" }),
    ["a split tab under a floating terminal"] = float_over(tabbed("s1", "work", { "a", "b1", "b2" }), 1, "f1"),
    ["a second terminal in a layer without a kind"] = no_kind,
    ["a floating terminal"] = float_over(tabbed("s1", "work", { "a", "b2" }), 1, "b1"),
    ["a floating terminal over a split tab"] = float_over(tabbed("s1", "work", { "a", "b2", "b3" }), 1, "b1"),
    ["a floating terminal alone in a tab"] = float_over(tabbed("s1", "work", { "a" }), 1, "b1"),
    ["two tabs with one name"] = tabbed("s1", "work", { "a", "b1" }, { "a", "b2" }),
    ["a split tab with the name of another"] = tabbed("s1", "work", { "a", "b1", "b2" }, { "a", "b3" }),
    ["a second tab of the name without a terminal"] = tabbed("s1", "work", { "a", "b1" }, { "a", NOTE }),
    ["a session without a name"] = tabbed("s1", nil, { "a", "b1" }),
    ["a session with an empty name"] = tabbed("s1", "", { "a", "b1" }),
    ["a tab without a name"] = tabbed("s1", "work", { false, "b1" }),
    ["a tab with an empty name"] = tabbed("s1", "work", { "", "b1" }),
    ["a detached pane"] = broken({}),
    ["no windows"] = broken(nil),
    ["windows that are no list"] = broken("windows"),
    ["windows of no table"] = broken({ 1, "x" }),
    ["a window without layers"] = broken({ { window_id = "w1", label = "a" } }),
    ["layers that are no list"] = broken({ { window_id = "w1", label = "a", layers = 5 } }),
    ["a layer without blocks"] = broken({ { window_id = "w1", label = "a", layers = { 1, {}, { blocks = "x" }, { blocks = { 2 } } } } }),
  }
  local split = {
    ["a split tab"] = true, ["a split tab under a floating terminal"] = true, ["a second terminal in a layer without a kind"] = true,
  }
  for what, session in pairs(rows) do
    real.exec({ "rm", "-rf", DIR })
    write_store({ sources = sources(), tabs = { work = { a = BIG } } })
    fake.sessions = { session }
    load_module().setup()
    for _, theme in ipairs{ T1, "default" } do
      local res = set("pane_theme", "s1", "b1", theme)
      local forgets = theme == "default" and split[what] or false
      check(res.applied == theme and res.tab == (forgets and "a" or nil) and res.warning == nil,
        what .. ", " .. theme .. ": " .. tostring(res.tab) .. ", " .. tostring(res.warning))
      check((read_store().panes or {}).b1 == (theme == T1 and T1 or nil), what .. ": the pane entry is not what " .. theme .. " leaves")
      want_tabs(forgets and "" or "work/a=ghostty:Big", what .. ", " .. theme)
    end
  end
end

-- A block that is no terminal does not count: beside one terminal the tab is usable.
cases.tab_other_block = function()
  write_store({ sources = sources() })
  fake.sessions = { tabbed("s1", "work", { "a", NOTE, "b1" }) }
  load_module().setup()
  check(set("pane_theme", "s1", "b1", T1).tab == "a", "the tab was not remembered")
  want_tabs("work/a=rex:t1")
end

-- Both names are encoded like every key, each on its own; one that is too long leaves the
-- pane entry and warns for a theme, and says nothing for default.
cases.tab_key_encoding = function()
  local names = { "Work", "work", "a/b", "/", ".", "..", "50%", "x y", "t\195\169" }
  write_store({ sources = sources() })
  local tabs = {}
  for i, n in ipairs(names) do tabs[i] = { n, "b" .. i } end
  fake.sessions = { tabbed("s1", "Work", unpack(tabs)), tabbed("s2", "work", { "Work", "c1" }), tabbed("s3", "../x", { "a", "d1" }) }
  load_module().setup()
  for i in ipairs(names) do set("pane_theme", "s1", "b" .. i, T1) end
  set("pane_theme", "s2", "c1", T2)
  set("pane_theme", "s3", "d1", BIG)
  for _, n in ipairs(names) do check(trim(read_text(tab_path("Work", n))) == T1, "no entry for the tab " .. n) end
  check(#ls(DIR .. "/tabs/%57ork") == #names, "the folder of Work holds " .. #ls(DIR .. "/tabs/%57ork") .. " files, want " .. #names)
  check(trim(read_text(DIR .. "/tabs/work/%57ork")) == T2, "no entry for the session work")
  check(trim(read_text(DIR .. "/tabs/%2E%2E%2Fx/a")) == BIG, "no entry for the session ../x")
  -- Too long, by the tab's name and by the session's; 240 bytes still fit.
  local fits, long = ("n"):rep(240), ("n"):rep(241)
  for what, session in pairs({ tab = tabbed("s1", "ok", { long, "b1" }), session = tabbed("s1", long, { "ok", "b1" }) }) do
    fake.sessions = { session }
    local before = tabs_of(read_store())
    local res = set("pane_theme", "s1", "b1", T2)
    check(res.remembered == "b1" and res.note == nil and res.tab == nil, "a long " .. what .. " name: the result")
    check(nonempty(res.warning) and res.warning:find("more than 240", 1, true) and res.warning:find("reopened", 1, true),
      "a long " .. what .. " name: the warning is " .. tostring(res.warning))
    check(read_store().panes.b1 == T2, "a long " .. what .. " name: the pane entry was not saved")
    res = set("pane_theme", "s1", "b1", "default")
    check(res.forgotten == "b1" and res.tab == nil and res.warning == nil, "a long " .. what .. " name, default: " .. tostring(res.warning))
    want_tabs(before, "a long " .. what .. " name")
  end
  fake.sessions = { tabbed("s1", fits, { fits, "b1" }) }
  check(set("pane_theme", "s1", "b1", T2).tab == fits and read_store().tabs[fits][fits] == T2, "names of 240 bytes were not stored")
end

-- A view that fails: the pane action works as before, and its result says what does not.
cases.tab_view_failure = function()
  write_store({ sources = sources(), tabs = { work = { a = BIG } } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }) }
  load_module().setup()
  fake.fail_view.s1 = 1
  local res = set("pane_theme", "s1", "b1", T1)
  check(res.remembered == "b1" and res.tab == nil and shows("b1", RACE_T1), "the theme was not applied as before")
  check(nonempty(res.warning) and res.warning:find("fake view failure", 1, true) and res.warning:find("will not follow", 1, true),
    "the theme's warning: " .. tostring(res.warning))
  check(read_store().panes.b1 == T1, "the pane entry was not saved")
  fake.fail_view.s1 = 1
  res = set("pane_theme", "s1", "b1", "default")
  check(res.forgotten == "b1" and res.tab == nil and shows("b1", nil), "default was not applied as before")
  check(nonempty(res.warning) and res.warning:find("fake view failure", 1, true) and res.warning:find("not forgotten", 1, true),
    "default's warning: " .. tostring(res.warning))
  check(not (read_store().panes or {}).b1, "the pane entry was not forgotten")
  want_tabs("work/a=ghostty:Big")
end

-- A tab entry that cannot be saved or forgotten is a warning, the pane's choice stands; a
-- pane entry that cannot be saved leaves the tab entry as it was.
cases.tab_save_failure = function()
  write_store({ sources = sources(), tabs = { work = { a = BIG } } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }) }
  load_module().setup()
  local path = tab_path("work", "a")
  fake.fail_rename[path] = 1
  local res = set("pane_theme", "s1", "b1", T1)
  check(res.remembered == "b1" and res.note == nil and res.tab == nil and shows("b1", RACE_T1), "a failed tab save: the result")
  check(nonempty(res.warning) and res.warning:find("Operation not permitted", 1, true), "a failed tab save: the warning is " .. tostring(res.warning))
  check(read_store().panes.b1 == T1, "a failed tab save: the pane entry was not saved")
  want_tabs("work/a=ghostty:Big", "a failed tab save")
  fake.fail_rename[DIR .. "/panes/b1"] = 1
  res = set("pane_theme", "s1", "b1", T2)
  check(res.note and res.tab == nil, "a failed pane save: the result")
  want_tabs("work/a=ghostty:Big", "a failed pane save")
  fake.fail_remove[path] = 2
  res = set("pane_theme", "s1", "b1", "default")
  check(res.forgotten == "b1" and res.tab == nil, "a failed tab forget: the result")
  check(nonempty(res.warning) and res.warning:find("Operation not permitted", 1, true), "a failed tab forget: the warning is " .. tostring(res.warning))
  want_tabs("work/a=ghostty:Big", "a failed tab forget")
end

-- The server is asked before the first save: a call can suspend the action, and nothing
-- may run between the two saves.
cases.tab_saves_together = function()
  write_store({ sources = sources(), tabs = { work = { b = BIG } } }) -- the folder is there: one rename each
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }) }
  load_module().setup()
  local order = {}
  fake.on_view = function() order[#order + 1] = "view" end
  hooks.on_rename = function(_, to)
    order[#order + 1] = to == DIR .. "/panes/b1" and "pane" or to == tab_path("work", "a") and "tab" or to
    return true
  end
  set("pane_theme", "s1", "b1", T1)
  hooks.on_rename = nil
  check(table.concat(order, " ") == "view pane tab", "the order was: " .. table.concat(order, " "))
end

-- Session: Set Theme, and its default, forget every tab entry of the session's name, also
-- of tabs that are not open, and of no other name.
cases.tab_session_clears = function()
  for _, theme in ipairs{ T2, "default" } do
    real.exec({ "rm", "-rf", DIR })
    write_store({ sources = sources(), panes = { b1 = T1 },
      tabs = { work = { a = T1, ["Not Open"] = T1 }, Work = { a = T1 }, other = { a = BIG } } })
    fake.sessions = { tabbed("s1", "work", { "a", "b1" }), tabbed("s2", "other", { "a", "c1" }) }
    load_module().setup()
    local res = set("session_theme", "s1", "b1", theme)
    check(res.note == nil and res.warning == nil, theme .. ": " .. tostring(res.note or res.warning))
    want_tabs("Work/a=rex:t1 other/a=ghostty:Big", theme)
    check(not (read_store().panes or {}).b1, theme .. ": the pane entry was not forgotten")
  end
end

-- A tab entry that cannot be forgotten, or a folder that cannot be listed, is reported like
-- every other save that failed; a name that cannot be read has its warning.
cases.tab_session_clear_failure = function()
  write_store({ sources = sources(), tabs = { work = { a = T1 } } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }) }
  load_module().setup()
  fake.fail_remove[tab_path("work", "a")] = 2 -- before the panes are listed again, and after the session's save
  local res = set("session_theme", "s1", "b1", T2)
  check(res.note and res.note:find("Operation not permitted", 1, true) and res.remembered == nil, "a failed removal: " .. tostring(res.note))
  sh("chmod 000 '" .. DIR .. "/tabs/work'")
  res = set("session_theme", "s1", "b1", T2)
  sh("chmod 755 '" .. DIR .. "/tabs/work'")
  check(res.note and res.note:find(DIR .. "/tabs/work", 1, true) and res.remembered == nil, "a folder that cannot be listed: " .. tostring(res.note))
  fake.fail_view.s1 = 1
  res = set("session_theme", "s1", "b1", "default")
  check(nonempty(res.warning) and res.note == nil, "an unread name: " .. tostring(res.warning))
  want_tabs("work/a=rex:t1", "an unread name")
end

-- A pane that appears while Session: Set Theme waits for the server is part of the session
-- the theme is for: an entry it already took from its tab is forgotten too.
cases.tab_session_new_pane = function()
  write_store({ sources = sources(), tabs = { work = { b = T1 } } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }) }
  load_module().setup()
  fake.on_view = function()
    fake.on_view = nil
    table.insert(fake.sessions[1].windows, window("w2", { "b", "b2" }))
    real.exec({ "mkdir", "-p", DIR .. "/panes" })
    write(DIR .. "/panes/b2", T1 .. "\n") -- as the watcher does for a pane of a remembered tab
  end
  local res = set("session_theme", "s1", "b1", T2)
  check(not (read_store().panes or {}).b2, "the new pane keeps the entry it took from its tab")
  check(has(res.blocks, "b2") and shows("b2", RACE_T2), "the new pane was not painted")
end

-- The pane picker and Add Theme to Favorites find the tab's theme, below the pane's own
-- and above the session's; the session picker does not look at tabs.
cases.tab_picker = function()
  write_store({ sources = sources(), panes = { b1 = BIG }, tabs = { work = { a = T1 } }, session_ids = { s1 = T2 }, sessions = { work = T2 } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }, { "split", "b2", "b3" }) }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  local function current(name, c, id, subtitle, what)
    local it = picker(name, c)[1]
    check(it and it.id == id and it.subtitle == subtitle, what .. ": " .. tostring(it and it.id) .. ", " .. tostring(it and it.subtitle))
  end
  current("pane_theme", ctx, BIG, "Current · pane", "its own entry")
  os.remove(DIR .. "/panes/b1")
  current("pane_theme", ctx, T1, "Current · tab", "the tab's entry")
  check(fake.warning == nil, "a warning: " .. tostring(fake.warning))
  current("pane_theme", { session_id = "s1", block_id = "b2" }, T2, "Current · session", "a pane of a split tab")
  current("session_theme", ctx, T2, "Current · session", "the session picker")
  local ok, res = run_action("pane_theme_favorite", ctx, {})
  check(ok and res.favorite == T1, "the favorite: " .. tostring(ok and res.favorite or res))
  -- A view that fails: the picker falls back to the session's theme, and says so.
  fake.fail_view.s1 = 1
  current("pane_theme", ctx, T2, "Current · session", "an unread view")
  check(nonempty(fake.warning), "the unread view was not reported")
end

-- The watcher ------------------------------------------------------------------------

-- A watcher (and the actions) on the store, started with nothing or the sessions given.
local function start_watcher(store, ...)
  store.sources, store.server_instance = sources(), store.server_instance or "inst-1"
  write_store(store)
  fake.sessions = { ... }
  local m = load_module()
  m.setup()
  m.watch()
  run_timers(fake.now + 1)
  fake.calls = {}
end
-- Announces a session and its blocks, as opening a workspace does, and lets it settle.
local function open_session(s)
  fake.sessions[#fake.sessions + 1] = s
  fake.handlers.session_created({}, { session = { session_id = s.session_id, label = s.label } })
  for _, b in ipairs(listed_blocks(s)) do fake.handlers.block_created({ session_id = s.session_id }, { block_id = b.block_id }) end
  run_timers(fake.now + 20)
end
local function pane_entry(id) return trim(read_text(DIR .. "/panes/" .. enc(id))) end
-- No theme of these backgrounds was ever written to the block.
local function never_shown(block_id, ...)
  local path = "/dev/" .. fake_tty_of[pid_for(block_id)]
  for _, w in ipairs(fake.writes) do
    for _, bg in ipairs{ ... } do
      check(w.path ~= path or not (w.data or ""):find(bg, 1, true), block_id .. " was painted " .. bg:gsub("%c", ""))
    end
  end
end

-- The reason for all this: a workspace closed and opened again (a new session, new panes,
-- the same names) comes back with each tab's theme, and each pane then owns its theme.
cases.tab_reopen = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }, { "b", "b2" }, { "Window 1a2b3c4d", "b3" }))
  set("pane_theme", "s1", "b1", T1)
  set("pane_theme", "s1", "b2", T2)
  set("pane_theme", "s1", "b3", BIG)
  local before = tabs_of(read_store())
  fake.sessions = {}
  open_session(tabbed("s2", "work", { "a", "c1" }, { "b", "c2" }, { "Window 1a2b3c4d", "c3" }))
  for b, bg in pairs({ c1 = RACE_T1, c2 = RACE_T2, c3 = BIG_BG }) do
    check(writes_to(b) == 1 and shows(b, bg), b .. " got " .. writes_to(b) .. " write(s), or another theme")
  end
  check(pane_entry("c1") == T1 and pane_entry("c2") == T2 and pane_entry("c3") == BIG, "the new panes do not own their themes")
  check(tabs_of(read_store()) == before, "the tab entries changed")
  check(#ls(DIR .. "/.tmp") == 0, "temp files left in .tmp")
end

-- A pane's own entry beats the tab's; the tab's beats the session's id and name.
cases.tab_precedence = function()
  start_watcher({ panes = { c1 = BIG }, tabs = { work = { a = T1, b = T1 } }, session_ids = { s2 = T2 }, sessions = { work = T2 } })
  open_session(tabbed("s2", "work", { "a", "c1" }, { "b", "c2" }, { "c", "c3" }))
  check(shows("c1", BIG_BG) and pane_entry("c1") == BIG, "the pane's own entry did not win")
  check(shows("c2", RACE_T1), "the tab's entry did not win over the session's")
  check(shows("c3", RACE_T2) and pane_entry("c3") == nil, "a tab without an entry did not get the session's theme")
end

-- Splitting a colored tab does not spread its color, and a split tab that is reopened
-- takes the session's theme.
cases.tab_split_no_spread = function()
  start_watcher({ sessions = { work = T2 } }, tabbed("s1", "work", { "a", "b1" }))
  set("pane_theme", "s1", "b1", T1)
  table.insert(fake.sessions[1].windows[1].layers[1].blocks, term("b2"))
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  run_timers(fake.now + 20)
  check(shows("b2", RACE_T2) and pane_entry("b2") == nil, "the new split did not get the session's theme")
  never_shown("b2", RACE_T1)
  open_session(tabbed("s2", "work", { "a", "c1", "c2" }))
  check(shows("c1", RACE_T2) and shows("c2", RACE_T2), "the reopened split tab did not get the session's theme")
  never_shown("c1", RACE_T1)
  never_shown("c2", RACE_T1)
end

-- A view that cannot be read is "cannot tell": tried again, never a reason to fall back to
-- the session's theme, not even to the one of its id.
cases.tab_watcher_view_failure = function()
  start_watcher({ tabs = { work = { a = T1 } }, session_ids = { s2 = T2, s3 = T2 }, sessions = { work = T2 } })
  fake.fail_view.s2 = 5
  open_session(tabbed("s2", "work", { "a", "c1" }))
  check(writes_to("c1") == 1 and shows("c1", RACE_T1), "c1 got " .. writes_to("c1") .. " write(s), or another theme")
  fake.fail_view.s3 = 100000
  open_session(tabbed("s3", "work", { "a", "d1" }))
  check(writes_to("d1") == 0, "d1 was painted although its tab could not be read")
  check(100000 - fake.fail_view.s3 == 40, "the view was tried " .. (100000 - fake.fail_view.s3)
    .. " times, want 20 for the pane and 20 for its tabs")
  -- The server says the session is gone: not tried again.
  start_watcher({}, tabbed("s4", "work", { "a", "e1" }))
  table.insert(fake.sessions[1].blocks, term("e2"))
  fake.on_view = function() fake.sessions = {} end
  fake.handlers.block_created({ session_id = "s4" }, { block_id = "e2" })
  run_timers(fake.now + 20)
  check(fake.calls["view:s4"] == 2, "a closed session was asked " .. tostring(fake.calls["view:s4"])
    .. " times, want once for the pane and once for its tabs")
end

-- A pane in no window (detached) has no tab.
cases.tab_detached_pane = function()
  start_watcher({ tabs = { work = { a = T1 } }, sessions = { work = T2 } })
  local s = tabbed("s2", "work", { "a", NOTE })
  s.blocks = { term("c1") }
  open_session(s)
  check(shows("c1", RACE_T2), "the detached pane did not get the session's theme")
end

-- An action that runs whole while the watcher makes the tab's theme the pane's own: just
-- before it creates the entry, just after, and while it looks up the pane's process. The
-- action's choice stands, in the store and on the screen.
local function adoption_race(action, theme, after)
  for _, moment in ipairs{ "before_ln", "after_ln", "lookup" } do
    real.exec({ "rm", "-rf", DIR })
    fake.writes = {}
    start_watcher({ tabs = { work = { a = T1 } } })
    local fired
    local function act()
      if fired then return end
      fired = true
      set(action, "s2", "c1", theme)
    end
    hooks[moment], fake.process.c1 = act, nil
    if moment == "lookup" then
      fake.process.c1 = function()
        act()
        return { child = { pid = tonumber(pid_for("c1")) } }
      end
    end
    open_session(tabbed("s2", "work", { "a", "c1" }))
    check(fired, moment .. ": the watcher made no pane entry")
    after(moment)
    never_shown("c1", RACE_T1)
  end
end
cases.tab_adopt_vs_pick = function()
  adoption_race("pane_theme", T2, function(moment)
    check(pane_entry("c1") == T2 and shows("c1", RACE_T2), moment .. ": the pick did not stand: " .. tostring(pane_entry("c1")))
    want_tabs("work/a=rex:t2", moment)
  end)
end
cases.tab_adopt_vs_default = function()
  adoption_race("pane_theme", "default", function(moment)
    check(pane_entry("c1") == nil, moment .. ": a forgotten theme came back: " .. tostring(pane_entry("c1")))
    check(shows("c1", nil), moment .. ": c1 does not show the reset")
    want_tabs("", moment)
  end)
end
cases.tab_adopt_vs_session = function()
  adoption_race("session_theme", T2, function(moment)
    check(pane_entry("c1") == nil, moment .. ": the pane kept the tab's old theme: " .. tostring(pane_entry("c1")))
    check(shows("c1", RACE_T2), moment .. ": c1 does not show the session's theme")
    want_tabs("", moment)
  end)
end

-- The pane's entry is created, never replaced: a pick made just before, whose tab could not
-- be saved (so the tab still holds the old theme), is not overwritten.
cases.tab_adopt_creates_only = function()
  start_watcher({ tabs = { work = { a = T1 } } })
  hooks.before_ln = function()
    fake.fail_rename[tab_path("work", "a")] = 1
    set("pane_theme", "s2", "c1", T2)
  end
  open_session(tabbed("s2", "work", { "a", "c1" }))
  want_tabs("work/a=rex:t2", "kept in step with the pane later")
  check(pane_entry("c1") == T2 and shows("c1", RACE_T2), "the pick was overwritten: " .. tostring(pane_entry("c1")))
end

-- When the tab's entry is gone after the pane's was made, only the watcher's own value is
-- taken back: a choice saved meanwhile (here one whose tab could not be saved) stays.
cases.tab_adopt_keeps_other_choice = function()
  start_watcher({ tabs = { work = { a = T1 } } })
  hooks.after_ln = function()
    set("pane_theme", "s2", "c1", "default")
    real.exec({ "chmod", "555", DIR .. "/tabs/work" })
    set("pane_theme", "s2", "c1", T2)
    real.exec({ "chmod", "755", DIR .. "/tabs/work" })
  end
  open_session(tabbed("s2", "work", { "a", "c1" }))
  want_tabs("work/a=rex:t2", "kept in step with the pane later")
  check(pane_entry("c1") == T2 and shows("c1", RACE_T2), "the pick was lost: " .. tostring(pane_entry("c1")))
end

-- Default and Session: Set Theme clear the tab first: a watcher that adopts just after the
-- pane's entry was cleared, before the action's last step, finds nothing to adopt. For the
-- session also when another open session of its name has saved its own theme for the tab
-- again since the action first forgot it (here while it lists the panes again).
cases.tab_forget_clears_tab_first = function()
  for name, want in pairs({ pane_theme = "default", session_theme = T2 }) do
    real.exec({ "rm", "-rf", DIR })
    start_watcher({ tabs = { work = { a = T1 } } })
    fake.sessions = { tabbed("s2", "work", { "a", "c1" }) }
    local fired
    fake.list_blocks.s2 = function(n)
      if n == 2 and name == "session_theme" then write(tab_path("work", "a"), T1 .. "\n") end
      return { blocks = { term("c1") } }
    end
    fake.calls = {}
    hooks.after_remove[DIR .. "/panes/c1"] = function()
      fired = true
      fake.handlers.block_created({ session_id = "s2" }, { block_id = "c1" })
    end
    set(name, "s2", "c1", want)
    run_timers(fake.now + 20)
    check(fired and pane_entry("c1") == nil, name .. ": the watcher brought back a theme that was being forgotten: " .. tostring(pane_entry("c1")))
    want_tabs("", name)
  end
end

-- Making the pane's entry can fail: logged once, and the pane is themed all the same. An
-- empty pane entry (which counts as none) is left as it is.
cases.tab_adopt_failure = function()
  start_watcher({ tabs = { work = { a = T1, b = T2 } } })
  fake.fail_ln = 100
  fake.process.c1 = function(n)
    if n <= 3 then return nil, "the terminal has no process yet" end
    return { child = { pid = tonumber(pid_for("c1")) } }
  end
  open_session(tabbed("s2", "work", { "a", "c1" }))
  check(writes_to("c1") == 1 and shows("c1", RACE_T1), "c1 was not themed")
  check(pane_entry("c1") == nil and count_logged("Operation not permitted") == 1, "logged "
    .. count_logged("Operation not permitted") .. " times, want 1")
  check(#ls(DIR .. "/.tmp") == 0, "temp files left in .tmp")
  fake.fail_ln = 0
  real.exec({ "mkdir", "-p", DIR .. "/panes" })
  write(DIR .. "/panes/d1", "")
  open_session(tabbed("s3", "work", { "b", "d1" }))
  check(writes_to("d1") == 1 and shows("d1", RACE_T2), "d1, with an empty entry, was not themed")
end

-- The last read before the write is of files only, also when the pane's own entry is gone by
-- the second read and the tab has to be asked for: what is saved during that call wins.
cases.tab_label_after_lookup = function()
  start_watcher({ panes = { c1 = BIG }, tabs = { work = { a = BIG } } })
  local asked_before
  fake.process.c1 = function()
    asked_before = fake.calls["view:s2"]
    os.remove(DIR .. "/panes/c1")
    fake.on_view = function()
      fake.on_view = nil
      write(tab_path("work", "a"), T2 .. "\n")
    end
    return { child = { pid = tonumber(pid_for("c1")) } }
  end
  open_session(tabbed("s2", "work", { "a", "c1" }))
  check(asked_before == nil and fake.calls["view:s2"] == 2, "the view was asked " .. tostring(fake.calls["view:s2"])
    .. " times, want once for the pane and once for its tabs")
  check(writes_to("c1") == 1 and shows("c1", RACE_T2) and pane_entry("c1") == T2, "the theme saved during the call did not win")
end

-- After a reopen the color is the pane's own: a rename, a split and a server restart do
-- not lose it, and recovery finishes.
cases.tab_recovery_after_adoption = function()
  start_watcher({ tabs = { work = { a = T1 } }, sessions = { work = T2 } })
  open_session(tabbed("s2", "work", { "a", "c1" }))
  fake.sessions[1].windows[1] = window("w1", { "renamed", "c1", "c2" })
  fake.instance, fake.writes = "new", {}
  load_module().watch()
  run_timers(fake.now + 60)
  check(writes_to("c1") == 1 and shows("c1", RACE_T1), "c1 did not get its color back")
  check(shows("c2", RACE_T2), "c2 did not get the session's theme")
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- Keeping the names in step ----------------------------------------------------------

local function rename_tab(session_id, window_id, label, later)
  local function apply()
    for _, w in ipairs(find_session(session_id).windows) do if w.window_id == window_id then w.label = label end end
  end
  if later then rex.after(later, apply) else apply() end
  fake.handlers.window_label_changed({ session_id = session_id }, { window_id = window_id, label = label })
end

-- Themes picked before this version have no tab entries: the watcher makes them when it
-- starts, for every session, and paints nothing. A split tab, a tab whose name is not its
-- own and a pane without an entry get none, and an entry whose pane has none stays.
-- A split tab loses the entry it has, also in a session none of whose panes has one.
cases.tab_sync_start = function()
  start_watcher({ panes = { b1 = T1, b2 = T2, b3 = T1, b5 = T1, c1 = BIG },
      tabs = { work = { a = BIG, none = T2, split = T1 }, plain = { split = T1 } } },
    tabbed("s1", "work", { "a", "b1" }, { "b", "b2" }, { "split", "b3", "b4" }, { "two", "b5" }, { "two", "b6" }, { "none", "b7" }),
    tabbed("s2", "other", { "a", "c1" }), tabbed("s3", "plain", { "split", "d1", "d2" }))
  want_tabs("other/a=ghostty:Big work/a=rex:t1 work/b=rex:t2 work/none=rex:t2")
  check(#fake.writes == 0, "a pane was painted")
  local d = read_store().panes
  check(d.b1 == T1 and d.b2 == T2 and d.b7 == nil, "a pane entry changed")
end

-- A tab that is renamed is remembered by its new name too, once the server's view shows
-- it: the event comes first, and the view may still have the old name. The old name's
-- entry is never pruned.
cases.tab_sync_rename = function()
  start_watcher({ panes = { b1 = T1 } }, tabbed("s1", "work", { "a", "b1" }, { "b", "b2" }))
  rename_tab("s1", "w1", "new", 1)
  want_tabs("work/a=rex:t1", "before the view shows the name")
  run_timers(fake.now + 20)
  want_tabs("work/a=rex:t1 work/new=rex:t1", "after the rename")
  -- Renamed twice before the view shows either: only the last name is waited for.
  rename_tab("s1", "w1", "x", 100000)
  rename_tab("s1", "w1", "y", 1)
  fake.logs = {}
  run_timers(fake.now + 20)
  want_tabs("work/a=rex:t1 work/new=rex:t1 work/y=rex:t1", "after two renames")
  check(#fake.logs == 0, "a rename that was overtaken was logged: " .. tostring(fake.logs[1]))
  -- A name the view never shows: given up, with a line in the log and nothing saved.
  fake.handlers.window_label_changed({ session_id = "s1" }, { window_id = "w1", label = "never" })
  fake.calls = {}
  run_timers(fake.now + 60)
  check(fake.calls["view:s1"] == 19, "the view was asked " .. tostring(fake.calls["view:s1"]) .. " more times, want 19")
  check(count_logged("s1") == 1, "giving up was logged " .. count_logged("s1") .. " times")
  want_tabs("work/a=rex:t1 work/new=rex:t1 work/y=rex:t1", "after giving up")
  -- A second tab of one name makes neither usable; naming it apart brings both back.
  rename_tab("s1", "w2", "y")
  set("pane_theme", "s1", "b2", T2)
  want_tabs("work/a=rex:t1 work/new=rex:t1 work/y=rex:t1", "two tabs named y")
  rename_tab("s1", "w2", "z")
  want_tabs("work/a=rex:t1 work/new=rex:t1 work/y=rex:t1 work/z=rex:t2", "after naming it apart")
end

-- A session that is renamed: all its tabs, under the new name.
cases.tab_sync_session_rename = function()
  start_watcher({ panes = { b1 = T1, b2 = T2 } }, tabbed("s1", "work", { "a", "b1" }, { "b", "b2" }))
  fake.handlers.session_label_changed({ session_id = "s1" }, { label = "play" })
  run_timers(fake.now + 1)
  want_tabs("work/a=rex:t1 work/b=rex:t2", "before the view shows the name")
  fake.sessions[1].label = "play"
  run_timers(fake.now + 1)
  want_tabs("play/a=rex:t1 play/b=rex:t2 work/a=rex:t1 work/b=rex:t2", "after the rename")
end

-- A split tab whose other pane is closed is a tab with one terminal again. The view may
-- still show the closed pane when the event comes.
cases.tab_sync_split_closed = function()
  start_watcher({ panes = { b1 = T1 } }, tabbed("s1", "work", { "a", "b1", "b2" }))
  want_tabs("", "while split")
  fake.handlers.block_closed({ session_id = "s1" }, { block_id = "b2" })
  run_timers(fake.now + 1)
  want_tabs("", "before the view drops the pane")
  table.remove(fake.sessions[1].windows[1].layers[1].blocks)
  run_timers(fake.now + 1)
  want_tabs("work/a=rex:t1", "after the split was closed")
  check(#fake.writes == 0, "a pane was painted")
end

-- An action that runs whole after the watcher read the pane's entry and before it saves it
-- for the tab: what the action left stands.
local function sync_race(action, theme, pane, tabs)
  start_watcher({ panes = { b1 = T1 }, tabs = { work = { b = BIG } } }, tabbed("s1", "work", { "a", "b1" }))
  local fired
  hooks.on_rename = function(_, to)
    if to ~= tab_path("work", "new") then return true end
    fired = true
    set(action, "s1", "b1", theme)
  end
  rename_tab("s1", "w1", "new")
  run_timers(fake.now + 20)
  check(fired, "the watcher did not save the tab's entry")
  check(pane_entry("b1") == pane, "the pane entry is " .. tostring(pane_entry("b1")))
  local got = tabs_of(read_store())
  check(got == tabs, "tabs: " .. got .. ", want " .. tabs)
end
cases.tab_sync_vs_pick = function()
  sync_race("pane_theme", T2, T2, "work/a=rex:t1 work/b=ghostty:Big work/new=rex:t2")
end
cases.tab_sync_vs_default = function()
  sync_race("pane_theme", "default", nil, "work/a=rex:t1 work/b=ghostty:Big")
end
cases.tab_sync_vs_session = function() sync_race("session_theme", T2, nil, "") end

-- When the pane's entry is gone after its tab's was made, only the watcher's own value is
-- removed: what another choice left there meanwhile stays.
cases.tab_sync_keeps_other_choice = function()
  start_watcher({ panes = { b1 = T1 }, tabs = { work = { b = BIG } } }, tabbed("s1", "work", { "a", "b1" }))
  local fired
  hooks.on_rename = function(_, to)
    if to ~= tab_path("work", "new") then return true end
    set("pane_theme", "s1", "b1", "default")
    hooks.before_open[DIR .. "/panes/b1"] = function()
      fired = true
      write(tab_path("work", "new"), T2 .. "\n")
    end
  end
  rename_tab("s1", "w1", "new")
  check(fired, "the race did not happen")
  want_tabs("work/a=rex:t1 work/b=ghostty:Big work/new=rex:t2")
end

-- A watcher that copies the pane's entry to the tab after a forgetting action cleared the
-- tab, before it clears the pane: the action clears the tab once more. Here the watcher
-- does it after every clear, as long as the pane has its entry.
cases.tab_forget_clears_tab_last = function()
  for name, want in pairs({ pane_theme = "default", session_theme = T2 }) do
    real.exec({ "rm", "-rf", DIR })
    start_watcher({ panes = { b1 = T1 } }, tabbed("s1", "work", { "a", "b1" }))
    local fired
    local function sync_again()
      if not pane_entry("b1") then return end
      fired = true
      hooks.after_remove[tab_path("work", "a")] = sync_again
      rename_tab("s1", "w1", "a") -- a sync that runs whole
      want_tabs("work/a=rex:t1", name .. ": the sync")
    end
    hooks.after_remove[tab_path("work", "a")] = sync_again
    set(name, "s1", "b1", want)
    check(fired and pane_entry("b1") == nil, name .. ": the race did not happen")
    want_tabs("", name)
  end
end

-- A pane entry that cannot be read, or a tab entry that cannot be saved: logged, the tab's
-- entry stays as it is, and the other tabs are kept in step.
cases.tab_sync_unreadable = function()
  start_watcher({ panes = { b1 = T1, b2 = T2 }, tabs = { work = { a = T1, b = T2 } } }, tabbed("s1", "work", { "a", "b1" }, { "b", "b2" }))
  write(tab_path("work", "a"), BIG .. "\n")
  write(tab_path("work", "b"), BIG .. "\n")
  fake.fail_open[DIR .. "/panes/b1"] = 1
  fake.logs = {}
  rename_tab("s1", "w1", "a")
  want_tabs("work/a=ghostty:Big work/b=rex:t2", "an unreadable pane entry")
  check(count_logged("/panes/b1") == 1, "the unreadable entry was not logged")
  fake.fail_rename[tab_path("work", "a")] = 1
  rename_tab("s1", "w1", "a")
  want_tabs("work/a=ghostty:Big work/b=rex:t2", "a tab entry that cannot be saved")
  check(count_logged("Operation not permitted") == 1, "the failed save was not logged")
end

-- A view that fails is asked again for about 5 s, then logged; a session that is gone ends
-- it silently. Neither holds a restart recovery back.
cases.tab_sync_view_failure = function()
  start_watcher({ server_instance = "old", panes = { b1 = T1 } }, tabbed("s1", "work", { "a", "b1" }))
  check(writes_to("b1") == 1, "b1 was not recovered") -- its own entry: no view needed
  fake.fail_view.s1 = 3
  rename_tab("s1", "w1", "new")
  run_timers(fake.now + 0.5)
  want_tabs("work/a=rex:t1", "while the view fails")
  run_timers(fake.now + 1)
  want_tabs("work/a=rex:t1 work/new=rex:t1", "after the view worked")
  fake.fail_view.s1 = 100000
  rename_tab("s1", "w1", "never")
  run_timers(fake.now + 60)
  check(100000 - fake.fail_view.s1 == 20, "the view was tried " .. (100000 - fake.fail_view.s1) .. " times, want 20")
  check(count_logged("fake view failure") == 1, "the failure was logged " .. count_logged("fake view failure") .. " times")
  check(read_store().server_instance == "inst-1", "a failed sync kept the restart recovery open")
  fake.fail_view.s1, fake.logs, fake.calls = 0, {}, {}
  fake.sessions = {}
  fake.handlers.block_closed({ session_id = "s1" }, { block_id = "b1" })
  run_timers(fake.now + 60)
  check(fake.calls["view:s1"] == 1 and #fake.logs == 0, "a closed session was asked again, or logged")
end

-- Events of a session on another server are not this watcher's.
cases.tab_sync_remote = function()
  start_watcher({ panes = { b1 = T1 } }, tabbed("s1", "work", { "a", "b1" }))
  os.remove(tab_path("work", "a"))
  local ctx = { server = "mac2", session_id = "s1" }
  fake.handlers.window_label_changed(ctx, { window_id = "w1", label = "a" })
  fake.handlers.session_label_changed(ctx, { label = "work" })
  fake.handlers.block_closed(ctx, { block_id = "b9" })
  run_timers(fake.now + 20)
  check(fake.calls["view:s1"] == nil, "a session of another server was looked up")
  want_tabs("")
end

-- An event that arrives while the watcher is starting is handled once it has started.
cases.tab_sync_queued = function()
  fake.on_status = function()
    fake.on_status = nil
    rename_tab("s1", "w1", "new", 0.5)
    check(fake.calls["view:s1"] == nil, "the event was handled before the start was over")
  end
  start_watcher({ panes = { b1 = T1 } }, tabbed("s1", "work", { "a", "b1" }))
  run_timers(fake.now + 5)
  want_tabs("work/a=rex:t1 work/new=rex:t1")
end

-- Split tabs and server restarts --------------------------------------------------------

local function restart_server()
  fake.instance, fake.writes = fake.instance .. "+", {}
  load_module().watch()
  run_timers(fake.now + 60)
end
-- Closes, and opens, a pane of a window (by its place), as the server announces it.
local function close_pane(session_id, w, i)
  local b = table.remove(find_session(session_id).windows[w].layers[1].blocks, i)
  fake.handlers.block_closed({ session_id = session_id }, { block_id = b.block_id })
  run_timers(fake.now + 20)
end
local function split_pane(session_id, w, id)
  table.insert(find_session(session_id).windows[w].layers[1].blocks, term(id))
  fake.handlers.block_created({ session_id = session_id }, { block_id = id })
  run_timers(fake.now + 20)
end
-- Neither a reopened workspace nor a server restart paints anything in the tab.
local function stays_plain(block_id, tab, what)
  restart_server()
  check(writes_to(block_id) == 0 and pane_entry(block_id) == nil, what .. ": a restart gave it " .. tostring(pane_entry(block_id)))
  fake.sessions = {}
  open_session(tabbed("s9", "work", { tab, "z1" }))
  check(writes_to("z1") == 0 and pane_entry("z1") == nil, what .. ": a reopen gave it " .. tostring(pane_entry("z1")))
end

-- A tab that is split has no entry, and gets it back from the pane that is left.
cases.tab_split_forgets = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }, { "b", "b9" }))
  set("pane_theme", "s1", "b1", T1)
  set("pane_theme", "s1", "b9", BIG)
  split_pane("s1", 1, "b2")
  want_tabs("work/b=ghostty:Big", "split")
  check(pane_entry("b1") == T1, "the pane's own entry went too")
  close_pane("s1", 1, 2)
  want_tabs("work/a=rex:t1 work/b=ghostty:Big", "single again")
  -- A split tab that shares its name with another tab is not touched.
  table.insert(fake.sessions[1].windows, window("w3", { "a", "b3" }))
  split_pane("s1", 1, "b4")
  want_tabs("work/a=rex:t1 work/b=ghostty:Big", "a split tab with the name of another")
end

-- Default on the colored pane of a tab that was split later, then the other is closed.
cases.tab_split_default = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }))
  set("pane_theme", "s1", "b1", T1)
  split_pane("s1", 1, "b2")
  set("pane_theme", "s1", "b1", "default")
  close_pane("s1", 1, 2)
  stays_plain("b1", "a", "a pane that was reset")
end

-- Default in a split tab clears the tab's entry itself, before the watcher has (or without
-- one), and in the same order: tab, pane, tab.
cases.tab_split_default_alone = function()
  write_store({ sources = sources(), panes = { b1 = T1 }, tabs = { work = { a = T1 } } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1", "b2" }) }
  load_module().setup()
  local order = {}
  local function on(path, name)
    hooks.after_remove[path] = function()
      order[#order + 1] = name
      on(path, name)
    end
  end
  on(tab_path("work", "a"), "tab")
  on(DIR .. "/panes/b1", "pane")
  check(set("pane_theme", "s1", "b1", "default").tab == "a", "the result does not name the tab")
  check(table.concat(order, " ") == "tab pane tab", "the order was " .. table.concat(order, " "))
  want_tabs("")
end

-- The colored pane of a split is closed: the one that stays was never colored.
cases.tab_split_colored_closed = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }))
  set("pane_theme", "s1", "b1", T1)
  split_pane("s1", 1, "b2")
  close_pane("s1", 1, 1)
  check(writes_to("b2") == 0, "b2 was painted")
  stays_plain("b2", "a", "a pane that was never colored")
end

-- A split tab whose panes are closed one by one looks single for a moment, which saves the
-- last one's theme. When it is reopened split the entry goes, also when the server only
-- announces the session.
cases.tab_split_reopened = function()
  for _, announced in ipairs{ true, false } do
    real.exec({ "rm", "-rf", DIR })
    fake.writes = {}
    start_watcher({}, tabbed("s1", "work", { "s", "b1", "b2" }, { "k", "k1" }))
    set("pane_theme", "s1", "b2", T1)
    close_pane("s1", 1, 1)
    close_pane("s1", 1, 1)
    want_tabs("work/s=rex:t1", "closed one by one")
    local s = tabbed("s2", "work", { "s", "c1", "c2" })
    fake.sessions = { s }
    fake.handlers.session_created({}, { session = { session_id = "s2", label = "work" } })
    if announced then for _, b in ipairs{ "c1", "c2" } do fake.handlers.block_created({ session_id = "s2" }, { block_id = b }) end end
    run_timers(fake.now + 20)
    want_tabs("", "reopened split")
    close_pane("s2", 1, 2)
    stays_plain("c1", "s", "a pane of the reopened split")
  end
end

-- A server restart takes no color from a tab's name: a pane that was there before owns its
-- theme or has none. Two open sessions with one name, a plain tab renamed to a remembered
-- name, and a session theme whose name could not be read keep what they showed.
cases.tab_restart_same_name = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }), tabbed("s2", "work", { "a", "c1" }, { "z", "c2", "c3" }))
  set("pane_theme", "s2", "c1", T1)
  set("session_theme", "s1", "b1", T2)
  close_pane("s2", 2, 2) -- an unrelated pane of s2: its tabs are kept in step
  want_tabs("work/a=rex:t1", "after the other session's sync")
  restart_server()
  check(shows("b1", RACE_T2) and pane_entry("b1") == nil, "b1 lost its session's theme to the other session's tab")
  set("session_theme", "s1", "b1", "default")
  set("pane_theme", "s1", "b1", T2)
  set("pane_theme", "s1", "b1", "default")
  close_pane("s2", 2, 1)
  restart_server()
  check(writes_to("b1") == 0 and pane_entry("b1") == nil, "a reset pane took the other session's choice: " .. tostring(pane_entry("b1")))
end
cases.tab_restart_old_name = function()
  start_watcher({ session_ids = { s1 = T2 }, tabs = { work = { logs = T1 } } }, tabbed("s1", "work", { "Window 1", "b1" }))
  rename_tab("s1", "w1", "logs")
  run_timers(fake.now + 20)
  check(#fake.writes == 0, "the rename painted")
  restart_server()
  check(shows("b1", RACE_T2) and pane_entry("b1") == nil, "the pane changed color at a restart")
end
cases.tab_restart_unread_name = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }))
  set("pane_theme", "s1", "b1", T1)
  fake.fail_view.s1 = 1
  local res = set("session_theme", "s1", "b1", T2)
  check(nonempty(res.warning) and res.warning:find("tabs", 1, true), "the warning does not mention the tabs: " .. tostring(res.warning))
  fake.fail_view.s1 = 100000 -- the session's id decides: its view is not needed
  restart_server()
  check(shows("b1", RACE_T2), "the old tab theme beat the newer session theme")
end

-- The late checks hold to the same rule, on every retry too; a session announced meanwhile
-- (a workspace being opened) still uses its tabs.
cases.tab_restart_late = function()
  start_watcher({ tabs = { work = { a = T1, b = T1 } }, sessions = { work = T2 } })
  fake.instance = "new"
  load_module().watch()
  run_timers(fake.now + 1)
  local tries = 0
  fake.process.b1 = function()
    tries = tries + 1
    if tries <= 3 then return nil, "the terminal has no process yet" end
    return { child = { pid = tonumber(pid_for("b1")) } }
  end
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }) } -- restored, never announced
  run_timers(fake.now + 3)
  check(tries > 3 and shows("b1", RACE_T2) and pane_entry("b1") == nil, "a restored pane took its tab's theme")
  never_shown("b1", RACE_T1)
  open_session(tabbed("s2", "work", { "b", "c1" }))
  check(shows("c1", RACE_T1) and pane_entry("c1") == T1, "a workspace opened during the recovery did not use its tabs")
  run_timers(fake.now + 60)
  check(read_store().server_instance == "new", "server_instance not saved")
end

-- Taking back ---------------------------------------------------------------------------

-- What the watcher takes back can be replaced after it looked and before it removes it:
-- the newer choice stays, also when a still newer one is saved while it is being put back,
-- and when ln cannot put it back.
cases.tab_take_back_pane = function()
  for _, how in ipairs{ "put back", "newer still", "no ln" } do
    real.exec({ "rm", "-rf", DIR })
    start_watcher({ tabs = { work = { a = T1 } } })
    local fired
    hooks.after_ln = function() os.remove(tab_path("work", "a")) end
    hooks.before_take[DIR .. "/panes/c1"] = function()
      fired = true
      table.insert(fake.sessions[1].windows[1].layers[1].blocks, term("c2")) -- split: the pick is the pane's only
      local res = set("pane_theme", "s2", "c1", T2)
      check(res.remembered == "c1" and res.tab == nil, how .. ": the pick was not saved for the pane alone")
      if how == "newer still" then hooks.before_ln = function() write(DIR .. "/panes/c1", BIG .. "\n") end end
      if how == "no ln" then fake.fail_ln = 2 end
    end
    open_session(tabbed("s2", "work", { "a", "c1" }))
    local want = how == "newer still" and BIG or T2
    check(fired and pane_entry("c1") == want, how .. ": the newer pick was lost: " .. tostring(pane_entry("c1")))
    check(#ls(DIR .. "/.tmp") == 0, how .. ": temp files left in .tmp")
    fake.sessions, fake.fail_ln = {}, 0
  end
end
cases.tab_take_back_tab = function()
  start_watcher({ panes = { b1 = T1 }, tabs = { work = { b = BIG } } }, tabbed("s1", "work", { "a", "b1" }))
  local fired
  hooks.on_rename = function(_, to)
    if to ~= tab_path("work", "new") then return true end
    set("pane_theme", "s1", "b1", "default")
    hooks.before_take[to] = function()
      fired = true
      write(to, T2 .. "\n") -- another pane's choice for the name
    end
  end
  rename_tab("s1", "w1", "new")
  run_timers(fake.now + 1)
  check(fired, "the race did not happen")
  want_tabs("work/a=rex:t1 work/b=ghostty:Big work/new=rex:t2")
end

-- The tab's theme changes while the watcher makes it the pane's: the pane owns the new one,
-- also when that happens at the last read before the write.
cases.tab_adopt_changed = function()
  start_watcher({ tabs = { work = { a = T1 } } })
  hooks.after_ln = function() write(tab_path("work", "a"), T2 .. "\n") end
  open_session(tabbed("s2", "work", { "a", "c1" }))
  check(shows("c1", RACE_T2) and pane_entry("c1") == T2, "the pane shows the new theme but owns " .. tostring(pane_entry("c1")))
  fake.process.d1 = function()
    write(tab_path("work", "b"), T1 .. "\n") -- only now has the tab a theme
    hooks.after_ln = function() write(tab_path("work", "b"), BIG .. "\n") end
    return { child = { pid = tonumber(pid_for("d1")) } }
  end
  write(DIR .. "/session-ids/s3", T2 .. "\n")
  open_session(tabbed("s3", "work", { "b", "d1" }))
  check(shows("d1", BIG_BG) and pane_entry("d1") == BIG, "at the last read: the pane owns " .. tostring(pane_entry("d1")))
end

-- Session: Set Theme and a pane that opens while it runs --------------------------------

-- A pane that adopts its tab's theme while the action forgets the tabs is in the listing
-- the action then uses: it is cleared and painted with the others.
cases.tab_session_late_pane = function()
  start_watcher({ tabs = { work = { b = T1 } } }, tabbed("s1", "work", { "a", "b1" }))
  local inner, fired = rex.exec, false
  rex.exec = function(argv, opts)
    if not fired and argv[1] == "ls" and argv[3] == DIR .. "/tabs/work" then
      fired = true
      table.insert(fake.sessions[1].windows, window("w2", { "b", "b2" }))
      fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
      check(pane_entry("b2") == T1 and shows("b2", RACE_T1), "the pane did not adopt while the tabs were listed")
    end
    return inner(argv, opts)
  end
  local res = set("session_theme", "s1", "b1", T2)
  check(fired and res.remembered == "work" and has(res.blocks, "b2"), "the result does not list the late pane")
  check(pane_entry("b2") == nil and shows("b2", RACE_T2), "the late pane kept " .. tostring(pane_entry("b2")))
  want_tabs("")
end

-- A first listing that fails changes nothing; a second one that fails has already
-- forgotten the tabs' themes, and says so.
cases.tab_session_listing_fails = function()
  write_store({ sources = sources(), panes = { b1 = T1 }, tabs = { work = { a = T1 } } })
  fake.sessions = { tabbed("s1", "work", { "a", "b1" }) }
  load_module().setup()
  local ctx = { session_id = "s1", block_id = "b1" }
  local function fails(n)
    fake.calls = {}
    fake.list_blocks.s1 = function(i)
      if i == n then return nil, "code=unavailable: fake listing failure" end
      return { blocks = { term("b1") } }
    end
    local ok, err = run_action("session_theme", ctx, { theme = T2 })
    check(not ok and tostring(err):find("fake listing failure", 1, true), "listing " .. n .. ": " .. tostring(err))
    local d = read_store()
    check(d.panes.b1 == T1 and not (d.session_ids or {}).s1 and not (d.sessions or {}).work, "listing " .. n .. ": more was changed")
    return err
  end
  check(fails(1):find("nothing was changed", 1, true), "the first listing's error does not say nothing was changed")
  want_tabs("work/a=rex:t1", "the first listing")
  local err = fails(2)
  check(err:find("tabs were forgotten", 1, true) and err:find("nothing else was changed", 1, true), "the second listing's error: " .. err)
  want_tabs("", "the second listing")
end

-- Pane events share one sync -------------------------------------------------------------

-- Many panes closed (or opened) at once are one timer and one pass, not one each; a
-- session that is gone ends it without a word.
cases.tab_pane_events_storm = function()
  for _, kind in ipairs{ "block_closed", "block_created" } do
    real.exec({ "rm", "-rf", DIR })
    local s = tabbed("s1", "work")
    for i = 1, 40 do s.windows[i] = window("w" .. i, { "tab" .. i, "b" .. i }) end
    start_watcher({ tabs = { other = { a = T1 } } }, s)
    fake.logs, fake.timers = {}, {}
    if kind == "block_created" then s.windows = {} end -- the view does not show them yet
    for i = 1, 40 do fake.handlers[kind]({ session_id = "s1" }, { block_id = "b" .. i }) end
    check(#fake.timers == 1, kind .. ": 40 events made " .. #fake.timers .. " timers")
    rex.after(1.01, function() fake.sessions = {} end)
    run_timers(fake.now + 20)
    check((fake.calls["view:s1"] or 0) <= 6, kind .. ": 40 events made " .. tostring(fake.calls["view:s1"]) .. " view calls")
    check(#fake.timers == 0 and #fake.logs == 0, kind .. ": timers are left, or a gone session was logged: " .. tostring(fake.logs[1]))
  end
end

-- The last event of a pane counts: a moved pane is closed, then created with the same id,
-- so the view is only used once it has the pane again.
cases.tab_pane_events_last_wins = function()
  start_watcher({ panes = { b1 = T1 }, tabs = { other = { a = T1 } } }, tabbed("s1", "work", { "a", "b1", "b2" }))
  local s = fake.sessions[1]
  table.remove(s.windows[1].layers[1].blocks) -- on its way to a tab of its own
  fake.handlers.block_closed({ session_id = "s1" }, { block_id = "b2" })
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  rex.after(1.1, function() table.insert(s.windows, window("w2", { "b", "b2" })) end)
  run_timers(fake.now + 1)
  want_tabs("other/a=rex:t1", "while the pane is in neither tab")
  run_timers(fake.now + 1)
  want_tabs("other/a=rex:t1 work/a=rex:t1", "after the view has it again")
  check(#fake.timers == 0, "a timer is left")
end

-- A pane that never shows up in the view (detached) is waited for, then left out: no
-- warning, and the rest is kept in step.
cases.tab_pane_events_detached = function()
  local s = tabbed("s1", "work", { "a", "b1", "b2" })
  start_watcher({ panes = { b1 = T1 }, tabs = { other = { a = T1 } } }, s)
  fake.logs = {}
  s.blocks = { term("d1") }
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "d1" })
  table.remove(s.windows[1].layers[1].blocks)
  fake.handlers.block_closed({ session_id = "s1" }, { block_id = "b2" })
  run_timers(fake.now + 20)
  want_tabs("other/a=rex:t1 work/a=rex:t1")
  check(#fake.logs == 0, "logged: " .. tostring(fake.logs[1]))
  check(#fake.timers == 0, "a timer is left")
end

-- A split is seen on the first view that shows it, also while the batch still waits for a
-- pane that never shows up: the colored pane can be closed before that wait is over.
cases.tab_split_detached_delays = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }))
  set("pane_theme", "s1", "b1", T1)
  local s = fake.sessions[1]
  s.blocks = { term("d1") }
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "d1" })
  run_timers(fake.now + 0.3)
  table.insert(s.windows[1].layers[1].blocks, term("b2"))
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  run_timers(fake.now + 1)
  want_tabs("", "split, while the detached pane is waited for")
  close_pane("s1", 1, 1)
  want_tabs("", "the plain pane that is left")
end

-- Floating terminals ----------------------------------------------------------------------

-- Opens a floating terminal over a tab, as the server announces it.
local function open_float(session_id, w, id)
  float_over(find_session(session_id), w, id)
  fake.handlers.block_created({ session_id = session_id }, { block_id = id })
  run_timers(fake.now + 2)
end

-- The workspaces window floats over the active tab. The tab under it keeps its entry when
-- Save & Close is chosen there: the session is destroyed with the window, or just after it.
cases.tab_float_save_close = function()
  for _, first in ipairs{ false, true } do
    real.exec({ "rm", "-rf", DIR })
    fake.writes = {}
    start_watcher({}, tabbed("s1", "work", { "a", "b1" }, { "b", "b2" }))
    set("pane_theme", "s1", "b1", T1)
    set("pane_theme", "s1", "b2", T2)
    open_float("s1", 1, "f1")
    want_tabs("work/a=rex:t1 work/b=rex:t2", "with the window open")
    if first then fake.sessions[1].windows[1].layers[2] = nil else fake.sessions = {} end
    fake.handlers.block_closed({ session_id = "s1" }, { block_id = "f1" })
    run_timers(fake.now + 0.1)
    fake.sessions = {}
    run_timers(fake.now + 1)
    open_session(tabbed("s2", "work", { "a", "c1" }, { "b", "c2" }))
    check(shows("c1", RACE_T1) and shows("c2", RACE_T2), "a tab lost its theme, window closed first: " .. tostring(first))
  end
end

-- A tab with one tiled terminal is usable whatever floats over it: a pick is saved for it,
-- a reopened one is adopted, and the watcher keeps it in step. The floating terminal itself
-- gets its session's theme, never the tab's, and its own theme is not the tab's.
cases.tab_float_usable = function()
  local s = float_over(float_over(tabbed("s1", "work", { "a", "b1" }), 1, "f1"), 1, "f2")
  start_watcher({ panes = { b1 = T1, f1 = BIG } }, s)
  want_tabs("work/a=rex:t1", "the watcher's start")
  check(set("pane_theme", "s1", "b1", T2).tab == "a", "the pick was not saved for the tab")
  want_tabs("work/a=rex:t2", "a pick")
  check(set("pane_theme", "s1", "f2", T1).tab == nil, "the floating terminal's pick names a tab")
  want_tabs("work/a=rex:t2", "a pick in the floating terminal")
  check(set("pane_theme", "s1", "b1", "default").tab == "a", "default did not forget the tab")
  want_tabs("", "default")
  fake.sessions = {}
  write(DIR .. "/sessions/work", BIG .. "\n")
  write(tab_path("work", "a"), T1 .. "\n")
  write(tab_path("work", "b"), T1 .. "\n")
  open_session(float_over(float_over(tabbed("s2", "work", { "a", "c1" }, { "b" }), 1, "g1"), 2, "g2"))
  check(shows("c1", RACE_T1) and pane_entry("c1") == T1, "the tab's terminal did not adopt its theme")
  for _, id in ipairs{ "g1", "g2" } do
    check(shows(id, BIG_BG) and pane_entry(id) == nil, id .. ", floating, owns " .. tostring(pane_entry(id)))
    never_shown(id, RACE_T1)
  end
  want_tabs("work/a=rex:t1 work/b=rex:t1", "after the reopen")
end

-- Two tiled terminals are a split, also under a floating one. A floating terminal that
-- appears is in the view like any other: one look is enough.
cases.tab_float_split = function()
  start_watcher({}, tabbed("s1", "work", { "a", "b1" }))
  set("pane_theme", "s1", "b1", T1)
  float_over(fake.sessions[1], 1, "b9")
  write(DIR .. "/panes/b9", BIG .. "\n") -- its own entry: no view is needed to theme it
  fake.calls = {}
  fake.handlers.block_created({ session_id = "s1" }, { block_id = "b9" })
  run_timers(fake.now + 20)
  check(fake.calls["view:s1"] == 1, "the view was asked " .. tostring(fake.calls["view:s1"]) .. " times, want 1")
  want_tabs("work/a=rex:t1", "a floating terminal")
  split_pane("s1", 1, "b2")
  want_tabs("", "split under it")
end

-- A pane announced while the watcher starts is new, although the start listing has it: a
-- workspace being opened, or a tab opened in a restored session, uses its tab's theme. One
-- that no event named is restored.
cases.tab_restart_queued = function()
  local fired
  fake.on_status = function()
    fake.on_status = nil
    fired = true
    fake.handlers.session_created({}, { session = { session_id = "s2", label = "work" } })
    fake.handlers.block_created({ session_id = "s1" }, { block_id = "b2" })
  end
  start_watcher({ server_instance = "old", tabs = { work = { a = T1 }, home = { a = T1, b = T1 } }, sessions = { work = T2, home = T2 } },
    tabbed("s1", "home", { "a", "b1" }, { "b", "b2" }), tabbed("s2", "work", { "a", "c1" }))
  run_timers(fake.now + 60)
  check(fired, "nothing was announced while the watcher started")
  check(shows("c1", RACE_T1) and pane_entry("c1") == T1, "the announced session did not use its tab")
  check(shows("b2", RACE_T1) and pane_entry("b2") == T1, "the announced pane did not use its tab")
  check(shows("b1", RACE_T2) and pane_entry("b1") == nil, "a restored pane took its tab's theme")
  for _, id in ipairs{ "b1", "b2", "c1" } do check(writes_to(id) == 1, id .. " was painted " .. writes_to(id) .. " times") end
  check(read_store().server_instance == "inst-1", "server_instance not saved")
  want_tabs("home/a=rex:t1 home/b=rex:t1 work/a=rex:t1", "a restored pane's tab keeps its entry")
end

local run = cases[CASE]
if not run then error("unknown case: " .. CASE, 0) end
fixtures()
run()
print("ok " .. CASE)
