-- pane-theme.lua: per-pane and per-session terminal color themes.
--
-- Loaded from init.lua with require("pane-theme").setup{}, which registers
-- the actions (a second setup call is ignored). setup{ watcher = "freebsd" }
-- selects the FreeBSD service instead of launchd for Restart Auto-Apply.
-- Theme folders are configured in the store's sources.json (below).
--
--   Pane: Set Theme...             applies a theme to the focused terminal block,
--                                  and remembers it for that block and its tab
--   Session: Set Theme...          applies a theme to every terminal block in the
--                                  session, and remembers it for the session
--   Pane: Add Theme to Favorites   adds the focused pane's current theme to the
--                                  favorites (below); args { theme = "<id>" } adds
--                                  that theme instead
--   Pane: Remove Theme from Favorites...  picks one of the favorites to remove;
--                                  args { theme = "<id>" } skips the picker
--   Pane Theme: Restart Auto-Apply restarts the auto-apply watcher (below)
--
-- All the actions hand a session that lives on another server (ctx.server is
-- set) to the same-named action on that server (client.action through
-- rex.server, args passed through), and return its result: colors are written to
-- the pane's tty device, which only exists on the machine that runs the pane.
-- Nothing is looked up or written here first; the remote action shows its own
-- picker. pane-theme must be installed on that host; if the hand-off fails the
-- action says so. Restart Auto-Apply from a remote pane restarts that host's
-- watcher.
--
-- The picker (both Set Theme actions) lists, in this order, each theme once:
--   1. the current theme, when it is known: subtitle "Current . pane",
--      "Current . tab", "Current . session" or "Current . session name", by where the
--      store found it (see Precedence below; Session: Set Theme looks only at the
--      session's id and label). Picking it applies it again. A theme set by hand, outside this
--      module (an escape sequence typed in the pane, another tool), is unknown to
--      the store: then nothing is marked as current, and Favorites says it can't
--      tell which theme the pane has.
--   2. the favorites, newest first, with the star icon and the detail "favorite"
--      ("current . favorite" for the current theme when it is a favorite too). A
--      favorite that no longer resolves (its theme file is gone) is skipped, with a
--      warning in the action's result (see Warnings below); Remove Theme from
--      Favorites still lists it.
--   3. Default, then the Rex themes (tag icon), then the Ghostty themes.
-- The star icon therefore means favorite and nothing else.
--
-- Theme sources: Rex's built-in themes (themes.json) and Ghostty's theme files.
-- A source that is missing is skipped, with a warning in the action's result.
--   * Rex themes carry no 256-color palette, only the 16 "ansi" entries, so
--     those 16 are applied and colors 16-255 stay at the terminal default.
--   * "cursor-text" (Ghostty) has no standard OSC sequence and is not applied.
--
-- Warnings: rex.log does nothing while an action runs or the configuration loads (Rex's
-- "Where Each Function Works"); only the watcher's log records. So what the user must
-- act on is collected by the action (notice) and returned as its result's warning, or
-- after its error when the action fails (fail_with, every error): a theme source that
-- is missing, unusable or not a path, a store entry that is empty or cannot be read, a
-- favorite with no valid time or without its theme, a current theme that is gone, an
-- entry skipped at import, a legacy file that changed, a store that cannot be used
-- (shown by the picker too), a session name that cannot be read, a tab whose theme
-- could not be saved or forgotten, a picker that failed. An action that is cancelled
-- returns nothing, unless there is a warning. The theme list keeps what building it
-- found, so every action that uses it reports the same. A condition the log has is logged
-- once per process; every action that meets it reports it. The watcher has no result: for
-- it the log is the report.
--
-- Store: the folder pane-themes.d in Rex's configuration folder ($XDG_CONFIG_HOME/rex,
-- else ~/.config/rex), one small file per remembered entry, created on the first
-- write. REX_PANE_THEME_STORE names the legacy file instead (see Migration below);
-- the folder is that path with its .json replaced by .d (or with .d appended).
--   panes/<key>        block id -> theme id
--   session-ids/<key>  session id -> theme id
--   sessions/<key>     session label -> theme id
--   tabs/<key>/<key>   session label, then tab label -> theme id
--   favorites/<key>    theme id -> its stamp: the time it was added, or one more than
--                      the newest stamp when that is not earlier, but never above
--                      4102444800 (2100-01-01): at that stamp a new favorite ties with
--                      the newest, and ties sort by key. A stamp that is not an
--                      integer from 0 to 4102444800 is ignored.
--   server-instance    the instance id of the Rex server last seen
--   recovered          while a server restart is handled: its instance id, then one
--                      line per block done (encoded like a key); not an entry (see
--                      load_progress), removed once the instance is saved
--   legacy-imported.json  an exact copy of the legacy file the migration imported
--   sources.json       { "rex_themes": "<path to themes.json>",
--                        "ghostty_themes": "<path to a Ghostty themes directory>" },
--                      read by the configuration and the watcher, never written
--                      (except by the migration); each entry is tried before the
--                      built-in candidate paths
--   .tmp/              temp files for the writes
-- A file holds its value and a newline. A reader drops that one newline (and a \r
-- before it) and nothing else, so a theme id may hold spaces; an empty file counts as
-- absent, and so does an unreadable one for an action (both are reported; the watcher
-- logs them once). The watcher takes an unreadable entry as "cannot tell" and tries
-- again, never falling back to a lower one. <key> is the key with every byte outside
-- [a-z0-9_-] written as %XX (uppercase hex): uppercase letters too, since the Macs'
-- file systems ignore case, and "." and "%", so no name is ".", ".." or hidden. A
-- key longer than 240 bytes once encoded is refused with an error naming it, and
-- nothing is written. Every file is optional.
-- Favorites are listed newest first by their time, ties by key; adding one already
-- there leaves its file alone, so it keeps its place. A lookup reads its one file;
-- only the favorites (the pickers, Remove Theme from Favorites) and Session: Set Theme
-- (one session label's tabs) list a folder.
-- What is remembered: Pane: Set Theme remembers the block and, when the tab is usable
-- (below), the tab; Session: Set Theme remembers the session by id and, when it has one,
-- by label, and forgets the entries of that session's blocks (it just recolored them) and
-- every tab entry under its label. Choosing "default" forgets the entry (for a block: its
-- own and its tab's, unless another tab of the session has the same label; for a session:
-- its id, its label, its label's tabs and its blocks' entries).
-- Precedence for a pane: its own entry, then its tab's (a usable one, and not when a server
-- restart brought the pane back, see Server restarts), then its session's id, then its
-- session's label, then nothing.
-- Usable tab: the session and the tab both have a label, the tab holds exactly one
-- terminal block, and no other tab of the session has its label. Floating terminals do not
-- count: they have no tab, and a tab is neither split nor changed by one over it (the
-- rex-workspaces window is one).
-- Then the two labels say which pane is meant. In any other tab a pane's theme is not
-- remembered by label, and a tab entry is not used. A tab that is split loses its entry
-- (see Auto-apply), since the pane that is left later may be another one; a tab reopened
-- split takes its session's theme.
-- Ids and labels: a session id and a block id survive a Rex server restart and
-- a rename, so those entries follow the session when its label changes. The label
-- entries, the session's and the tabs', are the keys rex-workspaces needs, because it
-- opens a NEW session (new ids) with the workspace's session and tab names each time.
-- Sessions that share a label share its theme and its tabs' themes: with two of them open,
-- a tab's entry forgotten in one is saved again by a pane of the other, and a workspace
-- opened later under that name gets it (panes that are open do not). Renaming a session
-- does not carry its own label entry over; the watcher saves the tab entries again under
-- a new session or tab name (see Auto-apply) and leaves the old name's, so a new tab
-- opened under a remembered name gets that theme.
--
-- The server's actions and the watcher each read their own environment, so a store chosen
-- by REX_PANE_THEME_STORE or by an absolute XDG_CONFIG_HOME (other than ~/.config) is
-- reported by the process that uses it: the store actions add store_notice to a successful
-- result (not to a cancelled action, a hand-off to another server, or Restart Auto-Apply),
-- and the watcher logs it once at start. It names the variable, never the path, and does not
-- say the other process differs: it cannot tell.
--
-- Writes: the value goes to a unique file in .tmp/, then os.rename puts it in place,
-- so a reader sees the old value or the new one, never part of one. Forgetting
-- removes the file (a missing one is fine). Writers never coordinate: there is no
-- lock. Two writers on different entries cannot affect each other; on the same
-- entry the later rename wins. Pane: Set Theme writes the block's entry, then the tab's;
-- "default" clears the tab's, the block's, and the tab's again (see remember_pane), and a
-- tab that fails, or cannot be told, is a warning: the block's entry stands. A tab renamed
-- just while "default" runs can keep the theme under its new name. Session: Set Theme
-- forgets its label's tab entries and only then lists the blocks it is for, so one that
-- opens meanwhile and takes its tab's old theme is among them. Then it writes its session
-- entries, and forgets the tab entries, its blocks' and the tabs' again, each as its own
-- file operation, in that order, before it colors any pane; a label too long to store is skipped (the id holds the
-- theme, and the action's result has a warning saying so), and so is one that cannot
-- be read. Both Set Theme actions then color each pane from its process lookup, which
-- can take a while, and another action can run meanwhile: right before each write
-- they read again the pane's own entry and (unless that entry is Pane: Set Theme's
-- own saved theme) its session's id entry, and write only while those still hold what
-- this action left; a pane where another choice was made meanwhile is left to it, not
-- written, and listed in the result's skipped, and one whose entry cannot be read is
-- not written and fails the action (see observe; "default" is not a durable choice).
-- What remains between that read and the write is uncoordinated: no lock, by design.
-- The watcher takes back an entry it made itself (see adopt and sync_tab) by moving it to
-- .tmp/ and reading it there; one that is another choice goes back, unless a newer one is
-- in its place (see take_back).
-- These steps are not one transaction: a process killed in the middle can leave some
-- entries old, and running the action again settles them. A temp file is left in
-- .tmp/ only by a writer killed between its write and its rename; a process's first
-- write removes .tmp/ files and pane-themes.d.migrating-* folders older than 600 s:
-- find selects them and passes each path straight to rm.
-- Migration: the first store access of a process (an action or the watcher) when the
-- folder does not exist imports the legacy file, pane-themes.json (one JSON document,
-- before 0.10.0). The folder is built under a unique sibling,
-- pane-themes.d.migrating-<unique>, with legacy-imported.json (the bytes it read),
-- then renamed into place; a process that finds the folder there first (another one
-- won) removes its own copy and uses that one. The legacy file is never renamed or
-- changed, so an older pane-theme (a rollback, a downgrade) still finds it as it was.
-- Entries that cannot be stored (a key too long) are skipped and reported by kind and
-- key (the result of the action that imports, and the log); favorites keep their order. A legacy file that cannot be parsed is not
-- imported: a copy is saved beside it as pane-themes.json.corrupt-<time> (once per
-- process), and every use of the store reports the error until it is fixed or
-- removed. Once the folder exists the legacy file is never read: each process
-- compares it with legacy-imported.json once, at its first store access, and warns
-- once when they differ (an older pane-theme wrote it since), or when there is no copy
-- (the folder was made without an import): in the result of the first action of an
-- Rex server process, in the log of the watcher.
--
-- Auto-apply: a new terminal block with a remembered theme (see Precedence) gets
-- that theme: a tab's when a workspace is opened again, else its session's. A theme that
-- comes from the tab becomes the block's own entry first, so the pane keeps it when it is
-- renamed, split or restarted later. The watcher also keeps the tab entries in step: at
-- its start, and when a tab or a session is renamed or a block appears or closes, each
-- usable tab whose block has its own entry gets the same theme, and a split tab with a
-- label of its own loses its entry. A usable tab whose block has none is left alone.
-- The configuration file is never sent events, so this runs as a
-- separate process. On macOS, a launchd agent keeps one `rex do --all` watcher
-- (M.watch below) alive:
--   plist:    ~/Library/LaunchAgents/local.rex.pane-theme-watch.plist
--   label:    local.rex.pane-theme-watch
--   log:      ~/Library/Logs/rex-pane-theme-watch.log
--   install:  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.rex.pane-theme-watch.plist
--   uninstall: launchctl bootout gui/$(id -u)/local.rex.pane-theme-watch
--              rm ~/Library/LaunchAgents/local.rex.pane-theme-watch.plist
-- The plist runs: <rex cli> --autostart=false do --all -e
--   "package.path = '<this dir>/?.lua;' .. package.path; require('pane-theme').watch()"
-- with KeepAlive set to PathState on the server socket (~/Library/Application
-- Support/rex/server.sock) and ThrottleInterval 10. launchd starts the watcher
-- when the socket appears and restarts it (at most every 10 s) whenever it exits
-- while the socket is there; it does not stop a running watcher when the socket
-- goes away, but the watcher exits by itself when the server does. launchd may
-- still start it with no socket (KeepAlive implies a speculative launch at load,
-- and launchctl kickstart ignores launch conditions); --autostart=false is what
-- guarantees that such a run never starts a server: it finds none and exits. The
-- watcher acts only on the local server it connects to.
-- Edits to this file reach the watcher after "Pane Theme: Restart Auto-Apply".
-- The watcher counts a block as seen once a listing has shown what kind it is; a
-- block_created whose listing fails is looked for again for about 5 s, and a new
-- session is listed for 5 s so that panes listed late are themed too. Events that
-- arrive while the watcher is starting wait until it has its snapshot and has decided
-- whether the server restarted.
-- Writes to a pane run in a child process with a 2 s timeout: a pane whose output
-- is stopped (Ctrl-S) blocks every writer once about 1 KB is queued. The watcher
-- reads a pane's theme again right before it writes (after the process lookup), so
-- a theme an action set or forgot meanwhile wins (see apply_remembered).
-- Limits: a tab with several terminals, or with a name another tab of the session has, is
-- not remembered by name. A session or tab that cannot be read is tried again for about
-- 5 s, and the block then gets no theme rather than a lower entry's.
-- The watcher knows a block by its id, from when it starts. A session
-- that Rex held for undo across a watcher restart and then restored (the server
-- announces only session_created) is treated as new and gets the remembered
-- theme once.
--
-- Server restarts: the colors live in the running terminals, so a restarted
-- server comes back with every pane at its default colors although the
-- sessions and their ids are restored. At start the watcher reads the server's
-- instance_id (server.status; a new server process has a new one) and compares
-- it with the store's server-instance.
--   * Different, or none saved yet: the server restarted. Every existing
--     terminal block gets its remembered theme by the precedence above, but never
--     its tab's: a block that took its theme from its tab has it as its own entry, so a
--     tab entry without one is another block's (a block with nothing remembered is left
--     alone). The late checks below do the same. A block whose creation, or whose
--     session's, was announced while the watcher was starting is new, although the first
--     listing has it. Sessions the server restores after the watcher started are announced
--     as new and are themed like any new session, by their tabs too. A workspace opened
--     before the watcher runs is not told from a restored session, so it reopens without
--     its tabs' themes that time; their entries stay. The watcher may start while the server is still
--     restoring (it starts as soon as the socket appears), so it also lists
--     the server again 3 s and 10 s later and themes any block it has not
--     seen. The new instance is saved only when all of that is done (every
--     apply and listing in flight finished, both late checks listed the
--     server, no pane given up on); a watcher stopped before then, a late
--     check that failed, a pane still unready after its last try, a pane
--     whose theme still could not be told (the store unusable, an entry or
--     the session's name unreadable, the theme unresolvable: never taken for
--     "nothing remembered"), or a pane whose write timed out (not one that was closed,
--     whose session was closed, or whose program exited) leaves the old one,
--     and the next watcher start handles the restart again. That start skips
--     the blocks the earlier ones were done with for the same instance (the
--     store's recovered file), so a pane already recovered is not recolored.
--   * Equal: only the watcher restarted. Existing panes are left alone.
-- Either way, every existing block is marked as seen afterwards.
-- Store entries are never pruned. A listing can miss living panes and sessions
-- (the script is attached a moment after it loads, a session held for undo is
-- hidden for up to 600 s with its id kept, a theme can be saved after the
-- listing), and none of Rex's events proves a block or session is gone for
-- good: a moved window sends block_closed and then block_created with the same
-- ids, an undone session_destroyed brings the session back with its id, and a
-- server stop closes every block although the sessions come back with their
-- ids. An entry of a closed pane costs a small file and is never used.
-- A block you reset with Pane: Set Theme to "default" drops its own entry, so after a
-- server restart it takes its session's theme.

local HOME = os.getenv("HOME") or ""
local TERMINAL = "com.superlogical.terminal"
local AGENT_LABEL = "local.rex.pane-theme-watch"
local AGENT_PLIST = "~/Library/LaunchAgents/" .. AGENT_LABEL .. ".plist"

-- Candidate locations, first match wins. A "sources" entry goes first.
local REX_APPS = { HOME .. "/Applications/Rex.app", "/Applications/Rex.app" }
local REX_THEMES_REL = "/Contents/Resources/SuperUI_SuperDesignTokens.bundle/Contents/Resources/themes.json"
local GHOSTTY_DIRS = {
  HOME .. "/Applications/Ghostty.app/Contents/Resources/ghostty/themes",
  "/Applications/Ghostty.app/Contents/Resources/ghostty/themes",
  "/usr/share/ghostty/themes",
  "/usr/local/share/ghostty/themes",
}

-- The legacy data file: REX_PANE_THEME_STORE when it is set, else pane-themes.json in
-- Rex's configuration folder, found as Rex finds init.lua ($XDG_CONFIG_HOME/rex, else
-- ~/.config/rex). Never beside this file, so a module loaded from a checkout keeps no
-- per-machine state in it. The store is the folder beside it (STORE_DIR). The second
-- result names the variable that chose the path, nil for the default.
local function store_path()
  local override = os.getenv("REX_PANE_THEME_STORE")
  if override and override ~= "" then return override, "REX_PANE_THEME_STORE" end
  local xdg = os.getenv("XDG_CONFIG_HOME")
  if xdg and xdg:sub(1, 1) == "/" then return xdg .. "/rex/pane-themes.json", "XDG_CONFIG_HOME" end
  return HOME .. "/.config/rex/pane-themes.json"
