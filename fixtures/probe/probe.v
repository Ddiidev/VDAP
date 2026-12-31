struct Item {
 name string
}
fn twice(n int) int {
 return n * 2
}
fn main() {
 a := [3, 4]
 b := ['abc', 'def']
 c := [Item{'xy'}]
 x := twice(a[0])
 y := twice(x)
 println(y + b.len + c.len)
}
