module msdebug

import os
import encoding.binary

// DWARF 4, one compilation unit for V's generated C translation unit.
// Each row starts with abbreviation number, tag and children flag, then
// (attribute, form) pairs. Addresses are 64-bit, section offsets 32-bit.
const abbrev = [
	u8(1),
	0x11,
	1,
	3,
	8,
	0x13,
	5,
	0x10,
	0x17,
	0x11,
	1,
	0x12,
	1,
	0,
	0, // unit
	2,
	0x2e,
	1,
	3,
	8,
	0x11,
	1,
	0x12,
	1,
	0,
	0, // function
	3,
	0x34,
	0,
	3,
	8,
	0x49,
	0x13,
	2,
	0x18,
	0,
	0, // local
	4,
	0x24,
	0,
	3,
	8,
	0x0b,
	6,
	0x3e,
	0x0b,
	0,
	0, // base type
	5,
	0x0f,
	0,
	0x49,
	0x13,
	0x0b,
	0x0b,
	0,
	0, // pointer
	6,
	0x13,
	1,
	3,
	8,
	0x0b,
	6,
	0,
	0, // structure
	7,
	0x0d,
	0,
	3,
	8,
	0x49,
	0x13,
	0x38,
	6,
	0,
	0, // member
	8,
	0x16,
	0,
	3,
	8,
	0x49,
	0x13,
	0,
	0, // typedef
	9,
	0x05,
	0,
	3,
	8,
	0x49,
	0x13,
	2,
	0x18,
	0,
	0, // parameter
	10,
	0x17,
	1,
	3,
	8,
	0x0b,
	6,
	0,
	0, // union
	11,
	0x0b,
	1,
	0x11,
	1,
	0x12,
	1,
	0,
	0, // lexical block
	0,
]

struct Buffer {
mut:
	data []u8
}

fn (mut b Buffer) byte(v u8) { b.data << v }

fn (mut b Buffer) word(v u64) {
	for i in 0 .. 4 { b.byte(u8(v >> (8 * i))) }
}

fn (mut b Buffer) address(v u64) {
	b.word(v)
	b.word(v >> 32)
}

fn (mut b Buffer) strz(v string) {
	b.data << v.bytes()
	b.byte(0)
}

fn (mut b Buffer) patch(pos int, value int) {
	binary.little_endian_put_u32_at(mut b.data, u32(value), pos)
}

fn (mut b Buffer) leb(value i64, signed bool) {
	mut v := value
	for {
		part := u8(v & 127)
		v >>= 7
		if (v == 0 && (!signed || part & 64 == 0)) || (signed && v == -1 && part & 64 != 0) {
			b.byte(part)
			return
		}
		b.byte(part | 128)
	}
}

fn line_header(files []string) Buffer {
	mut b := Buffer{}
	b.word(0)
	b.data << [u8(4), 0]
	b.word(0)
	// min instruction length, max ops, default is_stmt, line base/range,
	// opcode base and operand counts for the 12 standard opcodes.
	b.data << [u8(1), 1, 1, 251, 14, 13, 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1, 0]
	for file in files {
		b.strz(file.replace('\\', '/'))
		b.data << [u8(0), 0, 0]
	}
	b.byte(0)
	b.patch(6, b.data.len - 10)
	return b
}

pub const prologue_file = '<vdap-prologue>'

fn (mut b Buffer) procedure_lines(f Procedure, lines []Location, prologue int) {
	mut line := 1
	mut file := 1
	mut pc := f.pc
	b.data << [u8(0), 9, 2] // DW_LNE_set_address
	b.address(pc)
	// The PDB records the first user statement *after* the prologue.
	// GDB needs a line at the entry address to step into the function,
	// but reading its stack slots before that statement is unsafe.
	if lines[0].pc > pc {
		file = prologue
		b.byte(4)
		b.leb(file, false)
		b.byte(6) // DW_LNS_negate_stmt
		b.byte(1)
		b.byte(6)
	}
	for i, row in lines {
		if file != row.file {
			file = row.file
			b.byte(4)
			b.leb(file, false)
		}
		b.byte(2)
		b.leb(i64(row.pc - pc), false)
		pc = row.pc
		b.byte(3)
		b.leb(row.line - line, true)
		line = row.line
		if i == 0 { b.byte(10) } // DW_LNS_set_prologue_end
		b.byte(1) // copy
	}
	b.byte(2)
	b.leb(i64(f.end - pc), false)
	b.data << [u8(0), 1, 1] // end_sequence
}

