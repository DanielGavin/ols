package server

import "core:fmt"
import "core:odin/ast"
import "core:strconv"
import "core:strings"

import "src:common"

Type_Layout :: struct {
	size:  i64,
	align: i64,
}

Field_Layout :: struct {
	name:   string,
	offset: i64,
	layout: Type_Layout,
}

LAYOUT_MAX_DEPTH :: 32

@(private = "file")
align_forward :: proc(x, align: i64) -> i64 {
	if align <= 1 {
		return x
	}
	return (x + align - 1) / align * align
}

@(private = "file")
next_pow2_i64 :: proc(x: i64) -> i64 {
	if x <= 0 {
		return 0
	}
	if x > (1 << 62) {
		return 1 << 62
	}
	n := x - 1
	n |= n >> 1
	n |= n >> 2
	n |= n >> 4
	n |= n >> 8
	n |= n >> 16
	n |= n >> 32
	return n + 1
}

@(private = "file")
target_pointer_size :: proc() -> i64 {
	switch common.config.profile.arch {
	case "i386", "arm32", "wasm32", "wasm64p32":
		return 4
	}
	return 8
}

@(private = "file")
target_int_size :: proc() -> i64 {
	switch common.config.profile.arch {
	case "i386", "arm32", "wasm32":
		return 4
	}
	return 8
}

// Matches `build_context.max_align` for the target metrics table.
@(private = "file")
target_max_align :: proc() -> i64 {
	switch common.config.profile.arch {
	case "arm32":
		return 8
	}
	return 16
}

// Matches `type_target_max_align`: the i386 System V psABI caps every scalar at 4.
@(private = "file")
target_type_max_align :: proc() -> i64 {
	align := target_max_align()
	if common.config.profile.arch == "i386" && common.config.profile.os != "windows" {
		align = min(align, 4)
	}
	return align
}

@(private = "file")
target_max_simd_align :: proc() -> i64 {
	switch common.config.profile.arch {
	case "arm32":
		return 8
	case "arm64":
		return 16
	case "amd64":
		if common.config.profile.os == "darwin" {
			return 16
		}
		return 512
	case "i386", "wasm32", "wasm64p32", "riscv64":
		return 512
	}
	return 512
}

@(private = "file")
allocator_layout :: proc() -> Type_Layout {
	ptr := target_pointer_size()
	return {2 * ptr, ptr}
}

@(private = "file")
basic_type_layout :: proc(name: string) -> (Type_Layout, bool) {
	ptr := target_pointer_size()
	word := target_int_size()
	max_align := target_type_max_align()
	switch name {
	case "bool", "b8", "i8", "u8", "byte":
		return {1, 1}, true
	case "b16", "i16", "u16", "i16le", "i16be", "u16le", "u16be", "f16", "f16le", "f16be":
		return {2, 2}, true
	case "b32", "i32", "u32", "i32le", "i32be", "u32le", "u32be", "f32", "f32le", "f32be", "rune":
		return {4, 4}, true
	case "b64", "i64", "u64", "i64le", "i64be", "u64le", "u64be", "f64", "f64le", "f64be", "typeid":
		return {8, 8}, true
	case "i128", "u128", "i128le", "i128be", "u128le", "u128be":
		return {16, min(16, max_align)}, true
	case "int", "uint":
		return {word, word}, true
	case "uintptr", "rawptr", "cstring", "cstring16":
		return {ptr, ptr}, true
	case "string", "string16":
		return {2 * word, word}, true
	case "any":
		return {16, 8}, true
	case "complex32":
		return {4, min(4 / 2, max_align)}, true
	case "complex64":
		return {8, min(8 / 2, max_align)}, true
	case "complex128":
		return {16, min(16 / 2, max_align)}, true
	case "quaternion64":
		return {8, min(8 / 4, max_align)}, true
	case "quaternion128":
		return {16, min(16 / 4, max_align)}, true
	case "quaternion256":
		return {32, min(32 / 4, max_align)}, true
	}
	return {}, false
}

const_basic_type_layout :: proc(name: string) -> (Type_Layout, bool) {
	return basic_type_layout(name)
}

const_target_pointer_size :: proc() -> i64 {
	return target_pointer_size()
}

const_align_forward :: proc(x, align: i64) -> i64 {
	return align_forward(x, align)
}

@(private = "file")
layout_is_numeric_type_name :: proc(name: string) -> bool {
	switch name {
	case "int", "uint", "uintptr", "isize", "usize",
	     "i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64", "i128", "u128",
	     "byte", "rune",
	     "i16le", "i16be", "i32le", "i32be", "i64le", "i64be", "i128le", "i128be",
	     "u16le", "u16be", "u32le", "u32be", "u64le", "u64be", "u128le", "u128be":
		return true
	}
	return false
}

