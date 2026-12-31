module calc

pub fn adjust(value int, delta int) int {
	if value < 0 {
		return -value
	}
	result := value + delta
	return result
}
