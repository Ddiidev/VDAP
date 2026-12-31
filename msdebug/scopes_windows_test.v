module msdebug

fn test_only_bindings_with_one_stable_location_belong_to_the_whole_function() {
	stable := Variable{ name: 'sum', offset: 80 }
	outer := Variable{ name: 'v_index', offset: 72 }
	inner := Variable{ name: 'word', offset: 96 }
	rows := [
		ScopeRow{10, {'sum': stable}},
		ScopeRow{20, {'sum': stable, 'v_index': outer}},
		ScopeRow{30, {'sum': stable, 'v_index': outer, 'word': inner}},
		ScopeRow{40, {'sum': stable}},
	]
	assert common_locals(rows) == {'sum': stable}
	assert rows[2].vars.len == 3
	assert common_locals([]).len == 0
}

fn test_same_symbol_with_different_storage_is_not_a_common_local() {
	outer := Variable{ name: 'item', offset: 16 }
	inner := Variable{ name: 'item', offset: 24 }
	rows := [
		ScopeRow{10, {'item': outer}},
		ScopeRow{20, {'item': inner}},
		ScopeRow{30, {'item': outer}},
	]
	assert common_locals(rows).len == 0
	assert rows[0].vars['item'] == outer
}
