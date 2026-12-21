#+feature dynamic-literals
package server

import "core:fmt"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:strconv"

import "src:common"

When_BitSet :: struct {
	keys:      []string,
	universe:  []string,
	enum_type: ^ast.Enum_Type,
}

@(private = "file")
when_bitset_make :: proc(
	keys: []string = nil,
	universe: []string = nil,
	enum_type: ^ast.Enum_Type = nil,
) -> ^When_BitSet {
	value := new(When_BitSet, context.temp_allocator)
	value.keys = keys
	value.universe = universe
	value.enum_type = enum_type
	return value
}

When_Enum_Member :: struct {
	name:      string,
	value:     i64,
	has_value: bool,
}

When_Enum_Def :: struct {
	enum_type: ^ast.Enum_Type,
}

When_BitSet_Def :: struct {
	bit_set_type: ^ast.Bit_Set_Type,
}

When_Expr :: union {
	int, //Integers types
	bool, //Boolean types
	string, //Enum types - those are the hardcoded options from i.e. ODIN_OS
	^ast.Expr,
	^When_BitSet,
	When_Enum_Member,
	When_Enum_Def,
	When_BitSet_Def,
}

//Because we use configuration with os names that match the files instead of the enum, i.e. my_file_windows.odin, we have to convert back and fourth.
@(private = "file")
convert_os_string: map[string]string = {
	"windows"      = "Windows",
	"darwin"       = "Darwin",
	"linux"        = "Linux",
	"freebsd"      = "FreeBSD",
	"wasi"         = "WASI",
	"js"           = "JS",
	"freestanding" = "Freestanding",
	"openbsd"      = "OpenBSD",
	"netbsd"       = "NetBSD",
	"orca"         = "Orca",
	"uefi"         = "UEFI",
}

// Profile defines seed for when-condition evaluation.
make_when_expr_map :: proc(defines := common.config.profile.defines) -> map[string]When_Expr {
	when_expr_map := make(map[string]When_Expr, context.temp_allocator)

	for key, value in defines {
		resolved := resolve_when_ident(when_expr_map, value) or_continue
		if b, is_bool := resolved.(bool); is_bool && !b {
			if _, is_bool_text := strconv.parse_bool(value); !is_bool_text {
				resolved = value
			}
		}
		when_expr_map[key] = resolved
	}

	return when_expr_map
}

/*
Static fold of package-level constants into the when map.
Scalar constants (bool/int/string), enum members, bit_set constants and
enum/bit_set type definitions are registered. Profile defines win over
package names.
*/
register_when_const :: proc(when_expr_map: ^map[string]When_Expr, name: string, value: ^ast.Expr) {
	if name == "" || value == nil {
		return
	}
	if name in when_expr_map^ {
		return
	}

	if register_when_type_def(when_expr_map, name, value, 0) {
		return
	}

	resolved, ok := resolve_when_expr(when_expr_map^, value)
	if !ok {
		return
	}

	#partial switch v in resolved {
	case bool:
		when_expr_map^[name] = v
	case int:
		when_expr_map^[name] = v
	case string:
		when_expr_map^[name] = v
	case When_Enum_Member:
		when_expr_map^[name] = v
	case ^When_BitSet:
		when_expr_map^[name] = v
	}
}

@(private = "file")
register_when_type_def :: proc(
	when_expr_map: ^map[string]When_Expr,
	name: string,
	value: ^ast.Expr,
	depth: int,
) -> bool {
	if value == nil || depth > 16 {
		return false
	}

	#partial switch v in value.derived {
	case ^ast.Enum_Type:
		when_expr_map^[name] = When_Enum_Def{enum_type = v}
		return true
	case ^ast.Bit_Set_Type:
		when_expr_map^[name] = When_BitSet_Def{bit_set_type = v}
		return true
	case ^ast.Distinct_Type:
		return register_when_type_def(when_expr_map, name, v.type, depth + 1)
	case ^ast.Paren_Expr:
		return register_when_type_def(when_expr_map, name, v.expr, depth + 1)
	case ^ast.Ident:
		if existing, ok := when_expr_map^[v.name]; ok {
			#partial switch def in existing {
			case When_Enum_Def:
				when_expr_map^[name] = def
				return true
			case When_BitSet_Def:
				when_expr_map^[name] = def
				return true
			}
		}
	}

	return false
}

// Register foldable consts from a value declaration (immutable only).
register_when_consts_from_value_decl :: proc(
	when_expr_map: ^map[string]When_Expr,
	file: ast.File,
	value_decl: ^ast.Value_Decl,
) {
	if value_decl == nil || value_decl.is_mutable {
		return
	}

	for name, i in value_decl.names {
		if len(value_decl.values) <= i {
			continue
		}
		name_str := get_ast_node_string(name, file.src)
		register_when_const(when_expr_map, name_str, value_decl.values[i])
	}
}

// Multi-pass fold of package globals (map order is unstable).
register_when_consts_from_globals :: proc(when_expr_map: ^map[string]When_Expr, globals: map[string]GlobalExpr) {
	// Enough passes for short const chains (A :: B, B :: !C).
	for _ in 0 ..< 8 {
		added := false
		for name, global in globals {
			if .Mutable in global.flags {
				continue
			}
			if global.value_expr == nil {
				continue
			}
			if name in when_expr_map^ {
				continue
			}
			before := len(when_expr_map)
			register_when_const(when_expr_map, name, global.value_expr)
			if len(when_expr_map) > before {
				added = true
			}
		}
		if !added {
			break
		}
	}
}

