module(..., package.seeall)

local util   = require "tundra.util"
local native = require "tundra.native"
local errors = require "tundra.errors"

local function mk_defvariant(name)
  return { Name = name; Options = {} }
end

local default_variants = {
  mk_defvariant "debug",
  mk_defvariant "production",
  mk_defvariant "release"
}

local default_subvariants = {
  "default"
}

local _config_class = {}

-- Where each config was declared, for error messages: config table -> site
local config_sites = setmetatable({}, { __mode = "k" })

function config_site(cfg)
  return config_sites[cfg]
end

-- The variable each inherited settings table was found in while the build
-- script ran: table -> { Name, File }, or false if none was found.
local settings_vars = setmetatable({}, { __mode = "k" })

-- Where the setting 'key' of config 'cfg' is, given the settings table 'tab'
-- it is in: the config itself or a table it inherits. For an inherited table
-- this is the key's line in the table's definition when it can be found.
function settings_site(cfg, tab, key)
  if tab ~= cfg then
    local var = settings_vars[tab]
    if var then
      local site = errors.find_table_site(var.File, var.Name, key)
      if site then
        return site
      end
    end
  end
  return config_sites[cfg]
end

-- How to name settings table 'tab' of config 'cfg' in error messages.
function settings_label(cfg, tab)
  local what = string.format("Config %q", cfg.Name)
  if tab == cfg then
    return what
  end
  local var = settings_vars[tab]
  if var then
    return string.format("%s, in settings inherited from '%s'", what, var.Name)
  end
  return what .. ", in inherited settings"
end

-- Raise an error about setting 'key' in settings table 'tab' of 'cfg'.
-- Errors in an inherited table also say which config uses it.
function settings_error(cfg, tab, key, msg, ...)
  local err = errors.new {
    Message = string.format("%s: %s", settings_label(cfg, tab), string.format(msg, ...)),
    Site    = settings_site(cfg, tab, key),
  }
  if tab ~= cfg then
    errors.add_context(err, nil, "in the settings of Config %q (declared at %s)",
      cfg.Name, errors.format_site(config_sites[cfg]))
  end
  error(err, 0)
end

-- Shortcut keys shared between units (DeclToEnvMappings in tundra.syntax.native
-- and tundra.syntax.dotnet) and Config declarations. Defined once here so both
-- stay in sync.
native_env_shortcuts = {
  Libs = "LIBS",
  Defines = "CPPDEFS",
  Includes = "CPPPATH",
  Frameworks = "FRAMEWORKS",
  LibPaths = "LIBPATH",
}

dotnet_env_shortcuts = {
  References = "CSLIBS",
  RefPaths = "CSLIBPATH",
}

config_env_shortcuts = {}
for key, env_key in pairs(native_env_shortcuts) do
  config_env_shortcuts[key] = env_key
end
for key, env_key in pairs(dotnet_env_shortcuts) do
  config_env_shortcuts[key] = env_key
end

local config_keys = util.make_lookup_table {
  "Name", "Tools", "Env", "ReplaceEnv", "SupportedHosts", "DefaultOnHost",
  "Virtual", "SubConfigs", "DefaultSubConfig", "Inherit",
}
for key, _ in pairs(config_env_shortcuts) do
  config_keys[key] = true
end

local function check_string_list(value, err_fn, label)
  if type(value) ~= "table" or getmetatable(value) then
    err_fn("%s must be a list of strings, got %s", label, errors.describe_value(value))
  end
  local count = 0
  for k, v in pairs(value) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 or type(v) ~= "string" then
      err_fn("%s must be a list of strings, found [%s] = %s", label, tostring(k), errors.describe_value(v))
    end
    count = count + 1
  end
  for i = 1, count do
    if value[i] == nil then
      err_fn("%s must be a contiguous list of strings (missing element [%d])", label, i)
    end
  end
end

local function check_config_fields(cfg, tab)
  local function fail(key, msg, ...)
    settings_error(cfg, tab, key, msg, ...)
  end
  if tab.SupportedHosts ~= nil then
    check_string_list(tab.SupportedHosts, function(msg, ...) fail("SupportedHosts", msg, ...) end, "SupportedHosts")
  end
  if tab.DefaultOnHost ~= nil and type(tab.DefaultOnHost) ~= "string" then
    if type(tab.DefaultOnHost) ~= "table" or getmetatable(tab.DefaultOnHost) then
      fail("DefaultOnHost", "DefaultOnHost must be a string or a list of strings, got %s", errors.describe_value(tab.DefaultOnHost))
    end
    check_string_list(tab.DefaultOnHost, function(msg, ...) fail("DefaultOnHost", msg, ...) end, "DefaultOnHost")
  end
  if tab.Virtual ~= nil and type(tab.Virtual) ~= "boolean" then
    fail("Virtual", "Virtual must be a boolean, got %s", errors.describe_value(tab.Virtual))
  end