struct Unit {
	Buffer
mut:
	offsets map[u32]int
	pending map[int]u32
	queue   []u32
}

fn (mut u Unit) reference(id u32) {
	if id !in u.offsets {
		u.offsets[id] = 0
		u.queue << id
	}
	u.pending[u.data.len] = id
	u.word(0)
}

fn (mut u Unit) variable(v Variable) {
	u.byte(if v.parameter { u8(9) } else { u8(3) })
	u.strz(v.name)
	u.reference(v.typ)
	mut expr := Buffer{}
	// CodeView AMD64 RSP/RBP -> DW_OP_breg7/breg6.
	expr.byte(if v.reg == 335 { u8(0x77) } else { u8(0x76) })
	expr.leb(v.offset, true)
	if v.indirect { expr.byte(6) } // DW_OP_deref for aggregate parameters
	u.leb(expr.data.len, false)
	u.data << expr.data
}

fn (mut u Unit) type_entry(id u32, s &Symbols) {
	u.offsets[id] = u.data.len
	tag := s.number(id, 0)
	size := s.number(id, 2)
	match tag {
		11 {
			mut name := s.name(id)
			if name == 'array' { name = 'Array' }
			u.byte(8)
			u.strz(name)
			u.word(u64(u.data.len + 4))
			u.byte(if s.number(id, 24) == 2 { u8(10) } else { u8(6) })
			u.strz(name)
			u.word(size)
			for child in s.fields(id) {
				if s.number(child, 8) != 7 { continue } // DataIsMember
				u.byte(7)
				u.strz(s.name(child))
				u.reference(u32(s.number(child, 4)))
				u.word(s.number(child, 10))
			}
			u.byte(0)
		}
		14 {
			u.byte(5)
			u.reference(u32(s.number(id, 4)))
			u.byte(8)
		}
		16 {
			bt := s.number(id, 5)
			name := match bt {
				2 { 'char' }
				6, 13 {
					if size == 4 { 'int' } else { 'i${size * 8}' }
				}
				7, 14 { 'u${size * 8}' }
				8 {
					if size == 8 { 'double' } else { 'float' }
				}
				10 { '_Bool' }
				else { 'void' }
			}
			u.byte(4)
			u.strz(name)
			u.word(size)
			u.byte(match bt {
				8 { u8(4) }
				10 { u8(2) }
				2 { u8(6) }
				6, 13 { u8(5) }
				else { u8(7) }
			})
		}
		else {
			// Preserve size without claiming an unsupported layout.
			u.byte(6)
			u.strz('__opaque_${id}')
			u.word(size)
			u.byte(0)
		}
	}
}

struct ScopeRow {
	pc   u64
	vars map[string]Variable
}

// GDB selects one innermost lexical block. Sibling blocks for individual
// variables with overlapping lifetimes hide one another (e.g. index, word).
// Keep stable locals in the function and emit disjoint snapshots for the rest.
fn common_locals(rows []ScopeRow) map[string]Variable {
	if rows.len == 0 { return map[string]Variable{} }
	mut common := rows[0].vars.clone()
	for row in rows[1..] {
		for name, v in common {
			if name !in row.vars || row.vars[name] != v { common.delete(name) }
		}
	}
	return common
}

fn (mut u Unit) locals(f Procedure, rows []Location, mut s Symbols) {
	mut scopes := []ScopeRow{}
	for row in rows {
		frame := C._IMAGEHLP_STACK_FRAME{ InstructionOffset: row.pc }
		C.SymSetContext(s.handle, &frame, unsafe { nil })
		s.locals.clear()
		C.SymEnumSymbols(s.handle, 0, unsafe { nil }, on_local, &s)
		mut now := map[string]Variable{}
		for v in s.locals { now[v.name] = v }
		if scopes.len > 0 && scopes.last().vars == now { continue }
		scopes << ScopeRow{row.pc, now.move()}
	}
	common := common_locals(scopes)
	for _, v in common { u.variable(v) }
	for i, row in scopes {
		end := if i + 1 < scopes.len { scopes[i + 1].pc } else { f.end }
		if row.pc >= end || row.vars.len == common.len { continue }
		u.byte(11) // DW_TAG_lexical_block
		u.address(row.pc)
		u.address(end)
		for name, v in row.vars {
			if name !in common { u.variable(v) }
		}
		u.byte(0)
	}
}

