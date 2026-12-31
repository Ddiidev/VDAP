module model

pub struct Config {
pub:
	port int
}

pub struct Base {
pub:
	id int
}

pub struct Context {
	Base
pub:
	ip string
}
