
# When MaxExpensiveJobs is reached, an expensive node that is ready to run
# waits for a free slot. If the build stops while it waits (here: another
# expensive job fails), its action never ran, so the next build must still
# run it. Tundra used to record it as built with its new input signature,
# leaving its old output in place and treating it as up to date.

use File::Spec;

my $build_file = <<END;
local native = require 'tundra.native'
local nodegen = require 'tundra.nodegen'
local depgraph = require 'tundra.depgraph'

local mt = nodegen.create_eval_subclass {}

function mt:create_dag(env, data, deps)
	return depgraph.make_node {
		Env          = env,
		Label        = "Job \$(@)",
		Action       = data.Action,
		InputFiles   = { data.InputFile },
		OutputFiles  = { data.OutputFile },
		Dependencies = deps,
		Expensive    = data.Expensive,
	}
end

nodegen.add_evaluator("Job", mt, {
	Name       = { Type = "string", Required = true },
	InputFile  = { Type = "string", Required = true },
	OutputFile = { Type = "string", Required = true },
	Action     = { Type = "string", Required = true },
	Expensive  = { Type = "boolean" },
})

Build {
	Options = {
		MaxExpensiveJobs = 1,
	},
	Configs = {
		Config {
			Name = "foo-bar",
			DefaultOnHost = { native.host_platform },
		}
	},
	Units = function()
		-- Holds the only expensive slot for a while, then fails if its input says so.
		Job {
			Name = "slow",
			InputFile = "slow.input",
			OutputFile = "\$(OBJECTDIR)/slow.output",
			Action = "sleep 1 && grep -q ok \$(<) && cp \$(<) \$(@)",
			Expensive = true,
		}
		-- Delays "victim" so that "slow" is sure to hold the slot when "victim" is ready.
		Job {
			Name = "gate",
			InputFile = "gate.input",
			OutputFile = "\$(OBJECTDIR)/gate.output",
			Action = "sleep 0.3 && cp \$(<) \$(@)",
		}
		Job {
			Name = "victim",
			InputFile = "victim.input",
			OutputFile = "\$(OBJECTDIR)/victim.output",
			Action = "tr a-z A-Z < \$(<) > \$(@)",
			Expensive = true,
			Depends = { "gate" },
		}
		Default "slow"
		Default "victim"
	end,
}
END

sub uppercase {
	my $s = shift;
	$s =~ tr/a-z/A-Z/;
	return $s;
}

# Like run_tundra, but returns the exit status rather than failing on error.
# Runs with -q: with annotations on, a job waits to take the terminal before
# it can finish, so "gate" would not finish until "slow" had, and "victim"
# would never be left waiting for the expensive slot.
sub run_tundra_status() {
	my $cmdline = "$TundraTest::tundra_path -q -j 4 -C $TundraTest::testdir foo-bar";
	my $output = `$cmdline 2>&1`;
	print $output if $TundraTest::DEBUG;
	return $?;
}

my $objdir = "t2-output/foo-bar-debug-default";

sub run_test() {
	my $files = {
		"tundra.lua" => $build_file,
		"slow.input" => "ok 1\n",
		"gate.input" => "gate 1\n",
		"victim.input" => "victim one\n",
	};

	with_sandbox($files, sub {
		fail "initial build failed" unless 0 == run_tundra_status();
		expect_contents "$objdir/victim.output", uppercase("victim one\n");

		# "slow" fails while "victim" waits for the expensive slot.
		update_file('slow.input', "fail\n");
		update_file('gate.input', "gate 2\n");
		update_file('victim.input', "victim two\n");
		fail "build with failing job succeeded" if 0 == run_tundra_status();

		# Once "slow" is fixed, "victim" must be rebuilt from its new input.
		update_file('slow.input', "ok 2\n");
		fail "build after fixing job failed" unless 0 == run_tundra_status();
		expect_contents "$objdir/victim.output", uppercase("victim two\n");
	});
}

deftest {
	name => "Interrupted expensive jobs",
	procs => [
		"Waiting expensive job is rebuilt after a failed build" => \&run_test,
	],
};
