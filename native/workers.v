module native

import json2
import msdebug
import strconv
import vbuild

struct Launch {
	parent  int
	child   int
	target  string
	command string
	at      int
}

struct StepState {
mut:
	link       string
	filter     string
	wait_event string
	locked     bool
	waiting    int
	exits      map[int]string
	entry      string
	origin     string
	command    string
	active     int
	breaks     map[string]string
	// The parent finishes the launch before the child can run user code.
	finishing map[int]Launch
	landing   map[int]Launch
	workers   map[int]Launch
}

fn (mut g Gdb) install_events() ! {
	if !g.meta.functions.any(it.launches.len > 0) { return }
	// Break at the exact entry PC, before the Windows x64 ABI arguments
	// are spilled. The markers are private to the debug compiler.
	g.step.link = mi_field(g.mi('-break-insert *__vdap_link')!, 'number')
	g.step.wait_event = mi_field(g.mi('-break-insert -d *__vdap_wait')!, 'number')
	if g.step.link == '' || g.step.wait_event == '' { return error('Missing V thread markers') }
}

fn (mut g Gdb) lock_thread(single bool) ! {
	if single == g.step.locked { return }
	g.mi('-gdb-set scheduler-locking ' + if single { 'on' } else { 'off' })!
	g.mi((if single { '-break-enable ' } else { '-break-disable ' }) + g.step.wait_event)!
	g.step.locked = single
}

fn (mut g Gdb) run_thread(id int, op string, single bool) ! {
	if id > 0 { g.mi('-thread-select ${id}')! }
	g.lock_thread(single)!
	g.mi(op)!
}

// A link unrelated to the command must never interrupt GDB's pending
// 'next' (e.g. stepping over a function which starts its own workers).
// GDB can skip those links without losing its internal step breakpoint.
fn (mut g Gdb) watch_launches(stepping int) ! {
	if g.step.link == '' { return }
	mut conditions := []string{}
	if stepping > 0 { conditions << r'$_thread == ' + stepping.str() }
	for _, name in g.step.breaks {
		if name == '' || !g.meta.functions.any(it.name == name) { continue }
		reg := $if windows { r'$rdx' } $else { r'$rsi' }
		expr := reg + ' == (void*) &' + name
		if expr !in conditions { conditions << expr }
	}
	filter := if conditions.len == 0 { '0' } else { conditions.join(' || ') }
	if g.step.filter == filter { return }
	g.mi('-break-condition ' + g.step.link + ' ' + json2.encode(filter))!
	g.step.filter = filter
}

fn (mut g Gdb) resume(command string, id int) ! {
	g.step.command = command
	g.step.active = id
	g.step.origin = ''
	if command == 'continue' {
		for _, bp in g.step.exits { g.mi('-break-delete ' + bp) or {} }
		g.step.exits.clear()
		g.step.workers.clear()
	}
	if id > 0 { g.mi('-thread-select ${id}')! }
	if pending := g.step.landing[id] {
		g.step.landing.delete(id)
		if pending.target in g.step.breaks.values() {
			g.watch_launches(0)!
			g.start_worker(Launch{ ...pending, command: 'handoff' })!
			return
		}
	}
	frame := g.mi('-stack-info-frame')!
	owner := mi_field(frame, 'func')
	line := mi_field(frame, 'line').int()
	mapped := g.function_map(owner, step_source(mi_field(frame, 'fullname'))) or { vbuild.FunctionMap{} }
	launch := line in mapped.launches && command in ['next', 'stepIn']
	g.watch_launches(if launch { id } else { 0 })!
	if launch { g.step.origin = owner }
	if job := g.step.workers[id] {
		if command == 'stepOut' && job.target == owner && g.at_root_worker()! {
			g.run_thread(id, '-exec-continue', true)!
			return
		}
	}
	op := match command {
		'continue' { '-exec-continue' }
		'stepOut' { if mapped.name == vbuild.entry_fn { '-exec-continue' } else { '-exec-finish' } }
		'next' { '-exec-next' }
		'stepIn' {
			if launch { '-exec-next' } else { '-exec-step' }
		}
		else { return error('Unsupported resume command: ' + command) }
	}
	// Creation and join require the other threads to be runnable.
	g.run_thread(id, op, id in g.step.workers && !launch && command != 'continue')!
}

fn (mut g Gdb) at_root_worker() !bool {
	rows := mi_rows(g.mi('-stack-list-frames')!, 'stack')
	return rows.len >= 3 && rows[2]['func'] == '__vdap_child'
}

fn (mut g Gdb) thread_by_os_id(os_id u64) !int {
	for row in mi_rows(g.mi('-thread-info')!, 'threads') {
		target_id := row['target-id']
		raw := $if windows {
			target_id.all_after_last('.').all_before(' ')
		} $else {
			target_id.all_after('LWP ').all_before(')')
		}
		n := strconv.parse_uint(raw, 0, 64) or { continue }
		if n == os_id { return row['id'].int() }
	}
	return error('GDB could not identify the new V thread ${os_id}')
}

struct WorkerIdentity {
	id     int
	target string
}

fn resolve_native_worker(mut g Gdb) !WorkerIdentity {
	id_reg := $if windows { r'$ecx' } $else { r'$rdi' }
	fn_reg := $if windows { r'$rdx' } $else { r'$rsi' }
	os_id := g.read_unsigned(id_reg)!
	// p/a resolves full DWARF symbols even when a PE has no COFF symbol table.
	sym := g.cli('p/a ' + fn_reg)!.all_after('<').all_before('>')
	return WorkerIdentity{g.thread_by_os_id(os_id)!, sym}
}