resolve_when_ident :: proc(when_expr_map: map[string]When_Expr, ident: string) -> (When_Expr, bool) {
	if value, ok := resolve_when_builtin_ident(ident); ok {
		return value, true
	}

	if ident in when_expr_map {
		value := when_expr_map[ident]
		// Fully resolve stored AST fragments (if any) so conditions see scalars.
		#partial switch v in value {
		case ^ast.Expr:
			return resolve_when_expr(when_expr_map, v)
		}
		return value, true
	}

	if v, ok := strconv.parse_int(ident); ok {
		return v, true
	} else if v, ok := strconv.parse_bool(ident); ok {
		return v, true
	}

	//If nothing is found we return it as false boolean
	return false, true
}

@(private = "file")
resolve_when_builtin_ident :: proc(ident: string) -> (When_Expr, bool) {
	switch ident {
	case "ODIN_OS":
		if common.config.profile.os != "" {
			os, ok := convert_os_string[common.config.profile.os]
			if ok {
				return os, true
			} else {
				return fmt.tprint(ODIN_OS), true
			}
		} else {
			return fmt.tprint(ODIN_OS), true
		}
	case "ODIN_ARCH":
		if common.config.profile.arch != "" {
			return common.config.profile.arch, true
		} else {
			return fmt.tprint(ODIN_ARCH), true
		}
	case "ODIN_SANITIZER_FLAGS":
		return when_bitset_make(), true
	case "ODIN_DEBUG", "ODIN_BEDROCK", "ODIN_TEST":
		return false, true
	}

	return {}, false
}

resolve_when_expr :: proc(
	when_expr_map: map[string]When_Expr,
	when_expr: When_Expr,
) -> (
	_when_expr: When_Expr,
	ok: bool,
) {
	return resolve_when_expr_with_locals(when_expr_map, nil, when_expr, 0)
}

@(private = "file")
resolve_when_expr_with_locals :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	when_expr: When_Expr,
	depth: int,
) -> (
	_when_expr: When_Expr,
	ok: bool,
) {
	if depth > 64 {
		return {}, false
	}

	switch expr in when_expr {
	case int:
		return expr, true
	case bool:
		return expr, true
	case string:
		return expr, true
	case ^When_BitSet:
		return expr, true
	case When_Enum_Member:
		return expr, true
	case When_Enum_Def, When_BitSet_Def:
		return expr, true
	case ^ast.Expr:
		#partial switch odin_expr in expr.derived {
		case ^ast.Paren_Expr:
			return resolve_when_expr_with_locals(when_expr_map, locals, odin_expr.expr, depth + 1)
		case ^ast.Ident:
			return resolve_when_ident_with_locals(when_expr_map, locals, odin_expr.name, depth + 1)
		case ^ast.Basic_Lit:
			return resolve_when_basic_lit(when_expr_map, odin_expr^)
		case ^ast.Implicit_Selector_Expr:
			return When_Enum_Member{name = odin_expr.field.name}, true
		case ^ast.Selector_Expr:
			return resolve_when_selector(when_expr_map, locals, odin_expr, depth + 1)
		case ^ast.Comp_Lit:
			return resolve_when_comp_lit(when_expr_map, locals, odin_expr, depth + 1)
		case ^ast.Type_Cast:
			x := resolve_when_expr_with_locals(when_expr_map, locals, odin_expr.expr, depth + 1) or_return
			if odin_expr.tok.kind == .Cast {
				if name, name_ok := when_cast_type_name(odin_expr.type); name_ok {
					if int_val, int_ok := when_value_as_int(x); int_ok {
						return when_apply_int_cast(name, int_val), true
					}
				}
			}
			return x, true
		case ^ast.Ternary_If_Expr:
			cond := resolve_when_expr_with_locals(when_expr_map, locals, odin_expr.cond, depth + 1) or_return
			b := cond.(bool) or_return
			if b {
				return resolve_when_expr_with_locals(when_expr_map, locals, odin_expr.x, depth + 1)
			}
			return resolve_when_expr_with_locals(when_expr_map, locals, odin_expr.y, depth + 1)
		case ^ast.Call_Expr:
			return resolve_when_call(when_expr_map, locals, odin_expr, depth + 1)
		case ^ast.Unary_Expr:
			x := resolve_when_expr_with_locals(when_expr_map, locals, odin_expr.expr, depth + 1) or_return
			return resolve_when_unary(when_expr_map, odin_expr.op.kind, x, depth + 1)
		case ^ast.Binary_Expr:
			return resolve_when_binary(when_expr_map, locals, odin_expr, depth + 1)
		}
	}

	return {}, false
}

@(private = "file")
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

