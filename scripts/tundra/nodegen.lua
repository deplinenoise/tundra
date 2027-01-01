module(..., package.seeall)

local unitgen   = require "tundra.unitgen"
local util      = require "tundra.util"
local path      = require "tundra.path"
local depgraph  = require "tundra.depgraph"
local buildfile = require "tundra.buildfile"
local native    = require "tundra.native"
local errors    = require "tundra.errors"

local validators -- defined below
local config_matches -- defined below

local ide_backend = nil

local current = nil

local _nodegen = { }
_nodegen.__index = _nodegen

local function unit_label(self)
  local name = self.Decl and self.Decl.Name
  if type(name) == "string" then
    return string.format("%s %q", self.Keyword or "unit", name)
  end
  return self.Keyword or "unit"
end

-- Raise an error about a unit's declaration, at the place it was declared.
-- 'path' says where in the declaration the problem is, e.g. "Sources[2]".
local function decl_error(self, path, msg, ...)
  local where = unit_label(self)
  if path then
    where = where .. ": " .. path
  end
  errors.raise_at(self.DeclSite, "%s: %s", where, string.format(msg, ...))
end

-- Everything a declaration can refer to: set by set_build_info() before
-- units are parsed. When nil (e.g. when nodegen is used on its own), the
-- checks that need it are skipped.
local known = nil

