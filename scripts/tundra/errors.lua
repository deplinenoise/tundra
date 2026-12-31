-- errors.lua - errors that point at the user's build scripts
--
-- Errors in build scripts are reported against the user's own files rather
-- than tundra's internals: each error carries a site (file and line in a user
-- script), and optionally the user's frames from the Lua call stack and lines
-- of context ("while generating unit ..."). Tundra's own call stack is shown
-- only when no user code is involved, or when TUNDRA_LUA_TRACEBACK is set.

module(..., package.seeall)

local native = require "tundra.native"
local is_windows = native.host_platform == "windows"

local function normalize_source(s)
  if is_windows then
    return s:gsub("\\", "/"):lower()
  end
  return s:gsub("\\", "/")
end

-- The "@<dir>/" prefix shared by the source names of tundra's own scripts,
-- or nil if they are loaded by bare relative names ("@tundra/errors.lua").
local script_root = nil
do
  local src = debug.getinfo(1, "S").source
  local root = src:match("^(@.*[/\\])tundra[/\\]errors%.lua$")
  if root then
    script_root = normalize_source(root)
  end
end

-- Read via C++ so TUNDRA_LUA_TRACEBACK isn't recorded in the DAG's
-- EnvSignatures: enabling tracebacks shouldn't force a DAG rebuild.
local show_internal = native.show_lua_traceback == true

