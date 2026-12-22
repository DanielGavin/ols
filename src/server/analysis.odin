#+feature dynamic-literals
package server

import "core:fmt"
import "core:log"
import "core:mem"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:reflect"
import "core:strconv"
import "core:strings"

import "src:common"
import "src:spall"

DeferredDepth :: 35

UsingStatement :: struct {
	alias:    string,
	pkg_name: string,
}

AstContext :: struct {
	locals:  [dynamic]LocalGroup, //locals all the way to the document position
	globals: map[string]GlobalExpr,
	labels:  map[string]^ast.Ident,

	recursion_map:             map[rawptr]struct{},
	generic_recursion_map:     map[rawptr]struct{},
	usings:                    [dynamic]UsingStatement,
	file:                      ast.File,
	allocator:                 mem.Allocator,
	imports:                   []Package, //imports for the current document
	current_package:           string,
	document_package:          string,
	deferred_package:          [DeferredDepth]string, //When a package change happens when resolving
	deferred_count:            int,
	use_locals:                bool,
	use_usings:                bool,
	use_imports:               bool,
	call:                      ^ast.Call_Expr, //used to determine the types for generics and the correct function for overloaded functions
	value_decl:                ^ast.Value_Decl,
	field_name:                ast.Ident,
	uri:                       string,
	fullpath:                  string,
	non_mutable_only:          bool, //Only store local value declarations that are non mutable.
	overloading:               bool,
	position_hint:             DocumentPositionContextHint,
	resolving_locals:          bool,
	// Explicitly set whether to only resolve the correct overload, rather than have it be inferred by
	// whether we're resolving locals and the position hint
	//
	// We should probably rework how this is handled in the future
	resolve_specific_overload: bool,
	call_expr_recursion_cache: map[rawptr]SymbolResult,
	show_layout:               bool,
}

SymbolResult :: struct {
	symbol: Symbol,
	ok:     bool,
}

make_ast_context :: proc(
	file: ast.File,
	imports: []Package,
	package_name: string,
	uri: string,
	fullpath: string,
	allocator := context.temp_allocator,
) -> AstContext {
	ast_context := AstContext {
		locals                    = make([dynamic]map[string][dynamic]DocumentLocal, 0, allocator),
		globals                   = make(map[string]GlobalExpr, 0, allocator),
		labels                    = make(map[string]^ast.Ident, 0, allocator),
		usings                    = make([dynamic]UsingStatement, allocator),
		recursion_map             = make(map[rawptr]struct{}, 0, allocator),
		generic_recursion_map     = make(map[rawptr]struct{}, 0, allocator),
		call_expr_recursion_cache = make(map[rawptr]SymbolResult, 0, allocator),
		file                      = file,
		imports                   = imports,
		use_locals                = true,
		use_usings                = true,
		use_imports               = true,
		document_package          = package_name,
		current_package           = package_name,
		uri                       = uri,
		fullpath                  = fullpath,
		allocator                 = allocator,
	}

	add_local_group(&ast_context)

	return ast_context
}

add_using :: proc(ast_context: ^AstContext, using_name: string, pkg_name: string) {
	for u in ast_context.usings {
		if u.alias == using_name {
			return
		}
	}

	append(&ast_context.usings, UsingStatement{alias = using_name, pkg_name = pkg_name})
}

set_ast_package_deferred :: proc(ast_context: ^AstContext, pkg: string) {
	if ast_context.deferred_count <= 0 {
		return
	}
	ast_context.deferred_count -= 1
	ast_context.current_package = ast_context.deferred_package[ast_context.deferred_count]
}

@(deferred_in = set_ast_package_deferred)
set_ast_package_set_scoped :: proc(ast_context: ^AstContext, pkg: string) {
	if ast_context.deferred_count >= DeferredDepth {
		return
	}
	ast_context.deferred_package[ast_context.deferred_count] = ast_context.current_package
	ast_context.deferred_count += 1
	ast_context.current_package = pkg
}

set_ast_package_none_deferred :: proc(ast_context: ^AstContext) {
	if ast_context.deferred_count <= 0 {
		return
	}
	ast_context.deferred_count -= 1
	ast_context.current_package = ast_context.deferred_package[ast_context.deferred_count]
}

@(deferred_in = set_ast_package_none_deferred)
set_ast_package_scoped :: proc(ast_context: ^AstContext) {
	if ast_context.deferred_count >= DeferredDepth {
		return
	}
	ast_context.deferred_package[ast_context.deferred_count] = ast_context.current_package
	ast_context.deferred_count += 1
}

set_ast_package_from_symbol_deferred :: proc(ast_context: ^AstContext, symbol: Symbol) {
	if ast_context.deferred_count <= 0 {
		return
	}
	ast_context.deferred_count -= 1
	ast_context.current_package = ast_context.deferred_package[ast_context.deferred_count]
}

@(deferred_in = set_ast_package_from_symbol_deferred)
set_ast_package_from_symbol_scoped :: proc(ast_context: ^AstContext, symbol: Symbol) {
	if ast_context.deferred_count >= DeferredDepth {
		return
	}

	ast_context.deferred_package[ast_context.deferred_count] = ast_context.current_package
	ast_context.deferred_count += 1

	if symbol.pkg != "" {
		ast_context.current_package = symbol.pkg
	} else {
		ast_context.current_package = ast_context.document_package
	}
}

set_ast_package_from_node_deferred :: proc(ast_context: ^AstContext, node: ast.Node) {
	if ast_context.deferred_count <= 0 {
		return
	}
	ast_context.deferred_count -= 1
	ast_context.current_package = ast_context.deferred_package[ast_context.deferred_count]
}

@(deferred_in = set_ast_package_from_node_deferred)
set_ast_package_from_node_scoped :: proc(ast_context: ^AstContext, node: ast.Node) {
	if ast_context.deferred_count >= DeferredDepth {
		return
	}

	ast_context.deferred_package[ast_context.deferred_count] = ast_context.current_package
	ast_context.deferred_count += 1
	pkg := get_package_from_node(node)

	if pkg != "" && pkg != "." {
		ast_context.current_package = pkg
	} else {
		ast_context.current_package = ast_context.document_package
	}
}

reset_ast_context :: proc(ast_context: ^AstContext) {
	ast_context.use_locals = true
	clear(&ast_context.recursion_map)
}

tokenizer_error_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {
}


resolve_type_comp_literal :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	current_symbol: Symbol,
	current_comp_lit: ^ast.Comp_Lit,
) -> (
	Symbol,
	^ast.Comp_Lit,
	bool,
) {
	// If the symbol is a MultiPointerValue, we retrieve the symbol of the underlying expression and
	// retry with that.
	if s, ok := current_symbol.value.(SymbolMultiPointerValue); ok {
		if symbol, ok := resolve_type_expression(ast_context, s.expr); ok {
			return resolve_type_comp_literal(ast_context, position_context, symbol, current_comp_lit)
		}
	}

	if position_context.comp_lit == current_comp_lit {
		return current_symbol, current_comp_lit, true
	} else if current_comp_lit == nil {
		return {}, nil, false
	}

	set_ast_package_set_scoped(ast_context, current_symbol.pkg)

	for elem, element_index in current_comp_lit.elems {
		if !position_in_node(elem, position_context.position) {
			continue
		}

		if field_value, ok := elem.derived.(^ast.Field_Value); ok { 	//named
			if comp_lit, ref_n, ok := unwrap_comp_literal(field_value.value); ok {
				if comp_lit.type != nil {
					if symbol, ok := resolve_type_expression(ast_context, comp_lit.type); ok {
						return resolve_type_comp_literal(ast_context, position_context, symbol, comp_lit)
					}
				}

				if s, ok := current_symbol.value.(SymbolStructValue); ok {
					for name, i in s.names {
						// TODO: may need to handle the other cases
						if field_name, ok := field_value.field.derived.(^ast.Ident); ok {
							if name == field_name.name {
								if symbol, ok := resolve_type_expression(ast_context, s.types[i]); ok {
									//Stop at bitset, because we don't want to enter a comp_lit of a bitset
									if _, ok := symbol.value.(SymbolBitSetValue); ok {
										return current_symbol, current_comp_lit, true
									}

									//If we get an union, we just need return the argument expression in the union.
									if _, ok := symbol.value.(SymbolUnionValue); ok {
										if call_expr, ok := s.types[i].derived.(^ast.Call_Expr);
										   ok && len(call_expr.args) == 1 {
											if symbol, ok := resolve_type_expression(ast_context, call_expr.args[0]);
											   ok {
												return resolve_type_comp_literal(
													ast_context,
													position_context,
													symbol,
													cast(^ast.Comp_Lit)field_value.value,
												)
											}
										}
									}

									return resolve_type_comp_literal(ast_context, position_context, symbol, comp_lit)
								}
							}
						}
					}
				} else if s, ok := current_symbol.value.(SymbolBitFieldValue); ok {
					for name, i in s.names {
						if field_name, ok := field_value.field.derived.(^ast.Ident); ok {
							if name == field_name.name {
								if symbol, ok := resolve_type_expression(ast_context, s.types[i]); ok {
									//Stop at bitset, because we don't want to enter a comp_lit of a bitset
									if _, ok := symbol.value.(SymbolBitSetValue); ok {
										return current_symbol, current_comp_lit, true
									}
									return resolve_type_comp_literal(
										ast_context,
										position_context,
										symbol,
										cast(^ast.Comp_Lit)field_value.value,
									)
								}
							}
						}
					}
				} else if s, ok := current_symbol.value.(SymbolFixedArrayValue); ok {
					if symbol, ok := resolve_type_expression(ast_context, s.expr); ok {
						return resolve_type_comp_literal(ast_context, position_context, symbol, comp_lit)
					}
				}
			}
		} else if comp_value, ok := elem.derived.(^ast.Comp_Lit); ok { 	//indexed
			#partial switch s in current_symbol.value {
			case SymbolStructValue:
				return resolve_type_comp_literal(ast_context, position_context, current_symbol, comp_value)
			case SymbolBitFieldValue:
				return resolve_type_comp_literal(ast_context, position_context, current_symbol, comp_value)
			case SymbolSliceValue:
				if symbol, ok := resolve_type_expression(ast_context, s.expr); ok {
					return resolve_type_comp_literal(ast_context, position_context, symbol, comp_value)
				}
			case SymbolDynamicArrayValue:
				if symbol, ok := resolve_type_expression(ast_context, s.expr); ok {
					return resolve_type_comp_literal(ast_context, position_context, symbol, comp_value)
				}

			case SymbolFixedArrayValue:
				if symbol, ok := resolve_type_expression(ast_context, s.expr); ok {
					return resolve_type_comp_literal(ast_context, position_context, symbol, comp_value)
				}
			}
		}
	}

	return current_symbol, current_comp_lit, true
}

// odinfmt: disable
untyped_map: [SymbolUntypedValueType][]string = {
	.Integer    = {
		"int", "uint", "u8", "i8", "u16", "i16", "u32", "i32", "u64", "i64", "u128", "i128", "byte",
		"i16le", "i16be", "i32le", "i32be", "i64le", "i64be", "i128le", "i128be",
		"u16le", "u16be", "u32le", "u32be", "u64le", "u64be", "u128le", "u128be",
	},
	.Bool       = {"bool", "b8", "b16", "b32", "b64"},
	.Float      = {"f16", "f32", "f64", "f16le", "f16be", "f32le", "f32be", "f64le", "f64be"},
	.String     = {"string", "cstring"},
	.Complex    = {"complex32", "complex64", "complex128"},
	.Quaternion = {"quaternion64", "quaternion128", "quaternion256"},
	.Rune       = {"rune"}
}
// odinfmt: enable

// NOTE: This function is not commutative
are_symbol_untyped_basic_same_typed :: proc(a, b: Symbol) -> (bool, bool) {
	if untyped, ok := a.value.(SymbolUntypedValue); ok {
		if basic, ok := b.value.(SymbolBasicValue); ok {
			names := untyped_map[untyped.type]
			for name in names {
				if basic.ident.name == name {
					return true, true
				}
			}
			// Untyped ints are allowed to map to floats
			if untyped.type == .Integer {
				names := untyped_map[.Float]
				for name in names {
					if basic.ident.name == name {
						return true, true
					}
				}
			}
			return false, true
		} else if untyped_b, ok := b.value.(SymbolUntypedValue); ok {
			return untyped.type == untyped_b.type, true
		}
	}
	return false, false
}

are_symbol_basic_same_keywords :: proc(a, b: Symbol) -> bool {
	if are_keyword_aliases(a.name, b.name) {
		return true
	}
	a_value, a_ok := a.value.(SymbolBasicValue)
	if !a_ok {
		return false
	}

	b_value, b_ok := b.value.(SymbolBasicValue)
	if !b_ok {
		return false
	}
	if a_value.ident.name != b_value.ident.name {
		return false
	}
	if _, ok := keyword_map[a_value.ident.name]; !ok {
		return false
	}
	if _, ok := keyword_map[b_value.ident.name]; !ok {
		return false
	}

	return true
}

// Fully resolve a symbol to it's base.
// Used for comparing that two symbols are the same when checking overloads
resolve_base_symbol :: proc(ast_context: ^AstContext, symbol: Symbol, bypass_distinct := false) -> Symbol {
	if !bypass_distinct && .Distinct in symbol.flags {
		return symbol
	}
	expr := symbol.type_expr
	if expr == nil {
		expr = symbol.value_expr
	}
	if expr == nil {
		file := common.uri_to_path(symbol.uri, context.temp_allocator)
		// An alias resolved from the index has no expression, and a synthesized one would
		// lose the package it was declared in, so look up its declaration first.
		// Note(DD): This is probably an issue for aliases of some other types
		if _, is_struct := symbol.value.(SymbolStructValue); is_struct && symbol.name != "" && symbol.pkg != "" {
			if decl, ok := lookup(symbol.name, symbol.pkg, file); ok {
				if decl.value_expr != nil {
					expr = decl.value_expr
				} else if generic, is_generic := decl.value.(SymbolGenericValue); is_generic {
					expr = generic.expr
				}
			}
		}
		if expr == nil {
			expr = symbol_to_expr(symbol, file, context.temp_allocator)
		}
	}
	if expr == nil {
		return symbol
	}
	if bypass_distinct {
		if dist, ok := expr.derived.(^ast.Distinct_Type); ok {
			expr = dist.type
		}
	}

	set_ast_package_from_node_scoped(ast_context, expr^)

	resolved: Symbol
	ok := internal_resolve_type_expression(ast_context, expr, &resolved)
	if !ok {
		return symbol
	}
	if resolved.type == symbol.type {
		if resolved.name == symbol.name && resolved.pkg == symbol.pkg {
			return symbol
		}
		// NOTE: This path causes alias of struct, unions, bit_sets etc.
		// to resolve to anonymous symbols (e.g. struct{})
		reset_ast_context(ast_context)
	}
	return resolve_base_symbol(ast_context, resolved, bypass_distinct)
}

is_valid_nil_symbol :: proc(symbol: Symbol) -> bool {
	if symbol.pointers > 0 {
		return true
	}

	#partial switch v in symbol.value {
	case SymbolMapValue, SymbolSliceValue, SymbolProcedureValue, SymbolDynamicArrayValue:
		return true
	case SymbolUnionValue:
		return v.kind != .no_nil
	}

	return false
}

is_symbol_same_typed :: proc(ast_context: ^AstContext, a, b: Symbol, flags: ast.Field_Flags = {}) -> bool {
	// In order to correctly equate the symbols for overloaded functions, we need to check both directions
	if same, ok := are_symbol_untyped_basic_same_typed(a, b); ok {
		return same
	} else if same, ok := are_symbol_untyped_basic_same_typed(b, a); ok {
		return same
	}

	a_id := reflect.union_variant_typeid(a.value)
	b_id := reflect.union_variant_typeid(b.value)

	if a_id != b_id {
		return false
	}

	if a.pointers != b.pointers {
		return false
	}

	if .Distinct in a.flags != .Distinct in b.flags {
		return false
	}

	if .Distinct in a.flags == .Distinct in b.flags && .Distinct in a.flags && a.name == b.name && a.pkg == b.pkg {
		return true
	}

	#partial switch b_value in b.value {
	case SymbolBasicValue:
		if .Any_Int in flags {
			names := untyped_map[.Integer]
			for name in names {
				if a.name == name {
					return true
				}
			}
		}
	}

	if are_symbol_basic_same_keywords(a, b) {
		return true
	}

	#partial switch a_value in a.value {
	case SymbolBasicValue:
		b_value := b.value.(SymbolBasicValue)
		return a_value.ident.name == b_value.ident.name && a.pkg == b.pkg
	case SymbolStructValue, SymbolEnumValue, SymbolUnionValue, SymbolBitSetValue, SymbolBitFieldValue:
		return a.name == b.name && a.pkg == b.pkg
	case SymbolSliceValue:
		b_value := b.value.(SymbolSliceValue)

		a_symbol: Symbol
		b_symbol: Symbol
		ok: bool

		set_ast_package_from_symbol_scoped(ast_context, a)

		a_symbol, ok = resolve_type_expression(ast_context, a_value.expr)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, b)

		b_symbol, ok = resolve_type_expression(ast_context, b_value.expr)

		if !ok {
			return false
		}

		a_is_soa := .Soa in a_symbol.flags
		b_is_soa := .Soa in a_symbol.flags

		return is_symbol_same_typed(ast_context, a_symbol, b_symbol) && a_is_soa == b_is_soa
	case SymbolFixedArrayValue:
		b_value := b.value.(SymbolFixedArrayValue)
		if !are_same_size(ast_context, a_value.len, b_value.len) {
			return false
		}

		a_symbol: Symbol
		b_symbol: Symbol
		ok: bool

		set_ast_package_from_symbol_scoped(ast_context, a)

		a_symbol, ok = resolve_type_expression(ast_context, a_value.expr)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, b)

		b_symbol, ok = resolve_type_expression(ast_context, b_value.expr)

		if !ok {
			return false
		}

		return is_symbol_same_typed(ast_context, a_symbol, b_symbol)
	case SymbolMultiPointerValue:
		b_value := b.value.(SymbolMultiPointerValue)

		a_symbol: Symbol
		b_symbol: Symbol
		ok: bool

		set_ast_package_from_symbol_scoped(ast_context, a)

		a_symbol, ok = resolve_type_expression(ast_context, a_value.expr)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, b)

		b_symbol, ok = resolve_type_expression(ast_context, b_value.expr)

		if !ok {
			return false
		}

		return is_symbol_same_typed(ast_context, a_symbol, b_symbol)
	case SymbolDynamicArrayValue:
		b_value := b.value.(SymbolDynamicArrayValue)

		a_symbol: Symbol
		b_symbol: Symbol
		ok: bool

		set_ast_package_from_symbol_scoped(ast_context, a)

		a_symbol, ok = resolve_type_expression(ast_context, a_value.expr)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, b)

		b_symbol, ok = resolve_type_expression(ast_context, b_value.expr)

		if !ok {
			return false
		}

		a_is_soa := .Soa in a_symbol.flags
		b_is_soa := .Soa in a_symbol.flags

		if a_is_soa != b_is_soa {
			return false
		}

		a_is_fix_cap := a_value.cap != nil
		b_is_fix_cap := b_value.cap != nil

		if a_is_fix_cap != b_is_fix_cap {
			return false
		}

		if !a_is_fix_cap {
			return is_symbol_same_typed(ast_context, a_symbol, b_symbol)
		}

		return are_same_size(ast_context, a_value.cap, b_value.cap)

	case SymbolMapValue:
		b_value := b.value.(SymbolMapValue)

		a_key_symbol: Symbol
		b_key_symbol: Symbol
		a_value_symbol: Symbol
		b_value_symbol: Symbol
		ok: bool

		set_ast_package_from_symbol_scoped(ast_context, a)

		a_key_symbol, ok = resolve_type_expression(ast_context, a_value.key)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, b)

		b_key_symbol, ok = resolve_type_expression(ast_context, b_value.key)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, a)


		a_value_symbol, ok = resolve_type_expression(ast_context, a_value.value)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, b)

		b_value_symbol, ok = resolve_type_expression(ast_context, b_value.value)

		if !ok {
			return false
		}

		return(
			is_symbol_same_typed(ast_context, a_key_symbol, b_key_symbol) &&
			is_symbol_same_typed(ast_context, a_value_symbol, b_value_symbol) \
		)
	case SymbolMatrixValue:
		b_value := b.value.(SymbolMatrixValue)
		if !are_same_size(ast_context, a_value.x, b_value.x) {
			return false
		}

		if !are_same_size(ast_context, a_value.y, b_value.y) {
			return false
		}

		a_symbol: Symbol
		b_symbol: Symbol
		ok: bool

		set_ast_package_from_symbol_scoped(ast_context, a)

		a_symbol, ok = resolve_type_expression(ast_context, a_value.expr)

		if !ok {
			return false
		}

		set_ast_package_from_symbol_scoped(ast_context, b)

		b_symbol, ok = resolve_type_expression(ast_context, b_value.expr)

		if !ok {
			return false
		}

		return is_symbol_same_typed(ast_context, a_symbol, b_symbol)
	}

	return false
}

are_same_size :: proc(ast_context: ^AstContext, a, b: ^ast.Expr) -> bool {
	if a_symbol, ok := resolve_type_expression(ast_context, a); ok {
		if b_symbol, ok := resolve_type_expression(ast_context, b); ok {
			if _, ok := a_symbol.value.(SymbolPolyTypeValue); ok {
				return true
			}
			if _, ok := b_symbol.value.(SymbolPolyTypeValue); ok {
				return true
			}
			if a_len, ok := a_symbol.value.(SymbolUntypedValue); ok && a_len.type == .Integer {
				if b_len, ok := b_symbol.value.(SymbolUntypedValue); ok && b_len.type == .Integer {
					return a_len.tok.text == b_len.tok.text
				}
			}
		}
	}
	return false
}

get_field_list_name_index :: proc(name: string, field_list: []^ast.Field) -> (int, bool) {
	for field, i in field_list {
		for field_name in field.names {
			if ident, ok := field_name.derived.(^ast.Ident); ok {
				if name == ident.name {
					return i, true
				}
			}
		}
	}

	return 0, false
}

