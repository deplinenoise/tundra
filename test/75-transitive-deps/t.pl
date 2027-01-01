# Transitive static library, ObjGroup, and ExternalLibrary dependency and
# Propagate propagation, topological linker ordering, link boundaries, and
# cycle detection (issue #44).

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

sub run_built_exe($) {
	my $rel = shift;
	my $outdir = File::Spec->catdir($TundraTest::testdir, $TundraTest::curr_output_dir);
	my $exe = File::Spec->catfile($outdir, $rel);
	fail "built executable $exe not found" unless -x $exe;
	local $ENV{LD_LIBRARY_PATH} = defined $ENV{LD_LIBRARY_PATH}
		? "$outdir:$ENV{LD_LIBRARY_PATH}"
		: $outdir;
	my $out = `"$exe" 2>&1`;
	fail "executable $exe failed with exit code $?:\n$out" unless 0 == $?;
	return $out;
}

sub get_node_action($$) {
	my ($dag, $annotation_re) = @_;
	my @blocks = split(/\nnode \d+:\n/, $dag);
	for my $b (@blocks) {
		if ($b =~ /^\s*annotation: ($annotation_re)$/m && $b =~ /^\s*action: (.*)$/m) {
			return $1;
		}
	}
	fail "could not find node matching $annotation_re in DAG:\n$dag";
}

