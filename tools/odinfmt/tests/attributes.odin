package odinfmt_test

main :: proc() {
	#no_bounds_check for i := 0; i < 100; i += 1 {
	}

	#no_bounds_check buf = buf[8:]
}

procedure_no_bounds_check :: proc() where 1 == 1 #no_bounds_check {}
procedure_type_assert :: proc() #type_assert {}
procedure_no_type_assert :: proc() #no_type_assert {}

// odinfmt: disable
@(require_results)
foo :: proc() -> int {
    return 0
}
// odinfmt: enable