@(private = "file")
resolve_when_basic_lit :: proc(when_expr_map: map[string]When_Expr, lit: ast.Basic_Lit) -> (When_Expr, bool) {
	if lit.tok.kind == .String {
		s, _, err := strconv.unquote_string(lit.tok.text, context.temp_allocator)
		return s, err == nil
	}
	if lit.tok.kind == .Rune {
		text := lit.tok.text
		if len(text) >= 3 {
			if r, _, _, err := strconv.unquote_char(text[1:len(text) - 1], '\''); err == nil {
				return int(r), true
			}
		}
	}
	if v, ok := strconv.parse_i64(remove_underscores(lit.tok.text)); ok {
		return int(v), true
	}
	if v, ok := strconv.parse_bool(lit.tok.text); ok {
		return v, true
	}
	return {}, false
}

@(private = "file")
resolve_when_ident_with_locals :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	ident: string,
	depth: int,
) -> (When_Expr, bool) {
	if locals != nil {
		if value, ok := locals[ident]; ok {
			return value, true
		}
	}
	if value, ok := resolve_when_builtin_ident(ident); ok {
		return value, true
	}

	if ident in when_expr_map {
		value := when_expr_map[ident]
		#partial switch v in value {
		case ^ast.Expr:
			return resolve_when_expr_with_locals(when_expr_map, locals, v, depth + 1)
		}
		return value, true
	}

	if v, ok := strconv.parse_int(ident); ok {
		return v, true
	} else if v, ok := strconv.parse_bool(ident); ok {
		return v, true
	}

	//If nothing is found we return it as false boolean
	return false, true
}

@(private = "file")
when_value_as_int :: proc(value: When_Expr) -> (i64, bool) {
	#partial switch v in value {
	case int:
		return i64(v), true
	case When_Enum_Member:
		if v.has_value {
			return v.value, true
		}
	}
	return 0, false
}

@(private = "file")
resolve_when_selector :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	selector: ^ast.Selector_Expr,
	depth: int,
) -> (result: When_Expr, ok: bool) {
	if selector.field == nil {
		return {}, false
	}
	base := resolve_when_expr_with_locals(when_expr_map, locals, selector.expr, depth + 1) or_return
	#partial switch v in base {
	case When_Enum_Def:
		return when_enum_member_lookup(when_expr_map, v.enum_type, selector.field.name, depth + 1)
	}
	return {}, false
}

@(private = "file")
when_enum_field_parts :: proc(field: ^ast.Expr) -> (name: string, value: ^ast.Expr, ok: bool) {
	if field == nil {
		return "", nil, false
	}
	#partial switch v in field.derived {
	case ^ast.Ident:
		return v.name, nil, true
	case ^ast.Field_Value:
		if ident, is_ident := v.field.derived.(^ast.Ident); is_ident {
			return ident.name, v.value, true
		}
		if binary, is_binary := v.field.derived.(^ast.Binary_Expr); is_binary {
			if ident, is_ident := binary.left.derived.(^ast.Ident); is_ident {
				return ident.name, binary.right, true
			}
		}
	}
	return "", nil, false
}

@(private = "file")
when_eval_enum_members :: proc(
	when_expr_map: map[string]When_Expr,
	enum_type: ^ast.Enum_Type,
	depth: int,
) -> (
	names: []string,
	values: []i64,
	ok: bool,
) {
	if enum_type == nil || depth > 64 {
		return {}, {}, false
	}

	names_dyn := make([dynamic]string, context.temp_allocator)
	values_dyn := make([dynamic]i64, context.temp_allocator)
	locals := make(map[string]When_Expr, context.temp_allocator)
	current: i64 = -1

	for field in enum_type.fields {
		name, value_expr, valid := when_enum_field_parts(field)
		if !valid {
			return {}, {}, false
		}
		if value_expr != nil {
			value := resolve_when_expr_with_locals(when_expr_map, &locals, value_expr, depth + 1) or_return
			current = when_value_as_int(value) or_return
		} else {
			current += 1
		}
		append(&names_dyn, name)
		append(&values_dyn, current)
		locals[name] = When_Enum_Member{name = name, value = current, has_value = true}
	}

	return names_dyn[:], values_dyn[:], true
}

@(private = "file")
when_enum_member_lookup :: proc(
	when_expr_map: map[string]When_Expr,
	enum_type: ^ast.Enum_Type,
	member: string,
	depth: int,
) -> (result: When_Expr, ok: bool) {
	names, values := when_eval_enum_members(when_expr_map, enum_type, depth) or_return
	for name, i in names {
		if name == member {
			return When_Enum_Member{name = name, value = values[i], has_value = true}, true
		}
	}
	return {}, false
}

@(private = "file")
when_enum_member_value :: proc(
	when_expr_map: map[string]When_Expr,
	enum_type: ^ast.Enum_Type,
	member: string,
	depth: int,
) -> (value: i64, ok: bool) {
	names, values := when_eval_enum_members(when_expr_map, enum_type, depth) or_return
	for name, i in names {
		if name == member {
			return values[i], true
		}
	}
	return 0, false
}

