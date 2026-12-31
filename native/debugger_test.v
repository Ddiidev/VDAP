module native

import crypto.sha256
import json2
import vbuild

// In-memory MI endpoint. The test supplies each frame and stop explicitly.
// No command here chooses a step destination or fabricates a DAP event.
struct DebugPeer {
	lines chan string
mut:
	commands    []string
	selected    int
	frames      map[int]string
	stacks      map[int]string
	breakpoint  int
	locations   map[int]string
	values      map[string]string
	reject_once string
}

fn (p &DebugPeer) close() {}

fn (mut p DebugPeer) write_line(data string) {
	token := data.all_before('-')
	cmd := data[token.len..]
	p.commands << cmd
	if cmd == p.reject_once {
		p.reject_once = ''
		p.lines <- token + '^error,msg="Command rejected"'
		return
	}
	mut result := '^done'
	match cmd.all_before(' ') {
		'-thread-select' { p.selected = cmd.all_after(' ').int() }
		'-stack-info-frame' { result += ',frame=' + p.frames[p.selected] }
		'-stack-list-frames' {
			tid := if cmd.contains('--thread ') {
				cmd.all_after('--thread ').int()
			} else {
				p.selected
			}
			result += ',stack=[' + p.stacks[tid] + ']'
		}
		'-thread-info' {
			result += ',threads=[{id="7",name="caller"},{id="41",name="worker"}],current-thread-id="7"'
		}
		'-stack-list-variables' {
			result += ',variables=[{name="input",arg="1",value="a,b"},{name="total",value="12"}]'
		}
		'-symbol-list-lines' {
			mut rows := []string{}
			for n in [10, 12, 13, 20, 21, 23, 24, 30, 31, 33, 34, 40, 41, 42, 45, 46, 50] {
				rows << '{pc="0x${n:x}",line="${n}"}'
			}
			result += ',lines=[' + rows.join(',') + ']'
		}
		'-break-insert' {
			p.breakpoint++
			line := cmd.all_after_last(' --line ').int()
			location := p.locations[line] or { '' }
			result += ',bkpt={number="${p.breakpoint}"' + location.replace('%id', p.breakpoint.str()) + '}'
		}
		'-data-evaluate-expression', '-interpreter-exec' {
			expr := unquote(cmd[cmd.index('"') or { panic(cmd) }..])
			if value := p.values[expr] {
				if cmd.starts_with('-interpreter-exec') {
					p.lines <- '~' + json2.encode(value)
				} else {
					result += ',value=' + json2.encode(value)
				}
			} else {
				result = '^error,msg="Unexpected expression"'
			}
		}
		'-gdb-set', '-stack-select-frame', '-break-enable', '-break-disable',
		'-break-condition', '-break-delete', '-environment-cd', '-file-exec-and-symbols',
		'-exec-arguments', '-exec-interrupt' {
		}
		'-exec-run', '-exec-next', '-exec-step', '-exec-finish', '-exec-continue' {
			result = '^running'
		}
		else { panic('Unexpected MI command ' + cmd) }
	}
	p.lines <- token + result
}

struct DebugClient {
	messages chan string
	workers  chan WorkerIdentity
	source   string
mut:
	peer           &DebugPeer
	session        Session
	seq            int
	points_by_line map[int]string
}

fn debug_client() DebugClient {
	source := step_source('sample.v')
	meta := json2.encode(Metadata{
		schema:    vbuild.metadata_version
		version:   '172b051'
		source:    source
		src:       sha256.hexhash('program')
		bin:       sha256.hexhash('binary')
		functions: [
			vbuild.FunctionMap{vbuild.entry_fn, source, 9, 13, [10, 12], vbuild.entry_fn, []int{}},
			vbuild.FunctionMap{'caller', source, 19, 24, [20, 21, 23], 'caller', [20]},
			vbuild.FunctionMap{'worker', source, 29, 34, [30, 31, 33], 'worker', [31]},
			vbuild.FunctionMap{'dispatch', source, 39, 46, [40, 45], 'dispatch', [40]},
			vbuild.FunctionMap{'__anon_fn_4', source, 40, 42, [40, 41], '__anon_fn_4', []int{}},
			vbuild.FunctionMap{'short', source, 50, 50, [50], 'short', []int{}},
		]
		locals:    [Symbol{ fn_name: 'caller', name: 'scores', typ: '[]int', line: 21 }]
	})
	lines := chan string{cap: 8}
	messages := chan string{cap: 32}
	workers := chan WorkerIdentity{cap: 1}
	peer := &DebugPeer{ lines: lines }
	return DebugClient{
		peer:     peer
		source:   source
		messages: messages
		workers:  workers
		session:  Session{
			output: fn [messages] (message string) { messages <- message }
			g:      Gdb{
				peer:           peer
				lines:          lines
				read_file:      fn [source, meta] (file string) !string {
					if file == source { return 'program' }
					if file.ends_with('.exe.json') { return meta }
					if file.ends_with('.exe') { return 'binary' }
					return error('Unknown program data')
				}
				resolve_worker: fn [workers] (mut g Gdb) !WorkerIdentity {
					if workers.len == 0 { return error('Missing worker identity') }
					return <-workers
				}
			}
		}
	}
}

