module native

import json2
import strconv
import v.gen.c.naming

const max_array_items = 32
const max_string_bytes = 4096

struct RenderBudget {
mut:
	remaining int = 128
}

fn c_identifier(name string) bool {
	if name == '' || !(name[0].is_letter() || name[0] == `_`) {
		return false
	}
	return name.bytes().all(it.is_letter() || it.is_digit() || it == `_`)
}

fn native_type(typ string, structs map[string]map[string]string) string {
	if typ.starts_with('[]') {
		return 'Array'
	}
	if typ in structs && c_identifier(typ) {
		return 'main__' + typ
	}
	return match typ {
		'int', 'i64' { 'i64' }
		'bool' { '_Bool' }
		'f64' { 'double' }
		'string', 'u64', 'u32', 'u8' { typ }
		else { '' }
	}
}

fn scalar(name string, typ string, raw string) Local {
	return Local{ name: name, typ: typ, value: raw, raw: raw }
}

fn preview(item Local, depth int) string {
	if item.raw.starts_with('[') {
		if depth > 1 {
			return '[...]'
		}
		mut parts := []string{}
		for i, child in item.children {
			if i == 5 {
				parts << '...'
				break
			}
			parts << preview(child, depth + 1)
		}
		return '[' + parts.join(', ') + ']'
	}
	if item.raw.starts_with('{') {
		if depth > 0 {
			return '{...}'
		}
		mut parts := []string{}
		for i, child in item.children {
			if i == 6 {
				parts << '...'
				break
			}
			parts << child.name + ': ' + preview(child, depth + 1)
		}
		return '{' + parts.join(', ') + '}'
	}
	if item.raw.starts_with('"') {
		decoded := json2.decode[string](item.raw) or { return item.raw }
		runes := decoded.runes()
		if runes.len > 48 {
			return json2.encode(runes[..48].string() + '...')
		}
	}
	return item.value
}

fn object_local(name string, typ string, children []Local) Local {
	mut fields := []string{cap: children.len}
	for child in children {
		fields << json2.encode(child.name) + ':' + child.raw
	}
	mut result := Local{ name: name, typ: typ, raw: '{' + fields.join(',') + '}', children: children }
	result.value = preview(result, 0)
	return result
}

fn array_local(name string, typ string, mut children []Local, count i64) Local {
	mut values := children.map(it.raw)
	mut display := '[${count}]'
	if count > max_array_items {
		display = '[${max_array_items}+]'
		children << Local{ name: '...', raw: '"..."' }
		values << '"..."'
	}
	return Local{ name: name, typ: typ, value: display, raw: '[' + values.join(',') + ']', children: children }
}

fn (mut g Gdb) actual_type(expr string) !string {
	raw := g.cli('whatis ' + expr)!.trim_space().trim_string_left('type = ')
	actual := if raw == 'bool' { '_Bool' } else { raw }
	if 'tcc' !in g.meta.flags { return actual }
	return match actual {
		'long long', 'long long int' { 'i64' }
		'unsigned long long', 'long long unsigned int' { 'u64' }
		'unsigned int' { 'u32' }
		'unsigned char' { 'u8' }
		'struct array' { 'Array' }
		'struct string' { 'string' }
		else { if actual.starts_with('struct main__') { actual.trim_string_left('struct ') } else { actual } }
	}
}

fn (mut g Gdb) read_signed(expr string) !i64 {
	data := g.eval('(long long)(' + expr + ')')!.trim_space()
	return strconv.parse_int(data, 10, 64)
}

fn (mut g Gdb) read_unsigned(expr string) !u64 {
	data := g.eval('(unsigned long long)(' + expr + ')')!.trim_space()
	return strconv.parse_uint(data, 10, 64)
}

