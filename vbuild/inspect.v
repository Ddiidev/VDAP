module vbuild

import v.flat
import v.types
import v.token
import os
import json2

// Called by the embedded compiler after type checking, before lowering.
// File nodes include the real imports, compile-time branches and build flags.
pub fn write_checked(a &flat.FlatAst, tc &types.TypeChecker) ! {
	mapping := os.getenv('VDAP_MAP')
	if mapping == '' { return }
	files := os.read_lines(mapping + '.inputs')!
	mut meta := Metadata{ source: files[0] }
	inspect_ast(mut meta, a, tc, files)!
	os.write_file(mapping + '.types', json2.encode(meta))!
}

fn inspect_ast(mut meta Metadata, a &flat.FlatAst, tc &types.TypeChecker, files []string) ! {
	mut known := map[string]string{}
	for file in files { known[os.real_path(file).to_lower()] = file }
	for idx in a.file_node_ids {
		root := a.nodes[idx]
		if root.children_count == 0 { continue }
		path := known[os.real_path(root.value_text()).to_lower()] or { continue }
		for id in a.children_of(root) {
			n := a.node(id)
			match n.kind {
				.type_decl {
					if !is_word(n.value) {
						continue
					}
					if variants := tc.sum_types.type_ids(n.source_value_id()) {
						if variants.len > 1 {
							meta.sums[n.value] = variants.map(flat.source_type_name(it).trim_space())
						}
					}
				}
				.struct_decl, .interface_decl {
					if !is_word(n.value) {
						continue
					}
					if n.kind == .interface_decl {
						meta.interfaces << n.value
						if n.value !in meta.structs {
							meta.structs[n.value] = map[string]string{}
						}
					}
					for child in a.children_of(n) {
						field := a.node(child)
						if field.kind in [.field_decl, .interface_field] && field.value != '_'
							&& is_word(field.value) {
							meta.field_order[n.value] << field.value
							meta.structs[n.value][field.value] = field.typ_text()
						}
					}
				}
				.fn_decl {
					if n.value == 'main' { meta.source = path }
					owner := if n.value == 'main' { entry_fn } else { n.value.replace('.', '__') }
					walk(mut meta, a, tc, id, owner, path)
				}
				else {
					if path == meta.source { walk(mut meta, a, tc, id, entry_fn, path) }
				}
			}
		}
	}
}

fn walk(mut meta Metadata, a &flat.FlatAst, tc &types.TypeChecker, id flat.NodeId, owner string, path string) {
	n := a.node(id)
	if n.kind == .param && n.value != '_' && is_word(n.value) && is_word(owner) {
		meta.locals << Local{owner, n.value, n.typ_text(), source_line(a, n), 'param', path, 0, 0}
	}
	children := a.children_of(n)
	if n.kind == .for_in_stmt && children.len >= 3 && is_word(owner) {
		// V stores the key and optional value in the first two slots,
		// including for ranges. Their types come from the checked bindings.
		for binding in children[..2] {
			if int(binding) < 0 { continue }
			ident := a.node(binding)
			if ident.kind != .ident || ident.value == '_' || !is_word(ident.value) { continue }
			typ := tc.expr_type(binding) or { continue }
			meta.locals << Local{owner, ident.value, flat.source_type_name(typ.source_type_id()),
				source_line(a, ident), 'loop', path, 0, source_line(a, n, end: true)}
		}
	}
	if n.kind == .decl_assign && children.len == 2 {
		lhs := a.node(children[0])
		if lhs.kind == .ident {
			typ := if t := tc.expr_type(children[0]) {
				flat.source_type_name(t.source_type_id())
			} else if r := tc.expr_type(children[1]) {
				flat.source_type_name(r.source_type_id())
			} else {
				''
			}
			if lhs.value != '_' && is_word(lhs.value) && is_word(owner) {
				rhs := a.node(children[1])
				record_end := if rhs.kind in [.struct_init, .assoc] {
					source_line(a, rhs, end: true)
				} else {
					0
				}
				meta.locals << Local{owner, lhs.value, typ, source_line(a, lhs), 'local', path, record_end, 0}
			}
		}
	}
	child_owner := if n.kind == .fn_literal {
		'__anon_at_${source_line(a, n)}'
	} else {
		owner
	}
	for child in children {
		walk(mut meta, a, tc, child, child_owner, path)
	}
}

fn is_word(s string) bool {
	return s.len > 0 && s.bytes().all(it.is_alnum() || it == `_`)
}

@[params]
struct LocationOptions {
	end bool
}

fn source_line(a &flat.FlatAst, node flat.Node, options LocationOptions) int {
	pos := if options.end { token.new_pos(node.pos.id, node.pos.end - 1) } else { node.pos }
	point := a.source_position(pos) or { return 0 }
	return point.line
}
