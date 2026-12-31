# Precompiled header handling across DefRule, SourceDir, FGlob, Config filters,
# shared Sources tables, mixed PCH/non-PCH configs, _PCH_WRITES_OBJ, ObjGroup,
# StaticLibrary, C PCH, and invalid PrecompiledHeader.Source error reporting.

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

sub count_matches($$) {
	my ($text, $re) = @_;
	my @m = ($text =~ /$re/g);
	return scalar(@m);
}

# Verify exact PCH node count AND that the PCH source is never also compiled
# as a regular C/C++/ObjC translation unit.
sub assert_pch_nodes($$$;$) {
	my ($dag, $source_re, $expected_pch, $label) = @_;
	my $prefix = defined $label ? "$label: " : "";
	my $pch = count_matches($dag, qr/^\s*annotation: Precompiled header $source_re$/m);
	fail "${prefix}expected $expected_pch PCH nodes matching '$source_re', got $pch:\n$dag"
		unless $pch == $expected_pch;
	my $regular = count_matches($dag, qr/^\s*annotation: (?:C\+\+|Cc|ObjC) $source_re$/m);
	fail "${prefix}expected 0 regular compiles matching '$source_re', got $regular:\n$dag"
		unless $regular == 0;
}

sub assert_no_internal_stack($) {
	my $output = shift;
	fail "unexpected internal Lua traceback in output:\n$output"
		if $output =~ /tundra Lua traceback|stack traceback:/;
}

sub run_tundra_variants($@) {
	my ($config, @variants) = @_;
	for my $v (@variants) {
		run_tundra "$config-$v";
	}
}

my $stdafx_h = <<'END';
#pragma once
#define PCH_VALUE 42
END

my $stdafx_cpp = <<'END';
#include "stdafx.h"
END

my $main_cpp = <<'END';
#include "stdafx.h"
int main() { return PCH_VALUE == 42 ? 0 : 1; }
END

