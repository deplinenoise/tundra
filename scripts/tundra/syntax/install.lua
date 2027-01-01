-- install.lua - Express file copying in unit form.

module(..., package.seeall)

local nodegen  = require "tundra.nodegen"
local files    = require "tundra.syntax.files"
local path     = require "tundra.path"
local util     = require "tundra.util"
local depgraph = require "tundra.depgraph"

local _mt = nodegen.create_eval_subclass {}

local blueprint = {
  Name      = { Type = "string", Help = "Optional unit name" },
  Sources   = { Type = "source_list", Required = true, RawFiles = true, Help = "Files or units to install" },
  TargetDir = { Type = "string", Required = true, Help = "Destination directory" },
}

local install_counter = 1

function _mt:create_dag(env, data, deps)
  local my_pass = data.Pass
  local sources = data.Sources
  local target_dir = env:interpolate(data.TargetDir)

  local copies = {}

  -- all the copy operations will depend on all the incoming deps
  for _, src in util.nil_ipairs(sources) do
    local norm_src = path.normalize(env:interpolate(src))
    local base_fn = norm_src:match("([^/\\]+)$") or norm_src
    local target = path.join(target_dir, base_fn)
    copies[#copies + 1] = files.copy_file(env, norm_src, target, my_pass, deps)
  end

  local build_id = env:get('BUILD_ID')
  local label
  if data.Name then
    label = "Install group " .. data.Name .. " (" .. build_id .. ")"
  else
    label = string.format("Install group %d to %s (%s)", install_counter, target_dir, build_id)
    install_counter = install_counter + 1
  end

  return depgraph.make_node {
    Env          = env,
    Label        = label,
    Pass         = my_pass,
    Dependencies = #copies > 0 and copies or deps,
  }
end

nodegen.add_evaluator("Install", _mt, blueprint)