fn write_debug(exe string, files []string, mut s Symbols) ! {
	mut sources := files.clone()
	sources << prologue_file
	mut lines := line_header(sources)
	mut u := Unit{}
	u.word(0)
	u.data << [u8(4), 0, 0, 0, 0, 0, 8, 1]
	u.strz(files[0].replace('\\', '/'))
	u.data << [u8(2), 0] // DW_LANG_C
	u.word(0)
	u.address(s.functions.first().pc)
	u.address(s.functions.last().end)
	mut index := 0
	mut mapped := 0
	for f in s.functions {
		for index < s.lines.len && s.lines[index].pc < f.pc { index++ }
		start := index
		for index < s.lines.len && s.lines[index].pc < f.end { index++ }
		if start == index && f.name !in ['__vdap_dispatch', '__vdap_child', '__vdap_link', '__vdap_exit', '__vdap_wait'] { continue }
		u.byte(2)
		u.strz(f.name)
		u.address(f.pc)
		u.address(f.end)
		if start < index {
			lines.procedure_lines(f, s.lines[start..index], sources.len)
			mapped++
			u.locals(f, s.lines[start..index], mut s)
		}
		u.byte(0)
	}
	if mapped == 0 { return error('No MSVC functions mapped to V lines') }
	for id in s.records {
		if id !in u.offsets {
			u.offsets[id] = 0
			u.queue << id
		}
	}
	for i := 0; i < u.queue.len; i++ {
		id := u.queue[i]
		u.type_entry(id, s)
	}
	for pos, id in u.pending { u.patch(pos, u.offsets[id]) }
	u.byte(0)
	u.patch(0, u.data.len - 4)
	lines.patch(0, lines.data.len - 4)
	embed(exe, u.data, lines.data)!
}

// Place new sections after SizeOfImage. objcopy's default zero address
// and truncated COFF names would produce an invalid Windows image.
fn next_section(exe string) !(u64, u64) {
	header := os.read_bytes(exe)!
	if header.len < 64 { return error('Invalid MSVC executable') }
	pe := int(binary.little_endian_u32_at(header, 60))
	if pe < 0 || pe > header.len - 88 || header[pe..pe + 4].bytestr() != 'PE\x00\x00'
		|| binary.little_endian_u16_at(header, pe + 24) != 0x20b {
		return error('Expected a PE32+ executable')
	}
	base := binary.little_endian_u64_at(header, pe + 48)
	align := binary.little_endian_u32_at(header, pe + 56)
	if align == 0 { return error('Invalid PE section alignment') }
	return base + binary.little_endian_u32_at(header, pe + 80), u64(align)
}

fn embed(exe string, info []u8, lines []u8) ! {
	tool := os.find_abs_path_of_executable('objcopy') or { return error('MSVC debug builds require MinGW objcopy on PATH') }
	mut args := [tool, '--long-section-names', 'enable']
	start, align := next_section(exe)!
	mut address := start
	mut temp := []string{}
	defer {
		for path in temp { os.rm(path) or {} }
	}
	for name, bytes in {
		'debug_info':   info
		'debug_abbrev': abbrev
		'debug_line':   lines
	} {
		path := exe + '.' + name
		temp << path
		os.write_file_array(path, bytes)!
		args << ['--add-section', '.${name}=${path}', '--set-section-flags', '.${name}=readonly,debug']
		args << ['--change-section-address', '.${name}=0x${address:x}']
		address += (u64(bytes.len) + align - 1) / align * align
	}
	args << exe
	result := os.exec(args)
	if result.exit_code != 0 { return error('Cannot embed MSVC symbols: ' + result.output) }
}