fn (mut g Gdb) on_link(parent int) ! {
	worker := g.resolve_worker(mut g)!
	frames := mi_rows(g.mi('-stack-list-frames 0 2')!, 'stack')
	if frames.len < 3 { return error('Missing V launch frame') }
	line := frames[2]['line'].int()
	cmd := if parent == g.step.active && frames[2]['func'] == g.step.origin && g.step.command in [
		'next',
		'stepIn',
	] {
		g.step.command
	} else {
		'continue'
	}
	job := Launch{parent, worker.id, worker.target, cmd, line}
	if cmd == 'continue' && worker.target !in g.step.breaks.values() {
		g.run_thread(parent, '-exec-continue', false)!
		return
	}
	g.step.finishing[parent] = job
	g.lock_thread(true)!
	g.mi('-stack-select-frame 1')!
	g.mi('-exec-finish')!
}

fn (mut g Gdb) start_worker(job Launch) ! {
	g.step.exits[job.child] = mi_field(g.mi('-break-insert -t -p ${job.child} *__vdap_exit')!, 'number')
	if job.command == 'stepIn' {
		for f in g.meta.functions {
			if f.name != job.target { continue }
			// GDB resolves the function's first instruction after the prologue.
			bp := g.mi('-break-insert -t -p ${job.child} --source ' + json2.encode(f.file.replace('\\', '/')) + ' --function ' + json2.encode(f.name))!
			g.step.entry = mi_field(bp, 'number')
			break
		}
	}
	g.step.workers[job.child] = job
	g.run_thread(job.child, '-exec-continue', true)!
}

// At a real semaphore wait the parked parent may be the sender. Release
// it and finish the native wait back to the first mapped V frame. Once
// other threads can advance, the original parent location is no longer valid.
fn (mut g Gdb) on_wait(id int) ! {
	g.lock_thread(false)!
	for tid, job in g.step.workers {
		g.step.workers[tid] = Launch{ ...job, parent: 0 }
	}
	if id == g.step.active && g.step.command in ['next', 'stepIn'] {
		frames := mi_rows(g.mi('-stack-list-frames')!, 'stack')
		for i, frame in frames {
			if i == 0 || !g.is_source(frame['fullname']) { continue }
			g.step.waiting = frame['line'].int()
			g.mi('-stack-select-frame ${i - 1}')!
			g.mi('-exec-finish')!
			return
		}
	}
	g.mi('-exec-continue')!
}

// Zero consumes an internal event. A different id selects the parked V
// caller after stepping out of a worker, without a stop in the C runtime.
fn (mut g Gdb) stopped(id int, info string, reason string, number string) !int {
	file := mi_field(info, 'file')
	is_prologue := file == msdebug.prologue_file || file == '<generated>' || file.ends_with('/<generated>')
	if is_prologue && (reason == 'end-stepping-range' || (number != '' && number == g.step.entry)) {
		g.run_thread(id, '-exec-next', g.step.locked)!
		return 0
	}
	if number != '' && number == g.step.wait_event {
		g.on_wait(id)!
		return 0
	}
	if g.step.waiting != 0 {
		line := g.step.waiting
		g.step.waiting = 0
		if id == g.step.active && reason in ['', 'function-finished', 'end-stepping-range'] && mi_field(info, 'line').int() == line {
			g.run_thread(id, '-exec-next', false)!
			return 0
		}
	}
	if number != '' && number == g.step.link {
		g.on_link(id)!
		return 0
	}
	if number != '' && number == g.step.exits[id] {
		g.step.exits.delete(id)
		job := g.step.workers[id] or {
			g.run_thread(id, '-exec-continue', false)!
			return 0
		}
		g.step.workers.delete(id)
		// A breakpoint in a conditional branch may never be reached. In
		// that case the pending step still belongs to the parked caller.
		if job.command == 'handoff' && job.parent == g.step.active && g.step.command != 'continue' {
			g.resume(g.step.command, job.parent)!
			return 0
		}
		if job.parent != 0 && g.step.command != 'continue' && (id == g.step.active || job.command == 'stepIn') {
			g.mi('-thread-select ${job.parent}')!
			return job.parent
		}
		g.run_thread(id, '-exec-continue', false)!
		return 0
	}
	if job := g.step.finishing[id] {
		if reason in ['end-stepping-range', 'function-finished'] && mi_field(info, 'line').int() == job.at {
			g.run_thread(id, '-exec-next', true)!
			return 0
		}
		g.step.finishing.delete(id)
		if job.command == 'next' || !g.meta.functions.any(it.name == job.target) || reason !in [
			'end-stepping-range',
			'function-finished',
		] {
			if job.target in g.step.breaks.values() { g.step.landing[id] = job }
			return id
		}
		g.start_worker(job)!
		return 0
	}
	// The compiler gives cleanup a line of its own, outside the executable
	// statement list. The frame may already be torn down at that address.
	if g.step.command != 'continue' && reason in ['end-stepping-range', 'function-finished'] {
		owner := mi_field(info, 'func')
		if f := g.function_map(owner, step_source(mi_field(info, 'fullname'))) {
			if f.end == mi_field(info, 'line').int() && f.end !in f.lines {
				if owner == vbuild.entry_fn {
					g.run_thread(id, '-exec-continue', false)!
				} else if id in g.step.workers && owner == g.step.workers[id].target && g.at_root_worker()! {
					g.run_thread(id, '-exec-continue', true)!
				} else {
					g.run_thread(id, '-exec-next', id in g.step.workers)!
				}
				return 0
			}
		}
	}
	return id
}
