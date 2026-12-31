module vcheck

import hoveripc
import json2
import os
import time

fn converter_profile(root string) !Object {
	return read_profile(os.join_path(os.dir(root), 'convert_pdf_to_db', '.winc', 'run.json'),
		'VDAP (Convert PDF to DB)')
}

fn converter_breakpoints(source string) ![]int {
	lines := os.read_lines(source)!
	declaration := lines.index('fn main() {')
	expect(declaration >= 0, 'Could not find the converter main declaration')!
	markers := ["println('🚀", 'pdf_files :=', 'mut imported_pdfs :=']
	mut points := []int{cap: markers.len + 1}
	for i in declaration + 1 .. lines.len {
		if lines[i] == '}' {
			break
		}
		statement := lines[i].trim_space()
		if statement == '' || statement.starts_with('//') {
			continue
		}
		if points.len == 0 {
			equal(statement, 'mut b := benchmark.new_benchmark()', 'first converter statement')!
			points << i + 1
		} else if statement.starts_with(markers[points.len - 1]) {
			points << i + 1
			if points.len == markers.len + 1 {
				return points
			}
		}
	}
	return error('Could not find the expected breakpoints in converter main')
}

fn check_sqlite(root string) ! {
	profile := converter_profile(root)!
	expect(profile.flag('vStopAtMain'), 'SQLite profile must stop at main')!
	program := profile.text('program')
	equal(program, slash(os.join_path(root, '.build', 'convert_pdf_to_db.exe')), 'SQLite program')!
	meta := json2.decode[Object](os.read_file(program + '.json')!)!
	types := meta.list('locals').map(Object(it.as_map()).text('type'))
	expect('db.sqlite.DB' in types, 'SQLite local type missing')!
	expect(!types.any(it.starts_with('db.pg.')), 'Unexpected PostgreSQL type in SQLite build')!
	points := converter_breakpoints(os.join_path(profile.text('cwd'), 'main.v'))!

	os.chdir(profile.text('cwd'))!
	defer { os.chdir(root) or {} }
	mut s := open_session(root, 30 * time.second)!
	defer { s.close() }
	initialize := s.call('initialize', {
		'adapterID': json2.Any('gdb')
	})!
	expect(initialize.flag('supportsConfigurationDoneRequest'), 'ConfigurationDone capability missing')!
	// Load symbols only. The SQLite smoke check never starts an inferior.
	s.call('launch', profile)!
	checked := s.repl('info inferiors')!
	contains(checked, '<null>')!
	contains(json2.encode(meta.list('flags')), 'using_sqlite')!
	line := s.repl('info line main.v:${points[0]}')!.trim_space()
	contains(line, 'wmain')!
	println('PASS DAP no inferior ${checked} ${line} ${meta.object('inputs').len} inputs')
	s.call('disconnect', {})!
}

fn check_entry(root string) ! {
	mut profile := converter_profile(root)!
	expect(profile.flag('vStopAtMain') && !profile.flag('stopOnEntry'), 'Converter profile must stop at V main')!
	expect(profile.flag('vHoverBridge'), 'Converter profile must enable the hover bridge')!
	program := slash(os.join_path(root, '.build', 'convert_pdf_to_db.exe'))
	equal(profile.text('program'), program, 'entry program')!
	source := slash(os.join_path(profile.text('cwd'), 'main.v'))
	points := converter_breakpoints(source)!
	cwd := scratch_dir('entry')!
	defer { os.rmdir(cwd) or {} }
	os.chdir(cwd)!
	defer { os.chdir(root) or {} }

	profile['cwd'] = json2.Any(slash(cwd))
	run_entry(root, source, profile, points)!
	files := os.ls(cwd)!
	println('isolated files ${files}')
	expect(files.len == 0, 'Entry check created files in ${cwd}')!
}

fn run_entry(root string, source string, profile Object, points []int) ! {
	mut s := open_session(root, 20 * time.second)!
	defer { s.close() }
	s.initialize()!
	mut disconnect_sent := false
	defer {
		if !disconnect_sent {
			s.disconnect_debuggee() or { eprintln(err) }
		}
	}
	launch := s.send('launch', profile)
	s.breakpoints(source, points)!
	proof := s.repl('info breakpoints')!
	entry_line := points[0]
	mut temporary_entry := false
	for row in proof.split_into_lines() {
		fields := row.fields()
		if fields.len >= 4 && fields[1..4] == ['breakpoint', 'del', 'y']
			&& 'wmain' in fields && slash(fields.last()).all_after_last('/') == 'main.v:${entry_line}' {
			temporary_entry = true
			break
		}
	}
	expect(temporary_entry, 'No enabled temporary breakpoint in wmain at main.v:${entry_line}:\n${proof}')!

	s.call('configurationDone', {})!
	s.response(launch, 'launch')!
	event := s.event('stopped')!
	frame := item(s.stack(event.number('threadId'))!, 0)!
	println('${event.text('reason')} ${frame.text('name')}:${frame.number('line')}')
	equal(frame.number('line'), entry_line, 'entry line')!
	equal(frame.text('name'), 'wmain', 'entry frame')!
	variables := s.locals(frame)!
	expect(variables.all(Object(it.as_map()).text('value') == uninitialized), 'Converter entered with initialized locals')!
	hover := hoveripc.lookup(source, 'pdf_files')
	equal(hover, 'pdf_files = ${uninitialized}', 'entry hover')!
	disconnect_sent = true
	s.disconnect_debuggee()!
	println('PASS hover ${hover}')
}