-- Escape Lua pattern metacharacters in one component of a Config pattern,
-- treating only '*' as a wildcard matching one or more identifier characters.
local function escape_glob_part(part)
  return (part:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"):gsub("%%%*", "[%%w_]+"))
end

-- Split a Config pattern ("platform-toolset-variant-subvariant") into its
-- dash-separated parts, rejecting empty patterns, empty parts (e.g. "a--b")
-- and patterns with more than 4 parts. Returns parts array or (nil, reason).
local function split_config_pattern(p)
  if p == "" then
    return nil, "pattern is empty"
  end
  local parts = {}
  local start = 1
  while true do
    local dash = p:find("-", start, true)
    local part = dash and p:sub(start, dash - 1) or p:sub(start)
    if part == "" then
      return nil, "pattern has an empty component"
    end
    parts[#parts + 1] = part
    if #parts > 4 then
      return nil, "pattern has more than 4 dash-separated parts"
    end
    if not dash then
      break
    end
    start = dash + 1
  end
  return parts
end

-- Lua pattern matching a build id for a Config filter pattern such as
-- "win*-*-debug".
local pattern_cache = {}
local function get_cached_pattern(p)
  local v = pattern_cache[p]
  if not v then
    local comp = '[%w_]+'
    local parts = split_config_pattern(p)
    if parts then
      local p1 = parts[1] and escape_glob_part(parts[1]) or comp
      local p2 = parts[2] and escape_glob_part(parts[2]) or comp
      local p3 = parts[3] and escape_glob_part(parts[3]) or comp
      local p4 = parts[4] and escape_glob_part(parts[4]) or comp
      v = string.format('^%s%%-%s%%-%s%%-%s$', p1, p2, p3, p4)
    else
      -- Invalid patterns never match any build id.
      v = '^$'
    end
    pattern_cache[p] = v
  end
  return v
end

local function part_matches_any(part, names)
  local pat = '^' .. escape_glob_part(part) .. '$'
  for _, n in ipairs(names) do
    if n:match(pat) then
      return true
    end
  end
  return false
end

-- Returns nil if 'pattern' can match some declared build id, or a
-- description of why it can't.
local pattern_problem_cache = {}
local function config_pattern_problem(pattern)
  local parts, syntax_err = split_config_pattern(pattern)
  if not parts then
    return syntax_err
  end
  if not known then
    return nil
  end
  local cached = pattern_problem_cache[pattern]
  if cached ~= nil then
    return cached or nil
  end

  local result = false
  local lpat = get_cached_pattern(pattern)
  local found = false
  for _, cfg in ipairs(known.Configs) do
    for _, var in ipairs(known.Variants) do
      for _, sub in ipairs(known.SubVariants) do
        if (cfg .. '-' .. var .. '-' .. sub):match(lpat) then
          found = true
          break
        end
      end
      if found then break end
    end
    if found then break end
  end

  if not found then
    -- Name the first part that matches nothing, if there is one.
    local platforms, toolsets = {}, {}
    for _, cfg in ipairs(known.Configs) do
      local p, t = unitgen.match_build_id(cfg)
      platforms[#platforms + 1] = p
      toolsets[#toolsets + 1] = t
    end
    local kinds = {
      { "platform", platforms },
      { "toolset", toolsets },
      { "variant", known.Variants },
      { "subvariant", known.SubVariants },
    }
    for i, kind in ipairs(kinds) do
      local part = parts[i] or '*'
      if not part_matches_any(part, kind[2]) then
        result = string.format("no configuration has the %s %q (known %ss: %s)",
          kind[1], part, kind[1], errors.list_names(util.make_lookup_table(kind[2])))
        break
      end
    end
    if not result then
      result = string.format("it matches no declared configuration (configurations: %s; variants: %s; subvariants: %s)",
        errors.list_names(known.Configs), errors.list_names(known.Variants), errors.list_names(known.SubVariants))
    end
  end

  pattern_problem_cache[pattern] = result
  return result or nil
end

-- Check a Config filter value: a pattern string or a (nested) list of them.
local function check_config_filter(self, path, value)
  local t = type(value)
  if t == "string" then
    local problem = config_pattern_problem(value)
    if problem then
      decl_error(self, path, "Config pattern %q can never match: %s", value, problem)
    end
  elseif t == "table" and not getmetatable(value) then
    for k, v in pairs(value) do
      if type(k) ~= "number" then
        decl_error(self, path, "unexpected key '%s' in a list of Config patterns", tostring(k))
      end
      check_config_filter(self, string.format("%s[%d]", path, k), v)
    end
  else
    decl_error(self, path, "expected a Config pattern such as \"*-gcc-*\" or a list of them, got %s", errors.describe_value(value))
  end
end

local function is_unit_or_node(v)
  return depgraph.is_node(v) or (type(v) == "table" and getmetatable(v) and rawget(v, "Decl") ~= nil)
end

-- Check a list of strings with optional nested lists carrying Config
-- filters, as used by Defines, Libs, values in Env and so on:
--   { "a", { "b", "c"; Config = "win*-*-*" } }
-- With 'allow_units', items can also be units and DAG nodes; values that go
-- into the environment can only be strings.
local function check_filter_list(self, path, value, allow_units)
  if type(value) == "string" then
    return
  end
  if type(value) ~= "table" or getmetatable(value) then
    decl_error(self, path, "expected a string or a list of strings, got %s", errors.describe_value(value))
  end
  for k, v in pairs(value) do
    local kt = type(k)
    if kt == "number" then
      local sub = string.format("%s[%d]", path, k)
      if type(v) == "table" and not getmetatable(v) then
        check_filter_list(self, sub, v, allow_units)
      elseif allow_units and is_unit_or_node(v) then
        -- fine
      elseif type(v) ~= "string" then
        decl_error(self, sub, "expected a string or a nested list, got %s", errors.describe_value(v))
      end
    elseif k == "Config" then
      check_config_filter(self, path .. ".Config", v)
    else
      decl_error(self, path, "unknown key '%s'%s; a filtered list can only have 'Config' besides its items",
        tostring(k), errors.suggest(k, { "Config" }))
    end
  end
end

-- Check a source list: file names, units, DAG nodes and nested lists with
-- optional Config filters and SourceDir settings.
local function check_source_list(self, path, value, top)
  for k, v in pairs(value) do
    if type(k) == "number" then
      local sub = string.format("%s[%d]", path, k)
      local vt = type(v)
      if vt == "string" or vt == "userdata" or depgraph.is_node(v) then
        -- fine
      elseif vt == "table" and getmetatable(v) and rawget(v, "Decl") then
        -- a unit, e.g. the result of Glob { ... }
      elseif vt == "table" and not getmetatable(v) then
        check_source_list(self, sub, v, false)
      else
        decl_error(self, sub, "expected a file name, a unit or a nested list, got %s", errors.describe_value(v))
      end
    elseif k == "Config" then
      check_config_filter(self, path .. ".Config", v)
    elseif k == "SourceDir" and not top then
      if type(v) ~= "string" then
        decl_error(self, path .. ".SourceDir", "expected a directory name, got %s", errors.describe_value(v))
      end
    elseif k == "SourceDir" then
      decl_error(self, path, "SourceDir has no effect at the top level of a source list; set SourceDir on the unit or on a nested list")
    else
      local allowed = top and { "Config" } or { "Config", "SourceDir" }
      decl_error(self, path, "unknown key '%s'%s in a source list; allowed keys are: %s",
        tostring(k), errors.suggest(k, allowed), table.concat(allowed, ", "))
    end
  end
end

-- Check an Env or ReplaceEnv block: environment variable names mapped to
-- strings or filtered lists of strings.
local function check_env_block(self, path, value)
  for k, v in pairs(value) do
    if type(k) ~= "string" then
      decl_error(self, path, "expected environment variable names as keys, e.g. { CPPDEFS = { \"FOO\" } }, " ..
        "but element [%s] is %s; to use a table of settings, pass it directly instead of in a list",
        tostring(k), errors.describe_value(v))
    end
    check_filter_list(self, path and (path .. "." .. k) or k, v)
  end
end

local function validate_boolean(self, name, value)
  if type(value) == "boolean" then
    return value
  end
  decl_error(self, name, "expected a boolean value, got %s", errors.describe_value(value))
end

local function validate_number(self, name, value)
  if type(value) == "number" then
    return value
  end
  decl_error(self, name, "expected a number, got %s", errors.describe_value(value))
end

local function validate_string(self, name, value)
  if type(value) == "string" then
    return value
  end
  decl_error(self, name, "expected a string, got %s", errors.describe_value(value))
end

local function validate_pass(self, name, value)
  if type(value) ~= "string" then
    decl_error(self, name, "expected a pass name, got %s", errors.describe_value(value))
  end
  if known and known.Passes and not known.Passes[value] then
    decl_error(self, name, "%q is not a pass declared in Build's Passes%s (passes: %s)",
      value, errors.suggest(value, known.Passes), errors.list_names(known.Passes))
  end
  return value
end

local function validate_table(self, name, value, detail)
  -- A single string can be converted into a table value very easily
  local t = type(value)
  if t == "string" then
    value = { value }
  elseif t ~= "table" then
    decl_error(self, name, "expected a table, got %s", errors.describe_value(value))
  end

  -- Tables with a known layout: check their keys and values.
  if detail and detail.Keys then
    for key, _ in pairs(value) do
      if not detail.Keys[key] then
        decl_error(self, name, "unknown key '%s'%s; allowed keys are: %s",
          tostring(key), errors.suggest(key, detail.Keys), errors.list_names(detail.Keys))
      end
    end
    for key, sub in pairs(detail.Keys) do
      local v = value[key]
      if v == nil then
        if sub.Required then
          decl_error(self, name, "missing '%s'", key)
        end
      else
        value[key] = validators[sub.Type](self, name .. "." .. key, v, sub)
      end
    end
  end
  return value
end

local function validate_filter_table(self, name, value)
  value = validate_table(self, name, value)
  -- Shortcuts for environment variables (Defines, Libs, ...) only take strings.
  local to_env = self.DeclToEnvMappings and self.DeclToEnvMappings[name]
  check_filter_list(self, name, value, not to_env)
  return value
end

local function validate_source_list(self, name, value)
  value = validate_table(self, name, value)
  check_source_list(self, name, value, true)
  return value
end

local function validate_env_table(self, name, value)
  if type(value) ~= "table" or getmetatable(value) then
    decl_error(self, name, "expected a table of environment variables, got %s", errors.describe_value(value))
  end
  check_env_block(self, name, value)
  return value
end

local function validate_propagate(self, name, value)
  if type(value) ~= "table" or getmetatable(value) then
    decl_error(self, name, "expected a table, got %s", errors.describe_value(value))
  end
  -- Env and ReplaceEnv blocks, and the unit's shortcut keys (Defines, ...)
  local allowed = { Env = true, ReplaceEnv = true }
  for k, _ in util.nil_pairs(self.DeclToEnvMappings) do
    allowed[k] = true
  end
  for k, v in pairs(value) do
    if k == "Env" or k == "ReplaceEnv" then
      value[k] = validate_env_table(self, name .. "." .. k, v)
    elseif allowed[k] then
      value[k] = validate_table(self, name .. "." .. k, v)
      check_filter_list(self, name .. "." .. k, value[k], false)
    else
      decl_error(self, name, "unknown key '%s'%s; Propagate can hold: %s",
        tostring(k), errors.suggest(k, allowed), errors.list_names(allowed))
    end
  end
  return value
end

local function validate_config(self, name, value)
  if type(value) == "table" or type(value) == "string" then
    check_config_filter(self, name, value)
    return value
  end
  decl_error(self, name, "expected a Config pattern or a list of them, got %s", errors.describe_value(value))
end

local function validate_subconfig(self, name, value)
  if type(value) ~= "string" then
    decl_error(self, name, "expected a SubConfig name, got %s", errors.describe_value(value))
  end
  if known and not known.SubConfigNames[value] then
    if next(known.SubConfigNames) then
      decl_error(self, name, "%q is not a SubConfig of any configuration%s (SubConfigs: %s)",
        value, errors.suggest(value, known.SubConfigNames), errors.list_names(known.SubConfigNames))
    else
      decl_error(self, name, "no configuration has SubConfigs, so SubConfig %q would have no effect", value)
    end
  end
  return value
end

local function validate_depends(self, name, value)
  local function check(path, v, top)
    local t = type(v)
    if t == "string" then
      return
    elseif t == "table" and getmetatable(v) and rawget(v, "Decl") then
      return
    elseif t == "table" and not getmetatable(v) then
      for k, item in pairs(v) do
        if type(k) == "number" then
          check(string.format("%s[%d]", path, k), item, false)
        elseif k == "Config" then
          check_config_filter(self, path .. ".Config", item)
        else
          decl_error(self, path, "unknown key '%s'%s; Depends lists can only have 'Config' besides unit names",
            tostring(k), errors.suggest(k, { "Config" }))
        end
      end
    else
      decl_error(self, path, "expected a unit name, a unit or a nested list, got %s", errors.describe_value(v))
    end
  end
  check(name, value, true)
  return value
end

validators = {
  ["string"] = validate_string,
  ["pass"] = validate_pass,
  ["table"] = validate_table,
  ["filter_table"] = validate_filter_table,
  ["env_table"] = validate_env_table,
  ["propagate"] = validate_propagate,
  ["depends"] = validate_depends,
  ["source_list"] = validate_source_list,
  ["boolean"] = validate_boolean,
  ["number"] = validate_number,
  ["config"] = validate_config,
  ["subconfig"] = validate_subconfig,
}

function _nodegen:validate()
  local decl = self.Decl
  local blueprint = assert(self.Blueprint)
  for name, detail in pairs(blueprint) do
    local val = decl[name]
    if val == nil then
      if detail.Required then
        decl_error(self, nil, "missing argument '%s'", name)
      end
      -- ok, optional value
    else
      local validator = validators[detail.Type]
      decl[name] = validator(self, name, val, detail)
    end
  end
  for name, _ in pairs(decl) do
    if not blueprint[name] then
      if type(name) == "string" then
        local allowed = {}
        for k, _ in pairs(blueprint) do
          if k:sub(1, 2) ~= "__" then allowed[k] = true end
        end
        decl_error(self, nil, "unknown argument '%s'%s; %s takes: %s",
          name, errors.suggest(name, allowed), self.Keyword, errors.list_names(allowed))
      else
        decl_error(self, nil, "unexpected array element %s; arguments must be named, e.g. Name = \"foo\"",
          errors.describe_value(decl[name]))
      end
    end
  end
end

-- Record what declarations can refer to (see buildfile's KnownBuildIds).
function set_build_info(info)
  known = info
  pattern_problem_cache = {}
end

-- Check an Env or ReplaceEnv block in a Build or Config declaration.
-- 'what' names the declaration (e.g. Build), 'key' the block (Env or
-- ReplaceEnv).
function check_build_env(what, key, site, value)
  local pseudo = { Keyword = what, DeclSite = site }
  if type(value) ~= "table" or getmetatable(value) then
    decl_error(pseudo, key, "expected a table of environment variables, got %s", errors.describe_value(value))
  end
  check_env_block(pseudo, key, value)
end

-- Check a shortcut key such as Defines in a Config declaration: a string or
-- a filtered list of strings.
function check_build_filter_list(what, key, site, value)
  local pseudo = { Keyword = what, DeclSite = site }
  check_filter_list(pseudo, key, value, false)
end

function _nodegen:customize_env(env, raw_data)
  -- available for subclasses
end

function _nodegen:configure_env(env, deps)
  local build_id = env:get('BUILD_ID')
  local propagate_blocks = {}
  local decl = self.Decl

  for _, dep_obj in util.nil_ipairs(deps) do
    local active = (build_id:len() == 0) or config_matches(dep_obj.Decl.Config, build_id)
    local data = active and dep_obj.Decl.Propagate or nil
    if data then
      propagate_blocks[#propagate_blocks + 1] = data
    end
  end

  local function push_bindings(env_key, data)
    if data then
      for _, item in util.nil_ipairs(flatten_list(build_id, data)) do
        env:append(env_key, item)
      end
    end
  end

  local function replace_bindings(env_key, data)
    if data then
      local first = true
      for _, item in util.nil_ipairs(flatten_list(build_id, data)) do
        if first then
          env:replace(env_key, item)
          first = false
        else
          env:append(env_key, item)
        end
      end
    end
  end

  -- Push Libs, Defines and so in into the environment of this unit.
  -- These are named for convenience but are aliases for syntax niceness.
  for decl_key, env_key in util.nil_pairs(self.DeclToEnvMappings) do
    -- First pick settings from our own unit.
    push_bindings(env_key, decl[decl_key])

    for _, data in ipairs(propagate_blocks) do
      push_bindings(env_key, data[decl_key])
    end
  end

  -- Push Env blocks as is
  for k, v in util.nil_pairs(decl.Env) do
    push_bindings(k, v)
  end

  for k, v in util.nil_pairs(decl.ReplaceEnv) do
    replace_bindings(k, v)
  end

  -- Apply ReplaceEnv from deeper dependencies first so closer dependencies win,
  -- then append Env additions in dependent-first order.
  for i = #propagate_blocks, 1, -1 do
    for k, v in util.nil_pairs(propagate_blocks[i].ReplaceEnv) do
      replace_bindings(k, v)
    end
  end

  for _, block in util.nil_ipairs(propagate_blocks) do
    for k, v in util.nil_pairs(block.Env) do
      push_bindings(k, v)
    end
  end
end

local function resolve_sources(env, items, accum, base_dir, raw_files)
  local ignored_exts = nil
  if not raw_files then
    ignored_exts = util.make_lookup_table(env:get_list("IGNORED_AUTOEXTS", {}))
  end
  for _, item in util.nil_ipairs(items) do
    local type_name = type(item)

    if type_name == "userdata" then
      accum[#accum + 1] = item
    elseif type_name == "table" then
      if depgraph.is_node(item) then
        accum[#accum + 1] = item
      elseif getmetatable(item) then
        accum[#accum + 1] = item:get_dag(env)
      else
        resolve_sources(env, item, accum, item.SourceDir or base_dir, raw_files)
      end
    elseif type_name ~= "string" then
      errors.raise_at(nil, "expected a file name in source list, got %s", errors.describe_value(item))
    else
      local ext = path.get_extension(item)
      if not ignored_exts or not ignored_exts[ext] then
        if not base_dir or path.is_absolute(item) then
          accum[#accum + 1] = item
        else
          local p = path.join(base_dir, item)
          accum[#accum + 1] = p
        end
      end
    end
  end
  return accum
end

-- Analyze source list, returning list of input files and list of dependencies.
--
-- This is so you can pass a mix of actions producing files and regular
-- filenames as inputs to the next step in the chain and the output files of
-- such nodes will be used automatically.
--
-- list - list of source files and nodes that produce source files
-- suffixes - acceptable source suffixes to pick up from nodes in source list
-- raw_files - if true, do not run implicit make rules on collected files
local function analyze_sources(env, pass, list, suffixes, raw_files)
  if not list then
    return nil
  end

  list = util.flatten(list)
  local deps = {}

  local function implicit_make(source_file)
    local t = type(source_file)
    if t == "table" then
      return source_file
    end

    local make = env:get_implicit_make_fn(source_file)
    if make then
      return make(env, pass, source_file)
    else
      return nil
    end
  end

  local function transform(output, fn)
    if type(fn) ~= "string" then
      errors.raise_at(nil, "expected a file name in source list, got %s", errors.describe_value(fn))
    end

    local t = implicit_make(fn)
    if t then
      deps[#deps + 1] = t
      t:insert_output_files(output, suffixes)
    else
      output[#output + 1] = fn
    end
  end

  local files = {}
  for _, src in ipairs(list) do
    if depgraph.is_node(src) then
      deps[#deps + 1] = src
      src:insert_output_files(files, suffixes)
    elseif type(src) == "table" then
      errors.raise_at(nil, "unexpected table in source list: %s", util.tostring(src))
    elseif type(src) ~= "string" then
      errors.raise_at(nil, "expected a file name in source list, got %s", errors.describe_value(src))
    else
      files[#files + 1] = src
    end
  end

  if raw_files then
    return files, deps
  end

  while true do
    local result = {}
    local old_dep_count = #deps
    for _, src in ipairs(files) do
      transform(result, src)
    end
    files = result
    if #deps == old_dep_count then
      --print("scan", util.tostring(list), util.tostring(suffixes), util.tostring(result))
      return result, deps
    end
  end
end

local function x_identity(self, name, info, value, env, out_deps)
  return value
end

local function x_source_list(self, name, info, value, env, out_deps)
  local build_id = env:get('BUILD_ID')
  local source_files
  if build_id then
    source_files = filter_structure(build_id, value)
  else
    source_files = value
  end
  local sources = resolve_sources(env, source_files, {}, self.Decl.SourceDir, info.RawFiles)
  local source_exts = info.ExtensionKey and env:get_list(info.ExtensionKey) or nil
  local inputs, ideps = analyze_sources(env, resolve_pass(self.Decl.Pass), sources, source_exts, info.RawFiles)
  if ideps then
    util.append_table(out_deps, ideps)
  end
  return inputs
end

local function x_filter_table(self, name, info, value, env, out_deps)
  local build_id = env:get('BUILD_ID')
  return flatten_list(build_id, value)
end

local function find_named_node(name_or_dag)
  if type(name_or_dag) == "table" then
    return name_or_dag:get_dag(current.default_env)
  elseif type(name_or_dag) == "string" then
    local generator = current.units[name_or_dag]
    if not generator then
      errors.raise_at(nil, "unknown unit %q%s", name_or_dag, errors.suggest(name_or_dag, current.units))
    end
    return generator:get_dag(current.default_env)
  else
    errors.raise_at(nil, "expected a unit name or a unit, got %s", errors.describe_value(name_or_dag))
  end
end

-- Special resolver for dependencies in a nested (config-filtered) list.
local function resolve_dependencies(unit, raw_deps, env)
  if not raw_deps then
    return {}
  end

  local build_id = env:get('BUILD_ID')
  local deps = flatten_list(build_id, raw_deps)
  return util.map_in_place(deps, function (i)
    if type(i) == "string" then
      local n = current.units[i]
      if not n then
        decl_error(unit, "Depends", "unknown unit %q%s", i, errors.suggest(i, current.units))
      end
      return n
    elseif type(i) == "table" and getmetatable(i) and i.Decl then
      return i
    else
      decl_error(unit, "Depends", "expected a unit name or a unit, got %s", errors.describe_value(i))
    end
  end)
end

-- Expand direct dependencies transitively through units matching should_recurse
-- (by default, units with PropagatesDepends = true: StaticLibrary, ObjGroup,
-- ExternalLibrary). Returns unique units in topological order (dependents before
-- their dependencies, preserving declared order where unconstrained) so linkers
-- receive libraries in dependency order and diamond dependencies appear once.
-- O(V + E) in the reachable dependency subgraph of root_unit.
function expand_dependencies(root_unit, direct_deps, env, should_recurse)
  local build_id = env:get('BUILD_ID')
  local state = {} -- [unit] = 1 (visiting) | 2 (visited)
  local postorder = {}

  state[root_unit] = 1

  local function visit(u)
    local st = state[u]
    if st == 2 then
      return
    elseif st == 1 then
      decl_error(root_unit, "Depends", "dependency cycle involving %s", unit_label(u))
    end

    state[u] = 1

    local active = (build_id:len() == 0) or config_matches(u.Decl.Config, build_id)
    local recurse = should_recurse and should_recurse(u) or (not should_recurse and u.PropagatesDepends)
    if active and recurse and u.Decl.Depends then
      local child_deps = resolve_dependencies(u, u.Decl.Depends, env)
      -- Visit children in reverse so reversing postorder preserves declared order.
      for i = #child_deps, 1, -1 do
        visit(child_deps[i])
      end
    end

    state[u] = 2
    postorder[#postorder + 1] = u
  end

  for i = #direct_deps, 1, -1 do
    visit(direct_deps[i])
  end

  local result = {}
  for i = #postorder, 1, -1 do
    result[#result + 1] = postorder[i]
  end
  return result
end

local function x_pass(self, name, info, value, env, out_deps)
    return resolve_pass(value)
end

local decl_transformers = {
  -- the x_identity data types have already been checked at script time through validate_xxx
  ["string"] = x_identity,
  ["table"] = x_identity,
  ["config"] = x_identity,
  ["boolean"] = x_identity,
  ["number"] = x_identity,
  ["pass"] = x_pass,
  ["source_list"] = x_source_list,
  ["filter_table"] = x_filter_table,
  ["env_table"] = x_filter_table,
  ["propagate"] = x_filter_table,
  ["depends"] = x_identity,
  ["subconfig"] = x_identity,
}

-- Create input data for the generator's DAG creation function based on the
-- blueprint passed in when the generator was registered. This is done here
-- centrally rather than in all the different node generators to reduce code
-- duplication and keep the generators miminal. If you need to do something
-- special, you can override create_input_data() in your subclass.
function _nodegen:create_input_data(env)
  local decl = self.Decl
  local data = {}
  local deps = {}

  for name, detail in pairs(assert(self.Blueprint)) do
    local val = decl[name]
    if val ~= nil then
      local xform = decl_transformers[detail.Type]
      data[name] = xform(self, name, detail, val, env, deps)
    end
  end

  return data, deps
end

function get_pass(self, name)
  if not name then
    return nil
  end

end

function config_matches(pattern, build_id)
  local ptype = type(pattern)
  if ptype == "nil" then
    return true
  elseif ptype == "string" then
    local fpattern = get_cached_pattern(pattern)
    return build_id:match(fpattern)
  elseif ptype == "table" then
    for _, pattern_item in ipairs(pattern) do
      if config_matches(pattern_item, build_id) then
        return true
      end
    end
    return false
  else
    errors.raise_at(nil, "bad Config pattern: %s", errors.describe_value(pattern))
  end
end

local function make_unit_env(unit)
  -- Select an environment for this unit based on its SubConfig tag
  -- to support cross compilation.
  local env
  local subconfig = unit.Decl.SubConfig or current.default_subconfig
  if subconfig and current.base_envs then
    env = current.base_envs[subconfig]
    if Options.VeryVerbose then
      if env then
        printf("%s: using subconfig %s (%s)", unit.Decl.Name, subconfig, env:get('BUILD_ID'))
      else
        if current.default_subconfig then
          errorf("%s: couldn't find a subconfig env", unit.Decl.Name)
        else
          printf("%s: no subconfig %s found; using default env", unit.Decl.Name, subconfig)
        end
      end
    end
  end

  if not env then
    env = current.default_env
  end

  return env:clone()
end

local anon_count = 1
local dag_in_progress = {}
function _nodegen:get_dag(parent_env)
  local build_id = parent_env:get('BUILD_ID')
  local dag = self.DagCache[build_id]

  if dag == dag_in_progress then
    decl_error(self, "Depends", "dependency cycle involving %s", unit_label(self))
  end

  if not dag then
    if build_id:len() > 0 and not config_matches(self.Decl.Config, build_id) then
      -- Unit has been filtered out via Config attribute.
      -- Create a fresh dummy node for it.
      local name
      if not self.Decl.Name then
        name = string.format("Dummy node %d", anon_count)
      else
        name = string.format("Dummy node %d for %s", anon_count, self.Decl.Name)
      end
      anon_count = anon_count + 1

      dag = depgraph.make_node {
        Env = parent_env,
        Pass = resolve_pass(self.Decl.Pass),
        Label = name,
      }
    else
      self.DagCache[build_id] = dag_in_progress
      local unit_env = make_unit_env(self)

      if self.Decl.Name then
        unit_env:set('UNIT_PREFIX', '__' .. self.Decl.Name)
      end

      local function do_it()
        -- Before accessing the unit's dependencies, resolve them via filtering
        -- and expand transitive dependencies in topological order.
        local direct_deps = resolve_dependencies(self, self.Decl.Depends, unit_env)
        local deps = expand_dependencies(self, direct_deps, unit_env)

        self:configure_env(unit_env, deps)
        self:customize_env(unit_env, self.Decl, deps)

        local input_data, input_deps = self:create_input_data(unit_env, parent_env)
        -- Copy over dependencies which have been pre-resolved
        input_data.Depends = deps
        input_data.DirectDepends = direct_deps

        for _, dep in util.nil_ipairs(deps) do
          input_deps[#input_deps + 1] = dep:get_dag(parent_env)
        end

        dag = self:create_dag(unit_env, input_data, input_deps, parent_env)

        if not dag then
          errors.raise_at(nil, "%s: create_dag didn't generate a result node", unit_label(self))
        end
      end

      local success, result = xpcall(do_it, errors.handler)
      if not success then
        self.DagCache[build_id] = nil
        -- Errors without a site of their own are reported against the
        -- unit's declaration; the context lines show the chain of units.
        errors.add_context(result, self.DeclSite, "while generating %s (declared at %s)",
          unit_label(self), errors.format_site(self.DeclSite))
        error(result, 0)
      end

    end
    self.DagCache[build_id] = dag
  end

  return dag
end

local _generator = {
  Evaluators = {},
}
_generator.__index = _generator

local function new_generator(s)
  s = s or {}
  s.units = {}
  return setmetatable(s, _generator)
end

local function create_unit_map(state, raw_nodes)
  -- Build name=>decl mapping
  for _, unit in ipairs(raw_nodes) do
    assert(unit.Decl)
    local name = unit.Decl.Name
    if name and type(name) == "string" then
      if state.units[name] then
        errorf("duplicate unit name: %s", name)
      end
      state.units[name] = unit
    end
  end
end

function _generate_dag(args)
  local envs = assert(args.Envs)
  local raw_nodes = assert(args.Declarations)

  local state = new_generator {
    base_envs = envs,
    root_env  = envs["__default"], -- the outmost config's env in a cross-compilation scenario
    config    = assert(args.Config),
    variant   = assert(args.Variant),
    passes    = assert(args.Passes),
  }

  current = state

  create_unit_map(state, raw_nodes)

  local subconfigs = state.config.SubConfigs

  -- Pick a default environment which is used for
  -- 1. Nodes without a SubConfig declaration
  -- 2. Nodes with a missing SubConfig declaration
  -- 3. All nodes if there are no SubConfigs set for the current config
  if subconfigs then
    state.default_subconfig = assert(state.config.DefaultSubConfig)
    state.default_env = assert(envs[state.default_subconfig], "unknown DefaultSubConfig specified")
  else
    state.default_env = assert(envs["__default"])
  end


  local always_lut = util.make_lookup_table(args.AlwaysNodes)
  local default_lut = util.make_lookup_table(args.DefaultNodes)

  local always_nodes = util.map(args.AlwaysNodes, find_named_node)
  local default_nodes = util.map(args.DefaultNodes, find_named_node)

  local named_nodes = {}
  for name, _ in pairs(state.units) do
    named_nodes[name] = find_named_node(name)
  end

  current = nil

  return { always_nodes, default_nodes, named_nodes }
end

function generate_dag(args)
  local success, result = xpcall(function () return _generate_dag(args) end, errors.handler)

  if success then
    return result[1], result[2], result[3]
  else
    current = nil
    errors.add_context(result, nil, "while generating the build graph for %s-%s",
      args.Config.Name, args.Variant.Name)
    errors.die(result)
  end

end

function resolve_pass(name)
  assert(current)
  if name then
    local p = current.passes[name]
    if not p then
      errors.raise_at(nil, "%q is not a valid pass name%s", tostring(name), errors.suggest(name, current.passes))
    end
    return p
  else
    return nil
  end
end

function get_target(data, suffix, prefix)
  local target = data.Target
  if not target then
    assert(data.Name)
    target = "$(OBJECTDIR)/" .. (prefix or "") .. data.Name .. (suffix or "")
  end
  return target
end

function get_evaluator(name)
  return _generator.Evaluators[name]
end

function is_evaluator(name)
  if _generator.Evaluators[name] then return true else return false end
end

local common_blueprint = {
  Propagate = {
    Help = "Declarations to propagate to dependent units",
    Type = "propagate",
  },
  Depends = {
     Help = "Dependencies for this node",
     Type = "depends",
  },
  Env = {
    Help = "Data to append to the environment for the unit",
    Type = "env_table",
  },
  ReplaceEnv = {
    Help = "Data to replace in the environment for the unit",
    Type = "env_table",
  },
  Pass = {
    Help = "Specify build pass",
    Type = "pass",
  },
  SourceDir = {
    Help = "Specify base directory for source files",
    Type = "string",
  },
  Config = {
    Help = "Specify configuration this unit will build in",
    Type = "config",
  },
  SubConfig = {
    Help = "Specify sub-configuration this unit will build in",
    Type = "subconfig",
  },
  __DagNodes = {
    Help = "Internal node to keep track of DAG nodes generated so far",
    Type = "table",
  }
}

function create_eval_subclass(meta_tbl, base)
  base = base or _nodegen
  setmetatable(meta_tbl, base)
  meta_tbl.__index = meta_tbl
  return meta_tbl
end

function add_evaluator(name, meta_tbl, blueprint)
  assert(type(name) == "string")
  assert(type(meta_tbl) == "table")
  assert(type(blueprint) == "table")

  -- Set up this metatable as a subclass of _nodegen unless it is already
  -- configured.
  if not getmetatable(meta_tbl) then
    setmetatable(meta_tbl, _nodegen)
    meta_tbl.__index = meta_tbl
  end

  -- Install common blueprint items.
  for name, val in pairs(common_blueprint) do
    if not blueprint[name] then
      blueprint[name] = val
    end
  end

  -- Expand environment shortcuts into options.
  for decl_key, env_key in util.nil_pairs(meta_tbl.DeclToEnvMappings) do
    blueprint[decl_key] = {
      Type = "filter_table",
      Help = "Shortcut for environment key " .. env_key,
    }
  end

  local function check_blueprint_entries(prefix, entries)
    for key, val in pairs(entries) do
      local entry_name = prefix and (prefix .. "." .. tostring(key)) or tostring(key)
      if type(val) ~= "table" then
        errors.raise("%s: Blueprint entry '%s' must be a table such as { Type = \"string\" }, got %s",
          name, entry_name, errors.describe_value(val))
      end
      local type_ = val.Type
      if not validators[type_] then
        local types = {}
        for t, _ in pairs(validators) do types[t] = true end
        errors.raise("%s: Blueprint entry '%s' has unsupported Type %s (types: %s)",
          name, entry_name, errors.describe_value(type_), errors.list_names(types))
      end

      if val.Type == "source_list" then
        if val.ExtensionKey ~= nil and type(val.ExtensionKey) ~= "string" then
          errors.raise("%s: Blueprint entry '%s' ExtensionKey must be a string, got %s",
            name, entry_name, errors.describe_value(val.ExtensionKey))
        end
        if val.RawFiles ~= nil and type(val.RawFiles) ~= "boolean" then
          errors.raise("%s: Blueprint entry '%s' RawFiles must be a boolean, got %s",
            name, entry_name, errors.describe_value(val.RawFiles))
        end
      end

      if val.Keys ~= nil then
        if val.Type ~= "table" then
          errors.raise("%s: Blueprint entry '%s' has Keys, which is only valid for Type = \"table\"", name, entry_name)
        elseif type(val.Keys) ~= "table" then
          errors.raise("%s: Blueprint entry '%s' Keys must be a table, got %s", name, entry_name, errors.describe_value(val.Keys))
        end
        check_blueprint_entries(entry_name, val.Keys)
      end
    end
  end

  check_blueprint_entries(nil, blueprint)

  -- Record blueprint for use when validating user constructs.
  meta_tbl.Keyword = name
  meta_tbl.Blueprint = blueprint

  -- Store this evaluator under the keyword that will trigger it.
  _generator.Evaluators[name] = meta_tbl
end

-- Called when processing build scripts, keywords is something previously
-- registered as an evaluator here.
-- 'site' is where the declaration is in the user's scripts.
function evaluate(eval_keyword, data, site)
  local meta_tbl = assert(_generator.Evaluators[eval_keyword])

  if type(data) ~= "table" or getmetatable(data) then
    errors.raise_at(site, "%s: expected a table of arguments, e.g. %s { Name = ... }, got %s",
      eval_keyword, eval_keyword, errors.describe_value(data))
  end

  -- Give the evaluator change to fix up the data before we validate it.
  data = meta_tbl:preprocess_data(data, site)

  if type(data) ~= "table" then
    errors.raise_at(site, "%s: preprocessing returned %s instead of a table", eval_keyword, errors.describe_value(data))
  end

  local object = setmetatable({
    DagCache = {}, -- maps BUILD_ID -> dag node
    Decl     = data,
    DeclSite = site,
  }, meta_tbl)

  -- Expose the dag cache to the raw input data so the IDE generator can find it later
  data.__DagNodes = object.DagCache
  object.__index = object

  -- Validate data according to Blueprint settings
  object:validate()
  return object
end

-- Given a list of strings or nested lists, flatten the structure to a single
-- list of strings while applying configuration filters. Configuration filters
-- match against the current build identifier like this:
--
-- { "a", "b", { "nixfile1", "nixfile2"; Config = "unix-*-*" }, "bar", { "debugfile"; Config = "*-*-debug" }, }
--
-- If 'exclusive' is set, then:
--   If 'build_id' is set, only values _with_ a 'Config' filter are included.
--   If 'build_id' is nil, only values _without_ a 'Config' filter are included.
function flatten_list(build_id, list, exclusive)
  if not list then return nil end
  local filter_defined = build_id ~= nil

  -- Helper function to apply filtering recursively and append results to an
  -- accumulator table.
  local function iter(node, accum, filtered)
    local node_type = type(node)
    if node_type == "table" and not getmetatable(node) then
      if node.Config then filtered = true end
      if not filter_defined or config_matches(node.Config, build_id) then
        for _, item in ipairs(node) do
          iter(item, accum, filtered)
        end
      end
    elseif not exclusive or (filtered == filter_defined) then
      accum[#accum + 1] = node
    end
  end

  local results = {}
  iter(list, results, false)
  return results
end

-- Conceptually similar to flatten_list(), but retains table structure.
-- Use to keep source tables as they are passed in, to retain nested SourceDir attributes.
local empty_leaf = {} -- constant
function filter_structure(build_id, data, exclusive)
  if type(data) == "table" then
    if getmetatable(data) then
      return data -- it's already a DAG node; use as-is
    end

    local filtered = data.Config and true or false

    if not data.Config or config_matches(data.Config, build_id) then
      local result = {}
      for k, item in pairs(data) do
        if type(k) == "number" then
          -- Filter array elements.
          result[#result + 1] = filter_structure(build_id, item, filtered)
        elseif k ~= "Config" then
          -- Copy key-value data through.
          result[k] = item
        end
      end
      return result
    else
      return empty_leaf
    end
  else
    return data
  end
end

-- Processes an "Env" table. For each value, the corresponding variable in 
-- 'env' is appended to if its "Config" filter matches 'build_id'. If 
-- 'build_id' is nil, filtered values are skipped.
function append_filtered_env_vars(env, values_to_append, build_id, exclusive)
  for key, val in util.pairs(values_to_append) do
    if type(val) == "table" then
      local list = flatten_list(build_id, val, exclusive)
      for _, subvalue in ipairs(list) do
        env:append(key, subvalue)
      end
    elseif not (exclusive and build_id) then
      env:append(key, val)
    end
  end
end

-- Like append_filtered_env_vars(), but replaces existing variables instead
-- of appending to them.
function replace_filtered_env_vars(env, values_to_replace, build_id, exclusive)
  for key, val in util.pairs(values_to_replace) do
    if type(val) == "table" then
      local list = flatten_list(build_id, val, exclusive)
      if #list > 0 then
        env:replace(key, list)
      end
    elseif not (exclusive and build_id) then
      env:replace(key, val)
    end
  end
end

function generate_ide_files(config_tuples, default_nodes, raw_nodes, env, hints, ide_script)
  local state = new_generator { default_env = env }
  assert(state.default_env)
  create_unit_map(state, raw_nodes)
  local backend_fn = assert(ide_backend)
  backend_fn(state, config_tuples, raw_nodes, env, default_nodes, hints, ide_script)
end

function set_ide_backend(backend_fn)
  ide_backend = backend_fn
end

-- Expose the DefRule helper which is used to register builder syntax in a
-- simplified way.

local ruledef_keys = util.make_lookup_table {
  "Name", "Setup", "Command", "Blueprint", "Annotation", "Pass",
  "ImplicitInputs", "ConfigInvariant", "Preprocess",
}

local setup_result_keys = util.make_lookup_table {
  "InputFiles", "OutputFiles", "ImplicitInputs", "Scanner", "Command",
}

local function function_site(fn)
  local info = debug.getinfo(fn, "S")
  if info and errors.is_user_source(info.source) then
    return { File = info.source:sub(2), Line = info.linedefined }
  end
  return nil
end

function _G.DefRule(ruledef)
  local site = errors.user_frame(2)

  if type(ruledef) ~= "table" then
    errors.raise_at(site, "DefRule: expected a table, got %s", errors.describe_value(ruledef))
  end

  local name = ruledef.Name
  if type(name) ~= "string" then
    errors.raise_at(site, "DefRule: missing Name string")
  end
  local what = string.format("DefRule %q", name)

  errors.check_keys(ruledef, ruledef_keys, what, site)

  local function check_type(key, expected, required)
    local v = ruledef[key]
    if v == nil then
      if required then
        errors.raise_at(site, "%s: missing %s", what, key)
      end
    elseif type(v) ~= expected then
      errors.raise_at(site, "%s: %s must be a %s, got %s", what, key, expected, errors.describe_value(v))
    end
  end

  check_type("Setup", "function", true)
  check_type("Command", "string", true)
  check_type("Blueprint", "table", true)
  check_type("Annotation", "string", false)
  check_type("Pass", "string", false)
  check_type("ImplicitInputs", "table", false)
  check_type("ConfigInvariant", "boolean", false)
  check_type("Preprocess", "function", false)

  if ruledef.Pass and known and known.Passes and not known.Passes[ruledef.Pass] then
    errors.raise_at(site, "%s: %q is not a pass declared in Build's Passes%s", what,
      ruledef.Pass, errors.suggest(ruledef.Pass, known.Passes))
  end
  for i, v in util.nil_pairs(ruledef.ImplicitInputs) do
    if type(i) ~= "number" or type(v) ~= "string" then
      errors.raise_at(site, "%s: ImplicitInputs must be a list of file names", what)
    end
  end

  local setup_fn  = ruledef.Setup
  local cmd       = ruledef.Command
  local blueprint = ruledef.Blueprint
  local mt        = create_eval_subclass {}
  local annot     = ruledef.Annotation
  local setup_site = function_site(setup_fn) or site

  if not annot then
    annot = name .. " $(<)"
  end

  local preproc   = ruledef.Preprocess

  -- Run a user callback, keeping the user's frames from the Lua call stack
  -- if it fails, and saying which rule the callback belongs to.
  local function call_user(fn, label, ...)
    local args = { ... }
    local n = select('#', ...)
    local ok, result = xpcall(function () return fn(unpack(args, 1, n)) end, errors.handler)
    if not ok then
      errors.add_context(result, nil, "in %s of %s (defined at %s)", label, what, errors.format_site(site))
      error(result, 0)
    end
    return result
  end

  local function file_list(setup_data, key, required)
    local v = setup_data[key]
    if v == nil then
      if required then
        errors.raise_at(setup_site, "Setup of %s returned no %s", what, key)
      end
      return nil
    end
    if type(v) ~= "table" then
      errors.raise_at(setup_site, "%s returned from Setup of %s is %s, not a list of file names",
        key, what, errors.describe_value(v))
    end
    for i, f in pairs(v) do
      if type(i) ~= "number" or type(f) ~= "string" then
        errors.raise_at(setup_site, "%s returned from Setup of %s: [%s] is %s, not a file name",
          key, what, tostring(i), errors.describe_value(f))
      end
    end
    return v
  end

  local function run_setup(env, data)
    local setup_data = call_user(setup_fn, "Setup", env, data)
    if type(setup_data) ~= "table" then
      errors.raise_at(setup_site, "Setup of %s returned %s instead of a table", what, errors.describe_value(setup_data))
    end
    errors.check_keys(setup_data, setup_result_keys, "table returned by Setup of " .. what, setup_site)
    file_list(setup_data, "InputFiles", true)
    file_list(setup_data, "OutputFiles", true)
    file_list(setup_data, "ImplicitInputs", false)
    if setup_data.Command ~= nil and type(setup_data.Command) ~= "string" then
      errors.raise_at(setup_site, "Command returned from Setup of %s is %s, not a string",
        what, errors.describe_value(setup_data.Command))
    end
    return setup_data
  end

  local function make_node(setup_data, env, data, deps)
    -- Implicit inputs can come from the rule and from Setup.
    local implicit = util.merge_arrays(ruledef.ImplicitInputs, setup_data.ImplicitInputs)
    return depgraph.make_node {
      Env            = env,
      Label          = annot,
      Action         = setup_data.Command or cmd,
      Pass           = data.Pass or resolve_pass(ruledef.Pass),
      InputFiles     = setup_data.InputFiles,
      OutputFiles    = setup_data.OutputFiles,
      ImplicitInputs = #implicit > 0 and implicit or nil,
      Scanner        = setup_data.Scanner,
      Dependencies   = deps,
    }
  end

  if ruledef.ConfigInvariant then
    local cache = {}

    function mt:create_dag(env, data, deps)
      local setup_data = run_setup(env, data)
      local input_files = setup_data.InputFiles
      local output_files = setup_data.OutputFiles

      local mashup = { }
      for _, input in util.nil_ipairs(input_files) do
        mashup[#mashup + 1] = input
      end
      mashup[#mashup + 1] = "@@"
      for _, output in util.nil_ipairs(output_files) do
        mashup[#mashup + 1] = output
      end
      mashup[#mashup + 1] = "@@"
      for _, implicit_input in util.nil_ipairs(setup_data.ImplicitInputs) do
        mashup[#mashup + 1] = implicit_input
      end
      local key = native.digest_guid(table.concat(mashup, ';'))

      local key = util.tostring(key)
      if cache[key] then
        return cache[key]
      else
        local node = make_node(setup_data, env, data, deps)
        cache[key] = node
        return node
      end
    end
  else
    function mt:create_dag(env, data, deps)
      return make_node(run_setup(env, data), env, data, deps)
    end
  end

  if preproc then
    function mt:preprocess_data(raw_data, decl_site)
      local result = call_user(preproc, "Preprocess", raw_data)
      return result
    end
  end

  local ok, err = xpcall(function () add_evaluator(name, mt, blueprint) end, errors.handler)
  if not ok then
    if errors.is_user_error(err) then
      err.Site = site
    end
    error(err, 0)
  end
end

function _nodegen:preprocess_data(data)
  return data
end