@(private = "file")
layout_apply_int_cast :: proc(name: string, value: i64) -> i64 {
	bits := 0
	signed := false
	switch name {
	case "i8", "i8le", "i8be":
		bits, signed = 8, true
	case "u8", "byte", "u8le", "u8be":
		bits = 8
	case "i16", "i16le", "i16be":
		bits, signed = 16, true
	case "u16", "u16le", "u16be":
		bits = 16
	case "i32", "i32le", "i32be", "rune":
		bits, signed = 32, true
	case "u32", "u32le", "u32be":
		bits = 32
	case "i64", "i64le", "i64be":
		bits, signed = 64, true
	case "u64", "u64le", "u64be":
		bits = 64
	}
	if bits > 0 && bits < 64 {
		mask := (u64(1) << u64(bits)) - 1
		x := u64(value) & mask
		if signed && (x & (u64(1) << u64(bits - 1))) != 0 {
			x |= ~mask
		}
		return i64(x)
	}
	return value
}

@(private = "file")
layout_cast_type_name :: proc(ast_context: ^AstContext, expr: ^ast.Expr) -> (string, bool) {
	if expr == nil {
		return "", false
	}
	#partial switch v in expr.derived {
	case ^ast.Ident:
		if layout_is_numeric_type_name(v.name) {
			return v.name, true
		}
		if symbol, ok := resolve_type_expression(ast_context, expr); ok {
			#partial switch value in symbol.value {
			case SymbolBasicValue:
				if value.ident != nil && layout_is_numeric_type_name(value.ident.name) {
					return value.ident.name, true
				}
			}
		}
	case ^ast.Selector_Expr:
		if v.field != nil && layout_is_numeric_type_name(v.field.name) {
			return v.field.name, true
		}
	case ^ast.Paren_Expr:
		return layout_cast_type_name(ast_context, v.expr)
	}
	return "", false
}

@(private = "file")
layout_eval_len :: proc(ast_context: ^AstContext, arg: ^ast.Expr, depth: int) -> (value: i64, ok: bool) {
	if arg == nil {
		return 0, false
	}
	#partial switch v in arg.derived {
	case ^ast.Array_Type:
		if v.len != nil {
			return eval_const_int(ast_context, v.len, depth + 1)
		}
	case ^ast.Comp_Lit:
		return i64(len(v.elems)), true
	case ^ast.Basic_Lit:
		if v.tok.kind == .String {
			s, _, err := strconv.unquote_string(v.tok.text, context.temp_allocator)
			return i64(len(s)), err == nil
		}
	case ^ast.Enum_Type:
		return i64(len(v.fields)), true
	case ^ast.Ident:
		symbol := resolve_type_identifier(ast_context, v^) or_return
		if enum_value, is_enum := symbol.value.(SymbolEnumValue); is_enum {
			return i64(len(enum_value.names)), true
		}
	case ^ast.Selector_Expr:
		symbol := resolve_type_expression(ast_context, arg) or_return
		if enum_value, is_enum := symbol.value.(SymbolEnumValue); is_enum {
			return i64(len(enum_value.names)), true
		}
	}
	return 0, false
}

@(private = "file")
layout_enum_values :: proc(
	ast_context: ^AstContext,
	v: SymbolEnumValue,
	depth: int,
) -> (
	values: map[string]i64,
	ok: bool,
) {
	if len(v.names) == 0 {
		return nil, false
	}
	values = make(map[string]i64, context.temp_allocator)
	current: i64 = -1
	for name, i in v.names {
		if i < len(v.values) && v.values[i] != nil {
			current = eval_const_int(ast_context, v.values[i], depth + 1, &values) or_return
		} else {
			current += 1
		}
		values[name] = current
	}
	return values, true
}

@(private = "file")
layout_enum_member_value :: proc(
	ast_context: ^AstContext,
	v: SymbolEnumValue,
	member: string,
	depth: int,
) -> (
	value: i64,
	ok: bool,
) {
	values := layout_enum_values(ast_context, v, depth) or_return
	val, found := values[member]
	return val, found
}