fn (c &DebugClient) receive() Obj {
	if c.messages.len == 0 { panic('Missing debugger message') }
	return json2.decode[Obj](<-c.messages) or { panic(err) }
}

fn (c &DebugClient) event(name string) Obj {
	message := c.receive()
	assert message.text('type') == 'event'
	assert message.text('event') == name
	return message.obj('body')
}

fn (mut c DebugClient) request(command string, args Obj) Obj {
	c.seq++
	c.session.request(Obj({
		'seq':       json2.Any(c.seq)
		'command':   command
		'arguments': args
	}))
	response := c.receive()
	assert response.text('type') == 'response'
	assert response.number('request_seq') == c.seq
	assert response.text('command') == command
	return response
}

fn (mut c DebugClient) call(command string, args Obj) Obj {
	response := c.request(command, args)
	assert response.text('success') == 'true', response.text('message')
	return response.obj('body')
}

fn (mut c DebugClient) reject(command string, args Obj, reason string) {
	response := c.request(command, args)
	assert response.text('success') == 'false'
	assert response.text('message').contains(reason), response.text('message')
}

fn (mut c DebugClient) launch() {
	caps := c.call('initialize', Obj{})
	assert caps.text('supportsEvaluateForHovers') == 'true'
	c.event('initialized')
	c.call('launch', Obj({
		'program': json2.Any('sample.exe')
	}))
	assert c.session.g.step.link != ''
	assert c.session.g.step.wait_event != ''
}

fn test_debugger_session_lifecycle() {
	mut c := debug_client()
	c.launch()
	c.call('configurationDone', Obj{})
	assert c.peer.commands.last() == '-exec-run'
	c.session.process('*stopped,reason="exited",exit-code="7"')
	assert c.event('exited').number('exitCode') == 7
	c.event('terminated')
	c.call('disconnect', Obj{})
	assert c.session.done
	assert c.messages.len == 0
}

fn (mut c DebugClient) points(lines []int) []json2.Any {
	mut requests := []json2.Any{}
	for line in lines {
		requests << json2.Any({
			'line': json2.Any(line)
		})
	}
	results := c.call('setBreakpoints', Obj({
		'source':      json2.Any({
			'path': json2.Any(c.source)
		})
		'breakpoints': requests
	})).list('breakpoints')
	assert results.len == lines.len
	c.points_by_line.clear()
	for result in results {
		point := Obj(result.as_map())
		if point.text('verified') == 'true' {
			c.points_by_line[point.number('line')] = point.text('id')
		}
	}
	return results
}

fn (mut c DebugClient) start(lines []int) {
	c.launch()
	c.peer.locations = {
		10: ',func="${vbuild.entry_fn}",line="10"'
		20: ',func="caller",line="20"'
		23: ',func="caller",line="23"'
		30: ',func="worker",line="30"'
		33: ',func="worker",line="33"'
		40: ',addr="<MULTIPLE>"},{number="%id.1",func="__anon_fn_4",line="41"},{number="%id.2",func="dispatch",line="40"'
		41: ',func="__anon_fn_4",line="41"'
	}
	for point in c.points(lines) {
		assert Obj(point.as_map()).text('verified') == 'true'
	}
	c.call('configurationDone', Obj{})
	assert c.session.running
}

fn (mut c DebugClient) move(command string, tid int) {
	c.call(command, Obj({
		'threadId': json2.Any(tid)
	}))
	continued := c.event('continued')
	assert continued.number('threadId') == tid
	assert continued.text('allThreadsContinued') == 'true'
	assert c.session.running
	assert c.messages.len == 0
}

fn (c &DebugClient) frame(owner string, line int) string {
	return '{level="0",func="${owner}",fullname="${c.source}",line="${line}"}'
}

fn (mut c DebugClient) stop(tid int, owner string, line int, reason string, number string) {
	c.peer.frames[tid] = c.frame(owner, line)
	c.peer.stacks[tid] = 'frame=' + c.peer.frames[tid]
	if owner in ['worker', '__anon_fn_4'] {
		c.peer.stacks[tid] += ',frame={level="1",func="wrapper"},frame={level="2",func="__vdap_child"}'
	}
	c.session.process('*stopped,reason="${reason}",thread-id="${tid}",bkptno="${number}"')
}

fn (c &DebugClient) paused(tid int, reason string) Obj {
	body := c.event('stopped')
	assert body.number('threadId') == tid
	assert body.text('reason') == reason
	assert body.text('allThreadsStopped') == 'true'
	assert body.list('hitBreakpointIds').len == if reason == 'breakpoint' { 1 } else { 0 }
	assert !c.session.running
	assert c.messages.len == 0
	return body
}

fn (mut c DebugClient) hit(tid int, owner string, line int) {
	number := c.points_by_line[line] or { panic('No breakpoint at line ${line}') }
	c.stop(tid, owner, line, 'breakpoint-hit', number)
	body := c.paused(tid, 'breakpoint')
	assert body.list('hitBreakpointIds')[0].int() == number.int()
}

fn (mut c DebugClient) leave_worker(tid int) {
	number := c.session.g.step.exits[tid] or { panic('Missing exit marker') }
	c.stop(tid, '__vdap_exit', 0, 'breakpoint-hit', number)
}

fn (c &DebugClient) hidden(operation string) {
	assert c.messages.len == 0
	assert c.session.running
	assert c.peer.commands.last() == operation
}

