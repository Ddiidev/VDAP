module hoveripc

fn valid_expression(expression string) bool {
	if expression == '@' {
		return true
	}
	mut at := if expression.starts_with('@') { 1 } else { 0 }
	if at >= expression.len || !identifier_start(expression[at]) {
		return false
	}
	at++
	for at < expression.len && word(expression[at]) {
		at++
	}
	for at < expression.len {
		marker := expression[at]
		if marker != `.` && marker != `[` {
			return false
		}
		at++
		start := at
		for at < expression.len && if marker == `.` {
			word(expression[at])
		} else {
			expression[at].is_digit()
		} {
			at++
		}
		if start == at {
			return false
		}
		if marker == `[` {
			if at >= expression.len || expression[at] != `]` {
				return false
			}
			at++
		}
	}
	return true
}

fn identifier_start(byte u8) bool {
	return byte.is_letter() || byte == `_`
}

fn word(byte u8) bool {
	return identifier_start(byte) || byte.is_digit()
}