fn (mut g Gdb) read_text(expr string) !string {
	length := g.read_signed('(${expr}).len')!
	if length < 0 || length > max_string_bytes {
		return error('invalid string length or pointer')
	}
	if length == 0 {
		return ''
	}
	address := g.read_unsigned('(${expr}).str')!
	if address == 0 {
		return error('invalid string length or pointer')
	}
	data := g.cli('x/${length}bx 0x${address:x}')!
	mut bytes := []u8{cap: int(length)}
	for line in data.split_into_lines() {
		for token in line.all_after_last(':').fields() {
			if token.len != 4 || !token.starts_with('0x') {
				return error('invalid string memory response')
			}
			bytes << u8(strconv.parse_uint(token[2..], 16, 8)!)
		}
	}
	if bytes.len != length {
		return error('incomplete string memory response')
	}
	return bytes.bytestr().runes().string()
}

fn (mut g Gdb) render(expr string, typ string) !Local {
	if !c_identifier(expr) {
		return error('invalid local symbol')
	}
	mut budget := RenderBudget{}
	if typ == '' {
		actual := g.actual_type(expr)!
		inferred := match actual {
			'i64' { 'int' }
			'_Bool' { 'bool' }
			'double' { 'f64' }
			else { actual.trim_string_left('struct ').trim_string_left('main__').replace('__', '.') }
		}
		return g.render_value(expr,expr,inferred,mut budget,0)
	}
	return g.render_value(expr, expr, typ, mut budget, 0)
}

fn (mut g Gdb) render_value(name string, expr string, typ string, mut budget RenderBudget, depth int) !Local {
	if depth > 6 || budget.remaining <= 0 {
		return error('expansion limit')
	}
	budget.remaining--
	actual := g.actual_type(expr)!
	if typ.starts_with('chan ') {
		return g.render_channel(name, expr, typ, mut budget, depth)
	}
	if typ == 'thread' || typ.starts_with('thread ') {
		// TCC drops the typedef for the anonymous Windows thread record.
		// The V type is known from the checker. Verify both native fields.
		if actual == 'struct {...}' && 'tcc' in g.meta.flags {
			if g.read_unsigned('sizeof(${expr})')! != 16
				|| g.actual_type('(${expr}).handle')! != 'void *'
				|| g.actual_type('(${expr}).context')! != 'void *' {
				return error('incompatible thread layout')
			}
		} else if actual != '__v_thread' {
			return error('incompatible thread layout')
		}
		handle := g.read_unsigned('(${expr}).handle')!
		$if windows {
			context := g.read_unsigned('(${expr}).context')!
			return object_local(name, typ, [
				scalar('handle', 'pointer', '"0x${handle:x}"'),
				scalar('context', 'pointer', '"0x${context:x}"'),
			])
		} $else {
			return object_local(name, typ, [
				scalar('handle', 'pointer', '"0x${handle:x}"'),
			])
		}
	}
	if variants := g.meta.sums[typ] {
		return g.render_sum(name, expr, typ, actual, variants, mut budget, depth)
	}
	if typ in g.meta.interfaces {
		if actual != typ {
			return error('incompatible interface')
		}
		return g.render_interface(name, expr, typ, mut budget, depth)
	}
	base := typ.trim_string_left('&')
	record := base.all_after_last('.')
	if record in g.meta.structs && c_identifier(record) {
		expected := if base.contains('.') { base.replace('.', '__') } else { 'main__' + record }
		pointer := typ.starts_with('&')
		symbol_type := actual.trim_string_left('struct ').replace(' ', '')
		suffix := if pointer { '*' } else { '' }
		// An embedded field can have a module-local spelling in the AST.
		if symbol_type == expected + suffix || (depth > 0 && base == record
			&& symbol_type.ends_with('__' + record + suffix)) {
			if pointer && g.read_unsigned(expr)! == 0 { return scalar(name, typ, 'null') }
			target := if pointer { '(*(${expr}))' } else { expr }
			return g.render_record(name, target, record, mut budget, depth)
		}
	}
	if actual != native_type(typ, g.meta.structs) || actual == '' {
		return error('unsupported or incompatible type: ' + typ)
	}
	if typ.starts_with('[]') {
		return g.render_array(name, expr, typ, mut budget, depth)
	}
	if typ in g.meta.structs {
		return g.render_record(name, expr, typ, mut budget, depth)
	}
	return g.render_scalar(name, expr, typ)
}

