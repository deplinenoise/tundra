module(..., package.seeall)

local util      = require "tundra.util"
local buildfile = require "tundra.buildfile"
local decl      = require "tundra.decl"
local nodegen   = require "tundra.nodegen"
local errors    = require "tundra.errors"

function match_build_id(id, default)
  assert(id)
  local i = id:gmatch("[^-]+")
  local platform_name, toolset, variant, subvariant = i() or default, i() or default, i() or default, i() or default
  return platform_name, toolset, variant, subvariant
end

local function iter_inherits(config, name)
  local tab = config
  return function()
    while tab do
      local my_tab = tab
      if not my_tab then break end
      tab = my_tab.Inherit
      local v = my_tab[name]
      if v ~= nil then return v, my_tab end
    end
  end
end

function load_toolset(id, ...)
  -- For non-qualified packages, use a default package
  if not id:find("%.") then
    id = "tundra.tools." .. id
  end

  local pkg, err = require(id)

  if err then
    errorf("couldn't load extension module %s: %s", id, err)
  end

  if type(pkg) ~= "table" or type(pkg.apply) ~= "function" then
    errorf("toolset module %s has no apply function", id)
  end

  pkg.apply(...)
end

local function setup_env(env, build_data, tuple, build_id)
  local config = tuple.Config
  local variant_name = tuple.Variant.Name

  if not build_id then
    build_id = config.Name .. "-" .. variant_name .. "-" .. tuple.SubVariant
  end

  local naked_platform, naked_toolset = match_build_id(build_id)

  env:set("CURRENT_PLATFORM", naked_platform) -- e.g. linux or macosx
  env:set("CURRENT_TOOLSET", naked_toolset) -- e.g. gcc or msvc
  env:set("CURRENT_VARIANT", tuple.Variant.Name) -- e.g. debug or release
  env:set("BUILD_ID", build_id) -- e.g. linux-gcc-debug
  env:set("OBJECTDIR", "$(OBJECTROOT)" .. SEP .. "$(BUILD_ID)")

  for tools, tools_tab in iter_inherits(config, "Tools") do
    local function tools_error(msg, ...)
      buildfile.settings_error(config, tools_tab, "Tools", msg, ...)
    end
    if type(tools) ~= "table" then
      tools_error("Tools must be a list, got %s", errors.describe_value(tools))
    end
    for k, v in pairs(tools) do
      if type(k) == "string" then
        tools_error("Tools must be a plain array - to include options keys wrap them in their own tables, " ..
              "e.g. Tools = { { 'foo'; Option = ... }, ... }; found key '%s'", k)
      end
    end
    for i, data in ipairs(tools) do
      local id, options

      if type(data) == "table" then
        id = data[1]
        if id == nil then
          tools_error("Tools[%d] has no toolset name as its first element", i)
        end
        options = data
        data = id
      end

      if type(data) == "string" then
        load_toolset(data, env, options)
      elseif type(data) == "function" then
        data(env, options)
      else
        tools_error("Tools[%d]: expected a toolset name or a function, got %s", i, errors.describe_value(data))
      end
    end
  end

  -- Incorporate matching values from the build data's Env and ReplaceEnv.
  if build_data.Env then 
    nodegen.append_filtered_env_vars(env, build_data.Env, build_id, false)
  end
  if build_data.ReplaceEnv then
    nodegen.replace_filtered_env_vars(env, build_data.ReplaceEnv, build_id, false)
  end

  -- Collect the config inheritance chain so we can apply settings base-first
  -- (parent tables before child config). Within each table: Env, then shortcut
  -- keys (Defines, Libs, ...), then ReplaceEnv. That way a child's ReplaceEnv
  -- overrides an inherited Defines/Env, while a child's Defines appends after
  -- an inherited ReplaceEnv.
  local chain = {}
  do
    local tab = config
    while tab do
      chain[#chain + 1] = tab
      tab = tab.Inherit
    end
  end

  for i = #chain, 1, -1 do
    local tab = chain[i]
    if tab.Env ~= nil then
      nodegen.append_filtered_env_vars(env, tab.Env, build_id, false)
    end
    for key, env_key in pairs(buildfile.config_env_shortcuts) do
      if tab[key] ~= nil then
        nodegen.append_filtered_env_vars(env, { [env_key] = tab[key] }, build_id, false)
      end
    end
    if tab.ReplaceEnv ~= nil then
      nodegen.replace_filtered_env_vars(env, tab.ReplaceEnv, build_id, false)
    end
  end

  -- Run post-setup functions. This typically sets up implicit make functions.
  env:run_setup_functions()
  
  return env
end



local function setup_envs(tuple, configs, default_env, build_data)
  local result = {}

  local top_env = setup_env(default_env:clone(), build_data, tuple)
  result["__default"] = top_env

  -- Use the same build id for all subconfigurations
  local build_id = top_env:get("BUILD_ID")

  local cfg = configs[tuple.Config.Name]
  for moniker, x in util.nil_pairs(cfg.SubConfigs) do
    if result[x] then
      croak("duplicate subconfig name: %s", x)
    end
    local sub_tuple = { Config = configs[x], Variant = tuple.Variant, SubVariant = tuple.SubVariant }
    if not sub_tuple.Config then
      errors.raise_at(buildfile.config_site(cfg), "%s: no such config (in SubConfigs specification)", x)
    end
    local sub_env = setup_env(default_env:clone(), build_data, sub_tuple, build_id)
    result[moniker] = sub_env
  end
  return result
end


function parse_units(build_tuples, args, passes, build_site)
  if args.SyntaxExtensions then
    print("*WARNING* SyntaxExtensions has been deprecated. Use require instead.")
  end
  for _, id in util.nil_ipairs(args.SyntaxExtensions) do
    require(id)
  end

  local function chunk ()
    local raw_nodes, default_nodes, always_nodes = decl.parse(args.Units or "units.lua", build_site)
    if #default_nodes == 0 and #always_nodes == 0 then
      errors.raise_at(build_site, "no default unit to build was set; name one with Default \"unit-name\"")
    end
    return { raw_nodes, default_nodes, always_nodes }
  end

  local success, result = xpcall(chunk, errors.handler)

  if success then
    return result[1], result[2], result[3]
  else
    if build_site and errors.is_user_error(result) and not result.Site then
      result.Site = build_site
    end
    print("Build script execution failed")
    errors.die(result)
  end
end


-- Inputs
--   build_tuples - the config/variant/subvariant pairs to include in the DAG
--   args - Raw data from Build() call
--   passes - Passes specified in Build() call
--   configs - Configs specified in Build() call
-- Check Env and ReplaceEnv blocks of the Build call and of configs, which
-- can only be checked once all configs are known.
local function check_env_blocks(build_data, configs)
  local args = build_data.BuildData
  for _, key in ipairs { "Env", "ReplaceEnv" } do
    if args[key] ~= nil then
      nodegen.check_build_env("Build", key, build_data.Site, args[key])
    end
  end

  -- Configs and the settings tables they inherit. A table shared by several
  -- configs is checked once.
  local checked = {}
  for _, cfg in ipairs(args.Configs) do
    local tab = cfg
    while type(tab) == "table" and not checked[tab] do
      checked[tab] = true
      for key, v in pairs(tab) do
        local check = nil
        if key == "Env" or key == "ReplaceEnv" then
          check = nodegen.check_build_env
        elseif buildfile.config_env_shortcuts[key] then
          check = nodegen.check_build_filter_list
        end
        if check then
          local ok, err = pcall(check, buildfile.settings_label(cfg, tab), key, buildfile.settings_site(cfg, tab, key), v)
          if not ok then
            if tab ~= cfg then
              errors.add_context(err, nil, "in the settings of Config %q (declared at %s)",
                cfg.Name, errors.format_site(buildfile.config_site(cfg)))
            end
            error(err, 0)
          end
        end
      end
      tab = tab.Inherit
    end
  end
end

function generate_dag(build_tuples, args, passes, configs, default_env, build_data)
  if build_data then
    nodegen.set_build_info(build_data.KnownBuildIds)
    local ok, err = xpcall(function () check_env_blocks(build_data, configs) end, errors.handler)
    if not ok then
      errors.die(err)
    end
  end

  local raw_nodes, default_nodes, always_nodes = parse_units(build_tuples, args, passes, build_data and build_data.Site)

  local results = {}

  -- Let the nodegen code generate DAG nodes for all active
  -- configurations/variants.
  for _, tuple in pairs(build_tuples) do
    printf("Generating DAG for %s-%s-%s", tuple.Config.Name, tuple.Variant.Name, tuple.SubVariant)
    local ok, envs = xpcall(function () return setup_envs(tuple, configs, default_env, args) end, errors.handler)
    if not ok then
      errors.add_context(envs, buildfile.config_site(tuple.Config), "while setting up configuration %s-%s-%s",
        tuple.Config.Name, tuple.Variant.Name, tuple.SubVariant)
      errors.die(envs)
    end
    local always_nodes, default_nodes, named_nodes = nodegen.generate_dag {
      Envs         = envs,
      Config       = tuple.Config,
      Variant      = tuple.Variant,
      Declarations = raw_nodes,
      DefaultNodes = default_nodes,
      AlwaysNodes  = always_nodes,
      Passes       = passes,
    }

    results[#results + 1] = {
      Config       = assert(tuple.Config),
      Variant      = assert(tuple.Variant),
      SubVariant   = assert(tuple.SubVariant),
      AlwaysNodes  = always_nodes,
      DefaultNodes = default_nodes,
      NamedNodes   = named_nodes,
    }
  end

  return raw_nodes, results
end


