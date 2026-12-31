module native

import json2

struct Tree {
	scope string
	frame int = -1
	items []Local
}

fn (mut s Session) save(tree Tree) int {
	s.next_ref++
	s.trees[s.next_ref] = tree
	return s.next_ref
}

fn (v Local) display() string {
	if v.error != '' { return '<' + v.error + '>' }
	if !v.typ.starts_with('[]') { return v.value }
	mut values := []string{}
	for i, child in v.children {
		if i == 3 {
			values << '...'
			break
		}
		values << child.value.limit(200)
	}
	return '[' + values.join(', ') + ']'
}

// Restrict data tips to field and literal index selection. Never evaluate
// arbitrary source expressions in the inferior.
fn select_local(items []Local, expr string) !Local {
	mut rest := expr
	mut keys := []string{}
	for rest.len > 0 {
		if keys.len > 0 && rest.starts_with('[') {
			idx := rest.all_before(']')
			if idx.len < 2 || idx.len == rest.len || !idx[1..].bytes().all(it.is_digit()) {
				return error('Unsupported V expression')
			}
			keys << idx + ']'
			rest = rest[idx.len + 1..]
			continue
		}
		if keys.len > 0 {
			if !rest.starts_with('.') { return error('Unsupported V expression') }
			rest = rest[1..]
		}
		mut n := 0
		for b in rest {
			if !b.is_letter() && b != 95 && !(n > 0 && b.is_digit()) { break }
			n++
		}
		if n == 0 { return error('Unsupported V expression') }
		keys << rest[..n]
		rest = rest[n..]
	}
	if keys.len == 0 { return error('Unsupported V expression') }
	mut current := Local{ children: items }
	for key in keys {
		mut found := false
		for child in current.children {
			if child.name == key {
				current = child
				found = true
				break
			}
		}
		if !found { return error('Value unavailable in this frame') }
	}
	return current
}

struct Snapshot {
	generation int
	item       Local
}

fn (s &Session) lookup(expression string) string {
	if s.locals.len == 0 { return '' }
	if expression == '@' { return s.epoch.str() }
	item := select_local(s.locals, expression.trim_left('@')) or { return '' }
	if expression.starts_with('@') { return json2.encode(Snapshot{s.epoch, item}) }
	return expression + ' = ' + item.display()
}

fn (mut s Session) variable(v Local) Obj {
	ref := if v.children.len > 0 { s.save(Tree{ items: v.children }) } else { 0 }
	value := if v.error != '' { '<' + v.error + '>' } else { v.value }
	return Obj({
		'name':               json2.Any(v.name)
		'type':               v.typ
		'value':              value
		'variablesReference': ref
	})
}

fn (mut s Session) variables(q Obj, items []Local) {
	mut values := []json2.Any{}
	for v in items { values << json2.Any(s.variable(v)) }
	s.reply(q, Obj({
		'variables': json2.Any(values)
	}), '')
}

fn (mut s Session) local_request(q Obj, args Obj) bool {
	cmd := q.text('command')
	if cmd == 'evaluate' && args.text('context') == 'hover' {
		frame := if 'frameId' in args { args.number('frameId') } else { s.top }
		if s.frames[frame] {
			s.expand(q, frame, 'hover')
			return true
		}
	}
	ref := args.number('variablesReference')
	if ref < 1000000000 { return false }
	if cmd == 'setVariable' {
		s.reply(q, Obj{}, 'V scope is read only')
		return true
	}
	if cmd != 'variables' { return false }
	tree := s.trees[ref] or {
		s.reply(q, Obj{}, 'Expired V reference')
		return true
	}
	if tree.frame >= 0 {
		if tree.scope != '' {
			items := s.raw_scope(tree.frame, tree.scope) or {
				s.reply(q, Obj{}, err.msg())
				return true
			}
			s.variables(q, items)
			return true
		}
		s.expand(q, tree.frame, 'locals')
		return true
	}
	start := args.number('start')
	count := args.number('count')
	if start < 0 || count < 0 || start >= tree.items.len {
		s.variables(q, []Local{})
		return true
	}
	end := if count > 0 && count < tree.items.len - start { start + count } else { tree.items.len }
	s.variables(q, tree.items[start..end])
	return true
}