end
local STORE_PATH, STORE_VIA = store_path()
local STORE_DIR = (STORE_PATH:match("^(.*)%.json$") or STORE_PATH) .. ".d"
local TMP_DIR = STORE_DIR .. "/.tmp"
local SOURCES_PATH = STORE_DIR .. "/sources.json"
local INSTANCE_PATH = STORE_DIR .. "/server-instance"
local PROGRESS_PATH = STORE_DIR .. "/recovered" -- restart recovery's progress (see load_progress)
local IMPORTED_PATH = STORE_DIR .. "/legacy-imported.json" -- the legacy bytes the migration imported
-- What a process says when its store is not the ordinary one (HOME/.config/rex/pane-themes.json,
-- so a variable that only spells that out says nothing): the server's actions as store_notice
-- in their result, the watcher once in its log. It names the variable, never the path, the
-- value or the home, and claims nothing about the other process, whose store it cannot see.
local STORE_NOTICE = nil
if STORE_VIA and STORE_PATH ~= HOME .. "/.config/rex/pane-themes.json" then
  STORE_NOTICE = STORE_VIA .. " selects this process's store. Auto-apply works only when the Rex server and the"
    .. " watcher select the same store, so the process settings that choose it must match in both; this"
    .. " notice does not mean they differ"
  if STORE_PATH:sub(1, 1) ~= "/" then
    STORE_NOTICE = STORE_NOTICE .. ". The value is a relative path, so it follows this process's working directory"
  end
end
local KEY_MAX = 240 -- bytes of an encoded key
local STAMP_MAX = 4102444800 -- 2100-01-01: a larger favorite stamp is corrupt, not a time

local function exists(path)
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

