
# Tundra keeps its DAG, build state, scan cache and digest cache in files
# alongside the build. They are all caches: if one is damaged (for example
# left empty or cut short by a crash or a full disk), the next build must
# still work, and a file that was cut short must be recognised as such.

use File::Spec;

# A rule with an include scanner, so that the build writes a scan cache too.
my $build_file = <<END;
local native = require 'tundra.native'
local nodegen = require 'tundra.nodegen'
local depgraph = require 'tundra.depgraph'
local scanner = require 'tundra.scanner'

local mt = nodegen.create_eval_subclass {}

function mt:create_dag(env, data, deps)
	return depgraph.make_node {
		Env          = env,
		Label        = "UpperCase \$(@)",
		Action       = "tr a-z A-Z < \$(<) > \$(@)",
		InputFiles   = { data.InputFile },
		OutputFiles  = { data.OutputFile },
		Dependencies = deps,
		Scanner      = scanner.make_cpp_scanner({ "." }),
	}
end

nodegen.add_evaluator("UpperCase", mt, {
	Name       = { Type = "string", Required = true },
	InputFile  = { Type = "string", Required = true },
	OutputFile = { Type = "string", Required = true },
})

Build {
	Configs = {
		Config {
			Name = "foo-bar",
			DefaultOnHost = { native.host_platform },
		}
	},
	Units = function()
		UpperCase {
			Name = "foo",
			InputFile = "test.input",
			OutputFile = "\$(OBJECTDIR)/test.output",
		}
		Default "foo"
	end,
}
END

my $objdir = "t2-output/foo-bar-debug-default";

sub uppercase {
	my $s = shift;
	$s =~ tr/a-z/A-Z/;
	return $s;
}

sub input_text($) {
	my $what = shift;
	return "#include \"header.h\"\n$what input\n";
}

# Like run_tundra, but returns tundra's output, failing if the build fails.
sub run_tundra_output() {
	my $cmdline = "$TundraTest::tundra_path -C $TundraTest::testdir foo-bar";
	my $output = `$cmdline 2>&1`;
	fail "tundra failed with result code $?:\n$output" unless 0 == $?;
	return $output;
}

sub damage_and_rebuild($$) {
	my ($state_file, $damage) = @_;

	my $files = {
		"tundra.lua" => $build_file,
		"header.h" => "/* scanned for includes */\n",
		"test.input" => input_text("first"),
	};

	with_sandbox($files, sub {
		run_tundra_output();
		expect_contents "$objdir/test.output", uppercase(input_text("first"));

		my $path = File::Spec->catfile($TundraTest::testdir, $state_file);
		fail "the build didn't write $state_file" unless -e $path;

		my ($expected_message, $unexpected_message) = &$damage($state_file, $path);

		update_file('test.input', input_text("second"));
		my $output = run_tundra_output();
		expect_contents "$objdir/test.output", uppercase(input_text("second"));

		if (defined $expected_message) {
			fail "expected \"$expected_message\" in the output of the build:\n$output"
				unless index($output, $expected_message) >= 0;
		}
		if (defined $unexpected_message) {
			fail "didn't expect \"$unexpected_message\" in the output of the build:\n$output"
				if index($output, $unexpected_message) >= 0;
		}

		# The build after that must work too (the damaged file has been replaced).
		update_file('test.input', input_text("third"));
		run_tundra_output();
		expect_contents "$objdir/test.output", uppercase(input_text("third"));
	});
}

my $make_empty = sub {
	my ($fn, $path) = @_;
	update_file($fn, "");
	return undef;
};

# Keep the header (which looks valid) but cut off the rest, as an interrupted
# write or a full disk would.
my $truncate = sub {
	my ($fn, $path) = @_;
	my $size = -s $path;
	truncate($path, int($size / 2)) or fail "couldn't truncate $path: $!";
	return "$fn: file is incomplete";
};

# Make the file look like one written by an older version of tundra: a
# different magic number and no trailer. Such files are expected after an
# upgrade, so they must be replaced without a warning.
my $old_version = sub {
	my ($fn, $path) = @_;
	my $trailer_size = 16;
	open(my $fh, '+<:raw', $path) or fail "couldn't open $path: $!";
	my $magic;
	read($fh, $magic, 4) == 4 or fail "couldn't read $path";
	seek($fh, 0, 0);
	print $fh pack('V', unpack('V', $magic) ^ 1);
	close($fh) or fail "couldn't write $path: $!";
	truncate($path, (-s $path) - $trailer_size) or fail "couldn't truncate $path: $!";
	return (undef, "incomplete");
};

my @procs;
foreach my $fn ('.tundra2.dag', '.tundra2.state', '.tundra2.scancache', '.tundra2.digestcache') {
	push @procs, "Empty $fn" => sub { damage_and_rebuild($fn, $make_empty); };
	push @procs, "Truncated $fn" => sub { damage_and_rebuild($fn, $truncate); };
	push @procs, "Old-version $fn" => sub { damage_and_rebuild($fn, $old_version); };
}

deftest {
	name => "Damaged state files",
	procs => \@procs,
};
