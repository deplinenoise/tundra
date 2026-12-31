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
	],
};