eval_const_int :: proc(
	ast_context: ^AstContext,
	expr: ^ast.Expr,
	depth := 0,
	locals: ^map[string]i64 = nil,
) -> (
	value: i64,
	ok: bool,
) {
	if expr == nil || depth > LAYOUT_MAX_DEPTH {
		return 0, false
	}

	set_ast_package_from_node_scoped(ast_context, expr)

	#partial switch v in expr.derived {
	case ^ast.Basic_Lit:
		#partial switch v.tok.kind {
		case .Integer:
			text, _ := strings.remove_all(v.tok.text, "_", context.temp_allocator)
			return strconv.parse_i64(text)
		case .Rune:
			text := v.tok.text
			if len(text) < 3 {
				return 0, false
			}
			r, _, _, err := strconv.unquote_char(text[1:len(text) - 1], '\'')
			return i64(r), err == nil
		}
	case ^ast.Paren_Expr:
		return eval_const_int(ast_context, v.expr, depth + 1, locals)
	case ^ast.Type_Cast:
		x := eval_const_int(ast_context, v.expr, depth + 1, locals) or_return
		if v.tok.kind == .Cast {
			if name, name_ok := layout_cast_type_name(ast_context, v.type); name_ok {
				return layout_apply_int_cast(name, x), true
			}
		}
		return x, true
	case ^ast.Implicit_Selector_Expr:
		if locals != nil {
			if value, found := locals[v.field.name]; found {
				return value, true
			}
		}
	case ^ast.Unary_Expr:
		x := eval_const_int(ast_context, v.expr, depth + 1, locals) or_return
		#partial switch v.op.kind {
		case .Sub:
			return -x, true
		case .Add:
			return x, true
		case .Xor:
			return ~x, true
		}
	case ^ast.Binary_Expr:
		x := eval_const_int(ast_context, v.left, depth + 1, locals) or_return
		y := eval_const_int(ast_context, v.right, depth + 1, locals) or_return
		#partial switch v.op.kind {
		case .Add:
			return x + y, true
		case .Sub:
			return x - y, true
		case .Mul:
			return x * y, true
		case .Quo:
			return y == 0 ? 0 : x / y, y != 0
		case .Mod:
			return y == 0 ? 0 : x % y, y != 0
		case .Shl:
			return x << u64(y), y >= 0
		case .Shr:
			return x >> u64(y), y >= 0
		case .And:
			return x & y, true
		case .Or:
			return x | y, true
		case .Xor:
			return x ~ y, true
		case .And_Not:
			return x &~ y, true
		}
	case ^ast.Ident:
		if locals != nil {
			if value, found := locals[v.name]; found {
				return value, true
			}
		}
		symbol := resolve_type_identifier(ast_context, v^) or_return
		return eval_const_symbol(ast_context, symbol, expr, depth)
	case ^ast.Selector_Expr:
		if base, base_ok := resolve_type_expression(ast_context, v.expr); base_ok {
			if enum_value, is_enum := base.value.(SymbolEnumValue); is_enum && v.field != nil {
				return layout_enum_member_value(ast_context, enum_value, v.field.name, depth + 1)
			}
		}
		symbol := resolve_type_expression(ast_context, expr) or_return
		return eval_const_symbol(ast_context, symbol, expr, depth)
	case ^ast.Call_Expr:
		if ident, is_ident := v.expr.derived.(^ast.Ident); is_ident && len(v.args) > 0 {
			switch ident.name {
			case "size_of":
				if len(v.args) == 1 {
					layout := type_expr_layout(ast_context, v.args[0], depth + 1) or_return
					return layout.size, true
				}
			case "align_of":
				if len(v.args) == 1 {
					layout := type_expr_layout(ast_context, v.args[0], depth + 1) or_return
					return layout.align, true
				}
			case "len":
				if len(v.args) == 1 {
					return layout_eval_len(ast_context, v.args[0], depth + 1)
				}
			case "min", "max":
				first := eval_const_int(ast_context, v.args[0], depth + 1, locals) or_return
				result := first
				for i in 1 ..< len(v.args) {
					next := eval_const_int(ast_context, v.args[i], depth + 1, locals) or_return
					if ident.name == "min" {
						result = min(result, next)
					} else {
						result = max(result, next)
					}
				}
				return result, true
			}
		}
		if len(v.args) == 1 {
			if name, is_cast := layout_cast_type_name(ast_context, v.expr); is_cast {
				x := eval_const_int(ast_context, v.args[0], depth + 1, locals) or_return
				return layout_apply_int_cast(name, x), true
			}
		}
	}
	return 0, false
}

@(private = "file")
eval_const_symbol :: proc(
	ast_context: ^AstContext,
	symbol: Symbol,
	from: ^ast.Expr,
	depth: int,
) -> (
	value: i64,
	ok: bool,
) {
	if symbol.value_expr != nil && symbol.value_expr != from {
		return eval_const_int(ast_context, symbol.value_expr, depth + 1)
	}
	if v, is_untyped := symbol.value.(SymbolUntypedValue); is_untyped && v.type == .Integer {
		text, _ := strings.remove_all(v.tok.text, "_", context.temp_allocator)
		return strconv.parse_i64(text)
	}
	return 0, false
}

