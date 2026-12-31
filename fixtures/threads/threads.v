module main

fn calculate(seed int) int {
	value := seed * 2
	return value + 1
}

fn publish(seed int, out chan int) {
	value := calculate(seed)
	out <- value
}

fn main() {
	queue := chan int{cap: 2}
	go publish(3, queue)
	first := <-queue
	spawn publish(first, queue)
	second := <-queue
	job := spawn calculate(second)
	result := job.wait()
	println(result)
	inbox := chan int{}
	response := spawn reply(inbox)
	inbox <- result
	answer := response.wait()
	println(answer)
}

fn reply(inbox chan int) int {
	message := <-inbox
	return message + 1
}
