module vcheck

import json2
import os
import time
import vbuild

// Opt-in review check against a prebuilt real project binary. It stops at the
// V entry, steps a few lines and disconnects with terminateDebuggee, so the
// project never runs past the checked lines (no migrations, DB or service).
//
//   VDAP_API_EXE   prebuilt executable (its .json metadata must sit beside it)
//   VDAP_API_CWD   project directory containing main.v
//   VDAP_API_LINES comma separated expected lines, default 72,74,78,79
fn check_api(root string) ! {
	exe := os.getenv('VDAP_API_EXE')
	cwd := os.getenv('VDAP_API_CWD')
	expect(exe != '' && cwd != '', 'Set VDAP_API_EXE and VDAP_API_CWD')!
	lines := (os.getenv_opt('VDAP_API_LINES') or { '72,74,78,79' }).split(',').map(it.int())
	dir := slash(cwd)
	mut s := open_session(root, 90 * time.second)!
	defer { s.close() }
	s.call('initialize', {
		'adapterID': json2.Any('gdb')
	})!
	s.event('initialized')!
	s.call('launch', {
		'cwd':         json2.Any(dir)
		'program':     json2.Any(slash(exe))
		'args':        json2.Any([json2.Any('3330')])
		'vStopAtMain': json2.Any(true)
	})!
	s.call('configurationDone', {})!
	mut tid := 0
	for i, line in lines {
		stop := s.at(dir, 'main.v', vbuild.entry_fn, line, if i == 0 { 'entry' } else { 'step' })!
		if i == 0 { tid = stop.thread }
		equal(stop.thread, tid, 'main thread')!
		port := named(stop.locals, 'port') or { Object{} }
		hover := s.evaluate('hover', 'port', stop.frame.number('id')) or { Object{} }
		println('api stop main.v:${stop.line()} reason=${stop.event.text('reason')} port=${port.text('value')} hover=${hover.text('result')}')
		if i == lines.len - 1 {
			equal(port.text('value'), '3330', 'port local')!
			equal(hover.text('result'), '3330', 'port hover')!
		} else {
			s.move('next', tid)!
		}
	}
	s.disconnect_debuggee()!
	println('PASS api stops ${lines}')
}
