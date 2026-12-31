module vcheck

import json2
import os
import time
import vbuild

// Expected source locations below come from fixtures/launch, independently of
// the compiler's map. Rebuild from source and then debug the same image again.
fn check_matrix(root string) ! {
	backends := $if windows { ['tcc', 'gcc', 'msvc'] } $else { ['gcc'] }
	for cc in backends {
		check_backend(root, cc) or { return error(cc + ': ' + err.msg()) }
	}
}

fn check_backend(root string, cc string) ! {
	dir := scratch_dir('launch ' + cc)!
	defer { os.rmdir_all(dir) or {} }
	os.mkdir(os.join_path(dir, 'calc'))!
	for path in ['main.v', 'calc/adjust.v'] {
		os.cp(os.join_path(root, 'fixtures', 'launch', path), os.join_path(dir, path))!
	}
	linker := match cc {
		'gcc' {
			$if windows { '-Wl,--no-insert-timestamp' } $else { '-Wl,--as-needed' }
		}
		'msvc' { '-Wl,/INCREMENTAL:NO' }
		else { '-luser32' }
	}
	project := '.build/debug project' + vbuild.exe_ext
	flags := ['-cc', cc, '-d', 'extra', '-d', 'double', '-ldflags', linker, '-o', project]
	check_step_route(dir, flags, cc)!
	check_missing_input(dir, project)!
	// A standalone file must include imported modules but not its siblings.
	os.write_file(os.join_path(dir, 'unrelated.v'), 'module main\nfn main() {}\n')!
	image := '.build/debug file' + vbuild.exe_ext
	check_file_route(dir, ['-cc', cc, '-d', 'extra', '-o', image])!
	check_rebuilt_module(dir, image)!
	os.cp(os.join_path(root, 'fixtures', 'launch', 'script', 'demo.v'), os.join_path(dir, 'demo.v'))!
	os.cp(os.join_path(root, 'fixtures', 'launch', 'methods', 'entry.v'), os.join_path(dir, 'entry.v'))!
	check_script(dir, cc)!
	check_methods(dir, cc)!
	println('PASS ' + cc + ' project, file, arguments, stepping, breakpoints, exit, stale module, script and methods')
}

fn (mut s Session) launch_fixture(dir string, program string, flags []string, args []string, entry bool) ! {
	s.initialize()!
	s.event('initialized')!
	s.call('launch', {
		'cwd':         json2.Any(dir)
		'program':     json2.Any(program)
		'buildArgs':   json2.Any(flags.map(json2.Any(it)))
		'args':        json2.Any(args.map(json2.Any(it)))
		'vStopAtMain': json2.Any(entry)
	})!
}

fn (mut s Session) at(dir string, file string, owner string, line int, reason string) !Stop {
	stop := s.stop('')!
	path := stop.frame.object('source').text('path')
	label := file + ':' + line.str()
	equal(os.real_path(path), os.real_path(os.join_path(dir, file)), label + ' source')!
	equal(stop.name(), owner, label + ' function')!
	equal(stop.line(), line, label + ' line')!
	equal(stop.event.text('reason'), reason, label + ' reason')!
	expect(stop.event.flag('allThreadsStopped'), label + ' expected all-stop')!
	ids := stop.event.list('hitBreakpointIds')
	equal(ids.len, if reason == 'breakpoint' { 1 } else { 0 }, label + ' breakpoint count')!
	return stop
}

fn (mut s Session) check_value(stop Stop, name string, expected string) ! {
	label := stop.name() + ':' + stop.line().str() + ' ' + name
	equal(named(stop.locals, name)!.text('value'), expected, label + ' local')!
	equal(s.evaluate('hover', name, stop.frame.number('id'))!.text('result'), expected, label + ' hover')!
}

fn (mut s Session) check_exit(code int, first_line string) ! {
	equal(s.event('exited')!.number('exitCode'), code, 'process exit code')!
	s.event('terminated')!
	equal(s.stdout.split_into_lines()[0] or { '' }, first_line, 'program stdout')!
	s.disconnect_debuggee()!
}