-- True if a chunk source name (as given by debug.getinfo) is a file written
-- by the user rather than one of tundra's scripts.
function is_user_source(source)
  if type(source) ~= "string" or source:sub(1, 1) ~= "@" then
    return false
  end
  local norm = normalize_source(source)
  if script_root then
    if norm:sub(1, #script_root) == script_root then
      return false
    end
  elseif norm:match("^@tundra/") or norm == "@strict.lua" then
    -- Tundra's scripts loaded relative to the current directory.
    return false
  end
  return true
end

local function site_of(info)
  return { File = info.source:sub(2), Line = info.currentline }
end

-- Returns the innermost user-script frame on the stack as { File, Line },
-- starting 'level' frames above the caller, or nil if there is none.
function user_frame(level)
  level = (level or 1) + 1
  while true do
    local info = debug.getinfo(level, "Sl")
    if not info then
      return nil
    end
    if info.what ~= "C" and is_user_source(info.source) and info.currentline > 0 then
      return site_of(info)
    end
    level = level + 1
  end
end

function format_site(site)
  if not site then
    return "?"
  end
  return string.format("%s:%d", site.File, site.Line)
end

local function describe_function(info)
  if info.what == "main" then
    return "main chunk"
  elseif info.name then
    return string.format("function '%s'", info.name)
  else
    return string.format("function <%s:%d>", info.source:sub(2), info.linedefined)
  end
end

-- The user frames on the stack, innermost first, as printable strings.
local function user_trace(level)
  local frames = {}
  level = level + 1
  while true do
    local info = debug.getinfo(level, "Sln")
    if not info then
      break
    end
    if info.what ~= "C" and is_user_source(info.source) then
      frames[#frames + 1] = string.format("%s:%d: in %s", info.source:sub(2), info.currentline, describe_function(info))
    end
    level = level + 1
  end
  return frames
end

local UserError = {}
UserError.__index = UserError

function is_user_error(obj)
  return getmetatable(obj) == UserError
end

-- Create an error object. Fields:
--   Message  - the error text
--   Site     - { File, Line } in a user script, or nil
--   Trace    - array of user stack frame strings, innermost first, or nil
--   Context  - array of "while ..." lines, innermost first
--   Internal - tundra's full Lua traceback, shown on request only
function new(fields)
  fields.Context = fields.Context or {}
  return setmetatable(fields, UserError)
end

-- Raise an error at 'site' (nil for the innermost user frame).
function raise_at(site, msg, ...)
  error(new { Message = string.format(msg, ...), Site = site or user_frame(2) }, 0)
end

-- Raise an error at the innermost user frame on the stack.
function raise(msg, ...)
  error(new { Message = string.format(msg, ...), Site = user_frame(2) }, 0)
end

-- Add a line of context to an error object, if it is one of ours. Fills in
-- the site from 'site' if the error has none yet. Returns the error.
function add_context(err, site, msg, ...)
  if is_user_error(err) then
    if not err.Site then
      err.Site = site
    end
    err.Context[#err.Context + 1] = string.format(msg, ...)
  end
  return err
end

-- Error handler for xpcall. Turns any error into an error object, capturing
-- the user's frames on the stack at the point of the error. Errors that are
-- already error objects pass through unchanged.
function handler(err)
  if is_user_error(err) then
    if not err.Internal then
      err.Internal = debug.traceback("", 2)
    end
    return err
  end

  -- Legacy syntax errors: { Class = ..., Message = ... }
  if type(err) == "table" and err.Message then
    return new {
      Message  = tostring(err.Message),
      Site     = user_frame(2),
      Internal = debug.traceback("", 2),
    }
  end

  local msg = tostring(err)

  -- Lua errors start with "source:line: ". The site is taken from the stack
  -- instead (the message's source name can be truncated). If the message
  -- names a place other than the site, a Lua error happened inside tundra,
  -- which is kept as a note. Messages raised on purpose with error() (or
  -- errorf) explain themselves and get no note.
  local site = user_frame(2)
  local internal_location = nil
  local raiser = debug.getinfo(2, "f")
  local deliberate = raiser and raiser.func == error
  local location, rest = msg:match("^([^\n]-:%d+): (.*)$")
  if location then
    msg = rest
    if deliberate then
      -- no note
    elseif site then
      local site_str = format_site(site)
      local same = location == site_str
        or (location:sub(1, 3) == "..." and site_str:sub(-(#location - 3)) == location:sub(4))
      if not same then
        internal_location = location
      end
    else
      internal_location = location
    end
  end

  local trace = user_trace(2)
  return new {
    Message  = msg,
    Site     = site,
    Trace    = #trace > 0 and trace or nil,
    InternalLocation = internal_location,
    Internal = debug.traceback("", 2),
  }
end

function format(err)
  if not is_user_error(err) then
    return tostring(err)
  end

  local lines = {}
  local msg = err.Message
  if err.InternalLocation then
    msg = msg .. string.format(" (raised inside tundra at %s)", err.InternalLocation)
  end
  if err.Site then
    lines[#lines + 1] = string.format("%s(%d): error: %s", err.Site.File, err.Site.Line, msg)
  else
    lines[#lines + 1] = string.format("error: %s", msg)
  end

  if err.Trace and #err.Trace > 1 then
    lines[#lines + 1] = "  build script stack (innermost first):"
    for _, frame in ipairs(err.Trace) do
      lines[#lines + 1] = "    " .. frame
    end
  end

  for _, ctx in ipairs(err.Context) do
    lines[#lines + 1] = "  " .. ctx
  end

  -- Tundra's own traceback is noise when the error can be attributed to
  -- the user's scripts; show it when it can't, or when asked for.
  local attributed = err.Site or #err.Context > 0
  if err.Internal and (show_internal or not attributed) then
    lines[#lines + 1] = "  tundra Lua traceback:" .. err.Internal:gsub("\n", "\n  ")
  end

  return table.concat(lines, "\n")
end

UserError.__tostring = format

-- Short printable description of a value for error messages.
function describe_value(v)
  local t = type(v)
  if t == "string" then
    if #v > 60 then v = v:sub(1, 57) .. "..." end
    return string.format("string %q", v)
  elseif t == "number" or t == "boolean" then
    return string.format("%s (%s)", t, tostring(v))
  elseif t == "table" and getmetatable(v) and rawget(v, "Decl") then
    return "a unit"
  else
    return t
  end
end

local function edit_distance(a, b)
  local prev = {}
  for j = 0, #b do prev[j] = j end
  for i = 1, #a do
    local cur = { [0] = i }
    for j = 1, #b do
      local cost = (a:byte(i) == b:byte(j)) and 0 or 1
      cur[j] = math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
    end
    prev = cur
  end
  return prev[#b]
end

-- Returns " (did you mean 'x'?)" for the candidate closest to 'name', or "".
-- 'candidates' is an array or a set (keys) of strings.
function suggest(name, candidates)
  if type(name) ~= "string" then
    return ""
  end
  local best, best_dist = nil, nil
  local function consider(c)
    if type(c) ~= "string" then return end
    local d = edit_distance(name:lower(), c:lower())
    if not best_dist or d < best_dist or (d == best_dist and c < best) then
      best, best_dist = c, d
    end
  end
  for k, v in pairs(candidates) do
    consider(type(k) == "string" and k or v)
  end
  if best and best_dist <= math.max(2, (#name - #name % 3) / 3) then
    return string.format(" (did you mean '%s'?)", best)
  end
  return ""
end

-- Sorted, comma-separated list of the keys of a set (or values of an array).
function list_names(t)
  local names = {}
  for k, v in pairs(t) do
    names[#names + 1] = tostring(type(k) == "string" and k or v)
  end
  table.sort(names)
  return table.concat(names, ", ")
end

-- Raise an error at 'site' if table 'tab' has a key not in the set
-- 'allowed'. 'what' describes the table, e.g. "Config \"foo\"".
function check_keys(tab, allowed, what, site)
  for k, _ in pairs(tab) do
    if not allowed[k] then
      if type(k) == "string" then
        raise_at(site, "%s: unknown key '%s'%s; allowed keys are: %s", what, k, suggest(k, allowed), list_names(allowed))
      else
        raise_at(site, "%s: unexpected array element %s; allowed keys are: %s", what, tostring(k), list_names(allowed))
      end
    end
  end
end

-- Find a variable in the user's scripts on the stack that holds 'value':
-- a local or upvalue of a user function, or a global of a build script.
-- Returns { Name, File } or nil. Lua doesn't record where a table was
-- created, so this is how an error can say which table it is about.
function find_variable(value, level)
  level = (level or 1) + 1
  while true do
    local info = debug.getinfo(level, "Sf")
    if not info then
      return nil
    end
    if info.what ~= "C" and is_user_source(info.source) then
      local file = info.source:sub(2)
      local i = 1
      while true do
        local name, v = debug.getlocal(level, i)
        if not name then break end
        if rawequal(v, value) and name:sub(1, 1) ~= "(" then
          return { Name = name, File = file }
        end
        i = i + 1
      end
      i = 1
      while info.func do
        local name, v = debug.getupvalue(info.func, i)
        if not name then break end
        if rawequal(v, value) then
          return { Name = name, File = file }
        end
        i = i + 1
      end
      local env = info.func and getfenv(info.func)
      if type(env) == "table" and env ~= _G then
        for name, v in pairs(env) do
          if rawequal(v, value) and type(name) == "string" then
            return { Name = name, File = file }
          end
        end
      end
    end
    level = level + 1
  end
end

local source_lines_cache = {}
local function source_lines(file)
  local lines = source_lines_cache[file]
  if lines == nil then
    lines = false
    local f = io.open(file, "r")
    if f then
      lines = {}
      for line in f:lines() do
        lines[#lines + 1] = line
      end
      f:close()
    end
    source_lines_cache[file] = lines
  end
  return lines or nil
end

local function escape_lua_pattern(s)
  return (s:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"))
end

-- Replace quoted strings with empty quotes and strip "--" comments outside
-- strings in a single linear pass, so "--" inside strings (e.g. "--std=c++14")
-- doesn't hide closing braces later on the line.
local function strip_strings_and_comments(line)
  local out = {}
  local i, len = 1, #line
  while i <= len do
    local ch = line:sub(i, i)
    if ch == '"' or ch == "'" then
      local q = ch
      out[#out + 1] = q
      i = i + 1
      while i <= len do
        local c = line:sub(i, i)
        if c == "\\" then
          i = i + 2
        elseif c == q then
          i = i + 1
          break
        else
          i = i + 1
        end
      end
      out[#out + 1] = q
    elseif ch == "-" and line:sub(i + 1, i + 1) == "-" then
      break
    else
      out[#out + 1] = ch
      i = i + 1
    end
  end
  return table.concat(out)
end

-- Best-effort site of a table assigned to the variable 'name' in 'file'
-- (e.g. "local common = { ... }"), or of 'key' inside that table if given.
-- Returns nil if the definition can't be found unambiguously.
function find_table_site(file, name, key)
  if type(name) ~= "string" then
    return nil
  end
  local lines = source_lines(file)
  if not lines then
    return nil
  end

  local escaped_name = escape_lua_pattern(name)
  local start = nil
  local def_pat1 = "^%s*local%s+" .. escaped_name .. "%s*=%s*{"
  local def_pat2 = "^%s*" .. escaped_name .. "%s*=%s*{"
  for i, line in ipairs(lines) do
    local code = strip_strings_and_comments(line)
    if code:match(def_pat1) or code:match(def_pat2) then
      if start then
        return nil -- defined more than once; don't guess
      end
      start = i
    end
  end
  if not start then
    return nil
  end

  if type(key) == "string" then
    -- Look for the key directly inside the table's braces (not in nested
    -- tables). Strings and comments are blanked first so that braces in
    -- them don't count; keys split across lines aren't found.
    local escaped_key = escape_lua_pattern(key)
    local function has_key(segment)
      return segment:match("^%s*" .. escaped_key .. "%s*=") or segment:match("[,;%s]" .. escaped_key .. "%s*=")
    end
    local depth = 0
    for i = start, #lines do
      local code = strip_strings_and_comments(lines[i])
      local pos = 1
      if i == start then
        local open_brace = code:find("{", 1, true)
        if not open_brace then
          return { File = file, Line = start }
        end
        pos = open_brace + 1
        depth = 1
      end
      -- Walk the line, checking for the key wherever we're at depth 1.
      while pos <= #code + 1 do
        local next_brace = code:find("[{}]", pos)
        if depth == 1 and has_key(code:sub(pos, (next_brace or #code + 1) - 1)) then
          return { File = file, Line = i }
        end
        if not next_brace then break end
        depth = depth + (code:sub(next_brace, next_brace) == "{" and 1 or -1)
        if depth <= 0 then
          return { File = file, Line = start }
        end
        pos = next_brace + 1
      end
    end
  end

  return { File = file, Line = start }
end

-- Report an error and exit.
function die(err)
  io.stdout:flush()
  io.stderr:write(format(err), "\n")
  os.exit(1)
end
