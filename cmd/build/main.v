module main

import os
import rand

// The private search path only exists while building the adapter. All other
// modules (including the target's standard library) come from V itself.
fn main() {
	build() or {
		eprintln(err)
		exit(1)
	}
}

fn build() ! {
	compiler := os.find_abs_path_of_executable('v')!
	version := os.exec([compiler, 'version'])
	if version.exit_code != 0 || !version.output.contains('172b051') {
		return error('Expected V revision 172b051')
	}
	output := os.args[1] or { $if windows { 'bin/vdap.exe' } $else { 'bin/vdap' } }
	os.mkdir_all(os.dir(output))!
	work := os.join_path(os.getwd(), '.build', 'compiler-' + rand.ulid())
	os.mkdir_all(work)!
	defer { os.rmdir_all(work) or { eprintln(err) } }
	for part in ['transform', 'gen/c', 'parser'] {
		dir := os.join_path(@VEXEROOT, 'vlib', 'v', part)
		dest := os.join_path(work, 'v', part)
		os.mkdir_all(dest)!
		for file in os.ls(dir)! {
			if (!file.ends_with('.v') && !file.ends_with('.h')) || file.ends_with('_test.v') {
				continue
			}
			src := os.join_path(dir, file)
			dst := os.join_path(dest, file)
			if file == 'cleanc.v' && part == 'gen/c' {
				mut cleanc := replace_exact(os.read_file(src)!, 'g.windows_detached_thread_runtime()', 'g.windows_detached_thread_runtime()\n\tg.vdap_thread_runtime()', 2)!
				cleanc = replace_exact(cleanc, 'g.pthread_detached_thread_runtime()', 'g.pthread_detached_thread_runtime()\n\tg.vdap_thread_runtime()', 3)!
				os.write_file(dst, cleanc)!
			} else if file == 'parser.v' {
				insert(src, dst, 'pos:            token.new_pos(p.cur_file_id, name_pos)\n\t\tpayload:',
					'pos:            p.span_to(name_pos)\n\t\tpayload:')!
				// Preserve the loop scope that V normally records only for v fmt.
				span := 'fn (mut p Parser) record_formatter_for_span(id flat.NodeId, start int) flat.NodeId {\n'
				insert(dst, dst, span + '\tif p.prefs.is_fmt && int(id) >= 0 {',
					span + '\tif int(id) >= 0 && (p.prefs.is_fmt || p.a.nodes[int(id)].kind == .for_in_stmt) {')!
			} else if file == 'transform.v' {
				insert(src, dst, 'module transform\n', 'module transform\n\nimport vbuild\n')!
				prepare := '\tt.cache_comptime_param_reflection_metadata()\n\tif want_parallel {'
				insert(dst, dst, prepare, '\tvbuild.write_checked(a, t.tc) or { panic(err) }\n' + prepare)!
				insert(dst, dst, '\t\texpanded := t.transform_stmt(id)\n\t\tt.drain_pending(mut result)\n\t\tresult << expanded',
					os.read_file('compiler/lowering.inc')!.trim_right('\r\n'))!
			} else if file == 'fn.v' && part == 'gen/c' {
				// Instrument only the two production entry points of FlatGen.
				// Function setup is compiler-owned, including in one-line bodies.
				insert(src, dst, '\tg.write_fn_line_directive(node)\n\tif is_entry_main {',
					'\tg.write_fn_line_directive(node)\n\tg.vdap_startup(node)\n\tif is_entry_main {')!
				for arg in ['force_main_console', 'false'] {
					entry := 'g.writeln(g.c_main_declaration(' + arg + '))'
					insert(dst, dst, entry, entry + '\n\tg.vdap_arguments()')!
				}
				marker := "\tg.indent--\n\tg.writeln('}')\n\tg.writeln('')\n"
				tail := '\tg.end_fn_line_directives()\n\tif g.is_live_function(node_id, module_name) {'
				insert(dst, dst, marker + tail, '\tg.vdap_end(node, false)\n' + marker +
					'\tg.vdap_function(fn_start_pos, node, if is_entry_main { if g.target.os == "windows" { "wmain" } else { "main" } } else { generated_fn_name }, false)\n' + tail)!
				script := "\tg.end_fn_line_directives()\n\tif 'main' in g.print_fn_names"
				insert(dst, dst, marker + script,
					'\tif stmts.len > 0 { g.vdap_end(g.a.node(stmts.last().id), true) }\n' + marker +
					'\tif stmts.len > 0 { g.vdap_function(fn_start_pos, g.a.node(stmts.last().id), if g.target.os == "windows" { "wmain" } else { "main" }, true) }\n' + script)!
				instrument_threads(dst)!
			} else {
				os.cp(src, dst)!
			}
		}
	}
	os.cp('compiler/threads.h', os.join_path(work, 'v/gen/c/vdap_threads.h'))!
	os.cp('compiler/arguments.h', os.join_path(work, 'v/gen/c/vdap_arguments.h'))!
	os.cp('compiler/generator.inc', os.join_path(work, 'v/gen/c/vdap.v'))!
	mut args := [compiler, '-path', work + '|@vlib|@vmodules', '-prod']
	$if windows {
		args << ['-cc', 'msvc', '-cflags', '/Od /FS']
	} $else {
		args << ['-cc', 'gcc', '-cflags', '-O0']
	}
	for backend in ['fastc', 'arm64', 'amd64', 'ssa', 'wasm', 'eval'] {
		args << ['-d', 'skip_' + backend]
	}
	args << ['-o', output, 'cmd/vdap']
	result := os.exec(args)
	if result.exit_code != 0 { return error(result.output) }
	println(output)
}

fn insert(src string, dst string, marker string, replacement string) ! {
	content := os.read_file(src)!.replace('\r\n', '\n')
	if content.count(marker) != 1 { return error('Incompatible compiler source: ' + src) }
	os.write_file(dst, content.replace(marker, replacement))!
}