// The $if branches depend on two separate -d options. Values that look
// like compiler options in args must arrive unchanged, even after "".
fn check_step_route(dir string, flags []string, cc string) ! {
	mut s := open_session(dir, 120 * time.second)!
	defer { s.close() }
	args := ['3330', 'two words', '', '-cc', 'tcc', '-d', 'C:\\my data\\end\\', '3 "hi"',
		'ação 🌊 水', '~0022', '<in> & |', 'last']
	s.launch_fixture(dir, '.', flags, args, true)!
	s.call('configurationDone', {})!
	mut tid := 0
	for line in [7, 11, 12, 13, 15, 18, 20] {
		stop := s.at(dir, 'main.v', vbuild.entry_fn, line, if line == 7 { 'entry' } else { 'step' })!
		if line == 7 { tid = stop.thread }
		equal(stop.thread, tid, 'main thread')!
		s.check_value(stop, 'value', if line <= 11 { uninitialized } else { '3330' })!
		if line in [15, 18, 20] {
			s.check_value(stop, 'delta', if line == 15 { '1' } else if line == 18 { '5' } else { '10' })!
		}
		if line == 20 {
			s.check_value(stop, 'total', uninitialized)!
			children := s.variables(named(stop.locals, 'args')!)!
			equal(children.len, args.len - 1, 'runtime argument count')!
			for i, expected in args[1..] {
				expr := '[' + i.str() + ']'
				equal(named(children, expr)!.text('value'), json2.encode(expected), 'argument ' + expr)!
				hover := s.evaluate('hover', 'args' + expr, stop.frame.number('id'))!
				equal(hover.text('result'), json2.encode(expected), 'hover argument ' + expr)!
			}
		}
		s.move(if line == 20 { 'stepIn' } else { 'next' }, tid)!
	}
	for line in [4, 7, 8] {
		stop := s.at(dir, 'calc/adjust.v', 'calc__adjust', line, 'step')!
		equal(stop.thread, tid, 'callee thread')!
		s.check_value(stop, 'value', '3330')!
		s.check_value(stop, 'delta', '10')!
		s.check_value(stop, 'result', if line == 8 { '3340' } else { uninitialized })!
		s.move('next', tid)!
	}
	// GCC emits an additional stop for each loop condition, including the
	// final false comparison. All backends must execute the body three times.
	route := if cc == 'gcc' { [21, 22, 23, 22, 23, 22, 23, 22, 25, 26] } else { [21, 22, 23, 23, 23, 25, 26] }
	mut passes := 0
	for line in route {
		stop := s.at(dir, 'main.v', vbuild.entry_fn, line, 'step')!
		s.check_value(stop, 'total', '3340')!
		s.check_value(stop, 'sum', if line == 21 { uninitialized } else { ['0', '3340', '6681', '10023'][passes] })!
		if line == 23 {
			s.check_value(stop, 'index', passes.str())!
			passes++
		} else {
			expect(stop.locals.all(Object(it.as_map()).text('name') != 'index'), 'loop binding escaped its scope')!
		}
		s.move('next', tid)!
	}
	equal(passes, 3, 'loop iterations')!
	s.check_exit(0, '10023')!
}

fn check_missing_input(dir string, image string) ! {
	mut s := open_session(dir, 30 * time.second)!
	defer { s.close() }
	s.launch_fixture(dir, image, [], [], true)!
	s.call('configurationDone', {})!
	for line in [7, 8, 9] {
		stop := s.at(dir, 'main.v', vbuild.entry_fn, line, if line == 7 { 'entry' } else { 'step' })!
		s.check_value(stop, 'value', uninitialized)!
		s.move('next', stop.thread)!
	}
	s.check_exit(42, 'missing input')!
}

fn check_file_route(dir string, flags []string) ! {
	mut s := open_session(dir, 120 * time.second)!
	defer { s.close() }
	s.launch_fixture(dir, 'main.v', flags, ['-5'], false)!
	mut requests := []json2.Any{}
	for line in [15, 18, 23, 25, 27] {
		requests << json2.Any({'line': json2.Any(line)})
	}
	response := s.call('setBreakpoints', {
		'source':      json2.Any({'path': json2.Any(os.join_path(dir, 'main.v'))})
		'breakpoints': json2.Any(requests)
	})!
	mut ids := map[int]int{}
	points := response.list('breakpoints')
	equal(points.len, requests.len, 'breakpoint replies')!
	for i, line in [15, 18, 23, 25, 27] {
		point := item(points, i)!
		equal(point.flag('verified'), line !in [18, 27], 'verified main.v:' + line.str())!
		if point.flag('verified') {
			equal(point.number('line'), line, 'no breakpoint drift')!
			ids[line] = point.number('id')
		}
	}
	s.breakpoints(os.join_path(dir, 'calc', 'adjust.v'), [5])!
	s.call('configurationDone', {})!
	first := s.at(dir, 'main.v', vbuild.entry_fn, 15, 'breakpoint')!
	equal(first.event.list('hitBreakpointIds')[0].int(), ids[15], 'active define breakpoint')!
	s.check_value(first, 'value', '-5')!
	s.move('continue', first.thread)!
	branch := s.at(dir, 'calc/adjust.v', 'calc__adjust', 5, 'breakpoint')!
	s.check_value(branch, 'value', '-5')!
	s.check_value(branch, 'delta', '5')!
	s.move('stepOut', branch.thread)!
	call := s.at(dir, 'main.v', vbuild.entry_fn, 20, 'step')!
	s.check_value(call, 'total', uninitialized)!
	s.move('next', call.thread)!
	assigned := s.at(dir, 'main.v', vbuild.entry_fn, 21, 'step')!
	s.check_value(assigned, 'total', '5')!
	s.move('continue', assigned.thread)!
	for i, line in [23, 23, 23, 25] {
		stop := s.at(dir, 'main.v', vbuild.entry_fn, line, 'breakpoint')!
		equal(stop.event.list('hitBreakpointIds')[0].int(), ids[line], 'repeated breakpoint id')!
		s.check_value(stop, 'sum', ['0', '5', '11', '18'][i])!
		if line == 23 { s.check_value(stop, 'index', i.str())! }
		s.move('continue', stop.thread)!
	}
	s.check_exit(0, '18')!
}