deftest {
	name => "Precompiled headers",
	procs => [
		# Issue #317: DefRule in Sources across multiple variants must not mutate
		# raw_data.Sources and emit duplicate PCH nodes.
		"DefRule in Sources across multiple variants (issue 317)" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		DefRule {
			Name = "ExampleGenerator",
			Pass = "ExamplePass",
			Command = "echo generated > $(@)",
			ConfigInvariant = false,
			Blueprint = {
				Source = { Required = true, Type = "string" },
				OutName = { Required = true, Type = "string" },
			},
			Setup = function(env, data)
				return {
					InputFiles = { data.Source },
					OutputFiles = { "$(OBJECTDIR)/_generated/" .. data.OutName },
				}
			end,
		}

		local App = Program {
			Name = "App",
			PrecompiledHeader = {
				Source = "stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = {
				ExampleGenerator {
					Source = "example.txt",
					OutName = "example.h",
				},
				"main.cpp",
			},
		}
		Default(App)
	end,
	Passes = {
		ExamplePass = { Name = "Example Pass", BuildOrder = 1 },
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 2 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release", "production" },
}
END
			with_sandbox({
				"tundra.lua"  => $build,
				"example.txt" => "hello\n",
				"stdafx.h"    => $stdafx_h,
				"stdafx.cpp"  => $stdafx_cpp,
				"main.cpp"    => $main_cpp,
			}, sub {
				run_tundra_variants 'foo-gcc', qw(debug release production);
				assert_pch_nodes(inspect_dag(), qr/stdafx\.cpp/, 3);
			});
		},

		"DefRule in Sources with explicit PCH source across multiple variants" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		DefRule {
			Name = "ExampleGenerator",
			Pass = "ExamplePass",
			Command = "echo generated > $(@)",
			Blueprint = {
				Source = { Required = true, Type = "string" },
				OutName = { Required = true, Type = "string" },
			},
			Setup = function(env, data)
				return {
					InputFiles = { data.Source },
					OutputFiles = { "$(OBJECTDIR)/_generated/" .. data.OutName },
				}
			end,
		}

		local App = Program {
			Name = "App",
			PrecompiledHeader = {
				Source = "stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = {
				ExampleGenerator {
					Source = "example.txt",
					OutName = "example.h",
				},
				"stdafx.cpp",
				"main.cpp",
			},
		}
		Default(App)
	end,
	Passes = {
		ExamplePass = { Name = "Example Pass", BuildOrder = 1 },
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 2 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release", "production" },
}
END
			with_sandbox({
				"tundra.lua"  => $build,
				"example.txt" => "hello\n",
				"stdafx.h"    => $stdafx_h,
				"stdafx.cpp"  => $stdafx_cpp,
				"main.cpp"    => $main_cpp,
			}, sub {
				run_tundra_variants 'foo-gcc', qw(debug release production);
				assert_pch_nodes(inspect_dag(), qr/stdafx\.cpp/, 3);
			});
		},

		"Config-filtered Sources before and around PCH source" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program {
			Name = "App",
			PrecompiledHeader = {
				Source = "stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = {
				{ "extra.cpp"; Config = "*-*-release" },
				{ "stdafx.cpp"; Config = "*-*-debug" },
				"main.cpp",
			},
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"stdafx.h"   => $stdafx_h,
				"stdafx.cpp" => $stdafx_cpp,
				"extra.cpp"  => "#include \"stdafx.h\"\nint extra() { return PCH_VALUE; }\n",
				"main.cpp"   => $main_cpp,
			}, sub {
				run_tundra_variants 'foo-gcc', qw(debug release);
				assert_pch_nodes(inspect_dag(), qr/stdafx\.cpp/, 2);
			});
		},

		"SourceDir without and with trailing slash, PCH omitted or listed" => sub {
			for my $case (
				[ "src",  0 ],
				[ "src",  1 ],
				[ "src/", 0 ],
				[ "src/", 1 ],
			) {
				my ($srcdir, $include_pch) = @$case;
				my $pch_entry = $include_pch ? '"stdafx.cpp",' : '';
				my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program {
			Name = "App",
			SourceDir = "!SRCDIR!",
			PrecompiledHeader = {
				Source = "src/stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "src" },
			Sources = {
				!PCH_ENTRY!
				"main.cpp",
			},
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release" },
}
END
				$build =~ s/!SRCDIR!/$srcdir/;
				$build =~ s/!PCH_ENTRY!/$pch_entry/;
				with_sandbox({
					"tundra.lua"     => $build,
					"src/stdafx.h"   => $stdafx_h,
					"src/stdafx.cpp" => $stdafx_cpp,
					"src/main.cpp"   => $main_cpp,
				}, sub {
					run_tundra_variants 'foo-gcc', qw(debug release);
					assert_pch_nodes(
						inspect_dag(),
						qr/src[\/\\]stdafx\.cpp/,
						2,
						"SourceDir='$srcdir' include_pch=$include_pch"
					);
				});
			}
		},

		"Nested SourceDir and non-canonical PCH path in Sources" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program {
			Name = "AppNested",
			PrecompiledHeader = {
				Source = "src/stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "src" },
			Sources = {
				{ SourceDir = "src", "stdafx.cpp", "main.cpp" },
			},
		}
		Program {
			Name = "AppNonCanon",
			PrecompiledHeader = {
				Source = "src/stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "src" },
			Sources = {
				"./src/../src/stdafx.cpp",
				"src/main.cpp",
			},
		}
		Default "AppNested"
		Default "AppNonCanon"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua"     => $build,
				"src/stdafx.h"   => $stdafx_h,
				"src/stdafx.cpp" => $stdafx_cpp,
				"src/main.cpp"   => $main_cpp,
			}, sub {
				run_tundra 'foo-gcc-debug';
				assert_pch_nodes(inspect_dag(), qr/src[\/\\]stdafx\.cpp/, 2);
			});
		},

		"Uninterpolated env variable in Sources matching PrecompiledHeader.Source" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program {
			Name = "App",
			Env = { SRC_DIR = "src" },
			PrecompiledHeader = {
				Source = "src/stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "src" },
			Sources = {
				"$(SRC_DIR)/stdafx.cpp",
				"src/main.cpp",
			},
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release" },
}
END
			with_sandbox({
				"tundra.lua"     => $build,
				"src/stdafx.h"   => $stdafx_h,
				"src/stdafx.cpp" => $stdafx_cpp,
				"src/main.cpp"   => $main_cpp,
			}, sub {
				run_tundra_variants 'foo-gcc', qw(debug release);
				assert_pch_nodes(inspect_dag(), qr/src[\/\\]stdafx\.cpp/, 2);
			});
		},

		"FGlob and DefRule in Sources across multiple variants" => sub {
			my $build = <<'END';
require 'tundra.syntax.glob'
local native = require 'tundra.native'
Build {
	Units = function()
		DefRule {
			Name = "GenHdr",
			Pass = "GenPass",
			Command = "echo generated > $(@)",
			Blueprint = {
				Source = { Required = true, Type = "string" },
				OutName = { Required = true, Type = "string" },
			},
			Setup = function(env, data)
				return {
					InputFiles = { data.Source },
					OutputFiles = { "$(OBJECTDIR)/" .. data.OutName },
				}
			end,
		}
		Program {
			Name = "App",
			PrecompiledHeader = {
				Source = "src/stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "src" },
			Sources = {
				GenHdr { Source = "in.txt", OutName = "gen.h" },
				FGlob {
					Dir = "src",
					Extensions = { ".cpp" },
					Filters = {},
				},
			},
		}
		Default "App"
	end,
	Passes = {
		GenPass = { Name = "Gen Pass", BuildOrder = 1 },
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 2 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release", "production" },
}
END
			with_sandbox({
				"tundra.lua"     => $build,
				"in.txt"         => "x\n",
				"src/stdafx.h"   => $stdafx_h,
				"src/stdafx.cpp" => $stdafx_cpp,
				"src/main.cpp"   => $main_cpp,
			}, sub {
				run_tundra_variants 'foo-gcc', qw(debug release production);
				assert_pch_nodes(inspect_dag(), qr/src[\/\\]stdafx\.cpp/, 3);
			});
		},

		"Shared Sources table and non-PCH config are not mutated" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		local common_sources = { "main.cpp" }

		Program {
			Name = "WithPch",
			PrecompiledHeader = {
				Source = "stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Defines = { { "PCH_ACTIVE"; Config = "withpch-*-*" } },
			Includes = { "." },
			Sources = common_sources,
		}

		Program {
			Name = "NoPch",
			Includes = { "." },
			Sources = common_sources,
		}

		Default "WithPch"
		Default "NoPch"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "withpch-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
		Config {
			Name = "nopch-gcc",
			SupportedHosts = { native.host_platform },
			Tools = { "gcc" },
			ReplaceEnv = {
				LD = "g++",
				_PCH_SUPPORTED = "0",
			},
		},
	},
	Variants = { "debug" },
}
END
			# stdafx.cpp fails compilation if compiled by NoPch or by nopch-gcc.
			my $guarded_pch = <<'END';
#ifndef PCH_ACTIVE
#error "stdafx.cpp must only be compiled when PCH is active"
#endif
#include "stdafx.h"
END
			with_sandbox({
				"tundra.lua" => $build,
				"stdafx.h"   => $stdafx_h,
				"stdafx.cpp" => $guarded_pch,
				"main.cpp"   => $main_cpp,
			}, sub {
				run_tundra 'withpch-gcc-debug';
				run_tundra 'nopch-gcc-debug';
				assert_pch_nodes(inspect_dag(), qr/stdafx\.cpp/, 1);
			});
		},

		"_PCH_WRITES_OBJ links PCH object output whether or not PCH is in Sources" => sub {
			for my $include_pch (0, 1) {
				my $pch_entry = $include_pch ? '"stdafx.cpp",' : '';
				my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		DefRule {
			Name = "GenHdr",
			Pass = "GenPass",
			Command = "echo ok > $(@)",
			Blueprint = {
				Source = { Required = true, Type = "string" },
				OutName = { Required = true, Type = "string" },
			},
			Setup = function(env, data)
				return {
					InputFiles = { data.Source },
					OutputFiles = { "$(OBJECTDIR)/" .. data.OutName },
				}
			end,
		}
		Program {
			Name = "App",
			PrecompiledHeader = {
				Source = "stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = {
				GenHdr { Source = "in.txt", OutName = "gen.h" },
				!PCH_ENTRY!
				"main.cpp",
			},
		}
		Default "App"
	end,
	Passes = {
		GenPass = { Name = "Gen Pass", BuildOrder = 1 },
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 2 },
	},
	Configs = {
		Config {
			Name = "objpch-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = {
				LD = "g++",
				_PCH_WRITES_OBJ = "1",
				PCHCOMPILE_CXX = "$(CXX) $(_OS_CXXOPTS) -x c++-header -c $(CPPDEFS:p-D) $(CPPPATH:f:p-I) $(CXXOPTS) $(CXXOPTS_$(CURRENT_VARIANT:u)) -o $(@:[1]) $(<) && $(CXX) $(_OS_CXXOPTS) -DPCH_OBJ_BUILD -c $(CPPDEFS:p-D) $(CPPPATH:f:p-I) $(CXXOPTS) $(CXXOPTS_$(CURRENT_VARIANT:u)) -o $(@:[2]) $(<)",
			},
		},
	},
	Variants = { "debug", "release" },
}
END
				$build =~ s/!PCH_ENTRY!/$pch_entry/;
				my $pch_with_sym = <<'END';
