module native

import json2
import os
import strconv
import wire

struct Frame {
	thread int
	level  int
	name   string
	line   int
	source string
}

struct Session {
	inbox chan Message
	trace string
	output fn (string) = wire.output
mut:
	g          Gdb
	out        int
	listeners map[string]bool
	bridge     bool
	epoch      int
	thread_id  int
	top        int = -1
	frames     map[int]bool
	stack      map[int]Frame
	next_id    int
	next_ref   int = 1000000000
	trees      map[int]Tree
	locals     []Local
	points     map[string][]string
	running    bool
	pause_pending bool
	configured bool
	done       bool
}

pub fn run() ! {
	inbox := chan Message{cap: 64}
	mut s := Session{ g: open_gdb()!, inbox: inbox, trace: os.getenv('VDAP_TRACE') }
	defer { s.g.peer.close() }
	spawn read_client(inbox)
	lines := s.g.lines
	for !s.done {
		if s.g.events.len > 0 {
			line := s.g.events[0]
			s.g.events.delete(0)
			s.process(line)
			continue
		}
		select {
			line := <-lines {
				s.process(line)
			}
			msg := <-inbox {
				if msg.expression != '' {
					if s.top in s.stack && s.stack[s.top].source == msg.source {
						msg.answer <- s.lookup(msg.expression)
					} else { msg.answer <- '' }
					continue
				}
				if msg.data == '' { break }
				q := Obj(json2.parse(msg.data)!.as_map())
				s.request(q)
			}
		}
	}
}

fn (mut s Session) request(q Obj) {
	s.handle(q) or {
		s.log(err.msg())
		s.reply(q, Obj{}, err.msg())
	}
}

fn (mut s Session) event(name string, body Obj) {
	s.emit(Obj({
		'type':  json2.Any('event')
		'event': name
		'body':  body
	}))
}

fn (mut s Session) reset() {
	s.epoch++
	s.locals.clear()
	s.trees.clear()
	s.frames.clear()
	s.stack.clear()
	s.top = -1
}

fn (mut s Session) process(line string) {
	if line == '\x00' {
		s.done = true
		return
	}
	if line.starts_with('*stopped') {
		s.log(line)
		s.stop(line) or {
			s.pause_pending = false
			s.event('output', Obj({
				'category': json2.Any('stderr')
				'output':   err.msg() + '\n'
			}))
			s.event('stopped', Obj({
				'reason':            json2.Any('exception')
				'threadId':          s.thread_id
				'allThreadsStopped': true
			}))
		}
	} else if line != '(gdb) ' && (line.len == 0 || line[0] !in [u8(61), 42, 38, 126]) {
		data := if line.starts_with('@') { unquote(line[1..]) } else { line + '\n' }
		s.event('output', Obj({
			'category': json2.Any('stdout')
			'output':   data
		}))
	}
}

// GDB/MI prints nonzero exit statuses in C notation, e.g. "052" for 42.
fn exit_status(code string) int {
	if code.starts_with('0x') {
		return int(strconv.parse_uint(code[2..], 16, 32) or { 0 })
	}
	if code.len > 1 && code[0] == 48 {
		return int(strconv.parse_uint(code, 8, 32) or { 0 })
	}
	return code.int()
}

fn (mut s Session) stop(line string) ! {
	s.reset()
	s.running = false
	reason := mi_field(line, 'reason')
	if reason.starts_with('exited') {
		s.pause_pending = false
		s.event('exited', Obj({
			'exitCode': json2.Any(exit_status(mi_field(line, 'exit-code')))
		}))
		s.event('terminated', Obj{})
		return
	}
	mut id := mi_field(line, 'thread-id').int()
	if id == 0 { id = mi_field(s.g.mi('-thread-info')!, 'current-thread-id').int() }
	s.thread_id = id
	s.g.mi('-thread-select ' + id.str())!
	info := s.g.mi('-stack-info-frame')!
	number := mi_field(line, 'bkptno')
	visible := s.g.stopped(id, info, reason, number)!
	if visible == 0 {
		s.running = true
		return
	}
	s.thread_id = visible
	why := match reason {
		'breakpoint-hit' {
			if visible != id || (number != '' && number == s.g.step.entry) {
				'step'
			} else if number != '' && number == s.g.entry_breakpoint {
				s.g.entry_breakpoint = ''
				'entry'
			} else {
				'breakpoint'
			}
		}
		'signal-received' {
			if s.pause_pending && mi_field(line, 'signal-name') == 'SIGINT' { 'pause' } else { 'exception' }
		}
		else { 'step' }
	}
	s.pause_pending = false
	mut body := Obj({
		'reason':            json2.Any(why)
		'threadId':          visible
		'allThreadsStopped': true
	})
	if why == 'breakpoint' {
		body['hitBreakpointIds'] = [json2.Any(number.int())]
	}
	s.event('stopped', body)
}

fn (mut s Session) expand(q Obj, id int, action string) {
	if id !in s.stack {
		s.reply(q, Obj{}, 'Frame expired')
		return
	}
	f := s.stack[id]
	mut items := s.locals.clone()
	if id != s.top || items.len == 0 {
		items = s.read_locals(f) or {
			if action == 'locals' {
				s.variables(q, [Local{ name: 'V', value: 'Error: ' + err.msg() }])
			}
			if action == 'hover' { s.reply(q, Obj{}, err.msg()) }
			return
		}
		if id == s.top { s.locals = items.clone() }
	}
	if action == 'locals' { s.variables(q, items) }
	if action == 'hover' {
		v := select_local(items, q.obj('arguments').text('expression').trim_space()) or {
			s.reply(q, Obj{}, err.msg())
			return
		}
		mut body := s.variable(v)
		body.delete('name')
		body.delete('value')
		body['result'] = v.display()
		s.reply(q, body, '')
	}
}

