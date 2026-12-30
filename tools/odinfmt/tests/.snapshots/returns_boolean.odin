package odinfmt_test

State :: struct {
	first_condition:  bool,
	second_condition: bool,
	third_condition:  bool,
	fourth_condition: bool,
}

return_long_boolean :: proc(state: ^State) -> bool {
	return(
		state.first_condition &&
		state.second_condition &&
		state.third_condition &&
		state.fourth_condition
	)
}

return_short_boolean :: proc(state: ^State) -> bool {
	return state.first_condition && state.second_condition
}
