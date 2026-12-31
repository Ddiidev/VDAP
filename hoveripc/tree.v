module hoveripc

import encoding.utf16
import json2

// render_tree formats debugger children as a code block for the editor's native hover.
pub fn render_tree(expression string, root json2.Any) string {
	mut rows := []string{cap: 17}
	visit(expression, root, 0, mut rows)
	if rows.len > 16 {
		rows = rows[..15].clone()
		rows << '…'
	}
	body := rows.join('\n').replace('\r', r'\r').replace('`', r'\u0060')
	return '```v\n${body}\n```'
}

fn visit(name string, item json2.Any, depth int, mut rows []string) {
	fields := item.as_map()
	children := fields['children'] or { json2.Any([]json2.Any{}) }
	message := fields['error'] or { json2.Any('') }
	value := if message.str() != '' {
		'<${message.str()}>'
	} else if raw := fields['value'] {
		raw.str()
	} else {
		''
	}
	expand := children is []json2.Any && children.len > 0 && depth < 4
	show := if expand && !value.starts_with('[') {
		kind := fields['type'] or { json2.Any('') }
		kind.str()
	} else {
		value
	}
	label := '  '.repeat(depth) + name
	line := if show != '' { '${label} = ${show}' } else { label }
	units := utf16.encode(line)
	rows << if units.len > 110 { utf16.decode(units[..107]) + '...' } else { line }
	if expand && children is []json2.Any {
		for child in children {
			if rows.len >= 17 {
				break
			}
			child_fields := child.as_map()
			child_name := child_fields['name'] or { json2.Any('') }
			visit(child_name.str(), child, depth + 1, mut rows)
		}
	}
}