@(private = "file")
enum_value_range :: proc(ast_context: ^AstContext, v: SymbolEnumValue, depth: int) -> (lo, hi: i64, ok: bool) {
	if len(v.names) == 0 {
		return 0, 0, false
	}
	values := layout_enum_values(ast_context, v, depth) or_return
	lo, hi = values[v.names[0]], values[v.names[0]]
	for name in v.names[1:] {
		value := values[name]
		lo = min(lo, value)
		hi = max(hi, value)
	}
	return lo, hi, true
}

@(private = "file")
array_count :: proc(ast_context: ^AstContext, len_expr: ^ast.Expr, depth: int) -> (count: i64, ok: bool) {
	if n, is_const := eval_const_int(ast_context, len_expr, depth + 1); is_const {
		return n, true
	}
	symbol := resolve_type_expression(ast_context, len_expr) or_return
	if e, is_enum := symbol.value.(SymbolEnumValue); is_enum {
		lo, hi := enum_value_range(ast_context, e, depth + 1) or_return
		return hi - lo + 1, true
	}
	return 0, false
}

@(private = "file")
bit_set_layout :: proc(ast_context: ^AstContext, v: SymbolBitSetValue, depth: int) -> (result: Type_Layout, ok: bool) {
	if v.underlying != nil {
		return type_expr_layout(ast_context, v.underlying, depth + 1)
	}

	lo, hi: i64
	if range, is_range := v.expr.derived.(^ast.Binary_Expr);
	   is_range && (range.op.kind == .Range_Half || range.op.kind == .Range_Full || range.op.kind == .Ellipsis) {
		lo = eval_const_int(ast_context, range.left, depth + 1) or_return
		hi = eval_const_int(ast_context, range.right, depth + 1) or_return
		if range.op.kind == .Range_Half {
			hi -= 1
		}
	} else {
		symbol := resolve_type_expression(ast_context, v.expr) or_return
		e := symbol.value.(SymbolEnumValue) or_return
		lo, hi = enum_value_range(ast_context, e, depth + 1) or_return
	}

	bits := hi - lo + 1
	switch {
	case bits <= 8:
		return {1, 1}, true
	case bits <= 16:
		return {2, 2}, true
	case bits <= 32:
		return {4, 4}, true
	case bits <= 64:
		return {8, 8}, true
	case bits <= 128:
		return {16, 16}, true
	}
	// Mirrors the compiler: out-of-range bit sets are capped to 8 bytes.
	return {8, 8}, true
}

@(private = "file")
is_pointer_like_symbol :: proc(symbol: Symbol) -> bool {
	if symbol.pointers > 0 {
		if .SoaPointer in symbol.flags {
			return false
		}
		return true
	}
	#partial switch v in symbol.value {
	case SymbolMultiPointerValue, SymbolProcedureValue:
		return true
	case SymbolBasicValue:
		if v.ident != nil {
			switch v.ident.name {
			case "rawptr", "cstring", "cstring16":
				return true
			}
		}
	}
	return false
}

@(private = "file")
soa_stagger_column :: proc(offsets: []i64, index: int, offset, align, size: i64) -> i64 {
	PERIOD :: 4096
	SLOT :: 128

	if index >= PERIOD / SLOT {
		return offset
	}
	step := max(align, i64(SLOT))
	limit := min(size, i64(PERIOD))
	start := offset
	curr := offset
	for i := 0; i < index; i += 1 {
		apart := curr - offsets[i]
		residue := apart % PERIOD
		if apart >= PERIOD - SLOT && (residue < SLOT || residue > PERIOD - SLOT) {
			curr = align_forward(curr + 1, step)
			if curr - start > limit {
				return start
			}
			i = -1
		}
	}
	return curr
}

