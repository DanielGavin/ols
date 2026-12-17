package tests

import "core:testing"

import test "src:testing"


@(test)
ast_declare_proc_signature :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		main :: proc({*})
		`,
		packages = {},
	}

	test.expect_signature_labels(t, &source, {})
}

@(test)
ast_naked_parens :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		main :: proc() {

			if node == nil {
				return;
			}

			({*})
			switch n in node.derived {

			}
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(t, &source, {})
}

@(test)
ast_simple_proc_signature :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(a: int) {
		}

		main :: proc() {
			cool_function({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.cool_function :: proc(a: int)"},
	)
}

@(test)
ast_default_assignment_proc_signature :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(a: int, b := context.allocator) {
		}

		main :: proc() {
			cool_function({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.cool_function :: proc(a: int, b := context.allocator)"},
	)
}

@(test)
ast_proc_signature_argument_last_position :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(a: int, b: int) {
		}

		main :: proc() {
			cool_function(2,{*}
		}
		`,
		packages = {},
	}

	test.expect_signature_parameter_position(t, &source, 1)
}

@(test)
ast_proc_signature_argument_first_position :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(a: int, b: int) {
		}

		main :: proc() {
			cool_function(2{*},)
		}
		`,
		packages = {},
	}

	test.expect_signature_parameter_position(t, &source, 0)
}


@(test)
ast_proc_signature_argument_move_position :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(a: int, b: int, c: int) {
		}

		main :: proc() {
			cool_function(2,3{*}, 3);
		}
		`,
		packages = {},
	}

	test.expect_signature_parameter_position(t, &source, 1)
}

@(test)
ast_proc_signature_argument_complex :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(a: int, b: int, c: int) {
		}

		main :: proc() {
			cool_function(a(2,5,b(3,sdf[2],{})), {*});
		}
		`,
		packages = {},
	}

	test.expect_signature_parameter_position(t, &source, 1)
}

@(test)
ast_proc_signature_argument_open_brace_position :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(a: int, b: int, c: int) {
		}

		main :: proc() {
			cool_function(2,3, 3{*}
		}
		`,
		packages = {},
	}

	test.expect_signature_parameter_position(t, &source, 2)
}

@(test)
ast_proc_signature_argument_any_ellipsis_position :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		cool_function :: proc(args: ..any, b := 2) {
		}

		main :: proc() {
			cool_function(3, 4, 5{*})
		}
		`,
		packages = {},
	}

	test.expect_signature_parameter_position(t, &source, 0)
}

@(test)
ast_proc_group_signature_empty_call :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		int_function :: proc(a: int) {
		}

		bool_function :: proc(a: bool) {
		}

		group_function :: proc {
			int_function,
			bool_function,
		};

		main :: proc() {
			group_function({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{
			"test.int_function :: proc(a: int)",
			"test.bool_function :: proc(a: bool)",
		},
	)
}

@(test)
ast_proc_signature_generic :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		import "core:mem"

		clone_array :: proc(array: $A/[]^$T, allocator: mem.Allocator, unique_strings: ^map[string]string) -> A {
		}

		main :: proc() {
			clone_array({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{
			"test.clone_array :: proc(array: $A/[]^$T, allocator: mem.Allocator, unique_strings: ^map[string]string) -> A",
		},
	)
}

@(test)
ast_proc_group_signature_basic_types :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		int_function :: proc(a: int, b: bool, c: int) {
		}

		bool_function :: proc(a: bool, b: bool, c: bool) {
		}

		group_function :: proc {
			int_function,
			bool_function,
		};

		main :: proc() {
			group_function(2, true, {*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.int_function :: proc(a: int, b: bool, c: int)"},
	)
}


@(test)
ast_proc_group_signature_distinct_basic_types :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		My_Int :: distinct int;

		distinct_function :: proc(a: My_Int, c: int) {
		}

		int_function :: proc(a: int, c: int) {
		}

		group_function :: proc {
			int_function,
			distinct_function,
		};

		main :: proc() {

			a: My_Int;

			group_function(a, {*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.distinct_function :: proc(a: My_Int, c: int)"},
	)
}

@(test)
ast_proc_group_signature_struct :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		My_Int :: distinct int;

		My_Struct :: struct {
			one: int,
			two: int,
			three: int,
		}

		distinct_function :: proc(a: My_Int, c: int) {
		}

		int_function :: proc(a: int, c: int) {
		}

		struct_function :: proc(a: int, b: My_Struct, c: int) {
		}

		group_function :: proc {
			int_function,
			distinct_function,
			struct_function,
		};

		main :: proc() {
			a: int;
			b: My_Struct;
			group_function(a, b, {*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.struct_function :: proc(a: int, b: My_Struct, c: int)"},
	)
}

@(test)
index_simple_signature :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		my_function :: proc(a: int, b := context.allocator) {

		}
		`,
		},
	)

	source := test.Source {
		main     = `package test

		import "my_package"

		main :: proc() {	
            my_package.my_function({*})
		}
		`,
		packages = packages[:],
	}

	test.expect_signature_labels(
		t,
		&source,
		{"my_package.my_function :: proc(a: int, b := context.allocator)"},
	)
}

