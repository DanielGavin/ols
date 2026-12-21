package server

import "core:strings"
import "core:odin/ast"
import "core:reflect"

import "src:common"
import "src:spall"

@(private = "file")
Poly_Param_Names :: map[string]struct {}

@(private = "file")
poly_node_name :: proc(node: ^ast.Node, poly_names: ^Poly_Param_Names) -> (string, bool) {
	if node == nil {
		return "", false
	}

	if poly, ok := node.derived.(^ast.Poly_Type); ok && poly.type != nil {
		return poly.type.name, true
	}

	if ident, ok := node.derived.(^ast.Ident); ok {
		if poly_names != nil && ident.name in poly_names^ {
			return ident.name, true
		}
	}

	return "", false
}

@(private = "file")
collect_poly_param_names :: proc(params: []^ast.Field, results: []^ast.Field) -> Poly_Param_Names {
	names := make(Poly_Param_Names, 8, context.temp_allocator)

	visit :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
		if node == nil {
			return nil
		}
		names := cast(^Poly_Param_Names)visitor.data
		if poly, ok := node.derived.(^ast.Poly_Type); ok && poly.type != nil {
			names^[poly.type.name] = {}
		}
		return visitor
	}

	add_fields :: proc(names: ^Poly_Param_Names, fields: []^ast.Field) {
		for field in fields {
			if field == nil {
				continue
			}
			for name in field.names {
				if poly, ok := name.derived.(^ast.Poly_Type); ok && poly.type != nil {
					names^[poly.type.name] = {}
				}
			}
			if field.type != nil {
				visitor := ast.Visitor {
					data  = names,
					visit = visit,
				}
				ast.walk(&visitor, field.type)
			}
		}
	}

	add_fields(&names, params)
	add_fields(&names, results)
	return names
}

@(private = "file")
expr_contains_poly_name :: proc(expr: ^ast.Expr, poly_names: ^Poly_Param_Names) -> bool {
	if expr == nil {
		return false
	}

	Data :: struct {
		found: bool,
		names: ^Poly_Param_Names,
	}

	visit :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
		if node == nil {
			return nil
		}
		data := cast(^Data)visitor.data
		if poly, ok := node.derived.(^ast.Poly_Type); ok {
			if poly.type != nil {
				data.found = true
				return nil
			}
		}
		if ident, ok := node.derived.(^ast.Ident); ok {
			if data.names != nil && ident.name in data.names^ {
				data.found = true
				return nil
			}
		}
		return visitor
	}

	data := Data {
		names = poly_names,
	}

	visitor := ast.Visitor {
		data  = &data,
		visit = visit,
	}
	ast.walk(&visitor, expr)
	return data.found
}

@(private = "file")
build_poly_source_expr :: proc(
	ast_context: ^AstContext,
	call_node: ^ast.Expr,
	call_symbol: Symbol,
	param_pointers: int,
) -> ^ast.Expr {
	expr: ^ast.Expr

	if call_symbol.type_expr != nil {
		expr, _, _ = unwrap_pointer_expr(call_symbol.type_expr)
	} else if _, ok := call_symbol.value.(SymbolUntypedValue); ok {
		expr = symbol_to_expr(call_symbol, call_node.pos.file)
	} else if is_compound_symbol_value(call_symbol.value) {
		expr = symbol_to_expr(call_symbol, call_node.pos.file)
	} else if .Anonymous in call_symbol.flags {
		expr = call_node
	} else if call_symbol.name != "" {
		expr = make_ident_ast(ast_context, call_node.pos, call_node.end, call_symbol.name)
	} else {
		expr = symbol_to_expr(call_symbol, call_node.pos.file)
	}

	if expr == nil {
		return nil
	}

	remaining := call_symbol.pointers - param_pointers
	if remaining > 0 {
		expr = wrap_pointer(expr, remaining)
	}
	return expr
}

resolve_poly :: proc(
	ast_context: ^AstContext,
	call_node: ^ast.Expr,
	call_symbol: Symbol,
	poly_node: ^ast.Expr,
	poly_map: ^map[string]^ast.Expr,
	poly_names: ^Poly_Param_Names,
) -> bool {
	if poly_node == nil || call_node == nil {
		return false
	}

	spall.trace(#procedure)

	specialization: ^ast.Expr
	type_ident: ^ast.Ident

	poly_node, param_pointers, _ := unwrap_pointer_expr(poly_node)

	#partial switch v in poly_node.derived {
	case ^ast.Typeid_Type:
		specialization = v.specialization
	case ^ast.Poly_Type:
		specialization = v.specialization
		type_ident = v.type
	case ^ast.Ident:
		if _, is_poly_name := poly_node_name(poly_node, poly_names); is_poly_name {
			type_ident = v
		} else {
			specialization = poly_node
		}
	case:
		specialization = poly_node
	}

	if specialization == nil {
		if type_ident != nil {
			if expr := build_poly_source_expr(ast_context, call_node, call_symbol, param_pointers); expr != nil {
				save_poly_map(type_ident, expr, poly_map)
			}
		}
		return true
	}

	specialization_map := make(map[string]^ast.Expr, 0, context.temp_allocator)
	if !resolve_poly_specialization(
		ast_context,
		call_node,
		call_symbol,
		specialization,
		&specialization_map,
		poly_names,
	) {
		return false
	}
	for k, v in specialization_map {
		poly_map[k] = v
	}

	if type_ident != nil {
		call_node_id := reflect.union_variant_typeid(call_node.derived)
		specialization_id := reflect.union_variant_typeid(specialization.derived)
		if ast_context.position_hint == .TypeDefinition && call_node_id == specialization_id {
			// TODO: Fix this so it doesn't need to be aware that we're in a type definition
			// if the specialization type matches the type of the parameter passed to the proc
			// we store that rather than the specialization so we can follow it correctly
			// for things like `textDocument/typeDefinition`
			save_poly_map(
				type_ident,
				make_ident_ast(ast_context, call_node.pos, call_node.end, call_symbol.name),
				poly_map,
			)
		} else if expr := build_poly_source_expr(ast_context, call_node, call_symbol, param_pointers); expr != nil {
			save_poly_map(type_ident, expr, poly_map)
		}
	}

	return true
}

