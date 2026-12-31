module vcheck

import json2
import os
import native
import vbuild

const mi_start = ['-break-insert -t ' + vbuild.entry_fn, '-exec-run']
const mi_continue = '-exec-continue'

fn console(command string) string {
	return '-interpreter-exec console ' + json2.encode(command)
}

fn run_mi(program string, commands []string, expected []string) ! {
	output := native.probe(program, commands)!
	mut pos := 0
	for original in expected {
		part := original.replace(', ', ',').replace(': ', ':')
		found := output.replace(', ', ',').replace(': ', ':').index_after_(part, pos)
		if found < 0 {
			return error('Missing ${part}\n${output[if output.len > 2600 {
				output.len - 2600
			} else {
				0
			}..]}')
		}
		pos = found + part.len
	}
	println('PASS ${os.file_name(program)} ${expected.join(' | ')}')
}

fn check_mi() ! {
	steps_exe := 'fixtures/steps/.build/steps' + vbuild.exe_ext
	probe_exe := 'fixtures/probe/.build/probe' + vbuild.exe_ext
	nested_exe := 'fixtures/nested/.build/nested' + vbuild.exe_ext
	run_mi(steps_exe, ['-break-insert steps.v:5', '-exec-run', '-exec-next', '-exec-step',
		'-stack-list-frames', mi_continue],
		['line="5"', 'end-stepping-range', 'line="6"', 'end-stepping-range', 'func="twice"', 'line="2"',
			'^done,stack=', 'func="test_steps"', 'exited-normally'])!

	run_mi(probe_exe, ['-break-insert probe.v:11', '-exec-run', console('vshow c'),
		mi_continue],
		['line="11"', 'c []Item = [{"name": "xy"}]', 'exited-normally'])!

	mut probe := mi_start.clone()
	probe << [console('vbreak 11'), mi_continue]
	for name in ['a', 'b', 'c', 'x'] {
		probe << console('vshow ${name}')
	}
	probe << [console('set variable a.element_size = 1'), console('vshow a'),
		console('set variable a.element_size = 8'), mi_continue]
	run_mi(probe_exe, probe, ['a []int = [3, 4]',
		'b []string = ["abc", "def"]', 'c []Item = [{"name": "xy"}]', 'not initialized',
		'incompatible array layout', 'exited-normally'])!

	mut nested := mi_start.clone()
	nested << [console('vbreak 3'), mi_continue, console('vshow rows'), mi_continue]
	run_mi(nested_exe, nested, ['rows [][]int = [[1, 2], [3, 4]]', 'exited-normally'])!

	dir := scratch_dir('stale')!
	program := os.join_path(dir, 'copy' + vbuild.exe_ext)
	defer {
		os.rm(program + '.json') or {}
		os.rm(program) or {}
		os.rmdir(dir) or {}
	}
	os.cp(steps_exe, program)!
	os.cp(probe_exe + '.json', program + '.json')!
	mut stale := mi_start.clone()
	stale << [console('vshow a'), mi_continue]
	native.probe(program, stale) or {
		contains(err.msg(), 'stale metadata')!
		println('PASS stale metadata')
		return
	}
	return error('accepted stale metadata')
}
