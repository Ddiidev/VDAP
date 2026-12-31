module vcheck

import os
import time
import json2
import hoveripc
import vbuild

fn check_project(root string, mode string) ! {
	dir := os.join_path(root, 'fixtures', 'project')
	mut s := open_session(root, 90 * time.second)!
	defer { s.close() }
	s.initialize()!
	s.event('initialized')!
	mut launch := Object({
		'program':      json2.Any('.')
		'cwd':          json2.Any(dir)
		'vHoverBridge': json2.Any(true)
	})
	if mode != 'project' {
		launch['buildArgs'] = json2.Any([json2.Any('-cc'), json2.Any(mode), json2.Any('-o'),
			json2.Any('.build/${mode} project' + vbuild.exe_ext)])
	}
	s.call('launch', launch)!
	paths := ['app.v', 'helper.v', 'mathdemo/add.v', 'app.v']
	lines := [7, 5, 5, 9]
	names := ['base', 'twice', 'result', 'total']
	values := ['20', '40', '42', '42']
	s.breakpoints(os.join_path(dir, paths[0]), [7, 9])!
	for i in [1, 2] { s.breakpoints(os.join_path(dir, paths[i]), [lines[i]])! }
	s.call('configurationDone', {})!
	for i, path in paths {
		stop := s.stop('')!
		equal(stop.line(), lines[i], path)!
		file := os.real_path(os.join_path(dir, path))
		equal(os.real_path(stop.frame.object('source').text('path')), file, 'source')!
		equal(named(stop.locals, names[i])!.text('value'), values[i], path)!
		equal(s.evaluate('hover', names[i], stop.frame.number('id'))!.text('result'), values[i], 'hover')!
		equal(hoveripc.lookup(file, names[i]), names[i] + ' = ' + values[i], 'Winc hover')!
		s.move('continue', stop.thread)!
	}
	s.event('terminated')!
	s.call('disconnect', {})!
	println('PASS project')
	cc := if mode == 'project' { 'gcc' } else { mode }
	check_mapping(root, cc)!
	check_threads(root, cc)!
	if mode != 'project' {
		check_arguments(root, mode)!
		return
	}
	for profile in ['V: Debug Project', 'V: Debug File'] {
		check_winc_launch(root, profile)!
	}
}

fn check_winc_launch(root string, profile string) ! {
	mut s := open_session(root, 90 * time.second)!
	defer { s.close() }
	s.initialize()!
	s.event('initialized')!
	args := read_profile('.winc/run.json', profile)!
	s.call('launch', args)!
	s.breakpoints(os.join_path(root, 'people.v'), [28])!
	s.call('configurationDone', {})!
	stop := s.stop('')!
	equal(stop.line(), 28, profile)!
	equal(named(stop.locals, 'team')!.text('value'), '[1]', profile)!
	s.move('continue', stop.thread)!
	s.event('terminated')!
	s.call('disconnect', {})!
	println('PASS ' + profile)
}

fn check_arguments(root string, cc string) ! {
	dir := os.join_path(root, 'fixtures', 'arguments')
	mut s := open_session(root, 90 * time.second)!
	defer { s.close() }
	s.initialize()!
	s.event('initialized')!
	flags := ['-cc', cc, '-d', 'debug_fixture', '-o', '.build/args-${cc}' + vbuild.exe_ext]
	s.call('launch', {
		'program':   json2.Any(dir)
		'cwd':       json2.Any(dir)
		'buildArgs': json2.Any(flags.map(json2.Any(it)))
		'args':      json2.Any([json2.Any('3330')])
	})!
	s.breakpoints(os.join_path(dir, 'arguments.v'), [9])!
	s.call('configurationDone', {})!
	stop := s.stop('')!
	equal(stop.line(), 9, 'argument breakpoint')!
	equal(named(stop.locals, 'port')!.text('value'), '3330', 'runtime port')!
	s.move('continue', stop.thread)!
	s.event('terminated')!
	s.call('disconnect', {})!
	println('PASS build options and runtime port')
}

// One successful and one early-return path. The fallible call and record
// copy both lower to several C instructions for a single V statement.
fn check_mapping(root string, cc string) ! {
	dir := os.join_path(root, 'fixtures', 'mapped')
	source := os.join_path(dir, 'start.v')
	for with_arg in [true, false] {
		mut s := open_session(root, 90 * time.second)!
		defer { s.close() }
		s.initialize()!
		s.event('initialized')!
		out := os.join_path(dir, '.build', 'mapped-${cc}' + vbuild.exe_ext)
		mut cfg := Object({
			'program':     json2.Any(out)
			'cwd':         json2.Any(dir)
			'vStopAtMain': json2.Any(true)
		})
		if with_arg {
			cfg['program'] = json2.Any(dir)
			cfg['args'] = json2.Any([json2.Any('7193')])
			cfg['buildArgs'] = json2.Any(['-cc', cc, '-o', out].map(json2.Any(it)))
		}
		s.call('launch', cfg)!
		s.breakpoints(source, [17])!
		s.call('configurationDone', {})!
		route := if with_arg { [16, 17, 21, 22, 26, 27] } else { [16, 17, 18, 19] }
		for line in route {
			stop := s.stop('')!
			equal(stop.line(), line, 'mapped statement')!
			if line == 22 {
				equal(named(stop.locals, 'value')!.text('value'), '7193', 'runtime input')!
				equal(named(stop.locals, 'config')!.text('value'), uninitialized, 'record before assignment')!
			}
			if line == 26 {
				equal(s.evaluate('hover', 'config.code', stop.frame.number('id'))!.text('result'), '7193', 'record after assignment')!
			}
			if line == 27 {
				equal(named(stop.locals, 'items')!.text('value'), '[1]', 'inferred array')!
			}
			s.move(if line == route.last() { 'continue' } else { 'next' }, stop.thread)!
		}
		s.event('terminated')!
		s.call('disconnect', {})!
	}
	println('PASS compiler mapping ${cc}')
}