// Mirrors `type_set_offsets_of` and the struct/union parts of `type_size_of_internal`
// and `type_align_of_internal` in the compiler.
@(private = "file")
compute_record_layout :: proc(
	fields: []Type_Layout,
	is_packed, is_raw_union: bool,
	min_field_align, max_field_align: i64,
	custom_align: i64,
	soa_column_count: int,
	offsets: []i64,
) -> Type_Layout {
	raw_align: i64 = 1
	for f in fields {
		raw_align = max(raw_align, f.align)
	}

	align := raw_align
	if custom_align > 0 {
		align = max(custom_align, 1)
	} else if is_packed {
		align = 1
	} else {
		if min_field_align > 0 {
			align = max(align, min_field_align)
		}
		if max_field_align > 0 {
			align = min(align, max_field_align)
		}
	}

	if is_raw_union {
		max_size: i64 = 0
		for f in fields {
			max_size = max(max_size, f.size)
		}
		for i in 0 ..< len(fields) {
			offsets[i] = 0
		}
		return {align_forward(max_size, align), align}
	}

	if len(fields) == 0 {
		return {0, align}
	}

	min_eff := max(min_field_align, 1)
	curr: i64 = 0
	for f, i in fields {
		if is_packed {
			offsets[i] = curr
			curr += f.size
		} else {
			field_align := max(f.align, min_eff)
			if max_field_align > 0 {
				field_align = min(field_align, max_field_align)
			}
			curr = align_forward(curr, field_align)
			if i < soa_column_count {
				curr = soa_stagger_column(offsets, i, curr, field_align, f.size)
			}
			offsets[i] = curr
			curr += f.size
		}
	}

	size := offsets[len(fields) - 1] + fields[len(fields) - 1].size
	return {align_forward(size, align), align}
}

@(private = "file")
union_layout :: proc(ast_context: ^AstContext, v: SymbolUnionValue, depth: int) -> (result: Type_Layout, ok: bool) {
	if len(v.types) == 0 {
		return {0, 1}, true
	}

	custom_align: i64 = 0
	if v.align != nil {
		custom_align = eval_const_int(ast_context, v.align, depth + 1) or_return
	}

	max_size, max_align: i64 = 0, 1
	for t in v.types {
		l := type_expr_layout(ast_context, t, depth + 1) or_return
		max_size = max(max_size, l.size)
		max_align = max(max_align, l.align)
	}

	align := custom_align > 0 ? custom_align : max_align

	if len(v.types) == 1 {
		if symbol, resolved := resolve_type_expression(ast_context, v.types[0]);
		   resolved && is_pointer_like_symbol(symbol) {
			return {align_forward(max_size, align), align}, true
		}
	}

	// Mirrors `union_tag_size` in the compiler.
	tag_size: i64 = 1
	if len(v.types) >= 1 << 16 {
		tag_size = 4
	} else if len(v.types) >= 1 << 8 {
		tag_size = 2
	}
	tag_size = max(tag_size, align)
	tag_size = min(tag_size, target_max_align(), 8)

	size := align_forward(max_size, tag_size) + tag_size
	return {align_forward(size, align), align}, true
}

struct_layout :: proc(
	ast_context: ^AstContext,
	v: SymbolStructValue,
	depth := 0,
	fields: ^[dynamic]Field_Layout = nil,
) -> (
	result: Type_Layout,
	ok: bool,
) {
	if depth > LAYOUT_MAX_DEPTH {
		return {}, false
	}

	is_packed := .Is_Packed in v.tags
	is_raw_union := .Is_Raw_Union in v.tags

	min_field_align, max_field_align, custom_align: i64 = 0, 0, 0
	if v.min_field_align != nil {
		min_field_align = eval_const_int(ast_context, v.min_field_align, depth + 1) or_return
	}
	if v.max_field_align != nil {
		max_field_align = eval_const_int(ast_context, v.max_field_align, depth + 1) or_return
	}
	if v.align != nil {
		custom_align = eval_const_int(ast_context, v.align, depth + 1) or_return
	}

	field_names := make([dynamic]string, context.temp_allocator)
	field_layouts := make([dynamic]Type_Layout, context.temp_allocator)
	for name, i in v.names {
		if i < len(v.from_usings) && v.from_usings[i] != -1 {
			continue
		}
		append(&field_names, name)
		append(&field_layouts, type_expr_layout(ast_context, v.types[i], depth + 1) or_return)
	}

	offsets := make([]i64, len(field_layouts), context.temp_allocator)
	layout := compute_record_layout(
		field_layouts[:],
		is_packed,
		is_raw_union,
		min_field_align,
		max_field_align,
		custom_align,
		0,
		offsets,
	)

	if fields != nil {
		for i in 0 ..< len(field_layouts) {
			append(
				fields,
				Field_Layout {
					name = field_names[i],
					offset = offsets[i],
					layout = field_layouts[i],
				},
			)
		}
	}

	return layout, true
}

@(private = "file")
Soa_Array_Kind :: enum {
	Fixed,
	Slice,
	Dynamic,
	Fixed_Capacity_Dynamic,
}

