# The DAG depends on the OS environment variables that the build scripts read,
# and must be regenerated when one of them changes, but only then.

# Every variable the build script below reads, plus one that it doesn't.
my @vars = qw(T2_TEST_OS T2_TEST_NATIVE T2_TEST_CAUGHT T2_TEST_UNRELATED);
my $non_ascii_var = "T2_TEST_\xc3\x85";

my $build_file = <<END;
local native = require 'tundra.native'

local values = table.concat({
	os.getenv("T2_TEST_OS") or "unset",
	native.getenv("T2_TEST_NATIVE", "unset"),
	pcall(native.getenv, "T2_TEST_CAUGHT") and "set" or "unset",
	os.getenv("$non_ascii_var") or "unset",
	os.getenv("T2_TEST_\\v") or "unset",
	os.getenv("T2_TEST_\\b") or "unset",
}, "/")

Build {
	Configs = {
		Config { Name = "foo-bar", SupportedHosts = { native.host_platform } },
	},
	Units = function()
		DefRule {
			Name = "Show",
			Command = "echo '[" .. values .. "]' > \$(@)",
			Blueprint = { Name = { Type = "string", Required = true } },
			Setup = function(env, data)
				return { InputFiles = { "in.txt" }, OutputFiles = { "\$(OBJECTDIR)/show.txt" } }
			end,
		}
		Show { Name = "show" }
		Default "show"
	end,
}
END

my $output_file = "t2-output/foo-bar-debug-default/show.txt";

# Build with the given variables set, and check the values the build used and
# which variable (if any) was reported as the reason to regenerate the DAG.
sub build_with($$$;$) {
	my ($env, $expected, $changed_var, $options) = @_;
	$options = '-w' unless defined $options;

	local %ENV = %ENV;
	delete @ENV{@vars, $non_ascii_var, 'TUNDRA_LUA_TRACEBACK'};
	$ENV{$_} = $env->{$_} foreach keys %$env;

	my $output = `$TundraTest::tundra_path $options -C $TundraTest::testdir foo-bar 2>&1`;
	fail "tundra failed with result code $?:\n$output" unless 0 == $?;
	expect_contents $output_file, "[$expected]\n";

	my ($reason) = $output =~ /DAG out of date: (.*)/;
	my $expected_reason = defined $changed_var ? "environment variable change for $changed_var" : "none";
	$reason = "none" unless defined $reason;
	fail "expected DAG regeneration reason '$expected_reason', got '$reason':\n$output"
		unless $reason eq $expected_reason;
}

sub in_sandbox($) {
	my $proc = shift;
	return sub { with_sandbox({ "tundra.lua" => $build_file, "in.txt" => "x\n" }, $proc); };
}

