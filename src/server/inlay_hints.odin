package server

import "base:runtime"

import "core:strings"
import "core:fmt"
import "core:odin/ast"
import "core:odin/tokenizer"

import "src:common"
import "src:spall"

InlayHintProc :: struct {
	depth:   int,
	results: []^ast.Field,
}

InlayHintCollector :: struct {
	document:    ^Document,
	symbols:     SymbolAndNodeMap,
	config:      ^common.Config,
	hints:       [dynamic]AnalysisHint,
	depth:       int,
	procs:       [dynamic]InlayHintProc,
	src:         string,
	origin:      int,
	base_line:   int,
	allocator:   runtime.Allocator,
}

inlay_hint_add :: proc(data: ^InlayHintCollector, pos: tokenizer.Pos, kind: InlayHintKind, label: string) {
	append(
		&data.hints,
		AnalysisHint {
			offset = pos.offset - data.origin,
			line_offset = pos.line - data.base_line,
			column_delta = pos.column - (pos.offset - analysis_line_start(data.src, pos.offset) + 1),
			kind = kind,
			label = strings.clone(label, data.allocator),
		},
	)
}

inlay_hint_end_pos :: proc(node: ^ast.Node) -> tokenizer.Pos {
	end_pos := node.end
	end_pos.offset -= 1
	return end_pos
}