get_field_list_type_at_index :: proc(fields: []^ast.Field, index: int) -> (^ast.Expr, bool) {
	count := 0
	for field in fields {
		count += len(field.names)
		if index < count {
			if field.type == nil {
				return field.default_value, true
			}
			return field.type, true
		}
	}

	return nil, false
}

get_unnamed_arg_count :: proc(args: []^ast.Expr) -> int {
	total := 0
	for arg in args {
		if field, is_field := arg.derived.(^ast.Field_Value); !is_field {
			total += 1
		}
	}
	return total
}

Candidate :: struct {
	symbol:           Symbol,
	score:            int,
	missing_required: int,
}

get_top_candiate :: proc(candidates: []Candidate) -> (Candidate, bool) {
	if len(candidates) == 0 {
		return {}, false
	}

	top := candidates[0]
	for candidate in candidates {
		if candidate.score < top.score {
			top = candidate
		}
	}
	return top, true
}


should_resolve_all_proc_overload_possibilities :: proc(ast_context: ^AstContext, call_expr: ^ast.Call_Expr) -> bool {
	// TODO: We need a better way to handle this
	if ast_context.resolve_specific_overload {
		return false
	}

	if ast_context.resolving_locals {
		return false
	}

	return ast_context.position_hint == .Completion || ast_context.position_hint == .SignatureHelp || call_expr == nil
}

CallArg :: struct {
	symbol:            Symbol,
	implicit_selector: ^ast.Implicit_Selector_Expr,
	value_expr:        ^ast.Expr,
	name:              string,
	named:             bool,
	is_nil:            bool,
	bad_expr:          bool,
	has_symbol:        bool,
	is_constant:       bool,
	is_poly_type:      bool,
}

@(private = "file")
strip_call_wrappers :: proc(expr: ^ast.Expr) -> (inner: ^ast.Expr, drop_optional_ok: bool) {
	inner = expr
	loop: for inner != nil {
		#partial switch v in inner.derived {
		case ^ast.Paren_Expr:
			inner = v.expr
			continue loop
		case ^ast.Or_Return_Expr:
			inner = v.expr
			drop_optional_ok = true
			continue loop
		case ^ast.Or_Branch_Expr:
			inner = v.expr
			drop_optional_ok = true
			continue loop
		}
		break loop
	}
	return
}

@(private = "file")
is_bool_type_expr :: proc(ast_context: ^AstContext, expr: ^ast.Expr) -> bool {
	symbol, ok := resolve_call_arg_type_expression(ast_context, expr)
	if !ok {
		return false
	}
	basic, is_basic := symbol.value.(SymbolBasicValue)
	if !is_basic || basic.ident == nil {
		return false
	}
	return basic.ident.name == "bool"
}

@(private = "file")
make_call_arg_from_type_expr :: proc(ast_context: ^AstContext, expr: ^ast.Expr) -> (CallArg, bool) {
	call_arg := CallArg {
		value_expr = expr,
	}
	if expr == nil {
		return call_arg, false
	}
	symbol, ok := resolve_call_arg_type_expression(ast_context, expr)
	if !ok {
		return call_arg, false
	}
	call_arg.symbol = symbol
	call_arg.has_symbol = true
	call_arg.is_constant = symbol.type == .Constant && !(.Mutable in symbol.flags)
	if _, is_poly := symbol.value.(SymbolPolyTypeValue); is_poly {
		call_arg.is_poly_type = true
	}
	return call_arg, true
}

@(private = "file")
append_call_result_args :: proc(
	ast_context: ^AstContext,
	result_types: []^ast.Expr,
	named: bool,
	name: string,
	value_expr: ^ast.Expr,
	results: ^[dynamic]CallArg,
) -> bool {
	for result_type in result_types {
		call_arg, ok := make_call_arg_from_type_expr(ast_context, result_type)
		if !ok {
			return false
		}
		if named {
			call_arg.named = true
			call_arg.name = name
			call_arg.value_expr = value_expr
		}
		append(results, call_arg)
	}
	return true
}

// Returns false if any of the arguments fail to resolve
expand_call_args :: proc(ast_context: ^AstContext, call: ^ast.Call_Expr) -> ([]CallArg, bool) {
	old_current_package := ast_context.current_package
	defer {
		ast_context.current_package = old_current_package
	}

	results := make([dynamic]CallArg, context.temp_allocator)
	if call == nil {
		return results[:], true
	}

	used_named := false
	append_arg :: proc(
		ast_context: ^AstContext,
		arg: ^ast.Expr,
		results: ^[dynamic]CallArg,
		used_named: ^bool,
	) -> bool {
		ast_context.use_locals = true

		call_arg := CallArg {
			value_expr = arg,
		}

		if _, ok := arg.derived.(^ast.Bad_Expr); ok {
			call_arg.bad_expr = true
			append(results, call_arg)
			return true
		}

		//named parameter
		if field, ok := arg.derived.(^ast.Field_Value); ok {
			call_arg.named = true
			call_arg.value_expr = field.value
			used_named^ = true

			if ident, ok := field.field.derived.(^ast.Ident); ok {
				call_arg.name = ident.name
			}
		} else if used_named^ {
			log.error("Expected name parameter after starting named parmeter phase")
			return false
		}

		if _, ok := call_arg.value_expr.derived.(^ast.Bad_Expr); ok {
			call_arg.bad_expr = true
			append(results, call_arg)
			return true
		}

		if ident, ok := call_arg.value_expr.derived.(^ast.Ident); ok && ident.name == "nil" {
			call_arg.is_nil = true
			append(results, call_arg)
			return true
		} else if implicit, ok := call_arg.value_expr.derived.(^ast.Implicit_Selector_Expr); ok {
			call_arg.implicit_selector = implicit
			append(results, call_arg)
			return true
		} else if comp_lit, ok := call_arg.value_expr.derived.(^ast.Comp_Lit); ok && comp_lit.type == nil {
			append(results, call_arg)
			return true
		}

		inner, drop_optional_ok := strip_call_wrappers(call_arg.value_expr)

		if call_expr, is_call := inner.derived.(^ast.Call_Expr); is_call {
			symbol, ok := resolve_call_arg_type_expression(ast_context, inner)
			if !ok {
				return false
			}
			if _, is_proc := symbol.value.(SymbolProcedureValue); is_proc {
				result_types := get_proc_return_types(ast_context, symbol, call_expr, true)
				if drop_optional_ok && len(result_types) >= 2 &&
				   is_bool_type_expr(ast_context, result_types[len(result_types) - 1]) {
					result_types = result_types[:len(result_types) - 1]
				}
				if len(result_types) == 0 {
					return false
				}
				if call_arg.named && len(result_types) != 1 {
					return false
				}
				return append_call_result_args(
					ast_context,
					result_types,
					call_arg.named,
					call_arg.name,
					call_arg.value_expr,
					results,
				)
			}

			call_arg.symbol = symbol
			call_arg.has_symbol = true
			call_arg.is_constant = symbol.type == .Constant && !(.Mutable in symbol.flags)
			if _, is_poly := symbol.value.(SymbolPolyTypeValue); is_poly {
				call_arg.is_poly_type = true
			}
			append(results, call_arg)
			return true
		}

		if selector_call, is_selector_call := inner.derived.(^ast.Selector_Call_Expr); is_selector_call {
			selector := Symbol{}
			old_use_locals := ast_context.use_locals
			ast_context.use_locals = true
			selector_ok := internal_resolve_type_expression(ast_context, selector_call.expr, &selector)
			ast_context.use_locals = old_use_locals

			if selector_ok {
				if _, is_proc := selector.value.(SymbolProcedureValue); is_proc {
					result_types := get_proc_return_types(ast_context, selector, selector_call.call, true)
					if drop_optional_ok && len(result_types) >= 2 &&
					   is_bool_type_expr(ast_context, result_types[len(result_types) - 1]) {
						result_types = result_types[:len(result_types) - 1]
					}
					if len(result_types) == 0 {
						return false
					}
					if call_arg.named && len(result_types) != 1 {
						return false
					}
					return append_call_result_args(
						ast_context,
						result_types,
						call_arg.named,
						call_arg.name,
						call_arg.value_expr,
						results,
					)
				}
			}
		}

		if symbol, ok := resolve_call_arg_type_expression(ast_context, call_arg.value_expr); ok {
			call_arg.symbol = symbol
			call_arg.has_symbol = true
			call_arg.is_constant = symbol.type == .Constant && !(.Mutable in symbol.flags)
			if _, ok := symbol.value.(SymbolPolyTypeValue); ok {
				call_arg.is_poly_type = true
			}
			append(results, call_arg)
			return true
		}
		return false
	}

	all_valid := true
	for arg in call.args {
		reset_ast_context(ast_context)
		ast_context.current_package = ast_context.document_package
		if !append_arg(ast_context, arg, &results, &used_named) {
			all_valid = false
			append(&results, CallArg{})
		}
	}

	return results[:], all_valid
}

untyped_basic_match_score :: proc(
	value: SymbolUntypedValue,
	expected: Symbol,
) -> (
	score: int,
	compatible: bool,
	handled: bool,
) {

	basic := expected.value.(SymbolBasicValue) or_return
	name := basic.ident.name

	handled = true
	
	// odinfmt: disable
	switch name {
	case "bool", "b8", "b16", "b32", "b64":
		if value.type == .Bool {
			score = 1 if name != "bool" else 0
		} else {
			return
		}
	case "int",  "i8", "i16", "i32", "i64", "i128",
	     "uint", "u8", "u16", "u32", "u64", "u128", "uintptr",
	     "i16le", "i32le", "i64le", "i128le", "u16le", "u32le", "u64le", "u128le",
	     "i16be", "i32be", "i64be", "i128be", "u16be", "u32be", "u64be", "u128be",
	     "rune":
		if value.type == .Integer {
			score = 1 if name != "int" else 0

			n := strconv.parse_i128(value.tok.text) or_return
			valid := true
			switch name {
			case "u8":  valid = n >= i128(min(u8))  && n <= i128(max(u8))
			case "i8":  valid = n >= i128(min(i8))  && n <= i128(max(i8))
			case "u16": valid = n >= i128(min(u16)) && n <= i128(max(u16))
			case "i16": valid = n >= i128(min(i16)) && n <= i128(max(i16))
			case "u32": valid = n >= i128(min(u32)) && n <= i128(max(u32))
			case "i32": valid = n >= i128(min(i32)) && n <= i128(max(i32))
			case "u64": valid = n >= i128(min(u64)) && n <= i128(max(u64))
			case "i64": valid = n >= i128(min(i64)) && n <= i128(max(i64))
			}
			if !valid {
				return
			}
		} else if value.type == .Rune {
			score = 1 if name != "rune" else 0
		} else {
			return
		}
	case "f16",   "f32",   "f64",
	     "f16le", "f32le", "f64le",
	     "f16be", "f32be", "f64be":
		if value.type == .Float {
			score = 1 if name != "f64" else 0
		} else if value.type == .Integer {
			score = 2
		} else {
			return
		}
	case "string", "cstring":
		if value.type == .String {
			score = 1 if name != "string" else 0
		} else {
			return
		}
	case "complex32", "complex64", "complex128",
	     "quaternion64", "quaternion128", "quaternion256":
		if value.type == .Complex {
			score = 1 if strings.has_prefix(name, "quaternion") else 0
		} else if value.type == .Quaternion {
			score = 1 if name != "quaternion64" else 0
		} else {
			return
		}
	case:
		return
	}
	// odinfmt: enable

	return score, true, true
}

proc_field_type_for_call :: proc(field: ^ast.Field) -> (type: ^ast.Expr, ok: bool) #optional_ok {
	if field == nil {
		return nil, false
	}
	if field.type != nil {
		if ellipsis, ok := field.type.derived.(^ast.Ellipsis); ok {
			return ellipsis.expr, true
		}
		return field.type, false
	}
	return field.default_value, false
}

proc_field_from_list_at :: proc(fields: []^ast.Field, index: int) -> (field: ^ast.Field, ok: bool) #optional_ok {
	current := 0
	for field in fields {
		count := max(1, len(field.names))
		if index < current + count {
			return field, true
		}
		current += count
	}
	return nil, false
}

get_proc_return_type_from_index :: proc(fields: []^ast.Field, index: int) -> (type: ^ast.Expr, ok: bool) #optional_ok {
	field := proc_field_from_list_at(fields, index) or_return
	return proc_field_type_for_call(field)
}

proc_has_variadic_arg :: proc(procedure: SymbolProcedureValue) -> bool {
	for field in procedure.arg_types {
		if field.type != nil {
			if _, ok := field.type.derived.(^ast.Ellipsis); ok {
				return true
			}
		}
	}
	return false
}

proc_total_arg_count :: proc(procedure: SymbolProcedureValue) -> int {
	total := 0
	for field in procedure.arg_types {
		count := max(1, len(field.names))
		total += count
	}
	return total
}

proc_has_value_poly_arg :: proc(procedure: SymbolProcedureValue) -> bool {
	for field in procedure.orig_arg_types {
		for name in field.names {
			_ = name.derived.(^ast.Poly_Type) or_continue
			if field.type == nil {
				return true
			}
			if _, is_type_parameter := field.type.derived.(^ast.Typeid_Type); !is_type_parameter {
				return true
			}
		}
	}
	return false
}

proc_arg_is_value_poly :: proc(procedure: SymbolProcedureValue, index: int) -> bool {
	if index < 0 || index >= len(procedure.orig_arg_types) {
		return false
	}
	for name in procedure.orig_arg_types[index].names {
		_ = name.derived.(^ast.Poly_Type) or_continue
		if procedure.orig_arg_types[index].type == nil {
			return true
		}
		if _, is_type_parameter := procedure.orig_arg_types[index].type.derived.(^ast.Typeid_Type);
		   !is_type_parameter {
			return true
		}
	}
	return false
}

proc_has_type_poly_arg :: proc(procedure: SymbolProcedureValue) -> bool {
	for field in procedure.orig_arg_types {
		if expr_contains_poly(field.type) {
			return true
		}
	}
	return false
}

proc_unconstrained_poly_arg_count :: proc(procedure: SymbolProcedureValue) -> int {
	count := 0
	for field in procedure.orig_arg_types {
		if !expr_contains_poly(field.type) {
			continue
		}
		if field.type != nil {
			if poly, is_poly := field.type.derived.(^ast.Poly_Type); is_poly && poly.specialization != nil {
				continue
			}
		}
		count += 1
	}
	return count
}

proc_symbols_compatible :: proc(ast_context: ^AstContext, actual, expected: Symbol) -> bool {

	a := actual.value.(SymbolProcedureValue) or_return
	b := expected.value.(SymbolProcedureValue) or_return

	a_args := get_proc_arg_count(a)
	b_args := get_proc_arg_count(b)
	if a_args != b_args {
		return false
	}

	for i in 0 ..< a_args {
		af := get_proc_arg_type_from_index(a, i) or_continue
		bf := get_proc_arg_type_from_index(b, i) or_continue
		at := proc_field_type_for_call(af)
		bt := proc_field_type_for_call(bf)
		if expr_contains_poly(at) || expr_contains_poly(bt) {
			continue
		}

		as := resolve_type_expression(ast_context, at) or_continue
		bs := resolve_type_expression(ast_context, bt) or_continue

		if av, ok := as.value.(SymbolProcedureValue); ok {
			if bv, ok := bs.value.(SymbolProcedureValue);
			   !ok || !proc_symbols_compatible(ast_context, Symbol{value = av}, Symbol{value = bv}) {
				return false
			}
		} else if !is_symbol_same_typed(ast_context, as, bs) {
			return false
		}
	}

	a_returns := get_proc_return_value_count(a.return_types)
	b_returns := get_proc_return_value_count(b.return_types)
	if a_returns != b_returns {
		return false
	}
	for i := 0; i < a_returns; i += 1 {
		at := get_proc_return_type_from_index(a.return_types, i)
		bt := get_proc_return_type_from_index(b.return_types, i)
		if expr_contains_poly(at) || expr_contains_poly(bt) {
			continue
		}
		as, aok := resolve_type_expression(ast_context, at)
		bs, bok := resolve_type_expression(ast_context, bt)
		if !aok || !bok || !is_symbol_same_typed(ast_context, as, bs) {
			return false
		}
	}

	return true
}

@(private = "file")
Proc_Param_Slot :: struct {
	field:        ^ast.Field,
	orig_field:   ^ast.Field,
	name:         string,
	field_index:  int,
	is_variadic:  bool,
	has_default:  bool,
}

@(private = "file")
proc_param_slots :: proc(procedure: SymbolProcedureValue) -> []Proc_Param_Slot {
	slots := make([dynamic]Proc_Param_Slot, context.temp_allocator)
	for field, field_index in procedure.arg_types {
		if field == nil {
			continue
		}
		orig_field := field
		if field_index < len(procedure.orig_arg_types) && procedure.orig_arg_types[field_index] != nil {
			orig_field = procedure.orig_arg_types[field_index]
		}
		is_variadic := false
		if field.type != nil {
			if _, ok := field.type.derived.(^ast.Ellipsis); ok {
				is_variadic = true
			}
		}
		has_default := field.default_value != nil
		slot_count := max(1, len(field.names))
		for j in 0 ..< slot_count {
			name := ""
			if j < len(field.names) {
				if ident, ok := field.names[j].derived.(^ast.Ident); ok {
					name = ident.name
				}
			}
			append(
				&slots,
				Proc_Param_Slot {
					field = field,
					orig_field = orig_field,
					name = name,
					field_index = field_index,
					is_variadic = is_variadic,
					has_default = has_default,
				},
			)
		}
	}
	return slots[:]
}

