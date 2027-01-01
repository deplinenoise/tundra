module(..., package.seeall)

local nodegen  = require "tundra.nodegen"
local depgraph = require "tundra.depgraph"
local native   = require "tundra.native"
local path     = require "tundra.path"

local _mt = nodegen.create_eval_subclass {}

local blueprint = {
	Name = {
		Type = "string",
		Help = "Unit name",
		Required = true,
	},
	Sources = {
		Type = "source_list",
		Help = "List of input files",
		Required = true,
		ExtensionKey = "MY_SUFFIXES",
	},
	Target = {
		Type = "string",
		Help = "Output file path",
		Required = true,
	},
	ConfigInvariant = {
		Type = "boolean",
		Help = "Share the DAG node across configurations when inputs and outputs match",
	},
}

local invariant_cache = {}

function _mt:create_dag(env, data, deps)
	local target = path.normalize(env:interpolate(data.Target))
	local key = nil

	if data.ConfigInvariant then
		local norm_sources = {}
		for i, src in ipairs(data.Sources) do
			norm_sources[i] = path.normalize(env:interpolate(src))
		end
		key = native.digest_guid(table.concat(norm_sources, ";") .. "@@" .. target)
		if invariant_cache[key] then
			return invariant_cache[key]
		end
	end

	local node = depgraph.make_node {
		Env          = env,
		Pass         = data.Pass,
		Label        = "MyCompiler $(@)",
		Action       = "$(MY_ACTION)",
		InputFiles   = data.Sources,
		OutputFiles  = { target },
		Dependencies = deps,
	}

	if key then
		invariant_cache[key] = node
	end

	return node
end

nodegen.add_evaluator("MyCompiler", _mt, blueprint)
