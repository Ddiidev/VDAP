module native

import json2
import os
import time
import wire
import hoveripc
import vbuild

type Obj = map[string]json2.Any

fn (o Obj) text(k string) string {
	v := o[k] or { return '' }
	return v.str()
}

fn (o Obj) number(k string) int {
	v := o[k] or { return 0 }
	return v.int()
}

fn (o Obj) obj(k string) Obj {
	v := o[k] or { return Obj{} }
	return v.as_map()
}

fn (o Obj) list(k string) []json2.Any {
	v := o[k] or { return []json2.Any{} }
	return v.as_array()
}

struct Message {
	data       string
	expression string
	source string
	answer     chan string
}

fn read_client(inbox chan Message) {
	for {
		data := wire.input() or { break }
		inbox <- Message{ data: data }
	}
	inbox <- Message{}
}

fn (s &Session) log(line string) {
	if s.trace == '' { return }
	mut f := os.open_append(s.trace) or { return }
	defer { f.close() }
	f.writeln(time.now().unix_milli().str() + ' ' + line) or {}
}

fn (mut s Session) emit(o Obj) {
	s.out++
	mut m := o.clone()
	m['seq'] = s.out
	s.output(json2.encode(m))
}

fn (mut s Session) reply(q Obj, body Obj, reason string) {
	mut m := Obj({
		'type':        json2.Any('response')
		'request_seq': q.number('seq')
		'command':     q.text('command')
		'success':     reason == ''
		'body':        body
	})
	if reason != '' { m['message'] = reason }
	s.emit(m)
}

fn (mut s Session) enable_hover(source string) {
	if source in s.listeners { return }
	queue := s.inbox
	hoveripc.listen(source, fn [queue,source] (expr string) string {
		answer := chan string{cap: 1}
		queue <- Message{ expression: expr, answer: answer, source: source }
		return <-answer
	}) or { s.log(err.msg()); return }
	s.listeners[source] = true
}

fn launch_path(cwd string, arg string) string {
	if arg == '' { return cwd }
	return os.real_path(if os.is_abs_path(arg) { arg } else { os.join_path(cwd, arg) })
}

fn (mut s Session) prepare(q Obj) ! {
	a := q.obj('arguments')
	cwd := launch_path(os.getwd(), a.text('cwd'))
	target := launch_path(cwd, a.text('program'))
	if target.contains_any('\r\n') { return error('Invalid program path') }
	build_args := a.strings('buildArgs')!
	args := a.strings('args')!
	mut file := target
	if os.is_dir(target) || target.ends_with('.v') {
		// Keep compiler output and diagnostics off the DAP transport.
		cfg, extra := vbuild.options(build_args)!
		if extra.len > 0 || cfg.sqlite { return error('Use program for the target and buildArgs for compiler options') }
		mut command := [os.executable(), 'build']
		command << build_args
		command << target
		result := os.exec(command)
		if result.exit_code != 0 { return error('V build failed: ' + result.output) }
		file = cfg.destination(target)
	} else if build_args.len > 0 {
		return error('buildArgs requires a source directory or .v file')
	} else if !vbuild.is_binary_target(target) {
		return error('Expected a V project, .v file or executable: ' + target)
	}
	s.g.load_program(file)!
	s.g.install_events()!
	s.bridge = a.text('vHoverBridge') == 'true'
	s.g.mi('-environment-cd ' + json2.encode(cwd.replace('\\','/')))!
	s.g.set_arguments(args)!
	if a.text('vStopAtMain') == 'true' { s.g.entry_line = s.g.entry()! }
}