end

local function make_config(args, site)
  if type(args) ~= "table" then
    errors.raise_at(site, "Config: expected a table, got %s", errors.describe_value(args))
  end
  config_sites[args] = site

  local name = args.Name
  if name == nil then
    errors.raise_at(site, "Config: no 'Name' specified for configuration")
  end
  if type(name) ~= "string" or not name:match("^[%w_]+-[%w_]+$") then
    errors.raise_at(site, "configuration name %s doesn't follow <platform>-<toolset> pattern", errors.describe_value(name))
  end

  local what = string.format("Config %q", name)
  errors.check_keys(args, config_keys, what, site)
  check_config_fields(args, args)

  if args.SubConfigs then
    if not args.DefaultSubConfig then
      errors.raise_at(site, "configuration %s has 'SubConfigs' but no 'DefaultSubConfig'", name)
    end
    if type(args.SubConfigs) ~= "table" then
      errors.raise_at(site, "%s: SubConfigs must map names to config names", what)
    end
    for moniker, cfg_name in pairs(args.SubConfigs) do
      if type(moniker) ~= "string" or type(cfg_name) ~= "string" then
        errors.raise_at(site, "%s: SubConfigs must map names to config names, e.g. { host = \"linux-gcc\" }", what)
      end
    end
    if args.SubConfigs[args.DefaultSubConfig] == nil then
      errors.raise_at(site, "%s: DefaultSubConfig %q is not one of its SubConfigs (%s)", what,
        tostring(args.DefaultSubConfig), errors.list_names(args.SubConfigs))
    end
  elseif args.DefaultSubConfig then
    errors.raise_at(site, "%s: DefaultSubConfig has no effect without SubConfigs", what)
  end

  if args.Inherit ~= nil and type(args.Inherit) ~= "table" then
    errors.raise_at(site, "%s: Inherit must be a table of settings, got %s", what, errors.describe_value(args.Inherit))
  end

  -- Settings tables used with Inherit may only hold settings Configs take.
  local parent, inherit = args, args.Inherit
  local seen = { [args] = true }
  while type(inherit) == "table" do
    if seen[inherit] then
      settings_error(args, parent, "Inherit", "Inherit loops back to a table already in the chain of inherited settings")
    end
    seen[inherit] = true
    -- Remember which variable holds the table while the build script's
    -- frames are still on the stack, so errors can point at it later.
    if settings_vars[inherit] == nil then
      settings_vars[inherit] = errors.find_variable(inherit, 2) or false
    end
    if inherit[1] ~= nil then
      settings_error(args, parent, "Inherit", "Inherit takes one table of settings, not a list of them; " ..
        "chain several with Inherit inside the inherited table")
    end
    for k, _ in pairs(inherit) do
      if not config_keys[k] then
        if type(k) == "string" then
          settings_error(args, inherit, k, "unknown key '%s'%s; allowed keys are: %s",
            k, errors.suggest(k, config_keys), errors.list_names(config_keys))
        else
          settings_error(args, inherit, k, "unexpected key %s; allowed keys are: %s",
            errors.describe_value(k), errors.list_names(config_keys))
        end
      end
    end
    check_config_fields(args, inherit)
    if inherit.Inherit ~= nil and type(inherit.Inherit) ~= "table" then
      settings_error(args, inherit, "Inherit", "Inherit must be a table of settings, got %s",
        errors.describe_value(inherit.Inherit))
    end
    parent, inherit = inherit, inherit.Inherit
  end

  return setmetatable(args, _config_class)
end

-- Table constructor to make tundra.lua syntax a bit nicer in the Configs array
function _G.Config(args)
  return make_config(args, errors.user_frame(2))
end