@(private = "file")
when_resolve_bitset_elem :: proc(
	when_expr_map: map[string]When_Expr,
	type_expr: ^ast.Expr,
	depth: int,
) -> (elem: ^ast.Expr, ok: bool) {
	if type_expr == nil || depth > 64 {
		return nil, false
	}
	#partial switch v in type_expr.derived {
	case ^ast.Bit_Set_Type:
		return v.elem, true
	case ^ast.Distinct_Type:
		return when_resolve_bitset_elem(when_expr_map, v.type, depth + 1)
	case ^ast.Paren_Expr:
		return when_resolve_bitset_elem(when_expr_map, v.expr, depth + 1)
	case ^ast.Ident:
		if existing, found := when_expr_map[v.name]; found {
			#partial switch def in existing {
			case When_BitSet_Def:
				return when_resolve_bitset_elem(when_expr_map, def.bit_set_type, depth + 1)
			}
		}
	}
	return nil, false
}

@(private = "file")
when_resolve_enum_type :: proc(
	when_expr_map: map[string]When_Expr,
	elem_expr: ^ast.Expr,
	depth: int,
) -> (enum_type: ^ast.Enum_Type, ok: bool) {
	if elem_expr == nil || depth > 64 {
		return nil, false
	}
	#partial switch v in elem_expr.derived {
	case ^ast.Enum_Type:
		return v, true
	case ^ast.Distinct_Type:
		return when_resolve_enum_type(when_expr_map, v.type, depth + 1)
	case ^ast.Paren_Expr:
		return when_resolve_enum_type(when_expr_map, v.expr, depth + 1)
	case ^ast.Ident:
		if existing, found := when_expr_map[v.name]; found {
			#partial switch def in existing {
			case When_Enum_Def:
				return def.enum_type, true
			}
		}
	}
	return nil, false
}

@(private = "file")
when_bitset_enum_type :: proc(
	when_expr_map: map[string]When_Expr,
	type_expr: ^ast.Expr,
	depth: int,
) -> (enum_type: ^ast.Enum_Type, ok: bool) {
	elem := when_resolve_bitset_elem(when_expr_map, type_expr, depth) or_return
	return when_resolve_enum_type(when_expr_map, elem, depth + 1)
}

@(private = "file")
when_int_key :: proc(value: i64) -> string {
	return fmt.tprintf("n:%d", value)
}

@(private = "file")
when_name_key :: proc(name: string) -> string {
	return fmt.tprintf("m:%s", name)
}

@(private = "file")
when_slice_contains :: proc(values: []string, value: string) -> bool {
	for v in values {
		if v == value {
			return true
		}
	}
	return false
}

@(private = "file")
when_bitset_add_key :: proc(keys: ^[dynamic]string, key: string) {
	if !when_slice_contains(keys^[:], key) {
		append(keys, key)
	}
}

@(private = "file")
when_bitset_range_universe :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	type_expr: ^ast.Expr,
	depth: int,
) -> (keys: []string, ok: bool) {
	elem := when_resolve_bitset_elem(when_expr_map, type_expr, depth) or_return
	range_expr, is_range := elem.derived.(^ast.Binary_Expr)
	if !is_range {
		return nil, false
	}
	#partial switch range_expr.op.kind {
	case .Range_Half, .Range_Full, .Ellipsis:
	case:
		return nil, false
	}
	lo_val := resolve_when_expr_with_locals(when_expr_map, locals, range_expr.left, depth + 1) or_return
	hi_val := resolve_when_expr_with_locals(when_expr_map, locals, range_expr.right, depth + 1) or_return
	lo := when_value_as_int(lo_val) or_return
	hi := when_value_as_int(hi_val) or_return
	if range_expr.op.kind == .Range_Half {
		hi -= 1
	}
	if hi < lo {
		return {}, true
	}
	count := hi - lo + 1
	if count > 4096 {
		return nil, false
	}
	result := make([dynamic]string, 0, int(count), context.temp_allocator)
	for value := lo; value <= hi; value += 1 {
		append(&result, when_int_key(value))
	}
	return result[:], true
}

@(private = "file")
when_bitset_universe_for_enum :: proc(
	when_expr_map: map[string]When_Expr,
	enum_type: ^ast.Enum_Type,
	depth: int,
) -> (keys: []string, ok: bool) {
	_, values := when_eval_enum_members(when_expr_map, enum_type, depth) or_return
	result := make([dynamic]string, 0, len(values), context.temp_allocator)
	for value in values {
		when_bitset_add_key(&result, when_int_key(value))
	}
	return result[:], true
}

@(private = "file")
when_bitset_element_key :: proc(
	when_expr_map: map[string]When_Expr,
	value: When_Expr,
	enum_type: ^ast.Enum_Type,
	depth: int,
) -> (key: string, ok: bool) {
	#partial switch v in value {
	case int:
		return when_int_key(i64(v)), true
	case When_Enum_Member:
		if enum_type != nil {
			if member_value, found := when_enum_member_value(when_expr_map, enum_type, v.name, depth + 1); found {
				return when_int_key(member_value), true
			}
		}
		if v.has_value {
			return when_int_key(v.value), true
		}
		return when_name_key(v.name), true
	case string:
		return when_name_key(v), true
	}
	return "", false
}

