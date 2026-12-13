package server

import "base:runtime"
import "core:odin/ast"
import "core:mem"
import "core:odin/tokenizer"
import "core:strings"

import "src:common"
import "src:spall"

SymbolAndNodeMap :: map[uintptr]SymbolAndNode

ResolveReferenceFlag :: enum {
	None,
	Identifier,
	Base,
	Field,
}

@(private = "file")
reset_position_context :: proc(position_context: ^DocumentPositionContext) {
	position_context.comp_lit = nil
	position_context.parent_comp_lit = nil
	position_context.identifier = nil
	position_context.call = nil
	position_context.binary = nil
	position_context.parent_binary = nil
	position_context.previous_index = nil
	position_context.index = nil
}

ResolveCancelProc :: #type proc() -> bool

// Should only be called for open documents
resolve_entire_file :: proc(document: ^Document) -> (symbols: SymbolAndNodeMap) {
	symbols, _ = resolve_entire_file_internal(document, nil)
	return
}

resolve_entire_file_cancellable :: proc(
	document: ^Document,
	should_cancel: ResolveCancelProc,
) -> (SymbolAndNodeMap, bool) {
	return resolve_entire_file_internal(document, should_cancel)
}

@(private = "file")
resolve_entire_file_internal :: proc(
	document: ^Document,
	should_cancel: ResolveCancelProc,
) -> (symbols: SymbolAndNodeMap, completed: bool) {
	spall.trace(#procedure, document.fullpath)

	assert(document.client_owned, #procedure + " should only be called for open documents")

	allocator, has_allocator := document_allocator(document^)
	assert(has_allocator, "Open document should have an allocator set")

	if should_cancel != nil && should_cancel() {
		return nil, false
	}

	reuse_cached: {
		symbols = document.symbols.? or_break reuse_cached
		return symbols, true
	}

	ast_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
		allocator,
	)

	position_context: DocumentPositionContext
	position_context.functions = make([dynamic]^ast.Proc_Lit, context.temp_allocator)

	get_globals(document.ast, &ast_context, include_comments = false)

	ast_context.current_package = ast_context.document_package

	symbols = make(SymbolAndNodeMap, len(document.text) / 16 + 64, allocator)

	for decl in document.ast.decls {
		if !resolve_document_decl(&position_context, &ast_context, document, decl, &symbols, should_cancel) {
			return nil, false
		}
	}

	document.symbols = symbols
	return symbols, true
}

// Each top-level declaration resolves as if it were the only one in the file. Otherwise the procedures, labels and
// usings seen by earlier declarations leak into later ones, and a declaration's results depend on its neighbours.
resolve_decl_reset :: proc(position_context: ^DocumentPositionContext, ast_context: ^AstContext) {
	functions := position_context.functions
	calls := position_context.calls
	selector_calls := position_context.selector_calls
	clear(&functions)
	clear(&calls)
	clear(&selector_calls)
	position_context^ = {}
	position_context.functions = functions
	position_context.calls = calls
	position_context.selector_calls = selector_calls

	clear_local_store(&ast_context.locals)
	add_local_group(ast_context)
	clear(&ast_context.usings)
	clear(&ast_context.labels)
	recursion_set_clear(&ast_context.generic_recursion_map)
	clear(&ast_context.call_expr_recursion_cache)
	ast_context.call = nil
	ast_context.value_decl = nil
	ast_context.non_mutable_only = false
	ast_context.overloading = false
	ast_context.resolving_locals = false
	ast_context.resolve_specific_overload = false
	ast_context.deferred_count = 0
	ast_context.current_package = ast_context.document_package
	ast_context.use_locals = true
	ast_context.use_usings = true
	ast_context.use_imports = true
}

resolve_document_decl :: proc(
	position_context: ^DocumentPositionContext,
	ast_context: ^AstContext,
	document: ^Document,
	decl: ^ast.Node,
	symbols: ^SymbolAndNodeMap,
	should_cancel: ResolveCancelProc,
) -> bool {
	resolve_decl_reset(position_context, ast_context)

	cancelled := false
	resolve_decl(
		position_context,
		ast_context,
		document,
		decl,
		symbols,
		flag = .None,
		save_unresolved = true,
		target_name = "",
		should_cancel = should_cancel,
		cancelled = &cancelled,
	)
	return !cancelled
}

// Should only be called when resolving references
resolve_entire_file_for_references :: proc(
	document:     ^Document,
	allocator:    runtime.Allocator,
	flag:         ResolveReferenceFlag,
	target_name:  string,
	needed_decls: []bool,
) -> (symbols: SymbolAndNodeMap) {
	spall.trace(#procedure, document.fullpath)

	ast_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
		allocator,
	)

	position_context: DocumentPositionContext
	position_context.functions = make([dynamic]^ast.Proc_Lit, context.temp_allocator)

	get_globals(document.ast, &ast_context, include_comments = false)

	ast_context.current_package = ast_context.document_package

	symbols = make(SymbolAndNodeMap, 16, allocator)

	for decl, i in document.ast.decls {
		if needed_decls != nil && !needed_decls[i] {
			continue
		}

		resolve_decl(
			&position_context,
			&ast_context,
			document,
			decl,
			&symbols,
			flag = flag,
			save_unresolved = false,
			target_name = target_name,
		)
		clear_local_store(&ast_context.locals)
		add_local_group(&ast_context)
	}

	return symbols
}

FileResolveData :: struct {
	ast_context:      ^AstContext,
	symbols:          ^SymbolAndNodeMap,
	id_counter:       int,
	document:         ^Document,
	position_context: ^DocumentPositionContext,
	flag:             ResolveReferenceFlag,
	target_name:      string,
	save_unresolved:  bool,
	should_cancel:    ResolveCancelProc,
	cancelled:        ^bool,
}

@(private = "file")
resolve_decl :: proc(
	position_context: ^DocumentPositionContext,
	ast_context: ^AstContext,
	document: ^Document,
	decl: ^ast.Node,
	symbols: ^SymbolAndNodeMap,
	flag: ResolveReferenceFlag,
	save_unresolved: bool,
	target_name := "",
	should_cancel: ResolveCancelProc = nil,
	cancelled: ^bool = nil,
) {
	data := FileResolveData {
		position_context = position_context,
		ast_context      = ast_context,
		symbols          = symbols,
		document         = document,
		flag             = flag,
		target_name      = target_name,
		save_unresolved  = save_unresolved,
		should_cancel    = should_cancel,
		cancelled        = cancelled,
	}

	resolve_node(decl, &data)
}


@(private = "file")
local_scope_deferred :: proc(data: ^FileResolveData, stmt: ^ast.Stmt) {
	pop_local_group(data.ast_context)
}

@(deferred_in = local_scope_deferred)
@(private = "file")
local_scope :: proc(data: ^FileResolveData, stmt: ^ast.Stmt) {
	add_local_group(data.ast_context)

	if stmt == nil {
		return
	}

	data.position_context.position = stmt.end.offset
	data.position_context.nested_position = data.position_context.position

	data.ast_context.non_mutable_only = true

	get_locals_stmt(data.ast_context.file, stmt, data.ast_context, data.position_context)

	data.ast_context.non_mutable_only = false

	get_locals_stmt(data.ast_context.file, stmt, data.ast_context, data.position_context)
}

@(private = "file")
local_scope_poly_deferred :: proc(data: ^FileResolveData, poly_params: ^ast.Field_List) {
	pop_local_group(data.ast_context)
}

@(private = "file")
@(deferred_in = local_scope_poly_deferred)
local_scope_poly :: proc(data: ^FileResolveData, poly_params: ^ast.Field_List) {
	add_local_group(data.ast_context)
	get_locals_poly(data.ast_context.file, poly_params, data.ast_context)
}

@(private = "file")
local_scope_enum_deferred :: proc(data: ^FileResolveData, enum_type: ^ast.Enum_Type) {
	pop_local_group(data.ast_context)
}

@(private = "file")
@(deferred_in = local_scope_enum_deferred)
local_scope_enum :: proc(data: ^FileResolveData, enum_type: ^ast.Enum_Type) {
	add_local_group(data.ast_context)
	get_locals_enum_fields(enum_type, data.ast_context, data.position_context)
}

@(private = "file")
resolve_binary_expr :: proc(binary: ^ast.Binary_Expr, data: ^FileResolveData) {
	if data.position_context.parent_binary == nil {
		data.position_context.parent_binary = binary
	}

	stack := make([dynamic]^ast.Node, context.temp_allocator)
	append(&stack, cast(^ast.Node)binary)

	for len(stack) > 0 {
		node := pop(&stack)
		if node == nil {
			continue
		}

		b, ok := node.derived.(^ast.Binary_Expr)
		if !ok {
			resolve_node(node, data)
			continue
		}

		data.position_context.binary = b
		append(&stack, b.left)
		append(&stack, b.right)
	}
}

@(private = "file")
resolve_node :: proc(node: ^ast.Node, data: ^FileResolveData) {
	if node == nil {
		return
	}
	// Only cancel between nodes. Nested type resolution assumes it can finish the current node.
	if data.should_cancel != nil && data.should_cancel() {
		data.cancelled^ = true
		return
	}

	spall.trace(#procedure)

	reset_ast_context(data.ast_context)

	#partial switch n in node.derived {
	case ^ast.Bad_Expr:
	case ^ast.Ident:
		data.position_context.identifier = node
		if data.flag != .None {
			if data.target_name == "" || n.name == data.target_name {
				if symbol, ok := resolve_location_identifier(data.ast_context, n^); ok {
					symbols_store(data, cast(uintptr)node, n, symbol)
				}
			}
		} else {
			if symbol, ok := resolve_type_identifier(data.ast_context, n^); ok {
				symbols_store(data, cast(uintptr)node, n, symbol)
			}
		}
	case ^ast.Selector_Call_Expr:
		data.position_context.selector = n.expr
		data.position_context.field = n.call
		data.position_context.selector_expr = node

		if _, ok := n.call.derived.(^ast.Call_Expr); ok {
			data.position_context.call = n.call
		}

		resolve_node(n.expr, data)
		resolve_node(n.call, data)
	case ^ast.Implicit_Selector_Expr:
		data.position_context.implicit = true
		data.position_context.implicit_selector_expr = n
		data.position_context.position = n.pos.offset
		if data.target_name == "" || n.field.name == data.target_name {
			if symbol, ok := resolve_location_implicit_selector(data.ast_context, data.position_context, n); ok {
				symbols_store(data, cast(uintptr)node, n, symbol)
			}
		}
	case ^ast.Selector_Expr:
		data.position_context.selector = n.expr
		data.position_context.field = n.field
		data.position_context.selector_expr = node

		if data.flag != .None {
			if data.target_name == "" || (n.field != nil && n.field.name == data.target_name) {
				if symbol, ok := resolve_location_selector(data.ast_context, n); ok {
					if data.flag != .Base {
						symbols_store(data, cast(uintptr)node, n.field, symbol)
					} else {
						symbols_store(data, cast(uintptr)node, n, symbol)
					}
				}
			}

			#partial switch v in n.expr.derived {
			// TODO: Should there be more here?
			case ^ast.Selector_Expr, ^ast.Index_Expr, ^ast.Ident, ^ast.Paren_Expr, ^ast.Call_Expr:
				resolve_node(n.expr, data)
			}
		} else {
			if symbol, ok := resolve_type_expression(data.ast_context, &n.node); ok {
				symbols_store(data, cast(uintptr)node, n, symbol)
			} else if data.save_unresolved {
				//If we failed to resolve the identifier of an selector expression, we check if the base was resolved correctly.
				//This matters for adding unimported imports.
				_, ok := resolve_type_expression(data.ast_context, n.expr)

				symbols_store_unresolved(data, cast(uintptr)node, n, !ok)
			}
			resolve_node(n.expr, data)
			old := data.ast_context.use_imports
			data.ast_context.use_imports = false
			defer data.ast_context.use_imports = old
			resolve_node(n.field, data)
		}


	case ^ast.Field_Value:
		data.position_context.field_value = n

		if data.flag != .None && data.position_context.comp_lit != nil {
			data.position_context.position = n.pos.offset

			if symbol, ok := resolve_location_comp_lit_field(data.ast_context, data.position_context); ok {
				symbols_store(data, cast(uintptr)node, n.field, symbol)
			}

			resolve_node(n.value, data)
		} else if data.flag != .None && data.position_context.call != nil {
			if symbol, ok := resolve_location_proc_param_name(data.ast_context, data.position_context); ok {
				symbols_store(data, cast(uintptr)node, n.field, symbol)
			}
			resolve_node(n.value, data)
		} else {
			resolve_node(n.field, data)
			resolve_node(n.value, data)
		}
	case ^ast.Proc_Lit:
		local_scope(data, n.body)

		get_locals_proc_param_and_results(data.ast_context.file, n^, data.ast_context, data.position_context)

		resolve_node(n.type, data)

		for clause in n.where_clauses {
			resolve_node(clause, data)
		}

		data.position_context.function = cast(^ast.Proc_Lit)node

		append(&data.position_context.functions, data.position_context.function)

		resolve_node(n.body, data)
	case ^ast.For_Stmt:
		local_scope(data, n)
		add_label(n.label, data)
		resolve_node(n.init, data)
		resolve_nodes(for_unroll_args(n), data)
		resolve_node(n.cond, data)
		resolve_node(n.post, data)
		resolve_node(n.body, data)
	case ^ast.Range_Stmt:
		local_scope(data, n)
		add_label(n.label, data)
		resolve_node(n.init, data)
		resolve_nodes(range_unroll_args(n), data)
		resolve_nodes(n.vals, data)
		resolve_node(n.expr, data)
		resolve_node(n.body, data)
	case ^ast.Switch_Stmt:
		old_switch := data.position_context.switch_stmt
		defer {
			data.position_context.switch_stmt = old_switch
		}
		local_scope(data, n)
		data.position_context.switch_stmt = n
		add_label(n.label, data)
		resolve_node(n.init, data)
		resolve_node(n.cond, data)
		resolve_node(n.body, data)
	case ^ast.If_Stmt:
		local_scope(data, n)
		add_label(n.label, data)
		resolve_node(n.init, data)
		resolve_node(n.cond, data)
		resolve_node(n.body, data)
		resolve_node(n.else_stmt, data)
	case ^ast.When_Stmt:
		local_scope(data, n)
		resolve_node(n.cond, data)
		resolve_node(n.body, data)
		resolve_node(n.else_stmt, data)
	case ^ast.Block_Stmt:
		local_scope(data, n)
		add_label(n.label, data)
		resolve_nodes(n.stmts, data)
	case ^ast.Implicit:
		if n.tok.text == "context" {
			data.position_context.implicit_context = n
		}
	case ^ast.Undef:
	case ^ast.Basic_Lit:
		data.position_context.basic_lit = cast(^ast.Basic_Lit)node
	case ^ast.Matrix_Index_Expr:
		resolve_node(n.expr, data)
		resolve_node(n.row_index, data)
		resolve_node(n.column_index, data)
	case ^ast.Matrix_Type:
		resolve_node(n.row_count, data)
		resolve_node(n.column_count, data)
		resolve_node(n.elem, data)
	case ^ast.Ellipsis:
		resolve_node(n.expr, data)
	case ^ast.Comp_Lit:
		// We only want to resolve the values, not the types
		resolve_node(n.type, data)

		//only set this for the parent comp literal, since we will need to walk through it to infer types.
		set := false
		if data.position_context.parent_comp_lit == nil {
			set = true
			data.position_context.parent_comp_lit = n
		}
		defer if set {
			data.position_context.parent_comp_lit = nil
		}

		data.position_context.comp_lit = n
		resolve_nodes(n.elems, data)
	case ^ast.Tag_Expr:
		resolve_node(n.expr, data)
	case ^ast.Unary_Expr:
		resolve_node(n.expr, data)
	case ^ast.Binary_Expr:
		resolve_binary_expr(n, data)
	case ^ast.Paren_Expr:
		resolve_node(n.expr, data)
	case ^ast.Call_Expr:
		old_call := data.ast_context.call

		data.position_context.call = n
		data.ast_context.call = n

		defer {
			data.position_context.call = old_call
		}

		resolve_node(n.expr, data)

		data.ast_context.call = old_call

		for arg in n.args {
			data.position_context.position = arg.pos.offset
			resolve_node(arg, data)
		}
	case ^ast.Index_Expr:
		data.position_context.previous_index = data.position_context.index
		data.position_context.index = n
		resolve_node(n.expr, data)
		resolve_node(n.index, data)
	case ^ast.Deref_Expr:
		resolve_node(n.expr, data)
	case ^ast.Slice_Expr:
		resolve_node(n.expr, data)
		resolve_node(n.low, data)
		resolve_node(n.high, data)
	case ^ast.Ternary_If_Expr:
		resolve_node(n.x, data)
		resolve_node(n.cond, data)
		resolve_node(n.y, data)
	case ^ast.Ternary_When_Expr:
		resolve_node(n.x, data)
		resolve_node(n.cond, data)
		resolve_node(n.y, data)
	case ^ast.Type_Assertion:
		resolve_node(n.expr, data)
		resolve_node(n.type, data)
	case ^ast.Type_Cast:
		resolve_node(n.type, data)
		resolve_node(n.expr, data)
	case ^ast.Auto_Cast:
		resolve_node(n.expr, data)
	case ^ast.Bad_Stmt:
	case ^ast.Empty_Stmt:
	case ^ast.Expr_Stmt:
		resolve_node(n.expr, data)
	case ^ast.Tag_Stmt:
		r := cast(^ast.Tag_Stmt)node
		resolve_node(r.stmt, data)
	case ^ast.Return_Stmt:
		data.position_context.returns = n
		defer {
			data.position_context.returns = nil
		}
		resolve_nodes(n.results, data)
	case ^ast.Defer_Stmt:
		resolve_node(n.stmt, data)
	case ^ast.Case_Clause:
		local_scope(data, n)
		resolve_nodes(n.list, data)
		resolve_nodes(n.body, data)
	case ^ast.Type_Switch_Stmt:
		old_switch := data.position_context.switch_type_stmt
		defer {
			data.position_context.switch_type_stmt = old_switch
		}
		data.position_context.switch_type_stmt = n
		add_label(n.label, data)
		local_scope(data, n)
		resolve_node(n.tag, data)
		resolve_node(n.expr, data)
		resolve_node(n.body, data)
	case ^ast.Branch_Stmt:
		add_label(n.label, data)
	case ^ast.Using_Stmt:
		resolve_nodes(n.list, data)
	case ^ast.Bad_Decl:
	case ^ast.Assign_Stmt:
		data.position_context.assign = n
		reset_position_context(data.position_context)
		resolve_nodes(n.lhs, data)
		resolve_nodes(n.rhs, data)
	case ^ast.Value_Decl:
		data.position_context.value_decl = n

		reset_position_context(data.position_context)
		resolve_nodes(n.attributes[:], data)
		resolve_nodes(n.names, data)
		resolve_node(n.type, data)
		resolve_nodes(n.values, data)
	case ^ast.Package_Decl:
	case ^ast.Import_Decl:
		resolve_nodes(n.attributes[:], data)
	case ^ast.Foreign_Block_Decl:
		resolve_nodes(n.attributes[:], data)
		resolve_node(n.foreign_library, data)
		resolve_node(n.body, data)
	case ^ast.Foreign_Import_Decl:
		resolve_nodes(n.attributes[:], data)
		resolve_node(n.name, data)
	case ^ast.Proc_Group:
		resolve_nodes(n.args, data)
	case ^ast.Attribute:
		resolve_nodes(n.elems, data)
	case ^ast.Field:
		resolve_nodes(n.names, data)
		resolve_node(n.type, data)
		resolve_node(n.default_value, data)
	case ^ast.Field_List:
		resolve_nodes(n.list, data)
	case ^ast.Typeid_Type:
		resolve_node(n.specialization, data)
	case ^ast.Helper_Type:
		resolve_node(n.type, data)
	case ^ast.Distinct_Type:
		resolve_node(n.type, data)
	case ^ast.Poly_Type:
		resolve_node(n.type, data)
		resolve_node(n.specialization, data)
	case ^ast.Proc_Type:
		resolve_node(n.params, data)
		resolve_node(n.results, data)
	case ^ast.Pointer_Type:
		resolve_node(n.elem, data)
	case ^ast.Array_Type:
		resolve_node(n.len, data)
		resolve_node(n.elem, data)
	case ^ast.Dynamic_Array_Type:
		resolve_node(n.elem, data)
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		resolve_node(n.elem, data)
		resolve_node(n.capacity, data)
	case ^ast.Multi_Pointer_Type:
		resolve_node(n.elem, data)
	case ^ast.Struct_Type:
		data.position_context.struct_type = n
		resolve_node(n.poly_params, data)
		resolve_node(n.align, data)
		for clause in n.where_clauses {
			resolve_node(clause, data)
		}
		local_scope_poly(data, n.poly_params)
		resolve_node(n.fields, data)

		if data.flag != .None {
			for field in n.fields.list {
				for name in field.names {
					symbols_store(
						data,
						cast(uintptr)name,
						name,
						Symbol {
							range = common.get_token_range(name, string(data.document.text)),
							uri = strings.clone(
								common.file_uri(field.pos.file),
								data.ast_context.allocator,
							),
						},
					)
				}
			}
		}
	case ^ast.Union_Type:
		data.position_context.union_type = n
		resolve_node(n.poly_params, data)
		resolve_node(n.align, data)
		local_scope_poly(data, n.poly_params)
		resolve_nodes(n.variants, data)
	case ^ast.Enum_Type:
		data.position_context.enum_type = n
		resolve_node(n.base_type, data)
		local_scope_enum(data, n)
		resolve_nodes(n.fields, data)

		if data.flag != .None {
			for field in n.fields {
				symbols_store(
					data,
					cast(uintptr)field,
					field,
					Symbol {
						range = common.get_token_range(field, string(data.document.text)),
						uri = strings.clone(common.file_uri(field.pos.file), data.ast_context.allocator),
					},
				)
				// In the case of a Field_Value, we explicitly add them so we can find the LHS correctly for things like renaming
				if field, ok := field.derived.(^ast.Field_Value); ok {
					if ident, ok := field.field.derived.(^ast.Ident); ok {
						symbols_store(
							data,
							cast(uintptr)ident,
							ident,
							Symbol {
								name = ident.name,
								range = common.get_token_range(ident, string(data.document.text)),
								uri = strings.clone(common.file_uri(field.pos.file), data.ast_context.allocator),
							},
						)
					} else if binary, ok := field.field.derived.(^ast.Binary_Expr); ok {
						symbols_store(
							data,
							cast(uintptr)binary,
							binary,
							Symbol {
								name = "binary",
								range = common.get_token_range(binary, string(data.document.text)),
								uri = strings.clone(common.file_uri(field.pos.file), data.ast_context.allocator),
							},
						)
					}
				}
			}
		}
	case ^ast.Bit_Set_Type:
		data.position_context.bitset_type = n
		resolve_node(n.elem, data)
		resolve_node(n.underlying, data)
	case ^ast.Map_Type:
		resolve_node(n.key, data)
		resolve_node(n.value, data)
	case ^ast.Or_Else_Expr:
		resolve_node(n.x, data)
		resolve_node(n.y, data)
	case ^ast.Or_Return_Expr:
		resolve_node(n.expr, data)
	case ^ast.Or_Branch_Expr:
		resolve_node(n.expr, data)
		add_label(n.label, data)
	case ^ast.Bit_Field_Type:
		data.position_context.bit_field_type = n
		resolve_node(n.backing_type, data)
		resolve_nodes(n.fields, data)
	case ^ast.Bit_Field_Field:
		resolve_node(n.name, data)
		resolve_node(n.type, data)
		resolve_node(n.bit_size, data)
		if data.flag != .None {
			symbols_store(
				data,
				cast(uintptr)n.name,
				n.name,
				Symbol {
					range = common.get_token_range(n.name, string(data.document.text)),
					uri = strings.clone(common.file_uri(n.pos.file), data.ast_context.allocator),
				},
			)
		}
	case:
	}


}