@(private = "file")
fixed_array_layout :: proc(elem: Type_Layout, count: i64) -> Type_Layout {
	if count <= 0 {
		return {0, elem.align}
	}
	alignment := align_forward(elem.size, elem.align)
	return {alignment * (count - 1) + elem.size, elem.align}
}

@(private = "file")
soa_array_layout :: proc(columns: []Type_Layout, kind: Soa_Array_Kind, count: i64) -> Type_Layout {
	ptr := target_pointer_size()
	word := target_int_size()

	inline := kind == .Fixed || kind == .Fixed_Capacity_Dynamic
	fields := make([dynamic]Type_Layout, 0, len(columns) + 3, context.temp_allocator)
	for column in columns {
		if inline {
			append(&fields, fixed_array_layout(column, count))
		} else {
			append(&fields, Type_Layout{ptr, ptr})
		}
	}

	if kind != .Fixed {
		append(&fields, Type_Layout{word, word}) // __$len
	}
	if kind == .Dynamic {
		append(&fields, Type_Layout{word, word}) // __$cap
		append(&fields, allocator_layout())
	}

	soa_column_count := inline ? len(columns) : 0
	offsets := make([]i64, len(fields), context.temp_allocator)
	return compute_record_layout(fields[:], false, false, 0, 0, 0, soa_column_count, offsets)
}

@(private = "file")
soa_split_columns :: proc(
	ast_context: ^AstContext,
	type_expr: ^ast.Expr,
	flags: ast.Field_Flags,
	columns: ^[dynamic]Type_Layout,
	depth: int,
) -> (ok: bool) {
	if type_expr == nil || depth > LAYOUT_MAX_DEPTH {
		return false
	}
	symbol := resolve_type_expression(ast_context, type_expr) or_return

	if .Soa_Split in flags {
		#partial switch v in symbol.value {
		case SymbolStructValue:
			if .Is_Raw_Union not_in v.tags {
				for _, i in v.names {
					if i < len(v.from_usings) && v.from_usings[i] != -1 {
						continue
					}
					field_flags: ast.Field_Flags = {}
					if i < len(v.field_flags) {
						field_flags = v.field_flags[i]
					}
					soa_split_columns(ast_context, v.types[i], field_flags, columns, depth + 1) or_return
				}
				return true
			}
		case SymbolFixedArrayValue:
			if .Soa not_in symbol.flags && .Simd not_in symbol.flags {
				n := array_count(ast_context, v.len, depth + 1) or_return
				if n <= 4 {
					element := type_expr_layout(ast_context, v.expr, depth + 1) or_return
					for _ in 0 ..< n {
						append(columns, element)
					}
					return true
				}
			}
		}
	}

	append(columns, type_expr_layout(ast_context, type_expr, depth + 1) or_return)
	return true
}

@(private = "file")
soa_element_columns :: proc(
	ast_context: ^AstContext,
	elem: ^ast.Expr,
	depth: int,
) -> (
	columns: [dynamic]Type_Layout,
	ok: bool,
) {
	columns = make([dynamic]Type_Layout, context.temp_allocator)
	if elem == nil || depth > LAYOUT_MAX_DEPTH {
		return columns, false
	}
	symbol := resolve_type_expression(ast_context, elem) or_return

	#partial switch v in symbol.value {
	case SymbolStructValue:
		for _, i in v.names {
			if i < len(v.from_usings) && v.from_usings[i] != -1 {
				continue
			}
			flags: ast.Field_Flags = {}
			if i < len(v.field_flags) {
				flags = v.field_flags[i]
			}
			soa_split_columns(ast_context, v.types[i], flags, &columns, depth + 1) or_return
		}
		return columns, true
	case SymbolFixedArrayValue:
		if .Soa in symbol.flags || .Simd in symbol.flags {
			return columns, false
		}
		n := array_count(ast_context, v.len, depth + 1) or_return
		if n > 4 {
			return columns, false
		}
		element := type_expr_layout(ast_context, v.expr, depth + 1) or_return
		for _ in 0 ..< n {
			append(&columns, element)
		}
		return columns, true
	}
	return columns, false
}

type_expr_layout :: proc(ast_context: ^AstContext, expr: ^ast.Expr, depth := 0) -> (result: Type_Layout, ok: bool) {
	if expr == nil || depth > LAYOUT_MAX_DEPTH {
		return {}, false
	}
	symbol := resolve_type_expression(ast_context, expr) or_return
	return symbol_layout(ast_context, symbol, depth + 1)
}