@(private = "file")
resolve_when_comp_lit :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	comp_lit: ^ast.Comp_Lit,
	depth: int,
) -> (result: When_Expr, ok: bool) {
	enum_type: ^ast.Enum_Type
	universe: []string
	has_type := comp_lit.type != nil

	if has_type {
		if et, et_ok := when_bitset_enum_type(when_expr_map, comp_lit.type, depth + 1); et_ok {
			enum_type = et
			if u, u_ok := when_bitset_universe_for_enum(when_expr_map, et, depth + 1); u_ok {
				universe = u
			}
		} else if u, u_ok := when_bitset_range_universe(when_expr_map, locals, comp_lit.type, depth + 1); u_ok {
			universe = u
		}
	}

	if len(comp_lit.elems) == 0 && !has_type {
		return when_bitset_make(), true
	}

	keys := make([dynamic]string, context.temp_allocator)
	for elem in comp_lit.elems {
		if _, is_field_value := elem.derived.(^ast.Field_Value); is_field_value {
			// `field = value` is not valid in a bit_set literal.
			return {}, false
		}
		if range_expr, is_range := elem.derived.(^ast.Binary_Expr); is_range {
			is_range_op := false
			hi_adjust: i64 = 0
			#partial switch range_expr.op.kind {
			case .Range_Half:
				is_range_op = true
				hi_adjust = -1
			case .Range_Full, .Ellipsis:
				is_range_op = true
			}
			if is_range_op {
				lo_val := resolve_when_expr_with_locals(when_expr_map, locals, range_expr.left, depth + 1) or_return
				hi_val := resolve_when_expr_with_locals(when_expr_map, locals, range_expr.right, depth + 1) or_return
				lo := when_value_as_int(lo_val) or_return
				hi := (when_value_as_int(hi_val) or_return) + hi_adjust
				if hi < lo || hi - lo > 4096 {
					return {}, false
				}
				for value := lo; value <= hi; value += 1 {
					when_bitset_add_key(&keys, when_int_key(value))
				}
				continue
			}
		}

		if implicit, is_implicit := elem.derived.(^ast.Implicit_Selector_Expr); is_implicit {
			if enum_type != nil {
				if member_value, found := when_enum_member_value(when_expr_map, enum_type, implicit.field.name, depth + 1); found {
					when_bitset_add_key(&keys, when_int_key(member_value))
					continue
				}
			}
			when_bitset_add_key(&keys, when_name_key(implicit.field.name))
			continue
		}

		value := resolve_when_expr_with_locals(when_expr_map, locals, elem, depth + 1) or_return
		#partial switch v in value {
		case int:
			when_bitset_add_key(&keys, when_int_key(i64(v)))
		case When_Enum_Member:
			if enum_type != nil {
				if member_value, found := when_enum_member_value(when_expr_map, enum_type, v.name, depth + 1); found {
					when_bitset_add_key(&keys, when_int_key(member_value))
					continue
				}
			}
			if v.has_value {
				when_bitset_add_key(&keys, when_int_key(v.value))
			} else {
				when_bitset_add_key(&keys, when_name_key(v.name))
			}
		case:
			return {}, false
		}
	}

	return when_bitset_make(keys[:], universe, enum_type), true
}

@(private = "file")
when_bitset_union :: proc(a, b: []string) -> []string {
	result := make([dynamic]string, 0, len(a) + len(b), context.temp_allocator)
	for k in a {
		when_bitset_add_key(&result, k)
	}
	for k in b {
		when_bitset_add_key(&result, k)
	}
	return result[:]
}

@(private = "file")
when_bitset_difference :: proc(a, b: []string) -> []string {
	result := make([dynamic]string, 0, len(a), context.temp_allocator)
	for k in a {
		if !when_slice_contains(b, k) {
			when_bitset_add_key(&result, k)
		}
	}
	return result[:]
}

@(private = "file")
when_bitset_intersection :: proc(a, b: []string) -> []string {
	result := make([dynamic]string, 0, min(len(a), len(b)), context.temp_allocator)
	for k in a {
		if when_slice_contains(b, k) {
			when_bitset_add_key(&result, k)
		}
	}
	return result[:]
}

@(private = "file")
when_bitset_xor :: proc(a, b: []string) -> []string {
	result := make([dynamic]string, 0, len(a) + len(b), context.temp_allocator)
	for k in a {
		if !when_slice_contains(b, k) {
			when_bitset_add_key(&result, k)
		}
	}
	for k in b {
		if !when_slice_contains(a, k) {
			when_bitset_add_key(&result, k)
		}
	}
	return result[:]
}

@(private = "file")
when_bitset_subset :: proc(a, b: []string) -> bool {
	for k in a {
		if !when_slice_contains(b, k) {
			return false
		}
	}
	return true
}

@(private = "file")
when_bitset_equal :: proc(a, b: []string) -> bool {
	return len(a) == len(b) && when_bitset_subset(a, b)
}

@(private = "file")
when_bitset_type_of :: proc(a, b: ^When_BitSet) -> (universe: []string, enum_type: ^ast.Enum_Type) {
	universe = a.universe
	if len(universe) == 0 {
		universe = b.universe
	}
	enum_type = a.enum_type
	if enum_type == nil {
		enum_type = b.enum_type
	}
	return
}

