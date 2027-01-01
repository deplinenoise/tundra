Custom unit extension example
=============================

This example shows how to define a custom unit type (`MyCompiler`) in a
separate Lua module using `tundra.nodegen` and `tundra.depgraph.make_node`,
including `ConfigInvariant` node caching across configurations/variants.

To build:

    tundra2