local function analyze_targets(configs, variants, subvariants)
  local build_tuples = {}

  local build_configs = {}
  local build_variants = {}
  local build_subvariants = {}

  for _, cfg in pairs(configs) do

    if not cfg.Virtual then -- skip virtual configs

      if not cfg.SupportedHosts then
        if cfg.DefaultOnHost then
          if type(cfg.DefaultOnHost) == "table" then
            cfg.SupportedHosts = cfg.DefaultOnHost
          else
            cfg.SupportedHosts = { cfg.DefaultOnHost }
          end
        else
          printf("1.0-compat: config %s doesn't specify SupportedHosts -- will never be built", cfg.Name);
          cfg.SupportedHosts = { }
        end
      end

      local lut = util.make_lookup_table(cfg.SupportedHosts)
      if lut[native.host_platform] then
        build_configs[#build_configs + 1] = cfg
      end
    end
  end
  for _, var in pairs(variants) do build_variants[#build_variants + 1] = var end
  for var, _ in pairs(subvariants) do build_subvariants[#build_subvariants + 1] = var end

  for _, config in ipairs(build_configs) do
    if config.Virtual then
      croak("can't build configuration %s directly; it is a support configuration only", config.Name)
    end
    for _, variant in ipairs(build_variants) do
      for _, subvariant in ipairs(build_subvariants) do
        build_tuples[#build_tuples + 1] = { Config = config, Variant = variant, SubVariant = subvariant }
      end
    end
  end

  if #build_tuples == 0 then
    errorf("no build tuples available: no configuration supports this host (%s)", native.host_platform)
  end

  return build_tuples
end

-- Error handler for xpcall when running build script code. Kept under this
-- name for compatibility; see errors.handler.
syntax_error_catcher = errors.handler



-- A place to store the result of the user's build script calling Build()
local build_result = nil

-- The Build function is the main entry point for "tundra.lua" when invoked.
local build_keys = util.make_lookup_table {
  "Configs", "Units", "ScriptDirs", "Variants", "SubVariants", "DefaultVariant",
  "DefaultSubVariant", "Passes", "ContentDigestExtensions", "Options", "Env",
  "ReplaceEnv", "IdeGenerationHints", "SyntaxExtensions",
}

local build_option_keys = util.make_lookup_table { "MaxExpensiveJobs" }

local variant_keys = util.make_lookup_table { "Name", "Options" }

local pass_keys = util.make_lookup_table { "Name", "BuildOrder" }

function _G.Build(args)
  local site = errors.user_frame(2)

  if type(args) ~= "table" then
    errors.raise_at(site, "Build: expected a table, got %s", errors.describe_value(args))
  end

  errors.check_keys(args, build_keys, "Build", site)

  if type(args.Configs) ~= "table" or #args.Configs == 0 then
    errors.raise_at(site, "Build: need at least one config; got %s", util.tostring(args.Configs or "none at all"))
  end

  if args.Options ~= nil then
    if type(args.Options) ~= "table" then
      errors.raise_at(site, "Build: Options must be a table")
    end
    errors.check_keys(args.Options, build_option_keys, "Build Options", site)
    local max_exp = args.Options.MaxExpensiveJobs
    if max_exp ~= nil and (type(max_exp) ~= "number" or max_exp < 1 or max_exp > 2147483647 or max_exp % 1 ~= 0) then
      errors.raise_at(site, "Build: Options.MaxExpensiveJobs must be a positive 32-bit integer, got %s", errors.describe_value(max_exp))
    end
  end

  if args.ScriptDirs ~= nil then
    check_string_list(args.ScriptDirs, function(msg, ...) errors.raise_at(site, "Build: " .. msg, ...) end, "ScriptDirs")
  end
  if args.ContentDigestExtensions ~= nil then
    check_string_list(args.ContentDigestExtensions, function(msg, ...) errors.raise_at(site, "Build: " .. msg, ...) end, "ContentDigestExtensions")
  end
  if args.SubVariants ~= nil then
    check_string_list(args.SubVariants, function(msg, ...) errors.raise_at(site, "Build: " .. msg, ...) end, "SubVariants")
  end

  local configs, variants, subvariants = {}, {}, {}

  -- Legacy support: run "Config" constructor automatically on naked tables
  -- passed in Configs array.
  for idx = 1, #args.Configs do
    local cfg = args.Configs[idx]
    if getmetatable(cfg) ~= _config_class then
      cfg = make_config(cfg, site)
      args.Configs[idx] = cfg
    end
    if configs[cfg.Name] then
      errors.raise_at(config_sites[cfg], "duplicate configuration name %q (also declared at %s)",
        cfg.Name, errors.format_site(config_sites[configs[cfg.Name]]))
    end
    configs[cfg.Name] = cfg
  end

  -- SubConfigs must name declared configs.
  for _, cfg in pairs(configs) do
    for moniker, cfg_name in util.nil_pairs(cfg.SubConfigs) do
      if not configs[cfg_name] then
        errors.raise_at(config_sites[cfg], "Config %q: SubConfigs entry %s names unknown configuration %q%s",
          cfg.Name, moniker, cfg_name, errors.suggest(cfg_name, configs))
      end
    end
  end

  for _, dir in util.nil_ipairs(args.ScriptDirs) do
    -- Make sure dir is sane and ends with a slash
    dir = dir:gsub("[/\\]", SEP):gsub("[/\\]$", "")
    local expr = dir .. SEP .. "?.lua"

    -- Add user toolset dir first so they can override builtin scripts.
    package.path = expr .. ";" .. package.path
  end

  if args.Variants then
    for i, x in ipairs(args.Variants) do
      if type(x) == "string" then
        args.Variants[i] = mk_defvariant(x)
      elseif type(x) == "table" then
        errors.check_keys(x, variant_keys, string.format("Build: Variants[%d]", i), site)
        if type(x.Name) ~= "string" then
          errors.raise_at(site, "Build: Variants[%d] has no Name", i)
        end
        if not x.Options then
          x.Options = {}
        end
      else
        errors.raise_at(site, "Build: Variants[%d]: expected a name or a table, got %s", i, errors.describe_value(x))
      end
    end
  end

  local variant_array = args.Variants or default_variants
  for _, variant in ipairs(variant_array) do variants[variant.Name] = variant end

  local subvariant_array = args.SubVariants or default_subvariants
  for _, subvariant in ipairs(subvariant_array) do subvariants[subvariant] = true end

  local default_variant = variant_array[1]
  if args.DefaultVariant then
    local found = false
    for _, x in ipairs(variant_array) do
      if x.Name == args.DefaultVariant then
        default_variant = x
        found = true
      end
    end
    if not found then
      errors.raise_at(site, "Build: DefaultVariant %q is not one of the Variants%s",
        tostring(args.DefaultVariant), errors.suggest(args.DefaultVariant, variants))
    end
  end

  if args.DefaultSubVariant and not subvariants[args.DefaultSubVariant] then
    errors.raise_at(site, "Build: DefaultSubVariant %q is not one of the SubVariants%s",
      tostring(args.DefaultSubVariant), errors.suggest(args.DefaultSubVariant, subvariants))
  end

  local default_subvariant = args.DefaultSubVariant or subvariant_array[1]
  local build_tuples = analyze_targets(configs, variants, subvariants)
  local passes = args.Passes or { Default = { Name = "Default", BuildOrder = 1 } }

  printf("%d valid build tuples", #build_tuples)

  -- Validate pass data
  for id, data in pairs(passes) do
    if type(data) ~= "table" then
      errors.raise_at(site, "Build: Passes.%s must be a table with Name and BuildOrder", tostring(id))
    end
    errors.check_keys(data, pass_keys, "Build: Passes." .. tostring(id), site)
    if not data.Name then
      errors.raise_at(site, "Build: Pass %s has no Name attribute", id)
    elseif type(data.BuildOrder) ~= "number" then
      errors.raise_at(site, "Build: Pass %s has no numeric BuildOrder attribute", id)
    end
  end

  -- Everything a unit's Config filter could match, across all hosts: a unit
  -- for another host is filtered out here, but a pattern that matches no
  -- declared configuration at all is a mistake.
  local known = { Configs = {}, Variants = {}, SubVariants = {}, SubConfigNames = {}, Passes = passes }
  for name, cfg in pairs(configs) do
    if not cfg.Virtual then
      known.Configs[#known.Configs + 1] = name
    end
    for moniker, _ in util.nil_pairs(cfg.SubConfigs) do
      known.SubConfigNames[moniker] = true
    end
  end
  for name, _ in pairs(variants) do known.Variants[#known.Variants + 1] = name end
  for name, _ in pairs(subvariants) do known.SubVariants[#known.SubVariants + 1] = name end

  -- Assume syntax for C and DotNet is always needed
  -- for now. Could possible make an option for which generator sets to load
  -- in the future.
  require "tundra.syntax.native"
  require "tundra.syntax.dotnet"

  build_result = {
    BuildTuples             = build_tuples,
    BuildData               = args,
    Passes                  = passes,
    Configs                 = configs,
    DefaultVariant          = default_variant,
    DefaultSubVariant       = default_subvariant,
    ContentDigestExtensions = args.ContentDigestExtensions,
    Options                 = args.Options,
    KnownBuildIds           = known,
    Site                    = site,
  }
end

function run(build_script_fn)
  local f, err = io.open(build_script_fn, 'r')

  if not f then
    croak("%s", err)
  end

  local text = f:read("*all")
  f:close()

  local script_globals, script_globals_mt = {}, {}
  script_globals_mt.__index = _G
  setmetatable(script_globals, script_globals_mt)

  -- The "@" makes Lua treat the name as a file name, the same as for files
  -- loaded with loadfile, so errors can be traced back to it.
  local chunk, error_msg = loadstring(text, "@" .. build_script_fn)
  if not chunk then
    croak("%s", error_msg)
  end
  setfenv(chunk, script_globals)

  local success, result = xpcall(chunk, errors.handler)

  if not success then
    print("Build script execution failed")
    errors.die(result)
  end

  if not build_result then
    croak("%s: the build script didn't call Build", build_script_fn)
  end

  local result = build_result
  build_result = nil
  return result
end