symbol_layout :: proc(ast_context: ^AstContext, symbol: Symbol, depth := 0) -> (result: Type_Layout, ok: bool) {
	if depth > LAYOUT_MAX_DEPTH {
		return {}, false
	}

	ptr := target_pointer_size()
	word := target_int_size()

	if symbol.pointers > 0 {
		if .SoaPointer in symbol.flags {
			return {2 * word, word}, true
		}
		return {ptr, ptr}, true
	}

	switch v in symbol.value {
	case SymbolBasicValue:
		if v.ident == nil {
			return {}, false
		}
		return basic_type_layout(v.ident.name)
	case SymbolStructValue:
		return struct_layout(ast_context, v, depth + 1)
	case SymbolUnionValue:
		return union_layout(ast_context, v, depth + 1)
	case SymbolEnumValue:
		if v.base_type != nil {
			return type_expr_layout(ast_context, v.base_type, depth + 1)
		}
		return {word, word}, true
	case SymbolBitSetValue:
		return bit_set_layout(ast_context, v, depth + 1)
	case SymbolBitFieldValue:
		return type_expr_layout(ast_context, v.backing_type, depth + 1)
	case SymbolFixedArrayValue:
		n := array_count(ast_context, v.len, depth + 1) or_return
		if .Soa in symbol.flags {
			if columns, columns_ok := soa_element_columns(ast_context, v.expr, depth + 1); columns_ok {
				return soa_array_layout(columns[:], .Fixed, n), true
			}
		}
		elem := type_expr_layout(ast_context, v.expr, depth + 1) or_return
		if .Simd in symbol.flags {
			size := elem.size * n
			align := min(max(next_pow2_i64(size), 1), target_max_simd_align())
			return {size, align}, true
		}
		return fixed_array_layout(elem, n), true
	case SymbolDynamicArrayValue:
		if .Soa in symbol.flags {
			if columns, columns_ok := soa_element_columns(ast_context, v.expr, depth + 1); columns_ok {
				if v.cap != nil {
					n := eval_const_int(ast_context, v.cap, depth + 1) or_return
					return soa_array_layout(columns[:], .Fixed_Capacity_Dynamic, n), true
				}
				return soa_array_layout(columns[:], .Dynamic, 0), true
			}
		}
		if v.cap != nil {
			n := eval_const_int(ast_context, v.cap, depth + 1) or_return
			elem := type_expr_layout(ast_context, v.expr, depth + 1) or_return
			align := max(elem.align, word)
			return {align_forward(align_forward(elem.size * n, word) + word, align), align}, true
		}
		return {3 * word + 2 * ptr, word}, true
	case SymbolSliceValue:
		if .Soa in symbol.flags {
			if columns, columns_ok := soa_element_columns(ast_context, v.expr, depth + 1); columns_ok {
				return soa_array_layout(columns[:], .Slice, 0), true
			}
		}
		return {2 * word, word}, true
	case SymbolMultiPointerValue:
		return {ptr, ptr}, true
	case SymbolMapValue:
		return {4 * ptr, ptr}, true
	case SymbolMatrixValue:
		rows := eval_const_int(ast_context, v.x, depth + 1) or_return
		cols := eval_const_int(ast_context, v.y, depth + 1) or_return
		elem := type_expr_layout(ast_context, v.expr, depth + 1) or_return
		stride: i64 = 0
		if rows != 0 {
			stride = elem.size * rows
		}
		size := stride * cols
		align := min(max(stride & -stride, elem.align), min(16, target_max_simd_align()))
		return {size, align}, true
	case SymbolProcedureValue:
		return {ptr, ptr}, true
	case SymbolPackageValue,
	     SymbolGenericValue,
	     SymbolProcedureGroupValue,
	     SymbolAggregateValue,
	     SymbolUntypedValue,
	     SymbolPolyTypeValue,
		 SymbolLabelValue:
		return {}, false
	}
	return {}, false
}

construct_symbol_layout :: proc(
	ast_context: ^AstContext,
	symbol: Symbol,
	allocator := context.temp_allocator,
) -> string {
	#partial switch symbol.type {
	case .Function, .Package, .Keyword, .EnumMember, .Unresolved, .Type_Function:
		return ""
	}
	#partial switch v in symbol.value {
	case SymbolProcedureValue:
		if symbol.type != .Variable && symbol.type != .Field {
			return ""
		}
	case SymbolUntypedValue, SymbolProcedureGroupValue, SymbolAggregateValue, SymbolPackageValue:
		return ""
	}

	is_type := symbol.type != .Variable && symbol.type != .Field && symbol.type != .Constant

	if v, is_struct := symbol.value.(SymbolStructValue); is_struct && is_type && symbol.pointers == 0 {
		fields := make([dynamic]Field_Layout, context.temp_allocator)
		layout, ok := struct_layout(ast_context, v, 0, &fields)
		if !ok {
			return ""
		}
		padding := struct_padding(layout, fields[:], .Is_Raw_Union in v.tags)
		if padding > 0 {
			return fmt.aprintf(
				"size=%v, align=%v, padding=%v",
				layout.size,
				layout.align,
				padding,
				allocator = allocator,
			)
		}
		return fmt.aprintf("size=%v, align=%v", layout.size, layout.align, allocator = allocator)
	}

	layout, ok := symbol_layout(ast_context, symbol)
	if !ok {
		return ""
	}
	return fmt.aprintf("size=%v, align=%v", layout.size, layout.align, allocator = allocator)
}

