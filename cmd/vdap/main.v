module main

import os
import v.driver
import v.gen.c as cgen
import vbuild
import native
import vcheck
import vhover
import vtrace

fn main() {
	if os.getenv('VEXE') == @VEXE { os.unsetenv('VEXE') }
	mode := os.args[1] or { 'debug' }
	match mode {
		'--vdap-cc' {
			if cgen.vdap_version() != 1 { panic('Incompatible VDAP generator') }
			os.setenv('VEXE', os.find_abs_path_of_executable('v')!, true)
			driver.run(os.args[2..])
		}
		'build' { vbuild.run(os.args[2..]) or { eprintln(err); exit(1) } }
		// Zed always passes this flag when starting its GDB adapter.
		'debug', 'dap', '-i=dap' {
			if mode == 'debug' && os.args.len > 2 {
				debug_target(os.args[2..])!
			} else {
				native.run()!
			}
		}
		'test' { vcheck.run() }
		'hover' { vhover.run() }
		'trace' { vtrace.run()! }
		else {
			eprintln('vdap build | debug | dap | hover | test | lines | trace')
			exit(2)
		}
	}
}

fn debug_target(args []string) ! {
	target := os.real_path(args[0])
	mut program := target
	if os.is_dir(target) || !target.to_lower().ends_with('.exe') {
		vbuild.run([target])!
		program = vbuild.output_path(target)
	}
	mut gdb := os.new_process(os.find_abs_path_of_executable('gdb')!)
	defer { gdb.close() }
	if os.is_dir(target) { gdb.set_work_folder(target) }
	gdb.set_args(native.terminal_options(program, args[1..])!)
	gdb.wait()
	if gdb.code != 0 { return error('GDB exited with status ${gdb.code}') }
}
