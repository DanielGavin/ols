package odin_printer

import "base:intrinsics"
import "core:odin/ast"

// `#unroll(...)` arguments on for loops only exist in newer `core:odin/ast` versions
HAS_UNROLL_ARGS :: intrinsics.type_has_field(ast.For_Stmt, "unroll_args")

for_unroll_args :: proc(stmt: ^ast.For_Stmt) -> []^ast.Expr {
	when HAS_UNROLL_ARGS {
		return stmt.unroll_args
	} else {
		return nil
	}
}

range_unroll_args :: proc(stmt: ^ast.Range_Stmt) -> (args: []^ast.Expr, unroll: bool) {
	when HAS_UNROLL_ARGS {
		return stmt.unroll_args, stmt.unroll
	} else {
		return nil, false
	}
}
