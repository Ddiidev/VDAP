module vcheck

import hoveripc
import json2
import os
import time
import vbuild

const uninitialized = '<not initialized>'
const person_summary = '{name: "Ada", home: {...}, scores: [7, 9]}'

struct Stop {
	thread int
	frame  Object
	locals []json2.Any
	event  Object
}

fn (s Stop) line() int {
	return s.frame.number('line')
}

fn (s Stop) name() string {
	return s.frame.text('name')
}

fn (s Stop) local(index int) !Object {
	return item(s.locals, index)
}

fn (mut s Session) stop(people_source string) !Stop {
	event := s.event('stopped')!
	thread_id := event.number('threadId')
	frame := item(s.stack(thread_id)!, 0)!
	if people_source != '' && frame.number('line') == 19 {
		// The stack snapshot alone must make hover available.
		s.call('threads', {})!
		equal(hoveripc.lookup(people_source, 'ad1.zip'), 'ad1.zip = 1234', 'worker hover')!
		tree := json2.decode[Object](hoveripc.lookup(people_source, '@ad1'))!
		zip := named(tree.object('item').list('children'), 'zip')!
		equal(zip.text('value'), '1234', 'worker tree zip')!
	}
	locals := s.locals(frame)!
	values := locals.map(Object(it.as_map()).text('name') + '=' + Object(it.as_map()).text('value'))
	println('${frame.text('name')} ${frame.number('line')} ${values}')
	return Stop{ thread: thread_id, frame: frame, locals: locals, event: event }
}

struct DapCase {
	name         string
	lines        []int
	stop_at_main bool
}

fn run_dap(root string, test DapCase, check fn (mut Session, string) !) ! {
	mut s := open_session(root, 15 * time.second)!
	defer { s.close() }
	capabilities := s.initialize()!
	expect(capabilities.flag('supportsEvaluateForHovers'), 'DAP hover capability missing')!
	s.event('initialized')!
	dir := if test.name == 'people' { root } else { os.join_path(root, 'fixtures', test.name) }
	mut source := slash(os.join_path(dir, '${test.name}.v'))
	mut args := {
		'program': json2.Any(slash(os.join_path(dir, '.build', '${test.name}${vbuild.exe_ext}')))
		'cwd':     json2.Any(slash(root))
	}
	if test.name == 'people' {
		args['vHoverBridge'] = json2.Any(true)
		override := os.getenv('VDAP_CHECK_PEOPLE')
		if override != '' {
			source = slash(os.real_path(override))
			program := source.all_before_last('.') + vbuild.exe_ext
			args['program'] = json2.Any(program)
		}
		args['vStopAtMain'] = json2.Any(test.stop_at_main)
	}
	launch := s.send('launch', args)
	s.breakpoints(source, test.lines)!
	s.call('configurationDone', {})!
	s.response(launch, 'launch')!
	check(mut s, if test.name == 'people' { source } else { '' })!
	s.event('terminated')!
	s.call('disconnect', {})!
}

fn check_runtime(mut s Session, source string) ! {
	start := s.stop(source)!
	contains(start.local(0)!.text('value'), 'name: "Ada"')!
	union_value := start.local(1)!.text('value')
	contains(union_value, 'untagged union')!
	contains(union_value.all_after('untagged union'), 'small: 42')!
	equal(start.local(2)!.text('value'), '{variant: "string", value: "Ada"}', 'sum type')!
	queue := start.local(3)!
	equal(queue.text('type'), 'chan int', 'channel type')!
	buffer := named(s.variables(queue)!, 'buffer')!
	equal(item(s.variables(buffer)!, 0)!.text('value'), '42', 'channel buffer')!
	s.move('continue', start.thread)!

	received := s.stop(source)!
	contains(received.local(3)!.text('value'), 'len: 0')!
	equal(received.local(4)!.text('value'), '42', 'channel receive')!
	s.move('continue', received.thread)!
	for expected in ['42', '84'] {
		worker := s.stop(source)!
		expect(worker.thread != start.thread, 'Worker stopped on main thread')!
		equal(worker.name(), 'worker', 'worker frame')!
		equal(worker.local(2)!.text('value'), expected, 'worker result')!
		s.move('continue', worker.thread)!
	}
	end := s.stop(source)!
	equal(end.thread, start.thread, 'main thread after worker return')!
	contains(end.local(0)!.text('value'), 'handle: "0x')!
	equal(end.local(1)!.text('value'), '168', 'thread return value')!
	s.move('continue', end.thread)!
}

