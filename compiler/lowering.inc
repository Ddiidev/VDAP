		// Transfer the original statement position to newly lowered statements
		// and their temporaries. Preserve nested statements' own positions.
		original := t.node_value(id)
		declaration := original.kind == .decl_assign && original.children_count == 2
		mut origin := if declaration { t.child_value(original, 0).pos } else { original.pos }
		mut call_statement := false
		if original.kind == .expr_stmt && original.children_count == 1 {
			expression := t.child_value(original, 0)
			if expression.kind == .call && expression.children_count > 0 {
				callee := t.child_value(expression, 0).pos
				if callee.is_valid() && callee.id == original.pos.id {
					origin = callee
					call_statement = true
				}
			}
		}
		begin := result.len
		expanded := t.transform_stmt(id)
		t.drain_pending(mut result)
		result << expanded
		if origin.is_valid() {
			for j in begin .. result.len {
				out := result[j]
				if out >= 0 && (declaration || call_statement || !t.a.nodes[out].pos.is_valid()) {
					t.a.nodes[out].pos = origin
				}
			}
		}