fn (mut c DebugClient) link(parent int, child int, target string) {
	assert c.workers.len == 0
	c.workers <- WorkerIdentity{child, target}
	c.peer.stacks[parent] = 'frame={func="__vdap_link"},frame={func="__vdap_dispatch"},frame=' +
		c.peer.frames[parent]
	c.session.process('*stopped,reason="breakpoint-hit",thread-id="${parent}",bkptno="${c.session.g.step.link}"')
	c.hidden('-exec-finish')
}

fn (mut c DebugClient) launch_step(command string, child int) {
	c.hit(7, 'caller', 20)
	c.move(command, 7)
	c.hidden(if command == 'continue' { '-exec-continue' } else { '-exec-next' })
	c.link(7, child, 'worker')
	c.stop(7, 'caller', 21, 'function-finished', '')
}

fn test_step_over_launch_does_not_enter_worker_without_a_breakpoint() {
	mut c := debug_client()
	c.start([20])
	c.launch_step('next', 41)
	c.paused(7, 'step')
	c.move('next', 7)
	c.hidden('-exec-next')
	assert !c.session.g.step.locked
	c.stop(7, 'caller', 23, 'end-stepping-range', '')
	c.paused(7, 'step')
	assert c.session.g.step.workers.len == 0
}

fn test_step_into_launch_without_worker_breakpoint_and_return() {
	mut c := debug_client()
	c.start([20])
	c.launch_step('stepIn', 41)
	c.hidden('-exec-continue')
	assert c.peer.commands.contains('-thread-select 41')
	assert c.peer.commands.any(it.starts_with('-break-insert -t -p 41 ') && it.contains('--function "worker"'))
	assert c.session.g.step.locked
	c.stop(41, 'worker', 30, 'breakpoint-hit', c.session.g.step.entry)
	c.paused(41, 'step')
	c.move('next', 41)
	c.stop(41, 'worker', 33, 'end-stepping-range', '')
	c.paused(41, 'step')
	c.move('next', 41)
	c.stop(41, 'worker', 34, 'end-stepping-range', '')
	c.hidden('-exec-continue')
	c.leave_worker(41)
	c.paused(7, 'step')
	assert c.peer.commands.last() == '-thread-select 7'
	assert c.session.g.step.workers.len == 0
	assert c.session.g.step.exits.len == 0
}

fn test_continue_honors_worker_breakpoint_and_never_relaunches() {
	mut c := debug_client()
	c.start([20, 33, 23])
	c.launch_step('continue', 41)
	c.hidden('-exec-continue')
	c.hit(41, 'worker', 33)
	exit_marker := c.session.g.step.exits[41]
	c.move('continue', 41)
	c.hidden('-exec-continue')
	assert !c.session.g.step.locked
	assert '-break-delete ' + exit_marker in c.peer.commands
	c.hit(7, 'caller', 23)
	c.move('continue', 7)
	c.session.process('*stopped,reason="exited-normally"')
	assert c.event('exited').number('exitCode') == 0
	c.event('terminated')
	assert c.peer.commands.filter(it == '-exec-run').len == 1
}

fn test_step_over_shows_caller_before_worker_and_step_out_returns_to_caller() {
	mut c := debug_client()
	c.start([20, 30])
	c.launch_step('next', 82)
	c.paused(7, 'step')
	c.move('next', 7)
	c.hidden('-exec-continue')
	assert c.peer.commands.contains('-thread-select 82')
	c.hit(82, 'worker', 30)
	c.move('stepOut', 82)
	c.hidden('-exec-continue')
	assert c.session.g.step.locked
	c.leave_worker(82)
	c.paused(7, 'step')
	c.move('next', 7)
	c.hidden('-exec-next')
	assert !c.session.g.step.locked
}

fn test_deleted_breakpoint_cancels_pending_worker_stop() {
	mut c := debug_client()
	c.start([20, 30])
	c.launch_step('next', 46)
	c.paused(7, 'step')
	removed := c.points_by_line[30]
	c.points([20])
	assert '-break-delete ' + removed in c.peer.commands
	c.move('next', 7)
	c.hidden('-exec-next')
	assert '-thread-select 46' !in c.peer.commands
	assert c.session.g.step.landing.len == 0
}

fn test_unreached_worker_breakpoint_preserves_pending_step() {
	mut c := debug_client()
	c.start([20, 33])
	c.launch_step('next', 41)
	c.paused(7, 'step')
	c.move('next', 7)
	c.hidden('-exec-continue')
	// The worker exits on a different branch before line 33.
	c.leave_worker(41)
	c.hidden('-exec-next')
	c.stop(7, 'caller', 23, 'end-stepping-range', '')
	c.paused(7, 'step')
	assert !c.session.g.step.locked
}