@(private = "file")
proc_param_slot_index_by_name :: proc(slots: []Proc_Param_Slot, name: string) -> (int, bool) {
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
match_call_arg_to_proc_param :: proc(
	ast_context: ^AstContext,
	procedure: SymbolProcedureValue,
	slot: Proc_Param_Slot,
	call_arg: CallArg,
	expected_expr: ^ast.Expr,
	candidate: ^Candidate,
) -> bool {
	if call_arg.bad_expr {
		return true
	}
	if call_arg.is_poly_type {
		return true
	}
	if !call_arg.has_symbol && call_arg.implicit_selector == nil && !call_arg.is_nil {
		return true
	}

	if proc_arg_is_value_poly(procedure, slot.field_index) && !call_arg.is_constant {
		return false
	}

	arg_symbol := resolve_call_arg_type_expression(ast_context, expected_expr) or_return

	// TODO: check intrinsics for parapoly types?
	if _, is_poly := arg_symbol.value.(SymbolPolyTypeValue); is_poly {
		candidate.score += 1
		return true
	}

	if call_arg.implicit_selector != nil {
		if call_arg.implicit_selector.field.name == "_" {
			return true
		}
		if value, ok := arg_symbol.value.(SymbolEnumValue); ok {
			for name in value.names {
				if call_arg.implicit_selector.field.name == name {
					return true
				}
			}
		}
		return false
	}

	if call_arg.is_nil {
		return is_valid_nil_symbol(arg_symbol)
	}

	if untyped, is_untyped := call_arg.symbol.value.(SymbolUntypedValue); is_untyped {
		literal_score, compatible, handled := untyped_basic_match_score(untyped, arg_symbol)
		if handled {
			if !compatible {
				return false
			}
			candidate.score += literal_score
			return true
		}
	}

	if !is_symbol_same_typed(ast_context, call_arg.symbol, arg_symbol, slot.field.flags) {
		if _, actual_is_proc := call_arg.symbol.value.(SymbolProcedureValue); actual_is_proc {
			if _, expected_is_proc := arg_symbol.value.(SymbolProcedureValue); expected_is_proc {
				if proc_symbols_compatible(ast_context, call_arg.symbol, arg_symbol) {
					return true
				}
			}
		}

		found := false
		// Are we a union variant
		if value, ok := arg_symbol.value.(SymbolUnionValue); ok {
			for variant in value.types {
				symbol, ok := resolve_type_expression(ast_context, variant)
				if !ok {
					continue
				}
				if is_symbol_same_typed(ast_context, call_arg.symbol, symbol, slot.field.flags) {
					// matching union types are a low priority
					candidate.score = 1000000
					found = true
					break
				}
			}
		}

		// Do we contain a using that matches
		if value, ok := call_arg.symbol.value.(SymbolStructValue); ok {
			using_score := 1000000
			for k in value.usings {
				symbol, resolved := resolve_type_expression(ast_context, value.types[k])
				if !resolved {
					continue
				}

				// foo :: proc (bar: ^Bar)       — level 1 (arg_symbol)
				// baz: struct {using bar: ^Bar} — level 1 (symbol)
				// foo(&baz)                     — level 1 (call_arg.symbol)
				if is_symbol_same_typed(ast_context, symbol, arg_symbol, slot.field.flags) {
					using_score = min(k, using_score)
					found = true
					continue
				}

				// foo :: proc (bar: ^Bar)      — level 1 (arg_symbol)
				// baz: struct {using bar: Bar} — level 0 (symbol)
				// foo(&baz)                    — level 1 (call_arg.symbol)
				if call_arg.symbol.pointers != symbol.pointers {
					symbol.pointers = call_arg.symbol.pointers
					if is_symbol_same_typed(ast_context, symbol, arg_symbol, slot.field.flags) {
						using_score = min(k, using_score)
						found = true
					}
				}
			}
			candidate.score = using_score
		}

		if !found {
			// If still not found, resolve to the base type and see if it matches
			orig_arg: ^ast.Expr = nil
			if slot.orig_field != nil {
				orig_arg = slot.orig_field.type
				if orig_arg == nil {
					orig_arg = slot.orig_field.default_value
				}
			}
			bypass_distinct := expr_contains_poly(orig_arg)
			resolved_call_arg := resolve_base_symbol(ast_context, call_arg.symbol, bypass_distinct)
			resolved_expected_arg := resolve_base_symbol(ast_context, arg_symbol)
			resolved_call_arg.pointers = call_arg.symbol.pointers
			resolved_expected_arg.pointers = arg_symbol.pointers
			if !is_symbol_same_typed(
				ast_context,
				resolved_call_arg,
				resolved_expected_arg,
				slot.field.flags,
			) {
				return false
			}

			candidate.score += 1
		}
	}

	return true
}

/*
	Figure out which function the call expression is using out of the list from proc group
*/
resolve_function_overload :: proc(ast_context: ^AstContext, group: ^ast.Proc_Group) -> (Symbol, bool) {
	old_overloading := ast_context.overloading
	ast_context.overloading = true
	defer {
		ast_context.overloading = old_overloading
	}

	call_expr := ast_context.call
	if call_expr == nil || len(call_expr.args) == 0 {
		ast_context.overloading = false
	} else if call_expr != nil {
		// Due to some infinite loops with resolving symbols, we add an explicit cache for this function.
		// We may want to expand this in the future.
		//
		// See https://github.com/DanielGavin/ols/issues/1182
		if result, ok := check_call_expr_cache(ast_context, call_expr); ok {
			return result.symbol, result.ok
		}
		ast_context.call_expr_recursion_cache[cast(rawptr)call_expr] = {}
	}

	resolve_all_possibilities := should_resolve_all_proc_overload_possibilities(ast_context, call_expr)

	candidates := make([dynamic]Candidate, context.temp_allocator)
	call_args, ok := expand_call_args(ast_context, call_expr)
	if !ok {
		return {}, false
	}

	if !resolve_all_possibilities {
		for arg in call_args {
			if arg.is_poly_type {
				resolve_all_possibilities = true
				break
			}
		}
	}

	vari_expand := call_expr != nil && call_expr.ellipsis.pos.line != 0

	positional_indices := make([dynamic]int, context.temp_allocator)
	named_indices := make([dynamic]int, context.temp_allocator)
	for call_arg, arg_index in call_args {
		if call_arg.named {
			append(&named_indices, arg_index)
		} else {
			append(&positional_indices, arg_index)
		}
	}

	args: for arg_expr in group.args {
		expr := arg_expr
		// quick fix for evaluating where exprs with the map overloads
		if where_expr, ok := arg_expr.derived.(^ast.Binary_Expr); ok && where_expr.op.kind == .Where {
			expr = where_expr.left
		}

		f := Symbol{}
		internal_resolve_type_expression(ast_context, expr, &f) or_continue

		candidate := Candidate {
			symbol = f,
			score  = 0,
		}
		if call_expr == nil || (resolve_all_possibilities && len(call_args) == 0) {
			append(&candidates, candidate)
			continue
		}
		if procedure, ok := f.value.(SymbolProcedureValue); ok {
			slots := proc_param_slots(procedure)
			variadic_index := -1
			for slot, slot_index in slots {
				if slot.is_variadic {
					variadic_index = slot_index
					break
				}
			}

			assigned := make([]int, len(slots), context.temp_allocator)
			for slot_index in 0 ..< len(assigned) {
				assigned[slot_index] = -1
			}
			variadic_operands := make([dynamic]int, context.temp_allocator)
			named_variadic := false
			valid := true

			if variadic_index < 0 {
				if vari_expand {
					valid = false
				} else if !resolve_all_possibilities && len(positional_indices) > len(slots) {
					valid = false
				} else {
					count := min(len(positional_indices), len(slots))
					for j in 0 ..< count {
						assigned[j] = positional_indices[j]
					}
				}
			} else {
				fixed_count := min(len(positional_indices), variadic_index)
				for j in 0 ..< fixed_count {
					assigned[j] = positional_indices[j]
				}
				for j in fixed_count ..< len(positional_indices) {
					append(&variadic_operands, positional_indices[j])
				}
			}

			if valid {
				for arg_index in named_indices {
					call_arg := call_args[arg_index]
					if call_arg.bad_expr {
						continue
					}
					slot_index, found := proc_param_slot_index_by_name(slots, call_arg.name)
					if !found {
						valid = false
						break
					}
					if assigned[slot_index] != -1 {
						valid = false
						break
					}
					assigned[slot_index] = arg_index
					if slots[slot_index].is_variadic {
						named_variadic = true
						if len(variadic_operands) > 0 {
							valid = false
							break
						}
					}
				}
			}

			if valid && variadic_index >= 0 && !named_variadic && vari_expand {
				if len(variadic_operands) != 1 {
					valid = false
				}
			}

			if !valid {
				continue
			}

			defaulted_count := 0
			variadic_supplied := false

			for slot, slot_index in slots {
				ast_context.use_locals = true
				if slot.is_variadic {
					if named_variadic {
						arg_index := assigned[slot_index]
						if arg_index < 0 || arg_index >= len(call_args) {
							valid = false
							break
						}
						variadic_supplied = true
						if !match_call_arg_to_proc_param(
							ast_context,
							procedure,
							slot,
							call_args[arg_index],
							slot.field.type,
							&candidate,
						) {
							valid = false
							break
						}
					} else if vari_expand {
						if len(variadic_operands) == 1 {
							variadic_supplied = true
							if !match_call_arg_to_proc_param(
								ast_context,
								procedure,
								slot,
								call_args[variadic_operands[0]],
								slot.field.type,
								&candidate,
							) {
								valid = false
								break
							}
						}
					} else if len(variadic_operands) > 0 {
						variadic_supplied = true
						expected_expr, _ := proc_field_type_for_call(slot.field)
						for arg_index in variadic_operands {
							if !match_call_arg_to_proc_param(
								ast_context,
								procedure,
								slot,
								call_args[arg_index],
								expected_expr,
								&candidate,
							) {
								valid = false
								break
							}
						}
						if !valid {
							break
						}
					}
					continue
				}

				arg_index := assigned[slot_index]
				if arg_index >= 0 {
					expected_expr, _ := proc_field_type_for_call(slot.field)
					if !match_call_arg_to_proc_param(
						ast_context,
						procedure,
						slot,
						call_args[arg_index],
						expected_expr,
						&candidate,
					) {
						valid = false
						break
					}
				} else if slot.has_default {
					defaulted_count += 1
				} else {
					// Keep the candidate as a best-effort fallback for incomplete calls
					// (e.g. completion inside a named call argument), but rank any complete
					// candidate ahead of it.
					candidate.missing_required += 1
					defaulted_count += 1
				}
			}

			if !valid {
				continue
			}

			variadic_empty := variadic_index >= 0 && !variadic_supplied
			penalty_units := defaulted_count + (variadic_empty ? 1 : 0)
			candidate.score += penalty_units * 100
			if variadic_empty {
				candidate.score += 1
			}

			// Keep polymorphic tie-breaks small
			// Match quality and arity must remain dominant
			if proc_has_value_poly_arg(procedure) {
				candidate.score -= 2
			} else if proc_has_type_poly_arg(procedure) {
				candidate.score += proc_unconstrained_poly_arg_count(procedure)
				// Concrete > specialized generic > unconstrained generic
				candidate.score += 1
			}

			append(&candidates, candidate)
		}
	}

	get_candidate_symbol :: proc(candidates: []Candidate, resolve_all_possibilities: bool) -> (Symbol, bool) {
		if candidate, ok := get_top_candiate(candidates); ok {
			if !resolve_all_possibilities {
				return candidate.symbol, true
			} else if len(candidates) > 1 {
				symbols := make([dynamic]Symbol, context.temp_allocator)
				for c in candidates {
					append(&symbols, c.symbol)
				}
				return Symbol {
						type = candidate.symbol.type,
						name = candidate.symbol.name,
						pkg = candidate.symbol.pkg,
						uri = candidate.symbol.uri,
						value = SymbolAggregateValue{symbols = symbols[:]},
					},
					true
			} else if len(candidates) == 1 {
				return candidate.symbol, true
			}
		}
		return {}, false
	}

	selected_candidates := candidates[:]
	if !resolve_all_possibilities {
		has_complete := false
		for candidate in candidates {
			if candidate.missing_required == 0 {
				has_complete = true
				break
			}
		}
		if has_complete {
			filtered := make([dynamic]Candidate, context.temp_allocator)
			for candidate in candidates {
				if candidate.missing_required == 0 {
					append(&filtered, candidate)
				}
			}
			selected_candidates = filtered[:]
		}
	}

	symbol, ok_canidate := get_candidate_symbol(selected_candidates, resolve_all_possibilities)
	if call_expr != nil {
		ast_context.call_expr_recursion_cache[cast(rawptr)call_expr] = SymbolResult {
			symbol = symbol,
			ok     = ok_canidate,
		}
	}
	return symbol, ok_canidate
}

resolve_call_arg_type_expression :: proc(ast_context: ^AstContext, node: ^ast.Expr) -> (Symbol, bool) {
	old_current_package := ast_context.current_package
	old_use_locals := ast_context.use_locals
	ast_context.current_package = ast_context.document_package
	ast_context.use_locals = true
	defer {
		ast_context.current_package = old_current_package
		ast_context.use_locals = old_use_locals
	}

	return resolve_type_expression(ast_context, node)
}

resolve_basic_lit :: proc(ast_context: ^AstContext, basic_lit: ast.Basic_Lit) -> (Symbol, bool) {
	symbol := Symbol {
		type = .Constant,
	}

	value: SymbolUntypedValue

	value.tok = basic_lit.tok

	if len(basic_lit.tok.text) == 0 {
		return {}, false
	}

	#partial switch basic_lit.tok.kind {
	case .Integer:
		value.type = .Integer
	case .Float:
		value.type = .Float
	case .Imag:
		if v, ok := strconv.parse_complex64(basic_lit.tok.text); ok {
			value.type = .Complex
		} else {
			value.type = .Quaternion
		}
	case .Rune:
		value.type = .Rune
	case:
		if v, ok := strconv.parse_int(basic_lit.tok.text); ok {
			value.type = .Integer
		} else if v, ok := strconv.parse_bool(basic_lit.tok.text); ok {
			value.type = .Bool
		} else if v, ok := strconv.parse_f64(basic_lit.tok.text); ok {
			value.type = .Float
		} else {
			value.type = .String
		}
	}

	symbol.pkg = ast_context.current_package
	symbol.value = value

	return symbol, true
}

resolve_basic_directive :: proc(
	ast_context: ^AstContext,
	directive: ast.Basic_Directive,
	a := #caller_location,
) -> (
	Symbol,
	bool,
) {
	switch directive.name {
	case "caller_location":
		ident := new_type(ast.Ident, directive.pos, directive.end, ast_context.allocator)
		ident.name = "Source_Code_Location"
		set_ast_package_set_scoped(ast_context, ast_context.document_package)
		return internal_resolve_type_identifier(ast_context, ident^)
	}

	return {}, false
}

// Gets the return type of the proc.
// Requires the underlying call expression to handle some builtin procs
get_proc_return_types :: proc(
	ast_context: ^AstContext,
	symbol: Symbol,
	call: ^ast.Call_Expr,
	is_mutable: bool,
) -> []^ast.Expr {

	spall.trace(#procedure, symbol.name)

	return_types := make([dynamic]^ast.Expr, context.temp_allocator)
	if ret, ok := check_builtin_proc_return_type(ast_context, symbol, call, is_mutable); ok {
		appended := false
		if call, ok := ret.derived.(^ast.Call_Expr); ok {
			symbol := Symbol{}
			if ok := internal_resolve_type_expression(ast_context, call.expr, &symbol); ok {
				if _, is_basic_type := symbol.value.(SymbolBasicValue); is_basic_type {
					ret = call.expr
				} else {
					return get_proc_return_types(ast_context, symbol, call, true)
				}
			}
		}
		append(&return_types, ret)
	} else if v, ok := symbol.value.(SymbolProcedureValue); ok {
		for ret in v.return_types {
			return_type := ret.type
			if return_type == nil {
				return_type = ret.default_value
			}
			if contextual_type, ok := get_objc_instancetype_return_type(ast_context, symbol, call, return_type); ok {
				return_type = contextual_type
			}

			// Need min 1 loop for when return types aren't named, and to loop correctly when we have returns
			// like -> (a, b, c: int)
			for _ in 0 ..< max(1, len(ret.names)) {
				if return_type != nil {
					append(&return_types, return_type)
				}
			}
		}
	}

	return return_types[:]
}

is_objc_intrinsics_package :: proc(pkg: string) -> bool {
	return pkg == "base/intrinsics" || strings.has_suffix(pkg, "/base/intrinsics")
}

get_imported_package :: proc(ast_context: ^AstContext, name: string) -> (string, bool) {
	if strings.contains(name, "/") {
		return name, true
	}
	for imp in ast_context.imports {
		if imp.base == name || imp.base_original == name {
			return imp.name, true
		}
	}
	return {}, false
}

lookup_objc_alias :: proc(ast_context: ^AstContext, name, pkg: string) -> (Symbol, bool) {
	symbol, ok := memory_index_lookup(&indexer.index, name, pkg)
	if !ok || should_skip_private_symbol(symbol, ast_context.document_package, ast_context.uri) {
		return {}, false
	}
	return symbol, true
}

is_objc_instancetype :: proc(ast_context: ^AstContext, expr: ^ast.Expr, pkg: string) -> bool {
	// Follow aliases directly so long chains are not limited by AstContext's deferred resolution depth.
	current_expr := expr
	current_pkg := pkg
	visited: map[string]struct{}

	for current_expr != nil {
		#partial switch v in current_expr.derived {
		case ^ast.Paren_Expr:
			current_expr = v.expr
		case ^ast.Helper_Type:
			current_expr = v.type
		case ^ast.Distinct_Type:
			return false
		case ^ast.Ident:
			if v.name == "objc_instancetype" && is_objc_intrinsics_package(current_pkg) {
				return true
			}

			if current_pkg == ast_context.document_package {
				if global, ok := ast_context.globals[v.name]; ok {
					if visited == nil {
						visited = make(map[string]struct{}, context.temp_allocator)
					}
					key := fmt.tprintf("%s\x00%s", current_pkg, v.name)
					if key in visited {
						return false
					}
					visited[key] = {}
					current_expr = global.expr
					continue
				}
			}

			symbol, found := lookup_objc_alias(ast_context, v.name, current_pkg)
			if !found || .Distinct in symbol.flags {
				return false
			}
			alias, is_alias := symbol.value.(SymbolGenericValue)
			if !is_alias {
				return false
			}
			if visited == nil {
				visited = make(map[string]struct{}, context.temp_allocator)
			}
			key := fmt.tprintf("%s\x00%s", current_pkg, v.name)
			if key in visited {
				return false
			}
			visited[key] = {}
			current_expr = alias.expr
			current_pkg = symbol.pkg
		case ^ast.Selector_Expr:
			base, is_ident := v.expr.derived.(^ast.Ident)
			if !is_ident || v.field == nil {
				return false
			}
			selector_pkg, found_package := get_imported_package(ast_context, base.name)
			if !found_package {
				return false
			}
			if v.field.name == "objc_instancetype" && is_objc_intrinsics_package(selector_pkg) {
				return true
			}

			symbol, found := lookup_objc_alias(ast_context, v.field.name, selector_pkg)
			if !found || .Distinct in symbol.flags {
				return false
			}
			alias, is_alias := symbol.value.(SymbolGenericValue)
			if !is_alias {
				return false
			}
			if visited == nil {
				visited = make(map[string]struct{}, context.temp_allocator)
			}
			key := fmt.tprintf("%s\x00%s", selector_pkg, v.field.name)
			if key in visited {
				return false
			}
			visited[key] = {}
			current_expr = alias.expr
			current_pkg = symbol.pkg
		case:
			return false
		}
	}

	return false
}

resolve_value_type_expression :: proc(ast_context: ^AstContext, expr: ^ast.Expr) -> (Symbol, bool) {
	if expr == nil {
		return {}, false
	}

	#partial switch v in expr.derived {
	case ^ast.Paren_Expr:
		return resolve_value_type_expression(ast_context, v.expr)
	case ^ast.Call_Expr:
		callee := Symbol{}
		if !internal_resolve_type_expression(ast_context, v.expr, &callee) {
			return {}, false
		}
		return_types := get_proc_return_types(ast_context, callee, v, true)
		if len(return_types) != 1 {
			return {}, false
		}
		return resolve_value_type_expression(ast_context, return_types[0])
	case ^ast.Selector_Call_Expr:
		return resolve_selector_call_expr(ast_context, v)
	}

	symbol := Symbol{}
	ok := internal_resolve_type_expression(ast_context, expr, &symbol)
	return symbol, ok
}

resolve_operand_type :: proc(ast_context: ^AstContext, expr: ^ast.Expr) -> (Symbol, bool) {
	out: Symbol
	ok := internal_resolve_type_expression(ast_context, expr, &out)
	if !ok {
		return {}, false
	}
	if call, is_call := expr.derived.(^ast.Call_Expr); is_call {
		return_types := get_proc_return_types(ast_context, out, call, true)
		if len(return_types) == 1 {
			return resolve_value_type_expression(ast_context, return_types[0])
		}
	}
	return out, true
}

get_completed_call :: proc(expr: ^ast.Expr) -> (^ast.Call_Expr, bool) {
	current := expr
	for current != nil {
		if paren, ok := current.derived.(^ast.Paren_Expr); ok {
			current = paren.expr
			continue
		}
		if call, ok := current.derived.(^ast.Call_Expr); ok {
			return call, true
		}
		if selector_call, ok := current.derived.(^ast.Selector_Call_Expr); ok {
			return selector_call.call, true
		}
		break
	}
	return nil, false
}

make_symbol_type_reference :: proc(ast_context: ^AstContext, symbol: Symbol, source: ^ast.Expr) -> ^ast.Expr {
	if symbol.name == "" {
		return nil
	}

	field := new_type(ast.Ident, source.pos, source.end, ast_context.allocator)
	field.name = symbol.name

	type_expr: ^ast.Expr = field
	// Generated nodes retain the caller's source file, so keep package references explicit.
	if symbol.pkg != "" && symbol.pkg != "$builtin" {
		base := new_type(ast.Ident, source.pos, source.end, ast_context.allocator)
		base.name = symbol.pkg

		selector := new_type(ast.Selector_Expr, source.pos, source.end, ast_context.allocator)
		selector.expr = base
		selector.field = field
		type_expr = selector
	}

	for _ in 0 ..< max(symbol.pointers, 1) {
		pointer := new_type(ast.Pointer_Type, source.pos, source.end, ast_context.allocator)
		pointer.elem = type_expr
		type_expr = pointer
	}
	return type_expr
}

get_objc_instancetype_return_type :: proc(
	ast_context: ^AstContext,
	symbol: Symbol,
	call: ^ast.Call_Expr,
	return_type: ^ast.Expr,
) -> (
	^ast.Expr,
	bool,
) {
	// Objective-C instancetype means an instance of the receiver's concrete class.
	// An inherited class method such as MetalLayer.layer() therefore returns ^MetalLayer.
	if call == nil || .ObjC not_in symbol.flags || !is_objc_instancetype(ast_context, return_type, symbol.pkg) {
		return nil, false
	}

	callee := call.expr
	for callee != nil {
		paren, is_paren := callee.derived.(^ast.Paren_Expr)
		if !is_paren {
			break
		}
		callee = paren.expr
	}
	selector, is_selector := callee.derived.(^ast.Selector_Expr)
	if !is_selector || selector.expr == nil {
		return nil, false
	}

	receiver_expr := selector.expr
	receiver, resolved := resolve_value_type_expression(ast_context, receiver_expr)
	// A receiver already on the resolution stack cannot be revisited. Peel contextual calls back
	// to their concrete receiver until a stable type can be resolved.
	for !resolved {
		receiver_call, found_call := get_completed_call(receiver_expr)
		if !found_call {
			return nil, false
		}
		receiver_callee := receiver_call.expr
		for receiver_callee != nil {
			paren, is_paren := receiver_callee.derived.(^ast.Paren_Expr)
			if !is_paren {
				break
			}
			receiver_callee = paren.expr
		}
		receiver_selector, is_selector := receiver_callee.derived.(^ast.Selector_Expr)
		if !is_selector {
			return nil, false
		}
		receiver_expr = receiver_selector.expr
		receiver, resolved = resolve_value_type_expression(ast_context, receiver_expr)
	}
	type_expr := make_symbol_type_reference(ast_context, receiver, receiver_expr)
	return type_expr, type_expr != nil
}

contextualize_objc_call_symbol :: proc(ast_context: ^AstContext, symbol: Symbol, call: ^ast.Call_Expr) -> Symbol {
	// Some requests inspect the procedure returned for a call, so expose its effective return type.
	result := symbol
	procedure, ok := symbol.value.(SymbolProcedureValue)
	if !ok || .ObjC not_in symbol.flags {
		return symbol
	}

	return_types: []^ast.Field
	changed := false
	for ret, i in procedure.return_types {
		return_type := ret.type if ret.type != nil else ret.default_value
		contextual_type, ok := get_objc_instancetype_return_type(ast_context, symbol, call, return_type)
		if !ok {
			continue
		}

		if !changed {
			return_types = make([]^ast.Field, len(procedure.return_types), ast_context.allocator)
			copy(return_types, procedure.return_types)
			changed = true
		}
		field := cast(^ast.Field)clone_type(ret, ast_context.allocator, nil)
		if ret.type != nil {
			field.type = contextual_type
		} else {
			field.default_value = contextual_type
		}
		return_types[i] = field
	}

	if changed {
		procedure.return_types = return_types
		result.value = procedure
	}
	return result
}

check_node_recursion :: proc(recursion_map: ^map[rawptr]struct{}, node: ^ast.Node) -> bool {
	raw := cast(rawptr)node

	if raw in recursion_map {
		return true
	}

	recursion_map[raw] = {}

	return false
}

check_call_expr_cache :: proc(ast_context: ^AstContext, expr: ^ast.Call_Expr) -> (SymbolResult, bool) {
	if result, ok := ast_context.call_expr_recursion_cache[cast(rawptr)expr]; ok {
		return result, ok
	}

	return {}, false
}