is_compound_symbol_value :: proc(value: SymbolValue) -> bool {
	#partial switch v in value {
	case SymbolSliceValue,
	     SymbolFixedArrayValue,
	     SymbolDynamicArrayValue,
	     SymbolMapValue,
	     SymbolMultiPointerValue,
	     SymbolMatrixValue:
		return true
	}
	return false
}

resolve_poly_specialization :: proc(
	ast_context: ^AstContext,
	call_node: ^ast.Expr,
	call_symbol: Symbol,
	specialization: ^ast.Expr,
	poly_map: ^map[string]^ast.Expr,
	poly_names: ^Poly_Param_Names,
) -> bool {
	if call_node == nil || specialization == nil {
		return false
	}

	#partial switch p in specialization.derived {
	case ^ast.Matrix_Type:
		if call_matrix, ok := call_node.derived.(^ast.Matrix_Type); ok {
			found := false

			if expr_contains_poly_name(p.row_count, poly_names) {
				found |= resolve_poly_expression(
					ast_context,
					call_matrix.row_count,
					p.row_count,
					poly_map,
					poly_names,
				)
			}

			if expr_contains_poly_name(p.column_count, poly_names) {
				found |= resolve_poly_expression(
					ast_context,
					call_matrix.column_count,
					p.column_count,
					poly_map,
					poly_names,
				)
			}

			if expr_contains_poly_name(p.elem, poly_names) {
				found |= resolve_poly_expression(ast_context, call_matrix.elem, p.elem, poly_map, poly_names)
			}

			return found
		}
	case ^ast.Call_Expr:
		if struct_value, ok := call_symbol.value.(SymbolStructValue); ok {
			arg_index := 0
			found := false
			for arg in p.args {
				if poly_name, is_poly := poly_node_name(arg, poly_names); is_poly {
					if len(struct_value.args) <= arg_index {
						return false
					}

					if struct_value.args[arg_index] != nil {
						poly_map[poly_name] = struct_value.args[arg_index]
					}
					if poly_type, ok := arg.derived.(^ast.Poly_Type); ok && poly_type.specialization != nil {
						resolve_poly_expression(
							ast_context,
							struct_value.args[arg_index],
							poly_type.specialization,
							poly_map,
							poly_names,
						)
					}

					found |= true
				}
				arg_index += 1
			}

			return found
		}
	case ^ast.Dynamic_Array_Type:
		if call_array, ok := call_node.derived.(^ast.Dynamic_Array_Type); ok {
			if dynamic_array_is_soa(p^) != dynamic_array_is_soa(call_array^) {
				return false
			}

			// It's not enough for them to both be arrays, they also have to share soa attributes.
			if p.tag != nil && call_array.tag != nil {
				a, ok1 := p.tag.derived.(^ast.Basic_Directive)
				b, ok2 := call_array.tag.derived.(^ast.Basic_Directive)

				if ok1 && ok2 && (a.name == "soa" || b.name == "soa") && a.name != b.name {
					return false
				}
			}

			if expr_contains_poly_name(p.elem, poly_names) {
				return resolve_poly_expression(ast_context, call_array.elem, p.elem, poly_map, poly_names)
			}
		}
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		if call_array, ok := call_node.derived.(^ast.Fixed_Capacity_Dynamic_Array_Type); ok {
			found := false

			if expr_contains_poly_name(p.elem, poly_names) {
				found |= resolve_poly_expression(ast_context, call_array.elem, p.elem, poly_map, poly_names)
			}

			if p.capacity != nil && expr_contains_poly_name(p.capacity, poly_names) {
				found |= resolve_poly_expression(ast_context, call_array.capacity, p.capacity, poly_map, poly_names)
			}

			return found
		}
	case ^ast.Array_Type:
		if call_array, ok := call_node.derived.(^ast.Array_Type); ok {
			found := false

			if array_is_soa(p^) != array_is_soa(call_array^) {
				return false
			}

			// It's not enough for them to both be arrays, they also have to share soa attributes.
			if p.tag != nil && call_array.tag != nil {
				a, ok1 := p.tag.derived.(^ast.Basic_Directive)
				b, ok2 := call_array.tag.derived.(^ast.Basic_Directive)

				if ok1 && ok2 && (a.name == "soa" || b.name == "soa") && a.name != b.name {
					return false
				}
			}

			if expr_contains_poly_name(p.elem, poly_names) {
				found |= resolve_poly_expression(ast_context, call_array.elem, p.elem, poly_map, poly_names)
			}

			if p.len != nil && expr_contains_poly_name(p.len, poly_names) {
				found |= resolve_poly_expression(ast_context, call_array.len, p.len, poly_map, poly_names)
			}

			return found
		}
	case ^ast.Ellipsis:
		if call_array, ok := call_node.derived.(^ast.Array_Type); ok {
			if array_is_soa(call_array^) {
				return false
			}

			if expr_contains_poly_name(p.expr, poly_names) {
				return resolve_poly_expression(ast_context, call_array.elem, p.expr, poly_map, poly_names)
			}
		}
	case ^ast.Map_Type:
		if call_map, ok := call_node.derived.(^ast.Map_Type); ok {
			found := false
			if expr_contains_poly_name(p.key, poly_names) {
				found |= resolve_poly_expression(ast_context, call_map.key, p.key, poly_map, poly_names)
			}

			if expr_contains_poly_name(p.value, poly_names) {
				found |= resolve_poly_expression(ast_context, call_map.value, p.value, poly_map, poly_names)
			}
			return found
		}
	case ^ast.Multi_Pointer_Type:
		if call_pointer, ok := call_node.derived.(^ast.Multi_Pointer_Type); ok {
			if expr_contains_poly_name(p.elem, poly_names) {
				return resolve_poly_expression(ast_context, call_pointer.elem, p.elem, poly_map, poly_names)
			}
		}
	case ^ast.Pointer_Type:
		if call_pointer, ok := call_node.derived.(^ast.Pointer_Type); ok {
			if expr_contains_poly_name(p.elem, poly_names) {
				return resolve_poly_expression(ast_context, call_pointer.elem, p.elem, poly_map, poly_names)
			}
		} else if call_pointer, ok := call_node.derived.(^ast.Multi_Pointer_Type); ok {
			if expr_contains_poly_name(p.elem, poly_names) {
				return resolve_poly_expression(ast_context, call_pointer.elem, p.elem, poly_map, poly_names)
			}
		}
	case ^ast.Bit_Set_Type:
		if call_bit_set, ok := call_node.derived.(^ast.Bit_Set_Type); ok {
			found := false
			if expr_contains_poly_name(p.elem, poly_names) {
				found |= resolve_poly_expression(ast_context, call_bit_set.elem, p.elem, poly_map, poly_names)
			}
			if p.underlying != nil && expr_contains_poly_name(p.underlying, poly_names) {
				found |= resolve_poly_expression(
					ast_context,
					call_bit_set.underlying,
					p.underlying,
					poly_map,
					poly_names,
				)
			}
			return found
		}
	case ^ast.Comp_Lit:
		if comp_lit, ok := call_node.derived.(^ast.Comp_Lit); ok {
			if expr_contains_poly_name(p.type, poly_names) {
				return resolve_poly_expression(ast_context, comp_lit.type, p.type, poly_map, poly_names)
			}
		}
	case ^ast.Proc_Type:
		if call_proc, ok := call_node.derived.(^ast.Proc_Type); ok {
			found := false

			if p.params != nil && call_proc.params != nil {
				for param, i in p.params.list {
					if i >= len(call_proc.params.list) {
						break
					}
					if param.type != nil && expr_contains_poly_name(param.type, poly_names) {
						found |= resolve_poly_expression(
							ast_context,
							call_proc.params.list[i].type,
							param.type,
							poly_map,
							poly_names,
						)
					}
				}
			}

			if p.results != nil && call_proc.results != nil {
				for result, i in p.results.list {
					if i >= len(call_proc.results.list) {
						break
					}
					if result.type != nil && expr_contains_poly_name(result.type, poly_names) {
						found |= resolve_poly_expression(
							ast_context,
							call_proc.results.list[i].type,
							result.type,
							poly_map,
							poly_names,
						)
					}
				}
			}

			return found
		}
	case ^ast.Struct_Type:
		if call_struct, ok := call_node.derived.(^ast.Struct_Type); ok {
			if p.fields != nil && call_struct.fields != nil && len(p.fields.list) == len(call_struct.fields.list) {
				found := false
				for field, i in p.fields.list {
					if field.type == nil || call_struct.fields.list[i].type == nil {
						continue
					}
					if expr_contains_poly_name(field.type, poly_names) {
						found |= resolve_poly_expression(
							ast_context,
							call_struct.fields.list[i].type,
							field.type,
							poly_map,
							poly_names,
						)
					}
				}
				return found
			}
		}
	case ^ast.Union_Type:
		if call_union, ok := call_node.derived.(^ast.Union_Type); ok {
			if len(p.variants) == len(call_union.variants) {
				found := false
				for variant, i in p.variants {
					if expr_contains_poly_name(variant, poly_names) {
						found |= resolve_poly_expression(
							ast_context,
							call_union.variants[i],
							variant,
							poly_map,
							poly_names,
						)
					}
				}
				return found
			}
		}
	case ^ast.Ident:
		return true
	case:
		return false
	}

	return false
}

