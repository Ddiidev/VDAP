module main

struct Controller {}

fn (api Controller) list_states() int {
	states := ['al', 'ap', 'ba', 'ce', 'es', 'ma', 'pa', 'pb', 'pe', 'pi', 'pr', 'rj', 'rn', 'rs',
		'sc', 'se', 'sp']
	return states.len
}

fn main() {
	println(Controller{}.list_states())
}
