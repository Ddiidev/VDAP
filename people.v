struct Address {
    city string
pub mut:
    zip int
}
struct Person {
    name string
    home Address
    scores []int
}
fn report(group []Person, title string) int {

    go (fn () {
        ad := Address{"Teste", 33}
        
        mut ad1 := ad
        ad1.zip = 1234
        
        println(ad1)
    })()
    first := group[0]
    count := group.len
    println(title)
    return count + first.scores.len
}
fn main() {
    team := [Person{'Ada', Address{'Porto', 42}, [7, 9]}]
    result := report(team, 'Staff')
    println(result)
}