resolve_poly_expression :: proc(
	ast_context: ^AstContext,
	call_node: ^ast.Expr,
	poly_node: ^ast.Expr,
	poly_map: ^map[string]^ast.Expr,
	poly_names: ^Poly_Param_Names,
) -> bool {
	if poly_node == nil || call_node == nil {
		return false
	}

	if poly_type, ok := poly_node.derived.(^ast.Poly_Type); ok {
		if poly_type.specialization == nil {
			if poly_type.type != nil {
				poly_map[poly_type.type.name] = call_node
			}
			return true
		}
	} else if ident, ok := poly_node.derived.(^ast.Ident); ok {
		if poly_names != nil && ident.name in poly_names^ {
			save_poly_map(ident, call_node, poly_map)
			return true
		}
	}

	call_type, call_pointers, ok := unwrap_pointer_expr(call_node)
	if !ok {
		return false
	}

	call_symbol := Symbol{}
	if !internal_resolve_type_expression(ast_context, call_type, &call_symbol) {
		return false
	}
	call_symbol.pointers += call_pointers

	return resolve_poly(ast_context, call_type, call_symbol, poly_node, poly_map, poly_names)
}

is_generic_type_recursive :: proc(expr: ^ast.Expr, name: string) -> bool {
	Data :: struct {
		name:   string,
		exists: bool,
	}

	visit_function :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
		if node == nil {
			return nil
		}

		data := cast(^Data)visitor.data

		if ident, ok := node.derived.(^ast.Ident); ok {
			if ident.name == data.name {
				data.exists = true
				return nil
			}
		}

		return visitor
	}

	data := Data {
		name = name,
	}

	visitor := ast.Visitor {
		data  = &data,
		visit = visit_function,
	}

	ast.walk(&visitor, expr)

	return data.exists
}

save_poly_map :: proc(ident: ^ast.Ident, expr: ^ast.Expr, poly_map: ^map[string]^ast.Expr) {
	if ident == nil || expr == nil {
		return
	}
	poly_map[ident.name] = expr
}

