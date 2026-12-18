
# Tundra keeps its DAG, build state, scan cache and digest cache in files
# alongside the build. They are all caches: if one is damaged (for example
# left empty by a crash or a full disk), the next build must still work.

my $build_file = <<END;
local native = require 'tundra.native'
require 'tundra.syntax.testsupport'
Build {
	Configs = {
		Config {
			Name = "foo-bar",
			DefaultOnHost = { native.host_platform },
		}
	},
	Units = function()
		UpperCaseFile {
			Name = "foo",
			InputFile = "test.input",
			OutputFile = "\$(OBJECTDIR)/test.output",
		}
		Default "foo"
	end,
}
END

sub uppercase {
	my $s = shift;
	$s =~ tr/a-z/A-Z/;
	return $s;
}

sub damage_and_rebuild($$) {
	my ($state_file, $damage) = @_;

	my $files = {
		"tundra.lua" => $build_file,
		"test.input" => "first input",
	};

	with_sandbox($files, sub {
		run_tundra('foo-bar');
		expect_output_contents 'test.output', uppercase("first input");

		&$damage($state_file);

		update_file('test.input', "second input");
		run_tundra('foo-bar');
		expect_output_contents 'test.output', uppercase("second input");

		# The build after that must work too (the damaged file has been replaced).
		update_file('test.input', "third input");
		run_tundra('foo-bar');
		expect_output_contents 'test.output', uppercase("third input");
	});
}

my $make_empty = sub {
	my $fn = shift;
	update_file($fn, "");
};

my @procs;
foreach my $fn ('.tundra2.dag', '.tundra2.state', '.tundra2.scancache', '.tundra2.digestcache') {
	push @procs, "Empty $fn" => sub { damage_and_rebuild($fn, $make_empty); };
}

deftest {
	name => "Damaged state files",
	procs => \@procs,
};
