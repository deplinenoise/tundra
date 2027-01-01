require "my_compiler"

MyCompiler {
	Name = "upper",
	Sources = { "hello.txt" },
	Target = "$(OBJECTDIR)/hello.out",
}

MyCompiler {
	Name = "upper-shared",
	ConfigInvariant = true,
	Sources = { "hello.txt" },
	Target = "$(OBJECTROOT)/hello-shared.out",
}

Default "upper"
Default "upper-shared"
