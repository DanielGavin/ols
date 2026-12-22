package tests

import "core:testing"
import test "src:testing"

// Generic instantiation and type parameter inference edge-case tests.

@(test)
generic_typed_arg_binds_later :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: T) -> T { return b }
		main :: proc() {
			x: f32 = 1
			v := second(1, x)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_later_untyped_implicit_selector :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		E :: enum { A, B, C }
		second :: proc(a: $T, b: T) -> T { return b }
		main :: proc() {
			e := E.B
			v := second(.A, e)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.E"})
}

@(test)
generic_named_args_out_of_order :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		first :: proc(a: $T, b: $U) -> T { return a }
		main :: proc() {
			i := Inner{}
			v := first(b = 1.5, a = i)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_slice_comp_lit_inference :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		first_slice :: proc(xs: []$E) -> E {
			r: E
			return r
		}
		main :: proc() {
			v := first_slice({1, 2})
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_array_comp_lit_inference :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		copy :: proc(xs: [$N]$E) -> [N]E { return xs }
		main :: proc() {
			v := copy({1, 2})
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: [2]int"})
}

@(test)
generic_record_literal_inference :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Pair :: struct($T: typeid) { a, b: T }
		second :: proc(p: Pair($T)) -> T { return p.b }
		main :: proc() {
			v := second({1, 2})
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_record_partial_literal_inference :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Pair :: struct($T: typeid) { a, b: T }
		second :: proc(p: Pair($T)) -> T { return p.b }
		main :: proc() {
			v := second({b = 2.5})
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f64"})
}

@(test)
generic_variadic_poly_inference :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		first :: proc(args: ..$E) -> E {
			r: E
			return r
		}
		main :: proc() {
			v := first(1, 2)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_record_param_from_typed_var :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		Pair :: struct($T: typeid) { a, b: T }
		get_a :: proc(p: Pair($T)) -> T { return p.a }
		main :: proc() {
			p := Pair(Inner){}
			v := get_a(p)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_constrained_generic_binds_full_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		Dummy :: proc(value: $T/[dynamic]$E) -> T { return value }
		main :: proc() {
			items: [dynamic]Inner
			v := Dummy(items)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: [dynamic]Inner"})
}

@(test)
generic_constrained_pointer_dynamic_array_binds_full_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		Dummy :: proc(value: ^$T/[dynamic]$E) -> E { return value^[0] }
		main :: proc() {
			items: [dynamic]Inner
			v := Dummy(&items)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_call_with_local_type_argument :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		main :: proc() {
			Local :: struct { value: int }
			identity :: proc(v: Local) -> Local { return v }
			result := identity(Local{})
			_ = result{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.result: test.Local"})
}

@(test)
generic_plain_poly_ident_in_slice_param :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: []T) -> T { return a }
		main :: proc() {
			s: []f32
			v := second(0, s)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_plain_poly_ident_in_pointer_param :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: ^T) -> T { return a }
		main :: proc() {
			f: f32
			v := second(0, &f)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_named_default_argument_inference :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		third :: proc(a := 0, b: $T, c: $U) -> T { return b }
		main :: proc() {
			i := Inner{}
			v := third(c = 1.5, b = i)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_variadic_poly_after_fixed_param :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		pick :: proc(n: int, args: ..$E) -> E {
			r: E
			return r
		}
		main :: proc() {
			v := pick(1, "a", "b")
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: string"})
}

@(test)
generic_variadic_pointer_poly :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		deref_first :: proc(args: ..^$E) -> E { return args[0]^ }
		main :: proc() {
			i := Inner{}
			v := deref_first(&i, &i)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_array_count_poly_return :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		repeat :: proc(a: [$N]$T) -> [N]T { return a }
		main :: proc() {
			arr: [3]f32
			v := repeat(arr)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: [3]f32"})
}

@(test)
generic_struct_bitset_field_substitution :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		E :: enum { A, B }
		Bits :: struct($T: typeid) { bits: bit_set[T] }
		main :: proc() {
			b: Bits(E)
			v := b.bits
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: bit_set[E]"})
}

@(test)
generic_struct_matrix_field_substitution :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Mat :: struct($T: typeid) { m: matrix[2, 2]T }
		main :: proc() {
			m: Mat(f32)
			v := m.m
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: matrix[2,2]f32"})
}

@(test)
generic_struct_nested_anon_field_substitution :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		Wrap :: struct($T: typeid) { inner: struct { value: T } }
		main :: proc() {
			w: Wrap(Inner)
			v := w.inner.value
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_union_compound_variant_selector :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		Maybe :: union($T: typeid) { T, []T }
		main :: proc() {
			m: Maybe(Inner)
			switch v in m {
			case Inner:
			case []Inner:
				x := v
				_ = x{*}
			}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.x: []Inner"})
}

@(test)
generic_soa_poly_count_return :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Point :: struct { x, y: f32 }
		as_array :: proc(p: #soa[$N]$T) -> [N]T { return {} }
		main :: proc() {
			p: #soa[4]Point
			v := as_array(p)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: [4]Point"})
}

@(test)
generic_untyped_float_default_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		identity :: proc(v: $T) -> T { return v }
		main :: proc() {
			v := identity(1.5)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f64"})
}

@(test)
generic_explicit_type_with_default_arg :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		make :: proc($T: typeid, count := 1) -> T { return T{} }
		main :: proc() {
			v := make(Inner)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_variadic_first_untyped_float_wins :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		first :: proc(args: ..$E) -> E {
			r: E
			return r
		}
		main :: proc() {
			v := first(0.5, 2)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f64"})
}

@(test)
generic_type_cast_argument_inference :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		first_of_value :: proc(a: $T) -> T { return a }
		main :: proc() {
			v := first_of_value(f32(1.5))
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_variadic_spread_poly :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		first :: proc(args: ..$E) -> E {
			r: E
			return r
		}
		main :: proc() {
			v := first(..[]int{4, 5})
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_variadic_typed_arg_overrides_untyped :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		first :: proc(args: ..$E) -> E {
			r: E
			return r
		}
		main :: proc() {
			x: f32 = 1
			v := first(1, x)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_named_later_untyped_selector :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		E :: enum { A, B, C }
		second :: proc(a: $T, b: T) -> T { return b }
		main :: proc() {
			e := E.B
			v := second(b = e, a = .A)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.E"})
}

@(test)
generic_named_argument_with_default_reordered :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		third :: proc(a := 0, b: $T, c: $U) -> T { return b }
		main :: proc() {
			i := Inner{}
			v := third(b = i, c = 1.5)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_plain_poly_ident_in_map_param :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: map[string]T) -> T { return a }
		main :: proc() {
			m: map[string]f32
			v := second(0, m)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_plain_poly_ident_in_array_param :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: [2]T) -> T { return a }
		main :: proc() {
			arr: [2]f32
			v := second(0, arr)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_plain_poly_ident_in_record_param :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Pair :: struct($T: typeid) { a, b: T }
		second :: proc(a: $T, b: Pair(T)) -> T { return a }
		main :: proc() {
			p: Pair(f32)
			v := second(0, p)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_nil_arg_with_typed_pointer :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		second :: proc(a: $T, b: T) -> T { return b }
		main :: proc() {
			p: ^Inner
			v := second(nil, p)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: ^test.Inner"})
}

@(test)
generic_plain_poly_ident_nested_pointer :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: ^^T) -> T { return a }
		main :: proc() {
			f: f32
			p: ^f32 = &f
			pp: ^^f32 = &p
			v := second(0, pp)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_record_literal_multiple_poly_params :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		KV :: struct($K, $V: typeid) { k: K, v: V }
		get_v :: proc(kv: KV($K, $V)) -> V { return kv.v }
		main :: proc() {
			v := get_v({"a", 3})
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_bitset_return_type_substitution :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		E :: enum { A, B }
		make_bits :: proc($T: typeid) -> bit_set[T] { return {} }
		main :: proc() {
			v := make_bits(E)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: bit_set[E]"})
}

@(test)
generic_anon_struct_return_substitution :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		make_box :: proc($T: typeid) -> struct { value: T } { return {value = T{}} }
		main :: proc() {
			v := make_box(Inner).value
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_struct_proc_field_substitution :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		Handler :: struct($T: typeid) { f: proc(x: T) -> T }
		main :: proc() {
			h: Handler(Inner)
			v := h.f(Inner{})
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: test.Inner"})
}

@(test)
generic_struct_fixed_capacity_field_substitution :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Buffer :: struct($N: int, $T: typeid) { data: [dynamic; N]T }
		main :: proc() {
			b: Buffer(4, f32)
			v := b.data
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: [dynamic; 4]f32"})
}

@(test)
generic_multi_name_param_field :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		first :: proc(a, b: $T) -> T { return a }
		main :: proc() {
			v := first(1, 2)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_explicit_type_with_untyped_value :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		make :: proc($T: typeid, count: T) -> T { return count }
		main :: proc() {
			v := make(f32, 1)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_union_selector_completion :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Inner :: struct { alpha: int }
		Maybe :: union($T: typeid) { T, []T }
		main :: proc() {
			m: Maybe(Inner)
			m.{*}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"(Inner)", "([]Inner)"})
}

@(test)
generic_cross_package_record_literal_inference :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "lib",
			source = `package lib
			Pair :: struct($T: typeid) { a, b: T }
			second :: proc(p: Pair($T)) -> T { return p.b }
			`,
		},
	)

	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			v := lib.second({1, 2})
			_ = v{*}
		}
		`,
		packages = packages[:],
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_cross_package_constrained_inference :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "lib",
			source = `package lib
			first_of :: proc(xs: []$E) -> E {
				r: E
				return r
			}
			`,
		},
	)

	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			items := []f32{1, 2}
			v := lib.first_of(items)
			_ = v{*}
		}
		`,
		packages = packages[:],
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_record_fixed_first_param_arg :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Pair :: struct($A: typeid, $B: typeid) { a: A, b: B }
		second :: proc(p: Pair(string, $T)) -> T { return p.b }
		main :: proc() {
			p: Pair(string, f32)
			v := second(p)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_record_count_first_param_arg :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Arr :: struct($N: int, $T: typeid) { items: [N]T }
		second :: proc(a: Arr(3, $T)) -> T { return a.items[0] }
		main :: proc() {
			a: Arr(3, f32)
			v := second(a)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: f32"})
}

@(test)
generic_untyped_comp_lit_binds_from_later_arg :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: T) -> T { return b }
		main :: proc() {
			arr: [2]f32 = {1, 2}
			v := second({3, 4}, arr)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: [2]f32"})
}

@(test)
generic_untyped_default_precedence :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		second :: proc(a: $T, b: T) -> T { return b }
		main :: proc() {
			v := second(1, 2.0)
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: int"})
}

@(test)
generic_untyped_string_default_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		identity :: proc(v: $T) -> T { return v }
		main :: proc() {
			v := identity("hello")
			_ = v{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"test.v: string"})
}
