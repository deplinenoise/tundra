module(..., package.seeall)

local nodegen = require "tundra.nodegen"
local errors  = require "tundra.errors"

local functions = {}
local _decl_meta = {}
_decl_meta.__index = _decl_meta

local current = nil

local function new_parser()
  local obj = {
    Functions = {},
    Results = {},
    DefaultTargets = {},
    AlwaysTargets = {},
    -- Where each Default/Always target was named: target index -> site
    DefaultSites = {},
    AlwaysSites = {},
  }

  local outer_env = _G
  local iseval = nodegen.is_evaluator
  local function indexfunc(tab, var)
    if iseval(var) then
      -- Return an anonymous function such that
      -- the code "Foo { ... }" will result in a call to
      -- "nodegen.evaluate('Foo', { ... })"
      return function (data)
        local result = nodegen.evaluate(var, data, errors.user_frame(2))
        obj.Results[#obj.Results + 1] = result
        return result
      end
    end
    local p = obj.Functions[var]
    if p then return p end
    return outer_env[var]
  end

  local function newindexfunc(tab, var)
    errors.raise("can't assign to global '%s' in a units script; declare it local", tostring(var))
  end

  obj.FunctionMeta = { __index = indexfunc, __newindex = newindexfunc }
  obj.FunctionEnv = setmetatable({}, obj.FunctionMeta)

  for name, fn in pairs(functions) do
    obj.Functions[name] = setfenv(fn, obj.FunctionEnv)
  end

  obj.Functions["Default"] = function(default_obj)
    local site = errors.user_frame(2)
    if default_obj == nil then
      errors.raise_at(site, "Default: expected a unit name or a unit, got nil")
    end
    obj.DefaultTargets[#obj.DefaultTargets + 1] = default_obj
    obj.DefaultSites[#obj.DefaultTargets] = site
  end

  obj.Functions["Always"] = function(always_obj)
    local site = errors.user_frame(2)
    if always_obj == nil then
      errors.raise_at(site, "Always: expected a unit name or a unit, got nil")
    end
    obj.AlwaysTargets[#obj.AlwaysTargets + 1] = always_obj
    obj.AlwaysSites[#obj.AlwaysTargets] = site
  end

  current = setmetatable(obj, _decl_meta)
  return current
end

function add_function(name, fn)
  assert(name and fn)
  functions[name] = fn

  if current then
    -- require called from within unit script
    current.Functions[name] = setfenv(fn, current.FunctionEnv)
  end
end

function _decl_meta:parse_rec(data, site)
  local chunk
  if type(data) == "table" then
    for _, gen in ipairs(data) do
      self:parse_rec(gen, site)
    end
    return
  elseif type(data) == "function" then
    chunk = data
  elseif type(data) == "string" then
    local err
    chunk, err = loadfile(data)
    if not chunk then
      errors.raise_at(site, "couldn't load units script: %s", tostring(err))
    end
  else
    errors.raise_at(site, "Units: expected a file name, a function or a list of them, got %s", errors.describe_value(data))
  end

  setfenv(chunk, self.FunctionEnv)
  chunk()
end

-- Checks that need all units to be declared: unique names, and that
-- Default and Always name units that exist.
function _decl_meta:check()
  local units = {}
  for _, unit in ipairs(self.Results) do
    local name = unit.Decl.Name
    if type(name) == "string" then
      local other = units[name]
      if other then
        errors.raise_at(unit.DeclSite, "duplicate unit name %q (also declared at %s)",
          name, errors.format_site(other.DeclSite))
      end
      units[name] = unit
    end
  end

  local function check_targets(kind, targets, sites)
    for i, target in ipairs(targets) do
      if type(target) == "string" then
        if not units[target] then
          errors.raise_at(sites[i], "%s: unknown unit %q%s", kind, target, errors.suggest(target, units))
        end
      elseif not (type(target) == "table" and getmetatable(target) and rawget(target, "Decl")) then
        errors.raise_at(sites[i], "%s: expected a unit name or a unit, got %s", kind, errors.describe_value(target))
      end
    end
  end
  check_targets("Default", self.DefaultTargets, self.DefaultSites)
  check_targets("Always", self.AlwaysTargets, self.AlwaysSites)
end

function parse(data, site)
  p = new_parser()
  current = p
  p:parse_rec(data, site)
  current = nil
  p:check()
  return p.Results, p.DefaultTargets, p.AlwaysTargets
end