fn check_people_route(mut s Session, source string, exit_early bool) ! {
	route := if exit_early {
		[13, 21, 14, 16, 17, 21, 22]
	} else {
		[13, 21, 14, 16, 17, 19, 21, 22]
	}
	mut parent := 0
	for line in route {
		current := s.stop(source)!
		equal(current.line(), line, 'route line')!
		if line == 13 {
			parent = current.thread
		}
		if line in [13, 21, 22] {
			equal(current.thread, parent, 'report thread')!
			equal(current.name(), 'report', 'report frame')!
			equal(current.local(0)!.text('name'), 'group', 'report argument')!
		} else {
			expect(current.thread != parent, 'Anonymous worker stopped on report thread')!
			expect(current.name().starts_with('__anon_fn_'), 'Unexpected worker frame ${current.name()}')!
		}
		command := if line == 22 {
			'continue'
		} else if exit_early && line == 17 {
			'stepOut'
		} else {
			'next'
		}
		s.move(command, current.thread)!
	}
}

fn check_people_paused(mut s Session, source string, stop_in_report bool) ! {
	initial := s.stop(source)!
	s.move('continue', initial.thread)!
	mut main_pc := ''
	for line in [14, 16, 17, 19] {
		worker := s.stop(source)!
		paused := item(s.stack(initial.thread)!, 0)!
		pc := paused.text('instructionPointerReference')
		expect(pc != '' && pc != 'null', 'Paused main has no program counter')!
		if main_pc != '' {
			equal(pc, main_pc, 'paused main program counter')!
		}
		main_pc = pc
		expect(worker.thread != initial.thread, 'Worker stopped on main thread')!
		equal(worker.line(), line, 'worker line')!
		equal(worker.locals.map(Object(it.as_map()).text('name')), ['ad', 'ad1'], 'worker locals')!
		if line == 19 {
			contains(worker.local(1)!.text('value'), 'zip: 1234')!
			s.move('continue', worker.thread)!
		} else {
			s.move('next', worker.thread)!
		}
	}
	if stop_in_report {
		parent := s.stop(source)!
		equal(parent.thread, initial.thread, 'report thread after worker')!
		equal(parent.line(), 23, 'report line after worker')!
		expect(!parent.locals.any(Object(it.as_map()).text('name') == 'ad'), 'Worker local leaked into report')!
		s.move('continue', parent.thread)!
	}
}

fn check_people_step_in(mut s Session, source string, line int) ! {
	mut current := s.stop(source)!
	if line != 28 {
		equal(current.line(), 27, 'first executable line')!
		equal(current.local(0)!.text('value'), uninitialized, 'team before initialization')!
		s.move('next', current.thread)!
		current = s.stop(source)!
	}
	equal(current.line(), 28, 'report call line')!
	team := current.local(0)!
	equal(team.text('type'), '[]Person', 'team type')!
	equal(item(s.variables(team)!, 0)!.text('type'), 'Person', 'team element type')!
	equal(current.local(1)!.text('value'), uninitialized, 'result before report')!
	s.move('stepIn', current.thread)!
	entered := s.stop(source)!
	equal(entered.name(), 'report', 'step into report')!
	equal(entered.line(), 13, 'report first line')!
	s.move('continue', entered.thread)!
	inside := s.stop(source)!
	equal(inside.line(), 23, 'report breakpoint')!
	s.move('continue', inside.thread)!
}