// Resolves the location of the underlying type of the expression
resolve_location_type_expression :: proc(ast_context: ^AstContext, node: ^ast.Expr) -> (Symbol, bool) {
	if node == nil {
		return {}, false
	}

	//Try to prevent stack overflows and prevent indexing out of bounds.
	if ast_context.deferred_count >= DeferredDepth {
		return {}, false
	}

	set_ast_package_scoped(ast_context)

	if check_node_recursion(&ast_context.recursion_map, node) {
		return {}, false
	}
	defer delete_key(&ast_context.recursion_map, node)

	#partial switch n in node.derived {
	case ^ast.Ident:
		if _, ok := keyword_map[n.name]; ok {
			return {}, true
		}
		return resolve_location_type_identifier(ast_context, n^)
	case ^ast.Basic_Lit:
		return {}, true
	case ^ast.Array_Type:
		return resolve_location_type_expression(ast_context, n.elem)
	case ^ast.Dynamic_Array_Type:
		return resolve_location_type_expression(ast_context, n.elem)
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		return resolve_location_type_expression(ast_context, n.elem)
	case ^ast.Pointer_Type:
		return resolve_location_type_expression(ast_context, n.elem)
	case ^ast.Multi_Pointer_Type:
		return resolve_location_type_expression(ast_context, n.elem)
	case ^ast.Matrix_Type:
		return resolve_location_type_expression(ast_context, n.elem)
	case ^ast.Map_Type:
		if symbol, ok := resolve_location_type_expression(ast_context, n.value); ok {
			return symbol, ok
		}
		return resolve_location_type_expression(ast_context, n.key)
	case ^ast.Comp_Lit:
		return resolve_location_type_expression(ast_context, n.type)
	}
	return resolve_type_expression(ast_context, node)
}

resolve_type_expression :: proc(ast_context: ^AstContext, node: ^ast.Expr) -> (Symbol, bool) {
	clear(&ast_context.recursion_map)
	symbol := Symbol{}
	ok := internal_resolve_type_expression(ast_context, node, &symbol)
	return symbol, ok
}

// We use an out param for the symbol in this proc due to issues with the stack size
//
// See https://github.com/odin-lang/Odin/issues/5528
internal_resolve_type_expression :: proc(ast_context: ^AstContext, node: ^ast.Expr, out: ^Symbol) -> bool {
	if node == nil {
		return false
	}

	spall.trace(#procedure)

	//Try to prevent stack overflows and prevent indexing out of bounds.
	if ast_context.deferred_count >= DeferredDepth {
		return false
	}

	set_ast_package_from_node_scoped(ast_context, node)

	if check_node_recursion(&ast_context.recursion_map, node) {
		return false
	}
	defer delete_key(&ast_context.recursion_map, node)

	ok := false

	#partial switch v in node.derived {
	case ^ast.Typeid_Type:
		ident := new_type(ast.Ident, v.pos, v.end, context.temp_allocator)
		ident.name = "typeid"
		out^, ok = make_symbol_basic_type_from_ast(ast_context, ident), true
		return ok
	case ^ast.Value_Decl:
		if v.type != nil {
			return internal_resolve_type_expression(ast_context, v.type, out)
		} else if len(v.values) > 0 {
			return internal_resolve_type_expression(ast_context, v.values[0], out)
		}
	case ^ast.Union_Type:
		out^, ok = make_symbol_union_from_ast(ast_context, v^, ast_context.field_name.name, true), true
		return ok
	case ^ast.Enum_Type:
		out^, ok = make_symbol_enum_from_ast(ast_context, v^, ast_context.field_name.name, true), true
		return ok
	case ^ast.Struct_Type:
		out^, ok = make_symbol_struct_from_ast(ast_context, v, ast_context.field_name.name, {}, true), true
		return ok
	case ^ast.Bit_Set_Type:
		out^, ok = make_symbol_bitset_from_ast(ast_context, v^, ast_context.field_name, true), true
		return ok
	case ^ast.Array_Type:
		out^, ok = make_symbol_array_from_ast(ast_context, v^, ast_context.field_name), true
		return ok
	case ^ast.Matrix_Type:
		out^, ok = make_symbol_matrix_from_ast(ast_context, v^, ast_context.field_name), true
		return ok
	case ^ast.Dynamic_Array_Type:
		out^, ok = make_symbol_dynamic_array_from_ast(ast_context, v^, ast_context.field_name), true
		return ok
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		out^, ok = make_symbol_fixed_cap_dynamic_array_from_ast(ast_context, v^, ast_context.field_name), true
		return ok
	case ^ast.Multi_Pointer_Type:
		out^, ok = make_symbol_multi_pointer_from_ast(ast_context, v^, ast_context.field_name), true
		return ok
	case ^ast.Map_Type:
		out^, ok = make_symbol_map_from_ast(ast_context, v^, ast_context.field_name), true
		return ok
	case ^ast.Proc_Type:
		out^, ok =
			make_symbol_procedure_from_ast(ast_context, node, v^, ast_context.field_name.name, {}, true, .None, nil),
			true
		return ok
	case ^ast.Bit_Field_Type:
		out^, ok = make_symbol_bit_field_from_ast(ast_context, v, ast_context.field_name.name, true), true
		return ok
	case ^ast.Basic_Directive:
		out^, ok = resolve_basic_directive(ast_context, v^)
		return ok
	case ^ast.Binary_Expr:
		out^, ok = resolve_binary_expression(ast_context, v)
		return ok
	case ^ast.Ident:
		delete_key(&ast_context.recursion_map, v)
		out^, ok = internal_resolve_type_identifier(ast_context, v^)
		return ok
	case ^ast.Basic_Lit:
		out^, ok = resolve_basic_lit(ast_context, v^)
		return ok
	case ^ast.Type_Cast:
		ok = internal_resolve_type_expression(ast_context, v.type, out)
		out.type = .Variable
		return ok
	case ^ast.Auto_Cast:
		ok = internal_resolve_type_expression(ast_context, v.expr, out)
		out.type = .Variable
		return ok
	case ^ast.Comp_Lit:
		return internal_resolve_type_expression(ast_context, v.type, out)
	case ^ast.Unary_Expr:
		ok := internal_resolve_type_expression(ast_context, v.expr, out)
		if v.op.kind == .And {
			out.pointers += 1
		} else if v.op.kind == .Sub || v.op.kind == .Add || v.op.kind == .Not || v.op.kind == .Xor {
			if value, ok := out.value.(SymbolProcedureValue); ok {
				if len(value.return_types) > 0 {
					type := value.return_types[0].type
					if type == nil {
						type = value.return_types[0].default_value
					}
					ok = internal_resolve_type_expression(ast_context, type, out)
					return ok
				}
			}
		}
		return ok
	case ^ast.Or_Else_Expr:
		ok = internal_resolve_type_expression(ast_context, v.x, out)
		if call, is_call := v.x.derived.(^ast.Call_Expr); is_call && ok {
			return_types := get_proc_return_types(ast_context, out^, call, true)
			if len(return_types) == 2 {
				out^, ok = resolve_value_type_expression(ast_context, return_types[0])
				out.type = .Variable
			}
		}
		return ok
	case ^ast.Or_Return_Expr:
		ok = internal_resolve_type_expression(ast_context, v.expr, out)
		if call, is_call := v.expr.derived.(^ast.Call_Expr); is_call {
			return_types := get_proc_return_types(ast_context, out^, call, true)
			if len(return_types) == 2 {
				out^, ok = resolve_value_type_expression(ast_context, return_types[0])
				out.type = .Variable
				return ok
			}
		}
		return ok
	case ^ast.Deref_Expr:
		out^, ok = resolve_operand_type(ast_context, v.expr)
		if ok {
			out.pointers -= 1
			out.flags += {.Variable}
		}
		return ok
	case ^ast.Paren_Expr:
		out^, ok = resolve_operand_type(ast_context, v.expr)
		return ok
	case ^ast.Slice_Expr:
		out^, ok = resolve_slice_expression(ast_context, v, v.expr)
		return ok
	case ^ast.Tag_Expr:
		return internal_resolve_type_expression(ast_context, v.expr, out)
	case ^ast.Helper_Type:
		return internal_resolve_type_expression(ast_context, v.type, out)
	case ^ast.Or_Branch_Expr:
		ok = internal_resolve_type_expression(ast_context, v.expr, out)
		if call, is_call := v.expr.derived.(^ast.Call_Expr); is_call && ok {
			return_types := get_proc_return_types(ast_context, out^, call, true)
			if len(return_types) == 2 {
				out^, ok = resolve_value_type_expression(ast_context, return_types[0])
				out.type = .Variable
			}
		}
		return ok
	case ^ast.Bad_Expr, ^ast.Implicit_Selector_Expr:
		// Incomplete expressions and unresolved implicit selectors do not have a
		// type on their own; the caller supplies the expected type.
		return false
	case ^ast.Ellipsis:
		out.range = common.get_token_range(v.node, ast_context.file.src)
		out.type = .Type
		out.pkg = get_package_from_node(v.node)
		out.name = ast_context.field_name.name
		out.uri = common.create_uri(v.pos.file, ast_context.allocator).uri
		out.value = SymbolSliceValue {
			expr = v.expr,
		}
		return true
	case ^ast.Implicit:
		ident := new_type(ast.Ident, v.node.pos, v.node.end, ast_context.allocator)
		ident.name = v.tok.text
		out^, ok = internal_resolve_type_identifier(ast_context, ident^)
		return ok
	case ^ast.Type_Assertion:
		out^, ok = resolve_type_assertion_expr(ast_context, v)
		out.type = .Variable
		return ok
	case ^ast.Proc_Lit:
		out^, ok =
			make_symbol_procedure_from_ast(
				ast_context,
				node,
				v.type^,
				ast_context.field_name.name,
				{},
				true,
				.None,
				nil,
			),
			true
		return ok
	case ^ast.Pointer_Type:
		ok := internal_resolve_type_expression(ast_context, v.elem, out)
		out.pointers += 1
		if pointer_is_soa(v^) {
			out.flags += {.SoaPointer}
		}
		return ok
	case ^ast.Matrix_Index_Expr:
		if ok := internal_resolve_type_expression(ast_context, v.expr, out); ok {
			if mat, ok := out.value.(SymbolMatrixValue); ok {
				return internal_resolve_type_expression(ast_context, mat.expr, out)
			}
		}
	case ^ast.Index_Expr:
		out^, ok = resolve_index_expr(ast_context, v, v.expr)
		return ok
	case ^ast.Call_Expr:
		old_call := ast_context.call
		ast_context.call = cast(^ast.Call_Expr)node

		defer {
			ast_context.call = old_call
		}
		out^, ok = resolve_call_expr(ast_context, v)
		return ok
	case ^ast.Selector_Call_Expr:
		out^, ok = resolve_selector_call_expr(ast_context, v)
		return ok
	case ^ast.Selector_Expr:
		out^, ok = resolve_selector_expression(ast_context, v)
		return ok
	case ^ast.Poly_Type:
		if v.specialization != nil {
			return internal_resolve_type_expression(ast_context, v.specialization, out)
		}
		out^ = make_symbol_poly_type_from_ast(ast_context, v.type)
		return true
	case ^ast.Ternary_If_Expr:
		ok = internal_resolve_type_expression(ast_context, v.x, out)
		if _, is_untyped := out.value.(SymbolUntypedValue); !ok || is_untyped {
			ok = internal_resolve_type_expression(ast_context, v.y, out)
			return ok
		}
		return ok
	case ^ast.Ternary_When_Expr:
		when_expr_map := make_when_expr_map()
		register_when_consts_from_globals(&when_expr_map, ast_context.globals)
		if resolve_when_condition(v.cond, when_expr_map) {
			ok = internal_resolve_type_expression(ast_context, v.x, out)
			return ok
		}
		ok = internal_resolve_type_expression(ast_context, v.y, out)
		return ok
	case:
		log.warnf("default node kind, internal_resolve_type_expression: %v", v)
	}

	return false
}

resolve_call_expr :: proc(ast_context: ^AstContext, v: ^ast.Call_Expr) -> (Symbol, bool) {
	symbol := Symbol{}
	// The function being called may be a local variable
	ast_context.use_locals = true
	if ident, ok := v.expr.derived.(^ast.Ident); ok && len(v.args) >= 1 {
		switch ident.name {
		case "type_of":
			ast_context.call = nil
			ok = internal_resolve_type_expression(ast_context, v.args[0], &symbol)
			return symbol, ok
		}
	} else if call, ok := v.expr.derived.(^ast.Call_Expr); ok {
		// handle the case where we immediately call a proc returned by another proc
		// in this case we don't want to resolve all possibilities for a proc overload
		ast_context.resolve_specific_overload = true
		defer ast_context.resolve_specific_overload = false
		if ok := internal_resolve_type_expression(ast_context, v.expr, &symbol); ok {
			if value, ok := symbol.value.(SymbolProcedureValue); ok {
				if len(value.return_types) == 1 {
					ok = internal_resolve_type_expression(ast_context, value.return_types[0].type, &symbol)
					return symbol, ok
				}
			}
			return symbol, ok
		} else {
			return {}, false
		}
	} else if directive, ok := v.expr.derived.(^ast.Basic_Directive); ok {
		return resolve_call_directive(ast_context, v)
	}

	ok := internal_resolve_type_expression(ast_context, v.expr, &symbol)
	if ok {
		symbol = contextualize_objc_call_symbol(ast_context, symbol, v)
	}
	return symbol, ok
}

resolve_call_directive :: proc(ast_context: ^AstContext, call: ^ast.Call_Expr) -> (Symbol, bool) {
	directive, ok := call.expr.derived.(^ast.Basic_Directive)
	if !ok {
		return {}, false
	}

	switch directive.name {
	case "config":
		if len(call.args) > 1 {
			return resolve_type_expression(ast_context, call.args[1])
		}
	case "load":
		if len(call.args) == 1 {
			ident := new_type(ast.Ident, call.pos, call.end, ast_context.allocator)
			ident.name = "u8"
			value := SymbolSliceValue {
				expr = ident,
			}
			symbol := Symbol {
				name  = "#load",
				pkg   = ast_context.current_package,
				value = value,
			}
			return symbol, true
		} else if len(call.args) == 2 {
			return resolve_type_expression(ast_context, call.args[1])
		}
	case "location":
		return lookup("Source_Code_Location", indexer.runtime_package, call.pos.file)
	case "hash", "load_hash":
		ident := new_type(ast.Ident, call.pos, call.end, ast_context.allocator)
		ident.name = "int"
		return resolve_type_identifier(ast_context, ident^)
	case "load_directory":
		pkg := new_type(ast.Ident, call.pos, call.end, ast_context.allocator)
		pkg.name = "runtime"
		field := new_type(ast.Ident, call.pos, call.end, ast_context.allocator)
		field.name = "Load_Directory_File"
		selector := new_type(ast.Selector_Expr, call.pos, call.end, ast_context.allocator)
		selector.expr = pkg
		selector.field = field
		value := SymbolSliceValue {
			expr = selector,
		}
		symbol := Symbol {
			name  = "#load_directory",
			pkg   = ast_context.current_package,
			value = value,
		}
		return symbol, true
	}

	return {}, false
}

resolve_label :: proc(ast_context: ^AstContext, name: string) -> (Symbol, bool) {
	if label, ok := ast_context.labels[name]; ok {
		return make_symbol_label_from_ast(ast_context, label), true
	}
	return {}, false
}

resolve_index_expr :: proc(ast_context: ^AstContext, index_expr: ^ast.Index_Expr, expr: ^ast.Expr) -> (Symbol, bool) {
	indexed := Symbol{}
	ok := internal_resolve_type_expression(ast_context, expr, &indexed)

	if !ok {
		return {}, false
	}

	symbol: Symbol

	#partial switch v in indexed.value {
	case SymbolDynamicArrayValue:
		if .Soa in indexed.flags {
			indexed.flags |= {.SoaPointer}
			return indexed, true
		}
		ok = internal_resolve_type_expression(ast_context, v.expr, &symbol)
	case SymbolSliceValue:
		ok = internal_resolve_type_expression(ast_context, v.expr, &symbol)
		if .Soa in indexed.flags {
			indexed.flags |= {.SoaPointer}
			return indexed, true
		}
	case SymbolFixedArrayValue:
		ok = internal_resolve_type_expression(ast_context, v.expr, &symbol)
		if .Soa in indexed.flags {
			indexed.flags |= {.SoaPointer}
			return indexed, true
		}
	case SymbolMapValue:
		ok = internal_resolve_type_expression(ast_context, v.value, &symbol)
	case SymbolMultiPointerValue:
		ok = internal_resolve_type_expression(ast_context, v.expr, &symbol)
	case SymbolBasicValue:
		if v.ident.name == "string" {
			v.ident.name = "u8"
			indexed.name = "u8"
			return indexed, true
		}
		return {}, false
	case SymbolUntypedValue:
		if v.type == .String {
			value := SymbolBasicValue {
				ident = new_type(ast.Ident, v.tok.pos, v.tok.pos, ast_context.allocator),
			}
			value.ident.name = "u8"
			indexed.name = "u8"
			indexed.value = value
			return indexed, true
		}
		return {}, false
	case SymbolMatrixValue:
		value := SymbolFixedArrayValue {
			expr = v.expr,
			len  = v.x,
		}
		indexed.value = value
		return indexed, true
	case SymbolProcedureValue:
		if len(v.return_types) != 1 {
			return {}, false
		}
		return resolve_index_expr(ast_context, index_expr, v.return_types[0].type)
	}

	symbol.type = indexed.type
	if .Soa in indexed.flags {
		symbol.flags |= {.SoaPointer}
	}

	return symbol, ok
}

resolve_selector_call_expr :: proc(ast_context: ^AstContext, v: ^ast.Selector_Call_Expr) -> (Symbol, bool) {
	selector := Symbol{}
	old_use_locals := ast_context.use_locals
	defer {
		ast_context.use_locals = old_use_locals
	}

	if ok := internal_resolve_type_expression(ast_context, v.expr, &selector); ok {
		ast_context.use_locals = false

		set_ast_package_from_symbol_scoped(ast_context, selector)

		#partial switch s in selector.value {
		case SymbolProcedureValue:
			return_types := get_proc_return_types(ast_context, selector, v.call, true)
			if len(return_types) == 1 {
				symbol := Symbol{}
				ok := internal_resolve_type_expression(ast_context, return_types[0], &symbol)
				return symbol, ok
			}
		}

		return selector, true
	}
	return {}, false
}

resolve_type_assertion_expr :: proc(ast_context: ^AstContext, v: ^ast.Type_Assertion) -> (Symbol, bool) {
	symbol := Symbol{}
	if unary, ok := v.type.derived.(^ast.Unary_Expr); ok {
		if unary.op.kind == .Question {
			if ok := internal_resolve_type_expression(ast_context, v.expr, &symbol); ok {
				//To handle type assertions for unions, i.e. my_maybe_variable.?
				if union_value, ok := symbol.value.(SymbolUnionValue); ok {
					if len(union_value.types) != 1 {
						return {}, false
					}
					ok = internal_resolve_type_expression(ast_context, union_value.types[0], &symbol)
					return symbol, ok
				} else if proc_value, ok := symbol.value.(SymbolProcedureValue); ok {
					//To handle type assertions for unions returned from procedures, i.e: my_function().?
					if len(proc_value.return_types) != 1 || proc_value.return_types[0].type == nil {
						return {}, false
					}

					if ok := internal_resolve_type_expression(ast_context, proc_value.return_types[0].type, &symbol);
					   ok {
						if union_value, ok := symbol.value.(SymbolUnionValue); ok {
							if len(union_value.types) != 1 {
								return {}, false
							}
							ok = internal_resolve_type_expression(ast_context, union_value.types[0], &symbol)
							return symbol, ok
						}
					}
				}

			}
		}
	}
	ok := internal_resolve_type_expression(ast_context, v.type, &symbol)
	return symbol, ok
}

resolve_soa_selector_field :: proc(
	ast_context: ^AstContext,
	selector: Symbol,
	expr: ^ast.Expr,
	size: ^ast.Expr,
	name: string,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	if .Soa not_in selector.flags && .SoaPointer not_in selector.flags {
		return {}, false
	}

	ast_context.use_locals = true
	symbol = resolve_type_expression(ast_context, expr) or_return
	v := symbol.value.(SymbolStructValue) or_return

	for n, i in v.names do if n == name {
		if i < len(v.from_usings) && v.from_usings[i] != -1 {
			continue
		}

		if .SoaPointer in selector.flags {
			pkg := symbol.name
			symbol = resolve_type_expression(ast_context, v.types[i]) or_return
			symbol.pkg = pkg
		} else if size != nil {
			symbol.value = SymbolFixedArrayValue {
				expr = v.types[i],
				len  = size,
			}
			symbol.name = name
		} else {
			symbol.value = SymbolMultiPointerValue {
				expr = v.types[i],
			}
			symbol.name = name
		}

		symbol.type = .Field
		symbol.range = v.ranges[i]
		symbol.flags |= {.Mutable}
		return symbol, true
	}

	return {}, false
}

