# tundra.syntax.install: Install unit copying files, filtered sources, raw
# headers/sources, and unit outputs into a target directory.

use File::Basename qw(dirname);
use File::Spec;

sub inspect_dag() {
	my $exe_suffix = $TundraTest::tundra_path =~ /(\.exe)$/i ? $1 : '';
	my $dir = dirname($TundraTest::tundra_path);
	my $inspect_path = ($dir eq '.' && $TundraTest::tundra_path !~ m{[/\\]})
		? "t2-inspect$exe_suffix"
		: File::Spec->catfile($dir, "t2-inspect$exe_suffix");
	fail "t2-inspect not found at $inspect_path" if $inspect_path =~ m{[/\\]} && !-x $inspect_path;

	my $dag = File::Spec->catfile($TundraTest::testdir, '.tundra2.dag');
	my $out = `"$inspect_path" "$dag" 2>&1`;
	fail "t2-inspect failed ($?):\n$out" unless 0 == $?;
	return $out;
}

deftest {
	name => "Install syntax",
	procs => [
		"Named Install with Config-filtered sources and SourceDir" => sub {
			my $build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-x86",
			SupportedHosts = { native.host_platform },
		},
		Config {
			Name = "foo-x64",
			SupportedHosts = { native.host_platform },
		},
	},
	Units = function()
		Install {
			Name = "copy-libs",
			TargetDir = "$(OBJECTDIR)/dist",
			Sources = {
				{ SourceDir = "thirdparty/x86", "dep.bin"; Config = "foo-x86-*" },
				{ SourceDir = "thirdparty/x64", "dep.bin"; Config = "foo-x64-*" },
				"data/readme.txt",
			},
		}
		Default "copy-libs"
	end,
}
END
			with_sandbox({
				"tundra.lua"             => $build,
				"thirdparty/x86/dep.bin" => "x86-binary\n",
				"thirdparty/x64/dep.bin" => "x64-binary\n",
				"data/readme.txt"        => "hello\n",
			}, sub {
				run_tundra 'foo-x86';
				expect_output_contents 'dist/dep.bin', "x86-binary\n";
				expect_output_contents 'dist/readme.txt', "hello\n";

				run_tundra 'foo-x64';
				expect_output_contents 'dist/dep.bin', "x64-binary\n";
				expect_output_contents 'dist/readme.txt', "hello\n";

				my $dag = inspect_dag();
				fail "expected CopyFile annotation in DAG:\n$dag"
					unless $dag =~ /annotation: CopyFile /;
				fail "unexpected '?' annotation in DAG:\n$dag"
					if $dag =~ /annotation: \?$/m;
			});
		},

		"Multiple anonymous Install units sharing TargetDir" => sub {
			my $build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-bar",
			SupportedHosts = { native.host_platform },
		},
	},
	Units = function()
		local inst1 = Install {
			TargetDir = "$(OBJECTDIR)/out/",
			Sources = { "a/one.txt" },
		}
		local inst2 = Install {
			TargetDir = "$(OBJECTDIR)/out/",
			Sources = { "b/two.txt" },
		}
		Default(inst1)
		Default(inst2)
	end,
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"a/one.txt"  => "1\n",
				"b/two.txt"  => "2\n",
			}, sub {
				run_tundra 'foo-bar';
				expect_output_contents 'out/one.txt', "1\n";
				expect_output_contents 'out/two.txt', "2\n";
			});
		},

		"Install copies headers and C sources raw with gcc toolset" => sub {
			my $build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			Tools = { "gcc" },
		},
	},
	Units = function()
		Install {
			Name = "sdk",
			TargetDir = "$(OBJECTDIR)/sdk",
			Sources = { "inc/api.h", "src/example.c" },
		}
		Default "sdk"
	end,
}
END
			with_sandbox({
				"tundra.lua"    => $build,
				"inc/api.h"     => "#define API_VER 1\n",
				"src/example.c" => "not valid C so compiling would fail!!!\n",
			}, sub {
				run_tundra 'foo-gcc';
				expect_output_contents 'sdk/api.h', "#define API_VER 1\n";
				expect_output_contents 'sdk/example.c', "not valid C so compiling would fail!!!\n";
			});
		},

		"Install copies outputs of units and DefRules in Sources" => sub {
			my $build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			Tools = { "gcc" },
		},
	},
	Units = function()
		DefRule {
			Name = "GenData",
			Command = "echo generated-payload > $(@)",
			Blueprint = {
				Source = { Type = "string", Required = true },
				Out = { Type = "string", Required = true },
			},
			Setup = function(env, data)
				return {
					InputFiles = { data.Source },
					OutputFiles = { "$(OBJECTDIR)/gen/" .. data.Out },
				}
			end,
		}
		local app = Program {
			Name = "mytool",
			Sources = { "main.c" },
		}
		Install {
			Name = "stage",
			TargetDir = "$(OBJECTDIR)/stage",
			Sources = {
				app,
				GenData { Source = "in.txt", Out = "info.dat" },
			},
		}
		Default "stage"
	end,
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"in.txt"     => "x\n",
				"main.c"     => "int main(void) { return 0; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				expect_output_contents 'stage/info.dat', "generated-payload\n";
				fail "stage/mytool was not installed" unless output_file_exists('stage/mytool');
			});
		},

		"Install with all Sources filtered out still runs Depends" => sub {
			my $build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-bar",
			SupportedHosts = { native.host_platform },
		},
		Config {
			Name = "other-bar",
			SupportedHosts = { native.host_platform },
		},
	},
	Units = function()
		DefRule {
			Name = "Stamp",
			Command = "echo stamped > $(@)",
			Blueprint = {
				Name = { Type = "string", Required = true },
			},
			Setup = function(env, data)
				return {
					InputFiles = { "in.txt" },
					OutputFiles = { "$(OBJECTDIR)/stamp.txt" },
				}
			end,
		}
		Stamp { Name = "stamp" }
		Install {
			Name = "maybe-copy",
			Depends = { "stamp" },
			TargetDir = "$(OBJECTDIR)/dist",
			Sources = {
				{ "only_other.txt"; Config = "other-bar-*" },
			},
		}
		Default "maybe-copy"
	end,
}
END
			with_sandbox({
				"tundra.lua"     => $build,
				"in.txt"         => "x\n",
				"only_other.txt" => "other\n",
			}, sub {
				run_tundra 'foo-bar';
				expect_output_contents 'stamp.txt', "stamped\n";
				fail "only_other.txt should not have been copied"
					if output_file_exists('dist/only_other.txt');
			});
		},

		"Install flattens relative ../ paths and interpolated env vars into TargetDir" => sub {
			my $build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-bar",
			SupportedHosts = { native.host_platform },
		},
	},
	Units = function()
		Install {
			Name = "flatten",
			Env = {
				MY_FILE = "nested/dir/env_file.txt",
				MY_DEST = "$(OBJECTDIR)/flat",
			},
			SourceDir = "sub",
			TargetDir = "$(MY_DEST)",
			Sources = {
				"../outside.txt",
				"../ext/external.txt",
				"$(MY_FILE)",
			},
		}
		Default "flatten"
	end,
}
END
			with_sandbox({
				"tundra.lua"              => $build,
				"outside.txt"             => "outside\n",
				"ext/external.txt"        => "external\n",
				"sub/nested/dir/env_file.txt" => "from-env\n",
			}, sub {
				run_tundra 'foo-bar';
				expect_output_contents 'flat/outside.txt', "outside\n";
				expect_output_contents 'flat/external.txt', "external\n";
				expect_output_contents 'flat/env_file.txt', "from-env\n";
				fail "outside.txt escaped TargetDir" if output_file_exists('outside.txt');
				fail "external.txt escaped TargetDir" if output_file_exists('external.txt');
			});

			# Also verify a surviving leading "../" relative to the project root.
			my $parent_build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-bar",
			SupportedHosts = { native.host_platform },
		},
	},
	Units = function()
		Install {
			Name = "from-parent",
			TargetDir = "$(OBJECTDIR)/dist",
			Sources = { "../parent.txt" },
		}
		Default "from-parent"
	end,
}
END
			with_sandbox({
				"parent.txt"      => "from-parent\n",
				"proj/tundra.lua" => $parent_build,
			}, sub {
				local $TundraTest::testdir = File::Spec->catdir($TundraTest::testdir, "proj");
				run_tundra 'foo-bar';
				expect_output_contents 'dist/parent.txt', "from-parent\n";
				fail "parent.txt escaped TargetDir" if output_file_exists('parent.txt');
			});
		},

		"Install detects duplicate target basenames cleanly" => sub {
			my $build = <<'END';
require 'tundra.syntax.install'
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-bar",
			SupportedHosts = { native.host_platform },
		},
	},
	Units = function()
		Install {
			Name = "dup",
			TargetDir = "$(OBJECTDIR)/dist",
			Sources = { "a/same.txt", "b/same.txt" },
		}
		Default "dup"
	end,
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"a/same.txt" => "a\n",
				"b/same.txt" => "b\n",
			}, sub {
				my $output = run_tundra_expect_failure 'foo-bar';
				fail "expected duplicate target error with CopyFile annotations:\n$output"
					unless $output =~ /set to be written by more than one target/ && $output =~ /CopyFile /;
			});
		},
	],
};