fn (mut s Session) read_locals(f Frame) ![]Local {
	s.g.mi('-thread-select ' + f.thread.str())!
	defer { s.g.mi('-thread-select ' + s.thread_id.str()) or {} }
	s.g.mi('-stack-select-frame ' + f.level.str())!
	return s.g.snapshot(f.name, f.line)!
}

fn (mut s Session) stack_trace(a Obj) !Obj {
	tid := a.number('threadId')
	rows := mi_rows(s.g.mi('-stack-list-frames --thread ' + tid.str())!, 'stack')
	mut frames := []json2.Any{}
	for r in rows {
		level := r['level'].int()
		if level < a.number('startFrame') || (a.number('levels') > 0 && frames.len >= a.number('levels')) {
			continue
		}
		path := r['fullname']
		line := r['line'].int()
		f := Frame{tid, level, r['func'], line, path}
		s.next_id++
		id := s.next_id
		s.stack[id] = f
		s.frames[id] = s.g.is_source(path)
		mut o := Obj({
			'id':                          json2.Any(id)
			'name':                        f.name
			'line':                        f.line
			'column':                      1
			'instructionPointerReference': r['addr']
		})
		if path != '' {
			o['source'] = Obj({
				'name': json2.Any(os.file_name(path))
				'path': path
			})
		}
		frames << json2.Any(o)
		if level == 0 && tid == s.thread_id && s.frames[id] {
			s.top = id
			if s.bridge { s.enable_hover(path); s.expand(Obj{}, id, 'snapshot') }
		}
	}
	return Obj({
		'stackFrames': json2.Any(frames)
		'totalFrames': rows.len
	})
}

fn (mut s Session) set_points(a Obj) !Obj {
	path := a.obj('source').text('path').replace('\\', '/')
	for num in s.points[path] {
		s.g.mi('-break-delete ' + num) or {}
		s.g.step.breaks.delete(num)
	}
	s.points[path] = []string{}
	mut results := []json2.Any{}
	for obj in a.list('breakpoints') {
		bp := Obj(obj.as_map())
		line := s.g.resolve_line(path, bp.number('line')) or {
			results << json2.Any(Obj({'verified': json2.Any(false), 'message': err.msg()}))
			continue
		}
		num := s.g.breakpoint(path, line) or {
			results << json2.Any(Obj({
				'verified': json2.Any(false)
				'message':  err.msg()
			}))
			continue
		}
		s.points[path] << num
		results << json2.Any(Obj({
			'verified': json2.Any(true)
			'id':       num.int()
			'line':     line
		}))
	}
	return Obj({
		'breakpoints': json2.Any(results)
	})
}

fn (mut s Session) handle(q Obj) ! {
	cmd := q.text('command')
	a := q.obj('arguments')
	s.log(cmd)
	if s.local_request(q, a) { return }
	mut body := Obj{}
	match cmd {
		'initialize' {
			body['supportsConfigurationDoneRequest'] = true
			body['supportsEvaluateForHovers'] = true
			body['supportsTerminateRequest'] = true
		}
		'launch' {
			s.prepare(q)!
			s.configured = true
		}
		'configurationDone' {
			if !s.configured { return error('Missing launch') }
			s.g.verify()!
			s.g.watch_launches(0)!
			s.g.mi('-exec-run')!
			s.running = true
		}
		'setBreakpoints' { body = s.set_points(a)! }
		'setExceptionBreakpoints', 'cancel' {}
		'threads' {
			mut threads := []json2.Any{}
			for r in mi_rows(s.g.mi('-thread-info')!, 'threads') {
				name := r['name'] or { 'Thread #' + r['id'] }
				threads << json2.Any(Obj({
					'id':   json2.Any(r['id'].int())
					'name': name
				}))
			}
			body['threads'] = threads
		}
		'stackTrace' { body = s.stack_trace(a)! }
		'scopes' {
			id := a.number('frameId')
			mut scopes := []json2.Any{}
			if s.frames[id] {
				ref := s.save(Tree{ frame: id })
				scopes << json2.Any(Obj({
					'name':               json2.Any('V')
					'variablesReference': ref
					'expensive':          false
				}))
			}
			if id in s.stack {
				for name in ['Arguments', 'Locals', 'Registers', 'Globals'] {
					ref := s.save(Tree{ frame: id, scope: name })
					scopes << json2.Any(Obj({
						'name':               json2.Any(name)
						'variablesReference': ref
						'expensive':          true
					}))
				}
			}
			body['scopes'] = scopes
		}
		'continue', 'next', 'stepIn', 'stepOut' {
			tid := a.number('threadId')
			s.g.resume(cmd, tid)!
			s.reset()
			s.running = true
			body['allThreadsContinued'] = true
		}
		'pause' {
			s.g.mi('-exec-interrupt')!
			s.pause_pending = true
		}
		'evaluate' {
			if a.text('context') == 'hover' { return error('Value unavailable in this frame') }
			expr := a.text('expression')
			body['result'] = if a.text('context') == 'repl' {
				s.g.cli(expr)!
			} else {
				s.g.eval(expr)!
			}
			body['variablesReference'] = 0
		}
		'terminate', 'disconnect' { s.done = true }
		else { return error('Unsupported request ' + cmd) }
	}
	s.reply(q, body, '')
	if cmd == 'initialize' { s.event('initialized', Obj{}) }
	if cmd in ['continue', 'next', 'stepIn', 'stepOut'] {
		s.event('continued', Obj({
			'threadId':            json2.Any(a.number('threadId'))
			'allThreadsContinued': true
		}))
	}
}