deftest {
	name => "Environment variable changes",
	procs => [
		"os.getenv" => in_sandbox(sub {
			build_with {}, "unset/unset/unset/unset/unset/unset", undef;
			build_with { T2_TEST_OS => "a" }, "a/unset/unset/unset/unset/unset", "T2_TEST_OS";
			build_with { T2_TEST_OS => "b" }, "b/unset/unset/unset/unset/unset", "T2_TEST_OS";
			build_with { T2_TEST_OS => "b" }, "b/unset/unset/unset/unset/unset", undef;
			build_with {}, "unset/unset/unset/unset/unset/unset", "T2_TEST_OS";
		}),
		"native.getenv" => in_sandbox(sub {
			build_with { T2_TEST_NATIVE => "a" }, "unset/a/unset/unset/unset/unset", undef;
			build_with { T2_TEST_NATIVE => "b" }, "unset/b/unset/unset/unset/unset", "T2_TEST_NATIVE";
			build_with {}, "unset/unset/unset/unset/unset/unset", "T2_TEST_NATIVE";
			build_with { T2_TEST_CAUGHT => "a" }, "unset/unset/set/unset/unset/unset", "T2_TEST_CAUGHT";
		}),
		"Empty is not the same as unset" => in_sandbox(sub {
			build_with {}, "unset/unset/unset/unset/unset/unset", undef;
			build_with { T2_TEST_OS => "" }, "/unset/unset/unset/unset/unset", "T2_TEST_OS";
			build_with {}, "unset/unset/unset/unset/unset/unset", "T2_TEST_OS";
		}),
		# Only reads the variable: some shells (dash) drop variables with such
		# names, so a value might not get through to the build script.
		"Non-ASCII and control-character variable names" => in_sandbox(sub {
			build_with {}, "unset/unset/unset/unset/unset/unset", undef;
			build_with {}, "unset/unset/unset/unset/unset/unset", undef;
		}),
		"Variables that aren't read don't matter" => in_sandbox(sub {
			build_with {}, "unset/unset/unset/unset/unset/unset", undef;
			build_with { T2_TEST_UNRELATED => "a" }, "unset/unset/unset/unset/unset/unset", undef;
		}),
		# With -D, tundra sets TUNDRA_LUA_TRACEBACK for the DAG generator, and
		# users can set it in their own shell too. Neither should force a DAG rebuild.
		"Variables set by tundra itself don't matter" => in_sandbox(sub {
			build_with {}, "unset/unset/unset/unset/unset/unset", undef, '-D';
			build_with {}, "unset/unset/unset/unset/unset/unset", undef, '-D';
			build_with {}, "unset/unset/unset/unset/unset/unset", undef;
			build_with { TUNDRA_LUA_TRACEBACK => "1" }, "unset/unset/unset/unset/unset/unset", undef;
		}),
		"Deduplicated EnvBlocks apply per-node external env vars" => sub {
			my $dag_test = <<'EOF';
local native = require 'tundra.native'
Build {
	Configs = {
		Config { Name = "foo-bar", SupportedHosts = { native.host_platform } },
	},
	Units = function()
		DefRule {
			Name = "DumpEnv",
			Command = native.host_platform == 'windows'
				and "echo %T2_BLK_A%:%T2_BLK_B%>$(@)"
				or "echo \"$T2_BLK_A:$T2_BLK_B\" > $(@)",
			Blueprint = {
				Name = { Type = "string", Required = true },
				Tag  = { Type = "string", Required = true },
				EnvA = { Type = "string" },
				EnvB = { Type = "string" },
			},
			Setup = function(env, data)
				if data.EnvA then env:set_external_env_var("T2_BLK_A", data.EnvA) end
				if data.EnvB then env:set_external_env_var("T2_BLK_B", data.EnvB) end
				return {
					InputFiles = { "in.txt" },
					OutputFiles = { "$(OBJECTDIR)/" .. data.Tag .. ".txt" },
				}
			end,
		}
		-- Two distinct env tables with identical contents must deduplicate to one EnvBlock.
		DumpEnv { Name = "n1", Tag = "n1", EnvA = "alpha", EnvB = "beta" }
		DumpEnv { Name = "n2", Tag = "n2", EnvA = "alpha", EnvB = "beta" }
		-- A different env set gets a second EnvBlock.
		DumpEnv { Name = "n3", Tag = "n3", EnvA = "gamma", EnvB = "delta" }
		-- No external env vars -> no EnvBlock.
		DumpEnv { Name = "n4", Tag = "n4" }
		Default "n1"
		Default "n2"
		Default "n3"
		Default "n4"
	end,
}
EOF
			with_sandbox({ "tundra.lua" => $dag_test, "in.txt" => "x\n" }, sub {
				local %ENV = %ENV;
				$ENV{T2_BLK_A} = "parent_a";
				delete $ENV{T2_BLK_B};
				my $output = `$TundraTest::tundra_path -C $TundraTest::testdir foo-bar 2>&1`;
				fail "tundra failed ($?):\n$output" unless 0 == $?;
				expect_contents "t2-output/foo-bar-debug-default/n1.txt", "alpha:beta\n";
				expect_contents "t2-output/foo-bar-debug-default/n2.txt", "alpha:beta\n";
				expect_contents "t2-output/foo-bar-debug-default/n3.txt", "gamma:delta\n";
				expect_contents "t2-output/foo-bar-debug-default/n4.txt", "parent_a:\n";

				# Verify t2-inspect reports exactly 2 deduplicated env blocks (n1+n2 share one, n3 has one, n4 has none).
				my ($vol, $dir, $file) = File::Spec->splitpath($TundraTest::tundra_path);
				my $exe_suffix = ($file =~ /(\.[^.]+)$/) ? $1 : "";
				my $inspect = ($vol eq "" && $dir eq "")
					? "t2-inspect$exe_suffix"
					: File::Spec->catpath($vol, $dir, "t2-inspect$exe_suffix");
				my $dag_file = File::Spec->catfile($TundraTest::testdir, ".tundra2.dag");
				my $dump = `"$inspect" "$dag_file" 2>&1`;
				fail "t2-inspect failed ($?):\n$dump" unless 0 == $?;
				fail "expected 'env block count: 2' in t2-inspect output:\n$dump"
					unless $dump =~ /env block count: 2\b/;
			});
		},
	],
};
