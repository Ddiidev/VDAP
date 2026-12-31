module msdebug

import os

#flag windows -ldbghelp
#include <windows.h>
#include <dbghelp.h>

struct C._SRCCODEINFO {
	FileName   [261]char
	LineNumber u32
	Address    u64
}

struct C._SYMBOL_INFO {
	TypeIndex u32
	Size      u32
	Flags     u32
	Address   u64
	Register  u32
	Tag       u32
	NameLen   u32
	Name      [1]char
}

struct C._IMAGEHLP_STACK_FRAME {
mut:
	InstructionOffset u64
}

fn C.SymInitialize(voidptr, &char, int) int
fn C.SymCleanup(voidptr) int
fn C.SymSetOptions(u32) u32
fn C.SymLoadModuleExW(voidptr, voidptr, &u16, voidptr, u64, u32, voidptr, u32) u64
fn C.SymEnumLines(voidptr, u64, voidptr, voidptr, voidptr, voidptr) int
fn C.SymEnumSymbols(voidptr, u64, voidptr, voidptr, voidptr) int
fn C.SymSetContext(voidptr, &C._IMAGEHLP_STACK_FRAME, voidptr) int
fn C.SymGetTypeInfo(voidptr, u64, u32, int, voidptr) int

fn C.SymEnumTypes(voidptr, u64, voidptr, voidptr) int

struct Location {
	pc   u64
	file int
	line int
}

struct Procedure {
	name string
	pc   u64
	end  u64
}

struct Variable {
	name      string
	typ       u32
	reg       u32
	offset    i64
	indirect  bool
	parameter bool
}

struct Symbols {
	handle voidptr
	base   u64
mut:
	files     map[string]int
	lines     []Location
	functions []Procedure
	locals    []Variable
	records   []u32
}

fn on_line(info &C._SRCCODEINFO, ctx voidptr) int {
	mut s := unsafe { &Symbols(ctx) }
	path := unsafe { cstring_to_vstring(&info.FileName[0]) }.replace('\\', '/').to_lower()
	if index := s.files[path] {
		if info.LineNumber > 0 && info.LineNumber < 0x00f00000 {
			s.lines << Location{info.Address, index, int(info.LineNumber)}
		}
	}
	return 1
}

fn on_function(info &C._SYMBOL_INFO, size u32, ctx voidptr) int {
	if info.Tag == 5 && size > 0 {
		mut s := unsafe { &Symbols(ctx) }
		name := unsafe { cstring_to_vstring(&info.Name[0]) }
		s.functions << Procedure{name, info.Address, info.Address + size}
	}
	return 1
}

fn on_local(info &C._SYMBOL_INFO, size u32, ctx voidptr) int {
	// Only emit stack locations described by MSVC on x64 (/Od).
	if info.Flags & 0x90 == 0x90 && info.Register in [u32(334), 335] {
		mut s := unsafe { &Symbols(ctx) }
		name := unsafe { cstring_to_vstring(&info.Name[0]) }
		s.locals << Variable{name, info.TypeIndex, info.Register, i64(info.Address), info.Flags & 0x40 != 0 && size > 8, info.Flags & 0x40 != 0}
	}
	return 1
}

fn on_record(info &C._SYMBOL_INFO, _ u32, ctx voidptr) int {
	// Array elements can be referenced only through a void pointer.
	if info.Tag == 11 {
		name := unsafe { cstring_to_vstring(&info.Name[0]) }
		if name.starts_with('main__') || name in ['Array', 'string'] {
			mut s := unsafe { &Symbols(ctx) }
			s.records << info.TypeIndex
		}
	}
	return 1
}

fn (s &Symbols) number(id u32, field int) u64 {
	mut result := u64(0)
	C.SymGetTypeInfo(s.handle, s.base, id, field, &result)
	return result
}

fn (s &Symbols) name(id u32) string {
	mut ptr := &u16(unsafe { nil })
	if C.SymGetTypeInfo(s.handle, s.base, id, 1, &ptr) == 0 || ptr == unsafe { nil } { return '' }
	defer { C.LocalFree(ptr) }
	return unsafe { string_from_wide(ptr) }
}

fn (s &Symbols) fields(id u32) []u32 {
	n := s.number(id, 13)
	if n == 0 || n > 4096 { return []u32{} }
	mut ids := []u32{len: int(n) + 2}
	ids[0] = u32(n)
	if C.SymGetTypeInfo(s.handle, s.base, id, 7, ids.data) == 0 { return []u32{} }
	return ids[2..]
}

// Runs in the build child, serially. DbgHelp keeps process-wide state.
pub fn convert(exe string, files []string) ! {
	h := C.GetCurrentProcess()
	n := unsafe { nil }
	C.SymSetOptions(0x10 | 0x200 | 0x400 | 0x80000)
	dir := os.dir(exe)
	if C.SymInitialize(h, &char(dir.str), 0) == 0 {
		return error('Cannot initialize Windows DbgHelp')
	}
	defer { C.SymCleanup(h) }
	base := C.SymLoadModuleExW(h, n, exe.to_wide(), n, 0, 0, n, 0)
	if base == 0 { return error('Cannot load MSVC symbols for ' + exe) }
	mut syms := Symbols{ handle: h, base: base }
	for i, file in files { syms.files[file.replace('\\', '/').to_lower()] = i + 1 }
	C.SymEnumLines(h, base, n, n, on_line, &syms)
	C.SymEnumSymbols(h, base, n, on_function, &syms)
	C.SymEnumTypes(h, base, on_record, &syms)
	if syms.lines.len == 0 || syms.functions.len == 0 {
		return error('MSVC produced no V source lines or functions in the PDB')
	}
	syms.lines.sort(a.pc < b.pc)
	syms.functions.sort(a.pc < b.pc)
	write_debug(exe, files, mut syms)!
}