fn test_real_wait_releases_caller_and_hides_runtime_return() {
	mut c := debug_client()
	c.start([20, 23])
	c.launch_step('stepIn', 41)
	c.stop(41, 'worker', 30, 'breakpoint-hit', c.session.g.step.entry)
	c.paused(41, 'step')
	c.move('next', 41)
	c.peer.stacks[41] = 'frame={func="__vdap_wait"},frame={func="receive"},frame=' + c.frame('worker', 30)
	c.session.process('*stopped,reason="breakpoint-hit",thread-id="41",bkptno="${c.session.g.step.wait_event}"')
	c.hidden('-exec-finish')
	assert !c.session.g.step.locked
	assert c.peer.commands[c.peer.commands.len - 2] == '-stack-select-frame 1'
	c.stop(41, 'worker', 30, 'function-finished', '')
	c.hidden('-exec-next')
	c.stop(41, 'worker', 31, 'end-stepping-range', '')
	c.paused(41, 'step')
	c.move('stepOut', 41)
	c.leave_worker(41)
	// The caller has advanced. Returning to a stale frame would be wrong.
	c.hidden('-exec-continue')
	c.hit(7, 'caller', 23)
}

fn test_finishing_on_launch_line_steps_past_lowered_instructions() {
	mut c := debug_client()
	c.start([20])
	c.hit(7, 'caller', 20)
	c.move('stepIn', 7)
	c.link(7, 51, 'worker')
	c.stop(7, 'caller', 20, 'function-finished', '')
	c.hidden('-exec-next')
	c.stop(7, 'caller', 21, 'end-stepping-range', '')
	c.hidden('-exec-continue')
	assert c.session.g.step.workers[51].parent == 7
}

fn test_normal_calls_step_in_and_out_without_switching_threads() {
	mut c := debug_client()
	c.start([10])
	c.hit(7, vbuild.entry_fn, 10)
	c.move('stepIn', 7)
	c.hidden('-exec-step')
	c.stop(7, 'caller', 20, 'end-stepping-range', '')
	c.paused(7, 'step')
	c.move('stepOut', 7)
	c.hidden('-exec-finish')
	c.stop(7, vbuild.entry_fn, 12, 'function-finished', '')
	c.paused(7, 'step')
	assert !c.session.g.step.locked
}

fn test_invalid_configuration_and_stale_metadata_cannot_run() {
	mut c := debug_client()
	c.reject('configurationDone', Obj{}, 'Missing launch')
	c.launch()
	c.session.g.digest = 'different-build'
	c.reject('configurationDone', Obj{}, 'stale metadata')
	assert '-exec-run' !in c.peer.commands
	assert !c.session.running
	c.call('terminate', Obj{})
	assert c.session.done
}

fn (mut c DebugClient) active_frame(tid int, line int) int {
	body := c.call('stackTrace', Obj({
		'threadId': json2.Any(tid)
	}))
	frame := Obj(body.list('stackFrames')[0].as_map())
	assert frame.number('line') == line
	assert frame.obj('source').text('path') == c.source
	return frame.number('id')
}

fn (mut c DebugClient) locals_ref(frame int) int {
	body := c.call('scopes', Obj({
		'frameId': json2.Any(frame)
	}))
	scope := Obj(body.list('scopes')[0].as_map())
	assert scope.text('name') == 'V'
	return scope.number('variablesReference')
}

fn (mut c DebugClient) variables(reference int) []json2.Any {
	body := c.call('variables', Obj({
		'variablesReference': json2.Any(reference)
	}))
	return body.list('variables')
}

fn hover_args(frame int, expression string) Obj {
	return Obj({
		'frameId':    json2.Any(frame)
		'context':    'hover'
		'expression': expression
	})
}

fn (mut c DebugClient) scores(values []int) {
	c.peer.values = {
		'whatis scores':                       'type = Array'
		'(long long)((scores).len)':           values.len.str()
		'(long long)((scores).cap)':           values.len.str()
		'(long long)((scores).element_size)':  '8'
		'(long long)(sizeof(i64))':            '8'
		'(unsigned long long)((scores).data)': '4096'
	}
	for index, value in values {
		item := '((i64*)(scores).data)[${index}]'
		c.peer.values['whatis ' + item] = 'type = i64'
		c.peer.values['(unsigned long long)(sizeof(${item}))'] = '8'
		c.peer.values['(long long)(${item})'] = value.str()
	}
}

fn test_locals_and_hover_follow_current_frame_and_expire_on_resume() {
	mut c := debug_client()
	c.start([20, 23])
	c.hit(7, 'caller', 20)
	frame := c.active_frame(7, 20)
	early := Obj(c.variables(c.locals_ref(frame))[0].as_map())
	assert early.text('name') == 'scores'
	assert early.text('value') == '<not initialized>'
	assert early.number('variablesReference') == 0
	assert !c.peer.commands.any(it.contains('whatis scores'))

	c.move('continue', 7)
	c.hit(7, 'caller', 23)
	c.scores([7, 9, 12, 21])
	current := c.active_frame(7, 23)
	assert current != frame
	locals := c.locals_ref(current)
	entry := Obj(c.variables(locals)[0].as_map())
	assert entry.text('type') == '[]int'
	assert entry.text('value') == '[4]'
	assert c.variables(entry.number('variablesReference')).len == 4
	commands := c.peer.commands.len
	tip := c.call('evaluate', hover_args(current, 'scores'))
	assert tip.text('result') == '[7, 9, 12, ...]'
	reference := tip.number('variablesReference')
	page := c.call('variables', Obj({
		'variablesReference': json2.Any(reference)
		'start':              1
		'count':              2
	})).list('variables')
	assert page.len == 2
	assert Obj(page[0].as_map()).text('name') == '[1]'
	assert Obj(page[1].as_map()).text('value') == '12'
	indexed := c.call('evaluate', hover_args(current, 'scores[1]'))
	assert indexed.text('result') == '9'
	assert indexed.number('variablesReference') == 0
	assert c.session.lookup('scores[1]') == 'scores[1] = 9'
	c.reject('evaluate', hover_args(current, 'scores[20]'), 'Value unavailable')
	c.reject('evaluate', hover_args(current, 'scores.pop()'), 'Unsupported V expression')
	c.reject('setVariable', Obj({
		'variablesReference': json2.Any(reference)
	}), 'read only')
	assert c.peer.commands.len == commands

	c.move('continue', 7)
	assert c.session.lookup('scores[1]') == ''
	for ref in [locals, reference] {
		c.reject('variables', Obj({
			'variablesReference': json2.Any(ref)
		}), 'Expired V reference')
	}
	c.reject('evaluate', hover_args(current, 'scores'), 'Value unavailable')
}

