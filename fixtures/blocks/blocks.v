fn choose(flag bool) {
    if flag {
        values := [11, 9007199254740993]
        println(values.len)
    } else {
        values := ['blue', 'red']
        println(values.len)
    }
}
fn main() {
    choose(true)
    choose(false)
}