@(private = "file")
resolve_nodes :: proc(array: []$T/^ast.Node, data: ^FileResolveData) {
	for elem in array {
		resolve_node(elem, data)
	}
}

@(private = "file")
add_label :: proc(label: ^ast.Expr, data: ^FileResolveData) {
	if label == nil {
		return
	}

	if ident, ok := label.derived.(^ast.Ident); ok {
		if symbol, ok := resolve_label(data.ast_context, ident.name); ok {
			symbols_store(data, cast(uintptr)label, label, symbol)
		}
	}
}


@(private = "file")
symbols_store :: proc(data: ^FileResolveData, key: uintptr, node: ^ast.Node, symbol: Symbol) {
	symbol_ptr, _ := mem.new_clone(symbol, data.ast_context.allocator)
	data.symbols[key] = SymbolAndNode{node = node, symbol = symbol_ptr}
}

@(private = "file")
symbols_store_unresolved :: proc(data: ^FileResolveData, key: uintptr, node: ^ast.Node, is_selector_expression_unresolved: bool) {
	symbol_ptr, _ := mem.new(Symbol, data.ast_context.allocator)
	data.symbols[key] = SymbolAndNode {
		node                              = node,
		symbol                            = symbol_ptr,
		is_unresolved                     = true,
		is_selector_expression_unresolved = is_selector_expression_unresolved,
	}
}
