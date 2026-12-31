import os

items := os.args[1..]
mut count := 0
for index, word in items {
	count += index + word.len
}
println(count)