@(private = "file")
resolve_when_unary :: proc(
	when_expr_map: map[string]When_Expr,
	op: tokenizer.Token_Kind,
	x: When_Expr,
	depth: int,
) -> (result: When_Expr, ok: bool) {
	#partial switch op {
	case .Not:
		b := x.(bool) or_return
		return !b, true
	case .Add:
		v := when_value_as_int(x) or_return
		return int(v), true
	case .Sub:
		v := when_value_as_int(x) or_return
		return int(-v), true
	case .Xor:
		if bs, is_bitset := x.(^When_BitSet); is_bitset {
			universe := bs.universe
			if len(universe) == 0 && bs.enum_type != nil {
				if u, u_ok := when_bitset_universe_for_enum(when_expr_map, bs.enum_type, depth + 1); u_ok {
					universe = u
				}
			}
			if len(universe) == 0 {
				return {}, false
			}
			keys := make([dynamic]string, 0, len(universe), context.temp_allocator)
			for key in universe {
				if !when_slice_contains(bs.keys, key) {
					append(&keys, key)
				}
			}
			return when_bitset_make(keys[:], universe, bs.enum_type), true
		}
		v := when_value_as_int(x) or_return
		return int(~v), true
	}
	return {}, false
}

@(private = "file")
when_int_binary :: proc(op: tokenizer.Token_Kind, x, y: i64) -> (When_Expr, bool) {
	#partial switch op {
	case .Add:
		return int(x + y), true
	case .Sub:
		return int(x - y), true
	case .Mul:
		return int(x * y), true
	case .Quo:
		if y == 0 {
			return {}, false
		}
		return int(x / y), true
	case .Mod:
		if y == 0 {
			return {}, false
		}
		return int(x % y), true
	case .Shl:
		if y < 0 || y >= 64 {
			return {}, false
		}
		return int(x << u64(y)), true
	case .Shr:
		if y < 0 || y >= 64 {
			return {}, false
		}
		return int(x >> u64(y)), true
	case .And:
		return int(x & y), true
	case .Or:
		return int(x | y), true
	case .Xor:
		return int(x ~ y), true
	case .And_Not:
		return int(x &~ y), true
	case .Cmp_Eq:
		return x == y, true
	case .Not_Eq:
		return x != y, true
	case .Lt:
		return x < y, true
	case .Lt_Eq:
		return x <= y, true
	case .Gt:
		return x > y, true
	case .Gt_Eq:
		return x >= y, true
	}
	return {}, false
}

@(private = "file")
resolve_when_binary :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	binary: ^ast.Binary_Expr,
	depth: int,
) -> (result: When_Expr, ok: bool) {
	lhs := resolve_when_expr_with_locals(when_expr_map, locals, binary.left, depth + 1) or_return
	rhs := resolve_when_expr_with_locals(when_expr_map, locals, binary.right, depth + 1) or_return
	op := binary.op.kind

	if op == .In || op == .Not_In {
		rhs_bitset, is_bitset := rhs.(^When_BitSet)
		if !is_bitset {
			return {}, false
		}
		key, key_ok := when_bitset_element_key(when_expr_map, lhs, rhs_bitset.enum_type, depth + 1)
		if !key_ok {
			return {}, false
		}
		contained := when_slice_contains(rhs_bitset.keys, key)
		if op == .Not_In {
			return !contained, true
		}
		return contained, true
	}

	lhs_bitset, lhs_is_bitset := lhs.(^When_BitSet)
	rhs_bitset, rhs_is_bitset := rhs.(^When_BitSet)
	if lhs_is_bitset && rhs_is_bitset {
		universe, enum_type := when_bitset_type_of(lhs_bitset, rhs_bitset)
		#partial switch op {
		case .Cmp_Eq:
			return when_bitset_equal(lhs_bitset.keys, rhs_bitset.keys), true
		case .Not_Eq:
			return !when_bitset_equal(lhs_bitset.keys, rhs_bitset.keys), true
		case .Lt, .Lt_Eq:
			subset := when_bitset_subset(lhs_bitset.keys, rhs_bitset.keys)
			if op == .Lt {
				subset = subset && !when_bitset_equal(lhs_bitset.keys, rhs_bitset.keys)
			}
			return subset, true
		case .Gt, .Gt_Eq:
			superset := when_bitset_subset(rhs_bitset.keys, lhs_bitset.keys)
			if op == .Gt {
				superset = superset && !when_bitset_equal(lhs_bitset.keys, rhs_bitset.keys)
			}
			return superset, true
		case .Add, .Or:
			return when_bitset_make(when_bitset_union(lhs_bitset.keys, rhs_bitset.keys), universe, enum_type), true
		case .Sub, .And_Not:
			return when_bitset_make(when_bitset_difference(lhs_bitset.keys, rhs_bitset.keys), universe, enum_type), true
		case .And:
			return when_bitset_make(when_bitset_intersection(lhs_bitset.keys, rhs_bitset.keys), universe, enum_type), true
		case .Xor:
			return when_bitset_make(when_bitset_xor(lhs_bitset.keys, rhs_bitset.keys), universe, enum_type), true
		}
		return {}, false
	}

	lhs_member, lhs_is_member := lhs.(When_Enum_Member)
	rhs_member, rhs_is_member := rhs.(When_Enum_Member)
	if lhs_is_member || rhs_is_member {
		#partial switch op {
		case .Cmp_Eq, .Not_Eq:
			if lhs_is_member && rhs_is_member {
				equal: bool
				if lhs_member.has_value && rhs_member.has_value {
					equal = lhs_member.value == rhs_member.value
				} else {
					equal = lhs_member.name == rhs_member.name
				}
				return op == .Cmp_Eq ? equal : !equal, true
			}
			if lhs_is_member {
				if rhs_string, is_string := rhs.(string); is_string {
					equal := lhs_member.name == rhs_string
					return op == .Cmp_Eq ? equal : !equal, true
				}
			}
			if rhs_is_member {
				if lhs_string, is_string := lhs.(string); is_string {
					equal := lhs_string == rhs_member.name
					return op == .Cmp_Eq ? equal : !equal, true
				}
			}
		}
		x, x_ok := when_value_as_int(lhs)
		y, y_ok := when_value_as_int(rhs)
		if x_ok && y_ok {
			return when_int_binary(op, x, y)
		}
		return {}, false
	}

	lhs_string, lhs_is_string := lhs.(string)
	rhs_string, rhs_is_string := rhs.(string)
	if lhs_is_string && rhs_is_string {
		#partial switch op {
		case .Cmp_Eq:
			return lhs_string == rhs_string, true
		case .Not_Eq:
			return lhs_string != rhs_string, true
		}
		return {}, false
	}

	lhs_bool, lhs_is_bool := lhs.(bool)
	rhs_bool, rhs_is_bool := rhs.(bool)
	if lhs_is_bool && rhs_is_bool {
		#partial switch op {
		case .Cmp_And:
			return lhs_bool && rhs_bool, true
		case .Cmp_Or:
			return lhs_bool || rhs_bool, true
		case .Cmp_Eq:
			return lhs_bool == rhs_bool, true
		case .Not_Eq:
			return lhs_bool != rhs_bool, true
		}
		return {}, false
	}

	x, x_ok := when_value_as_int(lhs)
	y, y_ok := when_value_as_int(rhs)
	if x_ok && y_ok {
		return when_int_binary(op, x, y)
	}

	return {}, false
}