resolve_selector_expression :: proc(ast_context: ^AstContext, node: ^ast.Selector_Expr) -> (Symbol, bool) {

	spall.trace(#procedure)

	selector := Symbol{}
	if ok := internal_resolve_type_expression(ast_context, node.expr, &selector); ok {
		set_ast_package_from_symbol_scoped(ast_context, selector)

		symbol := Symbol{}
		#partial switch s in selector.value {
		case SymbolFixedArrayValue:
			if symbol, ok := resolve_soa_selector_field(ast_context, selector, s.expr, s.len, node.field.name); ok {
				return symbol, ok
			}
			if .Soa in selector.flags {
				return {}, false
			}
			components_count := 0
			for c in node.field.name {
				if c == 'x' || c == 'y' || c == 'z' || c == 'w' || c == 'r' || c == 'g' || c == 'b' || c == 'a' {
					components_count += 1
				} else {
					return {}, false
				}
			}

			if components_count == 0 {
				return {}, false
			}

			if components_count == 1 {
				set_ast_package_from_symbol_scoped(ast_context, selector)

				ok := internal_resolve_type_expression(ast_context, s.expr, &symbol)
				symbol.type = .Field
				symbol.flags |= {.Mutable}
				return symbol, ok
			} else {
				value := SymbolFixedArrayValue {
					expr = s.expr,
					len  = make_int_basic_value(ast_context, components_count, s.len.pos, s.len.end),
				}
				selector.value = value
				selector.type = .Variable
				return selector, true
			}
		case SymbolProcedureValue:
			if len(s.return_types) == 1 {
				return_type := s.return_types[0].type
				// Resolve the call's concrete result before looking up the next member,
				// so MetalLayer.layer()->nextDrawable uses MetalLayer rather than instancetype.
				if call, ok := get_completed_call(node.expr); ok {
					return_types := get_proc_return_types(ast_context, selector, call, true)
					if len(return_types) == 1 {
						return_type = return_types[0]
					}
				}
				selector_expr := new_type(
					ast.Selector_Expr,
					s.return_types[0].node.pos,
					s.return_types[0].node.end,
					ast_context.allocator,
				)
				selector_expr.expr = return_type
				selector_expr.field = node.field
				ok := internal_resolve_type_expression(ast_context, selector_expr, &symbol)
				return symbol, ok
			}
		case SymbolStructValue:
			for name, i in s.names {
				if node.field != nil && name == node.field.name {
					set_ast_package_from_node_scoped(ast_context, s.types[i])
					ast_context.field_name = node.field^
					ok := internal_resolve_type_expression(ast_context, s.types[i], &symbol)
					symbol.type = .Field
					symbol.flags |= {.Mutable}
					return symbol, ok
				}
			}
		case SymbolBitFieldValue:
			for name, i in s.names {
				if node.field != nil && name == node.field.name {
					ast_context.field_name = node.field^
					ok := internal_resolve_type_expression(ast_context, s.types[i], &symbol)
					symbol.type = .Field
					symbol.flags |= {.Mutable}
					return symbol, ok
				}
			}
		case SymbolPackageValue:
			try_build_package(ast_context.current_package)

			if node.field != nil {
				field_symbol, ok := lookup(node.field.name, selector.pkg, node.pos.file)
				if ok {
					if pkg_alias_symbol, ok := resolve_field_through_package_alias(
						ast_context,
						field_symbol,
						selector.pkg,
					); ok {
						return pkg_alias_symbol, true
					}
					return resolve_symbol_return(ast_context, field_symbol)
				}
				return {}, false
			} else {
				return Symbol{}, false
			}
		case SymbolBasicValue:
			if s.ident != nil && node.field != nil {
				if selector.name == "any" {
					ident := new_type(ast.Ident, s.ident.pos, s.ident.end, context.temp_allocator)
					ident.name = node.field.name == "id" ? "typeid" : "rawptr"
					basic_sym := make_symbol_basic_type_from_ast(ast_context, ident)
					basic_sym.type = .Field
					basic_sym.flags = {.Mutable}
					return basic_sym, true
				}
				if symbol, ok := resolve_field_access_through_imported_alias(ast_context, s.ident, node); ok {
					return symbol, true
				}
			}
		case SymbolGenericValue:
			if s.expr != nil {
				if ident, ok := s.expr.derived.(^ast.Ident); ok && node.field != nil {
					if symbol, ok := resolve_field_access_through_imported_alias(ast_context, ident, node); ok {
						return symbol, true
					}
				}
			}
		case SymbolEnumValue:
			// enum members probably require own symbol value
			selector.type = .EnumMember
			return selector, true
		case SymbolSliceValue:
			return resolve_soa_selector_field(ast_context, selector, s.expr, nil, node.field.name)
		case SymbolDynamicArrayValue:
			if node.field.name == "allocator" {
				return resolve_container_allocator(ast_context, "Raw_Dynamic_Array")
			}
			return resolve_soa_selector_field(ast_context, selector, s.expr, nil, node.field.name)
		case SymbolMapValue:
			if node.field.name == "allocator" {
				return resolve_container_allocator(ast_context, "Raw_Map")
			}
		}
	}
	return {}, false
}

is_path_package_name :: #force_inline proc(name: string) -> bool {
	return strings.contains(name, "/")
}

get_package_ident_from_symbol :: proc(symbol: Symbol) -> (ident: ^ast.Ident, ok: bool) {
	#partial switch v in symbol.value {
	case SymbolBasicValue:
		if v.ident != nil {
			return v.ident, true
		}
	case SymbolGenericValue:
		if v.expr != nil {
			if ident, ok := v.expr.derived.(^ast.Ident); ok {
				return ident, true
			}
		}
	}
	return nil, false
}

resolve_ident_as_package :: proc(ast_context: ^AstContext, ident: ^ast.Ident, context_pkg: string) -> (Symbol, bool) {
	ident_pkg, pkg_ok := internal_resolve_type_identifier(ast_context, ident^)
	if pkg_ok && ident_pkg.type == .Package {
		return ident_pkg, true
	}
	return {}, false
}

resolve_field_through_package_alias :: proc(
	ast_context: ^AstContext,
	field_symbol: Symbol,
	context_pkg: string,
) -> (
	Symbol,
	bool,
) {
	ident, ok := get_package_ident_from_symbol(field_symbol)
	if !ok {
		return {}, false
	}

	if is_path_package_name(ident.name) {
		return Symbol{type = .Package, pkg = ident.name, value = SymbolPackageValue{}}, true
	}

	current_package := ast_context.current_package
	defer {
		ast_context.current_package = current_package
	}
	ast_context.current_package = context_pkg

	pkg_symbol, pkg_ok := resolve_ident_as_package(ast_context, ident, context_pkg)
	if pkg_ok && pkg_symbol.type == .Package {
		return pkg_symbol, true
	}

	return {}, false
}

resolve_field_access_through_imported_alias :: proc(
	ast_context: ^AstContext,
	ident: ^ast.Ident,
	node: ^ast.Selector_Expr,
) -> (
	Symbol,
	bool,
) {
	if imp, ok := lookup_document_import(ast_context, ident.pos.file, ident.name); ok && node.field != nil {
		try_build_package(imp.name)
		if symbol, ok := lookup(node.field.name, imp.name, node.pos.file); ok {
			return resolve_symbol_return(ast_context, symbol)
		}
	}

	pkg_symbol, pkg_ok := internal_resolve_type_identifier(ast_context, ident^)
	if pkg_ok {
		if _, ok2 := pkg_symbol.value.(SymbolPackageValue); ok2 {
			try_build_package(ast_context.current_package)
			if node.field != nil {
				symbol, ok := lookup(node.field.name, pkg_symbol.pkg, node.pos.file)
				if ok {
					return resolve_symbol_return(ast_context, symbol)
				}
			}
		}
	}

	return {}, false
}

// returns the symbol of the first return type of a proc
resolve_symbol_proc_first_return_symbol :: proc(ast_context: ^AstContext, symbol: Symbol) -> (Symbol, bool) {
	if v, ok := symbol.value.(SymbolProcedureValue); ok {
		if len(v.return_types) > 0 {
			if ast_context.current_package != symbol.pkg {
				current_package := ast_context.current_package
				defer {
					ast_context.current_package = current_package
				}
				ast_context.current_package = symbol.pkg
				return resolve_type_expression(ast_context, v.return_types[0].type)
			} else {
				return resolve_location_type_expression(ast_context, v.return_types[0].type)
			}
		} else {
			return {}, true
		}
	}
	return {}, false
}

resolve_type_identifier :: proc(ast_context: ^AstContext, node: ast.Ident) -> (Symbol, bool) {
	return internal_resolve_type_identifier(ast_context, node)
}

lookup_document_import :: proc(ast_context: ^AstContext, fullpath, name: string) -> (Package, bool) {
	if fullpath != ast_context.fullpath {
		return {}, false
	}
	for imp in ast_context.imports {
		if imp.base == name {
			return imp, true
		}
	}
	return {}, false
}

internal_resolve_type_identifier :: proc(ast_context: ^AstContext, node: ast.Ident) -> (Symbol, bool) {

	spall.trace(#procedure, node.name)

	ident := node.derived.(^ast.Ident)
	if check_node_recursion(&ast_context.recursion_map, ident) {
		return {}, false
	}
	defer delete_key(&ast_context.recursion_map, ident)

	//Try to prevent stack overflows and prevent indexing out of bounds.
	if ast_context.deferred_count >= DeferredDepth {
		return {}, false
	}

	set_ast_package_scoped(ast_context)

	if v, ok := keyword_map[node.name]; ok {
		//keywords
		ident := new_type(ast.Ident, node.pos, node.end, ast_context.allocator)
		ident.name = node.name

		switch ident.name {
		case "nil":
			return {}, false
		case "true", "false":
			token := tokenizer.Token {
				text = ident.name,
			}
			return {
					type = .Keyword,
					signature = node.name,
					pkg = ast_context.current_package,
					value = SymbolUntypedValue{type = .Bool, tok = token},
				},
				true
		case:
			return {
					type = .Keyword,
					signature = node.name,
					name = ident.name,
					pkg = ast_context.current_package,
					value = SymbolBasicValue{ident = ident},
					uri = common.create_uri(ident.pos.file, ast_context.allocator).uri,
				},
				true
		}
	}

	if local, ok := get_local(ast_context^, node); ok && (ast_context.use_locals || local.local_global) {
		return resolve_local_identifier(ast_context, node, &local)
	}

	fullpath := node.pos.file
	if ast_context.use_usings && fullpath == ast_context.fullpath {
		for u in ast_context.usings {
			for imp in ast_context.imports {
				if strings.compare(imp.name, u.pkg_name) == 0 {
					if symbol, ok := lookup(node.name, imp.name, node.pos.file); ok {
						return resolve_symbol_return(ast_context, symbol)
					}
				}
			}
		}
	}

	if ast_context.use_imports {
		if imp, ok := lookup_document_import(ast_context, fullpath, node.name); ok && imp.name != ast_context.current_package {
			symbol := Symbol {
				type  = .Package,
				pkg   = imp.name,
				value = SymbolPackageValue{},
			}

			try_build_package(symbol.pkg)

			return resolve_symbol_return(ast_context, symbol)
		}
	}

	if global, ok := ast_context.globals[node.name];
	   ast_context.current_package == ast_context.document_package && ok {
		return resolve_global_identifier(ast_context, node, &global)
	}

	switch node.name {
	case "context":
		for built in indexer.builtin_packages {
			if symbol, ok := lookup("Context", built, ""); ok {
				symbol.type = .Variable
				return symbol, ok
			}
		}
	}


	//right now we replace the package ident with the absolute directory name, so it should have '/' which is not a valid ident character
	if strings.contains(node.name, "/") {
		symbol := Symbol {
			type  = .Package,
			pkg   = node.name,
			value = SymbolPackageValue{},
		}

		try_build_package(symbol.pkg)

		return resolve_symbol_return(ast_context, symbol)
	}

	is_runtime := strings.contains(ast_context.current_package, "base/runtime")

	if is_runtime {
		if symbol, ok := lookup(node.name, "$builtin", node.pos.file); ok {
			return resolve_symbol_return(ast_context, symbol)
		}
	}

	//last option is to check the index
	if symbol, ok := lookup(node.name, ast_context.current_package, node.pos.file); ok {
		return resolve_symbol_return(ast_context, symbol)
	}

	if !is_runtime {
		if symbol, ok := lookup(node.name, "$builtin", node.pos.file); ok {
			return resolve_symbol_return(ast_context, symbol)
		}
	}

	for built in indexer.builtin_packages {
		if symbol, ok := lookup(node.name, built, node.pos.file); ok {
			return resolve_symbol_return(ast_context, symbol)
		}
	}

	return Symbol{}, false
}

// Shared logic for resolving identifier expressions in both local and global scope.
// expr      - the expression to switch on
// orig_expr - the original unsimplified expression
resolve_identifier_expr :: proc(
	ast_context: ^AstContext,
	expr: ^ast.Expr,
	orig_expr: ^ast.Expr,
	node: ast.Ident,
	name: string,
	attributes: []^ast.Attribute,
	is_mutable: bool,
) -> (
	symbol: Symbol,
	ok: bool,
) {

	spall.trace(#procedure, node.name)

	#partial switch v in expr.derived {
	case ^ast.Distinct_Type:
		symbol, ok = resolve_identifier_expr(ast_context, v.type, v.type, node, name, attributes, is_mutable)
		symbol.name = name
		symbol.flags |= {.Distinct}
	case ^ast.Ident:
		symbol, ok = internal_resolve_type_identifier(ast_context, v^)
	case ^ast.Call_Expr:
		old_call := ast_context.call
		ast_context.call = cast(^ast.Call_Expr)orig_expr
		defer ast_context.call = old_call

		if _, ok = v.expr.derived.(^ast.Basic_Directive); ok {
			symbol, ok = resolve_call_directive(ast_context, v)
		} else if ok = internal_resolve_type_expression(ast_context, v.expr, &symbol); ok {
			return_types := get_proc_return_types(ast_context, symbol, v, is_mutable)
			if len(return_types) > 0 {
				ok = internal_resolve_type_expression(ast_context, return_types[0], &symbol)
			}
		}
	case ^ast.Struct_Type:
		symbol, ok = make_symbol_struct_from_ast(ast_context, v, name, attributes), true
		symbol.name = name
	case ^ast.Union_Type:
		symbol, ok = make_symbol_union_from_ast(ast_context, v^, name), true
		symbol.name = name
	case ^ast.Enum_Type:
		symbol, ok = make_symbol_enum_from_ast(ast_context, v^, name), true
		symbol.name = name
	case ^ast.Bit_Set_Type:
		symbol, ok = make_symbol_bitset_from_ast(ast_context, v^, node), true
		symbol.name = name
	case ^ast.Bit_Field_Type:
		symbol, ok = make_symbol_bit_field_from_ast(ast_context, v, name), true
		symbol.name = name
	case ^ast.Proc_Lit:
		symbol, ok = resolve_proc_lit(ast_context, orig_expr, v, name, attributes, false)
	case ^ast.Proc_Group:
		symbol, ok = resolve_function_overload(ast_context, v)
	case ^ast.Array_Type:
		symbol, ok = make_symbol_array_from_ast(ast_context, v^, node), true
	case ^ast.Multi_Pointer_Type:
		symbol, ok = make_symbol_multi_pointer_from_ast(ast_context, v^, node), true
	case ^ast.Dynamic_Array_Type:
		symbol, ok = make_symbol_dynamic_array_from_ast(ast_context, v^, node), true
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		symbol, ok = make_symbol_fixed_cap_dynamic_array_from_ast(ast_context, v^, node), true
	case ^ast.Matrix_Type:
		symbol, ok = make_symbol_matrix_from_ast(ast_context, v^, node), true
	case ^ast.Map_Type:
		symbol, ok = make_symbol_map_from_ast(ast_context, v^, node), true
	case ^ast.Basic_Lit:
		symbol, ok = resolve_basic_lit(ast_context, v^)
		symbol.name = name
		symbol.type = is_mutable ? .Variable : .Constant
	case ^ast.Binary_Expr:
		symbol, ok = resolve_binary_expression(ast_context, v)
	case:
		ok = internal_resolve_type_expression(ast_context, orig_expr, &symbol)
	}

	return symbol, ok
}

resolve_local_identifier :: proc(
	ast_context: ^AstContext,
	node: ast.Ident,
	local: ^DocumentLocal,
) -> (
	symbol: Symbol,
	ok: bool,
) {

	spall.trace(#procedure, node.name)

	if local.rhs == nil {
		return {}, false
	}

	old_current_package := ast_context.current_package
	old_use_locals := ast_context.use_locals
	defer {
		ast_context.current_package = old_current_package
		ast_context.use_locals = old_use_locals
	}

	if local.pkg != "" {
		ast_context.current_package = local.pkg
	}

	//Sometimes the locals are semi resolved and can no longer use the locals
	if local.resolved_global {
		ast_context.use_locals = false
	}

	symbol, ok = resolve_identifier_expr(
		ast_context,
		local.rhs,
		local.rhs,
		node,
		node.name,
		{}, // locals don't have attributes
		.Mutable in local.flags,
	)

	symbol.flags -= {.Parameter}
	if local.parameter {
		symbol.flags |= {.Parameter}
	}

	if .Mutable in local.flags {
		symbol.type = .Variable
		symbol.flags |= {.Mutable}
	}
	if .Variable in local.flags {
		symbol.flags |= {.Variable}
	}
	if .PolyType in local.flags {
		symbol.flags |= {.PolyType}
	}

	symbol.flags |= {.Local}
	symbol.value_expr = local.value_expr
	symbol.type_expr = local.type_expr
	symbol.doc = get_comment(local.docs, ast_context.allocator)
	symbol.comment = get_comment(local.comment, ast_context.allocator)

	return symbol, ok
}

resolve_global_identifier :: proc(
	ast_context: ^AstContext,
	node: ast.Ident,
	global: ^GlobalExpr,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	old_use_locals := ast_context.use_locals
	defer {
		ast_context.use_locals = old_use_locals
	}

	ast_context.use_locals = false

	symbol, ok = resolve_identifier_expr(
		ast_context,
		global.expr,
		global.expr,
		node,
		node.name,
		global.attributes,
		.Mutable in global.flags,
	)

	if .Mutable in global.flags {
		symbol.type = .Variable
		symbol.flags |= {.Mutable}
	}

	if .Variable in global.flags {
		symbol.flags |= {.Variable}
	}

	// `is_variable_declaration` flags every `Call_Expr` as a variable,
	// so a generic `Bar :: Foo(f32)` arrives here marked `.Variable`
	#partial switch _ in symbol.value {
	case SymbolStructValue, SymbolUnionValue, SymbolEnumValue, SymbolBitFieldValue:
		if global.value_expr != nil do #partial switch _ in global.value_expr.derived {
		case ^ast.Call_Expr, ^ast.Ident:
			symbol.flags -= {.Variable}
		}
	}

	if global.docs != nil {
		symbol.doc = get_comment(global.docs, ast_context.allocator)
	}

	if global.comment != nil {
		symbol.comment = get_comment(global.comment, ast_context.allocator)
	}

	symbol.type_expr = global.type_expr
	symbol.value_expr = global.value_expr

	return symbol, ok
}

resolve_proc_lit :: proc(
	ast_context: ^AstContext,
	node: ^ast.Node,
	proc_lit: ^ast.Proc_Lit,
	name: string,
	attributes: []^ast.Attribute,
	type: bool,
) -> (
	Symbol,
	bool,
) {
	symbol := make_symbol_procedure_from_ast(
		ast_context,
		node,
		proc_lit.type^,
		name,
		attributes,
		type,
		proc_lit.inlining,
		proc_lit.where_clauses,
	)

	if is_procedure_generic(proc_lit.type) {
		if generic_symbol, ok := resolve_generic_function(ast_context, proc_lit, symbol); ok {
			return generic_symbol, ok
		} else if ast_context.overloading {
			return {}, false
		}
	}
	return symbol, true
}

struct_type_from_identifier :: proc(ast_context: ^AstContext, node: ast.Ident) -> (^ast.Struct_Type, bool) {
	ident := node.derived.(^ast.Ident)
	if check_node_recursion(&ast_context.recursion_map, ident) {
		return {}, false
	}
	defer delete_key(&ast_context.recursion_map, ident)

	//Try to prevent stack overflows and prevent indexing out of bounds.
	if ast_context.deferred_count >= DeferredDepth {
		return {}, false
	}

	set_ast_package_scoped(ast_context)

	if local, ok := get_local(ast_context^, node); ok && (ast_context.use_locals || local.local_global) {
		v, ok := local.rhs.derived.(^ast.Struct_Type)
		return v, ok
	}

	if global, ok := ast_context.globals[node.name];
	   ast_context.current_package == ast_context.document_package && ok {
		v, ok := global.expr.derived.(^ast.Struct_Type)
		return v, ok
	}

	return nil, false
}


resolve_slice_expression :: proc(
	ast_context: ^AstContext,
	slice_expr: ^ast.Slice_Expr,
	expr: ^ast.Expr,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	symbol = resolve_type_expression(ast_context, expr) or_return

	expr: ^ast.Expr

	#partial switch v in symbol.value {
	case SymbolSliceValue:
		expr = v.expr
	case SymbolFixedArrayValue:
		expr = v.expr
	case SymbolDynamicArrayValue:
		expr = v.expr
	case SymbolMultiPointerValue:
		// Slicing multi-pointer behaviour outlined here: https://odin-lang.org/docs/overview/#multi-pointers
		if slice_expr.high == nil {
			return symbol, true
		}
		expr = v.expr
	case SymbolUntypedValue:
		if v.type == .String {
			return symbol, true
		}
		return {}, false
	case SymbolBasicValue:
		if v.ident.name == "string" {
			return symbol, true
		}
		return {}, false
	case SymbolProcedureValue:
		if len(v.return_types) != 1 {
			return {}, false
		}
		return resolve_slice_expression(ast_context, slice_expr, v.return_types[0].type)
	case:
		return {}, false
	}

	symbol.value = SymbolSliceValue {
		expr = expr,
	}

	return symbol, true
}

resolve_comp_literal :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	return internal_resolve_comp_literal(ast_context, position_context, resolve_type_expression)
}

resolve_location_comp_literal :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	return internal_resolve_comp_literal(ast_context, position_context, resolve_location_type_expression)
}

internal_resolve_comp_literal :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	resolve_proc: proc(ast_context: ^AstContext, node: ^ast.Expr) -> (Symbol, bool),
) -> (
	symbol: Symbol,
	ok: bool,
) {
	if position_context.parent_comp_lit != nil && position_context.parent_comp_lit.type != nil {
		symbol = resolve_proc(ast_context, position_context.parent_comp_lit.type) or_return
	} else if position_context.call != nil {
		if call_expr, ok := position_context.call.derived.(^ast.Call_Expr); ok {
			type := get_call_argument_type(ast_context, position_context, call_expr) or_return
			symbol = resolve_proc(ast_context, type) or_return
		}
	} else if position_context.returns != nil {
		return_index: int

		if position_context.returns.results == nil {
			return {}, false
		}

		for result, i in position_context.returns.results {
			if position_in_node(result, position_context.position) {
				return_index = i
				break
			}
		}

		if position_context.function == nil {
			return {}, false
		}

		if position_context.function.type == nil {
			return {}, false
		}

		if position_context.function.type.results == nil {
			return {}, false
		}

		if len(position_context.function.type.results.list) > return_index {
			symbol = resolve_proc(
				ast_context,
				position_context.function.type.results.list[return_index].type,
			) or_return
		}
	} else if position_context.assign != nil {
		if len(position_context.assign.lhs) > 0 {
			if position_in_exprs(position_context.assign.lhs, position_context.position) {
				for n in position_context.assign.lhs {
					if position_in_node(n, position_context.position) {
						// check if we're a comp literal of a map key
						if index_expr, ok := n.derived.(^ast.Index_Expr); ok {
							if s, ok := resolve_proc(ast_context, index_expr.expr); ok {
								if value, ok := s.value.(SymbolMapValue); ok {
									symbol = resolve_proc(ast_context, value.key) or_return
								}
							}
						} else {
							symbol = resolve_proc(ast_context, n) or_return
						}
						break
					}
				}
			} else {
				index := 0
				for value, i in position_context.assign.rhs {
					if position_in_node(value, position_context.position) {
						index = i
						break
					}
				}
				// Just to be safe
				if index >= len(position_context.assign.lhs) {
					index = 0
				}
				symbol = resolve_proc(ast_context, position_context.assign.lhs[index]) or_return
			}
		}
	} else if position_context.value_decl != nil && position_context.value_decl.type != nil {
		symbol = resolve_proc(ast_context, position_context.value_decl.type) or_return
	}

	set_ast_package_set_scoped(ast_context, symbol.pkg)

	if position_context.parent_comp_lit == nil {
		return {}, false
	}
	symbol, _ = resolve_type_comp_literal(
		ast_context,
		position_context,
		symbol,
		position_context.parent_comp_lit,
	) or_return

	return symbol, true
}