fn test_stop_refreshes_values_and_rejects_incompatible_arrays() {
	mut c := debug_client()
	c.start([23])
	for value in [12, 29] {
		c.hit(7, 'caller', 23)
		c.scores([value])
		frame := c.active_frame(7, 23)
		tip := c.call('evaluate', hover_args(frame, 'scores[0]'))
		assert tip.text('result') == value.str()
		c.move('continue', 7)
	}
	c.hit(7, 'caller', 23)
	c.peer.values['(long long)((scores).cap)'] = '0'
	frame := c.active_frame(7, 23)
	item := Obj(c.variables(c.locals_ref(frame))[0].as_map())
	assert item.text('value') == '<incompatible array layout>'
	assert item.number('variablesReference') == 0
}

fn test_invalid_line_and_function_declaration_binding() {
	mut c := debug_client()
	c.launch()
	c.peer.locations[30] = ',func="worker",line="30"'
	results := c.points([29, 32])
	assert Obj(results[0].as_map()).number('line') == 30
	bad := Obj(results[1].as_map())
	assert bad.text('verified') == 'false'
	assert bad.text('message').contains('No executable V statement')
	assert !c.peer.commands.any(it.ends_with('--line 32'))
}

fn test_pause_exception_and_recovery() {
	mut c := debug_client()
	c.start([23])
	c.call('pause', Obj{})
	assert c.peer.commands.last() == '-exec-interrupt'
	c.peer.frames[7] = c.frame(vbuild.entry_fn, 10)
	c.session.process('*stopped,reason="signal-received",signal-name="SIGSEGV",thread-id="7"')
	c.paused(7, 'exception')
	threads := c.call('threads', Obj{}).list('threads')
	assert threads.len == 2
	assert Obj(threads[1].as_map()).text('name') == 'worker'
	c.move('continue', 7)
	c.hit(7, 'caller', 23)
	assert c.peer.commands.filter(it == '-exec-run').len == 1
}

fn test_anonymous_launch_has_no_accidental_worker_breakpoint() {
	for command in ['next', 'stepIn'] {
		mut c := debug_client()
		c.start([40])
		bp := c.points_by_line[40]
		assert '-break-disable ${bp}.1' in c.peer.commands
		assert '-break-disable ${bp}.2' !in c.peer.commands
		assert c.session.g.step.breaks[bp] == 'dispatch'
		c.hit(7, 'dispatch', 40)
		c.move(command, 7)
		c.link(7, 53, '__anon_fn_4')
		c.stop(7, 'dispatch', 45, 'function-finished', '')
		if command == 'next' {
			c.paused(7, 'step')
			c.move('next', 7)
			c.hidden('-exec-next')
			assert '-thread-select 53' !in c.peer.commands
		} else {
			c.hidden('-exec-continue')
			assert c.peer.commands.any(it.contains('-p 53 ') && it.contains('--function "__anon_fn_4"'))
			c.stop(53, '__anon_fn_4', 41, 'breakpoint-hit', c.session.g.step.entry)
			c.paused(53, 'step')
			c.move('stepOut', 53)
			c.leave_worker(53)
			c.paused(7, 'step')
		}
	}
}

fn test_two_launches_of_same_function_use_distinct_workers() {
	mut c := debug_client()
	c.start([20])
	for tid in [41, 92] {
		c.launch_step('stepIn', tid)
		c.hidden('-exec-continue')
		assert c.session.g.step.workers.keys() == [tid]
		assert c.peer.commands[c.peer.commands.len - 2] == '-thread-select ${tid}'
		c.stop(tid, 'worker', 30, 'breakpoint-hit', c.session.g.step.entry)
		c.paused(tid, 'step')
		c.move('stepOut', tid)
		c.leave_worker(tid)
		c.paused(7, 'step')
		c.move('continue', 7)
	}
}

fn test_unknown_worker_target_keeps_the_caller_visible() {
	mut c := debug_client()
	c.start([20])
	c.hit(7, 'caller', 20)
	c.move('stepIn', 7)
	c.link(7, 41, 'library_function')
	c.stop(7, 'caller', 21, 'function-finished', '')
	c.paused(7, 'step')
	assert c.session.g.step.workers.len == 0
	assert '-thread-select 41' !in c.peer.commands
}