@(private = "file")
when_is_numeric_type_name :: proc(name: string) -> bool {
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
when_cast_type_name :: proc(type_expr: ^ast.Expr) -> (string, bool) {
	if type_expr == nil {
		return "", false
	}
	#partial switch v in type_expr.derived {
	case ^ast.Ident:
		if when_is_numeric_type_name(v.name) {
			return v.name, true
		}
	case ^ast.Selector_Expr:
		if v.field != nil && when_is_numeric_type_name(v.field.name) {
			return v.field.name, true
		}
	case ^ast.Paren_Expr:
		return when_cast_type_name(v.expr)
	}
	return "", false
}

@(private = "file")
when_apply_int_cast :: proc(name: string, value: i64) -> int {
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
		return int(i64(x))
	}
	return int(value)
}

@(private = "file")
when_eval_len :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	arg: ^ast.Expr,
	depth: int,
) -> (result: When_Expr, ok: bool) {
	if arg == nil {
		return {}, false
	}
	#partial switch v in arg.derived {
	case ^ast.Array_Type:
		if v.len != nil {
			return resolve_when_expr_with_locals(when_expr_map, locals, v.len, depth + 1)
		}
	case ^ast.Comp_Lit:
		return int(len(v.elems)), true
	case ^ast.Basic_Lit:
		if v.tok.kind == .String {
			s, _, err := strconv.unquote_string(v.tok.text, context.temp_allocator)
			if err == nil {
				return int(len(s)), true
			}
		}
	case ^ast.Enum_Type:
		return int(len(v.fields)), true
	case ^ast.Ident:
		if existing, found := when_expr_map[v.name]; found {
			#partial switch def in existing {
			case When_Enum_Def:
				return int(len(def.enum_type.fields)), true
			}
		}
	}
	value := resolve_when_expr_with_locals(when_expr_map, locals, arg, depth + 1) or_return
	#partial switch v in value {
	case string:
		return int(len(v)), true
	case ^When_BitSet:
		return int(len(v.keys)), true
	}
	return {}, false
}

@(private = "file")
when_eval_type_layout :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	expr: ^ast.Expr,
	depth: int,
) -> (
	size: i64,
	align: i64,
	ok: bool,
) {
	if expr == nil || depth > 64 {
		return 0, 0, false
	}
	#partial switch v in expr.derived {
	case ^ast.Paren_Expr:
		return when_eval_type_layout(when_expr_map, locals, v.expr, depth + 1)
	case ^ast.Tag_Expr:
		return when_eval_type_layout(when_expr_map, locals, v.expr, depth + 1)
	case ^ast.Helper_Type:
		return when_eval_type_layout(when_expr_map, locals, v.type, depth + 1)
	case ^ast.Ident:
		layout, found := const_basic_type_layout(v.name)
		if found {
			return layout.size, layout.align, true
		}
	case ^ast.Pointer_Type, ^ast.Multi_Pointer_Type:
		ptr := const_target_pointer_size()
		return ptr, ptr, true
	case ^ast.Array_Type:
		if v.len != nil {
			len_val := resolve_when_expr_with_locals(when_expr_map, locals, v.len, depth + 1) or_return
			count := when_value_as_int(len_val) or_return
			elem_size, elem_align := when_eval_type_layout(when_expr_map, locals, v.elem, depth + 1) or_return
			if count <= 0 {
				return 0, elem_align, true
			}
			stride := const_align_forward(elem_size, elem_align)
			return stride * (count - 1) + elem_size, elem_align, true
		}
	case ^ast.Enum_Type:
		if v.base_type != nil {
			return when_eval_type_layout(when_expr_map, locals, v.base_type, depth + 1)
		}
		layout, found := const_basic_type_layout("int")
		if found {
			return layout.size, layout.align, true
		}
	}
	return 0, 0, false
}

