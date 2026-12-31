module vbuild

import json2
import v.parser
import v.pref
import v.types

fn test_checker_metadata_round_trip() ! {
	source := 'interface Named {
	name string
}
type Choice = int | string
struct Person {
	name string
	home Address
}
struct Address {}
fn discard(_ int) {}'
	mut m := Metadata{}
	mut p := parser.Parser.new(pref.new_preferences())
	p.parse_text('metadata.v', source)
	mut tc := types.TypeChecker.new(p.a)
	tc.collect(p.a)
	tc.check_semantics()
	inspect_ast(mut m, p.a, tc, ['metadata.v'])!
	restored := json2.decode[Metadata](json2.encode(m))!
	assert restored.interfaces == ['Named']
	assert restored.sums['Choice'] == ['int', 'string']
	assert restored.field_order['Person'] == ['name', 'home']
	assert restored.structs['Person']['home'] == 'Address'
	assert restored.locals.len == 0
}