deftest {
	name => "Transitive library dependencies",
	procs => [
		"StaticLibrary chain links in dependency order and propagates Includes/Defines" => sub {
			my $build = <<'END';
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
		StaticLibrary {
			Name = "foo",
			Sources = { "foo.c" },
			Propagate = {
				Includes = { "inc_foo" },
				Defines = { "FROM_FOO=10" },
			},
		}
		StaticLibrary {
			Name = "bar",
			Depends = { "foo" },
			Sources = { "bar.c" },
			Propagate = {
				Includes = { "inc_bar" },
				Defines = { "FROM_BAR=20" },
			},
		}
		Program {
			Name = "qux",
			Depends = { "bar" },
			Sources = { "qux.c" },
		}
		Default "qux"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua"     => $build,
				"inc_foo/foo.h"  => "int foo_fn(void);\n",
				"inc_bar/bar.h"  => "int bar_fn(void);\n",
				"foo.c"          => "int foo_fn(void) { return 7; }\n",
				"bar.c"          => "#include \"foo.h\"\nint bar_fn(void) { return foo_fn() + FROM_FOO; }\n",
				"qux.c"          => "#include \"foo.h\"\n#include \"bar.h\"\nint main(void) { return (bar_fn() + FROM_FOO + FROM_BAR) == 47 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'qux';
				my $action = get_node_action(inspect_dag(), qr/Program .*qux/);
				my $bar_pos = index($action, 'libbar.a');
				my $foo_pos = index($action, 'libfoo.a');
				fail "expected libbar.a before libfoo.a in link action:\n$action"
					unless $bar_pos >= 0 && $foo_pos > $bar_pos;
			});
		},

		"Diamond static library dependency links shared base once after both dependents" => sub {
			my $build = <<'END';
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
		StaticLibrary {
			Name = "liba",
			Sources = { "a.c" },
			Propagate = { Defines = { "HAS_A=1" } },
		}
		StaticLibrary {
			Name = "libb",
			Depends = { "liba" },
			Sources = { "b.c" },
		}
		StaticLibrary {
			Name = "libc",
			Depends = { "liba" },
			Sources = { "c.c" },
		}
		Program {
			Name = "app",
			Depends = { "libb", "libc" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"a.c"        => "int a_val(void) { return 3; }\n",
				"b.c"        => "extern int a_val(void); int b_val(void) { return a_val() + 10; }\n",
				"c.c"        => "extern int a_val(void); int c_val(void) { return a_val() + 20; }\n",
				"main.c"     => "extern int b_val(void); extern int c_val(void);\nint main(void) { return (b_val() + c_val() + HAS_A) == 37 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
				my $action = get_node_action(inspect_dag(), qr/Program .*app/);
				my @a_matches = ($action =~ /libliba\.a/g);
				fail "expected libliba.a exactly once in link action, got " . scalar(@a_matches) . ":\n$action"
					unless scalar(@a_matches) == 1;
				my $b_pos = index($action, 'liblibb.a');
				my $c_pos = index($action, 'liblibc.a');
				my $a_pos = index($action, 'libliba.a');
				fail "expected liblibb.a, liblibc.a, then libliba.a in link action:\n$action"
					unless $b_pos >= 0 && $c_pos > $b_pos && $a_pos > $c_pos;
			});
		},

		"ExternalLibrary chain propagates flags and Libs transitively" => sub {
			my $build = <<'END';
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
		ExternalLibrary {
			Name = "ext_base",
			Propagate = {
				Defines = { "EXT_BASE=5" },
				Libs = { "m" },
			},
		}
		ExternalLibrary {
			Name = "ext_mid",
			Depends = { "ext_base" },
			Propagate = {
				Defines = { "EXT_MID=6" },
			},
		}
		Program {
			Name = "app",
			Depends = { "ext_mid" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"main.c"     => "#include <math.h>\nint main(void) { volatile double x = 9.0; return ((int)sqrt(x) + EXT_BASE + EXT_MID) == 14 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
			});
		},

		"ObjGroup archived into StaticLibrary is not double-linked into Program, while nested ObjGroups link" => sub {
			my $build = <<'END';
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
		ObjGroup {
			Name = "lib_objs",
			Sources = { "in_lib.c" },
		}
		StaticLibrary {
			Name = "wrapper",
			Depends = { "lib_objs" },
			Sources = { "wrap.c" },
		}
		ObjGroup {
			Name = "g1",
			Sources = { "g1.c" },
		}
		ObjGroup {
			Name = "g2",
			Depends = { "g1" },
			Sources = { "g2.c" },
		}
		Program {
			Name = "app",
			Depends = { "wrapper", "g2" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"in_lib.c"   => "int in_lib_fn(void) { return 4; }\n",
				"wrap.c"     => "extern int in_lib_fn(void); int wrap_fn(void) { return in_lib_fn() + 1; }\n",
				"g1.c"       => "int g1_fn(void) { return 2; }\n",
				"g2.c"       => "extern int g1_fn(void); int g2_fn(void) { return g1_fn() + 3; }\n",
				"main.c"     => "extern int wrap_fn(void); extern int g2_fn(void); int main(void) { return (wrap_fn() + g2_fn()) == 10 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
				my $action = get_node_action(inspect_dag(), qr/Program .*app/);
				fail "in_lib.o should not be linked directly into app:\n$action"
					if $action =~ /in_lib-c-/;
			});
		},

		"SharedLibrary is a link boundary while StaticLibrary -> SharedLibrary propagates" => sub {
			my $build = <<'END';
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
		StaticLibrary {
			Name = "priv_static",
			Env = { CCOPTS = { "-fPIC" } },
			Sources = { "priv.c" },
			Propagate = { Defines = { "PRIV_LEAKED=1" } },
		}
		SharedLibrary {
			Name = "mysh",
			Depends = { "priv_static" },
			Env = { CCOPTS = { "-fPIC" } },
			Sources = { "sh.c" },
			Propagate = { Defines = { "FROM_SH=1" } },
		}
		StaticLibrary {
			Name = "wrap_sh",
			Depends = { "mysh" },
			Sources = { "wrap.c" },
		}
		Program {
			Name = "app",
			Depends = { "wrap_sh" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"priv.c"     => "int priv_fn(void) { return 11; }\n",
				"sh.c"       => "extern int priv_fn(void); int sh_fn(void) { return priv_fn() + 2; }\n",
				"wrap.c"     => "extern int sh_fn(void); int wrap_fn(void) { return sh_fn() + FROM_SH; }\n",
				"main.c"     => "#ifdef PRIV_LEAKED\n#error \"priv_static leaked across SharedLibrary boundary\"\n#endif\nextern int wrap_fn(void); int main(void) { return wrap_fn() == 14 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
				my $action = get_node_action(inspect_dag(), qr/Program .*app/);
				fail "libpriv_static.a leaked past SharedLibrary boundary:\n$action"
					if $action =~ /libpriv_static\.a/;
			});
		},

		"Unit-level Config filter blocks transitive dependency and Propagate leakage" => sub {
			my $build = <<'END';
local native = require 'tundra.native'
Build {
	Configs = {
		Config {
			Name = "foo-gcc",
			SupportedHosts = { native.host_platform },
			Tools = { "gcc" },
		},
		Config {
			Name = "other-gcc",
			SupportedHosts = { native.host_platform },
			Tools = { "gcc" },
		},
	},
	Units = function()
		StaticLibrary {
			Name = "secret",
			Sources = { "secret.c" },
			Propagate = { Defines = { "SECRET_LEAKED=1" } },
		}
		StaticLibrary {
			Name = "other_only",
			Config = "other-gcc-*",
			Depends = { "secret" },
			Sources = { "other.c" },
			Propagate = { Defines = { "OTHER_LEAKED=1" } },
		}
		Program {
			Name = "app",
			Depends = { "other_only" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"secret.c"   => "int secret_fn(void) { return 1; }\n",
				"other.c"    => "int other_fn(void) { return 2; }\n",
				"main.c"     => "#if defined(SECRET_LEAKED) || defined(OTHER_LEAKED)\n#error \"filtered-out unit leaked Propagate\"\n#endif\nint main(void) { return 0; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
				my $action = get_node_action(inspect_dag(), qr/Program .*foo-gcc-debug-default[\/\\]app/);
				fail "libsecret.a leaked from filtered-out other_only:\n$action"
					if $action =~ /libsecret\.a/;
			});
		},

		"Dependency cycle reports a clear error without internal traceback" => sub {
			my $static_cycle = <<'END';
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
		StaticLibrary {
			Name = "liba",
			Depends = { "libb" },
			Sources = { "a.c" },
		}
		StaticLibrary {
			Name = "libb",
			Depends = { "liba" },
			Sources = { "b.c" },
		}
		Default "liba"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $static_cycle,
				"a.c"        => "int a(void) { return 1; }\n",
				"b.c"        => "int b(void) { return 2; }\n",
			}, sub {
				my $output = run_tundra_expect_failure 'foo-gcc-debug';
				fail "unexpected internal Lua traceback:\n$output"
					if $output =~ /tundra Lua traceback|stack traceback:/;
				fail "expected dependency cycle error:\n$output"
					unless $output =~ /dependency cycle involving StaticLibrary/;
			});

			my $shlib_cycle = <<'END';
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
		SharedLibrary {
			Name = "sh1",
			Depends = { "sh2" },
			Sources = { "a.c" },
		}
		SharedLibrary {
			Name = "sh2",
			Depends = { "sh1" },
			Sources = { "b.c" },
		}
		Default "sh1"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $shlib_cycle,
				"a.c"        => "int a(void) { return 1; }\n",
				"b.c"        => "int b(void) { return 2; }\n",
			}, sub {
				my $output = run_tundra_expect_failure 'foo-gcc-debug';
				fail "unexpected internal Lua traceback on SharedLibrary cycle:\n$output"
					if $output =~ /tundra Lua traceback|stack traceback:/;
				fail "expected dependency cycle error on SharedLibrary cycle:\n$output"
					unless $output =~ /dependency cycle involving SharedLibrary/;
			});
		},

		"Reversed Depends order still links dependents before dependencies" => sub {
			my $build = <<'END';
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
		StaticLibrary { Name = "base", Sources = { "base.c" } }
		StaticLibrary { Name = "derived", Depends = { "base" }, Sources = { "derived.c" } }
		Program {
			Name = "app",
			-- Listed in reverse link order on purpose.
			Depends = { "base", "derived" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"base.c"     => "int base_fn(void) { return 5; }\n",
				"derived.c"  => "extern int base_fn(void); int derived_fn(void) { return base_fn() + 3; }\n",
				"main.c"     => "extern int derived_fn(void); int main(void) { return derived_fn() == 8 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
				my $action = get_node_action(inspect_dag(), qr/Program .*app/);
				my $derived_pos = index($action, 'libderived.a');
				my $base_pos = index($action, 'libbase.a');
				fail "expected libderived.a before libbase.a:\n$action"
					unless $derived_pos >= 0 && $base_pos > $derived_pos;
			});
		},

		"ExternalLibrary -> ObjGroup and Program -> { ObjGroup, StaticLibrary -> ObjGroup }" => sub {
			my $build = <<'END';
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
		ObjGroup { Name = "ext_objs", Sources = { "ext_obj.c" } }
		ExternalLibrary { Name = "ext_wrap", Depends = { "ext_objs" } }

		ObjGroup { Name = "shared_objs", Sources = { "shared_obj.c" } }
		StaticLibrary { Name = "lib_with_objs", Depends = { "shared_objs" }, Sources = { "lib_src.c" } }

		Program {
			Name = "app",
			Depends = { "ext_wrap", "shared_objs", "lib_with_objs" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua"   => $build,
				"ext_obj.c"    => "int ext_obj_fn(void) { return 2; }\n",
				"shared_obj.c" => "int shared_obj_fn(void) { return 3; }\n",
				"lib_src.c"    => "extern int shared_obj_fn(void); int lib_src_fn(void) { return shared_obj_fn() + 4; }\n",
				"main.c"       => "extern int ext_obj_fn(void); extern int lib_src_fn(void); int main(void) { return (ext_obj_fn() + lib_src_fn()) == 9 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
			});
		},

		"Closer Propagate.ReplaceEnv overrides deeper Propagate.ReplaceEnv" => sub {
			my $build = <<'END';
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
		StaticLibrary {
			Name = "base",
			Sources = { "base.c" },
			Propagate = {
				ReplaceEnv = { MY_FLAG = "-DFROM_REPLACE=1" },
			},
		}
		StaticLibrary {
			Name = "mid",
			Depends = { "base" },
			Sources = { "mid.c" },
			Propagate = {
				ReplaceEnv = { MY_FLAG = "-DFROM_REPLACE=2" },
				Env = { CCOPTS = { "$(MY_FLAG)" } },
			},
		}
		Program {
			Name = "app",
			Depends = { "mid" },
			Sources = { "main.c" },
		}
		Default "app"
	end,
	Variants = { "debug" },
}
END
			with_sandbox({
				"tundra.lua" => $build,
				"base.c"     => "int b(void) { return 1; }\n",
				"mid.c"      => "int m(void) { return 2; }\n",
				"main.c"     => "int main(void) { return FROM_REPLACE == 2 ? 0 : 1; }\n",
			}, sub {
				run_tundra 'foo-gcc';
				run_built_exe 'app';
			});
		},
	],
};