fn check_people_hover(mut s Session, source string) ! {
	entry := s.stop(source)!
	equal(entry.line(), 27, 'main entry line')!
	expect(entry.locals.all(Object(it.as_map()).text('value') == uninitialized), 'Main entry locals already initialized')!
	s.move('next', entry.thread)!
	before := s.stop(source)!
	equal(before.line(), 28, 'line before report')!
	equal(before.local(0)!.text('type'), '[]Person', 'team type before report')!
	frame := before.frame.number('id')
	team := s.evaluate('hover', 'team', frame)!
	snapshot := json2.decode[Object](hoveripc.lookup(source, '@team'))!
	preview := hoveripc.render_tree('team', snapshot.get('item'))
	contains(preview, 'team = [1]\n  [0] = Person\n    name = "Ada"')!
	contains(preview, '    home = Address\n      city = "Porto"\n      zip = 42')!
	contains(preview, '    scores = [2]\n      [0] = 7\n      [1] = 9')!
	equal(hoveripc.lookup(source, 'team'), 'team = [${person_summary}]', 'team IPC hover')!
	equal(team.text('result'), '[${person_summary}]', 'team DAP hover')!
	equal(item(s.variables(team)!, 0)!.text('value'), person_summary, 'team element summary')!
	for expression, expected in {
		'team[0]':           person_summary
		'team[0].home.zip':  '42'
		'team[0].scores[1]': '9'
		'result':            uninitialized
	} {
		equal(s.evaluate('hover', expression, frame)!.text('result'), expected, expression)!
	}
	for expression, message in {
		'team[4]':      'unavailable'
		'report(team)': 'Unsupported'
	} {
		s.evaluate('hover', expression, frame) or {
			contains(err.msg(), message)!
			continue
		}
		return error('Hover expression accepted: ${expression}')
	}

	s.move('continue', before.thread)!
	inside := s.stop(source)!
	equal(inside.line(), 23, 'line inside report')!
	equal(inside.local(0)!.text('type'), '[]Person', 'report group type')!
	equal(inside.local(1)!.text('value'), '"Staff"', 'report title')!
	equal(inside.local(3)!.text('value'), '1', 'report count')!
	person := item(s.variables(inside.local(0)!)!, 0)!
	equal(person.text('value'), person_summary, 'group element summary')!
	s.variables(team) or {
		contains(err.msg(), 'Expired V reference')!
		check_people_return(mut s, source, inside, person)!
		return
	}
	return error('Adapter accepted an expired V reference')
}

fn check_people_return(mut s Session, source string, inside Stop, person Object) ! {
	fields := s.variables(person)!
	name := item(fields, 0)!
	home := item(fields, 1)!
	scores := item(fields, 2)!
	equal(name.text('type'), 'string', 'name type')!
	equal(home.text('type'), 'Address', 'home type')!
	equal(scores.text('type'), '[]int', 'scores type')!
	equal(name.text('value'), '"Ada"', 'name value')!
	equal(item(s.variables(home)!, 1)!.text('value'), '42', 'home zip')!
	equal(item(s.variables(scores)!, 1)!.text('value'), '9', 'second score')!
	equal(item(s.variables(inside.local(2)!)!, 0)!.text('value'), '"Ada"', 'first person name')!
	mut thread_id := inside.thread
	for line in [24, 29] {
		s.move('next', thread_id)!
		current := s.stop(source)!
		equal(current.line(), line, 'line on return from report')!
		thread_id = current.thread
		if line == 29 {
			equal(current.name(), vbuild.entry_fn, 'main frame on return from report')!
			team := current.local(0)!
			equal(team.text('type'), '[]Person', 'team type on return')!
			equal(current.local(1)!.text('value'), '3', 'report result')!
			equal(item(s.variables(team)!, 0)!.text('type'), 'Person', 'team element type on return')!
		}
	}
	s.move('continue', thread_id)!
}

fn check_blocks(mut s Session, source string) ! {
	for line in [4, 7] {
		current := s.stop(source)!
		equal(current.line(), line, 'block line')!
		flag := if line == 4 { 'true' } else { 'false' }
		kind := if line == 4 { '[]int' } else { '[]string' }
		value := if line == 4 { '11' } else { '"blue"' }
		equal(current.local(0)!.text('value'), flag, 'block flag')!
		local := current.local(1)!
		equal(local.text('type'), kind, 'block array type')!
		items := s.variables(local)!
		equal(item(items, 0)!.text('value'), value, 'block array first element')!
		if line == 4 {
			equal(item(items, 1)!.text('value'), '9007199254740993', 'exact large integer')!
		}
		s.move('continue', current.thread)!
	}
}