@(private = "file")
when_count_ones :: proc(value: i64) -> int {
	x := u64(value)
	count := 0
	for x != 0 {
		x &= x - 1
		count += 1
	}
	return count
}

@(private = "file")
when_is_unsigned_type_ident :: proc(expr: ^ast.Expr) -> (bool, bool) {
	if expr == nil {
		return false, false
	}
	#partial switch v in expr.derived {
	case ^ast.Ident:
		switch v.name {
		case "u8", "u16", "u32", "u64", "u128", "uint", "uintptr", "usize", "byte",
		     "u16le", "u16be", "u32le", "u32be", "u64le", "u64be", "u128le", "u128be":
			return true, true
		case "int", "i8", "i16", "i32", "i64", "i128", "isize", "rune",
		     "i16le", "i16be", "i32le", "i32be", "i64le", "i64be", "i128le", "i128be":
			return false, true
		}
	}
	return false, false
}

@(private = "file")
resolve_when_call :: proc(
	when_expr_map: map[string]When_Expr,
	locals: ^map[string]When_Expr,
	call: ^ast.Call_Expr,
	depth: int,
) -> (result: When_Expr, ok: bool) {
	if callee, is_ident := call.expr.derived.(^ast.Ident); is_ident {
		switch callee.name {
		case "len":
			if len(call.args) == 1 {
				return when_eval_len(when_expr_map, locals, call.args[0], depth + 1)
			}
		case "size_of", "align_of":
			if len(call.args) == 1 {
				size, align := when_eval_type_layout(when_expr_map, locals, call.args[0], depth + 1) or_return
				if callee.name == "size_of" {
					return int(size), true
				}
				return int(align), true
			}
		case "card":
			if len(call.args) == 1 {
				value := resolve_when_expr_with_locals(when_expr_map, locals, call.args[0], depth + 1) or_return
				bitset := value.(^When_BitSet) or_return
				return int(len(bitset.keys)), true
			}
		case "abs":
			if len(call.args) == 1 {
				value := resolve_when_expr_with_locals(when_expr_map, locals, call.args[0], depth + 1) or_return
				x := when_value_as_int(value) or_return
				return int(x < 0 ? -x : x), true
			}
		case "min", "max":
			if len(call.args) > 0 {
				first := resolve_when_expr_with_locals(when_expr_map, locals, call.args[0], depth + 1) or_return
				result := when_value_as_int(first) or_return
				for i in 1 ..< len(call.args) {
					value := resolve_when_expr_with_locals(when_expr_map, locals, call.args[i], depth + 1) or_return
					next := when_value_as_int(value) or_return
					if callee.name == "min" {
						result = min(result, next)
					} else {
						result = max(result, next)
					}
				}
				return int(result), true
			}
		case "clamp":
			if len(call.args) == 3 {
				value := resolve_when_expr_with_locals(when_expr_map, locals, call.args[0], depth + 1) or_return
				lo := resolve_when_expr_with_locals(when_expr_map, locals, call.args[1], depth + 1) or_return
				hi := resolve_when_expr_with_locals(when_expr_map, locals, call.args[2], depth + 1) or_return
				v := when_value_as_int(value) or_return
				lo_i := when_value_as_int(lo) or_return
				hi_i := when_value_as_int(hi) or_return
				return int(min(max(v, lo_i), hi_i)), true
			}
		}

		if when_is_numeric_type_name(callee.name) && len(call.args) == 1 {
			value := resolve_when_expr_with_locals(when_expr_map, locals, call.args[0], depth + 1) or_return
			x := when_value_as_int(value) or_return
			return when_apply_int_cast(callee.name, x), true
		}
	}

	if selector, is_selector := call.expr.derived.(^ast.Selector_Expr); is_selector && selector.field != nil {
		switch selector.field.name {
		case "count_ones":
			if len(call.args) == 1 {
				value := resolve_when_expr_with_locals(when_expr_map, locals, call.args[0], depth + 1) or_return
				x := when_value_as_int(value) or_return
				return when_count_ones(x), true
			}
		case "type_is_unsigned":
			if len(call.args) == 1 {
				if is_unsigned, known := when_is_unsigned_type_ident(call.args[0]); known {
					return is_unsigned, true
				}
				return false, true
			}
		}
	}

	return {}, false
}

resolve_when_condition :: proc(condition: ^ast.Expr, when_expr_map: map[string]When_Expr) -> bool {
	if condition == nil {
		return false
	}

	if when_expr, ok := resolve_when_expr(when_expr_map, condition); ok {
		b, is_bool := when_expr.(bool)
		return is_bool && b
	}

	return false
}
