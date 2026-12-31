fn twice(n int) int {
 return n * 2
}
fn test_steps(n int) int {
 x := twice(n)
 y := twice(x)
 return y
}
fn main() {
 println(test_steps(3))
}