// Used to get the name of the field for resolving the implicit selectors
get_field_value_name :: proc(field_value: ^ast.Field_Value) -> (string, bool) {
	if field, ok := field_value.field.derived.(^ast.Ident); ok {
		return field.name, true
	} else if field, ok := field_value.field.derived.(^ast.Implicit_Selector_Expr); ok {
		return field.field.name, true
	}
	return "", false
}

get_struct_comp_lit_type :: proc(
	position_context: ^DocumentPositionContext,
	comp_lit: ^ast.Comp_Lit,
	s: SymbolStructValue,
	field_name: string,
) -> ^ast.Expr {
	elem_index := -1

	for elem, i in comp_lit.elems {
		if position_in_node(elem, position_context.position) {
			elem_index = i
			if field_value, ok := elem.derived.(^ast.Field_Value); ok {
				// If our field is another comp_lit, check to see if we're actually in that one
				if cl, ok := field_value.value.derived.(^ast.Comp_Lit); ok {
					if type := get_struct_comp_lit_type(position_context, cl, s, field_name); type != nil {
						return type
					}
				}
			}
		}
	}

	if elem_index == -1 {
		return nil
	}

	type: ^ast.Expr

	for name, i in s.names {
		if name != field_name {
			continue
		}

		type = s.types[i]
		break
	}

	if type == nil && len(s.types) > elem_index && elem_index != -1 {
		type = s.types[elem_index]
	}

	return type
}


resolve_implicit_selector_comp_literal :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	symbol: Symbol,
) -> (
	Symbol,
	bool,
) {
	field_name := ""
	if position_context.field_value != nil {
		field_name, _ = get_field_value_name(position_context.field_value)
	}
	if comp_symbol, comp_lit, ok := resolve_type_comp_literal(
		ast_context,
		position_context,
		symbol,
		position_context.parent_comp_lit,
	); ok {
		#partial switch v in comp_symbol.value {
		case SymbolEnumValue, SymbolBitSetValue:
			return comp_symbol, ok
		case SymbolStructValue:
			set_ast_package_set_scoped(ast_context, comp_symbol.pkg)

			type := get_struct_comp_lit_type(position_context, comp_lit, v, field_name)

			return resolve_type_expression(ast_context, type)
		case SymbolBitFieldValue:
			set_ast_package_set_scoped(ast_context, comp_symbol.pkg)

			//We can either have the final
			elem_index := -1

			for elem, i in comp_lit.elems {
				if position_in_node(elem, position_context.position) {
					elem_index = i
				}
			}

			type: ^ast.Expr

			for name, i in v.names {
				if name != field_name {
					continue
				}

				type = v.types[i]
				break
			}

			if type == nil && len(v.types) > elem_index {
				type = v.types[elem_index]
			}

			return resolve_type_expression(ast_context, type)
		case SymbolFixedArrayValue:
			if position_in_node(v.len, position_context.position) {
				return resolve_type_expression(ast_context, v.len)
			} else if position_in_node(v.expr, position_context.position) {
				return resolve_type_expression(ast_context, v.expr)
			}
			if _, _, ok := unwrap_enum(ast_context, v.len); ok {
				for elem in comp_lit.elems {
					if position_in_node(elem, position_context.position) {
						if field, ok := elem.derived.(^ast.Field_Value); ok {
							if position_in_node(field.field, position_context.position) {
								return resolve_type_expression(ast_context, v.len)
							}
							return resolve_type_expression(ast_context, v.expr)
						}
						return resolve_type_expression(ast_context, v.len)
					}
				}
			}
			return resolve_type_expression(ast_context, v.expr)
		case SymbolSliceValue:
			return resolve_type_expression(ast_context, v.expr)
		case SymbolDynamicArrayValue:
			return resolve_type_expression(ast_context, v.expr)
		case SymbolMapValue:
			for elem in comp_lit.elems {
				if position_in_node(elem, position_context.position) {
					if field, ok := elem.derived.(^ast.Field_Value); ok && !position_in_node(field.field, position_context.position) {
						return resolve_type_expression(ast_context, v.value)
					}
					return resolve_type_expression(ast_context, v.key)
				}
			}
		}
	}
	return {}, false
}

@(private = "file")
is_implicit_selector_enum_type :: proc(symbol: Symbol) -> bool {
	#partial switch _ in symbol.value {
	case SymbolEnumValue, SymbolUnionValue, SymbolBitSetValue:
		return true
	}
	return false
}

@(private = "file")
path_node_is :: proc(node: ^ast.Node, expr: ^ast.Expr) -> bool {
	return node != nil && expr != nil && rawptr(node) == rawptr(expr)
}

@(private = "file")
is_untyped_value_symbol :: proc(symbol: Symbol) -> bool {
	#partial switch _ in symbol.value {
	case SymbolUntypedValue:
		return true
	}
	return false
}

@(private = "file")
resolve_implicit_selector_call_arg_hint :: proc(
	ast_context: ^AstContext,
	call: ^ast.Call_Expr,
	arg_index: int,
) -> (Symbol, bool) {
	if call == nil || arg_index < 0 || arg_index >= len(call.args) {
		return {}, false
	}

	old := ast_context.resolve_specific_overload
	ast_context.resolve_specific_overload = true
	defer {
		ast_context.resolve_specific_overload = old
	}

	symbol, symbol_ok := resolve_type_expression(ast_context, call.expr)
	if !symbol_ok {
		return {}, false
	}

	#partial switch v in symbol.value {
	case SymbolProcedureValue:
		if len(v.arg_types) <= arg_index {
			return {}, false
		}

		arg := v.arg_types[arg_index]
		if field_value, field_ok := call.args[arg_index].derived.(^ast.Field_Value); field_ok {
			if name, name_ok := field_value.field.derived.(^ast.Ident); name_ok {
				if index, index_ok := get_field_list_name_index(name.name, v.arg_types); index_ok {
					arg = v.arg_types[index]
				}
			}
		}

		type := arg.type
		if type == nil {
			type = arg.default_value
		}
		if type == nil {
			return {}, false
		}

		return resolve_type_expression(ast_context, type)
	case SymbolEnumValue:
		return symbol, true
	case SymbolStructValue:
		if v.poly != nil {
			if type, type_ok := get_field_list_type_at_index(v.poly.list, arg_index); type_ok {
				return resolve_type_expression(ast_context, type)
			}
		}
	case SymbolUnionValue:
		if v.poly != nil {
			if type, type_ok := get_field_list_type_at_index(v.poly.list, arg_index); type_ok {
				return resolve_type_expression(ast_context, type)
			}
		}
	}

	return {}, false
}

Implicit_Selector_Source :: enum {
	None,
	Value_Decl,
	Assign,
	Return,
	Call,
	Index,
	Comp_Lit,
	Binary,
	Switch,
	Struct_Poly,
	Union_Poly,
	Field,
}

Implicit_Selector_Result :: struct {
	symbol: Symbol,
	source: Implicit_Selector_Source,
}

@(private = "file")
resolve_implicit_selector_from_path :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	path: []^ast.Node,
) -> (result: Implicit_Selector_Result, ok: bool) {
	if len(path) < 2 {
		return {}, false
	}

	hint: Symbol
	has_hint := false
	source: Implicit_Selector_Source
	current_proc: ^ast.Proc_Lit
	current_switch: ^ast.Switch_Stmt

	for i in 0 ..< len(path) - 1 {
		node := path[i]
		child := path[i + 1]
		if node == nil || child == nil {
			continue
		}

		#partial switch n in node.derived {
		case ^ast.Value_Decl:
			has_hint = false
			if n.type != nil {
				for value in n.values {
					if path_node_is(child, value) {
						if resolved, resolved_ok := resolve_type_expression(ast_context, n.type); resolved_ok {
							hint = resolved
							has_hint = true
							source = .Value_Decl
						}
						break
					}
				}
			}
		case ^ast.Assign_Stmt:
			has_hint = false
			if len(n.lhs) == len(n.rhs) {
				for rhs, index in n.rhs {
					if path_node_is(child, rhs) {
						if resolved, resolved_ok := resolve_type_expression(ast_context, n.lhs[index]); resolved_ok {
							hint = resolved
							has_hint = true
							source = .Assign
						}
						break
					}
				}
			}
		case ^ast.Return_Stmt:
			has_hint = false
			if n.results != nil {
				return_index := 0
				matched := false
				for result, index in n.results {
					if path_node_is(child, result) {
						return_index = index
						matched = true
						break
					}
				}

				if matched {
					fn := current_proc
					if fn == nil {
						fn = position_context.function
					}
					if fn != nil && fn.type != nil && fn.type.results != nil &&
					   len(fn.type.results.list) > return_index {
						field := fn.type.results.list[return_index]
						type := field.type
						if type == nil {
							type = field.default_value
						}
						if type != nil {
							if resolved, resolved_ok := resolve_type_expression(ast_context, type); resolved_ok {
								hint = resolved
								has_hint = true
								source = .Return
							}
						}
					}
				}
			}
		case ^ast.Proc_Lit:
			current_proc = n
			has_hint = false
		case ^ast.Switch_Stmt:
			current_switch = n
			has_hint = false
		case ^ast.Case_Clause:
			has_hint = false
			if current_switch != nil && current_switch.cond != nil {
				for item in n.list {
					if path_node_is(child, item) {
						if resolved, resolved_ok := resolve_type_expression(ast_context, current_switch.cond); resolved_ok {
							hint = resolved
							has_hint = true
							source = .Switch
						}
						break
					}
				}
			}
		case ^ast.Comp_Lit:
			outer_hint := hint
			outer_has_hint := has_hint
			outer_source := source
			has_hint = false

			child_in_elems := false
			for elem in n.elems {
				if path_node_is(child, elem) {
					child_in_elems = true
					break
				}
			}

			if child_in_elems {
				comp_symbol: Symbol
				comp_ok := false
				comp_source: Implicit_Selector_Source

				if n.type != nil {
					comp_symbol, comp_ok = resolve_type_expression(ast_context, n.type)
					comp_source = .Comp_Lit
				} else if outer_has_hint {
					comp_symbol = outer_hint
					comp_ok = true
					comp_source = outer_source
				} else {
					comp_symbol, comp_ok = resolve_comp_literal(ast_context, position_context)
					comp_source = .Comp_Lit
				}

				if comp_ok {
					if resolved, resolved_ok := resolve_implicit_selector_comp_literal(
						ast_context,
						position_context,
						comp_symbol,
					); resolved_ok {
						hint = resolved
						has_hint = true
						source = comp_source
					}
				}
			}
		case ^ast.Field_Value:
			// The expected type for a field value or implicit selector field name is
			// supplied by the enclosing compound literal or call argument.
		case ^ast.Field:
			has_hint = false
			if n.type != nil && n.default_value != nil && path_node_is(child, n.default_value) {
				if resolved, resolved_ok := resolve_type_expression(ast_context, n.type); resolved_ok {
					hint = resolved
					has_hint = true
					source = .Field
				}
			}
		case ^ast.Call_Expr:
			has_hint = false
			for arg, index in n.args {
				if path_node_is(child, arg) {
					if resolved, resolved_ok := resolve_implicit_selector_call_arg_hint(ast_context, n, index); resolved_ok {
						hint = resolved
						has_hint = true
						source = .Call
					}
					break
				}
			}
		case ^ast.Index_Expr:
			has_hint = false
			if path_node_is(child, n.index) {
				if base_symbol, base_ok := resolve_type_expression(ast_context, n.expr); base_ok {
					#partial switch v in base_symbol.value {
					case SymbolFixedArrayValue:
						if len_symbol, len_ok := resolve_type_expression(ast_context, v.len);
						   len_ok && is_implicit_selector_enum_type(len_symbol) {
							hint = len_symbol
							has_hint = true
							source = .Index
						}
					case SymbolMapValue:
						if key_symbol, key_ok := resolve_type_expression(ast_context, v.key); key_ok {
							hint = key_symbol
							has_hint = true
							source = .Index
						}
					}
				}
			}
		case ^ast.Binary_Expr:
			outer_hint := hint
			outer_has_hint := has_hint
			outer_source := source
			hint = {}
			has_hint = false

			is_left := path_node_is(child, n.left)
			is_right := path_node_is(child, n.right)
			if is_left || is_right {
				other := n.right if is_left else n.left
				other_symbol, other_ok := resolve_value_type_expression(ast_context, other)
				other_typed := other_ok && !is_untyped_value_symbol(other_symbol)

				#partial switch n.op.kind {
				case .Cmp_Eq, .Not_Eq:
					if other_typed {
						hint = other_symbol
						has_hint = true
						source = .Binary
					}
				case .In, .Not_In:
					if is_left && other_ok {
						#partial switch v in other_symbol.value {
						case SymbolBitSetValue:
							if resolved, resolved_ok := resolve_type_expression(ast_context, v.expr); resolved_ok {
								hint = resolved
								has_hint = true
								source = .Binary
							}
						case SymbolMapValue:
							if resolved, resolved_ok := resolve_type_expression(ast_context, v.key); resolved_ok {
								hint = resolved
								has_hint = true
								source = .Binary
							}
						}
					}
				case:
					if other_typed {
						hint = other_symbol
						has_hint = true
						source = .Binary
					} else if outer_has_hint {
						hint = outer_hint
						has_hint = true
						source = outer_source
					}
				}
			}
		case ^ast.Paren_Expr:
			if !path_node_is(child, n.expr) {
				has_hint = false
			}
		case ^ast.Unary_Expr:
			if !path_node_is(child, n.expr) {
				has_hint = false
			}
		case ^ast.Deref_Expr:
			if !path_node_is(child, n.expr) {
				has_hint = false
			}
		case ^ast.Tag_Expr:
			if !path_node_is(child, n.expr) {
				has_hint = false
			}
		case ^ast.Selector_Expr:
			has_hint = false
		case ^ast.Selector_Call_Expr:
			if !path_node_is(child, n.call) {
				has_hint = false
			}
		case ^ast.Expr_Stmt, ^ast.Block_Stmt, ^ast.If_Stmt, ^ast.For_Stmt, ^ast.Range_Stmt,
		     ^ast.When_Stmt, ^ast.Type_Switch_Stmt:
			has_hint = false
		case:
		}
	}

	if has_hint && is_implicit_selector_enum_type(hint) {
		return Implicit_Selector_Result{symbol = hint, source = source}, true
	}

	return {}, false
}

resolve_implicit_selector_result :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	Implicit_Selector_Result,
	bool,
) {
	path := position_context.implicit_selector_path
	implicit_selector := position_context.implicit_selector_expr
	path_matches :=
		len(path) > 0 && implicit_selector != nil && rawptr(path[len(path) - 1]) == rawptr(implicit_selector)

	if !path_matches && implicit_selector != nil && len(position_context.node_path) > 0 {
		path_len := len(position_context.node_path)
		synthesized := make([]^ast.Node, path_len + 1, context.temp_allocator)
		copy(synthesized, position_context.node_path[:])
		synthesized[path_len] = cast(^ast.Node)implicit_selector
		path = synthesized
		path_matches = true
	}

	if path_matches {
		return resolve_implicit_selector_from_path(ast_context, position_context, path)
	}

	return {}, false
}

resolve_implicit_selector :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	Symbol,
	bool,
) {
	result, ok := resolve_implicit_selector_result(ast_context, position_context)
	if !ok {
		return {}, false
	}
	return result.symbol, true
}

resolve_symbol_return :: proc(ast_context: ^AstContext, symbol: Symbol, ok := true) -> (Symbol, bool) {
	if !ok {
		return symbol, ok
	}

	symbol := symbol

	if symbol.type == .Unresolved {
		if !resolve_unresolved_symbol(ast_context, &symbol) {
			return {}, false
		}
	}

	#partial switch &v in symbol.value {
	case SymbolPackageValue:
		if pkg, ok := indexer.index.collection.packages[symbol.pkg]; ok {
			if symbol.doc == "" {
				symbol.doc = construct_package_docs(pkg.doc, context.temp_allocator)
			}
			if symbol.comment == "" {
				symbol.comment = construct_package_docs(pkg.comment, context.temp_allocator)
			}
		}
		return symbol, true
	case SymbolProcedureGroupValue:
		if s, ok := resolve_function_overload(ast_context, v.group.derived.(^ast.Proc_Group)); ok {
			if s.doc == "" {
				s.doc = symbol.doc
			}
			if s.comment == "" {
				s.comment = symbol.comment
			}
			s.range = symbol.range
			s.uri = symbol.uri
			return s, true
		} else {
			return s, false
		}
	case SymbolProcedureValue:
		if v.generic {
			if resolved_symbol, ok := resolve_generic_function(
				ast_context,
				v.arg_types,
				v.return_types,
				v.inlining,
				symbol,
			); ok {
				return resolved_symbol, ok
			} else {
				return symbol, true
			}
		} else {
			return symbol, true
		}
	case SymbolUnionValue:
		if v.poly != nil {
			types := make([dynamic]^ast.Expr, ast_context.allocator)

			for type in v.types {
				append(&types, clone_expr(type, ast_context.allocator, nil))
			}

			v.types = types[:]
			v.poly = cast(^ast.Field_List)clone_type(v.poly, ast_context.allocator, nil)

			resolve_poly_union(ast_context, v.poly, &symbol)
		}
		return symbol, ok
	case SymbolStructValue:
		b := symbol_struct_value_builder_make(symbol, v, ast_context.allocator)
		if v.poly != nil {
			clear(&b.types)
			for type in v.types {
				append(&b.types, clone_expr(type, ast_context.allocator, nil))
			}
			b.poly = cast(^ast.Field_List)clone_type(v.poly, ast_context.allocator, nil)
			resolve_poly_struct(ast_context, &b, v.poly)
		}

		//expand the types and names from the using - can't be done while indexing without complicating everything(this also saves memory)
		expand_objc(ast_context, &b)
		expand_usings(ast_context, &b)
		return to_symbol(b), ok
	case SymbolGenericValue:
		ret, ok := resolve_type_expression(ast_context, v.expr)
		if symbol.type == .Variable {
			ret.type = symbol.type
		}
		if .Variable in symbol.flags {
			ret.flags |= {.Variable}
		}
		if .Mutable in symbol.flags {
			ret.flags |= {.Mutable}
		}
		return ret, ok
	}

	return symbol, true
}

resolve_unresolved_symbol :: proc(ast_context: ^AstContext, symbol: ^Symbol) -> bool {
	if symbol.type != .Unresolved {
		return true
	}

	#partial switch v in symbol.value {
	case SymbolStructValue, SymbolBitFieldValue:
		symbol.type = .Struct
	case SymbolPackageValue:
		symbol.type = .Package
	case SymbolProcedureValue, SymbolProcedureGroupValue:
		symbol.type = .Function
	case SymbolUnionValue:
		symbol.type = .Enum
	case SymbolEnumValue:
		symbol.type = .Enum
	case SymbolBitSetValue:
		symbol.type = .Enum
	case SymbolGenericValue:
		set_ast_package_set_scoped(ast_context, symbol.pkg)

		if ret, ok := resolve_type_expression(ast_context, v.expr); ok {
			symbol.type = ret.type
			// follow packages to handle things like fmt :: fmt
			if _, is_package := ret.value.(SymbolPackageValue); is_package {
				symbol.pkg = ret.pkg
			}
			symbol.signature = ret.signature
			symbol.value = ret.value
			symbol.flags |= ret.flags
			if symbol.doc == "" {
				symbol.doc = ret.doc
			}
			if symbol.comment == "" {
				symbol.comment = ret.comment
			}
		} else {
			return false
		}
	}

	return true
}

// Resolves the location of the underlying type of the identifier
resolve_location_type_identifier :: proc(ast_context: ^AstContext, node: ast.Ident) -> (Symbol, bool) {
	if local, ok := get_local(ast_context^, node); ok {
		#partial switch n in local.rhs.derived {
		case ^ast.Ident:
			return resolve_location_identifier(ast_context, n^)
		case ^ast.Basic_Lit:
			return {}, true
		case ^ast.Array_Type:
			return resolve_location_type_expression(ast_context, n.elem)
		case ^ast.Dynamic_Array_Type:
			return resolve_location_type_expression(ast_context, n.elem)
		case ^ast.Fixed_Capacity_Dynamic_Array_Type:
			return resolve_location_type_expression(ast_context, n.elem)
		case ^ast.Pointer_Type:
			return resolve_location_type_expression(ast_context, n.elem)
		case ^ast.Multi_Pointer_Type:
			return resolve_location_type_expression(ast_context, n.elem)
		case ^ast.Matrix_Type:
			return resolve_location_type_expression(ast_context, n.elem)
		case ^ast.Map_Type:
			if symbol, ok := resolve_location_type_expression(ast_context, n.value); ok {
				return symbol, ok
			}
			return resolve_location_type_expression(ast_context, n.key)
		case ^ast.Comp_Lit:
			return resolve_location_type_expression(ast_context, n.type)
		case ^ast.Selector_Expr:
			return resolve_selector_expression(ast_context, n)
		case ^ast.Unary_Expr:
			return resolve_location_type_expression(ast_context, n.expr)
		case ^ast.Type_Cast:
			return resolve_location_type_expression(ast_context, n.type)
		}
	} else if global, ok := ast_context.globals[node.name]; ok {
		// Ideally we'd have a way to extract the full symbol of a global, but for now
		// this seems to work. We may need to add more cases though.
		if v, ok := global.expr.derived.(^ast.Proc_Lit); ok {
			if symbol, ok := resolve_type_expression(ast_context, global.name_expr); ok {
				return symbol, ok
			}
		}
	}
	return resolve_location_identifier(ast_context, node)
}

