Build {
	Units = "units.lua",

	ScriptDirs = { "scripts" },

	Configs = {
		Config {
			Name = "linux-custom",
			SupportedHosts = { "linux" },
			DefaultOnHost = "linux",
			Env = {
				MY_SUFFIXES = { ".txt" },
				MY_ACTION = "tr a-z A-Z < $(<:[1]) > $(@:[1])",
			},
		},
		Config {
			Name = "macosx-custom",
			SupportedHosts = { "macosx" },
			DefaultOnHost = "macosx",
			Env = {
				MY_SUFFIXES = { ".txt" },
				MY_ACTION = "tr a-z A-Z < $(<:[1]) > $(@:[1])",
			},
		},
		Config {
			Name = "win32-custom",
			SupportedHosts = { "windows" },
			DefaultOnHost = "windows",
			Env = {
				MY_SUFFIXES = { ".txt" },
				MY_ACTION = "copy /y $(<:[1]:b) $(@:[1]:b)",
			},
		},
	},

	Variants = { "debug", "release" },
}
