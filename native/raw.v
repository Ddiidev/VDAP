module native

// Load native scopes on demand so register and symbol queries never block hover.
fn (mut s Session) raw_scope(id int, scope string) ![]Local {
	f := s.stack[id] or { return error('Frame expired') }
	s.g.mi('-thread-select ' + f.thread.str())!
	defer { s.g.mi('-thread-select ' + s.thread_id.str()) or {} }
	s.g.mi('-stack-select-frame ' + f.level.str())!
	mut items := []Local{}
	match scope {
		'Registers' {
			for row in s.g.cli('info registers')!.split_into_lines() {
				parts := row.fields()
				if parts.len > 1 { items << Local{ name: parts[0], value: parts[1..].join(' ') } }
			}
		}
		'Globals' {
			for line in s.g.cli('info variables')!.split_into_lines() {
				if !line.ends_with(';') || !line.contains(':') { continue }
				name := line.trim_right(';').fields().last().trim_left('*')
				if name.len == 0 || !name.bytes().all(it.is_alnum() || it == 95) { continue }
				value := s.g.eval('::' + name) or { continue }
				items << Local{ name: name, value: value }
				if items.len >= 128 { break }
			}
		}
		else {
			for row in mi_rows(s.g.mi('-stack-list-variables --all-values')!, 'variables') {
				if (row['arg'] == '1') == (scope == 'Arguments') {
					items << Local{ name: row['name'], value: row['value'] }
				}
			}
		}
	}
	return items
}
