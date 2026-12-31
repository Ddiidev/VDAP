module vcheck

import json2
import os
import time
import vbuild

// Exercise the same target twice, including an assigned spawn with a join.
// No breakpoint in the child is needed for stepIn.
fn check_threads(root string, cc string) ! {
	dir := os.join_path(root, 'fixtures', 'threads')
	out := os.join_path(dir, '.build', 'threads-${cc}' + vbuild.exe_ext)
	for enter in [true, false] {
		mut s := open_session(root, 90 * time.second)!
		defer { s.close() }
		s.initialize()!
		s.event('initialized')!
		mut launch := Object({
			'program': json2.Any(out)
			'cwd':     json2.Any(dir)
		})
		if enter {
			launch['program'] = json2.Any(dir)
			launch['buildArgs'] = json2.Any(['-cc', cc, '-o', out].map(json2.Any(it)))
		}
		s.call('launch', launch)!
		s.breakpoints(os.join_path(dir, 'threads.v'), if enter {
			[15, 23, 26]
		} else {
			[15, 31, 26]
		})!
		s.call('configurationDone', {})!
		route := if enter {
			[15, 9, 10, 16, 17, 9, 18, 19, 4, 5, 20, 21, 23, 30, 31, 26]
		} else {
			[15, 16, 17, 18, 19, 20, 21, 31, 26]
		}
		mut parent := 0
		mut children := []int{}
		for line in route {
			stop := s.stop('')!
			equal(stop.line(), line, 'thread step ${cc}')!
			if line == 15 { parent = stop.thread }
			if line >= 15 && line <= 26 {
				equal(stop.thread, parent, 'launching thread')!
			} else if line in [4, 9, 30] || (!enter && line == 31) {
				expect(stop.thread != parent && stop.thread !in children, 'Wrong worker')!
				children << stop.thread
			} else {
				equal(stop.thread, children.last(), 'same worker')!
			}
			if line == 15 {
				contains(named(stop.locals, 'queue')!.text('value'), 'cap: 2')!
			} else if line == 20 {
				contains(named(stop.locals, 'job')!.text('value'), 'handle:')!
			} else if line == 21 {
				equal(named(stop.locals, 'result')!.text('value'), '31', 'joined result')!
			} else if line == 31 {
				contains(named(stop.locals, 'inbox')!.text('value'), 'cap: 0')!
				equal(named(stop.locals, 'message')!.text('value'), '31', 'unbuffered receive')!
			} else if line == 26 {
				equal(named(stop.locals, 'answer')!.text('value'), '32', 'unbuffered reply')!
			}
			command := if line in [21, 31, 26] {
				'continue'
			} else if enter && line in [15, 17, 19, 23] {
				'stepIn'
			} else if line == 9 && children.len == 2 {
				'stepOut'
			} else {
				'next'
			}
			s.move(command, stop.thread)!
		}
		s.event('terminated')!
		s.call('disconnect', {})!
	}
	println('PASS go and spawn ${cc}')
}
