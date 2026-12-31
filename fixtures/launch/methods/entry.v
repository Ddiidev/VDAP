module main

struct Entry {
mut:
	index int
	label string
}

fn (mut entry Entry) add(amount int) int {
	entry.index += amount
	return entry.index
}

fn one_line(seed int) int { return seed * 2 }

fn main() {
	mut value := Entry{1, 'hello'}
	new_index := value.add(2)
	next := one_line(new_index)
	println(next)
}
