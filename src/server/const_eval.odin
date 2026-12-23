package server

import "core:odin/ast"
import "core:odin/tokenizer"
import "core:strconv"

MAX_CONST_EVAL_DEPTH :: 64
MAX_TYPE_DEF_DEPTH :: 16

@(private = "package")
depth_limit_reached :: proc(depth: int, limit := MAX_CONST_EVAL_DEPTH) -> bool {
	return depth > limit
}

@(private = "package")
integer_type_info :: proc(name: string) -> (bits: int, signed: bool, ok: bool) {
	switch name {
	case "i8":
		return 8, true, true
	case "u8", "byte":
		return 8, false, true
	case "i16", "i16le", "i16be":
		return 16, true, true
	case "u16", "u16le", "u16be":
		return 16, false, true
	case "i32", "i32le", "i32be", "rune":
		return 32, true, true
	case "u32", "u32le", "u32be":
		return 32, false, true
	case "i64", "i64le", "i64be":
		return 64, true, true
	case "u64", "u64le", "u64be":
		return 64, false, true
	case "i128", "i128le", "i128be":
		return 128, true, true
	case "u128", "u128le", "u128be":
		return 128, false, true
	case "int", "isize":
		return 0, true, true
	case "uint", "uintptr", "usize":
		return 0, false, true
	}
	return 0, false, false
}

@(private = "package")
is_integer_type_name :: proc(name: string) -> bool {
	_, _, ok := integer_type_info(name)
	return ok
}

@(private = "package")
apply_integer_cast :: proc(name: string, value: i64) -> i64 {
	bits, signed, ok := integer_type_info(name)
	if !ok || bits <= 0 || bits >= 64 {
		return value
	}

	mask := (u64(1) << u64(bits)) - 1
	x := u64(value) & mask
	if signed && (x & (u64(1) << u64(bits - 1))) != 0 {
		x |= ~mask
	}
	return i64(x)
}

@(private = "package")
eval_integer_binary :: proc(op: tokenizer.Token_Kind, x, y: i64) -> (i64, bool) {
	#partial switch op {
	case .Add:
		return x + y, true
	case .Sub:
		return x - y, true
	case .Mul:
		return x * y, true
	case .Quo:
		if y == 0 {
			return 0, false
		}
		return x / y, true
	case .Mod:
		if y == 0 {
			return 0, false
		}
		return x % y, true
	case .Shl:
		if y < 0 || y >= 64 {
			return 0, false
		}
		return x << u64(y), true
	case .Shr:
		if y < 0 || y >= 64 {
			return 0, false
		}
		return x >> u64(y), true
	case .And:
		return x & y, true
	case .Or:
		return x | y, true
	case .Xor:
		return x ~ y, true
	case .And_Not:
		return x &~ y, true
	}
	return 0, false
}

@(private = "package")
syntactic_integer_type_name :: proc(expr: ^ast.Expr) -> (string, bool) {
	if expr == nil {
		return "", false
	}
	#partial switch v in expr.derived {
	case ^ast.Ident:
		if is_integer_type_name(v.name) {
			return v.name, true
		}
	case ^ast.Selector_Expr:
		if v.field != nil && is_integer_type_name(v.field.name) {
			return v.field.name, true
		}
	case ^ast.Paren_Expr:
		return syntactic_integer_type_name(v.expr)
	}
	return "", false
}

@(private = "package")
ast_direct_len :: proc(node: ^ast.Expr) -> (int, bool) {
	if node == nil {
		return 0, false
	}
	#partial switch v in node.derived {
	case ^ast.Comp_Lit:
		return len(v.elems), true
	case ^ast.Basic_Lit:
		if v.tok.kind == .String {
			s, _, err := strconv.unquote_string(v.tok.text, context.temp_allocator)
			if err == nil {
				return len(s), true
			}
		}
	case ^ast.Enum_Type:
		return len(v.fields), true
	}
	return 0, false
}

@(private = "package")
parse_integer_literal :: proc(tok: tokenizer.Token) -> (i64, bool) {
	if tok.kind == .Rune {
		if len(tok.text) < 3 {
			return 0, false
		}
		r, _, _, err := strconv.unquote_char(tok.text[1:len(tok.text) - 1], '\'')
		return i64(r), err == nil
	}
	if tok.kind != .Integer {
		return 0, false
	}
	text := remove_underscores(tok.text)
	return strconv.parse_i64(text)
}

@(private = "package")
remove_underscores :: proc(text: string) -> string {
	has_underscore := false
	for i in 0 ..< len(text) {
		if text[i] == '_' {
			has_underscore = true
			break
		}
	}
	if !has_underscore {
		return text
	}
	buf := make([dynamic]u8, 0, len(text), context.temp_allocator)
	for i in 0 ..< len(text) {
		if text[i] != '_' {
			append(&buf, text[i])
		}
	}
	return string(buf[:])
}
