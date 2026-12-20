package tests

import "core:testing"

import test "src:testing"

@(test)
resolver_or_branch_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		get :: proc() -> (Foo, bool) {
			return {}, true
		}

		main :: proc() {
			for {
				_ = (get() or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}