#include "stdafx.h"
#ifdef PCH_OBJ_BUILD
int from_pch() { return PCH_VALUE; }
#endif
END
				my $main_calling_sym = <<'END';
#include "stdafx.h"
extern int from_pch();
int main() { return from_pch() == 42 ? 0 : 1; }
END
				with_sandbox({
					"tundra.lua" => $build,
					"in.txt"     => "x\n",
					"stdafx.h"   => $stdafx_h,
					"stdafx.cpp" => $pch_with_sym,
					"main.cpp"   => $main_calling_sym,
				}, sub {
					run_tundra_variants 'objpch-gcc', qw(debug release);
					assert_pch_nodes(inspect_dag(), qr/stdafx\.cpp/, 2, "include_pch=$include_pch");
				});
			}
		},

		"ObjGroup and StaticLibrary with _PCH_WRITES_OBJ linked into Program" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		ObjGroup {
			Name = "Objs",
			PrecompiledHeader = {
				Source = "obj_pch.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = { "obj_user.cpp" },
		}
		StaticLibrary {
			Name = "HelperLib",
			PrecompiledHeader = {
				Source = "lib_pch.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = { "lib_user.cpp" },
		}
		Program {
			Name = "App",
			Includes = { "." },
			Sources = { "main.cpp" },
			Depends = { "Objs", "HelperLib" },
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "objpch-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = {
				LD = "g++",
				_PCH_WRITES_OBJ = "1",
				PCHCOMPILE_CXX = "$(CXX) $(_OS_CXXOPTS) -x c++-header -c $(CPPDEFS:p-D) $(CPPPATH:f:p-I) $(CXXOPTS) $(CXXOPTS_$(CURRENT_VARIANT:u)) -o $(@:[1]) $(<) && $(CXX) $(_OS_CXXOPTS) -DPCH_OBJ_BUILD -c $(CPPDEFS:p-D) $(CPPPATH:f:p-I) $(CXXOPTS) $(CXXOPTS_$(CURRENT_VARIANT:u)) -o $(@:[2]) $(<)",
			},
		},
	},
	Variants = { "debug", "release" },
}
END
			with_sandbox({
				"tundra.lua"   => $build,
				"stdafx.h"     => $stdafx_h,
				"obj_pch.cpp"  => "#include \"stdafx.h\"\n#ifdef PCH_OBJ_BUILD\nint from_obj_pch() { return 10; }\n#endif\n",
				"obj_user.cpp" => "#include \"stdafx.h\"\nextern int from_obj_pch();\nint obj_val() { return from_obj_pch() + PCH_VALUE; }\n",
				"lib_pch.cpp"  => "#include \"stdafx.h\"\n#ifdef PCH_OBJ_BUILD\nint from_lib_pch() { return 20; }\n#endif\n",
				"lib_user.cpp" => "#include \"stdafx.h\"\nextern int from_lib_pch();\nint lib_val() { return from_lib_pch() + PCH_VALUE; }\n",
				"main.cpp"     => "extern int obj_val(); extern int lib_val();\nint main() { return (obj_val() + lib_val()) == 114 ? 0 : 1; }\n",
			}, sub {
				run_tundra_variants 'objpch-gcc', qw(debug release);
				my $dag = inspect_dag();
				assert_pch_nodes($dag, qr/obj_pch\.cpp/, 2, "ObjGroup");
				assert_pch_nodes($dag, qr/lib_pch\.cpp/, 2, "StaticLibrary");
			});
		},

		"DefRule generating the PCH source in Sources and in Depends" => sub {
			for my $in_depends (0, 1) {
				my $gen_in_sources = $in_depends ? '' : 'GenPch { Source = "stdafx.cpp.in", OutName = "stdafx.cpp" },';
				my $gen_unit = $in_depends ? 'local gen = GenPch { Source = "stdafx.cpp.in", OutName = "stdafx.cpp" }' : '';
				my $depends = $in_depends ? 'Depends = { gen },' : '';
				my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		DefRule {
			Name = "GenPch",
			Pass = "GenPass",
			Command = "cp $(<) $(@)",
			Blueprint = {
				Source = { Required = true, Type = "string" },
				OutName = { Required = true, Type = "string" },
			},
			Setup = function(env, data)
				return {
					InputFiles = { data.Source },
					OutputFiles = { "$(OBJECTDIR)/_generated/" .. data.OutName },
				}
			end,
		}
		!GEN_UNIT!
		Program {
			Name = "App",
			PrecompiledHeader = {
				Source = "$(OBJECTDIR)/_generated/stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			!DEPENDS!
			Sources = {
				!GEN_IN_SOURCES!
				"main.cpp",
			},
		}
		Default "App"
	end,
	Passes = {
		GenPass = { Name = "Gen Pass", BuildOrder = 1 },
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 2 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release" },
}
END
				$build =~ s/!GEN_UNIT!/$gen_unit/;
				$build =~ s/!DEPENDS!/$depends/;
				$build =~ s/!GEN_IN_SOURCES!/$gen_in_sources/;
				with_sandbox({
					"tundra.lua"    => $build,
					"stdafx.h"      => $stdafx_h,
					"stdafx.cpp.in" => $stdafx_cpp,
					"main.cpp"      => $main_cpp,
				}, sub {
					run_tundra_variants 'foo-gcc', qw(debug release);
					assert_pch_nodes(
						inspect_dag(),
						qr/.*_generated[\/\\]stdafx\.cpp/,
						2,
						"in_depends=$in_depends"
					);
				});
			}
		},

		"UntrackedSources containing the PCH source does not emit duplicates" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program {
			Name = "App",
			PrecompiledHeader = {
				Source = "stdafx.cpp",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = { "main.cpp" },
			UntrackedSources = { "stdafx.cpp" },
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
			ReplaceEnv = { LD = "g++" },
		},
	},
	Variants = { "debug", "release" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"stdafx.h"   => $stdafx_h,
				"stdafx.cpp" => $stdafx_cpp,
				"main.cpp"   => $main_cpp,
			}, sub {
				run_tundra_variants 'foo-gcc', qw(debug release);
				assert_pch_nodes(inspect_dag(), qr/stdafx\.cpp/, 2);
			});
		},

		"C precompiled header uses PCHCOMPILE_CC" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program {
			Name = "CApp",
			PrecompiledHeader = {
				Source = "pch.c",
				Header = "pch.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = { "main.c" },
		}
		Default "CApp"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
		},
	},
	Variants = { "debug", "release" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"pch.h"      => "#define C_PCH_VAL 7\n",
				"pch.c"      => "#include \"pch.h\"\n",
				"main.c"     => "#include \"pch.h\"\nint main(void) { return C_PCH_VAL == 7 ? 0 : 1; }\n",
			}, sub {
				run_tundra_variants 'foo-gcc', qw(debug release);
				my $dag = inspect_dag();
				assert_pch_nodes($dag, qr/pch\.c/, 2);
				fail "expected -x c-header in DAG for C PCH:\n$dag"
					unless $dag =~ /-x c-header/;
			});
		},

		"PCH source with no registered compiler reports a clear error" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program { -- here
			Name = "App",
			PrecompiledHeader = {
				Source = "stdafx.h",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = { "main.cpp" },
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
		},
	},
}
END
			my @lines = split /\n/, $build;
			my ($line) = grep { $lines[$_ - 1] =~ /-- here/ } 1 .. @lines;
			with_sandbox({
				"tundra.lua" => $build,
				"stdafx.h"   => $stdafx_h,
				"main.cpp"   => $main_cpp,
			}, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				assert_no_internal_stack($output);
				fail "unexpected output:\n$output"
					unless $output =~ /tundra\.lua\($line\): error: Program "App": PrecompiledHeader\.Source "stdafx\.h" has no registered compiler/;
			});
		},

		"PCH source handled by non-PCH compiler reports a clear error" => sub {
			for my $in_sources (0, 1) {
				my $rc_entry = $in_sources ? '"fake.rc",' : '';
				my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program { -- here
			Name = "App",
			PrecompiledHeader = {
				Source = "fake.rc",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = {
				!RC_ENTRY!
				"main.cpp",
			},
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc", "win32-rc" },
			Env = {
				W32RESSUFFIX = ".res",
				RCCOM = "true",
			},
		},
	},
}
END
				$build =~ s/!RC_ENTRY!/$rc_entry/;
				my @lines = split /\n/, $build;
				my ($line) = grep { $lines[$_ - 1] =~ /-- here/ } 1 .. @lines;
				with_sandbox({
					"tundra.lua" => $build,
					"fake.rc"    => "",
					"stdafx.h"   => $stdafx_h,
					"main.cpp"   => $main_cpp,
				}, sub {
					my $output = run_tundra_expect_failure 'foo-gcc';
					assert_no_internal_stack($output);
					fail "in_sources=$in_sources: unexpected output:\n$output"
						unless $output =~ /tundra\.lua\($line\): error: Program "App": PrecompiledHeader\.Source "fake\.rc" did not produce precompiled header/;
				});
			}
		},

		"Empty or dot-only PrecompiledHeader.Source reports a clear error" => sub {
			for my $bad_src ("", ".", "a/..") {
				my $build = <<'END';
local native = require 'tundra.native'
Build {
	Units = function()
		Program { -- here
			Name = "App",
			PrecompiledHeader = {
				Source = "!BAD_SRC!",
				Header = "stdafx.h",
				Pass = "PchGen",
			},
			Includes = { "." },
			Sources = { "main.cpp" },
		}
		Default "App"
	end,
	Passes = {
		PchGen = { Name = "Precompiled Header Generation", BuildOrder = 1 },
	},
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			DefaultOnHost = native.host_platform,
			Tools = { "gcc" },
		},
	},
}
END
				$build =~ s/!BAD_SRC!/$bad_src/;
				my @lines = split /\n/, $build;
				my ($line) = grep { $lines[$_ - 1] =~ /-- here/ } 1 .. @lines;
				with_sandbox({
					"tundra.lua" => $build,
					"stdafx.h"   => $stdafx_h,
					"main.cpp"   => $main_cpp,
				}, sub {
					my $output = run_tundra_expect_failure 'foo-gcc';
					assert_no_internal_stack($output);
					my $q = quotemeta($bad_src);
					fail "bad_src='$bad_src': unexpected output:\n$output"
						unless $output =~ /tundra\.lua\($line\): error: Program "App": PrecompiledHeader\.Source "$q" is empty/;
				});
			}
		},
	],
};
