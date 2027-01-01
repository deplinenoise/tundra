module(..., package.seeall)

local vslatest = require "tundra.tools.msvc-latest"

function apply(env, options)
  local extra = {
    Version = "2026"
  }
  vslatest.apply(env, options, extra)
end
