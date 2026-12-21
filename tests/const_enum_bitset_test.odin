package tests

import "core:strings"
import "core:testing"

import test "src:testing"

@(private = "file")
expect_symbol_hover :: proc(t: ^testing.T, template, symbol, expected: string) {
	marked := strings.concatenate({symbol[:len(symbol) - 1], "{*}", symbol[len(symbol) - 1:]}, context.temp_allocator)
	main, _ := strings.replace(template, "$TARGET", marked, 1, context.temp_allocator)
	source := test.Source{main = main}
	test.expect_hover(t, &source, expected)
}

@(private = "file")
WHEN_ARITHMETIC_SOURCE :: `package test

BASE :: 3
SHIFTED :: BASE << 2
MASKED :: (SHIFTED & 15) == 12 && (SHIFTED >> 2) == BASE

when MASKED && BASE + 1 > 3 && (7 % 4) == 3 && (1 ~ 3) == 2 {
	folded :: proc() {}
}

main :: proc() {
	$TARGET
}
`

@(test)
ast_when_const_arithmetic_and_comparison :: proc(t: ^testing.T) {
	expect_symbol_hover(t, WHEN_ARITHMETIC_SOURCE, "folded", "test.folded :: proc()")
}

@(test)
ast_when_const_size_of_align_of :: proc(t: ^testing.T) {
	expect_symbol_hover(
		t,
		`package test

		when size_of(int) == size_of(uint) && size_of(u64) == 8 && align_of(u64) == 8 {
			sized :: proc() {}
		}

		main :: proc() {
			$TARGET
		}
		`,
		"sized",
		"test.sized :: proc()",
	)
}

@(private = "file")
WHEN_BITSET_SOURCE :: `package test

Flag :: enum { A, B, C }
Flags :: bit_set[Flag]
MY_FLAGS :: Flags{.A, .B}

when .A in MY_FLAGS {
	present :: proc() {}
}
when .C not_in MY_FLAGS {
	absent :: proc() {}
}
when (Flags{.A} < MY_FLAGS) && (MY_FLAGS >= Flags{.A, .B}) && ((MY_FLAGS & Flags{.A, .B}) == MY_FLAGS) {
	subset_ok :: proc() {}
}
when ((MY_FLAGS | Flags{.C}) == (Flags{.A, .B, .C})) && ((MY_FLAGS + Flags{.C}) == (Flags{.A, .B, .C})) {
	union_ok :: proc() {}
}
when ((MY_FLAGS - Flags{.A}) == (Flags{.B})) && ((MY_FLAGS &~ Flags{.A}) == (Flags{.B})) {
	difference_ok :: proc() {}
}
when (~MY_FLAGS == Flags{.C}) && ((MY_FLAGS ~ Flags{.A}) == (Flags{.B})) {
	complement_ok :: proc() {}
}

main :: proc() {
	$TARGET
}
`

@(test)
ast_when_const_bitset_membership_present :: proc(t: ^testing.T) {
	expect_symbol_hover(t, WHEN_BITSET_SOURCE, "present", "test.present :: proc()")
}

@(test)
ast_when_const_bitset_membership_absent :: proc(t: ^testing.T) {
	expect_symbol_hover(t, WHEN_BITSET_SOURCE, "absent", "test.absent :: proc()")
}

@(test)
ast_when_const_bitset_subset :: proc(t: ^testing.T) {
	expect_symbol_hover(t, WHEN_BITSET_SOURCE, "subset_ok", "test.subset_ok :: proc()")
}

@(test)
ast_when_const_bitset_union :: proc(t: ^testing.T) {
	expect_symbol_hover(t, WHEN_BITSET_SOURCE, "union_ok", "test.union_ok :: proc()")
}

@(test)
ast_when_const_bitset_difference :: proc(t: ^testing.T) {
	expect_symbol_hover(t, WHEN_BITSET_SOURCE, "difference_ok", "test.difference_ok :: proc()")
}

@(test)
ast_when_const_bitset_complement :: proc(t: ^testing.T) {
	expect_symbol_hover(t, WHEN_BITSET_SOURCE, "complement_ok", "test.complement_ok :: proc()")
}


@(test)
ast_when_const_builtin_helpers :: proc(t: ^testing.T) {
	expect_symbol_hover(
		t,
		`package test

		E :: enum { A = 1, B = A + 2 }

		when len([3]int) == 3 && len(E) == 2 && min(2, 3) == 2 && max(2, 3) == 3 {
			helper_const_ok :: proc() {}
		}

		main :: proc() {
			$TARGET
		}
		`,
		"helper_const_ok",
		"test.helper_const_ok :: proc()",
	)
}

@(test)
ast_when_const_sanitizer_flags :: proc(t: ^testing.T) {
	expect_symbol_hover(
		t,
		`package test

		when .Address not_in ODIN_SANITIZER_FLAGS && ODIN_SANITIZER_FLAGS == {} {
			sanitizer_ok :: proc() {}
		}

		main :: proc() {
			$TARGET
		}
		`,
		"sanitizer_ok",
		"test.sanitizer_ok :: proc()",
	)
}

@(test)
ast_when_const_enum_explicit_values :: proc(t: ^testing.T) {
	expect_symbol_hover(
		t,
		`package test

		E :: enum { A = 1, B = A + 2 }

		when E.B == .B && E.B > E.A {
			enum_ok :: proc() {}
		}

		main :: proc() {
			$TARGET
		}
		`,
		"enum_ok",
		"test.enum_ok :: proc()",
	)
}

@(test)
ast_bitset_binary_completion_untyped_left :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Foo :: enum { Aa, Ab, Ac }
		Foo_Set :: bit_set[Foo]
		main :: proc() {
			foo_set := Foo_Set{}
			bar := {.{*} | foo_set}
			_ = bar
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"Aa", "Ab", "Ac"})
}

@(private = "file")
BITSET_HOVER_SOURCE :: `package test
Foo :: enum { A, B, C }
Foo_Set :: bit_set[Foo]
main :: proc() {
	foo_set: Foo_Set
	joined := foo_set | {.A}
	removed := foo_set - {.A}
	inverted := ~foo_set
	is_subset := foo_set < {.A, .B}
	is_member := .A in foo_set
	cardinality := card(foo_set)
	_, _, _, _, _, _ = joined, removed, inverted, is_subset, is_member, cardinality
	$TARGET
}
`

@(test)
ast_bitset_hover_union_operation :: proc(t: ^testing.T) {
	expect_symbol_hover(t, BITSET_HOVER_SOURCE, "joined", "test.joined: bit_set[Foo]")
}

@(test)
ast_bitset_hover_difference_operation :: proc(t: ^testing.T) {
	expect_symbol_hover(t, BITSET_HOVER_SOURCE, "removed", "test.removed: bit_set[Foo]")
}

@(test)
ast_bitset_hover_complement_operation :: proc(t: ^testing.T) {
	expect_symbol_hover(t, BITSET_HOVER_SOURCE, "inverted", "test.inverted: bit_set[Foo]")
}

@(test)
ast_bitset_hover_subset_operation :: proc(t: ^testing.T) {
	expect_symbol_hover(t, BITSET_HOVER_SOURCE, "is_subset", "test.is_subset: bool")
}

@(test)
ast_bitset_hover_member_operation :: proc(t: ^testing.T) {
	expect_symbol_hover(t, BITSET_HOVER_SOURCE, "is_member", "test.is_member: bool")
}

@(test)
ast_bitset_hover_card_operation :: proc(t: ^testing.T) {
	expect_symbol_hover(t, BITSET_HOVER_SOURCE, "cardinality", "test.cardinality: int")
}
