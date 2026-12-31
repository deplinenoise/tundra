# Mistakes in build scripts must be reported at the line in the user's
# script that caused them, without tundra's internal Lua stack, and data that
# would have no effect must be rejected.

my $build_file = <<END;
local native = require 'tundra.native'
require 'tundra.syntax.testsupport'
Build {
	Configs = {
		Config {
			Name = "foo-gcc",
			Tools = { "gcc" },
			SupportedHosts = { native.host_platform },
		},
		Config {
			Name = "otherhost-gcc",
			Tools = { "gcc" },
			SupportedHosts = { "no-such-host" },
		},
	},
	Units = "units.lua",
}
END

# The 1-based line of the first line of $text containing $marker.
sub line_of($$) {
	my ($text, $marker) = @_;
	my @lines = split /\n/, $text;
	for (my $i = 0; $i < @lines; ++$i) {
		return $i + 1 if index($lines[$i], $marker) >= 0;
	}
	fail "marker '$marker' not found";
}

sub expect_match($$) {
	my ($output, $re) = @_;
	fail "expected output to match $re; output:\n$output" unless $output =~ $re;
}

sub expect_no_internal_stack($) {
	my $output = shift;
	fail "unexpected tundra Lua traceback in output:\n$output" if $output =~ /stack traceback|scripts.tundra/;
}

# Run a units.lua that should fail; check the error is at $marker's line and
# matches $re.
sub expect_error($$$) {
	my ($units, $marker, $re) = @_;
	my $line = line_of($units, $marker);
	with_sandbox({ "tundra.lua" => $build_file, "units.lua" => $units, "a.c" => "int main() { return 0; }\n" }, sub {
		my $output = run_tundra_expect_failure 'foo-gcc';
		expect_match $output, qr/units\.lua\($line\): error: /;
		expect_match $output, $re;
		expect_no_internal_stack $output;
	});
}

my $bad_source = <<END;
Program {   -- here
	Name = "foo",
	Sources = { "a.c", 12 },
}
Default "foo"
END

my $nested_key = <<END;
Program {   -- here
	Name = "foo",
	Sources = { "a.c", { "b.c"; Confg = "*-*-debug" } },
}
Default "foo"
END

my $bad_pattern = <<END;
Program {   -- here
	Name = "foo",
	Sources = { "a.c", { "b.c"; Config = "fooo-*-*" } },
}
Default "foo"
END

my $unknown_depends = <<END;
UpperCaseFile { Name = "mylib", InputFile = "a.c", OutputFile = "\$(OBJECTDIR)/a" }
UpperCaseFile {   -- here
	Name = "foo", InputFile = "a.c", OutputFile = "\$(OBJECTDIR)/b",
	Depends = { "mylbi" },
}
Default "foo"
END

my $unknown_ruledef_key = <<END;
DefRule {   -- here
	Name = "Gen",
	Command = "cp \$(<) \$(@)",
	Blueprint = { Input = { Type = "string", Required = true } },
	Setup = function(env, data) return { InputFiles = { data.Input }, OutputFiles = { "x" } } end,
	Annotaton = "Gen \$(@)",
}
END

my $defrule_runtime_error = <<END;
local function output_name(data)
	return data.Options.Output   -- here
end

local function outputs(data)
	return { output_name(data) }   -- frame2
end

DefRule {
	Name = "Gen",
	Command = "cp \$(<) \$(@)",
	Blueprint = { Name = { Type = "string" }, Input = { Type = "string", Required = true } },
	Setup = function(env, data)
		return { InputFiles = { data.Input }, OutputFiles = outputs(data) }   -- frame3
	end,
}

Gen { Name = "gen", Input = "a.c" }   -- decl
Default "gen"
END

# A unit and a filtered dependency for a configuration of another host are
# fine: they are filtered out on this host, not mistakes.
my $other_host = <<END;
UpperCaseFile {
	Name = "othertool", InputFile = "a.c", OutputFile = "\$(OBJECTDIR)/o",
	Config = "otherhost-*-*",
}
UpperCaseFile {
	Name = "foo", InputFile = "a.c", OutputFile = "\$(OBJECTDIR)/f",
	Depends = { { "othertool"; Config = "otherhost-*-*" } },
}
Default "foo"
END

