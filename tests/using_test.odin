package tests

import "core:testing"

import test "src:testing"

@(test)
ast_completion_on_struct_using_field_selector :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package main
		Inner :: struct {
			field: int,
		}
		Outer :: struct {
			using inner: Inner,
		}

		main :: proc() {
			data: Outer
			data.inner.{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, ".", {"Inner.field: int"})
}

@(test)
ast_completion_on_struct_using_field_selector_directly :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		InnerInner :: struct {
			field: int,
		}

		Inner :: struct {
			using ii: InnerInner,
		}

		Outer :: struct {
			using inner: Inner,
		}

		`,
		},
	)
	source := test.Source {
		main     = `package main
		import "my_package"


		main :: proc() {
			data: my_package.Outer
			data.{*}
		}
		`,
		packages = packages[:],
	}

	test.expect_completion_docs(t, &source, ".", {"Outer.field: int"})
}

@(test)
ast_completion_inline_using :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package main

		Foo :: struct {
			using _ : struct {
				a: int,
				b: int,
			}
		}

		main :: proc() {
			foo := Foo{}
			foo.{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {"Foo.a: int", "Foo.b: int"})
}

@(test)
ast_completion_vtable_using :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package main

		IUnknown :: struct {
			using _iunknown_vtable: ^IUnknown_VTable,
		}

		IUnknownVtbl :: IUnknown_VTable
		IUnknown_VTable :: struct {
			QueryInterface: proc "system" (This: ^IUnknown, riid: REFIID, ppvObject: ^rawptr) -> HRESULT,
			AddRef:         proc "system" (This: ^IUnknown) -> ULONG,
			Release:        proc "system" (This: ^IUnknown) -> ULONG,
		}

		main :: proc() {
			foo: ^IUnknown
			foo->{*}
		}
		`,
	}

	test.expect_completion_docs(
		t,
		&source,
		"->",
		{
			`IUnknown.QueryInterface: proc "system" (This: ^IUnknown, riid: REFIID, ppvObject: ^rawptr) -> HRESULT`,
			`IUnknown.AddRef: proc "system" (This: ^IUnknown) -> ULONG`,
			`IUnknown.Release: proc "system" (This: ^IUnknown) -> ULONG`,
		},
	)
}

@(test)
ast_complete_ptr_using :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package main

		B :: struct {
			foo: int,
		}

		A :: struct {
			using b: ^B,
			using a: ^struct {
				f: int,
			},
		}

		main :: proc() {
			foo: A
			foo.{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, "", {`A.b: ^test.B`, `A.a: ^struct {..}`, `A.foo: int`, `A.f: int`})
}

@(test)
ast_completion_struct_using_anonymous_vector_types :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Foo :: struct {
			using _: [3]f32,
		}

		main :: proc() {
			foo: Foo
			foo.{*}
		}

		`,
	}
	test.expect_completion_docs(t, &source, "", {"r: f32", "x: f32"})
}

@(test)
ast_completion_struct_using_named_vector_types :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Foo :: struct {
			using bar: [3]f32,
		}

		main :: proc() {
			foo: Foo
			foo.{*}
		}

		`,
	}
	test.expect_completion_docs(t, &source, "", {"Foo.bar: [3]f32", "r: f32", "x: f32"})
}

@(test)
ast_completion_using_poly_struct :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Array :: struct($T: typeid, $BUFFER_SIZE: int) {
			buf: [BUFFER_SIZE]T,
			len: int,
		}
		String :: struct($BUFFER_SIZE: int) {
			using _: Array(byte, BUFFER_SIZE),
		}

		str: String(5)
		main :: proc() {
			str.{*}
		}
		`,
	}

	test.expect_completion_docs(t, &source, ".", {"String.buf: [5]byte", "String.len: int"})
}

@(test)
completion_using_cross_package_pointer_and_alias :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			w: lib.Wrap
			w.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				Base :: struct { a: int }
				Alias :: Base
				Wrap :: struct { using base: ^Alias }
				`,
			},
		},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "base"})
}

@(test)
completion_using_cross_package_generic_struct :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			w: lib.Wrap
			w.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				Box :: struct($T: typeid) { value: T }
				Wrap :: struct { using box: Box(int) }
				`,
			},
		},
	}
	test.expect_completion_labels(t, &source, ".", {"value", "box"})
}

@(test)
completion_using_package_hides_private_symbols :: proc(t: ^testing.T) {
	source := test.Source {
		main = `#+feature using-stmt
package test
		import "lib"
		main :: proc() {
			using lib
			sh{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				files = {
					{"normal.odin", `package lib
					@(private="package")
					hidden_symbol :: proc() {}
					shown_symbol :: proc() {}
					`},
					{"private.odin", `package lib
					@(private="file")
					file_hidden_symbol :: proc() {}
					`},
				},
			},
		},
	}
	test.expect_completion_docs(
		t,
		&source,
		"",
		{"lib.shown_symbol :: proc()"},
		{"lib.hidden_symbol :: proc()", "lib.file_hidden_symbol :: proc()"},
	)
}

@(test)
ast_completion_using_aliased_package :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(&packages, test.Package{pkg = "my_package", source = `package my_package
			foo :: proc() {}
		`})

	source := test.Source {
		main     = `#+feature using-stmt
package test

		import "my_package"
		mp :: my_package

		main :: proc() {
			using mp
			f{*}
		}
		`,
		packages = packages[:],
	}

	test.expect_completion_docs(t, &source, ".", {"my_package.foo :: proc()"})
}

@(test)
ast_completion_using_aliased_package_multiple :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(&packages, test.Package{pkg = "foo_pkg", source = `package foo_pkg
			foo :: proc() {}
		`})

	append(&packages, test.Package{pkg = "bar_pkg", source = `package bar_pkg
			bar :: proc() {}
		`})

	source := test.Source {
		main     = `#+feature using-stmt
package test

		import "foo_pkg"
		import "bar_pkg"
		fp :: foo_pkg

		main :: proc() {
			using fp
			f{*}
		}
		`,
		packages = packages[:],
	}

	test.expect_completion_docs(t, &source, ".", {"foo_pkg.foo :: proc()"})
}

@(test)
ast_completion_union_option_with_using :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		Foo :: struct{}

		Bar :: struct{}

		Bazz :: union {
			^Foo,
			^Bar,
		}
		`,
		},
	)
	source := test.Source {
		main = `#+feature using-stmt
package test
		import "my_package"

		main :: proc() {
			using my_package

			bazz: Bazz
			if foo, ok := bazz.{*}
		}
		`,
		packages = packages[:],
	}
	test.expect_completion_labels(t, &source, "", {"(^Foo)", "(^Bar)"})
}