resolve_location_identifier :: proc(ast_context: ^AstContext, node: ast.Ident) -> (Symbol, bool) {
	symbol: Symbol

	spall.trace(#procedure, node.name)

	if local, ok := get_local(ast_context^, node); ok {
		symbol.range = common.get_token_range(local.lhs, ast_context.file.src)
		uri := common.create_uri(local.lhs.pos.file, ast_context.allocator)
		symbol.pkg = ast_context.document_package
		symbol.uri = uri.uri
		symbol.flags |= {.Local}
		return symbol, true
	}

	fullpath := node.pos.file
	if ast_context.use_usings && fullpath == ast_context.fullpath {
		usings := get_using_packages(ast_context)

		for pkg in usings {
			if symbol, ok := lookup(node.name, pkg, node.pos.file); ok {
				return symbol, ok
			}
		}
	}

	if global, ok := ast_context.globals[node.name]; ok {
		symbol.range = common.get_token_range(global.name_expr, ast_context.file.src)
		uri := common.create_uri(global.expr.pos.file, ast_context.allocator)
		symbol.pkg = ast_context.document_package
		symbol.uri = uri.uri
		return symbol, true
	}

	if imp, ok := lookup_document_import(ast_context, fullpath, node.name); ok && imp.name != ast_context.current_package {
		symbol := Symbol {
			type  = .Package,
			pkg   = imp.name,
			value = SymbolPackageValue{},
			range = imp.range,
		}

		try_build_package(symbol.pkg)

		return symbol, true
	}

	pkg := get_package_from_node(node)
	if symbol, ok := lookup(node.name, pkg, node.pos.file); ok {
		return symbol, ok
	}

	if symbol, ok := lookup(node.name, "$builtin", node.pos.file); ok {
		return symbol, ok
	}

	return {}, false
}

resolve_location_proc_param_name :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	ident := position_context.field_value.field.derived.(^ast.Ident) or_return
	call := position_context.call.derived.(^ast.Call_Expr) or_return
	symbol = resolve_type_expression(ast_context, call) or_return

	reset_ast_context(ast_context)
	if value, ok := symbol.value.(SymbolProcedureValue); ok {
		if arg_name, ok := get_proc_arg_name_from_name(value, ident.name); ok {
			symbol.range = common.get_token_range(arg_name, ast_context.file.src)
		}
	}
	return symbol, true
}

resolve_type_location_proc_param_name :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	call_symbol: Symbol,
	ok: bool,
) {
	ident := position_context.field_value.field.derived.(^ast.Ident) or_return
	call := position_context.call.derived.(^ast.Call_Expr) or_return
	call_symbol = resolve_type_expression(ast_context, call) or_return

	reset_ast_context(ast_context)
	if value, ok := call_symbol.value.(SymbolProcedureValue); ok {
		for arg in value.arg_types {
			for name_expr in arg.names {
				if name, ok := name_expr.derived.(^ast.Ident); ok {
					if name.name == ident.name {
						type := arg.type
						if type == nil {
							type = arg.default_value
						}
						if symbol, ok := resolve_type_expression(ast_context, type); ok {
							symbol.type_pkg = symbol.pkg
							symbol.type_name = symbol.name
							symbol.pkg = call_symbol.name
							symbol.name = ident.name
							symbol.type = .Field
							return symbol, true
						}
					}
				}
			}
		}
	}
	return call_symbol, false
}

// resolves the underlying location of type of the named param
resolve_location_proc_param_name_type :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	call_symbol: Symbol,
	ok: bool,
) {
	ident := position_context.field_value.field.derived.(^ast.Ident) or_return
	call := position_context.call.derived.(^ast.Call_Expr) or_return
	call_symbol = resolve_type_expression(ast_context, call) or_return

	reset_ast_context(ast_context)
	if value, ok := call_symbol.value.(SymbolProcedureValue); ok {
		if arg_type, ok := get_proc_arg_type_from_name(value, ident.name); ok {
			if symbol, ok := resolve_location_type_expression(ast_context, arg_type.type); ok {
				return symbol, true
			}
		}
		if symbol, ok := resolve_location_type_expression(ast_context, position_context.field_value.value); ok {
			return symbol, true
		}
	}
	return call_symbol, false
}

resolve_location_comp_lit_field :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	spall.trace(#procedure)

	reset_ast_context(ast_context)

	set_ast_package_set_scoped(ast_context, ast_context.document_package)

	symbol = resolve_comp_literal(ast_context, position_context) or_return

	if field, ok := position_context.field_value.field.derived.(^ast.Ident); ok {
		if struct_value, ok := symbol.value.(SymbolStructValue); ok {
			for name, i in struct_value.names {
				if name == field.name {
					symbol.range = struct_value.ranges[i]
				}
			}
		} else if bit_field_value, ok := symbol.value.(SymbolBitFieldValue); ok {
			for name, i in bit_field_value.names {
				if name == field.name {
					symbol.range = bit_field_value.ranges[i]
				}
			}
		}
	} else if field, ok := position_context.field_value.field.derived.(^ast.Implicit_Selector_Expr); ok {
		return resolve_location_implicit_selector(ast_context, position_context, field)
	}


	return symbol, true
}

resolve_location_implicit_selector :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	implicit_selector: ^ast.Implicit_Selector_Expr,
) -> (
	symbol: Symbol,
	ok: bool,
) {
	spall.trace(#procedure)

	reset_ast_context(ast_context)

	set_ast_package_set_scoped(ast_context, ast_context.document_package)

	position_context.implicit_selector_expr = implicit_selector
	symbol, ok = resolve_implicit_selector(ast_context, position_context)
	if !ok do return {}, false

	#partial switch v in symbol.value {
	case SymbolEnumValue:
		for name, i in v.names {
			if strings.compare(name, implicit_selector.field.name) == 0 {
				symbol.range = v.ranges[i]
				symbol.uri = v.uri
				return symbol, true
			}
		}
	case SymbolUnionValue:
		for type in v.types {
			enum_symbol := resolve_type_expression(ast_context, type) or_return
			if value, ok := enum_symbol.value.(SymbolEnumValue); ok {
				for name, i in value.names {
					if strings.compare(name, implicit_selector.field.name) == 0 {
						symbol.range = value.ranges[i]
						symbol.uri = value.uri
						return symbol, true
					}
				}
			}
		}
		return {}, false
	case SymbolBitSetValue:
		enum_symbol := resolve_type_expression(ast_context, v.expr) or_return
		if value, ok := enum_symbol.value.(SymbolEnumValue); ok {
			for name, i in value.names {
				if strings.compare(name, implicit_selector.field.name) == 0 {
					symbol.range = value.ranges[i]
					symbol.uri = value.uri
					return symbol, true
				}
			}
		}
		return {}, false

	}

	return {}, false
}

resolve_container_allocator :: proc(ast_context: ^AstContext, container_name: string) -> (Symbol, bool) {
	for built in indexer.builtin_packages {
		if symbol, ok := lookup(container_name, built, ast_context.fullpath); ok {
			if v, ok := symbol.value.(SymbolStructValue); ok {
				for name, i in v.names {
					if name == "allocator" {
						if symbol, ok := resolve_type_expression(ast_context, v.types[i]); ok {
							construct_struct_field_symbol(&symbol, container_name, v, i)
							build_documentation(ast_context, &symbol, true)
							return symbol, true
						}
					}
				}
			}
		}
	}

	return {}, false
}

resolve_container_allocator_location :: proc(ast_context: ^AstContext, container_name: string) -> (Symbol, bool) {
	for built in indexer.builtin_packages {
		if symbol, ok := lookup(container_name, built, ast_context.fullpath); ok {
			if v, ok := symbol.value.(SymbolStructValue); ok {
				for name, i in v.names {
					if name == "allocator" {
						symbol.range = v.ranges[i]
						symbol.type = .Field
						return symbol, true
					}
				}
			}
		}
	}

	return {}, false
}

is_offset_of_call :: proc(ast_context: ^AstContext, call: ^ast.Call_Expr) -> bool {
	if call == nil || len(call.args) != 2 {
		return false
	}

	ident, ok := call.expr.derived.(^ast.Ident)
	if !ok || ident.name != "offset_of" {
		return false
	}

	symbol, found := resolve_location_identifier(ast_context, ident^)
	return found && symbol.pkg == "$builtin"
}

resolve_offset_of_field :: proc(ast_context: ^AstContext, call: ^ast.Call_Expr) -> (symbol: Symbol, ok: bool) {
	if !is_offset_of_call(ast_context, call) {
		return {}, false
	}

	member, member_ok := call.args[1].derived.(^ast.Ident)
	if !member_ok {
		return {}, false
	}

	type_symbol, type_ok := resolve_type_expression(ast_context, call.args[0])
	if !type_ok {
		return {}, false
	}

	#partial switch v in type_symbol.value {
	case SymbolStructValue:
		for name, i in v.names {
			if strings.compare(name, member.name) != 0 {
				continue
			}

			symbol = type_symbol
			if v.from_usings[i] != -1 || symbol_struct_value_has_objc_ivar(v, i) {
				symbol.uri = common.create_uri(v.types[i].pos.file, ast_context.allocator).uri
			}
			symbol.range = v.ranges[i]
			symbol.type = .Field
			symbol.name = name
			return symbol, true
		}
	case SymbolBitFieldValue:
		for name, i in v.names {
			if strings.compare(name, member.name) != 0 {
				continue
			}

			symbol = type_symbol
			symbol.range = v.ranges[i]
			symbol.type = .Field
			symbol.name = name
			return symbol, true
		}
	}

	return {}, false
}

resolve_location_selector :: proc(ast_context: ^AstContext, selector_expr: ^ast.Node) -> (symbol: Symbol, ok: bool) {
	reset_ast_context(ast_context)

	set_ast_package_set_scoped(ast_context, ast_context.document_package)

	selector: ^ast.Selector_Expr
	if value, ok := selector_expr.derived.(^ast.Selector_Expr); ok {
		selector = value
	} else if value, ok := selector_expr.derived.(^ast.Selector_Call_Expr); ok {
		selector = value.expr.derived.(^ast.Selector_Expr) or_return
	}

	if selector != nil {
		ast_context.use_usings = false
		defer ast_context.use_usings = true

		symbol = resolve_type_expression(ast_context, selector.expr) or_return
		return resolve_symbol_selector(ast_context, selector, symbol)
	}

	return {}, false
}

resolve_symbol_selector :: proc(
	ast_context: ^AstContext,
	selector: ^ast.Selector_Expr,
	symbol: Symbol,
) -> (
	Symbol,
	bool,
) {
	spall.trace(#procedure)

	field: string
	symbol := symbol

	if selector.field != nil {
		#partial switch v in selector.field.derived {
		case ^ast.Ident:
			field = v.name
		}
	}

	#partial switch v in symbol.value {
	case SymbolEnumValue:
		for name, i in v.names {
			if strings.compare(name, field) == 0 {
				symbol.range = v.ranges[i]
				symbol.uri = v.uri
				symbol.type = .EnumMember
			}
		}
	case SymbolStructValue:
		for name, i in v.names {
			if strings.compare(name, field) == 0 {
				if v.from_usings[i] != -1 || symbol_struct_value_has_objc_ivar(v, i) {
					symbol.uri = common.create_uri(v.types[i].pos.file, context.temp_allocator).uri
				}
				symbol.range = v.ranges[i]
				symbol.type = .Field
			}
		}
	case SymbolBitFieldValue:
		for name, i in v.names {
			if strings.compare(name, field) == 0 {
				symbol.range = v.ranges[i]
				symbol.type = .Field
			}
		}
	case SymbolPackageValue:
		if pkg, ok := lookup(field, symbol.pkg, ast_context.fullpath); ok {
			symbol.range = pkg.range
			symbol.uri = pkg.uri
		} else {
			return {}, false
		}
	case SymbolProcedureValue:
		return_type := v.return_types[0].type if len(v.return_types) == 1 else nil
		if call, ok := get_completed_call(selector.expr); ok {
			return_types := get_proc_return_types(ast_context, symbol, call, true)
			if len(return_types) == 1 {
				return_type = return_types[0]
			}
		}
		if return_type == nil {
			return {}, false
		}
		if s, ok := resolve_type_expression(ast_context, return_type); ok {
			return resolve_symbol_selector(ast_context, selector, s)
		}
	case SymbolSliceValue:
		return resolve_soa_selector_field(ast_context, symbol, v.expr, nil, field)
	case SymbolDynamicArrayValue:
		if field == "allocator" {
			return resolve_container_allocator_location(ast_context, "Raw_Dynamic_Array")
		}
		return resolve_soa_selector_field(ast_context, symbol, v.expr, nil, field)
	case SymbolFixedArrayValue:
		return resolve_soa_selector_field(ast_context, symbol, v.expr, v.len, field)
	case SymbolMapValue:
		if field == "allocator" {
			return resolve_container_allocator_location(ast_context, "Raw_Map")
		}
	}

	return symbol, true
}


resolve_first_symbol_from_binary_expression :: proc(
	ast_context: ^AstContext,
	binary: ^ast.Binary_Expr,
) -> (
	Symbol,
	bool,
) {
	if binary.left != nil {
		if ident, ok := binary.left.derived.(^ast.Ident); ok {
			if s, ok := resolve_type_identifier(ast_context, ident^); ok {
				return s, ok
			}
		} else if expr, ok := binary.left.derived.(^ast.Binary_Expr); ok {
			if s, ok := resolve_first_symbol_from_binary_expression(ast_context, expr); ok {
				return s, ok
			}
		} else if s, ok := resolve_value_type_expression(ast_context, binary.left); ok {
			return s, ok
		}
	}

	if binary.right != nil {
		if ident, ok := binary.right.derived.(^ast.Ident); ok {
			if s, ok := resolve_type_identifier(ast_context, ident^); ok {
				return s, ok
			}
		} else if expr, ok := binary.right.derived.(^ast.Binary_Expr); ok {
			if s, ok := resolve_first_symbol_from_binary_expression(ast_context, expr); ok {
				return s, ok
			}
		} else if s, ok := resolve_value_type_expression(ast_context, binary.right); ok {
			return s, ok
		}
	}

	return {}, false
}

@(private = "file")
resolve_binary_operand_type :: proc(ast_context: ^AstContext, expr: ^ast.Expr) -> (Symbol, bool) {
	#partial switch v in expr.derived {
	case ^ast.Call_Expr:
		if symbol, ok := resolve_type_expression(ast_context, v); ok {
			if _, is_proc := symbol.value.(SymbolProcedureValue); is_proc {
				return_types := get_proc_return_types(ast_context, symbol, v, true)
				if len(return_types) > 0 {
					return resolve_type_expression(ast_context, return_types[0])
				}
				return {}, false
			}
			return symbol, true
		}
		return {}, false
	case ^ast.Selector_Call_Expr:
		if symbol, ok := resolve_type_expression(ast_context, v); ok {
			if _, is_proc := symbol.value.(SymbolProcedureValue); is_proc {
				return_types := get_proc_return_types(ast_context, symbol, v.call, true)
				if len(return_types) > 0 {
					return resolve_type_expression(ast_context, return_types[0])
				}
				return {}, false
			}
			return symbol, true
		}
		return {}, false
	}

	return resolve_type_expression(ast_context, expr)
}

resolve_binary_expression :: proc(ast_context: ^AstContext, binary: ^ast.Binary_Expr) -> (Symbol, bool) {
	if binary.left == nil || binary.right == nil {
		return {}, false
	}

	set_ast_package_scoped(ast_context)

	symbol_a, symbol_b: Symbol
	ok_a, ok_b: bool

	#partial switch binary.op.kind {
	case .Cmp_Eq, .Gt, .Gt_Eq, .Lt, .Lt_Eq, .Not_Eq, .In, .Not_In:
		symbol_a.value = SymbolUntypedValue {
			type = .Bool,
		}
		return symbol_a, true
	case .Shl, .Shr:
		return resolve_type_expression(ast_context, binary.left)
	}

	if expr, ok := binary.left.derived.(^ast.Binary_Expr); ok {
		symbol_a, ok_a = resolve_binary_expression(ast_context, expr)
	} else {
		ast_context.use_locals = true
		symbol_a, ok_a = resolve_binary_operand_type(ast_context, binary.left)
	}

	if expr, ok := binary.right.derived.(^ast.Binary_Expr); ok {
		symbol_b, ok_b = resolve_binary_expression(ast_context, expr)
	} else {
		ast_context.use_locals = true
		symbol_b, ok_b = resolve_binary_operand_type(ast_context, binary.right)
	}

	if symbol, ok := symbol_a.value.(SymbolProcedureValue); ok && len(symbol.return_types) > 0 {
		symbol_a, ok_a = resolve_type_expression(
			ast_context,
			symbol.return_types[0].type != nil ? symbol.return_types[0].type : symbol.return_types[0].default_value,
		)
	}

	if symbol, ok := symbol_b.value.(SymbolProcedureValue); ok && len(symbol.return_types) > 0 {
		symbol_b, ok_b = resolve_type_expression(
			ast_context,
			symbol.return_types[0].type != nil ? symbol.return_types[0].type : symbol.return_types[0].default_value,
		)
	}

	if !ok_a || !ok_b {
		// we return the type that was correctly resolved, if one of them was
		if ok_a {
			return symbol_a, true
		}
		if ok_b {
			return symbol_b, true
		}
		return {}, false
	}


	matrix_value_a, is_matrix_a := symbol_a.value.(SymbolMatrixValue)
	matrix_value_b, is_matrix_b := symbol_b.value.(SymbolMatrixValue)

	vector_value_a, is_vector_a := symbol_a.value.(SymbolFixedArrayValue)
	vector_value_b, is_vector_b := symbol_b.value.(SymbolFixedArrayValue)

	//Handle matrix multication specially because it can actual change the return type dimension
	if is_matrix_a && is_matrix_b && binary.op.kind == .Mul {
		symbol_a.value = SymbolMatrixValue {
			expr = matrix_value_a.expr,
			x    = matrix_value_a.x,
			y    = matrix_value_b.y,
		}
		return symbol_a, true
	} else if is_matrix_a && is_vector_b && binary.op.kind == .Mul {
		symbol_a.value = SymbolFixedArrayValue {
			expr = matrix_value_a.expr,
			len  = matrix_value_a.y,
		}
		return symbol_a, true

	} else if is_vector_a && is_matrix_b && binary.op.kind == .Mul {
		symbol_a.value = SymbolFixedArrayValue {
			expr = matrix_value_b.expr,
			len  = matrix_value_b.x,
		}
		return symbol_a, true
	} else if is_vector_a && !is_matrix_b && !is_vector_b && binary.op.kind == .Mul {
		return symbol_a, true
	} else if is_vector_b && !is_matrix_a && !is_vector_a && binary.op.kind == .Mul {
		return symbol_b, true
	} else if is_matrix_a && !is_matrix_b && !is_vector_b && binary.op.kind == .Mul {
		return symbol_a, true
	} else if is_matrix_b && !is_matrix_a && !is_vector_a && binary.op.kind == .Mul {
		return symbol_b, true
	}

	if value_a, ok := symbol_a.value.(SymbolUntypedValue); ok {
		if value_b, ok := symbol_b.value.(SymbolUntypedValue); ok {
			if value_a.type == .Float {
				return symbol_a, true
			}
			return symbol_b, true
		} else {
			return symbol_b, ok_b
		}
	}
	//Otherwise just choose the first type, we do not handle error cases - that is done with the checker
	return symbol_a, ok_a
}

find_position_in_call_param :: proc(position_context: ^DocumentPositionContext, call: ast.Call_Expr) -> (int, bool) {
	if call.args == nil {
		return 0, false
	}

	for arg, i in call.args {
		if position_in_node(arg, position_context.position) {
			return i, true
		}
	}

	return len(call.args) - 1, true
}

find_position_in_field_list :: proc(
	position_context: ^DocumentPositionContext,
	field_list: ^ast.Field_List,
) -> (
	int,
	bool,
) {
	if field_list == nil {
		return 0, false
	}

	index := 0
	for field in field_list.list {
		if position_in_node(field.type, position_context.position) {
			return index, true
		} else if position_in_node(field.default_value, position_context.position) {
			return index, true
		}
		for name in field.names {
			if position_in_node(name, position_context.position) {
				return index, true
			}
			index += 1
		}
	}
	return 0, false
}

get_call_argument_type :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	call: ^ast.Call_Expr,
) -> (
	expr: ^ast.Expr,
	ok: bool,
) {
	index := find_position_in_call_param(position_context, call^) or_return
	symbol := resolve_type_expression(ast_context, call) or_return
	value := symbol.value.(SymbolProcedureValue) or_return

	arg: ^ast.Field
	if field, ok := call.args[index].derived.(^ast.Field_Value); ok {
		ident := field.field.derived.(^ast.Ident) or_return
		arg = get_proc_arg_type_from_name(value, ident.name) or_return
	} else {
		arg = get_proc_arg_type_from_index(value, index) or_return
	}

	if arg.type == nil {
		return arg.default_value, true
	}

	return arg.type, true
}

make_pointer_ast :: proc(ast_context: ^AstContext, elem: ^ast.Expr) -> ^ast.Pointer_Type {
	pointer := new_type(ast.Pointer_Type, elem.pos, elem.end, ast_context.allocator)
	pointer.elem = elem
	return pointer
}

make_bool_ast :: proc(ast_context: ^AstContext, pos: tokenizer.Pos, end: tokenizer.Pos) -> ^ast.Ident {
	ident := new_type(ast.Ident, pos, end, ast_context.allocator)
	ident.name = "bool"
	return ident
}

