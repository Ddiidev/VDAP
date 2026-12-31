interface Named {
    name string
}
struct Dog {
    name string
}
union Number {
    small int
    wide u64
}
type Choice = int | string

fn worker(n int, queue chan int) {
    result := n * 2
    queue <- result
}

fn inspect_values(item Named, number Number, choice Choice, queue chan int) {
    value := <-queue
    println(value)
    println(item.name)
    unsafe { println(number.small) }
    println(choice)
}

fn twice(n int) int {
    return n * 2
}

fn run_workers() {
    queue := chan int{cap: 2}
    queue <- 42
    inspect_values(Dog{'Ada'}, Number{small: 42}, Choice('Ada'), queue)
    go worker(21, queue)
    first := <-queue
    spawn worker(first, queue)
    second := <-queue
    job := spawn twice(second)
    result := job.wait()
    finish(job, result)
}

fn finish(job thread int, result int) {
    println(result)
}

fn main() {
    run_workers()
}