fn test_missing_worker_identity_is_reported_to_the_client() {
	mut c := debug_client()
	c.start([20])
	c.hit(7, 'caller', 20)
	c.move('stepIn', 7)
	c.session.process('*stopped,reason="breakpoint-hit",thread-id="7",bkptno="${c.session.g.step.link}"')
	err := c.event('output')
	assert err.text('category') == 'stderr'
	assert err.text('output').contains('Missing worker identity')
	c.paused(7, 'exception')
	assert c.session.g.step.workers.len == 0
}

fn test_breakpoint_without_explicit_thread_uses_current_thread() {
	mut c := debug_client()
	c.start([23])
	c.peer.frames[7] = c.frame('caller', 23)
	c.session.process('*stopped,reason="breakpoint-hit",bkptno="${c.points_by_line[23]}"')
	body := c.paused(7, 'breakpoint')
	assert body.list('hitBreakpointIds')[0].int() == c.points_by_line[23].int()
}

fn test_requested_interrupt_is_a_pause_but_unrequested_signal_is_an_exception() {
	mut c := debug_client()
	c.start([23])
	c.call('pause', Obj{})
	c.peer.frames[7] = c.frame('caller', 21)
	c.session.process('*stopped,reason="signal-received",signal-name="SIGINT",thread-id="7"')
	c.paused(7, 'pause')
	c.move('continue', 7)
	c.session.process('*stopped,reason="signal-received",signal-name="SIGINT",thread-id="7"')
	c.paused(7, 'exception')
}

fn test_nested_launches_return_to_the_correct_frame_and_isolate_locals() {
	mut c := debug_client()
	c.start([20])
	c.launch_step('stepIn', 41)
	c.stop(41, 'worker', 30, 'breakpoint-hit', c.session.g.step.entry)
	c.paused(41, 'step')
	worker := c.active_frame(41, 30)
	caller := c.active_frame(7, 21)
	assert c.variables(c.locals_ref(worker)).len == 0
	assert Obj(c.variables(c.locals_ref(caller))[0].as_map()).text('name') == 'scores'
	assert c.peer.selected == 41
	c.reject('evaluate', hover_args(worker, 'scores'), 'Value unavailable')
	c.move('next', 41)
	c.stop(41, 'worker', 31, 'end-stepping-range', '')
	c.paused(41, 'step')
	c.move('stepIn', 41)
	c.link(41, 92, 'worker')
	c.stop(41, 'worker', 33, 'function-finished', '')
	c.hidden('-exec-continue')
	c.stop(92, 'worker', 30, 'breakpoint-hit', c.session.g.step.entry)
	c.paused(92, 'step')
	for tid in [92, 41] {
		parent := if tid == 92 { 41 } else { 7 }
		c.move('stepOut', tid)
		c.hidden('-exec-continue')
		c.leave_worker(tid)
		c.paused(parent, 'step')
		assert c.peer.selected == parent
		c.active_frame(parent, if parent == 41 { 33 } else { 21 })
	}
	assert c.session.g.step.workers.len == 0
}

fn test_continue_during_wait_does_not_invent_a_step() {
	mut c := debug_client()
	c.start([20, 33, 23])
	c.launch_step('continue', 41)
	c.hidden('-exec-continue')
	c.stop(41, '__vdap_wait', 0, 'breakpoint-hit', c.session.g.step.wait_event)
	c.hidden('-exec-continue')
	assert !c.session.g.step.locked
	c.hit(41, 'worker', 33)
	c.move('continue', 41)
	c.hit(7, 'caller', 23)
}

fn test_runtime_arguments_are_forwarded_once_and_configuration_errors_are_recoverable() {
	mut c := debug_client()
	c.call('initialize', Obj{})
	c.event('initialized')
	c.reject('launch', Obj({
		'program':   json2.Any('sample.exe')
		'buildArgs': [json2.Any('-cc'), json2.Any('tcc')]
	}), 'buildArgs requires a source')
	assert !c.session.configured
	c.peer.locations[10] = ',func="${vbuild.entry_fn}",line="10"'
	c.call('launch', Obj({
		'program':     json2.Any('sample.exe')
		'args':        [json2.Any('3330'), json2.Any('with spaces')]
		'vStopAtMain': true
	}))
	assert c.session.g.entry_line == 10
	c.call('configurationDone', Obj{})
	c.stop(7, vbuild.entry_fn, 10, 'end-stepping-range', '')
	c.paused(7, 'step')
	c.move('continue', 7)
	args := c.peer.commands.filter(it.starts_with('-exec-arguments'))
	assert args == ['-exec-arguments "3330" "with spaces"']
	assert c.peer.commands.filter(it == '-exec-run').len == 1
}

fn test_hover_and_variables_expand_nested_structs_without_evaluating_code() {
	mut c := debug_client()
	c.start([23])
	c.hit(7, 'caller', 23)
	frame := c.active_frame(7, 23)
	home := object_local('home', 'Address', [scalar('zip', 'int', '42')])
	mut scores := [scalar('[0]', 'int', '7'), scalar('[1]', 'int', '9')]
	mut people := [object_local('[0]', 'Person', [scalar('name', 'string', '"Ada"'), home,
		array_local('scores', '[]int', mut scores, 2)])]
	c.session.locals = [array_local('team', '[]Person', mut people, 1)]
	commands := c.peer.commands.len
	tip := c.call('evaluate', hover_args(frame, 'team[0]'))
	assert tip.text('result') == '{name: "Ada", home: {...}, scores: [7, 9]}'
	fields := c.variables(tip.number('variablesReference'))
	assert fields.len == 3
	nested := c.variables(Obj(fields[1].as_map()).number('variablesReference'))
	assert Obj(nested[0].as_map()).text('value') == '42'
	assert c.call('evaluate', hover_args(frame, 'team[0].scores[1]')).text('result') == '9'
	assert c.session.lookup('team[0].home.zip') == 'team[0].home.zip = 42'
	for expr in ['team[-1]', 'team[i]', 'team[0].name.str()', 'team[0].home.zip = 0'] {
		c.reject('evaluate', hover_args(frame, expr), 'Unsupported V expression')
	}
	assert c.peer.commands.len == commands
}