local function read_file(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local text, rerr = f:read("*a")
  f:close()
  return text, rerr
end

-- Writes text to path, checking the write and the close. Returns nil or an error message.
local function write_file(path, text)
  local f, err = io.open(path, "wb")
  if not f then return "cannot write " .. path .. ": " .. tostring(err) end
  local ok, werr = f:write(text)
  local closed, cerr = f:close()
  if not ok then return "cannot write " .. path .. ": " .. tostring(werr) end
  if not closed then return "cannot write " .. path .. ": " .. tostring(cerr) end
  return nil
end

local function no_such_file(err) return tostring(err):lower():find("no such file", 1, true) ~= nil end

-- Whether path is a directory (Rex's io.open opens one; reading it fails).
local function is_dir(path)
  local f = io.open(path, "rb")
  if not f then return false end
  local data, err = f:read(1)
  f:close()
  return data == nil and tostring(err):find("is a directory", 1, true) ~= nil
end

local own_pid = nil
local function process_id()
  if own_pid == nil then
    local r = rex.exec({ "sh", "-c", "echo $PPID" })
    own_pid = r and r.ok and r.stdout:match("%d+") or "0"
  end
  return own_pid
end

-- A random number for unique names. Seeded once, with the pid mixed in, so two
-- processes that start in the same second do not draw the same numbers.
local seeded = false
local function random_id()
  if not seeded then
    seeded = true
    math.randomseed(os.time() + math.floor(os.clock() * 1e6) + (tonumber(process_id()) or 0))
  end
  return math.random(0, 2 ^ 30)
end

-- A name no other process (the server's actions, the watcher) or earlier call uses.
local function unique_name()
  return string.format("%s.%d.%d", process_id(), os.time(), random_id())
end

-- The store ---------------------------------------------------------------------
-- See "Store" in the header.

local SUBDIRS = { panes = "panes", session_ids = "session-ids", sessions = "sessions", favorites = "favorites" }
local WHAT = { panes = "pane", session_ids = "session id", sessions = "session name", favorites = "favorite",
  tabs = "tab name" }

-- Uppercase letters are encoded too: the Macs' file systems ignore case, so "Work"
-- and "work" would otherwise be one file. With "%" always encoded, two names can
-- differ only inside %XX escapes, whose hex digits are always uppercase.
local function encode_key(key)
  return (key:gsub("[^a-z0-9_%-]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function decode_key(name)
  return (name:gsub("%%([0-9A-Fa-f][0-9A-Fa-f])", function(h) return string.char(tonumber(h, 16)) end))
end

-- The file name of a key, or nil and an error message.
local function file_name(kind, key)
  if type(key) ~= "string" or key == "" then return nil, "cannot store a " .. WHAT[kind] .. " without a name" end
  local name = encode_key(key)
  if #name > KEY_MAX then
    return nil, "cannot store the " .. WHAT[kind] .. " " .. key .. ": its file name would be " .. #name
      .. " bytes, more than " .. KEY_MAX
  end
  return name
end

-- The folder of the tab entries of a session label, or nil and an error message.
local function tabs_dir(dir, label)
  local name, err = file_name("sessions", label)
  if not name then return nil, err end
  return dir .. "/tabs/" .. name
end

-- The path of an entry inside the folder dir, or nil and an error message. The key of a
-- "tabs" entry is a tab: { session = <session label>, label = <tab label> }.
local function entry_path(dir, kind, key)
  local parent, perr = dir .. "/" .. tostring(SUBDIRS[kind]), nil
  if kind == "tabs" then
    parent, perr = tabs_dir(dir, key.session)
    if not parent then return nil, perr end
    key = key.label
  end
  local name, err = file_name(kind, key)
  if not name then return nil, err end
  return parent .. "/" .. name
end

-- Problems the user must act on. rex.log does nothing while an action runs (Rex's
-- "Where Each Function Works"), so an action collects them (start_notices) and puts
-- them in its result's warning (with_warning); the watcher, which has no result, only
-- logs. notice logs the problem and adds it to the list of the action that is running
-- it, once.
-- An action can be suspended while it waits for the server, and another one can run
-- meanwhile, so there is no "current list": each action's list is kept under the
-- coroutine it runs in, and a call adds to the list of the coroutine that makes it.
-- Lua 5.1 has no coroutine in its main thread (coroutine.running() is nil there), so
-- that thread's lists are kept under MAIN; nothing else can run in it while an action
-- waits. Code with no list (the watcher) only logs. The keys are weak: a coroutine
-- that ended (or failed) takes its list with it.
local MAIN = {}
local lists = setmetatable({}, { __mode = "k" })

local function current() return coroutine.running() or MAIN end

local function start_notices()
  local list = {}
  lists[current()] = list
  return list
end

-- The running action's list, or nil.
local function running_list() return lists[current()] end

local function add_notice(list, msg)
  for _, m in ipairs(list) do
    if m == msg then return end
  end
  list[#list + 1] = msg
end

local function notice(msg)
  rex.log("warn", "pane-theme: " .. msg)
  local list = running_list()
  if list then add_notice(list, msg) end
end

-- The action is done with its list (it returns, or fails, with what is in it).
local function end_notices(list)
  if lists[current()] == list then lists[current()] = nil end
end

-- The result of a store action with its store_notice, when it has one (see STORE_NOTICE).
-- Only a table: an action that was cancelled returns nothing, and stays that way.
local function with_store_notice(result)
  if STORE_NOTICE and type(result) == "table" then result.store_notice = STORE_NOTICE end
  return result
end

-- The result with the warning of an action's notices (and its own warning, first),
-- made when there is a warning and the action returned none; unchanged otherwise.
local function with_warning(result, list, own)
  end_notices(list)
  local parts = { own }
  for _, m in ipairs(list) do parts[#parts + 1] = m end
  if #parts == 0 then return result end
  result = result or {}
  result.warning = table.concat(parts, "; ")
  return result
end

-- Raises msg with the action's notices after it, so what the action found is not
-- lost when it fails (every error an action raises goes through here). A notice that
-- only repeats the error (it holds it, or the error holds it) is left out.
local function fail_with(msg, list)
  end_notices(list)
  local parts = { msg }
  for _, m in ipairs(list) do
    if not (m:find(msg, 1, true) or msg:find(m, 1, true)) then parts[#parts + 1] = m end
  end
  error(table.concat(parts, "; "), 0)
end

-- The log gets a condition once per process; every action that meets it reports it.
local warned = {}
local function warn_once(key, msg)
  if not warned[key] then
    warned[key] = true
    rex.log("warn", "pane-theme: " .. msg)
  end
  local list = running_list()
  if list then add_notice(list, msg) end
end

-- The value in a store file (its text without one trailing newline, and a \r before
-- it; theme ids can hold spaces), or nil when there is none. An empty or unreadable
-- file counts as absent and is logged once.
local function value_of(path, text)
  local v = text:match("^(.-)\r?\n$") or text
  if v == "" then
    warn_once(path, "ignoring " .. path .. ": it is empty")
    return nil
  end
  return v
end

local function read_value(path)
  local text, err = read_file(path)
  if not text then
    if not no_such_file(err) then warn_once(path, "ignoring " .. path .. ": " .. tostring(err or "cannot be read")) end
    return nil
  end
  return value_of(path, text)
end

-- Like read_value, for the watcher, which must not take a file it could not read for
-- one that is not there: returns the value, nil when there is none (no file, or an
-- empty one, as for read_value), or nil and an error message when the file could not
-- be opened or read.
local function read_entry(path)
  local text, err = read_file(path)
  if not text then
    if no_such_file(err) then return nil end
    return nil, "cannot read " .. path .. ": " .. tostring(err or "unknown error")
  end
  return value_of(path, text)
end

-- Removes leftovers of killed writers: files in TMP_DIR and migrating folders beside
-- STORE_DIR whose modification time is more than 600 s old. find selects them (one
-- level down, by type and, for folders, by name) and hands each path straight to rm,
-- so no name is ever parsed back from its output (a name can hold a newline). A live
-- writer's or migration's files are younger.
local function remove_leftovers()
  rex.exec({ "find", TMP_DIR, "-mindepth", "1", "-maxdepth", "1", "-type", "f", "-mmin", "+10",
    "-exec", "rm", "-f", "--", "{}", "+" })
  local parent, base = STORE_DIR:match("^(.*)/([^/]+)$")
  if not parent then return end
  local pattern = (base:gsub("[%[%]%*%?\\]", "\\%0")) .. ".migrating-*"
  local r = rex.exec({ "find", parent, "-mindepth", "1", "-maxdepth", "1", "-type", "d", "-name", pattern, "-mmin", "+10",
    "-print", "-exec", "rm", "-rf", "--", "{}", "+" })
  if r and r.stdout and r.stdout ~= "" then -- the names, for the log only
    rex.log("info", "pane-theme: " .. (r.ok and "removed" or "could not remove all of")
      .. " these leftovers of killed migrations: " .. (r.stdout:gsub("\n$", "")))
  end
end
local leftovers_removed = false -- once per process, at its first write or its migration

-- Writes value (one line) to a unique temp file in TMP_DIR, made with dir when it is
-- missing. Returns its path, or nil and an error message.
local function write_temp(dir, value)
  if not leftovers_removed then
    leftovers_removed = true
    remove_leftovers()
  end
  local tmp = TMP_DIR .. "/" .. unique_name()
  local err = write_file(tmp, value .. "\n")
  if err then
    os.remove(tmp)
    rex.exec({ "mkdir", "-p", TMP_DIR, dir })
    err = write_file(tmp, value .. "\n")
    if err then os.remove(tmp) return nil, err end
  end
  return tmp
end

-- Puts value (one line) at path: a unique temp file in TMP_DIR, then a rename, which
-- replaces the old file in one step. Makes the folders when they are missing.
-- Returns nil or an error message. A temp file is left behind only when the writer is
-- killed between the two steps (remove_leftovers clears it later).
local function put_value(path, value)
  local dir = path:match("^(.*)/[^/]*$")
  local tmp, err = write_temp(dir, value)
  if not tmp then return err end
  local ok, rerr = os.rename(tmp, path)
  if not ok and no_such_file(rerr) then
    rex.exec({ "mkdir", "-p", dir })
    ok, rerr = os.rename(tmp, path)
  end
  if not ok then
    os.remove(tmp)
    return "cannot save " .. path .. ": " .. tostring(rerr)
  end
  return nil
end

-- Puts the file tmp at path as well, unless there is one: ln fails then, so what another
-- process saved there meanwhile stays. Returns whether it did, and an error message when it
-- did not although there is none.
local function link_new(tmp, path)
  local r, err = rex.exec({ "ln", tmp, path })
  if not (r and r.ok) and not exists(path) then
    rex.exec({ "mkdir", "-p", (path:match("^(.*)/[^/]*$")) })
    r, err = rex.exec({ "ln", tmp, path })
  end
  if r and r.ok then return true end
  if exists(path) then return false end
  return false, "cannot save " .. path .. ": " .. tostring(err or r.stderr:gsub("%s+$", ""))
end

-- Like put_value, but never replaces a file. Returns as link_new.
local function create_value(path, value)
  local tmp, err = write_temp(path:match("^(.*)/[^/]*$"), value)
  if not tmp then return false, err end
  local made
  made, err = link_new(tmp, path)
  os.remove(tmp)
  return made, err
end

-- Removes the file at path; one that is not there is fine. Returns nil or an error message.
local function drop_value(path)
  local ok, err = os.remove(path)
  if ok or no_such_file(err) then return nil end
  return "cannot forget " .. path .. ": " .. tostring(err)
end

-- Removes the file at path only when it holds value, which this process put there. Another
-- process can replace it at any moment, so it is moved aside first and then read: what is
-- not value goes back, unless a still newer one is there by then. Returns nil or an error
-- message.
local function take_back(path, value)
  local tmp = TMP_DIR .. "/" .. unique_name()
  local ok, err = os.rename(path, tmp)
  if not ok then
    if no_such_file(err) then return nil end
    return "cannot forget " .. path .. ": " .. tostring(err)
  end
  if read_entry(tmp) ~= value then
    local _, lerr = link_new(tmp, path)
    if lerr then -- no ln: a rename would replace a newer one, but there was none just now
      ok, err = os.rename(tmp, path)
      return not ok and "cannot put back " .. path .. ": " .. tostring(err) or nil
    end
  end
  return drop_value(tmp)
end

-- Decodes the legacy file. Returns the document, or nil and an error message.
local function parse_legacy(text)
  local doc, perr = rex.json.decode(text)
  if type(doc) ~= "table" or doc[1] ~= nil then
    return nil, STORE_PATH .. " is not a valid pane-themes file: " .. tostring(perr or "expected a JSON object")
  end
  for _, key in ipairs{ "sessions", "session_ids", "panes" } do
    local v = doc[key]
    if v ~= nil and (type(v) ~= "table" or v[1] ~= nil) then
      return nil, STORE_PATH .. " is not a valid pane-themes file: \"" .. key .. "\" must be an object"
    end
  end
  if doc.favorites ~= nil then
    local bad = type(doc.favorites) ~= "table"
    if not bad then
      for k, v in pairs(doc.favorites) do
        if type(k) ~= "number" or type(v) ~= "string" then bad = true break end
      end
    end
    if bad then
      return nil, STORE_PATH .. " is not a valid pane-themes file: \"favorites\" must be a list of theme ids"
    end
  end
  if doc.server_instance ~= nil and type(doc.server_instance) ~= "string" then
    return nil, STORE_PATH .. " is not a valid pane-themes file: \"server_instance\" must be a string"
  end
  return doc
end

local store_ready = false    -- the folder is known to exist
local legacy_checked = false -- the legacy file was compared with the imported copy
local backup = nil           -- { path } or { err }: the corrupt copy this process made

-- Writes the folder's files for the legacy document into dir. Returns nil or an
-- error message. Entries that cannot be stored are skipped with a warning naming
-- their kind and key (the legacy file stays in place, so nothing is lost).
local function fill_from_legacy(dir, doc)
  for kind in pairs{ panes = true, session_ids = true, sessions = true } do
    for key, value in pairs(doc[kind] or {}) do
      local path, kerr = entry_path(dir, kind, key)
      if type(value) ~= "string" or value == "" then
        notice("not imported: " .. kind .. "." .. tostring(key) .. " is not a theme id")
      elseif not path then
        notice("not imported: " .. kerr)
      else
        local err = write_file(path, value .. "\n")
        if err then return err end
      end
    end
  end
  -- The list is newest first; times one second apart before now keep that order
  -- and put any favorite added from now on first. "now" is kept within what readers
  -- accept (0 to STAMP_MAX, all the stamps included), whatever the clock says.
  local now, listed = math.max(math.min(os.time(), STAMP_MAX), #(doc.favorites or {})), {}
  for n, id in ipairs(doc.favorites or {}) do
    local path, kerr = entry_path(dir, "favorites", id)
    if not path then
      notice("not imported: " .. kerr)
    elseif not listed[id] then
      listed[id] = true
      local err = write_file(path, tostring(now - n) .. "\n")
      if err then return err end
    end
  end
  if doc.server_instance then
    local err = write_file(dir .. "/server-instance", doc.server_instance .. "\n")
    if err then return err end
  end
  if doc.sources ~= nil then
    local text, eerr = rex.json.encode(doc.sources, { indent = true })
    if not text then return "cannot encode the sources: " .. tostring(eerr) end
    local err = write_file(dir .. "/sources.json", text .. "\n")
    if err then return err end
  end
  return nil
end

-- Moves the legacy file's content (text) into the folder. Returns nil or an error message.
local function migrate(text)
  local doc, perr = parse_legacy(text)
  if not doc then
    if not backup then
      local path = STORE_PATH .. ".corrupt-" .. os.date("%Y%m%d-%H%M%S")
      local err = write_file(path, text)
      backup = err and { err = err } or { path = path }
    end
    return perr .. "; "
      .. (backup.path and ("a copy was saved to " .. backup.path) or ("no copy was made: " .. backup.err))
      .. "; the file was not changed and not imported into " .. STORE_DIR .. ". Fix or remove it"
  end
  if not leftovers_removed then
    leftovers_removed = true
    remove_leftovers()
  end
  local work = STORE_DIR .. ".migrating-" .. unique_name()
  local r, merr = rex.exec({ "mkdir", work, work .. "/.tmp", work .. "/panes", work .. "/session-ids",
    work .. "/sessions", work .. "/favorites" })
  if r == nil or not r.ok then
    rex.exec({ "rm", "-rf", work })
    return "cannot create " .. work .. ": " .. tostring(merr or r.stderr:gsub("%s+$", ""))
  end
  -- The copy is published with the entries, by the same folder rename.
  local ferr = write_file(work .. "/legacy-imported.json", text) or fill_from_legacy(work, doc)
  if ferr then
    rex.exec({ "rm", "-rf", work })
    return "cannot move " .. STORE_PATH .. " to " .. STORE_DIR .. ": " .. ferr
  end
  local moved, rerr = os.rename(work, STORE_DIR)
  if not moved then
    rex.exec({ "rm", "-rf", work })
    if not is_dir(STORE_DIR) then
      return "cannot move " .. STORE_PATH .. " to " .. STORE_DIR .. ": " .. tostring(rerr)
    end
    -- another process moved its copy in first: use that one
  else
    rex.log("info", "pane-theme: imported the legacy store into " .. STORE_DIR
      .. " (the legacy file stays in place; legacy-imported.json is a copy of what was imported)")
  end
  store_ready = true
  return nil
end

-- Once per process: warns when the legacy file's bytes differ from the copy imported
-- into the folder (an older pane-theme wrote it since), or when the folder has no copy
-- (it was made without an import). It is never read again.
local function check_legacy()
  if legacy_checked then return end
  legacy_checked = true
  local now = read_file(STORE_PATH)
  if not now then return end
  local copy, cerr = read_file(IMPORTED_PATH)
  if copy == now then return end
  local why
  if copy then
    why = " differs from the copy imported into " .. STORE_DIR .. " (written by an older pane-theme?)"
  elseif no_such_file(cerr) then
    why = " is there, but nothing was imported from it: " .. STORE_DIR .. " was made without it (written by an older pane-theme?)"
  else
    why = " cannot be compared with " .. IMPORTED_PATH .. ": " .. tostring(cerr)
  end
  notice(STORE_PATH .. why .. "; its changes are ignored")
end

-- Readies the store for this access: imports the legacy file when the folder does
-- not exist yet (see Migration in the header). Returns nil or an error message.
local function ensure_store()
  if not store_ready and is_dir(STORE_DIR) then store_ready = true end
  if not store_ready then
    local text, err = read_file(STORE_PATH)
    if not text then
      if no_such_file(err) then return nil end -- nothing to import; the folder comes with the first write
      return "cannot read " .. STORE_PATH .. ": " .. tostring(err)
    end
    local merr = migrate(text)
    if merr then return merr end
  end
  check_legacy()
  return nil
end

-- The theme id stored for an entry, or nil (also when the store cannot be used:
-- callers that must report that call ensure_store first).
local function lookup(kind, key)
  if ensure_store() then return nil end
  local path = entry_path(STORE_DIR, kind, key)
  return path and read_value(path) or nil
end

-- Stores value for an entry, or forgets the entry when value is nil. Returns nil or
-- an error message.
local function remember(kind, key, value)
  local serr = ensure_store()
  if serr then return serr end
  local path, kerr = entry_path(STORE_DIR, kind, key)
  if not path then return kerr end
  if value == nil then return drop_value(path) end
  return put_value(path, value)
end

-- Whether any tab has, or had, an entry.
local function has_tabs() return is_dir(STORE_DIR .. "/tabs") end

-- Forgets every tab entry of a session label (one too long to store has none). Returns nil
-- or an error message; the first file that cannot be removed stops the rest.
local function forget_tabs(label)
  local serr = ensure_store()
  if serr then return serr end
  local dir = tabs_dir(STORE_DIR, label)
  if not dir then return nil end
  local f, ferr = io.open(dir, "rb")
  if f then f:close() elseif no_such_file(ferr) then return nil end
  local r, err = rex.exec({ "ls", "-1", dir })
  if r == nil or not r.ok then
    return "cannot list " .. dir .. ": " .. tostring(err or r.stderr:gsub("%s+$", ""))
  end
  for name in r.stdout:gmatch("[^\n]+") do
    local derr = drop_value(dir .. "/" .. name)
    if derr then return derr end
  end
  return nil
end

-- The favorites, newest first (by the stored stamp, ties by key), as { id, key, t },
-- or nil and an error message. A stamp that is not a plain integer from 0 to
-- STAMP_MAX counts as 0: listed last, and never the newest.
local function read_favorites()
  local serr = ensure_store()
  if serr then return nil, serr end
  local dir = STORE_DIR .. "/favorites"
  if not is_dir(dir) then return {} end
  local r, err = rex.exec({ "ls", "-1", dir })
  if r == nil or not r.ok then
    return nil, "cannot list " .. dir .. ": " .. tostring(err or r.stderr:gsub("%s+$", ""))
  end
  local found = {}
  for name in r.stdout:gmatch("[^\n]+") do
    local v = read_value(dir .. "/" .. name)
    if v then
      local t = tonumber(v:match("^(%d+)$"))
      if t and t > STAMP_MAX then t = nil end
      if not t then warn_once(dir .. "/" .. name, "favorite " .. decode_key(name) .. " has no valid time; listed last") end
      found[#found + 1] = { id = decode_key(name), key = name, t = t or 0 }
    end
  end
  table.sort(found, function(a, b)
    if a.t ~= b.t then return a.t > b.t end
    return a.key < b.key
  end)
  return found
end

-- The favorite theme ids, newest first, or nil and an error message.
local function list_favorites()
  local found, err = read_favorites()
  if not found then return nil, err end
  local ids = {}
  for i, f in ipairs(found) do ids[i] = f.id end
  return ids
end

-- The stamp of a favorite added now, given the current favorites (newest first): the
-- time, or one more than the newest stamp when that is not earlier (an add in the
-- same second, also across a reload, or a clock that went back), so it sorts first.
-- Never above STAMP_MAX, which readers would ignore: when the newest favorite is
-- stamped at STAMP_MAX the new one ties with it, and ties sort by key.
local function favorite_stamp(found)
  local newest = found[1] and found[1].t or 0
  return string.format("%d", math.min(STAMP_MAX, math.max(os.time(), newest + 1)))
end

-- The "sources" object (sources.json), or nil. A problem is a warning only: the
-- built-in candidates still work.
local function load_sources()
  local serr = ensure_store()
  if serr then
    notice("ignoring the sources setting: " .. serr)
    return nil
  end
  local text, err = read_file(SOURCES_PATH)
  if not text then
    if not no_such_file(err) then notice("ignoring " .. SOURCES_PATH .. ": " .. tostring(err)) end
    return nil
  end
  local doc, derr = rex.json.decode(text)
  if type(doc) ~= "table" or doc[1] ~= nil then
    notice("ignoring " .. SOURCES_PATH .. ": expected an object of paths (" .. tostring(derr) .. ")")
    return nil
  end
  return doc
end

-- A theme folder from the sources, or nil.
local function configured_source(key)
  local doc = load_sources()
  local v = doc and doc[key]
  if type(v) == "string" and v ~= "" then return v end
  if v ~= nil then
    notice("ignoring sources." .. key .. ": expected a path, got " .. tostring(v))
  end
  return nil
end

-- First existing path among the configured source and the candidates, or nil.
local function first_existing(key, candidates)
  local override = key and configured_source(key)
  if override then
    if exists(override) then return override end
    notice("configured " .. key .. " does not exist, trying the defaults: " .. override)
  end
  for _, p in ipairs(candidates) do
    if exists(p) then return p end
  end
  return nil
end

local function rex_themes_path()
  local candidates = {}
  for _, app in ipairs(REX_APPS) do candidates[#candidates + 1] = app .. REX_THEMES_REL end
  return first_existing("rex_themes", candidates)
end

local function ghostty_dir()
  return first_existing("ghostty_themes", GHOSTTY_DIRS)
end

-- { items = {...}, rex = { [id] = source table }, by_id, key = the sources it was built from,
-- problems = what building it found, reported again by every action that uses it }
local cache = nil

local function load_rex_themes(items, store)
  local path = rex_themes_path()
  if not path then
    notice("Rex themes unavailable: themes.json not found")
    return
  end
  local text, err = read_file(path)
  if not text then
    notice("Rex themes unavailable: " .. tostring(err))
    return
  end
  local list, derr = rex.json.decode(text)
  if type(list) ~= "table" then
    notice("cannot parse Rex themes: " .. tostring(derr))
    return
  end
  for _, t in ipairs(list) do
    if type(t) == "table" and t.id and t.source then
      store[t.id] = { source = t.source, appearance = t.appearance }
      items[#items + 1] = {
        id = "rex:" .. t.id,
        title = t.name or t.id,
        subtitle = "Rex · " .. tostring(t.appearance or "?"),
        icon = "tag",
      }
    end
  end
end

local function load_ghostty_names(items)
  local dir = ghostty_dir()
  if not dir then
    notice("Ghostty themes unavailable: no themes directory found")
    return
  end
  local r, err = rex.exec({ "ls", "-1", dir })
  if r == nil or not r.ok then
    notice("Ghostty themes unavailable: " .. tostring(err or (r and r.stderr) or "ls failed"))
    return
  end
  local names = {}
  for line in r.stdout:gmatch("[^\n]+") do names[#names + 1] = line end
  table.sort(names, function(a, b) return a:lower() < b:lower() end)
  for _, name in ipairs(names) do
    items[#items + 1] = { id = "ghostty:" .. name, title = name, subtitle = "Ghostty" }
  end
end

-- What the cache depends on: the text of sources.json ("" when there is none), or,
-- while the store cannot be used, its error (so a list built then, with that error
-- among its problems, is not reused once the store works).
local function sources_key()
  local serr = ensure_store()
  if serr then return "\0" .. serr end
  return read_file(SOURCES_PATH) or ""
end

-- The theme list, read once and read again when "sources" changes. Theme files added
-- to an unchanged folder show up after a config reload or a watcher restart.
local function load_cache()
  local key = sources_key()
  if cache and cache.key == key then
    local list = running_list()
    for _, m in ipairs(cache.problems) do
      if list then add_notice(list, m) end
    end
    return cache
  end
  local items = { { id = "default", title = "Default", subtitle = "Reset to built-in colors", icon = "gear" } }
  local rex_store = {}
  local me = current()
  local outer, found = lists[me], {}
  lists[me] = found -- what the build finds is kept with the cache
  load_rex_themes(items, rex_store)
  load_ghostty_names(items)
  lists[me] = outer
  for _, m in ipairs(found) do
    if outer then add_notice(outer, m) end
  end
  local by_id = {}
  for _, item in ipairs(items) do by_id[item.id] = item end
  cache = { items = items, rex = rex_store, by_id = by_id, key = key, problems = found }
  return cache
end

local function hex(v)
  if type(v) == "string" and v:match("^#?%x%x%x%x%x%x$") then
    return (v:gsub("^#?", "#"))
  end
  return nil
end

-- Returns { background, foreground, cursor, palette } for a theme id, or nil and an error message.
local function resolve(id)
  if id == "default" then
    return { background = "", foreground = "", cursor = "" }
  end
  local kind, key = id:match("^(%a+):(.+)$")
  if kind == "rex" then
    local t = load_cache().rex[key]
    if not t then return nil, "unknown Rex theme: " .. key end
    local src = t.source
    local palette = {}
    for i, c in ipairs(src.ansi or {}) do
      local h = hex(c)
      if h then palette[#palette + 1] = (i - 1) .. "=" .. h end
    end
    return {
      background = hex(src.background) or "",
      foreground = hex(src.foreground) or "",
      cursor = hex(src.cursor) or "",
      selection_background = hex(src.selectionBackground) or "",
      selection_foreground = hex(src.selectionForeground) or "",
      palette = palette,
    }
  elseif kind == "ghostty" then
    if key:find("/", 1, true) then return nil, "invalid Ghostty theme name: " .. key end
    local dir = ghostty_dir()
    if not dir then return nil, "Ghostty themes directory not found" end
    local text = read_file(dir .. "/" .. key)
    if not text then return nil, "unknown Ghostty theme: " .. key end
    local args = {
      background = "", foreground = "", cursor = "",
      selection_background = "", selection_foreground = "", palette = {},
    }
    for line in text:gmatch("[^\r\n]+") do
      local k, v = line:match("^%s*([%w%-]+)%s*=%s*(.-)%s*$")
      if k == "palette" then
        local n, c = v:match("^(%d+)%s*=%s*(#?%x+)$")
        if n and hex(c) then args.palette[#args.palette + 1] = n .. "=" .. hex(c) end
      elseif k == "background" then
        args.background = hex(v) or ""
      elseif k == "foreground" then
        args.foreground = hex(v) or ""
      elseif k == "cursor-color" then
        args.cursor = hex(v) or ""
      elseif k == "selection-background" then
        args.selection_background = hex(v) or ""
      elseif k == "selection-foreground" then
        args.selection_foreground = hex(v) or ""
      end
    end
    return args
  end
  return nil, "unrecognized theme id (expected default, rex:<id> or ghostty:<name>): " .. id
end

-- What the server shows of a session: its label and its windows. nil without a session
-- id; nil and an error message when it cannot be read.
local function session_view(session_id)
  if session_id == nil then return nil end
  local view, err = rex.session.view{ session_id = session_id }
  if view == nil then return nil, tostring(err) end
  return view
end

-- A label, or nil when it is none (missing or empty).
local function named(label) return type(label) == "string" and label ~= "" and label or nil end

local function list_of(v) return type(v) == "table" and v or {} end

-- The blocks of a window of a view, over all its layers, or without the floating ones
-- (tiled_only; a layer that does not say what it is counts as tiled).
local function window_blocks(window, tiled_only)
  local blocks = {}
  for _, layer in ipairs(list_of(list_of(window).layers)) do
    if not (tiled_only and list_of(layer).kind == "floating") then
      for _, b in ipairs(list_of(list_of(layer).blocks)) do
        if type(b) == "table" then blocks[#blocks + 1] = b end
      end
    end
  end
  return blocks
end

-- The tabs of a view whose names say which tab is meant, as a list of { session = <session
-- label>, label = <tab label>, terminals = { <block id>, ... } }: the session and the tab
-- have a name, and no other tab of the session has the same one. A floating terminal is in
-- no tab: it only covers one for a while (rex-workspaces' window does). A view without that,
-- or without windows, has none; that is never an error.
local function named_tabs(view)
  local tabs, count = {}, {}
  local session = named(view.label)
  if not session then return tabs end
  local windows = list_of(view.windows)
  for _, w in ipairs(windows) do
    local label = named(list_of(w).label)
    if label then count[label] = (count[label] or 0) + 1 end
  end
  for _, w in ipairs(windows) do
    local label = named(list_of(w).label)
    if label and count[label] == 1 then
      local tab = { session = session, label = label, terminals = {} }
      for _, b in ipairs(window_blocks(w, true)) do
        if b.creator_name == TERMINAL then tab.terminals[#tab.terminals + 1] = b.block_id or false end
      end
      tabs[#tabs + 1] = tab
    end
  end
  return tabs
end

-- The tab of named_tabs that holds a terminal, and whether it is split (holds more than one).
local function tab_of(view, block_id)
  for _, tab in ipairs(named_tabs(view)) do
    for _, id in ipairs(tab.terminals) do
      if id == block_id then return tab, #tab.terminals > 1 end
    end
  end
  return nil
end

-- The tab a theme of the block can be remembered for, by the names a reopened workspace
-- brings back, or nil: one of named_tabs that holds this terminal and no other, so the
-- names say which pane is meant. A split tab has no entry.
local function usable_tab(view, block_id)
  local tab, split = tab_of(view, block_id)
  return not split and tab or nil
end

-- The session's label, or nil when it has none; nil and an error message when it
-- cannot be read.
local function session_label(session_id)
  local view, err = session_view(session_id)
  if not view then return nil, err end
  return named(view.label)
end

-- The theme the store holds for the action's pane (with_pane) or session, and where
-- it came from ("pane", "tab", "session" or "session name"), or nil. Same precedence as
-- the watcher: the block's own entry, then its tab's, then the session's id, then its
-- label. The session alone (not with_pane) has no pane and no tab.
local function current_in(ctx, with_pane)
  local view
  local function read_view()
    local verr
    view, verr = session_view(ctx.session_id)
    if verr then notice("cannot read the session's name (" .. verr .. "), so a theme remembered by it is not shown") end
  end
  if with_pane then
    local id = lookup("panes", ctx.block_id)
    if id then return id, "pane" end
    read_view()
    local tab = view and usable_tab(view, ctx.block_id)
    id = tab and lookup("tabs", tab)
    if id then return id, "tab" end
  end
  local id = lookup("session_ids", ctx.session_id)
  if id then return id, "session" end
  if not with_pane then read_view() end
  local label = view and named(view.label)
  id = label and lookup("sessions", label)
  if id then return id, "session name" end
  return nil
end

-- The picker's list: the current theme, the favorites, then every other theme in the
-- cached order. Each id once. Never changes the cached items.
local function picker_items(ctx, with_pane)
  local c = load_cache()
  local current, where, favorites = nil, nil, {}
  local serr = ensure_store()
  local list, ferr = nil, serr
  if not serr then
    current, where = current_in(ctx, with_pane)
    list, ferr = list_favorites()
  end
  if list then favorites = list else notice("no current theme or favorites in the picker: " .. tostring(ferr)) end
  local is_favorite = {}
  for _, id in ipairs(favorites) do is_favorite[id] = true end
  local items, used = {}, {}
  local function put(id, fields)
    local item = {}
    for k, v in pairs(c.by_id[id]) do item[k] = v end
    for k, v in pairs(fields) do item[k] = v end
    items[#items + 1] = item
    used[id] = true
  end
  if current then
    if c.by_id[current] then
      put(current, {
        subtitle = "Current · " .. where,
        detail = is_favorite[current] and "current · favorite" or "current",
        icon = is_favorite[current] and "star" or c.by_id[current].icon,
      })
    else
      notice("the current theme " .. current .. " is no longer available")
    end
  end
  for _, id in ipairs(favorites) do
    if used[id] then -- the current theme, or a duplicate
    elseif c.by_id[id] then
      put(id, { icon = "star", detail = "favorite" })
    else
      notice("skipping favorite " .. id .. ": no such theme")
    end
  end
  for _, item in ipairs(c.items) do
    if not used[item.id] then items[#items + 1] = item end
  end
  return items
end

local function choose(args, title, ctx, with_pane)
  if args.theme and args.theme ~= "" then return args.theme end
  local items = picker_items(ctx, with_pane)
  local id, why = rex.ui.pick{
    title = title,
    placeholder = "Filter themes",
    items = items,
  }
  if id == nil then
    if why ~= "cancelled" then notice("no theme chosen (" .. tostring(why) .. ")") end
    return nil
  end
  return id
end

-- The server that owns the session when it is not this one (ctx.server), or nil.
local function remote_server(ctx)
  local s = ctx and ctx.server
  if s == nil or s == "" then return nil end
  if type(s) == "table" then s = s.label or s.name or s.address or "another server" end
  return tostring(s)
end

-- Hands an action of a session on another server to the same-named action there
-- and returns its result. Does no local work first. Raises a clear error when the
-- server cannot be reached or refuses the call.
local function forward(ctx, action, args)
  local server = remote_server(ctx)
  local function fail(why)
    error("could not hand this to " .. server .. ": " .. tostring(why)
      .. "; is pane-theme installed there?", 0)
  end
  local ok, host = pcall(rex.server, server)
  if not ok or host == nil then fail(host or "unknown server") end
  local payload = {
    action = action,
    origin = (ctx.origin == "key" or ctx.origin == "palette") and ctx.origin or "api",
    session_id = ctx.session_id,
    block_id = ctx.block_id,
  }
  if next(args) ~= nil then payload.args = args end
  local called, res, err = pcall(host.call, "client.action", payload)
  if not called then fail(res) end
  if res == nil then fail(err) end
  return res
end

-- The error for a pane whose program has exited: there is no terminal to wait for.
local EXITED = "the pane's program has exited"

-- Rex's codes for a block or session that does not exist: not_found (a block) and
-- session_not_found (its session). A failed server call returns the server's message.
-- Its code is read only where it is known to be: at the start, "code=<code>" alone or
-- followed by ":" ("code=session_not_found: no such session"), or the CLI's envelope at
-- the very end ("... (status=404 code=not_found)"), and only as a complete code. Any
-- other text (a diagnostic that mentions code=not_found, a code=unavailable message
-- that mentions not_found, a theme named not_found) says nothing, and an error with no
-- code there is not evidence of closure. Callers pass only the error of a server call.
-- The live Lua message format is not documented; these are the forms known.
local GONE_CODES = { not_found = true, session_not_found = true }
local function rpc_code(err)
  local e = tostring(err)
  local code, rest = e:match("^code=([%w_]+)(.*)$")
  if code and (rest == "" or rest:sub(1, 1) == ":") then return code end
  return e:match("%(status=%d+ code=([%w_]+)%)%s*$")
end
local function rpc_gone(err)
  local code = rpc_code(err)
  return code ~= nil and GONE_CODES[code] == true
end

-- The terminal name (e.g. ttys039) of a process, or nil and an error message.
local function pid_tty(pid)
  local r, eerr = rex.exec({ "ps", "-o", "tty=", "-p", tostring(pid) })
  if r == nil or not r.ok then
    return nil, "cannot look up the pane's terminal device: " .. tostring(eerr or (r and r.stderr))
  end
  local tty = r.stdout:match("^%s*(.-)%s*$")
  if not (tty:match("^ttys%d+$") or tty:match("^pts/%d+$")) then
    return nil, "pane has no terminal device"
  end
  return tty
end

-- Finds the terminal device of a pane (e.g. /dev/ttys039) from its child (else
-- foreground) process. Returns the path and the pid it came from, or nil, an error
-- message and what it means: "closed" (the server says the block or its session does
-- not exist), "exited" (EXITED) or nil (anything else). Every process of the pane
-- has the same terminal; the child (the shell, or login above it) lives as long as
-- the pane, while a foreground command can exit between two lookups. session_id is
-- only needed outside an event or action context that already names the session.
local function tty_path(block_id, session_id)
  local info, err = rex.block.call(TERMINAL, "process", { block_id = block_id, session_id = session_id })
  if info == nil then return nil, tostring(err), rpc_gone(err) and "closed" or nil end
  local pid = (info.child and info.child.pid) or (info.foreground and info.foreground.pid)
  if not pid then
    if info.exit ~= nil then return nil, EXITED, "exited" end -- the program is gone for good
    return nil, "pane has no terminal device"
  end
  local tty, terr = pid_tty(pid)
  if not tty then return nil, terr end
  return "/dev/" .. tty, pid
end

-- Builds one string of OSC sequences: resets first (so no earlier theme is left
-- behind), then the theme's colors. A single OSC 4 carries the whole palette.
local function osc_sequence(theme)
  local ESC, BEL = "\027", "\007"
  local parts = {}
  for _, code in ipairs{ 104, 110, 111, 112, 117, 119 } do parts[#parts + 1] = ESC .. "]" .. code .. BEL end
  local function add(code, value)
    if value and value ~= "" then parts[#parts + 1] = ESC .. "]" .. code .. ";" .. value .. BEL end
  end
  add(11, theme.background)
  add(10, theme.foreground)
  add(12, theme.cursor)
  add(17, theme.selection_background)
  add(19, theme.selection_foreground)
  if theme.palette and #theme.palette > 0 then
    local pairs_ = {}
    for _, entry in ipairs(theme.palette) do pairs_[#pairs_ + 1] = (entry:gsub("=", ";")) end
    add(4, table.concat(pairs_, ";"))
  end
  return table.concat(parts)
end

-- Opens the device ($1), checks that the process ($2) still has that terminal
-- (which narrows, it cannot close, the window in which the pid could have moved
-- on), then becomes cat, copying the sequences from stdin to the device. exec, so
-- that the timeout's signal reaches the process that writes.
local TTY_WRITER = 'exec 3>"$1" || exit 3; t=$(ps -o tty= -p "$2" | tr -d "[:space:]"); '
  .. '[ "/dev/$t" = "$1" ] || exit 4; exec cat >&3'
local WRITE_TIMEOUT = 2 -- seconds
local STALLED = "the pane is not taking output (paused with Ctrl-S?)"

-- Writes the theme's sequences to a pane's tty device (path), found by tty_path from
-- process pid. The write runs in a child process with a timeout: a terminal whose
-- output is stopped (Ctrl-S) takes about 1 KB and then blocks every writer, which
-- in-process would hang the server's action or the watcher. Returns nil on success or
-- an error message, with "stalled" after it when it timed out (STALLED; part of the
-- sequence may have gone through).
local function write_tty(path, pid, theme)
  local r, err = rex.exec({ "sh", "-c", TTY_WRITER, "sh", path, tostring(pid) },
    { stdin = osc_sequence(theme), timeout = WRITE_TIMEOUT })
  if r == nil then return "cannot run sh to write to " .. path .. ": " .. tostring(err) end
  if r.ok then return nil end
  if r.timed_out then return STALLED .. "; gave up writing to " .. path .. " after " .. WRITE_TIMEOUT .. " s", "stalled" end
  if r.code == 3 then return "cannot open " .. path .. ": " .. r.stderr:gsub("%s+$", "") end
  if r.code == 4 then return "the pane's terminal changed while it was being opened; nothing was written" end
  return "cannot write to " .. path .. ": " .. r.stderr:gsub("%s+$", "")
end

local M = {}

-- Remembered themes --------------------------------------------------

-- Remembers (or, for "default", forgets) a theme for one block and for its tab (tab: the
-- one usable_tab gives, for "default" a split one of tab_of too, which should have no entry;
-- nil for none). The block comes first, and
-- the tab only follows a block that was saved. Forgetting clears the tab before and after
-- the block: the first lets a watcher that is adopting the tab's theme see the change (see
-- adopt), the second removes what one that is copying the block's entry to the tab wrote
-- from an entry it read just before (see sync_tab). A tab that fails is a notice: the
-- block's entry decides. Returns nil or an error message for the block, and whether the
-- tab's entry was saved (or forgotten).
local function remember_pane(block_id, tab, id)
  local new = (id ~= "default") and id or nil
  local long = tab and select(2, entry_path(STORE_DIR, "tabs", tab))
  if long then
    if new then notice(long .. ", so this theme will not follow a reopened workspace") end
    tab = nil
  end
  if tab and not new then remember("tabs", tab, nil) end -- a failure shows up again below
  local err = remember("panes", block_id, new)
  if err then rex.log("warn", "pane-theme: " .. err) end
  if not tab or (new and err) then return err, false end
  local terr = remember("tabs", tab, new)
  if terr then
    notice(terr .. (new and ", so this theme will not follow a reopened workspace"
      or ", so a theme remembered for the tab is not forgotten"))
  end
  return err, not terr
end

-- Remembers (or, for "default", forgets) a theme for a session, by id and by label
-- when it has one, then forgets the entries of the label's tabs and of its blocks, which
-- the theme is about to recolor, and the tabs' once more (as remember_pane does). Each is
-- its own file operation, in that order; the first that fails stops the rest. A label too
-- long to store is skipped with a warning (the id still holds the theme; its tabs have no
-- entries). Returns nil or an error message, whether the label was stored
-- (or forgotten), whether it was skipped as too long, whether the session id entry
-- was stored (or forgotten), and the set of blocks whose entries were forgotten.
local function remember_session(session_id, label, block_ids, id)
  local new = (id ~= "default") and id or nil
  local err = remember("session_ids", session_id, new)
  local id_done, cleared = not err, {}
  local label_done, label_skipped = false, false
  if not err and label then
    local _, kerr = entry_path(STORE_DIR, "sessions", label)
    if kerr then
      label_skipped = true
      rex.log("warn", "pane-theme: " .. kerr .. "; the session is remembered by its id only")
    else
      err = remember("sessions", label, new)
      label_done = not err
      err = err or forget_tabs(label)
    end
  end
  for _, block_id in ipairs(block_ids) do
    if err then break end
    err = remember("panes", block_id, nil)
    if not err then cleared[block_id] = true end
  end
  if not err and label_done then err = forget_tabs(label) end
  if err then rex.log("warn", "pane-theme: " .. err) end
  return err, label_done, label_skipped, id_done, cleared
end

-- Actions against actions. An action saves its choice, then finds each pane's process
-- (which can take a while; another action can run meanwhile), then writes. Just
-- before each write it observes, once, the entries that decide that pane, and
-- compares them with what this action left: its own values where it saved them, the
-- values it read before saving where it did not (or where a save failed). The pane's
-- own entry (panes) is always compared. The session's id entry (session-ids) is
-- compared too, except when the pane entry is the Pane: Set Theme action's own saved
-- override, which outranks the session and is what it paints; a Session: Set Theme
-- painting through a pane entry it did not make (one it failed to forget) compares
-- both. The label entry is never compared (two sessions sharing a name are not seen
-- racing). "default" saves nothing durable for a pane: it forgets the pane's entry and
-- resets the colors, so an older session theme that still holds may be written after
-- it. No lock: what is left between the observation and the write is uncoordinated.
--
-- Returns "holds", "pane" (the pane's entry is no longer what this action left: a
-- newer choice for the pane), "session" (the session's id entry is not: a newer
-- choice for the session), or nil and an error message when an entry cannot be read:
-- the action cannot tell, so it neither writes nor reports a newer choice.
local function observe(block_id, session_id, want_pane, want_session, pane_decides)
  local function entry(kind, key)
    local path = entry_path(STORE_DIR, kind, key)
    if not path then return nil end
    return read_entry(path)
  end
  local pane, perr = entry("panes", block_id)
  if perr then return nil, perr end
  if pane ~= want_pane then return "pane" end
  if pane_decides then return "holds" end
  local session, serr = entry("session_ids", session_id)
  if serr then return nil, serr end
  if session ~= want_session then return "session" end
  return "holds"
end

-- Auto-apply -------------------------------------------------------------------
-- The configuration file is never sent events, so this runs in a script started
-- with `rex do --all` (M.watch), not in the server's Lua.

local READY_TRIES, READY_WAIT = 20, 0.25 -- a new pane gets about 5 s to grow a terminal device

-- The session's terminal block ids in order, and { [block id] = true for a terminal,
-- false for another kind of block }; or nil and an error message. A failed listing
-- is an error, never an empty session.
local function terminal_blocks(session_id)
  local res, err = rex.call("session.list_blocks", { session_id = session_id })
  if res == nil then return nil, tostring(err) end
  local ids, kinds = {}, {}
  for _, b in ipairs(res.blocks or {}) do
    if b.block_id then
      kinds[b.block_id] = b.creator_name == TERMINAL
      if kinds[b.block_id] then ids[#ids + 1] = b.block_id end
    end
  end
  return ids, kinds
end

-- The theme id remembered for a block, or nil when none is. Precedence: the block's
-- own entry, then its tab's (see usable_tab), then its session's id, then its session's
-- label. A block that was there before a server restart (restored) has no tab: it owns the
-- theme it took from one (see adopt), so a tab's entry can only be another pane's. place is what the server said of where the block is, when that is
-- already known, so no call is made: { label, tab }, each nil when it has none; when place
-- is nil and needed, it is asked for. The second value is the place as known after the
-- call; the fourth is "tab" when the tab's entry decided. Returns nil, the place, an error
-- message and "closed" or nil when it cannot tell: the store cannot be used, an entry
-- cannot be read, or the session cannot be read ("closed" when the server says it does not
-- exist). That is not "nothing remembered", and never a reason to fall back to a lower
-- entry (the session's id included, when the tab is unknown): the caller tries again.
local function remembered_id(session_id, block_id, place, restored)
  local serr = ensure_store()
  if serr then return nil, place, serr end
  local function entry(kind, key)
    local path = entry_path(STORE_DIR, kind, key)
    if not path then return nil end
    return read_entry(path)
  end
  -- Sets place when it is not known. Returns nil, or an error message and "closed" or nil.
  local function find_place()
    if place then return nil end
    local view, verr = session_view(session_id)
    if verr then return "cannot read the session's name: " .. verr, rpc_gone(verr) and "closed" or nil end
    view = view or {}
    place = { label = named(view.label), tab = not restored and usable_tab(view, block_id) or nil } -- a detached block has no tab
  end
  local id, err, how = entry("panes", block_id)
  if id or err then return id, place, err end
  if not restored then
    err, how = find_place()
    if err then return nil, nil, err, how end
    if place.tab then
      id, err = entry("tabs", place.tab)
      if id or err then return id, place, err, id and "tab" or nil end
    end
  end
  id, err = entry("session_ids", session_id)
  if id or err then return id, place, err end
  err, how = find_place()
  if err then return nil, nil, err, how end
  if not place.label then return nil, place end
  id, err = entry("sessions", place.label)
  return id, place, err
end

-- Makes the theme id a block takes from its tab the block's own, so that a rename, a split
-- or a server restart later finds it there. The entry is only created, never replaced: a
-- choice saved meanwhile stays. An action that forgets the tab's theme clears the tab
-- before the block (see remember_pane), so the tab is read again after the entry was made:
-- when it no longer holds id the entry goes again. Returns whether id still stands; when
-- not, the caller looks again. A failure is logged and id stands: the block is themed, but
-- only by its tab.
local function adopt(block_id, tab, id)
  local path = entry_path(STORE_DIR, "panes", block_id)
  if not path then return true end -- too long to store
  local made, err = create_value(path, id)
  if err then
    warn_once("adopt " .. path, err .. "; the pane keeps its theme only while it is in its tab")
    return true
  end
  if not made then return false end
  if read_entry(entry_path(STORE_DIR, "tabs", tab)) == id then return true end
  if read_entry(path) == id then -- looked at first, so that another choice is not moved without need
    err = take_back(path, id)
    if err then rex.log("warn", "pane-theme: " .. err) end
  end
  return false
end

-- remembered_id, with a theme the tab decides made the block's own first. An entry that
-- changed meanwhile is looked up again; the last time it is taken as it is, which also
-- covers an empty entry file (it counts as none, but is not replaced).
local function decide(session_id, block_id, place, restored)
  for _ = 1, 2 do
    local id, err, how
    id, place, err, how = remembered_id(session_id, block_id, place, restored)
    if how ~= "tab" or adopt(block_id, place.tab, id) then return id, place, err, how end
  end
  return remembered_id(session_id, block_id, place, restored)
end

local function resolve_remembered(id)
  local theme, rerr = resolve(id)
  if not theme then return nil, "remembered theme " .. id .. ": " .. tostring(rerr) end
  return theme
end

-- One try at applying the block's remembered theme. Returns nil when it is done
-- (applied, or nothing remembered), or an error message and what it means: "closed",
-- "exited", "stalled" (see tty_path and write_tty) or nil. A theme that cannot be
-- resolved is an error too, not "nothing remembered", and never "closed".
--
-- The policy is read twice: first, to know whether there is work and which theme,
-- then again right after the process lookup, which can take a while. A theme an
-- action set or forgot meanwhile wins: the watcher writes the new one, or nothing.
-- The second read reuses the place (the session's label, the block's tab) the first one
-- read; when the first read did not need it and the second does (the entry it found is
-- gone), it asks the server and then reads the files once more, so the last read before
-- the write is of the files only. What remains between that read and the write (resolving
-- a changed theme, the writer's ps check and write, up to its timeout) is not coordinated
-- with the actions and has no promised bound.
local function apply_remembered(session_id, block_id, restored)
  local id, place, err, how = decide(session_id, block_id, nil, restored)
  if err then return err, how end
  if not id then return nil end
  local theme, rerr = resolve_remembered(id)
  if not theme then return rerr end
  local path, pid_or_err, why = tty_path(block_id, session_id)
  if not path then return pid_or_err, why end
  local place_unknown = place == nil -- the first read did not need it
  local now
  now, place, err, how = decide(session_id, block_id, place, restored)
  if not err and place_unknown and place ~= nil then -- it asked the server: read the files again without a call
    now, place, err, how = decide(session_id, block_id, place, restored)
  end
  if err then return err, how end
  if not now then return nil end -- forgotten meanwhile: the pane is left alone
  if now ~= id then
    theme, rerr = resolve_remembered(now)
    if not theme then return rerr end
  end
  return write_tty(path, pid_or_err, theme)
end

-- Applies the block's current remembered theme (see apply_remembered). The policy is
-- read again on every attempt, so a theme changed or forgotten while the pane was
-- starting is honored. While the pane has no terminal device yet, tries again from a
-- timer (the handler never sleeps, which would hold up every other event).
--
-- Restart recovery: server_instance is saved only once recovery is done, when every
-- apply and new-session poll started meanwhile has finished and both late checks
-- listed the server without an error. A watcher stopped earlier leaves the old
-- instance in the store, so the next one recovers again, the blocks not done yet
-- only (see load_progress).
local recovery = nil -- { instance, sweeps_left, failed, done } while a restart is handled

-- Blocks the watcher has seen: every block on the server when it started, and each
-- block it has classified since (a listing showed what kind it is). Only a block not
-- in the set is new. An id is removed only when applying to it found the block
-- closed, so it was never themed: a moved window announces its blocks again in the
-- destination session, after the source session reported them closed, and those
-- stay seen.
local seen = {}

-- Blocks this watcher has taken care of: an apply was started for them (or restart
-- recovery skipped them as done by an earlier watcher). Being listed at start puts a
-- block in seen, not here. An event that arrived while the watcher was starting
-- (queued) is judged by this set instead of seen, since the start listing may already
-- show the block it announces: listed is not handled. Cleared, like seen, when the
-- block was found closed.
local claimed = {}

-- Whether an announced block still needs handling: for an event handled as it came,
-- one the watcher has not seen; for one queued while it started, one it has not
-- taken care of.
local function is_new(block_id, queued)
  if queued then return not claimed[block_id] end
  return not seen[block_id]
end
local busy = 0       -- applies, classifications and new-session polls still running

-- Restart recovery's progress, so that a recovery left open (a pane never ready) does
-- not recolor, at the next watcher start, the panes it already recovered: the store's
-- "recovered" file holds the instance being recovered on its first line, then one
-- line per block recovery is done with (themed, or nothing remembered; not one found
-- closed or exited, which may come back with its id), its id encoded as a key so no
-- line holds a newline. Only the watcher writes it, the whole file each time
-- (put_value: one rename). It goes away when the instance is saved.

-- The blocks already recovered for instance, as a set. A file of another instance is
-- dropped: that server is gone.
local function load_progress(instance)
  local done = {}
  local text = read_value(PROGRESS_PATH)
  if not text then return done end
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  if lines[1] ~= instance then
    local err = drop_value(PROGRESS_PATH)
    if err then rex.log("warn", "pane-theme: " .. err) end
    return done
  end
  for i = 2, #lines do
    if lines[i] ~= "" then done[decode_key(lines[i])] = true end
  end
  return done
end

local function save_progress(r)
  local lines = {}
  for block_id in pairs(r.done) do lines[#lines + 1] = encode_key(block_id) end
  table.sort(lines)
  table.insert(lines, 1, r.instance)
  local err = put_value(PROGRESS_PATH, table.concat(lines, "\n"))
  if err then rex.log("warn", "pane-theme: " .. err .. "; a later watcher start may apply recovered panes again") end
end

-- Returns nil or an error message.
local function save_instance(instance)
  local err = ensure_store() or put_value(INSTANCE_PATH, instance)
  if err then rex.log("warn", "pane-theme: " .. err) end
  return err
end

local function finish_recovery()
  if not recovery or recovery.sweeps_left > 0 or busy > 0 then return end
  local r = recovery
  recovery = nil
  if r.failed then
    rex.log("warn", "pane-theme: a late check or a pane failed; the server restart is handled again at the next watcher start")
    return
  end
  if save_instance(r.instance) == nil then
    local err = drop_value(PROGRESS_PATH)
    if err then rex.log("warn", "pane-theme: " .. err) end
  end
end

local function work_done()
  busy = busy - 1
  finish_recovery()
end

-- A pane themed, or with nothing remembered, is done: during restart recovery it is
-- recorded as recovered. A pane that is gone (closed, or its session closed, by the
-- server's code; its program exited) is finished for now but not done: nothing was
-- written, and Rex can bring a closed pane back with its id (undo), so it is not
-- recorded, and
-- a closed one is no longer counted as seen, so its return themes it. A pane still
-- unready after the last try, stalled, or whose theme could not be told after the
-- last try is not done either: during restart recovery that keeps server_instance
-- unsaved, so the next watcher start tries again.
local function apply_when_ready(session_id, block_id, left, restored)
  local err, how = apply_remembered(session_id, block_id, restored)
  local closed = how == "closed"
  local gone = closed or how == "exited"
  if err and not gone then
    if left > 1 and how ~= "stalled" then -- a stalled pane would hold the watcher up on every retry
      rex.after(READY_WAIT, function() apply_when_ready(session_id, block_id, left - 1, restored) end)
      return
    end
    rex.log("warn", "pane-theme: gave up applying to " .. block_id .. ": " .. tostring(err))
    if recovery then recovery.failed = true end
  elseif closed then
    seen[block_id] = nil
    claimed[block_id] = nil
  elseif not gone and recovery then
    recovery.done[block_id] = true
    save_progress(recovery)
  end
  work_done()
end

-- A block that restart recovery is already done with (in this watcher or an earlier
-- one, for the same server instance) is not applied again. restored: the block was there
-- before the restart, as far as a listing can tell (see remembered_id).
local function start_apply(session_id, block_id, restored)
  claimed[block_id] = true
  if recovery and recovery.done[block_id] then return end
  busy = busy + 1
  apply_when_ready(session_id, block_id, READY_TRIES, restored)
end

local function mark_new(block_id)
  if seen[block_id] then return false end
  seen[block_id] = true
  return true
end

-- A poll (classify_new, theme_new_blocks) ran out while its last listing failed, and
-- not because the session is closed: during restart recovery that is unfinished work.
local function poll_failed(session_id, err)
  if not recovery or rpc_gone(err) then return end
  rex.log("warn", "pane-theme: gave up listing " .. tostring(session_id) .. ": " .. tostring(err))
  recovery.failed = true
end

-- Themes a block announced by block_created once a listing of its session shows it
-- is a terminal. Until a listing succeeds and shows the block, it stays unseen and is
-- looked for again from a timer; a block that never shows up stays unseen.
local function classify_new(session_id, block_id, left, queued)
  if is_new(block_id, queued) then
    local ids, kinds_or_err = terminal_blocks(session_id)
    local terminal = ids and kinds_or_err[block_id]
    if terminal ~= nil then
      seen[block_id] = true
      if terminal then start_apply(session_id, block_id) end
    elseif left > 1 then
      rex.after(READY_WAIT, function() classify_new(session_id, block_id, left - 1, queued) end)
      return
    elseif ids == nil then
      poll_failed(session_id, kinds_or_err)
    end
  end
  work_done()
end

-- Keeping tab entries in step: a tab whose one terminal has its own entry holds the same
-- theme, so what a workspace reopened by name brings back is what its panes had. A split
-- tab has no entry: the names do not say which pane it was for, and the one that is left
-- when the split closes may be another. The watcher does this when it starts (which also
-- covers themes chosen before there were tab entries), when a name changes, and when panes
-- appear or close. Only entries are written, never a pane, and restart recovery does not
-- wait for any of it.

local SYNC_STEPS = 6 -- file changes one tab may take; two are enough unless actions keep changing it

-- Makes the tab's entry equal to the block's. An action can change both meanwhile, so
-- after every change the block's entry is read again: a newer choice is copied, and when
-- the choice was forgotten what was written here is removed, but nothing else. A block
-- without an entry leaves the tab's alone. An entry that cannot be read or saved is logged,
-- and the tab is left as it is.
local function sync_tab(block_id, tab)
  local pane_path, path = entry_path(STORE_DIR, "panes", block_id), entry_path(STORE_DIR, "tabs", tab)
  if not pane_path or not path then return end -- a name too long to store
  local err, wrote
  for _ = 1, SYNC_STEPS do
    local want, now
    want, err = read_entry(pane_path)
    if err or not (want or wrote) then break end
    now, err = read_entry(path)
    if err or now == want then break end
    if want then
      err, wrote = put_value(path, want), want
    elseif now == wrote then
      err = take_back(path, wrote)
    else
      break
    end
    if err then break end
  end
  if err then rex.log("warn", "pane-theme: the theme of tab " .. tab.label .. " is not kept in step: " .. err) end
end

-- The two halves of bringing the entries of a view's tabs in step: a split tab loses its
-- entry, and a tab with one terminal gets that one's. A tab whose name another one has, or
-- one without a terminal, is left alone.
local function forget_split_tabs(view)
  for _, tab in ipairs(named_tabs(view)) do
    local path = #tab.terminals > 1 and entry_path(STORE_DIR, "tabs", tab)
    local err = path and drop_value(path)
    if err then warn_once("split " .. path, err) end
  end
end
local function copy_to_tabs(view)
  for _, tab in ipairs(named_tabs(view)) do
    if #tab.terminals == 1 and tab.terminals[1] then sync_tab(tab.terminals[1], tab) end
  end
end

-- The view of a session for a sync, or nil and an error message.
local function view_to_sync(session_id)
  local err = ensure_store()
  if err then return nil, err end
  return session_view(session_id)
end

local function sync_failed(session_id, err)
  rex.log("warn", "pane-theme: gave up keeping the tab themes of " .. tostring(session_id) .. " in step: " .. err)
end

-- The last event of a kind for a window or a session (key): an older one that still waits
-- for the view gives way to it.
local latest = {}

-- Keeps the tabs of a session in step, from one view of it. An event can come before the
-- view shows its change (Rex sends a rename before the view changes), so the view is only
-- used once shown(view) says it does; until then, and while it cannot be read, it is asked
-- again from a timer, READY_TRIES times. A session that is gone ends it. key: see latest;
-- nil for a sync no event asked for.
local function sync_session(session_id, shown, key)
  local turn = {}
  if key then latest[key] = turn end
  local function try(left)
    if key and latest[key] ~= turn then return end
    local view, err = view_to_sync(session_id)
    local ready = view and shown(view)
    if not ready and not rpc_gone(err) and left > 1 then
      rex.after(READY_WAIT, function() try(left - 1) end)
      return
    end
    if key and latest[key] == turn then latest[key] = nil end
    if ready then
      forget_split_tabs(view)
      copy_to_tabs(view)
    elseif not rpc_gone(err) then
      sync_failed(session_id, err or "the server's view never showed the change")
    end
  end
  try(READY_TRIES)
end

-- Panes that appeared or closed, by session: { [block id] = { created, left } }, the last
-- event of each. A burst (a workspace opened or closed) is one timer and one pass over the
-- first view that shows every change. Each pane is waited for READY_TRIES times and then
-- left out: a detached one never shows up, and one that was closed and is back stays. Only
-- the copying waits: a split is taken from every view on the way, since the pane whose
-- theme the tab has can be closed before the wait is over.
local changed_panes = {}

local function sync_panes(session_id)
  local panes = changed_panes[session_id]
  local view, err = view_to_sync(session_id)
  if view then forget_split_tabs(view) end
  local there, waiting = {}, false
  for _, w in ipairs(list_of(view and view.windows)) do
    for _, b in ipairs(window_blocks(w)) do
      if b.block_id then there[b.block_id] = true end
    end
  end
  for block_id, p in pairs(panes) do
    p.left = p.left - 1
    if p.left > 0 and not (view and (there[block_id] == true) == p.created) then waiting = true end
  end
  if waiting and not rpc_gone(err) then
    rex.after(READY_WAIT, function() sync_panes(session_id) end)
    return
  end
  changed_panes[session_id] = nil
  if view then copy_to_tabs(view) elseif not rpc_gone(err) then sync_failed(session_id, tostring(err)) end
end

-- A pane that appeared can only take an entry away (from a tab it splits), so without any
-- tab entry it is not worth a call.
local function pane_changed(session_id, block_id, created)
  local panes = changed_panes[session_id]
  if not panes then
    if created and not has_tabs() then return end
    panes = {}
    changed_panes[session_id] = panes
    rex.after(READY_WAIT, function() sync_panes(session_id) end)
  end
  panes[block_id] = { created = created, left = READY_TRIES }
end

-- Every session of the start listing with a terminal: with any tab entry in the store, a
-- split tab may have one to lose; without, only a session that has a terminal with its own
-- entry has something to copy, and the others cost no call.
local function sync_all(snapshot)
  local asked, any = {}, has_tabs()
  for _, b in ipairs(snapshot.blocks) do
    if b.terminal and not asked[b.session_id] and (any or lookup("panes", b.block_id)) then
      asked[b.session_id] = true
      sync_session(b.session_id, function() return true end)
    end
  end
end

-- Themes the terminal blocks of a new or restored session. Its blocks can show up
-- over several listings (a session back from undo announces none of them, and its
-- first block may not be listed yet), so this keeps looking for READY_TRIES times
-- READY_WAIT, theming each new terminal block once. Stops when the session is gone.
local function theme_new_blocks(session_id, left, queued)
  local ids, kinds_or_err = terminal_blocks(session_id)
  for _, id in ipairs(ids or {}) do
    if mark_new(id) or (queued and not claimed[id]) then
      start_apply(session_id, id)
      pane_changed(session_id, id, true) -- a new session's first panes are not announced
    end
  end
  local gone = ids == nil and rpc_gone(kinds_or_err)
  if left > 1 and not gone then
    rex.after(READY_WAIT, function() theme_new_blocks(session_id, left - 1, queued) end)
    return
  end
  if ids == nil then poll_failed(session_id, kinds_or_err) end
  work_done()
end

-- Lists the server's sessions and blocks and marks every block as seen. Returns
-- { blocks = { { session_id, block_id, terminal } } }, or nil and an error message.
local function seed_seen()
  local res, err = rex.call("session.list")
  if res == nil then return nil, "cannot list sessions: " .. tostring(err) end
  local snapshot = { blocks = {} }
  for _, s in ipairs(res.sessions or {}) do
    local blocks, berr = rex.call("session.list_blocks", { session_id = s.session_id })
    if blocks ~= nil then
      for _, b in ipairs(blocks.blocks or {}) do
        if b.block_id then
          seen[b.block_id] = true
          snapshot.blocks[#snapshot.blocks + 1] = {
            session_id = s.session_id, block_id = b.block_id, terminal = b.creator_name == TERMINAL,
          }
        end
      end
    elseif not rpc_gone(berr) then -- a session gone meanwhile is fine
      return nil, "cannot list blocks of " .. tostring(s.session_id) .. ": " .. tostring(berr)
    end
  end
  return snapshot
end

-- After a server restart the watcher may have started while the server was still
-- restoring sessions. Lists the server again and themes the terminal blocks the
-- watcher has not seen (blocks it has seen are never touched).
local SWEEP_DELAYS = { 3, 10 }

-- Returns false when a listing failed.
local function sweep_unseen()
  local res, err = rex.call("session.list")
  if res == nil then
    rex.log("warn", "pane-theme: late check: cannot list sessions: " .. tostring(err))
    return false
  end
  local count, ok = 0, true
  for _, s in ipairs(res.sessions or {}) do
    local ids, lerr = terminal_blocks(s.session_id)
    if ids == nil and not rpc_gone(lerr) then -- a session gone meanwhile is fine
      rex.log("warn", "pane-theme: late check: cannot list blocks of " .. tostring(s.session_id) .. ": " .. lerr)
      ok = false
    end
    for _, id in ipairs(ids or {}) do
      if mark_new(id) then
        count = count + 1
        start_apply(s.session_id, id, true)
      end
    end
  end
  if count > 0 then rex.log("info", "pane-theme: late check found " .. count .. " restored block(s)") end
  return ok
end

-- Events that arrive while the watcher is starting (before it has its snapshot and
-- has decided whether the server restarted) wait here, and are handled once it has,
-- so that a restart recovery counts them; also when the restart check was given up.
local started = false
local pending = {}
local announced = {} -- the session and block ids whose creation is among them

local function start_events()
  started = true
  local queued = pending
  pending = {}
  for _, fn in ipairs(queued) do fn() end
end

-- Decides, once the existing blocks are known, whether the server restarted (its
-- instance_id differs from the stored one, or none is stored) and what to do about
-- it. See the header. Whether anything is remembered is not checked up front (that
-- would list the store): a block with nothing remembered is simply left alone. A store
-- that cannot be used is tried again for about 5 s (left tries); after that the check
-- is skipped and the saved instance is left as it is, so the next watcher start
-- handles a restart again.
local function check_server(snapshot, instance, left)
  left = left or READY_TRIES
  local serr = ensure_store()
  if serr then
    if left > 1 then
      rex.after(READY_WAIT, function() check_server(snapshot, instance, left - 1) end)
      return
    end
    rex.log("error", "pane-theme: " .. serr .. "; the server-restart check was skipped")
    start_events()
    return
  end
  if read_value(INSTANCE_PATH) ~= instance then
    -- Recovery exists before the first apply, so a pane of this listing that fails
    -- (a write that timed out, a pane never ready) marks it failed too. The sweeps
    -- still to run keep it from finishing while these applies run.
    local r = { instance = instance, sweeps_left = #SWEEP_DELAYS, failed = false, done = load_progress(instance) }
    recovery = r
    local count, skipped = 0, 0
    for _, b in ipairs(snapshot.blocks) do
      if b.terminal and r.done[b.block_id] then
        claimed[b.block_id] = true
        skipped = skipped + 1
      elseif b.terminal then
        count = count + 1
        -- Listed, but announced while the watcher was starting: it is new.
        start_apply(b.session_id, b.block_id, not (announced[b.session_id] or announced[b.block_id]))
      end
    end
    rex.log("info", "pane-theme: the server restarted (instance " .. instance .. "); re-applying remembered themes to "
      .. count .. " terminal block(s)"
      .. (skipped > 0 and ("; " .. skipped .. " already recovered by an earlier watcher start") or ""))
    for _, delay in ipairs(SWEEP_DELAYS) do
      rex.after(delay, function()
        if not sweep_unseen() then r.failed = true end
        r.sweeps_left = r.sweeps_left - 1
        finish_recovery()
      end)
    end
  else
    -- Same server. A recovered file naming this instance is left from a recovery that
    -- finished (the instance was saved, then removing the file failed or the watcher
    -- was stopped): it is obsolete, so it goes. A file naming another instance is left.
    local text = read_value(PROGRESS_PATH)
    if text and text:match("^[^\n]*") == instance then
      local err = drop_value(PROGRESS_PATH)
      if err then rex.log("warn", "pane-theme: " .. err) end
    end
  end
  start_events()
  sync_all(snapshot)
  -- Nothing is ever pruned: a block or session missing from this listing is no
  -- proof that it is gone (see "Store entries are never pruned" in the header).
end

-- The script is attached to the sessions only after it has loaded, so the first
-- tries can fail with a conflict; seed again from a timer until that works.
local function seed_when_attached(left)
  local snapshot, err = seed_seen()
  local instance
  if snapshot then
    local status, serr = rex.call("server.status")
    instance = status and status.instance_id
    if type(instance) ~= "string" or instance == "" then
      snapshot, err = nil, "cannot read the server's instance id: " .. tostring(serr)
    end
  end
  if snapshot then
    local count = #snapshot.blocks
    rex.log("info", "pane-theme: watching, " .. count .. " existing block(s) seen")
    check_server(snapshot, instance)
  elseif left > 1 then
    rex.after(READY_WAIT, function() seed_when_attached(left - 1) end)
  else
    rex.log("error", "pane-theme: " .. err)
    rex.stop(1) -- launchd starts a fresh watcher; running unseeded could re-theme restored panes
  end
end

-- Registers the handlers. Call it from a script run with `rex do --all`.
function M.watch()
  if STORE_NOTICE then rex.log("info", "pane-theme: " .. STORE_NOTICE) end
  rex.on("block_created", function(ctx, ev)
    if remote_server(ctx) or not ev.block_id then return end
    local function handle(queued)
      pane_changed(ctx.session_id, ev.block_id, true) -- also one that is known: it may have moved here
      if not is_new(ev.block_id, queued) then return end
      busy = busy + 1
      classify_new(ctx.session_id, ev.block_id, READY_TRIES, queued)
    end
    if started then
      handle(false)
    else
      announced[ev.block_id] = true
      pending[#pending + 1] = function() handle(true) end
    end
  end)
  -- A session's first block is created before this script hears about the session,
  -- so session_created covers it. It is also all a restored session announces.
  rex.on("session_created", function(ctx, ev)
    local session = ev.session or {}
    if remote_server(ctx) or not session.session_id then return end
    local function handle(queued)
      busy = busy + 1
      theme_new_blocks(session.session_id, READY_TRIES, queued)
    end
    if started then
      handle(false)
    else
      announced[session.session_id] = true
      pending[#pending + 1] = function() handle(true) end
    end
  end)
  -- What changes the names a pane's theme is remembered by (see sync_session).
  local function on_change(event, watch_for)
    rex.on(event, function(ctx, ev)
      if remote_server(ctx) or not ctx.session_id then return end
      local shown, id = watch_for(ctx, ev)
      local function handle() sync_session(ctx.session_id, shown, event .. " " .. tostring(id)) end
      if started then handle() else pending[#pending + 1] = handle end
    end)
  end
  on_change("window_label_changed", function(_, ev)
    return function(view)
      for _, w in ipairs(list_of(view.windows)) do
        if list_of(w).window_id == ev.window_id then return named(w.label) == named(ev.label) end
      end
      return false
    end, ev.window_id
  end)
  on_change("session_label_changed", function(ctx, ev)
    return function(view) return named(view.label) == named(ev.label) end, ctx.session_id
  end)
  rex.on("block_closed", function(ctx, ev)
    if remote_server(ctx) or not ctx.session_id or not ev.block_id then return end
    local function handle() pane_changed(ctx.session_id, ev.block_id, false) end
    if started then handle() else pending[#pending + 1] = handle end
  end)
  seed_when_attached(READY_TRIES)
end

local function restart_freebsd_watcher()
  local service = "rex_pane_theme"
  local r, err = rex.exec({ "/usr/sbin/service", service, "restart" })
  if r == nil then error("cannot run /usr/sbin/service to restart " .. service .. ": " .. tostring(err), 0) end
  if not r.ok then
    local status = r.timed_out and "timed out" or ("exit " .. tostring(r.code))
    local detail = (r.stderr or ""):gsub("%s+$", "")
    error("could not restart " .. service .. " (" .. status .. ")" .. (detail ~= "" and ": " .. detail or ""), 0)
  end
  return { restarted = service }
end

local set_up = false

function M.setup(opts)
  if set_up then return end
  set_up = true
  local freebsd_watcher = type(opts) == "table" and rawget(opts, "watcher") == "freebsd"

  rex.action{
    name = "pane_theme",
    title = "Pane: Set Theme…",
    description = "Change the colors of the focused terminal pane",
    keywords = "theme color colour palette",
    args = { theme = "string?" },
    run = function(ctx, args)
      args = args or {}
      if remote_server(ctx) then return forward(ctx, "pane_theme", args) end
      local mine = start_notices()
      local id = choose(args, "Pane theme", ctx, true)
      if id == nil then return with_warning(nil, mine) end
      local theme, rerr = resolve(id)
      if not theme then fail_with(rerr, mine) end
      if not ctx.block_id then fail_with("no block to apply the theme to", mine) end
      -- The pane's tab. Asked before anything is saved: a server call can suspend the
      -- action, and none may sit between the pane's save and the tab's.
      local view, verr = session_view(ctx.session_id)
      local tab, split = nil, nil
      if view then tab, split = tab_of(view, ctx.block_id) end
      if split and id ~= "default" then tab = nil end
      if verr then
        notice("cannot read the session's tabs (" .. verr .. "), so " .. (id == "default"
          and "a theme remembered for the pane's tab is not forgotten"
          or "this theme will not follow a reopened workspace"))
      end
      -- What decides this pane before the save (see observe).
      local pane_before = lookup("panes", ctx.block_id)
      local session_before = lookup("session_ids", ctx.session_id)
      -- The choice is saved (or forgotten) first, so it holds even when the write fails.
      local persist_err, tab_done = remember_pane(ctx.block_id, tab, id)
      local policy = persist_err and ("; theme not remembered: " .. persist_err) or ""
      local want_pane = pane_before
      if not persist_err then want_pane = (id ~= "default") and id or nil end
      local path, pid_or_err = tty_path(ctx.block_id)
      if not path then fail_with(pid_or_err .. policy, mine) end
      -- Its own saved override decides the pane alone; otherwise the session's id too.
      local own_override = not persist_err and id ~= "default"
      local now, oerr = observe(ctx.block_id, ctx.session_id, want_pane, session_before, own_override)
      if not now then
        fail_with("cannot tell whether this choice still holds for " .. ctx.block_id .. ", so it was not applied: "
          .. oerr .. policy, mine)
      end
      if now ~= "holds" then
        local result = { block_id = ctx.block_id, skipped = { ctx.block_id } }
        if persist_err then result.note = "theme not remembered: " .. persist_err end
        return with_store_notice(with_warning(result, mine,
          "another theme was chosen for this pane while this one was being applied; the pane was left to it"))
      end
      local err = write_tty(path, pid_or_err, theme)
      if err ~= nil then fail_with(err .. policy, mine) end
      local result = { applied = id, block_id = ctx.block_id }
      if persist_err then
        result.note = "theme not remembered: " .. persist_err
      elseif id == "default" then
        result.forgotten = ctx.block_id
      else
        result.remembered = ctx.block_id
      end
      if tab_done then result.tab = tab.label end
      return with_store_notice(with_warning(result, mine))
    end,
  }

  rex.action{
    name = "session_theme",
    title = "Session: Set Theme…",
    description = "Change the colors of every terminal pane in the session",
    keywords = "theme color colour palette",
    args = { theme = "string?" },
    run = function(ctx, args)
      args = args or {}
      if remote_server(ctx) then return forward(ctx, "session_theme", args) end
      local mine = start_notices()
      local id = choose(args, "Session theme", ctx, false)
      if id == nil then return with_warning(nil, mine) end
      local theme, rerr = resolve(id)
      if not theme then fail_with(rerr, mine) end
      -- The panes are listed twice. A pane that opens now can still take its tab's old theme
      -- as its own, so the tabs' themes are forgotten first, and only then are the panes
      -- listed whose entries go: one that took it is among them. The first listing only
      -- makes sure that the server answers before anything is changed.
      local label, lerr = session_label(ctx.session_id)
      local res, berr = rex.call("session.list_blocks", { session_id = ctx.session_id })
      if res == nil then fail_with(tostring(berr) .. "; nothing was changed", mine) end
      local kept = label and forget_tabs(label) -- a failure shows up again in remember_session
      res, berr = rex.call("session.list_blocks", { session_id = ctx.session_id })
      if res == nil then
        fail_with(tostring(berr) .. "; " .. (not label and "nothing was changed"
          or (kept or "the themes remembered for this session's tabs were forgotten") .. "; nothing else was changed"), mine)
      end
      local terminals, all = {}, {}
      for _, b in ipairs(res.blocks or {}) do
        if b.block_id then
          all[#all + 1] = b.block_id
          if b.creator_name == TERMINAL then terminals[#terminals + 1] = b.block_id end
        end
      end
      -- What decides each pane before the save (see observe).
      local session_before, pane_before = lookup("session_ids", ctx.session_id), {}
      for _, block_id in ipairs(terminals) do pane_before[block_id] = lookup("panes", block_id) end
      -- The policy is saved (or forgotten) first, so it holds even when a pane fails.
      if lerr then
        notice("cannot read the session's name (" .. lerr .. "), so " .. (id == "default"
          and "a theme remembered by the name, or for its tabs, is not forgotten"
          or "this theme is remembered for this session's id only and will not follow a workspace reopened under its name,"
            .. " and themes remembered for its tabs are not forgotten"))
      end
      local persist_err, label_done, label_skipped, id_done, cleared = remember_session(ctx.session_id, label, all, id)
      local want_session = session_before
      if id_done then want_session = (id ~= "default") and id or nil end
      local who = label_done and label or ctx.session_id -- what the theme is remembered by
      -- rex.log does nothing in an action, so the result is where the user learns this.
      local warning = (label_skipped and not persist_err and id ~= "default")
        and ("the session name \"" .. label .. "\" is too long to remember (more than " .. KEY_MAX
          .. " bytes as a file name), so this theme will not follow a workspace reopened under that name;"
          .. " it is remembered for this session's id only")
        or nil
      local done, failed, skipped, superseded = {}, {}, {}, false
      for _, block_id in ipairs(terminals) do
        -- Finding a pane's process takes a while, in which another action may choose
        -- for this pane or this session: write only while what this action left still
        -- holds (observe), else leave the pane to the newer choice.
        local path, pid_or_err = tty_path(block_id)
        local want_pane = pane_before[block_id]
        if cleared[block_id] then want_pane = nil end
        local err = nil
        if not path then
          err = pid_or_err
        else
          local now, oerr = observe(block_id, ctx.session_id, want_pane, want_session, false)
          if not now then
            err = "cannot tell whether this choice still holds, so it was not applied: " .. oerr
          elseif now ~= "holds" then
            skipped[#skipped + 1] = block_id
            if now == "session" then superseded = true end
          else
            err = write_tty(path, pid_or_err, theme)
            if err == nil then done[#done + 1] = block_id end
          end
        end
        if err ~= nil then failed[#failed + 1] = block_id .. ": " .. tostring(err) end
      end
      -- What is remembered, by what was saved and what was observed: nothing is claimed
      -- when a save failed or another theme was chosen for the session meanwhile.
      local overtaken = "another theme was chosen for this session while this one was being applied;"
        .. " the panes listed as skipped were left to it"
      local policy
      if persist_err then
        policy = "; theme not remembered: " .. persist_err .. (superseded and ("; " .. overtaken) or "")
      elseif superseded then
        policy = "; " .. overtaken
      elseif id == "default" then
        policy = "; forgotten for " .. who
      else
        policy = "; remembered for " .. who .. (warning and ("; " .. warning) or "")
      end
      if #failed > 0 then
        fail_with("applied to " .. #done .. " block(s), failed on " .. #failed .. ": "
          .. table.concat(failed, "; ")
          .. (#skipped > 0 and ("; left to a newer choice: " .. table.concat(skipped, ", ")) or "") .. policy, mine)
      end
      -- applied is the theme this action chose; blocks lists the panes it wrote.
      local result = { applied = id, blocks = done, skipped = #skipped > 0 and skipped or nil }
      if persist_err then result.note = "theme not remembered: " .. persist_err end
      if superseded then
        warning = (warning and (warning .. "; ") or "") .. overtaken
      elseif not persist_err then
        if id == "default" then result.forgotten = who else result.remembered = who end
      end
      return with_store_notice(with_warning(result, mine, warning))
    end,
  }

  rex.action{
    name = "pane_theme_favorite",
    title = "Pane: Add Theme to Favorites",
    description = "Add the focused pane's current theme to the favorites shown first in the theme pickers",
    keywords = "theme color colour palette favorite favourite star",
    args = { theme = "string?" },
    run = function(ctx, args)
      args = args or {}
      if remote_server(ctx) then return forward(ctx, "pane_theme_favorite", args) end
      local mine = start_notices()
      local id = args.theme
      if id == nil or id == "" then
        local serr = ensure_store()
        if serr then fail_with(serr, mine) end
        id = current_in(ctx, true)
        if not id then
          fail_with("this pane's theme isn't known; set it with Pane: Set Theme… first", mine)
        end
      end
      if id == "default" then fail_with("Default is always listed; there is nothing to favorite", mine) end
      local theme, rerr = resolve(id)
      if not theme then fail_with(rerr, mine) end
      local serr = ensure_store()
      if serr then fail_with(serr, mine) end
      local added = false
      if not lookup("favorites", id) then -- one already there keeps its place
        local found, ferr = read_favorites()
        if not found then fail_with(ferr, mine) end
        local err = remember("favorites", id, favorite_stamp(found))
        if err then fail_with(err, mine) end
        added = true
      end
      local item = load_cache().by_id[id]
      return with_store_notice(with_warning({ favorite = id, name = item and item.title or id, added = added }, mine))
    end,
  }

  rex.action{
    name = "pane_theme_unfavorite",
    title = "Pane: Remove Theme from Favorites…",
    description = "Remove a theme from the favorites shown first in the theme pickers",
    keywords = "theme color colour palette favorite favourite star remove",
    args = { theme = "string?" },
    run = function(ctx, args)
      args = args or {}
      if remote_server(ctx) then return forward(ctx, "pane_theme_unfavorite", args) end
      local mine = start_notices()
      local id = args.theme
      if id == nil or id == "" then
        local favorites, ferr = list_favorites()
        if not favorites then fail_with(ferr, mine) end
        local c = load_cache()
        local items = {}
        for _, f in ipairs(favorites) do
          local base = c.by_id[f]
          items[#items + 1] = {
            id = f, title = base and base.title or f,
            subtitle = base and base.subtitle or "no longer available", icon = "star",
          }
        end
        if #items == 0 then fail_with("there are no favorite themes to remove", mine) end
        local why
        id, why = rex.ui.pick{ title = "Remove favorite", placeholder = "Filter favorites", items = items }
        if id == nil then
          if why ~= "cancelled" then notice("no favorite chosen (" .. tostring(why) .. ")") end
          return with_warning(nil, mine)
        end
      end
      local serr = ensure_store()
      if serr then fail_with(serr, mine) end
      if not lookup("favorites", id) then fail_with(id .. " is not in the favorites", mine) end
      local err = remember("favorites", id, nil)
      if err then fail_with(err, mine) end
      local item = load_cache().by_id[id]
      return with_store_notice(with_warning({ unfavorited = id, name = item and item.title or id }, mine))
    end,
  }

  rex.action{
    name = "pane_theme_watch_restart",
    title = "Pane Theme: Restart Auto-Apply",
    description = "Restart the watcher that applies remembered session themes to new panes",
    keywords = "theme color colour watch remember restart",
    args = {},
    run = function(ctx, args)
      args = args or {}
      if remote_server(ctx) then return forward(ctx, "pane_theme_watch_restart", args) end
      if freebsd_watcher then return restart_freebsd_watcher() end
      local u, uerr = rex.exec({ "id", "-u" })
      if u == nil or not u.ok then error("cannot find the user id: " .. tostring(uerr or (u and u.stderr)), 0) end
      local target = "gui/" .. u.stdout:match("%d+") .. "/" .. AGENT_LABEL
      local r, err = rex.exec({ "launchctl", "kickstart", "-k", target })
      if r == nil then error("cannot run launchctl: " .. tostring(err), 0) end
      if not r.ok then
        error("the auto-apply agent could not be restarted (" .. target .. "): "
          .. r.stderr:gsub("%s+$", "") .. ". If it is not installed: launchctl bootstrap gui/"
          .. u.stdout:match("%d+") .. " " .. AGENT_PLIST, 0)
      end
      return { restarted = target }
    end,
  }
end

return M