make_int_ast :: proc(ast_context: ^AstContext, pos: tokenizer.Pos, end: tokenizer.Pos) -> ^ast.Ident {
	ident := new_type(ast.Ident, pos, end, ast_context.allocator)
	ident.name = "int"
	return ident
}

make_rune_ast :: proc(ast_context: ^AstContext, pos: tokenizer.Pos, end: tokenizer.Pos) -> ^ast.Ident {
	ident := new_type(ast.Ident, pos, end, ast_context.allocator)
	ident.name = "rune"
	return ident
}


make_ident_ast :: proc(ast_context: ^AstContext, pos: tokenizer.Pos, end: tokenizer.Pos, name: string) -> ^ast.Ident {
	ident := new_type(ast.Ident, pos, end, ast_context.allocator)
	ident.name = name
	return ident
}

make_int_basic_value :: proc(
	ast_context: ^AstContext,
	n: int,
	pos: tokenizer.Pos,
	end: tokenizer.Pos,
) -> ^ast.Basic_Lit {
	basic := new_type(ast.Basic_Lit, pos, end, ast_context.allocator)
	basic.tok.text = fmt.tprintf("%v", n)
	return basic
}

get_package_from_node :: proc(node: ast.Node) -> string {
	return get_package_from_filepath(node.pos.file)
}

get_package_from_filepath :: proc(file_path: string) -> string {
	slashed, _ := filepath.replace_separators(file_path, '/', context.temp_allocator)
	ret := path.dir(slashed, context.temp_allocator)
	return ret
}

wrap_pointer :: proc(expr: ^ast.Expr, times: int, allocator := context.temp_allocator) -> ^ast.Expr {
	expr := expr

	for i in 0 ..< times {
		new_pointer := new_type(ast.Pointer_Type, expr.pos, expr.end, allocator)

		new_pointer.elem = expr

		expr = new_pointer
	}

	return expr
}

get_using_packages :: proc(ast_context: ^AstContext) -> []string {
	usings := make([]string, len(ast_context.usings), context.temp_allocator)

	if len(ast_context.usings) == 0 {
		return usings
	}

	//probably map instead
	for u, i in ast_context.usings {
		for imp in ast_context.imports {
			if u.pkg_name == imp.name {
				usings[i] = imp.name
			}
		}
	}

	return usings
}

// Returns whether the provided package is being used with a `using` statement
is_using_package :: proc(ast_context: ^AstContext, pkg: string) -> bool {
	for u in ast_context.usings {
		if strings.compare(pkg, u.pkg_name) == 0 {
			return true
		}
	}
	return false
}

get_symbol_pkg_name :: proc(ast_context: ^AstContext, symbol: ^Symbol) -> string {
	return get_pkg_name(ast_context, symbol.pkg)
}

get_pkg_name :: proc(ast_context: ^AstContext, pkg: string) -> string {
	name := path.base(pkg, false, context.temp_allocator)
	for imp in ast_context.imports {
		if imp.base_original == name {
			return imp.base
		}
	}

	return name
}


make_symbol_procedure_from_ast :: proc(
	ast_context: ^AstContext,
	n: ^ast.Node,
	v: ast.Proc_Type,
	name: string,
	attributes: []^ast.Attribute,
	type: bool,
	inlining: ast.Proc_Inlining,
	where_clauses: []^ast.Expr,
) -> Symbol {
	pkg := ""
	if n != nil {
		pkg = get_package_from_node(n^)
	}
	symbol := Symbol {
		range = common.get_token_range(v, ast_context.file.src),
		type  = .Function if !type else .Type_Function,
		pkg   = pkg,
		name  = name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	return_types := make([dynamic]^ast.Field, ast_context.allocator)
	arg_types := make([dynamic]^ast.Field, ast_context.allocator)

	if v.results != nil {
		for ret in v.results.list {
			append(&return_types, ret)
		}
	}

	if v.params != nil {
		for param in v.params.list {
			append(&arg_types, param)
		}
	}

	if expr, ok := ast_context.globals[name]; ok {
		if expr.deprecated {
			symbol.flags |= {.Distinct}
		}
	}

	symbol.value = SymbolProcedureValue {
		return_types       = return_types[:],
		orig_return_types  = return_types[:],
		arg_types          = arg_types[:],
		orig_arg_types     = arg_types[:],
		generic            = v.generic,
		diverging          = v.diverging,
		calling_convention = v.calling_convention,
		tags               = v.tags,
		attributes         = attributes,
		inlining           = inlining,
		where_clauses      = where_clauses,
	}

	if _, ok := get_attribute_objc_name(attributes, name); ok {
		symbol.flags |= {.ObjC}
		if get_attribute_objc_is_class_method(attributes) {
			symbol.flags |= {.ObjCIsClassMethod}
		}
	}

	return symbol
}

make_symbol_array_from_ast :: proc(ast_context: ^AstContext, v: ast.Array_Type, name: ast.Ident) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v.node, ast_context.file.src),
		type  = .Type,
		pkg   = get_package_from_node(v.node),
		name  = name.name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	if v.len != nil {
		symbol.value = SymbolFixedArrayValue {
			expr = v.elem,
			len  = v.len,
		}
	} else {
		symbol.value = SymbolSliceValue {
			expr = v.elem,
		}
	}

	if array_is_soa(v) {
		symbol.flags |= {.Soa}
	}
	if array_is_simd(v) {
		symbol.flags |= {.Simd}
	}

	return symbol
}

make_symbol_dynamic_array_from_ast :: proc(
	ast_context: ^AstContext,
	v: ast.Dynamic_Array_Type,
	name: ast.Ident,
) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v.node, ast_context.file.src),
		type  = .Type,
		pkg   = get_package_from_node(v.node),
		name  = name.name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	symbol.value = SymbolDynamicArrayValue {
		expr = v.elem,
	}


	if dynamic_array_is_soa(v) {
		symbol.flags |= {.Soa}
	}

	return symbol
}

make_symbol_fixed_cap_dynamic_array_from_ast :: proc(
	ast_context: ^AstContext,
	v: ast.Fixed_Capacity_Dynamic_Array_Type,
	name: ast.Ident,
) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v.node, ast_context.file.src),
		type  = .Type,
		pkg   = get_package_from_node(v.node),
		name  = name.name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	symbol.value = SymbolDynamicArrayValue {
		expr = v.elem,
		cap  = v.capacity,
	}


	if fixed_cap_dynamic_array_is_soa(v) {
		symbol.flags |= {.Soa}
	}

	return symbol
}

make_symbol_matrix_from_ast :: proc(ast_context: ^AstContext, v: ast.Matrix_Type, name: ast.Ident) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v.node, ast_context.file.src),
		type  = .Type,
		pkg   = get_package_from_node(v.node),
		name  = name.name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	symbol.value = SymbolMatrixValue {
		expr = v.elem,
		x    = v.row_count,
		y    = v.column_count,
	}

	return symbol
}


make_symbol_multi_pointer_from_ast :: proc(
	ast_context: ^AstContext,
	v: ast.Multi_Pointer_Type,
	name: ast.Ident,
) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v.node, ast_context.file.src),
		type  = .Type,
		pkg   = get_package_from_node(v.node),
		name  = name.name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	symbol.value = SymbolMultiPointerValue {
		expr = v.elem,
	}

	return symbol
}

make_symbol_map_from_ast :: proc(ast_context: ^AstContext, v: ast.Map_Type, name: ast.Ident) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v.node, ast_context.file.src),
		type  = .Type,
		pkg   = get_package_from_node(v.node),
		name  = name.name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	symbol.value = SymbolMapValue {
		key   = v.key,
		value = v.value,
	}

	return symbol
}

make_symbol_basic_type_from_ast :: proc(ast_context: ^AstContext, n: ^ast.Ident) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(n^, ast_context.file.src),
		type  = .Variable,
		pkg   = get_package_from_node(n^),
	}

	symbol.value = SymbolBasicValue {
		ident = n,
	}

	return symbol
}

make_symbol_label_from_ast :: proc(ast_context: ^AstContext, n: ^ast.Ident) -> Symbol {
	symbol := Symbol {
		name  = n.name,
		range = common.get_token_range(n^, ast_context.file.src),
		uri   = ast_context.uri,
		type  = .Variable,
		pkg   = get_package_from_node(n^),
		flags = {.Local, .Variable, .Mutable},
	}

	symbol.value = SymbolLabelValue{}
	return symbol
}

make_symbol_poly_type_from_ast :: proc(ast_context: ^AstContext, n: ^ast.Ident) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(n^, ast_context.file.src),
		type  = .Variable,
		pkg   = get_package_from_node(n^),
	}

	symbol.value = SymbolPolyTypeValue {
		ident = n,
	}

	return symbol
}

make_symbol_union_from_ast :: proc(
	ast_context: ^AstContext,
	v: ast.Union_Type,
	name: string,
	inlined := false,
) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v, ast_context.file.src),
		type  = .Union,
		pkg   = get_package_from_node(v.node),
		name  = name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	if inlined {
		symbol.flags |= {.Anonymous}
		symbol.name = "union"
	}

	types := make([dynamic]^ast.Expr, ast_context.allocator)

	for variant in v.variants {
		if v.poly_params != nil {
			append(&types, clone_type(variant, ast_context.allocator, nil))
		} else {
			append(&types, variant)
		}
	}

	docs, comments := get_field_docs_and_comments(ast_context.file, v.variants, ast_context.allocator)

	symbol.value = SymbolUnionValue {
		types         = types[:],
		poly          = v.poly_params,
		docs          = docs[:],
		comments      = comments[:],
		kind          = v.kind,
		align         = v.align,
		where_clauses = v.where_clauses,
	}

	if v.poly_params != nil {
		resolve_poly_union(ast_context, v.poly_params, &symbol)
	}

	return symbol
}

make_symbol_enum_from_ast :: proc(
	ast_context: ^AstContext,
	v: ast.Enum_Type,
	name: string,
	inlined := false,
) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v, ast_context.file.src),
		type  = .Enum,
		name  = name,
		pkg   = get_package_from_node(v.node),
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	if inlined {
		symbol.flags |= {.Anonymous}
		symbol.name = "enum"
	}


	names := make([dynamic]string, ast_context.allocator)
	ranges := make([dynamic]common.Range, ast_context.allocator)
	values := make([dynamic]^ast.Expr, ast_context.allocator)

	for n in v.fields {
		name, range, value := get_enum_field_name_range_value(n, ast_context.file.src)
		append(&names, name)
		append(&ranges, range)
		append(&values, value)
	}

	docs, comments := get_field_docs_and_comments(ast_context.file, v.fields, ast_context.allocator)

	symbol.value = SymbolEnumValue {
		names     = names[:],
		ranges    = ranges[:],
		uri       = symbol.uri,
		base_type = v.base_type,
		values    = values[:],
		docs      = docs[:],
		comments  = comments[:],
	}

	return symbol
}

get_enum_field_name_range_value :: proc(n: ^ast.Expr, document_text: string) -> (string, common.Range, ^ast.Expr) {
	if ident, ok := n.derived.(^ast.Ident); ok {
		return ident.name, common.get_token_range(ident, document_text), nil
	}
	if field, ok := n.derived.(^ast.Field_Value); ok {
		if ident, ok := field.field.derived.(^ast.Ident); ok {
			return ident.name, common.get_token_range(ident, document_text), field.value
		} else if binary, ok := field.field.derived.(^ast.Binary_Expr); ok {
			return binary.left.derived.(^ast.Ident).name, common.get_token_range(binary, document_text), binary.right
		}
	}
	return "", {}, nil
}

get_enum_field_name :: proc(n: ^ast.Expr) -> ^ast.Ident {
	if ident, ok := n.derived.(^ast.Ident); ok {
		return ident
	}
	if field, ok := n.derived.(^ast.Field_Value); ok {
		if ident, ok := field.field.derived.(^ast.Ident); ok {
			return ident
		} else if binary, ok := field.field.derived.(^ast.Binary_Expr); ok {
			return binary.left.derived.(^ast.Ident)
		}
	}
	return nil
}

make_symbol_bitset_from_ast :: proc(
	ast_context: ^AstContext,
	v: ast.Bit_Set_Type,
	ident: ast.Ident,
	inlined := false,
) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v, ast_context.file.src),
		type  = .Enum,
		name  = ident.name,
		pkg   = get_package_from_node(v.node),
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	if inlined {
		symbol.flags |= {.Anonymous}
		symbol.name = "bitset"
	}

	symbol.value = SymbolBitSetValue {
		expr       = v.elem,
		underlying = v.underlying,
	}

	return symbol
}

make_symbol_struct_from_ast :: proc(
	ast_context: ^AstContext,
	v: ^ast.Struct_Type,
	name: string,
	attributes: []^ast.Attribute,
	inlined := false,
) -> Symbol {
	node := v.node
	symbol := Symbol {
		range = common.get_token_range(v, ast_context.file.src),
		type  = .Struct,
		pkg   = get_package_from_node(v.node),
		name  = name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	if inlined {
		symbol.flags |= {.Anonymous}
		symbol.name = "struct"
	}

	b := symbol_struct_value_builder_make(symbol, ast_context.allocator)
	write_struct_type(ast_context, &b, v, attributes, -1)
	symbol = to_symbol(b)
	return symbol
}

make_symbol_bit_field_from_ast :: proc(
	ast_context: ^AstContext,
	v: ^ast.Bit_Field_Type,
	name: string,
	inlined := false,
) -> Symbol {
	symbol := Symbol {
		range = common.get_token_range(v, ast_context.file.src),
		type  = .Struct,
		pkg   = get_package_from_node(v.node),
		name  = name,
		uri   = common.create_uri(v.pos.file, ast_context.allocator).uri,
	}

	if inlined {
		symbol.flags |= {.Anonymous}
		symbol.name = "bit_field"
	}

	names := make([dynamic]string, ast_context.allocator)
	types := make([dynamic]^ast.Expr, ast_context.allocator)
	ranges := make([dynamic]common.Range, 0, ast_context.allocator)
	docs := make([dynamic]^ast.Comment_Group, 0, ast_context.allocator)
	comments := make([dynamic]^ast.Comment_Group, 0, ast_context.allocator)
	bit_sizes := make([dynamic]^ast.Expr, 0, ast_context.allocator)

	for field in v.fields {
		if identifier, ok := field.name.derived.(^ast.Ident); ok && field.type != nil {
			append(&names, identifier.name)
			append(&types, field.type)
			append(&ranges, common.get_token_range(identifier, ast_context.file.src))
			append(&docs, field.docs)
			append(&comments, field.comments)
			append(&bit_sizes, field.bit_size)
		}
	}

	symbol.value = SymbolBitFieldValue {
		backing_type = v.backing_type,
		names        = names[:],
		types        = types[:],
		ranges       = ranges[:],
		docs         = docs[:],
		comments     = comments[:],
		bit_sizes    = bit_sizes[:],
	}

	return symbol
}

get_globals :: proc(file: ast.File, ast_context: ^AstContext) {
	exprs := collect_globals(file)

	for expr in exprs {
		ast_context.globals[expr.name] = expr
	}
}

unwrap_procedure_until_struct_bit_field_or_package :: proc(
	ast_context: ^AstContext,
	node: ^ast.Expr,
) -> (
	symbol: Symbol,
	expr: ^ast.Expr,
	ok: bool,
) {
	expr = node
	symbol, ok = resolve_type_expression(ast_context, node)

	if !ok {
		return
	}

	for true {
		ok = false
		#partial switch v in symbol.value {
		case SymbolProcedureValue:
			if len(v.return_types) == 0 {
				return
			}

			if v.return_types[0].type == nil {
				return
			}

			symbol, ok = resolve_type_expression(ast_context, v.return_types[0].type)

			if !ok {
				return
			}

			expr = v.return_types[0].type
		case SymbolStructValue, SymbolPackageValue, SymbolBitFieldValue:
			ok = true
			return
		case:
			return
		}
	}

	return
}

unwrap_ident :: proc(node: ^ast.Expr) -> (^ast.Ident, bool) {
	if ident, ok := node.derived.(^ast.Ident); ok {
		return ident, true
	}

	if unary, ok := node.derived.(^ast.Unary_Expr); ok {
		if ident, ok := unary.expr.derived.(^ast.Ident); ok {
			return ident, true
		}
	}

	return {}, false
}

// Returns the unwrapped enum, whether it unwrapped a super enum, whether it was successful
unwrap_enum :: proc(ast_context: ^AstContext, node: ^ast.Expr) -> (SymbolEnumValue, bool, bool) {
	if node == nil {
		return {}, false, false
	}

	if enum_symbol, ok := resolve_value_type_expression(ast_context, node); ok {
		#partial switch value in enum_symbol.value {
		case SymbolEnumValue:
			return value, false, true
		case SymbolUnionValue:
			result, ok := unwrap_super_enum(ast_context, value)
			return result, true, ok
		case SymbolSliceValue:
			return unwrap_enum(ast_context, value.expr)
		case SymbolFixedArrayValue:
			return unwrap_enum(ast_context, value.expr)
		case SymbolDynamicArrayValue:
			return unwrap_enum(ast_context, value.expr)
		case SymbolBitSetValue:
			return unwrap_enum(ast_context, value.expr)
		}
	}

	return {}, false, false
}

unwrap_super_enum :: proc(
	ast_context: ^AstContext,
	symbol_union: SymbolUnionValue,
) -> (
	ret_value: SymbolEnumValue,
	ret_ok: bool,
) {
	names := make([dynamic]string, 0, 20, ast_context.allocator)
	ranges := make([dynamic]common.Range, 0, 20, ast_context.allocator)
	docs := make([dynamic]^ast.Comment_Group, 0, 20, ast_context.allocator)
	comments := make([dynamic]^ast.Comment_Group, 0, 20, ast_context.allocator)

	for type in symbol_union.types {
		symbol := resolve_type_expression(ast_context, type) or_return
		if value, ok := symbol.value.(SymbolEnumValue); ok {
			for name in value.names {
				if ast_context.current_package != symbol.pkg {
					pkg_name := get_pkg_name(ast_context, symbol.pkg)
					append(
						&names,
						fmt.aprintf("%s.%s.%s", pkg_name, symbol.name, name, allocator = ast_context.allocator),
					)
				} else {
					append(&names, fmt.aprintf("%s.%s", symbol.name, name, allocator = ast_context.allocator))
				}
			}
			append(&docs, ..value.docs)
			append(&comments, ..value.comments)
			append(&ranges, ..value.ranges)
		}
	}

	ret_value.names = names[:]
	ret_value.ranges = ranges[:]
	ret_value.docs = docs[:]
	ret_value.comments = comments[:]

	return ret_value, true
}

unwrap_union :: proc(ast_context: ^AstContext, node: ^ast.Expr) -> (SymbolUnionValue, bool) {
	if union_symbol, ok := resolve_value_type_expression(ast_context, node); ok {
		if union_value, ok := union_symbol.value.(SymbolUnionValue); ok {
			return union_value, true
		}
	}

	return {}, false
}

unwrap_bitset :: proc(ast_context: ^AstContext, bitset_symbol: Symbol) -> (SymbolEnumValue, bool) {
	if bitset_value, ok := bitset_symbol.value.(SymbolBitSetValue); ok {
		if enum_symbol, ok := resolve_type_expression(ast_context, bitset_value.expr); ok {
			if enum_value, ok := enum_symbol.value.(SymbolEnumValue); ok {
				return enum_value, true
			} else if union_value, ok := enum_symbol.value.(SymbolUnionValue); ok {
				return unwrap_super_enum(ast_context, union_value)
			}
		}
	}

	return {}, false
}

position_in_proc_decl :: proc(position_context: ^DocumentPositionContext) -> bool {
	if position_context.value_decl == nil {
		return false
	}

	if len(position_context.value_decl.values) != 1 {
		return false
	}

	if _, ok := position_context.value_decl.values[0].derived.(^ast.Proc_Type); ok {
		return true
	}

	if proc_lit, ok := position_context.value_decl.values[0].derived.(^ast.Proc_Lit); ok {
		if proc_lit.type != nil && position_in_node(proc_lit.type, position_context.position) {
			return true
		}
	}

	return false
}

is_lhs_comp_lit :: proc(position_context: ^DocumentPositionContext) -> bool {
	if position_context.position <= position_context.comp_lit.open.offset {
		return false
	}

	if len(position_context.comp_lit.elems) == 0 {
		return true
	}

	for elem in position_context.comp_lit.elems {
		if position_in_node(elem, position_context.position) {
			if ident, ok := elem.derived.(^ast.Ident); ok {
				return true
			} else if field, ok := elem.derived.(^ast.Field_Value); ok {

				if position_in_node(field.value, position_context.position) {
					return false
				}
			} else if _, ok := elem.derived.(^ast.Binary_Expr); ok {
				// Positional element that is an expression, i.e. Foo{a + b{*}, c}, so it can't be a field name
				return false
			}
		}
	}

	return true
}

field_exists_in_comp_lit :: proc(comp_lit: ^ast.Comp_Lit, name: string) -> bool {
	for elem in comp_lit.elems {
		if field, ok := elem.derived.(^ast.Field_Value); ok {
			if field.field != nil {
				if ident, ok := field.field.derived.(^ast.Ident); ok {
					if ident.name == name {
						return true
					}
				} else if selector, ok := field.field.derived.(^ast.Implicit_Selector_Expr); ok {
					if selector.field != nil {
						if ident, ok := selector.field.derived.(^ast.Ident); ok {
							if ident.name == name {
								return true
							}
						}
					}
				}
			}
		} else if selector, ok := elem.derived.(^ast.Implicit_Selector_Expr); ok {
			if selector.field != nil {
				if ident, ok := selector.field.derived.(^ast.Ident); ok {
					if ident.name == name {
						return true
					}
				}
			}
		}
	}

	return false
}

type_to_string :: proc(ast_context: ^AstContext, expr: ^ast.Expr) -> string {
	if symbol, ok := resolve_type_expression(ast_context, expr); ok {
		if .Anonymous in symbol.flags {
			return symbol.name
		}
	}

	return node_to_string(expr)
}