construct_field_layout :: proc(
	ast_context: ^AstContext,
	parent: SymbolStructValue,
	field_index: int,
	allocator := context.temp_allocator,
) -> string {
	if field_index < 0 || field_index >= len(parent.names) {
		return ""
	}

	if field_index < len(parent.from_usings) && parent.from_usings[field_index] != -1 {
		layout, ok := type_expr_layout(ast_context, parent.types[field_index])
		if !ok {
			return ""
		}
		return fmt.aprintf("size=%v, align=%v", layout.size, layout.align, allocator = allocator)
	}

	comments, ok := struct_field_layout_comments(ast_context, parent, allocator)
	if !ok {
		return ""
	}
	return comments[field_index] or_else ""
}

struct_field_layout_comments :: proc(
	ast_context: ^AstContext,
	v: SymbolStructValue,
	allocator := context.temp_allocator,
) -> (
	comments: map[int]string,
	ok: bool,
) {
	fields := make([dynamic]Field_Layout, context.temp_allocator)
	layout := struct_layout(ast_context, v, 0, &fields) or_return
	is_raw_union := .Is_Raw_Union in v.tags

	comments = make(map[int]string, allocator)
	field := 0
	for name, i in v.names {
		if i < len(v.from_usings) && v.from_usings[i] != -1 {
			continue
		}
		if field >= len(fields) || fields[field].name != name {
			return comments, false
		}
		f := fields[field]
		field += 1

		padding: i64 = 0
		if !is_raw_union {
			next := layout.size
			if field < len(fields) {
				next = fields[field].offset
			}
			padding = next - (f.offset + f.layout.size)
		}

		if padding > 0 {
			comments[i] = fmt.aprintf(
				"size=%v, offset=%v (+%v padding)",
				f.layout.size,
				f.offset,
				padding,
				allocator = allocator,
			)
		} else {
			comments[i] = fmt.aprintf("size=%v, offset=%v", f.layout.size, f.offset, allocator = allocator)
		}
	}
	return comments, true
}

@(private = "file")
struct_padding :: proc(layout: Type_Layout, fields: []Field_Layout, is_raw_union: bool) -> i64 {
	padding: i64 = 0
	end: i64 = 0
	for f in fields {
		if !is_raw_union && f.offset > end {
			padding += f.offset - end
		}
		end = max(end, f.offset + f.layout.size)
	}
	if layout.size > end {
		padding += layout.size - end
	}
	return padding
}

append_first_line_comment :: proc(text, comment: string, allocator := context.temp_allocator) -> string {
	if newline := strings.index_byte(text, '\n'); newline >= 0 {
		return strings.concatenate({text[:newline], " // ", comment, text[newline:]}, allocator)
	}
	return strings.concatenate({text, " // ", comment}, allocator)
}

LAYOUT_COMMENT_MARKER :: '\x01'

align_layout_comments :: proc(text: string, allocator := context.temp_allocator) -> string {
	column := 0
	for line in strings.split_lines(text, context.temp_allocator) {
		if i := strings.index_byte(line, u8(LAYOUT_COMMENT_MARKER)); i >= 0 {
			column = max(column, i)
		}
	}

	sb := strings.builder_make(allocator)
	lines := strings.split_lines(text, context.temp_allocator)
	for line, n in lines {
		if i := strings.index_byte(line, u8(LAYOUT_COMMENT_MARKER)); i >= 0 {
			strings.write_string(&sb, line[:i])
			for _ in i ..= column {
				strings.write_byte(&sb, ' ')
			}
			strings.write_string(&sb, "// ")
			strings.write_string(&sb, line[i + 1:])
		} else {
			strings.write_string(&sb, line)
		}
		if n < len(lines) - 1 {
			strings.write_byte(&sb, '\n')
		}
	}
	return strings.to_string(sb)
}