fn (mut g Gdb) render_scalar(name string, expr string, typ string) !Local {
	match typ {
		'string' {
			return scalar(name, typ, json2.encode(g.read_text(expr)!))
		}
		'bool' {
			return scalar(name, typ, (g.read_unsigned(expr)! != 0).str())
		}
		'f64' {
			value := g.eval(expr)!.trim_space()
			match value {
				'inf', '-inf' { return scalar(name, typ, json2.encode(value)) }
				else {}
			}
			if value.starts_with('nan') || value.starts_with('-nan') {
				return scalar(name, typ, '"nan"')
			}
			json2.decode[f64](value)!
			return scalar(name, typ, value)
		}
		else {
			width := match typ {
				'u8' { 1 }
				'u32' { 4 }
				else { 8 }
			}
			if g.read_unsigned('sizeof(${expr})')! != u64(width) {
				return error('integer width mismatch')
			}
			raw := if typ.starts_with('u') {
				g.read_unsigned(expr)!.str()
			} else {
				g.read_signed(expr)!.str()
			}
			return scalar(name, typ, raw)
		}
	}
}

fn (mut g Gdb) render_array(name string, expr string, typ string, mut budget RenderBudget, depth int) !Local {
	inner := typ[2..]
	element := native_type(inner, g.meta.structs)
	if element == '' {
		return error('unsupported element type')
	}
	length := g.read_signed('(${expr}).len')!
	capacity := g.read_signed('(${expr}).cap')!
	size := g.read_signed('(${expr}).element_size')!
	if length < 0 || length > capacity || size != g.read_signed('sizeof(${element})')!
		|| (length > 0 && g.read_unsigned('(${expr}).data')! == 0) {
		return error('incompatible array layout')
	}
	mut children := []Local{}
	for i in 0 .. bounded_items(length) {
		children << g.render_value('[${i}]', '((${element}*)(${expr}).data)[${i}]', inner, mut budget,
			depth + 1)!
	}
	return array_local(name, typ, mut children, length)
}

fn bounded_items(count i64) int {
	return if count > max_array_items { max_array_items } else { int(count) }
}

fn (g &Gdb) ordered_fields(typ string) []string {
	return g.meta.field_order[typ] or { g.meta.structs[typ].keys() }
}

fn (mut g Gdb) render_channel(name string, expr string, typ string, mut budget RenderBudget, depth int) !Local {
	if g.actual_type('*(${expr})')! !in ['struct sync__Channel', 'sync__Channel']
		|| g.read_unsigned(expr)! == 0 {
		return error('invalid channel')
	}
	capacity := g.read_signed('(${expr})->cap')!
	count := g.read_signed('(${expr})->read_avail')!
	if count < 0 || count > capacity {
		return error('channel in transition')
	}
	closed := g.read_unsigned('(${expr})->closed')! != 0
	inner := typ[5..]
	mut children := []Local{}
	if count > 0 {
		element := native_type(inner, g.meta.structs)
		if element == '' {
			return error('unsupported channel element: ' + inner)
		}
		size := g.read_signed('(${expr})->objsize')!
		if size != g.read_signed('sizeof(${element})')! || g.read_unsigned('(${expr})->ringbuf')! == 0
			|| g.read_unsigned('(${expr})->statusbuf')! == 0 {
			return error('incompatible channel layout')
		}
		start := g.read_signed('(${expr})->buf_elem_read_idx')!
		for offset in 0 .. bounded_items(count) {
			idx := (start + offset) % capacity
			if g.read_unsigned('((unsigned short*)(${expr})->statusbuf)[${idx}]')! != 2 {
				return error('channel slot in transition')
			}
			children << g.render_value('[${offset}]', '((${element}*)(${expr})->ringbuf)[${idx}]', inner,
				mut budget, depth + 1)!
		}
	}
	buffer := array_local('buffer', '[]' + inner, mut children, count)
	return object_local(name, typ, [scalar('len', 'int', count.str()),
		scalar('cap', 'int', capacity.str()), scalar('closed', 'bool', closed.str()), buffer])
}