fn check_rebuilt_module(dir string, image string) ! {
	os.write_file(os.join_path(dir, 'calc', 'adjust.v'), 'module calc\n')!
	mut s := open_session(dir, 30 * time.second)!
	defer { s.close() }
	s.launch_fixture(dir, image, [], [], false) or {
		contains(err.msg(), 'stale project metadata')!
		return
	}
	return error('Accepted stale debug information for an imported file')
}

// A script has no explicit fn main. The array loop introduces overlapping
// lifetimes in MSVC's symbols. Both bindings must be visible on each hit.
fn check_script(dir string, cc string) ! {
	mut s := open_session(dir, 90 * time.second)!
	defer { s.close() }
	s.launch_fixture(dir, 'demo.v', ['-cc', cc], ['abc', 'de', 'f'], true)!
	s.breakpoints(os.join_path(dir, 'demo.v'), [6, 8])!
	s.call('configurationDone', {})!
	first := s.at(dir, 'demo.v', vbuild.entry_fn, 3, 'entry')!
	s.move('continue', first.thread)!
	for i, word in ['abc', 'de', 'f'] {
		stop := s.at(dir, 'demo.v', vbuild.entry_fn, 6, 'breakpoint')!
		s.check_value(stop, 'count', (3 * i).str())!
		s.check_value(stop, 'index', i.str())!
		s.check_value(stop, 'word', json2.encode(word))!
		s.move('continue', stop.thread)!
	}
	last := s.at(dir, 'demo.v', vbuild.entry_fn, 8, 'breakpoint')!
	s.check_value(last, 'count', '9')!
	expect(last.locals.all(Object(it.as_map()).text('name') !in ['index', 'word']), 'stale loop variable')!
	s.move('next', last.thread)!
	s.check_exit(0, '9')!
}

fn (mut s Session) check_field(stop Stop, name string, index string) ! {
	record := named(stop.locals, name)!
	fields := s.variables(record)!
	equal(named(fields, 'index')!.text('value'), index, name + '.index')!
	equal(named(fields, 'label')!.text('value'), '"hello"', name + '.label')!
	hover := s.evaluate('hover', name + '.index', stop.frame.number('id'))!
	equal(hover.text('result'), index, 'hover ' + name + '.index')!
}

fn check_methods(dir string, cc string) ! {
	mut s := open_session(dir, 90 * time.second)!
	defer { s.close() }
	s.launch_fixture(dir, 'entry.v', ['-cc', cc], [], true)!
	s.call('configurationDone', {})!
	for line in [17, 18, 10, 11, 19, 14, 20] {
		owner := match line {
			10, 11 { 'Entry__add' }
			14 { 'one_line' }
			else { vbuild.entry_fn }
		}
		stop := s.at(dir, 'entry.v', owner, line, if line == 17 { 'entry' } else { 'step' })!
		match line {
			10, 11 {
				s.check_value(stop, 'amount', '2')!
				s.check_field(stop, 'entry', if line == 10 { '1' } else { '3' })!
			}
			14 { s.check_value(stop, 'seed', '3')! }
			17 { s.check_value(stop, 'value', uninitialized)! }
			18 { s.check_field(stop, 'value', '1')! }
			19 {
				s.check_field(stop, 'value', '3')!
				s.check_value(stop, 'new_index', '3')!
			}
			20 { s.check_value(stop, 'next', '6')! }
			else {}
		}
		s.move(if line in [18, 19] { 'stepIn' } else { 'next' }, stop.thread)!
	}
	s.check_exit(0, '6')!
}