fn check_steps(mut s Session, source string) ! {
	first := s.stop(source)!
	equal(first.line(), 5, 'starting line')!
	s.move('next', first.thread)!
	second := s.stop(source)!
	equal(second.line(), 6, 'line after next')!
	equal(named(second.locals, 'x')!.text('value'), '6', 'x after next')!
	s.move('stepIn', second.thread)!
	third := s.stop(source)!
	equal(third.line(), 2, 'line after step in')!
	equal(third.local(0)!.text('value'), '6', 'callee argument')!
	s.move('continue', third.thread)!
}

fn check_probe(mut s Session, source string) ! {
	current := s.stop(source)!
	equal(current.line(), 13, 'probe line')!
	equal(item(s.variables(current.local(0)!)!, 1)!.text('value'), '4', 'integer array')!
	equal(item(s.variables(current.local(1)!)!, 0)!.text('value'), '"abc"', 'string array')!
	child := item(s.variables(current.local(2)!)!, 0)!
	equal(item(s.variables(child)!, 0)!.text('value'), '"xy"', 'struct array')!
	s.move('continue', current.thread)!
}

fn check_probe_mapping(mut s Session, source string) ! {
	current := s.stop(source)!
	equal(current.line(), 11, 'one mapped stop after array lowering')!
	equal(named(current.locals, 'c')!.text('value'), '[1]', 'completed array')!
	equal(named(current.locals, 'x')!.text('value'), uninitialized, 'before call')!
	s.move('next', current.thread)!
	after := s.stop(source)!
	equal(after.line(), 12, 'next after lowered array')!
	equal(named(after.locals, 'x')!.text('value'), '6', 'call result')!
	s.move('continue', after.thread)!
}

fn check_dap(root string) ! {
	run_dap(root, DapCase{ name: 'runtime', lines: [19, 20, 15, 44] }, check_runtime)!
	for route in [[28, 29], [13, 21, 22], [13, 14, 16, 17, 19, 21, 22]] {
		run_dap(root, DapCase{ name: 'people', lines: [route[0]] },
			fn [route] (mut s Session, source string) ! {
				for i, line in route {
					current := s.stop(source)!
					equal(current.line(), line, 'anonymous thread step')!
					command := if line == route.last() {
						'continue'
					} else if i == 0 && route[1] == 14 {
						'stepIn'
					} else {
						'next'
					}
					s.move(command, current.thread)!
				}
			})!
	}
	for exit_early in [false, true] {
		run_dap(root, DapCase{ name: 'people', lines: [13, 14] },
			fn [exit_early] (mut s Session, source string) ! {
				check_people_route(mut s, source, exit_early)!
			})!
	}
	for lines in [[27, 14], [27, 14, 23]] {
		stop_in_report := 23 in lines
		run_dap(root, DapCase{ name: 'people', lines: lines },
			fn [stop_in_report] (mut s Session, source string) ! {
				check_people_paused(mut s, source, stop_in_report)!
			})!
	}
	for line in [26, 27, 28] {
		run_dap(root, DapCase{ name: 'people', lines: [line, 23] },
			fn [line] (mut s Session, source string) ! {
				check_people_step_in(mut s, source, line)!
			})!
	}
	run_dap(root, DapCase{ name: 'people', lines: [23], stop_at_main: true }, check_people_hover)!
	run_dap(root, DapCase{ name: 'blocks', lines: [4, 7] }, check_blocks)!
	run_dap(root, DapCase{ name: 'steps', lines: [5] }, check_steps)!
	run_dap(root, DapCase{ name: 'probe', lines: [13] }, check_probe)!
	run_dap(root, DapCase{ name: 'probe', lines: [11] }, check_probe_mapping)!
	println('PASS DAP')
}