# Env and ReplaceEnv in Propagate reach the units that depend on the unit.
my $propagate_env = <<END;
DefRule {
	Name = "Show",
	Command = "echo \$(GREETING) \$(TARGET_NAME) > \$(@)",
	Blueprint = { Name = { Type = "string", Required = true } },
	Setup = function(env, data)
		return { InputFiles = { "a.c" }, OutputFiles = { "\$(OBJECTDIR)/" .. data.Name .. ".txt" } }
	end,
}
ExternalLibrary {
	Name = "lib",
	Propagate = {
		Env = { GREETING = { "hello", { "debug-only"; Config = "*-*-debug" } } },
		ReplaceEnv = { TARGET_NAME = "replaced" },
	},
}
Show { Name = "user", Depends = { "lib" }, Env = { GREETING = "first" }, ReplaceEnv = { TARGET_NAME = "original" } }
Default "user"
END

my $propagate_typo = <<END;
ExternalLibrary {   -- here
	Name = "lib",
	Propagate = { Evn = { GREETING = "hello" } },
}
Default "lib"
END

# The build file with a chain of inherited settings tables, common <- foo <-
# bar, with $extra added to the table named $table.
sub chain_build_file($$) {
	my ($table, $extra) = @_;
	my %tables = (
		common => "local common = {\n\tSupportedHosts = { native.host_platform },\n",
		foo    => "local foo = {\n\tInherit = common,\n\tReplaceEnv = { CC = \"gcc\" },\n",
		bar    => "local bar = {\n\tInherit = foo,\n",
	);
	my $prefix = "";
	foreach my $t ("common", "foo", "bar") {
		$prefix .= $tables{$t} . ($t eq $table ? $extra : "") . "}\n";
	}
	my $build = $build_file;
	$build =~ s/^Build \{/${prefix}Build {/m;
	$build =~ s/(Name = "foo-gcc",)/$1\n\t\t\tInherit = bar,/;
	return $build;
}

deftest {
	name => "Error locations",
	procs => [
		"Bad value in Sources" => sub {
			expect_error $bad_source, "-- here", qr/Program "foo": Sources\[2\]: expected a file name.*got number \(12\)/;
		},
		"Unknown key in nested source list" => sub {
			expect_error $nested_key, "-- here", qr/unknown key 'Confg' \(did you mean 'Config'\?\)/;
		},
		"Config pattern that matches no configuration" => sub {
			expect_error $bad_pattern, "-- here", qr/Config pattern "fooo-\*-\*" can never match: no configuration has the platform "fooo"/;
		},
		"Config pattern for another host's configuration" => sub {
			with_sandbox({ "tundra.lua" => $build_file, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
				run_tundra 'foo-gcc';
			});
		},
		"Unknown unit in Depends" => sub {
			expect_error $unknown_depends, "-- here", qr/Depends: unknown unit "mylbi" \(did you mean 'mylib'\?\)/;
		},
		"Unknown key in DefRule" => sub {
			expect_error $unknown_ruledef_key, "-- here", qr/DefRule "Gen": unknown key 'Annotaton' \(did you mean 'Annotation'\?\)/;
		},
		"Lua error in DefRule Setup keeps the build script stack" => sub {
			my $units = $defrule_runtime_error;
			my ($f2, $f3, $decl) = map { line_of($units, $_) } ("-- frame2", "-- frame3", "-- decl");
			expect_error $units, "-- here", qr/attempt to index field 'Options' \(a nil value\)/;
			with_sandbox({ "tundra.lua" => $build_file, "units.lua" => $units, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/units\.lua:$f2: in function 'outputs'/;
				expect_match $output, qr/units\.lua:$f3: in function/;
				expect_match $output, qr/in Setup of DefRule "Gen"/;
				expect_match $output, qr/while generating Gen "gen" \(declared at units\.lua:$decl\)/;
			});
		},
		"Env and ReplaceEnv in Propagate" => sub {
			with_sandbox({ "tundra.lua" => $build_file, "units.lua" => $propagate_env, "a.c" => "x\n" }, sub {
				run_tundra 'foo-gcc';
				expect_output_contents 'user.txt', "first hello debug-only replaced\n";
			});
		},
		"Unknown key in Propagate" => sub {
			expect_error $propagate_typo, "-- here", qr/Propagate: unknown key 'Evn' \(did you mean 'Env'\?\)/;
		},
		"Mistakes in a chain of inherited settings tables" => sub {
			# bar inherits foo, which inherits common. A mistake in each of them
			# is reported at its line in that table.
			foreach my $table ("common", "foo", "bar") {
				my $build = chain_build_file($table, "\tLisb = { \"m\" },\n");
				my ($key_line, $config_line) = (line_of($build, "Lisb ="), line_of($build, "Config {"));
				with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
					my $output = run_tundra_expect_failure 'foo-gcc';
					expect_match $output, qr/tundra\.lua\($key_line\): error: Config "foo-gcc", in settings inherited from '$table': unknown key 'Lisb'/;
					expect_match $output, qr/in the settings of Config "foo-gcc" \(declared at tundra\.lua:$config_line\)/;
					expect_no_internal_stack $output;
				});

				$build = chain_build_file($table, "\tEnv = { CCOPTS = { { \"-O2\"; Config = \"*-*-relase\" } } },\n");
				my $env_line = line_of($build, "relase");
				with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
					my $output = run_tundra_expect_failure 'foo-gcc';
					expect_match $output, qr/tundra\.lua\($env_line\): error: Config "foo-gcc", in settings inherited from '$table': Env\.CCOPTS\[1\]\.Config: Config pattern "\*-\*-relase" can never match/;
					expect_no_internal_stack $output;
				});
			}
		},
		"Inherit chain that loops" => sub {
			my $build = chain_build_file("common", "");
			$build =~ s/^Build \{/common.Inherit = bar\nBuild {/m;
			with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/error: Config "foo-gcc", in settings inherited from '\w+': Inherit loops back to a table already in the chain/;
				expect_no_internal_stack $output;
			});
		},
		"Unknown key in Build" => sub {
			my $build = $build_file;
			$build =~ s/\tUnits = "units.lua",/\tUnits = "units.lua",\n\tEngineOptions = { UseDigestSigning = 1 },/;
			with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/tundra\.lua\(\d+\): error: Build: unknown key 'EngineOptions'/;
				expect_no_internal_stack $output;
			});
		},
		"Double-dash flags and unusual keys in inherited settings tables" => sub {
			# "--" inside a string must not hide closing braces and throw off line numbers.
			my $build = chain_build_file("common", "\tEnv = { CCOPTS = { \"--std=c++14\" } },\n\tLisb = { \"m\" },\n");
			my $key_line = line_of($build, "Lisb =");
			with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/tundra\.lua\($key_line\): error: Config "foo-gcc", in settings inherited from 'common': unknown key 'Lisb'/;
				expect_no_internal_stack $output;
			});

			# Non-string and Lua-pattern-metacharacter keys must not crash error reporting.
			foreach my $bad_entry ("\t[true] = 1,\n", "\tEnv = {},\n\t[\"Env(\"] = 1,\n") {
				$build = chain_build_file("common", $bad_entry);
				with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
					my $output = run_tundra_expect_failure 'foo-gcc';
					expect_match $output, qr/tundra\.lua\(\d+\): error: Config "foo-gcc", in settings inherited from 'common':/;
					expect_no_internal_stack $output;
				});
			}
		},
		"Invalid Config patterns are rejected without Lua pattern injection" => sub {
			foreach my $pat ("", "foo--debug", "foo-gcc-debug-default-extra", "foo-gcc-d[ebug", "foo-.*", "foo-(gcc)") {
				my $units = "Program { -- here\n\tName = \"foo\",\n\tSources = { { \"a.c\"; Config = \"$pat\" } },\n}\nDefault \"foo\"\n";
				expect_error $units, "-- here", qr/Config pattern .* can never match:/;
			}
		},
		"Default(nil) and Always(nil) are errors" => sub {
			foreach my $kw ("Default", "Always") {
				my $units = "UpperCaseFile { Name = \"foo\", InputFile = \"a.c\", OutputFile = \"\$(OBJECTDIR)/a\" }\n$kw(nil) -- here\n";
				expect_error $units, "-- here", qr/$kw: expected a unit name or a unit, got nil/;
			}
		},
		"Missing Units file and missing Default report against Build without internal stack" => sub {
			my $build = $build_file;
			my $build_line = line_of($build, "Build {");
			$build =~ s/Units = "units.lua"/Units = "no-such-units.lua"/;
			with_sandbox({ "tundra.lua" => $build, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/tundra\.lua\($build_line\): error: couldn't load units script/;
				expect_no_internal_stack $output;
			});

			my $no_default = "UpperCaseFile { Name = \"foo\", InputFile = \"a.c\", OutputFile = \"\$(OBJECTDIR)/a\" }\n";
			with_sandbox({ "tundra.lua" => $build_file, "units.lua" => $no_default, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/tundra\.lua\($build_line\): error: no default unit to build was set/;
				expect_no_internal_stack $output;
			});
		},
		"Tools = false and invalid Build/Config fields are rejected" => sub {
			my $build = $build_file;
			$build =~ s/Tools = \{ "gcc" \},/Tools = false,/;
			with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/Tools must be a list, got boolean \(false\)/;
				expect_no_internal_stack $output;
			});

			foreach my $bad_max (0, 2147483648) {
				$build = $build_file;
				$build =~ s/\tUnits = "units.lua",/\tOptions = { MaxExpensiveJobs = $bad_max },\n\tUnits = "units.lua",/;
				with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
					my $output = run_tundra_expect_failure 'foo-gcc';
					expect_match $output, qr/MaxExpensiveJobs must be a positive 32-bit integer/;
					expect_no_internal_stack $output;
				});
			}

			foreach my $case (
				[ 'SupportedHosts = "linux",',                 qr/SupportedHosts must be a list of strings/ ],
				[ 'SupportedHosts = { [0] = "linux" },',       qr/SupportedHosts must be a list of strings/ ],
				[ 'SupportedHosts = { [2] = "linux" },',       qr/SupportedHosts must be a contiguous list of strings/ ],
				[ 'DefaultOnHost = 42,',                       qr/DefaultOnHost must be a string or a list of strings/ ],
				[ 'Virtual = "yes",',                          qr/Virtual must be a boolean/ ],
			) {
				$build = $build_file;
				$build =~ s/SupportedHosts = \{ native\.host_platform \},/$case->[0]/;
				with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
					my $output = run_tundra_expect_failure 'foo-gcc';
					expect_match $output, $case->[1];
					expect_no_internal_stack $output;
				});
			}

			$build = $build_file;
			$build =~ s/\tUnits = "units.lua",/\tContentDigestExtensions = ".c",\n\tUnits = "units.lua",/;
			with_sandbox({ "tundra.lua" => $build, "units.lua" => $other_host, "a.c" => "x\n" }, sub {
				my $output = run_tundra_expect_failure 'foo-gcc';
				expect_match $output, qr/ContentDigestExtensions must be a list of strings/;
				expect_no_internal_stack $output;
			});
		},
		"Invalid Blueprint Keys and explicit false boolean properties" => sub {
			my $bad_keys = <<'EOT';
DefRule { -- here
	Name = "Gen",
	Command = "cp $(<) $(@)",
	Blueprint = { Opts = { Type = "table", Keys = { Foo = { Type = "strng" } } } },
	Setup = function(env, data) return { InputFiles = { "a.c" }, OutputFiles = { "$(OBJECTDIR)/x" } } end,
}
Default "x"
EOT
			expect_error $bad_keys, "-- here", qr/Blueprint entry 'Opts\.Foo' has unsupported Type string "strng"/;

			my $false_bool = <<'EOT';
DefRule {
	Name = "BoolRule",
	Command = "echo $(VAL) > $(@)",
	Blueprint = {
		Name = { Type = "string", Required = true },
		Flag = { Type = "boolean", Required = true },
	},
	Setup = function(env, data)
		env:set("VAL", type(data.Flag) .. ":" .. tostring(data.Flag))
		return { InputFiles = { "a.c" }, OutputFiles = { "$(OBJECTDIR)/flag.txt" } }
	end,
}
BoolRule { Name = "b", Flag = false }
Default "b"
EOT
			with_sandbox({ "tundra.lua" => $build_file, "units.lua" => $false_bool, "a.c" => "x\n" }, sub {
				run_tundra 'foo-gcc';
				expect_output_contents 'flag.txt', "boolean:false\n";
			});
		},
	]
};