@(test)
ast_index_builtin_len_proc :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test	
		main :: proc() {
			len({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"len :: proc(array: Array_Type) -> int"},
	)
}

@(test)
ast_signature_on_invalid_package :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test	
		import "core:totallyReal"
		main :: proc() {
			a := totallyReal.read_cycle_counter({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(t, &source, {})
}

@(test)
ast_signature_variable_pointer :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test	
		import "core:totallyReal"

		My_Fun :: proc(a: int) {
		}

		main :: proc() {
			my_fun_ptr: My_Fun;
			my_fun_ptr({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(t, &source, {"test.My_Fun :: proc(a: int)"})

}

@(test)
ast_signature_global_variable_pointer :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test	
		import "core:totallyReal"

		My_Fun :: proc(a: int) {
		}

		my_fun_ptr: My_Fun;

		main :: proc() {		
			my_fun_ptr({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(t, &source, {"test.My_Fun :: proc(a: int)"})
}

@(test)
index_variable_pointer_signature :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		My_Fun :: proc(a: int) {
		}

		my_fun_ptr: My_Fun;
		`,
		},
	)

	source := test.Source {
		main     = `package test

		import "my_package"
		main :: proc() {		
			my_package.my_fun_ptr({*})
		}
		`,
		packages = packages[:],
	}

	test.expect_signature_labels(
		t,
		&source,
		{"my_package.My_Fun :: proc(a: int)"},
	)
}

@(test)
shared_value_decl_type_signature :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		my_function :: proc(a, b: int) {

		}

		main :: proc() {		
			my_function({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.my_function :: proc(a: int, b: int)"},
	)
}

@(test)
proc_with_struct_poly :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		U :: struct(N: int, E: typetid) {
			t: [N]E,
		}

		uf :: proc(u: U($T, $E)) {
		}

		main :: proc() {		
			uf({*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(t, &source, {"test.uf :: proc(u: U($T, $E))"})
}

@(test)
proc_signature_move_outside :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test	
		my_cool_function :: proc(aa: int, ba: int, c: int) {

		}
		main :: proc() {		
			my_cool_function(){*}
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.my_cool_function :: proc(aa: int, ba: int, c: int)"},
	)
}

@(test)
signature_comp_lit_struct :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: struct {
			a: int,
			b: string,
		}

		main :: proc() {
			foo := Foo{
				{*}
			}
		}
		`,
		packages = {},
		config = {
			enable_comp_lit_signature_help = true,
		}
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.Foo :: struct {\n\ta: int,\n\tb: string,\n}"},
	)
}

@(test)
signature_comp_lit_struct_pre_declared :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: struct {
			a: int, // comment for a
			b: string,
		}

		main :: proc() {
			foo: Foo
			foo = {
				{*}
			}
		}
		`,
		packages = {},
		config = {
			enable_comp_lit_signature_help = true,
		}
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.Foo :: struct {\n\ta: int, // comment for a\n\tb: string,\n}"},
	)
}

@(test)
signature_comp_lit_bit_set :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: struct {
			A,
			B,
		}

		Bar :: bit_set[Foo]

		main :: proc() {
			bar: Bar
			bar = {
				{*}
			}
		}
		`,
		packages = {},
		config = {
			enable_comp_lit_signature_help = true,
		}
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.Bar :: bit_set[Foo]"},
	)
}

@(test)
signature_comp_lit_struct_field_after_comma :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: struct {
			A,{*}
			B,
		}
		`,
		config = {
			enable_comp_lit_signature_help = true,
		}
	}

	test.expect_signature_labels(
		t,
		&source,
		{},
	)
}

@(test)
signature_comp_lit_proc_field_after_comma :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		foo :: proc(a, b,{*}: int) {}
		`,
		config = {
			enable_comp_lit_signature_help = true,
		}
	}

	test.expect_signature_labels(
		t,
		&source,
		{},
	)
}

