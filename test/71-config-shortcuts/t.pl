# Configs, and settings tables they inherit, can use the same shortcut keys
# as units (Defines, Libs, ...): they append to the environment like Env.

my $build_file = <<END;
local native = require 'tundra.native'

local common = {
	Defines = {
		"COMMON",
		{ "_DEBUG"; Config = "*-*-debug" },
		{ "NDEBUG"; Config = "*-*-release" },
	},
}

Build {
	Configs = {
		Config {
			Name = "foo-bar",
			SupportedHosts = { native.host_platform },
			Inherit = common,
			Env = { CPPDEFS = "FROM_ENV" },
			Libs = { "m" },
		},
	},
	Units = function()
		DefRule {
			Name = "Show",
			Command = "echo \$(CPPDEFS) / \$(LIBS) > \$(@)",
			Blueprint = { Name = { Type = "string", Required = true } },
			Setup = function(env, data)
				return { InputFiles = { "in.txt" }, OutputFiles = { "\$(OBJECTDIR)/" .. data.Name .. ".txt" } }
			end,
		}
		Show { Name = "show" }
		Default "show"
	end,
}
END

deftest {
	name => "Config shortcut keys",
	procs => [
		"Defines and Libs on a Config and its inherited settings" => sub {
			with_sandbox({ "tundra.lua" => $build_file, "in.txt" => "x\n" }, sub {
				run_tundra 'foo-bar';
				expect_output_contents 'show.txt', "COMMON _DEBUG FROM_ENV / m\n";
			});
		},
		"Misspelled shortcut key is an error" => sub {
			my $build = $build_file;
			$build =~ s/Libs = \{ "m" \}/Lisb = { "m" }/;
			with_sandbox({ "tundra.lua" => $build, "in.txt" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-bar';
				fail "unexpected output:\n$output" unless $output =~ /tundra\.lua\(\d+\): error: Config "foo-bar": unknown key 'Lisb' \(did you mean 'Libs'\?\)/;
			});
		},
		"Bad value in an inherited shortcut key" => sub {
			my $build = $build_file;
			$build =~ s/"COMMON",/"COMMON", 42,/;
			# The error is at the Defines line of the inherited table.
			my @lines = split /\n/, $build;
			my ($line) = grep { $lines[$_ - 1] =~ /^\tDefines = \{/ } 1 .. @lines;
			with_sandbox({ "tundra.lua" => $build, "in.txt" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-bar';
				fail "unexpected output:\n$output" unless $output =~ /tundra\.lua\($line\): error: Config "foo-bar", in settings inherited from 'common': Defines\[2\]: expected a string or a nested list, got number \(42\)/;
			});
		},
		"ReplaceEnv on Config overrides inherited Defines" => sub {
			my $build = $build_file;
			$build =~ s/Env = \{ CPPDEFS = "FROM_ENV" \},/ReplaceEnv = { CPPDEFS = "ONLY_THIS" },/;
			with_sandbox({ "tundra.lua" => $build, "in.txt" => "x\n" }, sub {
				run_tundra 'foo-bar';
				expect_output_contents 'show.txt', "ONLY_THIS / m\n";
			});
		},
		"Defines on Config appends after inherited ReplaceEnv" => sub {
			my $build = $build_file;
			$build =~ s/Defines = \{\n\t\t"COMMON",\n\t\t\{ "_DEBUG"; Config = "\*-\*-debug" \},\n\t\t\{ "NDEBUG"; Config = "\*-\*-release" \},\n\t\},/ReplaceEnv = { CPPDEFS = "BASE" },/;
			$build =~ s/Env = \{ CPPDEFS = "FROM_ENV" \},/Defines = { "CHILD" },/;
			with_sandbox({ "tundra.lua" => $build, "in.txt" => "x\n" }, sub {
				run_tundra 'foo-bar';
				expect_output_contents 'show.txt', "BASE CHILD / m\n";
			});
		},
	]
};