get_inlay_hints :: proc(
	document: ^Document,
	range: common.Range,
	symbols: SymbolAndNodeMap,
	config: ^common.Config,
) -> (
	[]InlayHint,
	bool,
) {
	spall.trace(#procedure, document.fullpath)

	decls := make([]AnalysisDecl, len(document.ast.decls), context.temp_allocator)
	for decl, i in document.ast.decls {
		decls[i].hints = inlay_hints_collect_decl(document, decl, symbols, config, 0, 1, context.temp_allocator)
	}

	return analysis_inlay_hints_merge(document, decls, context.temp_allocator), true
}

// Collects the hints of one top-level declaration. Positions are kept relative to origin, see AnalysisHint.
inlay_hints_collect_decl :: proc(
	document: ^Document,
	decl: ^ast.Node,
	symbols: SymbolAndNodeMap,
	config: ^common.Config,
	origin: int,
	base_line: int,
	allocator: runtime.Allocator,
) -> []AnalysisHint {
	data := InlayHintCollector {
		document  = document,
		symbols   = symbols,
		config    = config,
		procs     = make([dynamic]InlayHintProc, context.temp_allocator),
		hints     = make([dynamic]AnalysisHint, 0, 8, allocator),
		src       = document.ast.src,
		origin    = origin,
		base_line = base_line,
		allocator = allocator,
	}
	visitor := ast.Visitor{
		data  = &data,
		visit = proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {

			data := (^InlayHintCollector)(visitor.data)

			if node == nil {
				if len(data.procs) > 0 && data.depth == data.procs[len(data.procs)-1].depth {
					pop(&data.procs)
				}
				data.depth -= 1
				return nil
			}

			data.depth += 1

			add_param_hints(node, data)
			add_return_hints(node, data)
			add_result_hints(node, data)
			add_variable_type_hints(node, data)

			return visitor
		},
	}

	expr_name :: proc (node: ^ast.Node) -> (name: string, ok: bool) {
		#partial switch v in node.derived {
		case ^ast.Ident: return v.name, true
		case ^ast.Poly_Type: return expr_name(v.type)
		case: return
		}
	}

	inferred_source_type :: proc(expr: ^ast.Expr) -> ^ast.Expr {
		if expr == nil {
			return nil
		}

		#partial switch value in expr.derived {
		case ^ast.Comp_Lit:
			return value.type
		case ^ast.Type_Cast:
			return value.type
		case ^ast.Type_Assertion:
			return value.type
		case ^ast.Auto_Cast:
			return inferred_source_type(value.expr)
		case ^ast.Paren_Expr:
			return inferred_source_type(value.expr)
		case ^ast.Tag_Expr:
			return inferred_source_type(value.expr)
		}

		return nil
	}

	anonymous_struct_type_name :: proc(value: SymbolStructValue) -> string {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "struct {")
		for name, i in value.names {
			if i > 0 {
				strings.write_string(&sb, ", ")
			}
			if name != "" {
				strings.write_string(&sb, name)
				if len(value.types) > i && value.types[i] != nil {
					strings.write_string(&sb, ": ")
				}
			}
			if len(value.types) > i && value.types[i] != nil {
				strings.write_string(&sb, node_to_string(value.types[i]))
			}
		}
		strings.write_string(&sb, "}")
		return strings.to_string(sb)
	}

	add_pointer_prefix :: proc(type_name: string, pointers: int) -> string {
		if pointers <= 0 {
			return type_name
		}

		sb := strings.builder_make(context.temp_allocator)
		for _ in 0..<pointers {
			strings.write_rune(&sb, '^')
		}
		strings.write_string(&sb, type_name)
		return strings.to_string(sb)
	}

	inferred_type_name :: proc(symbol: Symbol, file: string, initializer: ^ast.Expr) -> string {
		if .Distinct in symbol.flags {
			if symbol.type_name != "" {
				return add_pointer_prefix(symbol.type_name, symbol.pointers)
			}
			if symbol.name != "" {
				return add_pointer_prefix(symbol.name, symbol.pointers)
			}
		}

		if source_type := inferred_source_type(initializer); source_type != nil {
			return node_to_string(source_type)
		}

		if symbol.type_expr != nil {
			return node_to_string(symbol.type_expr)
		}

		type_name: string
		#partial switch value in symbol.value {
		case SymbolBasicValue:
			if value.ident != nil {
				type_name = value.ident.name
			}
		case SymbolUntypedValue:
			switch value.type {
			case .Integer:
				type_name = "int"
			case .Float:
				type_name = "f64"
			case .Complex:
				type_name = "complex128"
			case .Quaternion:
				type_name = "quaternion256"
			case .String:
				type_name = "string"
			case .Bool:
				type_name = "bool"
			case .Rune:
				type_name = "rune"
			}
		case SymbolStructValue:
			if .Anonymous in symbol.flags {
				type_name = anonymous_struct_type_name(value)
			} else {
				type_name = symbol.type_name if symbol.type_name != "" else symbol.name
			}
		case SymbolUnionValue, SymbolEnumValue, SymbolBitFieldValue:
			type_name = symbol.type_name if symbol.type_name != "" else symbol.name
		case SymbolGenericValue:
			if value.expr != nil {
				type_name = node_to_string(value.expr)
			}
		case SymbolPolyTypeValue:
			if value.ident != nil {
				type_name = fmt.tprintf("$%s", value.ident.name)
			}
		case:
			if type_expr := symbol_to_expr(symbol, file); type_expr != nil {
				if proc_type, ok := type_expr.derived.(^ast.Proc_Type); ok &&
				   len(proc_type.results.list) == 0 {
					proc_type.results = nil
				}
				type_name = node_to_string(type_expr)
			}
		}

		return add_pointer_prefix(type_name, symbol.pointers)
	}

	/*
		Adds inlay hints for inferred variable and constant declarations.
	*/
	add_variable_type_hints :: proc(node: ^ast.Node, data: ^InlayHintCollector) -> (ok: bool) {
		if !data.config.enable_inlay_hints_variable_types do return

		decl := node.derived.(^ast.Value_Decl) or_return
		if decl.type != nil || len(decl.values) == 0 do return

		for name, i in decl.names {
			ident := name.derived.(^ast.Ident) or_continue
			if ident.name == "_" do continue

			symbol_and_node := data.symbols[uintptr(name)] or_continue
			if symbol_and_node.symbol.type != .Variable && symbol_and_node.symbol.type != .Constant {
				continue
			}
			initializer: ^ast.Expr
			if len(decl.values) == len(decl.names) {
				initializer = decl.values[i]
			}
			type_name := inferred_type_name(
				symbol_and_node.symbol^,
				data.document.fullpath,
				initializer,
			)
			if type_name == "" do continue

			hint_text := fmt.tprintf(": %s", type_name)
			inlay_hint_add(data, inlay_hint_end_pos(name), .Type, hint_text)
		}

		return true
	}

	/*
		Adds inlay hints for parameter names and default arguments in call expressions.
	*/
	add_param_hints :: proc (
		node: ^ast.Node,
		data: ^InlayHintCollector,
	) -> (ok: bool) {

		if !data.config.enable_inlay_hints_params &&
		   !data.config.enable_inlay_hints_default_params {
			return
		}

		call := node.derived.(^ast.Call_Expr) or_return

		selector, is_selector_call := call.expr.derived.(^ast.Selector_Expr)
		is_selector_call &&= selector.op.kind == .Arrow_Right

		symbol_and_node := data.symbols[uintptr(call.expr)] or_return // could not resolve symbol
		proc_symbol := symbol_and_node.symbol.value.(SymbolProcedureValue) or_return // not a procedure call, e.g. type cast

		param_idx := 1 if is_selector_call else 0
		label_idx := 0
		arg_idx   := 0

		if param_idx >= len(proc_symbol.arg_types) do return true // no parameters

		// Positional arguments
		positional: for ; arg_idx < len(call.args); arg_idx += 1 {
			arg := call.args[arg_idx]

			// for multi-return function call arguments
			multi_return: {
				arg_call := arg.derived.(^ast.Call_Expr) or_break multi_return
				arg_symbol_and_node := data.symbols[uintptr(arg_call.expr)] or_break multi_return
				arg_proc_symbol := arg_symbol_and_node.symbol.value.(SymbolProcedureValue) or_break multi_return

				if len(arg_proc_symbol.return_types) <= 1 do break multi_return

				hint_text_sb := strings.builder_make(context.temp_allocator)

				// Collect parameter names for this multi-return call
				for i in 0..<len(arg_proc_symbol.return_types) {
					param := proc_symbol.arg_types[param_idx]
					label := param.names[label_idx]

					label_name, label_has_name := expr_name(label)
					if data.config.enable_inlay_hints_params && label_has_name {
						if i > 0 do strings.write_string(&hint_text_sb, ", ")
						strings.write_string(&hint_text_sb, label_name)
					}

					// advance to next param
					label_idx += 1
					if label_idx >= len(param.names) {
						param_idx += 1
						label_idx = 0
						if param_idx >= len(proc_symbol.arg_types) {
							return true // end of parameters
						}
					}
				}

				// Add combined param name hint
				if data.config.enable_inlay_hints_params && strings.builder_len(hint_text_sb) > 0 {
					strings.write_string(&hint_text_sb, " = ")
					hint_text := strings.to_string(hint_text_sb)
					inlay_hint_add(data, arg.pos, .Parameter, hint_text)
				}

				continue positional
			}

			// provided as named
			if _, is_field := arg.derived.(^ast.Field_Value); is_field do break

			param := proc_symbol.arg_types[param_idx]

			// param is variadic
			if param.type != nil {
				if _, is_variadic := param.type.derived.(^ast.Ellipsis); is_variadic do break
			}

			// Add param name hint for single-value arg
			if data.config.enable_inlay_hints_params {
				label := param.names[label_idx]
				label_name, label_has_name := expr_name(label)
				arg_name, arg_has_name := expr_name(arg)

				// Add param name hint (skip idents with same name as param)
				if label_has_name && (!arg_has_name || arg_name != label_name) {
					hint_text := fmt.tprintf("%v = ", label_name)
					inlay_hint_add(data, arg.pos, .Parameter, hint_text)
				}
			}

			// advance to next param
			label_idx += 1
			if label_idx >= len(param.names) {
				param_idx += 1
				label_idx = 0
				if param_idx >= len(proc_symbol.arg_types) {
					return true // end of parameters
				}
			}
		}

		// Variadic arguments
		variadic: {
			param := proc_symbol.arg_types[param_idx]

			// param is variadic
			if param.type == nil do break variadic
			_ = param.type.derived.(^ast.Ellipsis) or_break variadic

			// skip all provided args
			init_arg_idx := arg_idx
			for ; arg_idx < len(call.args); arg_idx += 1 {
				// provided as named
				if _, is_field := call.args[arg_idx].derived.(^ast.Field_Value); is_field do break
			}

			// Add param name hint
			if arg_idx > init_arg_idx && data.config.enable_inlay_hints_params {
				if label_name, label_has_name := expr_name(param.names[0]); label_has_name {
					hint_text := fmt.tprintf("%v = ", label_name)
					inlay_hint_add(data, call.args[init_arg_idx].pos, .Parameter, hint_text)
				}
			}

			// advance to next param
			param_idx += 1
			label_idx = 0
			if param_idx >= len(proc_symbol.arg_types) {
				return true // end of parameters
			}
		}

		// Named arguments
		named: if data.config.enable_inlay_hints_default_params {

			init_arg_idx := arg_idx
			added_default_hint := false

			for ; param_idx < len(proc_symbol.arg_types); param_idx, label_idx = param_idx+1, 0 {
				param := proc_symbol.arg_types[param_idx]

				label_loop: for ; label_idx < len(param.names); label_idx += 1 {
					label := param.names[label_idx]
					label_name := expr_name(label) or_continue

					if param.default_value == nil do continue

					// check if was already provided
					for arg in call.args[init_arg_idx:] {

						field_value := arg.derived.(^ast.Field_Value) or_break named
						ident := field_value.field.derived.(^ast.Ident) or_break named

						if ident.name == label_name {
							continue label_loop
						}
					}

					needs_leading_comma := added_default_hint || param_idx > 0 || label_idx > 0
					if needs_leading_comma && !added_default_hint {
						// check for existing trailing comma
						#reverse for ch in string(data.document.text[:call.close.offset]) {
							switch ch {
							case ' ', '\t', '\n': continue
							case ',': needs_leading_comma = false
							}
							break
						}
					}

					// Add default param hint
					value := node_to_string(param.default_value)
					hint_text := fmt.tprintf("%s%v = %v", needs_leading_comma ? ", " : "", label_name, value)
					inlay_hint_add(data, call.close, .Parameter, hint_text)

					added_default_hint = true
				}
			}
		}

		return true
	}

	/*
		Adds inlay hints for implicit returned values in naked returns.
	*/
	add_return_hints :: proc (
		node: ^ast.Node,
		data: ^InlayHintCollector,
	) -> (ok: bool) {

		if !data.config.enable_inlay_hints_implicit_return do return

		return_node: ^ast.Node
		is_or_return: bool

		#partial switch v in node.derived {
		case ^ast.Proc_Lit:
			results := v.type.results.list if v.type != nil && v.type.results != nil else {}
			append(&data.procs, InlayHintProc{data.depth, results})
			return

		case ^ast.Return_Stmt:
			if len(v.results) > 0 do return // explicit return, skip
			return_node = &v.stmt_base

		case ^ast.Or_Return_Expr:
			return_node = &v.expr_base
			is_or_return = true

		case: return
		}

		if len(data.procs) == 0 do return // not inside a proc

		proc_data := &data.procs[len(data.procs)-1]

		// only add hint if current proc has all-named returns
		if len(proc_data.results) == 0 do return
		for res in proc_data.results {
			if len(res.names) == 0 do return
		}

		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, " ")

		for res, i in proc_data.results {
			for name, j in res.names {
				str := expr_name(name) or_continue
				if i > 0 || j > 0 {
					strings.write_string(&sb, ", ")
				}
				if is_or_return && i == len(proc_data.results)-1 && j == len(res.names)-1 {
					strings.write_string(&sb, "_")
				} else {
					strings.write_string(&sb, str)
				}
			}
		}

		inlay_hint_add(data, inlay_hint_end_pos(return_node), .Parameter, strings.to_string(sb))

		return true
	}

	/*
		Adds inlay hints for unhandled optional result value.
		#optional_ok and #optional_allocator_error
	*/
	add_result_hints :: proc (
		node: ^ast.Node,
		data: ^InlayHintCollector,
	) -> (ok: bool) {

		if !data.config.enable_inlay_hints_optional_result do return

		// a = foo()  |  a := foo()
		lhs, rhs: []^ast.Expr
		#partial switch v in node.derived {
		case ^ast.Assign_Stmt: lhs, rhs = v.lhs, v.rhs
		case ^ast.Value_Decl:  lhs, rhs = v.names, v.values
		case: return
		}

		// optional result can only be handled when there is a single rhs expr
		if len(rhs) != 1 do return

		call := rhs[0].derived.(^ast.Call_Expr) or_return

		symbol_and_node := data.symbols[uintptr(call.expr)] or_return // could not resolve symbol
		proc_symbol := symbol_and_node.symbol.value.(SymbolProcedureValue) or_return // not a procedure call, e.g. type cast

		if .Optional_Ok not_in proc_symbol.tags &&
		   .Optional_Allocator_Error not_in proc_symbol.tags {
			return
		}

		// check if all results are handled
		results_len: int
		for field in proc_symbol.return_types {
			results_len += len(field.names)
		}
		if len(lhs) >= results_len do return

		// a, b[[, _]] := foo()
		last := lhs[len(lhs)-1]
		inlay_hint_add(data, inlay_hint_end_pos(last), .Parameter, ", _")

		return true
	}

	ast.walk(&visitor, decl)

	return data.hints[:]
}