@(test)
signature_string_param_with_comma :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		foo :: proc(s: string, i: int) {}

		main :: proc() {
			foo("test, {*}")
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.foo :: proc(s: string, i: int)"},
		expected_active_parameter = 0,
	)
}

@(test)
signature_empty_param :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		foo :: proc(s: string, i: int) {}

		main :: proc() {
			foo(, f{*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.foo :: proc(s: string, i: int)"},
		expected_active_parameter = 1,
	)
}

@(test)
signature_multiple_empty_params :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		foo :: proc(s: string, i, j, k, l: int) {}

		main :: proc() {
			foo("hello, world", , , , f{*}
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.foo :: proc(s: string, i: int, j: int, k: int, l: int)"},
		expected_active_parameter = 4,
	)
}

@(test)
signature_proc_overload :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: enum { A, B, C }

		bar1 :: proc(i: int) {}
		bar2 :: proc(i: int, foo: Foo) {}
		bar :: proc {
			bar1,
			bar2,
		}

		main :: proc() {
			bar(1, .{*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.bar2 :: proc(i: int, foo: Foo)"},
		expected_active_parameter = 1,
	)
}

@(test)
signature_expr_after_newlines :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		foo :: proc(face: int, char_code: string, load_flags: int) {}

		main :: proc() {
			foo(face,{*}


			bar := true
		}
		`,
		packages = {},
	}

	test.expect_signature_parameter_position(t, &source, 1)
}

@(test)
signature_struct_poly :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: struct($T: typeid, $U: typeid) {}

		main :: proc() {
			foo := Foo(int, {*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.Foo :: struct($T: typeid, $U: typeid)"},
		expected_active_parameter = 1,
	)
}

@(test)
signature_struct_poly_split_fields :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: struct($T, $U: typeid) {}

		main :: proc() {
			foo := Foo(int, {*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels(
		t,
		&source,
		{"test.Foo :: struct($T: typeid, $U: typeid)"},
		expected_active_parameter = 1,
	)
}

@(test)
signature_struct_poly_split_fields_across_requests :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: struct($T, $U: typeid) {}

		main :: proc() {
			foo := Foo(int, {*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels_across_requests(
		t,
		&source,
		{"test.Foo :: struct($T: typeid, $U: typeid)"},
		expected_active_parameter = 1,
	)
}

@(test)
signature_union_poly_split_fields_across_requests :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Foo :: union($T, $U: typeid) {
			T,
			U,
		}

		main :: proc() {
			foo := Foo(int, {*})
		}
		`,
		packages = {},
	}

	test.expect_signature_labels_across_requests(
		t,
		&source,
		{"test.Foo :: union($T: typeid, $U: typeid)"},
		expected_active_parameter = 1,
	)
}
/*
@(test)
signature_function_inside_when :: proc(t: ^testing.T) {

	source := test.Source {
		main = `package test	
		when ODIN_OS == "windows" {
			ProcAllocationFunction :: #type proc"stdcall"(pUserData: rawptr, size: int, alignment: int, allocationScope: SystemAllocationScope) -> rawptr;
		}

		main :: proc() {		
			ProcAllocationFunction({*})
		}
		`,
		packages = {},
	};

	test.expect_signature_labels(t, &source, {"test.My_Fun: proc(a: int)"});

}
*/