fn test_failed_step_preserves_current_frame_and_can_be_retried() {
	mut c := debug_client()
	c.start([23])
	c.hit(7, 'caller', 23)
	c.scores([12])
	frame := c.active_frame(7, 23)
	ref := c.locals_ref(frame)
	c.peer.reject_once = '-exec-next'
	c.reject('next', Obj({
		'threadId': json2.Any(7)
	}), 'Command rejected')
	assert c.messages.len == 0
	assert !c.session.running
	assert Obj(c.variables(ref)[0].as_map()).text('value') == '[1]'
	c.move('next', 7)
	c.hidden('-exec-next')
	c.reject('variables', Obj({
		'variablesReference': json2.Any(ref)
	}), 'Expired V reference')
}

fn test_output_interleaved_with_mi_reply_is_delivered_in_order() {
	mut c := debug_client()
	c.start([10])
	c.peer.lines <- '@' + json2.encode('first, "value"\n')
	c.peer.lines <- '@' + json2.encode('second\n')
	c.call('threads', Obj{})
	assert c.session.g.events.len == 2
	for line in c.session.g.events {
		c.session.process(line)
	}
	for expected in ['first, "value"\n', 'second\n'] {
		output := c.event('output')
		assert output.text('category') == 'stdout'
		assert output.text('output') == expected
	}
	assert c.messages.len == 0
}

fn test_stack_paging_and_native_scopes_keep_arguments_separate() {
	mut c := debug_client()
	c.start([23])
	c.hit(7, 'caller', 23)
	c.peer.stacks[7] += ',frame={level="1",func="external"},frame={level="2",func="origin"}'
	page := c.call('stackTrace', Obj({
		'threadId':   json2.Any(7)
		'startFrame': 1
		'levels':     1
	}))
	assert page.number('totalFrames') == 3
	assert page.list('stackFrames').len == 1
	frame := Obj(page.list('stackFrames')[0].as_map())
	assert frame.text('name') == 'external'
	scopes := c.call('scopes', Obj({
		'frameId': json2.Any(frame.number('id'))
	})).list('scopes')
	assert scopes.map(Obj(it.as_map()).text('name')) == ['Arguments', 'Locals', 'Registers', 'Globals']
	assert !c.peer.commands.contains('-stack-list-variables --all-values')
	for i, name in ['input', 'total'] {
		items := c.variables(Obj(scopes[i].as_map()).number('variablesReference'))
		assert items.len == 1
		item := Obj(items[0].as_map())
		assert item.text('name') == name
		assert item.text('value') == if i == 0 { 'a,b' } else { '12' }
	}
}

fn test_user_breakpoint_wins_over_internal_wait_on_the_same_line() {
	mut c := debug_client()
	c.start([20])
	c.launch_step('stepIn', 41)
	c.stop(41, 'worker', 30, 'breakpoint-hit', c.session.g.step.entry)
	c.paused(41, 'step')
	c.points([30])
	c.move('next', 41)
	c.peer.stacks[41] = 'frame={func="__vdap_wait"},frame={func="receive"},frame=' + c.frame('worker', 30)
	c.session.process('*stopped,reason="breakpoint-hit",thread-id="41",bkptno="${c.session.g.step.wait_event}"')
	c.hidden('-exec-finish')
	c.hit(41, 'worker', 30)
	assert c.session.g.step.waiting == 0
}

fn test_hover_does_not_send_watch_or_console_expressions_to_gdb() {
	mut c := debug_client()
	c.start([23])
	c.hit(7, 'caller', 23)
	c.scores([7])
	frame := c.active_frame(7, 23)
	c.variables(c.locals_ref(frame))
	c.peer.values['6 + 7'] = '13'
	c.peer.values['show value'] = 'value = 7'
	before := c.peer.commands.len
	c.reject('evaluate', hover_args(frame, '6 + 7'), 'Unsupported V expression')
	assert c.peer.commands.len == before
	watch := c.call('evaluate', Obj({
		'context':    json2.Any('watch')
		'expression': '6 + 7'
	}))
	assert watch.text('result') == '13'
	console := c.call('evaluate', Obj({
		'context':    json2.Any('repl')
		'expression': 'show value'
	}))
	assert console.text('result') == 'value = 7'
}

fn test_dap_exit_events_preserve_gdb_status_notation() {
	for code, expected in {'052': 42, '0177': 127, '0377': 255, '42': 42, '0x2a': 42, '': 0} {
		mut c := debug_client()
		c.session.process('*stopped,reason="exited",exit-code="${code}"')
		assert c.event('exited').number('exitCode') == expected
		c.event('terminated')
		assert c.messages.len == 0
	}
}