fn (mut g Gdb) render_sum(name string, expr string, typ string, actual string, variants []string, mut budget RenderBudget, depth int) !Local {
	mut value := expr
	if actual == typ + ' *' {
		if g.read_unsigned(expr)! == 0 {
			return error('invalid sum type')
		}
		value = '*(${expr})'
	} else if actual != typ {
		return error('invalid sum type')
	}
	tag := g.read_signed('(${value}).typ')!
	if tag < 1 || tag > variants.len {
		return error('invalid sum type')
	}
	variant := variants[int(tag - 1)]
	if !c_identifier(variant) {
		return error('unsupported sum variant: ' + variant)
	}
	payload := g.render_value('value', '(${value})._${variant}', variant, mut budget, depth + 1)!
	return object_local(name, typ, [
		scalar('variant', 'string', json2.encode(variant)),
		payload,
	])
}

fn (mut g Gdb) render_interface(name string, expr string, typ string, mut budget RenderBudget, depth int) !Local {
	object := g.read_unsigned('(${expr})._object')!
	tag := g.read_unsigned('(${expr})._typ')!
	mut children := [scalar('_object', 'pointer', '"0x${object:x}"'), scalar('_typ', 'u32', tag.str())]
	if object != 0 {
		if typ !in g.meta.structs {
			return error('incompatible interface')
		}
		fields := g.meta.structs[typ]
		order := g.ordered_fields(typ)
		if order.len != fields.len {
			return error('incompatible interface')
		}
		for field in order {
			if !c_identifier(field) || field !in fields {
				return error('incompatible interface')
			}
			children << g.render_value(field, '(${expr}).${naming.c_name(field)}', fields[field], mut budget,
				depth + 1)!
		}
	}
	return object_local(name, typ, children)
}

fn (mut g Gdb) render_record(name string, expr string, typ string, mut budget RenderBudget, depth int) !Local {
	layout := g.cli('ptype ' + expr)!.trim_space()
	is_union := layout.starts_with('type = union ')
	fields := g.meta.structs[typ]
	order := g.ordered_fields(typ)
	mut names := []string{}
	for line in layout.split_into_lines() {
		declaration := line.trim_space()
		if declaration.ends_with(';') {
			tokens := declaration[..declaration.len - 1].fields()
			if tokens.len > 0 {
				names << tokens.last().trim_left('*')
			}
		}
	}
	// Map V names in the same direction as the compiler. E.g. index is
	// v_index, while a literal v_index has its own distinct native name.
	compiled := order.map(naming.c_name(it))
	if order.len != fields.len || !compiled.all(it in names) || (is_union && names != compiled) {
		return error('incompatible struct layout')
	}
	mut children := []Local{}
	if is_union {
		children << scalar('_active', 'string', '"unknown (untagged union)"')
	}
	for position, field in order {
		i := names.index(compiled[position])
		field_type := fields[field] or { return error('incompatible struct layout') }
		if !c_identifier(names[i]) {
			return error('incompatible struct layout')
		}
		if is_union && (field_type in g.meta.structs || field_type == 'string' || field_type.starts_with('[]')) {
			children << scalar(field, field_type, '"<overlapping storage>"')
		} else {
			children << g.render_value(field, '(${expr}).${names[i]}', field_type, mut budget, depth + 1) or {
				scalar(field, field_type, json2.encode('<' + err.msg() + '>'))
			}
		}
	}
	return object_local(name, typ, children)
}