get_poly_map :: proc(node: ^ast.Node, poly_map: ^map[string]^ast.Expr) -> (^ast.Expr, bool) {
	if node == nil {
		return {}, false
	}

	if ident, ok := node.derived.(^ast.Ident); ok {
		if v, ok := poly_map[ident.name]; ok && !is_generic_type_recursive(v, ident.name) {
			return v, ok
		}
	}
	if poly, ok := node.derived.(^ast.Poly_Type); ok && poly.type != nil {
		if v, ok := poly_map[poly.type.name]; ok && !is_generic_type_recursive(v, poly.type.name) {
			return v, ok
		}
	}

	return nil, false
}

find_and_replace_poly_type :: proc(expr: ^ast.Expr, poly_map: ^map[string]^ast.Expr) {
	visit_function :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
		if node == nil {
			return nil
		}

		poly_map := cast(^map[string]^ast.Expr)visitor.data

		#partial switch v in node.derived {
		case ^ast.Comp_Lit:
			if expr, ok := get_poly_map(v.type, poly_map); ok {
				v.type = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Matrix_Type:
			if expr, ok := get_poly_map(v.elem, poly_map); ok {
				v.elem = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
			if expr, ok := get_poly_map(v.column_count, poly_map); ok {
				v.column_count = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
			if expr, ok := get_poly_map(v.row_count, poly_map); ok {
				v.row_count = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Dynamic_Array_Type:
			if expr, ok := get_poly_map(v.elem, poly_map); ok {
				v.elem = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Array_Type:
			if expr, ok := get_poly_map(v.elem, poly_map); ok {
				v.elem = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
			if expr, ok := get_poly_map(v.len, poly_map); ok {
				v.len = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Multi_Pointer_Type:
			if expr, ok := get_poly_map(v.elem, poly_map); ok {
				v.elem = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Pointer_Type:
			if expr, ok := get_poly_map(v.elem, poly_map); ok {
				v.elem = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Proc_Type:
			if v.params != nil {
				for param in v.params.list {
					if expr, ok := get_poly_map(param.type, poly_map); ok {
						param.type = expr
						param.pos.file = expr.pos.file
						param.end.file = expr.end.file
					}
				}
			}

			if v.results != nil {
				for result in v.results.list {
					if expr, ok := get_poly_map(result.type, poly_map); ok {
						result.type = expr
						result.pos.file = expr.pos.file
						result.end.file = expr.end.file
					}
				}
			}
		case ^ast.Ellipsis:
			if expr, ok := get_poly_map(v.expr, poly_map); ok {
				v.expr = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Map_Type:
			if expr, ok := get_poly_map(v.key, poly_map); ok {
				v.key = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
			if expr, ok := get_poly_map(v.value, poly_map); ok {
				v.value = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Fixed_Capacity_Dynamic_Array_Type:
			if expr, ok := get_poly_map(v.elem, poly_map); ok {
				v.elem = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
			if expr, ok := get_poly_map(v.capacity, poly_map); ok {
				v.capacity = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Bit_Set_Type:
			if expr, ok := get_poly_map(v.elem, poly_map); ok {
				v.elem = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
			if expr, ok := get_poly_map(v.underlying, poly_map); ok {
				v.underlying = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Bit_Field_Type:
			if expr, ok := get_poly_map(v.backing_type, poly_map); ok {
				v.backing_type = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
			for &field in v.fields {
				if expr, ok := get_poly_map(field.type, poly_map); ok {
					field.type = expr
					field.pos.file = expr.pos.file
					field.end.file = expr.end.file
				}
				if expr, ok := get_poly_map(field.bit_size, poly_map); ok {
					field.bit_size = expr
					field.pos.file = expr.pos.file
					field.end.file = expr.end.file
				}
			}
		case ^ast.Struct_Type:
			if v.fields != nil {
				for &field in v.fields.list {
					if expr, ok := get_poly_map(field.type, poly_map); ok {
						field.type = expr
						field.pos.file = expr.pos.file
						field.end.file = expr.end.file
					}
				}
			}
		case ^ast.Union_Type:
			for &variant in v.variants {
				if expr, ok := get_poly_map(variant, poly_map); ok {
					variant = expr
				}
			}
		case ^ast.Typeid_Type:
			if expr, ok := get_poly_map(v.specialization, poly_map); ok {
				v.specialization = expr
				v.pos.file = expr.pos.file
				v.end.file = expr.end.file
			}
		case ^ast.Call_Expr:
			for &arg in v.args {
				if expr, ok := get_poly_map(arg, poly_map); ok {
					arg = expr
				}
			}
		}

		return visitor
	}

	visitor := ast.Visitor {
		data  = poly_map,
		visit = visit_function,
	}

	ast.walk(&visitor, expr)
}

resolve_generic_function :: proc {
	resolve_generic_function_ast,
	resolve_generic_function_symbol,
}

resolve_generic_function_ast :: proc(
	ast_context: ^AstContext,
	proc_lit: ^ast.Proc_Lit,
	proc_symbol: Symbol,
) -> (
	Symbol,
	bool,
) {
	if ast_context.call == nil {
		return Symbol{}, false
	}

	raw := cast(rawptr)proc_lit
	if _, ok := ast_context.generic_recursion_map[raw]; ok {
		return proc_symbol, true
	}

	ast_context.generic_recursion_map[raw] = {}
	defer delete_key(&ast_context.generic_recursion_map, raw)

	params: []^ast.Field
	if proc_lit.type.params != nil {
		params = proc_lit.type.params.list
	}

	results: []^ast.Field
	if proc_lit.type.results != nil {
		results = proc_lit.type.results.list
	}

	range := common.get_token_range(proc_lit, ast_context.file.src)
	uri := common.create_uri(proc_lit.pos.file, ast_context.allocator).uri
	return resolve_generic_function_symbol(ast_context, params, results, proc_lit.inlining, proc_symbol)
}

get_proc_return_value_count :: proc(fields: []^ast.Field) -> int {
	total := 0
	for field in fields {
		if len(field.names) == 0 {
			total += 1
		} else {
			total += len(field.names)
		}
	}

	return total
}

@(private = "file")
Generic_Param_Slot :: struct {
	field:       ^ast.Field,
	name:        string,
	poly_name:   string,
	has_default: bool,
	is_variadic: bool,
}

@(private = "file")
Generic_Call_Arg_Binding :: struct {
	slot_index: int,
	arg_index:  int,
	spread:     bool,
}

@(private = "file")
build_generic_param_slots :: proc(params: []^ast.Field) -> []Generic_Param_Slot {
	slots := make([dynamic]Generic_Param_Slot, 0, len(params), context.temp_allocator)
	for field in params {
		if field == nil {
			continue
		}
		has_default := field.default_value != nil
		is_variadic := false
		if field.type != nil {
			if _, ok := field.type.derived.(^ast.Ellipsis); ok {
				is_variadic = true
			}
		}
		slot_count := max(1, len(field.names))
		for j in 0 ..< slot_count {
			name := ""
			poly_name := ""
			if j < len(field.names) {
				if ident, ok := field.names[j].derived.(^ast.Ident); ok {
					name = ident.name
				} else if poly, ok := field.names[j].derived.(^ast.Poly_Type); ok && poly.type != nil {
					poly_name = poly.type.name
					name = poly.type.name
				}
			}
			append(
				&slots,
				Generic_Param_Slot {
					field = field,
					name = name,
					poly_name = poly_name,
					has_default = has_default,
					is_variadic = is_variadic,
				},
			)
		}
	}
	return slots[:]
}

@(private = "file")
find_generic_slot_by_name :: proc(slots: []Generic_Param_Slot, name: string) -> (int, bool) {
	if name == "" || name == "_" {
		return 0, false
	}
	for slot, i in slots {
		if slot.name == name {
			return i, true
		}
	}
	return 0, false
}

@(private = "file")
generic_slot_pattern :: proc(slot: Generic_Param_Slot, spread: bool) -> ^ast.Expr {
	if slot.field == nil || slot.field.type == nil {
		return nil
	}
	if ellipsis, ok := slot.field.type.derived.(^ast.Ellipsis); ok {
		if spread {
			return slot.field.type
		}
		return ellipsis.expr
	}
	return slot.field.type
}

@(private = "file")
call_arg_is_untyped :: proc(call_arg: CallArg) -> bool {
	if call_arg.is_nil || call_arg.implicit_selector != nil || !call_arg.has_symbol {
		return true
	}
	if _, ok := call_arg.symbol.value.(SymbolUntypedValue); ok {
		return true
	}
	return false
}

@(private = "file")
add_generic_binding :: proc(
	slot: Generic_Param_Slot,
	slot_index: int,
	arg_index: int,
	spread: bool,
	call_args: []CallArg,
	explicit: ^[dynamic]Generic_Call_Arg_Binding,
	typed: ^[dynamic]Generic_Call_Arg_Binding,
	untyped: ^[dynamic]Generic_Call_Arg_Binding,
) {
	binding := Generic_Call_Arg_Binding {
		slot_index = slot_index,
		arg_index  = arg_index,
		spread     = spread,
	}

	if slot.poly_name != "" {
		append(explicit, binding)
	} else if call_arg_is_untyped(call_args[arg_index]) {
		append(untyped, binding)
	} else {
		append(typed, binding)
	}
}

@(private = "file")
find_comp_lit_field_value :: proc(comp_lit: ^ast.Comp_Lit, field_name: string, field_index: int) -> ^ast.Expr {
	position := 0
	for elem in comp_lit.elems {
		if field_value, ok := elem.derived.(^ast.Field_Value); ok {
			if ident, ok := field_value.field.derived.(^ast.Ident); ok && ident.name == field_name {
				return field_value.value
			}
			continue
		}
		if position == field_index {
			return elem
		}
		position += 1
	}
	return nil
}

@(private = "file")
untyped_default_type_name :: proc(type: SymbolUntypedValueType) -> string {
	switch type {
	case .Integer:
		return "int"
	case .Float:
		return "f64"
	case .Complex:
		return "complex128"
	case .Quaternion:
		return "quaternion256"
	case .String:
		return "string"
	case .Bool:
		return "bool"
	case .Rune:
		return "rune"
	}
	return "int"
}

@(private = "file")
infer_poly_from_array_comp_lit :: proc(
	ast_context: ^AstContext,
	pattern: ^ast.Expr,
	comp_lit: ^ast.Comp_Lit,
	poly_map: ^map[string]^ast.Expr,
	poly_names: ^Poly_Param_Names,
) -> bool {
	elem_pattern: ^ast.Expr
	count_pattern: ^ast.Expr

	#partial switch p in pattern.derived {
	case ^ast.Array_Type:
		elem_pattern = p.elem
		count_pattern = p.len
	case ^ast.Dynamic_Array_Type:
		elem_pattern = p.elem
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		elem_pattern = p.elem
		count_pattern = p.capacity
	case:
		return false
	}

	found := false

	if count_name, is_poly := poly_node_name(count_pattern, poly_names); is_poly {
		if _, exists := poly_map^[count_name]; !exists {
			poly_map^[count_name] = make_int_basic_value(
				ast_context,
				len(comp_lit.elems),
				comp_lit.pos,
				comp_lit.end,
			)
			found = true
		}
	}

	if elem_name, is_poly := poly_node_name(elem_pattern, poly_names); is_poly {
		if _, exists := poly_map^[elem_name]; !exists {
			elem_type_expr: ^ast.Expr
			for elem in comp_lit.elems {
				if elem == nil {
					break
				}
				if _, is_field_value := elem.derived.(^ast.Field_Value); is_field_value {
					break
				}
				elem_symbol, elem_ok := resolve_call_arg_type_expression(ast_context, elem)
				if !elem_ok {
					break
				}
				source_expr: ^ast.Expr
				if untyped, is_untyped := elem_symbol.value.(SymbolUntypedValue); is_untyped {
					source_expr = make_ident_ast(
						ast_context,
						elem.pos,
						elem.end,
						untyped_default_type_name(untyped.type),
					)
				} else {
					source_expr = build_poly_source_expr(ast_context, elem, elem_symbol, 0)
				}
				if source_expr == nil {
					break
				}
				if elem_type_expr == nil {
					elem_type_expr = source_expr
				}
			}
			if elem_type_expr != nil {
				poly_map^[elem_name] = clone_expr(elem_type_expr, ast_context.allocator, nil)
				found = true
			}
		}
	}

	return found
}

@(private = "file")
infer_poly_from_comp_lit :: proc(
	ast_context: ^AstContext,
	proc_symbol: Symbol,
	pattern: ^ast.Expr,
	comp_lit: ^ast.Comp_Lit,
	poly_map: ^map[string]^ast.Expr,
	poly_names: ^Poly_Param_Names,
) -> bool {
	if comp_lit == nil || comp_lit.type != nil || len(comp_lit.elems) == 0 {
		return false
	}

	if pattern_call, ok := pattern.derived.(^ast.Call_Expr); ok {
		if pattern_call.expr == nil {
			return false
		}
		return infer_poly_from_record_literal(
			ast_context,
			proc_symbol,
			pattern_call,
			comp_lit,
			poly_map,
			poly_names,
		)
	}

	return infer_poly_from_array_comp_lit(ast_context, pattern, comp_lit, poly_map, poly_names)
}

@(private = "file")
infer_poly_from_record_literal :: proc(
	ast_context: ^AstContext,
	proc_symbol: Symbol,
	pattern_call: ^ast.Call_Expr,
	comp_lit: ^ast.Comp_Lit,
	poly_map: ^map[string]^ast.Expr,
	poly_names: ^Poly_Param_Names,
) -> bool {

	old_call := ast_context.call
	old_package := ast_context.current_package
	ast_context.call = nil
	if proc_symbol.pkg != "" {
		ast_context.current_package = proc_symbol.pkg
	}
	struct_symbol, resolved := resolve_type_expression(ast_context, pattern_call.expr)
	ast_context.call = old_call
	ast_context.current_package = old_package
	if !resolved {
		return false
	}

	struct_value, is_struct := struct_symbol.value.(SymbolStructValue)
	if !is_struct || struct_value.poly == nil || len(struct_value.types) == 0 {
		return false
	}

	poly_param_names := make([dynamic]string, 0, 4, context.temp_allocator)
	for param in struct_value.poly.list {
		if param == nil {
			continue
		}
		for name in param.names {
			poly_name := ""
			if poly, ok := name.derived.(^ast.Poly_Type); ok && poly.type != nil {
				poly_name = poly.type.name
			} else if ident, ok := name.derived.(^ast.Ident); ok {
				poly_name = ident.name
			}
			append(&poly_param_names, poly_name)
		}
	}
	if len(poly_param_names) == 0 {
		return false
	}

	found := false
	for field_name, field_index in struct_value.names {
		if field_index >= len(struct_value.types) {
			break
		}
		field_type_expr := struct_value.types[field_index]
		if field_type_expr == nil {
			continue
		}
		field_type, is_ident := field_type_expr.derived.(^ast.Ident)
		if !is_ident {
			continue
		}

		param_index := -1
		for poly_param_name, i in poly_param_names {
			if poly_param_name == field_type.name {
				param_index = i
				break
			}
		}
		if param_index < 0 || param_index >= len(pattern_call.args) {
			continue
		}

		pattern_name, is_poly := poly_node_name(pattern_call.args[param_index], poly_names)
		if !is_poly {
			continue
		}
		if _, exists := poly_map^[pattern_name]; exists {
			continue
		}

		value_expr := find_comp_lit_field_value(comp_lit, field_name, field_index)
		if value_expr == nil {
			continue
		}

		value_symbol, value_ok := resolve_call_arg_type_expression(ast_context, value_expr)
		if !value_ok {
			continue
		}
		source_expr: ^ast.Expr
		if untyped, is_untyped := value_symbol.value.(SymbolUntypedValue); is_untyped {
			source_expr = make_ident_ast(
				ast_context,
				value_expr.pos,
				value_expr.end,
				untyped_default_type_name(untyped.type),
			)
		} else {
			source_expr = build_poly_source_expr(ast_context, value_expr, value_symbol, 0)
		}
		if source_expr == nil {
			continue
		}
		poly_map^[pattern_name] = clone_expr(source_expr, ast_context.allocator, nil)
		found = true
	}
	return found
}

Generic_Bind_Status :: enum {
	Ok,
	Skipped,
	Failed,
}

@(private = "file")
bind_generic_call_arg :: proc(
	ast_context: ^AstContext,
	proc_symbol: Symbol,
	call_expr: ^ast.Call_Expr,
	slot: Generic_Param_Slot,
	call_arg: CallArg,
	pattern: ^ast.Expr,
	poly_map: ^map[string]^ast.Expr,
	poly_names: ^Poly_Param_Names,
) -> Generic_Bind_Status {
	if call_arg.bad_expr || call_arg.value_expr == nil {
		return .Skipped
	}

	if slot.poly_name != "" {
		if call_arg.value_expr != nil {
			poly_map^[slot.poly_name] = clone_expr(call_arg.value_expr, ast_context.allocator, nil)
			return .Ok
		}
		return .Skipped
	}

	if pattern == nil {
		return .Skipped
	}

	if !call_arg.has_symbol {
		if comp_lit, ok := call_arg.value_expr.derived.(^ast.Comp_Lit); ok && comp_lit.type == nil {
			if infer_poly_from_comp_lit(
				ast_context,
				proc_symbol,
				pattern,
				comp_lit,
				poly_map,
				poly_names,
			) {
				return .Ok
			}
		}
		return .Skipped
	}

	reset_ast_context(ast_context)
	ast_context.current_package = ast_context.document_package

	symbol := call_arg.symbol
	file := common.uri_to_path(symbol.uri, context.temp_allocator)
	symbol_expr := symbol_to_expr(symbol, file, context.temp_allocator)
	if symbol_expr == nil {
		return .Failed
	}

	// We set the offset so we can find it as a local if it's based on the type of a local var
	symbol_expr.pos.offset = call_expr.pos.offset
	symbol_expr.end.offset = call_expr.end.offset

	symbol_expr = clone_expr(symbol_expr, ast_context.allocator, nil)
	pattern_expr := clone_expr(pattern, ast_context.allocator, nil)

	resolve_poly(ast_context, symbol_expr, symbol, pattern_expr, poly_map, poly_names)
	return .Ok
}

resolve_generic_function_symbol :: proc(
	ast_context: ^AstContext,
	params: []^ast.Field,
	results: []^ast.Field,
	inlining: ast.Proc_Inlining,
	proc_symbol: Symbol,
) -> (
	Symbol,
	bool,
) {
	if ast_context.call == nil {
		return {}, false
	}

	old_current_package := ast_context.current_package
	defer {
		ast_context.current_package = old_current_package
	}

	spall.trace(#procedure, proc_symbol.name)

	call_expr := ast_context.call

	poly_map := make(map[string]^ast.Expr, 0, context.temp_allocator)
	poly_names := collect_poly_param_names(params, results)

	call_args, _ := expand_call_args(ast_context, call_expr)
	is_objc_block := proc_symbol.name == "objc_block" && is_objc_intrinsics_package(proc_symbol.pkg)
	if is_objc_block && len(call_args) > 0 {
		// objc_block's handler is syntactically last even though the intrinsic declaration
		// places its polymorphic `invoke` parameter first.
		call_args = call_args[len(call_args) - 1:]
	}

	slots := build_generic_param_slots(params)
	variadic_index := -1
	for slot, i in slots {
		if slot.is_variadic {
			variadic_index = i
			break
		}
	}

	assigned := make([]int, len(slots), context.temp_allocator)
	for i in 0 ..< len(assigned) {
		assigned[i] = -1
	}

	positional := make([dynamic]int, context.temp_allocator)
	named := make([dynamic]int, context.temp_allocator)
	for call_arg, arg_index in call_args {
		if call_arg.named {
			append(&named, arg_index)
		} else {
			append(&positional, arg_index)
		}
	}

	variadic_operands := make([dynamic]int, context.temp_allocator)
	named_variadic := false
	vari_expand := call_expr.ellipsis.pos.line != 0

	if variadic_index < 0 {
		count := min(len(positional), len(slots))
		for j in 0 ..< count {
			assigned[j] = positional[j]
		}
	} else {
		fixed_count := min(len(positional), variadic_index)
		for j in 0 ..< fixed_count {
			assigned[j] = positional[j]
		}
		for j in fixed_count ..< len(positional) {
			append(&variadic_operands, positional[j])
		}
	}

	for arg_index in named {
		call_arg := call_args[arg_index]
		if call_arg.bad_expr {
			continue
		}
		slot_index, found := find_generic_slot_by_name(slots, call_arg.name)
		if !found || assigned[slot_index] != -1 {
			continue
		}
		assigned[slot_index] = arg_index
		if slots[slot_index].is_variadic {
			named_variadic = true
		}
	}

	explicit_bindings := make([dynamic]Generic_Call_Arg_Binding, context.temp_allocator)
	typed_bindings := make([dynamic]Generic_Call_Arg_Binding, context.temp_allocator)
	untyped_bindings := make([dynamic]Generic_Call_Arg_Binding, context.temp_allocator)

	for slot, slot_index in slots {
		if slot.poly_name != "" {
			if assigned[slot_index] >= 0 {
				add_generic_binding(
					slot,
					slot_index,
					assigned[slot_index],
					false,
					call_args,
					&explicit_bindings,
					&typed_bindings,
					&untyped_bindings,
				)
			}
		} else if slot.is_variadic {
			if named_variadic && assigned[slot_index] >= 0 {
				add_generic_binding(
					slot,
					slot_index,
					assigned[slot_index],
					true,
					call_args,
					&explicit_bindings,
					&typed_bindings,
					&untyped_bindings,
				)
			}
			for arg_index, operand_index in variadic_operands {
				spread := vari_expand && operand_index == len(variadic_operands) - 1
				add_generic_binding(
					slot,
					slot_index,
					arg_index,
					spread,
					call_args,
					&explicit_bindings,
					&typed_bindings,
					&untyped_bindings,
				)
			}
		} else if assigned[slot_index] >= 0 {
			add_generic_binding(
				slot,
				slot_index,
				assigned[slot_index],
				false,
				call_args,
				&explicit_bindings,
				&typed_bindings,
				&untyped_bindings,
			)
		}
	}

	// Explicit polymorphic parameters such as `$T: typeid` and `$N: int` are decided first.
	for binding in explicit_bindings {
		slot := slots[binding.slot_index]
		call_arg := call_args[binding.arg_index]
		if call_arg.bad_expr || slot.poly_name == "" || call_arg.value_expr == nil {
			continue
		}
		poly_map[slot.poly_name] = clone_expr(call_arg.value_expr, ast_context.allocator, nil)
	}

	// Typed arguments determine polymorphic parameters before untyped arguments get their defaults.
	for binding in typed_bindings {
		slot := slots[binding.slot_index]
		call_arg := call_args[binding.arg_index]
		pattern := generic_slot_pattern(slot, binding.spread)
		if bind_generic_call_arg(
			ast_context,
			proc_symbol,
			call_expr,
			slot,
			call_arg,
			pattern,
			&poly_map,
			&poly_names,
		) == .Failed {
			return {}, false
		}
	}

	for binding in untyped_bindings {
		slot := slots[binding.slot_index]
		call_arg := call_args[binding.arg_index]
		pattern := generic_slot_pattern(slot, binding.spread)
		temp_map := make(map[string]^ast.Expr, 0, context.temp_allocator)
		bind_generic_call_arg(
			ast_context,
			proc_symbol,
			call_expr,
			slot,
			call_arg,
			pattern,
			&temp_map,
			&poly_names,
		)
		for k, v in temp_map {
			if _, exists := poly_map[k]; !exists {
				poly_map[k] = v
			}
		}
	}

	for _ in 0 ..< 2 {
		for _, v in poly_map {
			find_and_replace_poly_type(v, &poly_map)
		}
	}

	count_required_params := 0
	for param in params {
		if param != nil && param.default_value == nil {
			count_required_params += 1
		}
	}
	if (!is_objc_block && count_required_params > len(call_args)) || count_required_params == 0 || len(call_args) == 0 {
		return {}, false
	}

	function_name := ""

	if ident, ok := call_expr.expr.derived.(^ast.Ident); ok {
		function_name = ident.name
	} else if selector, ok := call_expr.expr.derived.(^ast.Selector_Expr); ok {
		function_name = selector.field.name
	} else {
		return {}, false
	}

	return_types := make([dynamic]^ast.Field, ast_context.allocator)
	argument_types := make([dynamic]^ast.Field, ast_context.allocator)

	for result in results {
		if result.type == nil {
			append(&return_types, result)
			continue
		}

		field := cast(^ast.Field)clone_node(result, ast_context.allocator, nil)

		if ident, ok := unwrap_ident(field.type); ok {
			if expr, ok := poly_map[ident.name]; ok {
				field.type = expr
			}
		}

		find_and_replace_poly_type(field.type, &poly_map)

		append(&return_types, field)
	}

	for param in params {
		field := cast(^ast.Field)clone_node(param, ast_context.allocator, nil)

		if field.type != nil {
			if poly_type, ok := field.type.derived.(^ast.Poly_Type); ok {
				if expr, ok := poly_map[poly_type.type.name]; ok {
					field.type = expr
				}
			} else {
				if ident, ok := unwrap_ident(field.type); ok {
					if expr, ok := poly_map[ident.name]; ok {
						field.type = expr
					}
				}

				find_and_replace_poly_type(field.type, &poly_map)
			}
		}

		if len(param.names) > 0 {
			if poly_type, ok := param.names[0].derived.(^ast.Poly_Type); ok && param.type != nil {
				if m, ok := poly_map[poly_type.type.name]; ok {
					field.type = m
				}
			}
		}

		append(&argument_types, field)
	}

	symbol := proc_symbol
	symbol.value = SymbolProcedureValue {
		return_types      = return_types[:],
		arg_types         = argument_types[:],
		orig_arg_types    = params[:],
		orig_return_types = results[:],
		inlining          = inlining,
	}

	return symbol, true
}

is_procedure_generic :: proc(proc_type: ^ast.Proc_Type) -> bool {
	if proc_type.generic {
		return true
	}

	for param in proc_type.params.list {
		if param.type == nil {
			continue
		}

		if expr_contains_poly(param.type) {
			return true
		}
	}

	return false
}

get_poly_param_name :: proc(expr: ^ast.Expr) -> (string, bool) {
	if expr == nil {
		return "", false
	}

	if ident, ok := expr.derived.(^ast.Ident); ok {
		return ident.name, true
	}

	if poly, ok := expr.derived.(^ast.Poly_Type); ok && poly.type != nil {
		return poly.type.name, true
	}

	return "", false
}

resolve_poly_struct :: proc(ast_context: ^AstContext, b: ^SymbolStructValueBuilder, poly_params: ^ast.Field_List) {
	if ast_context.call == nil {
		return
	}

	spall.trace(#procedure)

	i := 0

	poly_map := make(map[string]^ast.Expr, 0, context.temp_allocator)
	clear(&b.poly_names)

	for param in poly_params.list {
		if param == nil {
			continue
		}
		for name in param.names {
			append(&b.poly_names, strings.clone(node_to_string(name), ast_context.allocator))
			if len(ast_context.call.args) <= i {
				break
			}

			if param.type == nil {
				continue
			}

			arg := clone_expr(ast_context.call.args[i], ast_context.allocator, nil)

			if poly_name, ok := get_poly_param_name(name); ok {
				poly_map[poly_name] = arg
				b.poly_names[i] = strings.clone(node_to_string(ast_context.call.args[i]), ast_context.allocator)
			}

			append(&b.args, arg)

			i += 1
		}
	}

	for type, i in b.types {
		if replacement, ok := get_poly_map(type, &poly_map); ok {
			b.types[i] = replacement
		} else if type != nil {
			find_and_replace_poly_type(type, &poly_map)
		}
	}
}


resolve_poly_union :: proc(ast_context: ^AstContext, poly_params: ^ast.Field_List, symbol: ^Symbol) {
	if ast_context.call == nil {
		return
	}

	symbol_value := &symbol.value.(SymbolUnionValue)

	if symbol_value == nil {
		return
	}

	spall.trace(#procedure)

	i := 0

	poly_map := make(map[string]^ast.Expr, 0, context.temp_allocator)
	poly_names := make([dynamic]string, 0, ast_context.allocator)

	for param in poly_params.list {
		if param == nil {
			continue
		}

		for name in param.names {
			append(&poly_names, strings.clone(node_to_string(name), ast_context.allocator))
			if len(ast_context.call.args) <= i {
				break
			}

			if param.type == nil {
				continue
			}

			if poly_name, ok := get_poly_param_name(name); ok {
				poly_map[poly_name] = clone_expr(ast_context.call.args[i], ast_context.allocator, nil)
				poly_names[i] = strings.clone(node_to_string(ast_context.call.args[i]), ast_context.allocator)
			}

			i += 1
		}
	}

	for type, i in symbol_value.types {
		if replacement, ok := get_poly_map(type, &poly_map); ok {
			symbol_value.types[i] = replacement
		} else if type != nil {
			find_and_replace_poly_type(type, &poly_map)
		}
	}

	symbol_value.poly_names = poly_names[:]
}