fn test_launch_rejects_malformed_argument_lists_before_starting_gdb() {
	mut c := debug_client()
	for key in ['args', 'buildArgs'] {
		mut cfg := Obj({'program': json2.Any('sample.exe')})
		cfg[key] = '3330'
		c.reject('launch', cfg, key + ' must be an array of strings')
		cfg[key] = [json2.Any('valid'), json2.Any(3330)]
		c.reject('launch', cfg, key + '[1] must be a string')
		cfg[key] = [json2.Any('a\x00b')]
		c.reject('launch', cfg, key + '[0] contains a NUL')
	}
	assert c.peer.commands.len == 0
}

fn test_arguments_are_single_mi_line_even_with_escapes_and_non_ascii_input() {
	mut c := debug_client()
	c.call('launch', Obj({
		'program': json2.Any('sample.exe')
		'args':    ['3330', '', 'á🌊', 'a\n"-d"', 'x\\', '>', '~1234'].map(json2.Any(it))
	}))
	assert '-gdb-set environment VDAP_ESCAPED_ARGS=1' in c.peer.commands
	commands := c.peer.commands.filter(it.starts_with('-exec-arguments'))
	$if windows {
		assert commands == ['-exec-arguments "3330" "" "~00e1~d83c~df0a" "a~000a~0022-d~0022" "x~005c" "~003e" "~007e1234"']
	} $else {
		assert commands == ['-exec-arguments "3330" "" "~c3~a1~f0~9f~8c~8a" "a~0a~22-d~22" "x~5c" "~3e" "~7e1234"']
	}
}

fn test_stop_at_main_reports_entry_then_preserves_user_breakpoint_id() {
	mut c := debug_client()
	c.peer.locations[10] = ',func="${vbuild.entry_fn}",line="10"'
	c.peer.locations[12] = ',func="${vbuild.entry_fn}",line="12"'
	c.call('launch', Obj({
		'program':     json2.Any('sample.exe')
		'vStopAtMain': true
	}))
	c.points([12])
	c.call('configurationDone', Obj{})
	c.stop(7, vbuild.entry_fn, 10, 'breakpoint-hit', c.session.g.entry_breakpoint)
	c.paused(7, 'entry')
	c.move('continue', 7)
	c.hit(7, vbuild.entry_fn, 12)
}

fn test_epilogues_do_not_expose_dead_locals_or_stop_in_runtime() {
	mut c := debug_client()
	c.start([23])
	c.hit(7, 'caller', 23)
	c.move('next', 7)
	c.stop(7, 'caller', 24, 'end-stepping-range', '')
	c.hidden('-exec-next')
	c.stop(7, vbuild.entry_fn, 12, 'end-stepping-range', '')
	c.paused(7, 'step')
	c.move('next', 7)
	c.stop(7, vbuild.entry_fn, 13, 'end-stepping-range', '')
	c.hidden('-exec-continue')
	c.session.process('*stopped,reason="exited-normally"')
	assert c.event('exited').number('exitCode') == 0
	c.event('terminated')
}

fn test_breakpoints_ignore_compiler_cleanup_but_keep_real_one_line_statements() {
	mut c := debug_client()
	c.launch()
	for bp in c.points([13, 24, 34]) {
		assert Obj(bp.as_map()).text('verified') == 'false'
	}
	assert c.session.g.resolve_line(c.source, 50)! == 50
	c.call('configurationDone', Obj{})
	c.stop(7, 'caller', 23, 'end-stepping-range', '')
	c.paused(7, 'step')
	c.move('next', 7)
	c.stop(7, 'short', 50, 'end-stepping-range', '')
	c.paused(7, 'step')
}

fn test_step_out_of_main_keeps_breakpoints_and_avoids_native_startup() {
	mut c := debug_client()
	c.start([10, 23])
	c.hit(7, vbuild.entry_fn, 10)
	c.move('stepOut', 7)
	c.hidden('-exec-continue')
	c.hit(7, 'caller', 23)
}

fn test_gdb_cannot_silently_move_a_verified_breakpoint() {
	for location in [',func="caller",line="23"', ',func="caller",line="21",fullname="other.v"'] {
		mut c := debug_client()
		c.launch()
		c.peer.locations[21] = location
		invalid := Obj(c.points([21])[0].as_map())
		assert invalid.text('verified') == 'false'
		assert invalid.text('message').contains('could not bind')
		assert c.peer.commands.last() == '-break-delete ' + c.peer.breakpoint.str()
		assert c.session.g.step.breaks.len == 0
	}
}

fn test_only_internal_prologue_steps_are_consumed() {
	mut c := debug_client()
	c.start([10])
	c.hit(7, vbuild.entry_fn, 10)
	c.move('stepIn', 7)
	c.peer.frames[7] = '{func="caller",file="<vdap-prologue>",line="1"}'
	c.session.process('*stopped,reason="end-stepping-range",thread-id="7"')
	c.hidden('-exec-next')
	c.stop(7, 'caller', 20, 'end-stepping-range', '')
	c.paused(7, 'step')
	c.move('next', 7)
	c.peer.frames[7] = '{func="caller",file="<vdap-prologue>",line="1"}'
	c.session.process('*stopped,reason="signal-received",signal-name="SIGSEGV",thread-id="7"')
	c.paused(7, 'exception')
}
