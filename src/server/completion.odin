#+feature dynamic-literals
package server

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "src:common"
import "src:spall"

CompletionResult :: struct {
	symbol:          Symbol,
	snippet:         Snippet_Info,
	completion_item: Maybe(CompletionItem), // if we provide the completion item it will just use that
	detail:          string,
	score:           f32,
}

Completion_Type :: enum {
	Implicit,
	Selector,
	Switch_Type,
	Identifier,
	Comp_Lit,
	Directive,
	Package,
	Attribute,
}

get_completion_list :: proc(
	document: ^Document,
	position: common.Position,
	completion_context: CompletionContext,
	config: ^common.Config,
) -> (
	CompletionList,
	bool,
) {
	spall.trace(#procedure, document.fullpath)

	list: CompletionList

	position_context, ok := get_document_position_context(document, position, .Completion)

	if !ok || position_context.abort_completion {
		return list, true
	}

	if position_context.import_stmt == nil {
		if strings.contains_any(completion_context.triggerCharacter, "/:\"") {
			return list, true
		}
	} else {
		// Check only when the import fullpath length is > 1, to allow
		// completion of modules when the initial '"' quote is entered.
		if len(position_context.import_stmt.fullpath) > 1 &&
		   position_context.position == position_context.import_stmt.end.offset &&
		   completion_context.triggerCharacter == "\"" {
			// The completion was called for an import statement where the
			// cursor is on the ending quote, so abort early to prevent
			// performing another completion.
			return list, true
		}
	}

	ast_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
	)
	ast_context.position_hint = position_context.hint
	ast_context.current_package = ast_context.document_package
	ast_context.value_decl = position_context.value_decl

	get_globals(document.ast, &ast_context)
	get_locals(&ast_context, &position_context)

	// Track own logic separately
	spall.trace(#procedure + " self", document.fullpath)

	completion_type: Completion_Type = .Identifier

	if position_context.comp_lit != nil && is_lhs_comp_lit(&position_context) {
		completion_type = .Comp_Lit
	}

	if position_context.selector != nil {
		if position_context.selector_expr != nil {
			if selector_call, ok := position_context.selector_expr.derived.(^ast.Selector_Call_Expr); ok {
				if !position_in_node(selector_call.call, position_context.position) {
					completion_type = .Selector
				}
			} else if selector, ok := position_context.selector_expr.derived.(^ast.Selector_Expr); ok {
				completion_type = .Selector
			}
		} else if _, ok := position_context.selector.derived.(^ast.Implicit_Selector_Expr); !ok {
			// variadic args seem to work by setting it as an implicit selector expr, in that case
			// we want an identifier (eg. foo :: proc(args: ..{*}))

			// Otherwise it's a selector
			completion_type = .Selector
		}
	}

	if position_context.tag != nil {
		completion_type = .Directive
	}

	if is_in_attribute(&position_context) {
		completion_type = .Attribute
	}

	if position_context.implicit {
		completion_type = .Implicit
	}

	if position_context.import_stmt != nil {
		completion_type = .Package
	}

	done: if position_context.switch_type_stmt != nil && position_context.case_clause != nil {

		if position_context.switch_stmt != nil &&
		   position_context.switch_type_stmt.pos.offset <= position_context.switch_stmt.pos.offset {
			break done
		}

		if assign, ok := position_context.switch_type_stmt.tag.derived.(^ast.Assign_Stmt);
		   ok && assign.rhs != nil && len(assign.rhs) == 1 {
			ast_context.use_locals = true

			if symbol, ok := resolve_value_type_expression(&ast_context, assign.rhs[0]); ok {
				if union_value, ok := symbol.value.(SymbolUnionValue); ok {
					completion_type = .Switch_Type
				}
			}
		}
	}

	//Currently we do not do any completion in string literals, but it could be possible in the future for formatted strings
	if position_context.basic_lit != nil {
		if _, ok := position_context.basic_lit.derived.(^ast.Basic_Lit); ok {
			return list, true
		}
	}

	arg_symbol := get_target_symbol(&ast_context, &position_context)

	results := make([dynamic]CompletionResult, 0, allocator = context.temp_allocator)
	is_incomplete := false

	// TODO: as these are mutally exclusive, should probably just make them return a slice?
	switch completion_type {
	case .Comp_Lit:
		is_incomplete = get_comp_lit_completion(&ast_context, &position_context, &results, config)
	case .Identifier:
		is_incomplete = get_identifier_completion(&ast_context, &position_context, &results, config)
	case .Implicit:
		is_incomplete = get_implicit_completion(&ast_context, &position_context, &results)
	case .Selector:
		is_incomplete = get_selector_completion(&ast_context, &position_context, &results, config)
	case .Switch_Type:
		is_incomplete = get_type_switch_completion(&ast_context, &position_context, &results)
	case .Directive:
		is_incomplete = get_directive_completion(&ast_context, &position_context, &results)
	case .Attribute:
		is_incomplete = get_attribute_completion(&ast_context, &position_context, &results)
	case .Package:
		is_incomplete = get_package_completion(&ast_context, &position_context, &results, config)
	}

	items := convert_completion_results(
		&ast_context,
		&position_context,
		results[:],
		completion_type,
		arg_symbol,
		config,
	)
	add_completion_text_edits(items, &position_context, completion_type, position, config)
	list.items = items
	list.isIncomplete = is_incomplete
	return list, true
}

get_objc_block_capture_target :: proc(
	ast_context: ^AstContext,
	call: ^ast.Call_Expr,
	param_index: int,
) -> (Symbol, bool) {
	capture_count := len(call.args) - 1
	if capture_count <= 0 || param_index >= capture_count {
		return {}, false
	}

	block_symbol, block_ok := resolve_type_expression(ast_context, call.expr)
	if !block_ok || block_symbol.name != "objc_block" || !is_objc_intrinsics_package(block_symbol.pkg) {
		return {}, false
	}

	handler_symbol, handler_symbol_ok := resolve_type_expression(ast_context, call.args[len(call.args) - 1])
	if !handler_symbol_ok {
		return {}, false
	}
	handler, handler_ok := handler_symbol.value.(SymbolProcedureValue)
	if !handler_ok {
		return {}, false
	}

	param_count := proc_total_arg_count(handler)
	if capture_count > param_count {
		return {}, false
	}
	field, field_ok := proc_field_from_list_at(handler.arg_types, param_count - capture_count + param_index)
	if !field_ok {
		return {}, false
	}
	type_expr, _ := proc_field_type_for_call(field)
	return resolve_type_expression(ast_context, type_expr)
}

get_target_symbol :: proc(ast_context: ^AstContext, position_context: ^DocumentPositionContext) -> Maybe(Symbol) {
	if position_context.call != nil {
		if call, ok := position_context.call.derived.(^ast.Call_Expr); ok {
			if param_index, ok := find_position_in_call_param(position_context, call^); ok {
				// Manually check this so we handle the pointer case of the first argument
				if ident, ok := call.expr.derived.(^ast.Ident); ok && param_index == 0 {
					switch ident.name {
					case "append", "non_zero_append":
						return Symbol{value = SymbolDynamicArrayValue{}, pointers = 1}
					}
				}
				if target, ok := get_objc_block_capture_target(ast_context, call, param_index); ok {
					return target
				}
				if call_symbol, ok := resolve_type_expression(ast_context, call.expr); ok {
					if value, ok := call_symbol.value.(SymbolProcedureValue); ok {
						if arg_type, arg_type_ok := get_proc_arg_type_from_index(value, param_index); ok {
							if position_context.field_value != nil {
								// we are using a named param so we want to ensure we use that type and not the
								// type at the index
								if name, ok := position_context.field_value.field.derived.(^ast.Ident); ok {
									if i, ok := get_field_list_name_index(name.name, value.arg_types); ok {
										arg_type = value.arg_types[i]
									}
								}
							}
							if arg_type != nil {
								if arg_type.type != nil {
									if resolved_arg_symbol, ok := resolve_type_expression(ast_context, arg_type.type);
									   ok {
										return resolved_arg_symbol
									}
								} else if arg_type.default_value != nil {
									if resolved_arg_symbol, ok := resolve_type_expression(
										ast_context,
										arg_type.default_value,
									); ok {
										return resolved_arg_symbol
									}
								}
							}
						}
					}
				}
			}
		}
	}
	return nil
}

convert_completion_results :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: []CompletionResult,
	completion_type: Completion_Type,
	target_symbol: Maybe(Symbol),
	config: ^common.Config,
) -> []CompletionItem {
	spall.trace(#procedure, ast_context.fullpath)

	for &result in results {
		score_completion_item(&result, ast_context.current_package)
	}

	slice.sort_by(results, proc(i, j: CompletionResult) -> bool {
		if j.score != i.score {
			return j.score < i.score
		}
		return j.symbol.name > i.symbol.name
	})

	top_results := results
	// Just to keep consistency to what it was before these changes
	if completion_type == .Identifier {
		//hard code for now
		top_results = results[0:(min(100, len(results)))]
	}

	items := make([dynamic]CompletionItem, 0, len(top_results), allocator = context.temp_allocator)

	for result, i in top_results {
		result := result
		if item, ok := result.completion_item.?; ok {
			if config.enable_label_details {
				item.labelDetails = CompletionItemLabelDetails {
					description = item.detail,
				}
			}
			// temporary as we move things to use the symbols directly
			if item.documentation == nil {
				item.documentation = MarkupContent {
					kind  = "markdown",
					value = fmt.tprintf("```odin\n%v\n```", item.detail),
				}
				item.detail = ""
			} else if s, ok := item.documentation.(string); ok && s == "" {
				item.documentation = MarkupContent {
					kind  = "markdown",
					value = fmt.tprintf("```odin\n%v\n```", item.detail),
				}
				item.detail = ""
			}
			if item.sortText == nil {
				item.sortText = fmt.tprintf("%05d", i)
			}
			append(&items, item)
			continue
		}

		if len(config.completion_exclude_attributes) > 0 {
			if symbol_has_attributes(result.symbol, config.completion_exclude_attributes) {
				continue
			}
		}

		//Skip procedures when the position is in proc decl
		if position_in_proc_decl(position_context) &&
		   result.symbol.type == .Function &&
		   config.enable_procedure_context {
			continue
		}

		// Skip certain symbols when defining a type for a struct field
		if position_should_skip_struct_type_decl(position_context) {
			to_skip: bit_set[SymbolType] = {.Function, .Variable, .Constant, .Field}
			if result.symbol.type in to_skip {
				continue
			}
		}

		if result.snippet.insert != "" {
			item := CompletionItem {
				label            = result.symbol.name,
				insertText       = result.snippet.insert,
				kind             = .Snippet,
				detail           = result.snippet.detail,
				documentation    = result.symbol.doc,
				insertTextFormat = .Snippet,
				sortText         = fmt.tprintf("%05d", i),
			}

			edits := make([dynamic]TextEdit, context.temp_allocator)

			for pkg in result.snippet.packages {
				edit, ok := get_core_insert_package_if_non_existent(ast_context, pkg)
				if ok {
					append(&edits, edit)
				}
			}

			item.additionalTextEdits = edits[:]

			append(&items, item)
			continue
		}

		build_documentation(ast_context, &result.symbol, true)
		item := CompletionItem {
			label         = result.symbol.name,
			documentation = write_hover_content(ast_context, result.symbol),
			sortText      = fmt.tprintf("%05d", i),
		}

		if config.enable_completion_matching {
			if s, ok := target_symbol.(Symbol);
			   ok && (completion_type == .Selector || completion_type == .Identifier) {
				handle_matching(ast_context, position_context, result.symbol, s, &item, completion_type)
			}
		}

		if config.enable_label_details {
			// detail      = left
			// description = right
			details := CompletionItemLabelDetails{}
			if result.detail != "" {
				details.description = result.detail
				item.detail = result.detail
			} else {
				details.detail = get_completion_details(ast_context, result.symbol)
				details.description = get_completion_description(ast_context, result.symbol)
				if details.detail != "" {
					item.detail = details.detail
				} else if details.description != "" {
					item.detail = details.description
				}
			}
			// hack for sublime text's issue
			// remove when this issue is fixed: https://github.com/sublimehq/sublime_text/issues/6033
			// or if this PR gets merged: https://github.com/sublimelsp/LSP/pull/2293
			if config.client_name == "Sublime Text LSP" {
				if strings.contains(details.detail, "..") && strings.contains(details.detail, "#") {
					s, _ := strings.replace_all(details.detail, "..", "ꓸꓸ", allocator = context.temp_allocator)
					details.detail = s
				}
			}
			item.labelDetails = details
		}

		item.kind = symbol_type_to_completion_kind(result.symbol.type)

		is_objc_method := completion_type == .Selector &&
		   result.symbol.type == .Field && .ObjC in result.symbol.flags
		is_objc_class_method := is_objc_method && .ObjCIsClassMethod in result.symbol.flags
		is_objc_instance_method := is_objc_method && .ObjCIsClassMethod not_in result.symbol.flags &&
		   is_arrow_selector_access(position_context)
		is_objc_selector_method := is_objc_class_method || is_objc_instance_method
		if should_add_parens_snippet(position_context, config, is_objc_selector_method ? .Function : result.symbol.type) {
			no_args := false
			receiver_count := is_objc_instance_method ? 1 : 0
			if proc_value, ok := result.symbol.value.(SymbolProcedureValue); is_objc_selector_method && ok {
				no_args = get_proc_arg_count(proc_value) <= receiver_count
			} else if group_value, ok := result.symbol.value.(SymbolProcedureGroupValue); is_objc_selector_method && ok {
				if group, ok := group_value.group.derived.(^ast.Proc_Group); ok && len(group.args) > 0 {
					no_args = true
					for member_expr in group.args {
						member, member_ok := resolve_type_expression(ast_context, member_expr)
						if !member_ok {
							no_args = false
							break
						}
						member_proc, ok := member.value.(SymbolProcedureValue)
						if !ok || get_proc_arg_count(member_proc) > receiver_count {
							no_args = false
							break
						}
					}
				}
			}
			if is_objc_selector_method && no_args {
				item.insertText = fmt.tprintf("%v()$0", item.label)
			} else {
				item.insertText = fmt.tprintf("%v($0)", item.label)
			}
			item.insertTextFormat = .Snippet
			item.deprecated = .Deprecated in result.symbol.flags
			item.command = Command {
				command = "editor.action.triggerParameterHints",
			}
		}

		append(&items, item)
	}

	if completion_type == .Identifier {
		append_non_imported_packages(ast_context, position_context, &items, config)
	}

	return items[:]
}


@(private = "file")
add_completion_text_edits :: proc(
	items: []CompletionItem,
	position_context: ^DocumentPositionContext,
	completion_type: Completion_Type,
	position: common.Position,
	config: ^common.Config,
) {
	if completion_type != .Identifier && completion_type != .Selector do return
	insert_range, replace_range := get_completion_edit_ranges(position_context, position)
	for &item in items {
		// Preserve supplied primary edits
		if item.textEdit != nil do continue
		// Preserve context-specific multi-edit completions, such as auto-imports and implicit selectors.
		if len(item.additionalTextEdits.? or_else nil) > 0 do continue

		new_text := item.insertText.(string) or_else item.label
		if config.completion_insert_replace_support {
			item.textEdit = InsertReplaceEdit {
				newText = new_text,
				insert  = insert_range,
				replace = replace_range,
			}
		} else {
			item.textEdit = TextEdit {
				newText = new_text,
				range   = insert_range,
			}
		}
	}
}

@(private = "file")
get_completion_edit_ranges :: proc(
	position_context: ^DocumentPositionContext,
	position: common.Position,
) -> (insert, replace: common.Range) {
	insert = { start = position, end = position}
	replace = { start = position, end = position}

	src := transmute([]u8)position_context.file.src
	cursor := position_context.position
	if cursor < 0 || cursor > len(src) do return insert, replace

	start, end := cursor, cursor

	for start > 0 {
		r, width := utf8.decode_last_rune(src[:start])
		if width == 0 || (!tokenizer.is_letter(r) && !tokenizer.is_digit(r)) do break
		start -= width
	}

	for end < len(src) {
		r, width := utf8.decode_rune(src[end:])
		if width == 0 || (!tokenizer.is_letter(r) && !tokenizer.is_digit(r)) do break
		end += width
	}

	insert.start.character -= common.get_character_offset_u8_to_u16(cursor - start, src[start:cursor])
	replace.start = insert.start
	replace.end.character += common.get_character_offset_u8_to_u16(end - cursor, src[cursor:end])

	return insert, replace
}

should_add_parens_snippet :: proc(position_context: ^DocumentPositionContext, config: ^common.Config, result_type: SymbolType) -> bool{
	if result_type != .Function {
		return false
	}

	if !config.enable_procedure_snippet || !config.enable_snippets {
		return false
	}

	if position_context.call == nil {
		return true
	}

	if call, ok := position_context.call.derived.(^ast.Call_Expr); ok {
		return !position_in_node(call.expr, position_context.position)
	}

	return true
}

score_completion_item :: proc(item: ^CompletionResult, curr_pkg: string) {
	if _, ok := item.completion_item.?; ok {
		return
	}

	if .Local in item.symbol.flags {
		item.score += 1
	}

	if item.symbol.type == .Variable {
		item.score += 1
	}

	if item.symbol.type == .Field {
		item.score += 2
	}

	if item.symbol.pkg == curr_pkg {
		item.score += 1
	}

	if strings.has_prefix(item.symbol.name, "_") {
		item.score -= 0.5
	}
}

@(private = "file")
handle_matching :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	result_symbol: Symbol,
	arg_symbol: Symbol,
	item: ^CompletionItem,
	completion_type: Completion_Type,
) {
	spall.trace(#procedure, ast_context.fullpath)

	should_skip :: proc(arg_symbol, result_symbol: Symbol) -> bool {
		if v, ok := arg_symbol.value.(SymbolBasicValue); ok {
			if v.ident.name == "any" {
				return true
			}
		}

		if _, ok := result_symbol.value.(SymbolUntypedValue); ok && arg_symbol.type == .Keyword {
			if _, ok := are_symbol_untyped_basic_same_typed(arg_symbol, result_symbol); !ok {
				if _, ok := are_symbol_untyped_basic_same_typed(result_symbol, arg_symbol); !ok {
					return true
				}
				return false
			}
			return false
		}

		if r, ok := result_symbol.value.(SymbolBasicValue); ok {
			if a, ok := arg_symbol.value.(SymbolBasicValue); ok {
				return r.ident.name != a.ident.name
			}
		}

		if _, ok := arg_symbol.value.(SymbolSliceValue); ok {
			if _, ok := result_symbol.value.(SymbolDynamicArrayValue); ok {
				return false
			}
		}

		a_id := reflect.union_variant_typeid(arg_symbol.value)
		b_id := reflect.union_variant_typeid(result_symbol.value)

		if a_id != b_id {
			return true
		}

		#partial switch v in arg_symbol.value {
		case SymbolMapValue, SymbolDynamicArrayValue, SymbolSliceValue, SymbolMultiPointerValue, SymbolFixedArrayValue:
			return false
		}

		if result_symbol.uri != arg_symbol.uri || result_symbol.range != arg_symbol.range {
			return true
		}

		return false
	}

	contains_unary :: proc(arg: ^ast.Expr) -> bool {
		if arg == nil {
			return false
		}

		#partial switch n in arg.derived {
		case ^ast.Unary_Expr:
			return true
		case ^ast.Field_Value:
			return contains_unary(n.value)
		}

		return false
	}

	if should_skip(arg_symbol, result_symbol) {
		return
	}

	suffix := ""
	prefix := ""

	if _, ok := arg_symbol.value.(SymbolSliceValue); ok {
		if v, ok := result_symbol.value.(SymbolDynamicArrayValue); ok && v.cap == nil {
			suffix = "[:]"
		}
	}

	diff := result_symbol.pointers - arg_symbol.pointers
	if diff > 0 {
		suffix = repeat("^", diff, context.temp_allocator)
	}

	if diff < 0 && !contains_unary(position_context.call_arg) {
		prefix = "&"
	}

	if completion_type == .Identifier {
		item.insertText = fmt.tprint(prefix, item.label, suffix, sep = "")
	} else if completion_type == .Selector {
		item.insertText = fmt.tprint(item.label, suffix, sep = "")
		if prefix != "" {
			if range, ok := get_range_from_selection_start_to_dot(position_context); ok {
				prefix_edit := TextEdit {
					range = {start = range.start, end = range.start},
					newText = "&",
				}

				additionalTextEdits := make([]TextEdit, 1, context.temp_allocator)
				additionalTextEdits[0] = prefix_edit
				item.additionalTextEdits = additionalTextEdits
			}
		}
	}
}

@(private = "file")
position_should_skip_struct_type_decl :: proc(position_context: ^DocumentPositionContext) -> bool {
	spall.trace(#procedure)

	if position_context.value_decl == nil {
		return false
	}

	if len(position_context.value_decl.values) != 1 {
		return false
	}

	if _, ok := position_context.value_decl.values[0].derived.(^ast.Struct_Type); !ok {
		return false
	}

	field := position_context.struct_field
	if field == nil {
		return false
	}

	// recurses through the field types to ensure we provide completions when inside a struct decl,
	// but we're trying to complete something like a map key type.
	should_skip_field :: proc(expr: ^ast.Expr, position: common.AbsolutePosition) -> bool {
		if expr == nil || !position_in_node(expr, position) {
			return false
		}

		#partial switch n in expr.derived {
		case ^ast.Array_Type:
			if position_in_node(n.len, position) {
				return false
			}
			if position_in_node(n.elem, position) {
				return should_skip_field(n.elem, position)
			}
		case ^ast.Fixed_Capacity_Dynamic_Array_Type:
			if position_in_node(n.capacity, position) {
				return false
			}
			if position_in_node(n.elem, position) {
				return should_skip_field(n.elem, position)
			}
		case ^ast.Matrix_Type:
			if position_in_node(n.row_count, position) || position_in_node(n.column_count, position) {
				return false
			}
			if position_in_node(n.elem, position) {
				return should_skip_field(n.elem, position)
			}
		case ^ast.Map_Type:
			if position_in_node(n.key, position) {
				return should_skip_field(n.key, position)
			}
			if position_in_node(n.value, position) {
				return should_skip_field(n.value, position)
			}
		case ^ast.Pointer_Type:
			return should_skip_field(n.elem, position)
		case ^ast.Multi_Pointer_Type:
			return should_skip_field(n.elem, position)
		case ^ast.Dynamic_Array_Type:
			return should_skip_field(n.elem, position)
		case ^ast.Distinct_Type:
			return should_skip_field(n.type, position)
		case ^ast.Poly_Type:
			return should_skip_field(n.type, position)
		case ^ast.Helper_Type:
			return should_skip_field(n.type, position)
		case ^ast.Typeid_Type:
			return should_skip_field(n.specialization, position)
		}

		return true
	}

	return should_skip_field(field.type, position_context.position)
}

get_completion_details :: proc(ast_context: ^AstContext, symbol: Symbol) -> string {
	#partial switch v in symbol.value {
	case SymbolProcedureValue:
		sb := strings.builder_make(ast_context.allocator)
		write_proc_param_list_and_return(&sb, v)
		return strings.to_string(sb)
	case SymbolAggregateValue:
		return "(..)"
	}
	return ""
}

get_completion_description :: proc(ast_context: ^AstContext, symbol: Symbol) -> string {
	#partial switch v in symbol.value {
	case SymbolProcedureValue:
		return ""
	case SymbolAggregateValue:
		return ""
	}
	sb := strings.builder_make(ast_context.allocator)
	if write_symbol_type_information(&sb, ast_context, symbol) {
		return strings.to_string(sb)
	}
	return get_short_signature(ast_context, symbol)
}

is_in_attribute :: proc(position_context: ^DocumentPositionContext) -> bool {
	src := position_context.file.src
	pos := position_context.position

	if pos > len(src) {
		return false
	}

	crossed_comma := false

	for i := pos - 1; i >= 0; i -= 1 {
		switch src[i] {
		case '@':
			return !position_in_comment(position_context.file, pos)
		case '\n', ')':
			return false
		case ',':
			crossed_comma = true
		case '=':
			if !crossed_comma {
				return false
			}
		case '(', ' ', '\t', '"':
			continue
		case:
			if !tokenizer.is_letter(rune(src[i])) && !tokenizer.is_digit(rune(src[i])) {
				return false
			}
		}
	}

	return false
}

position_in_comment :: proc(file: ast.File, position: common.AbsolutePosition) -> bool {
	for group in file.comments {
		if group.pos.offset <= position && position <= group.end.offset {
			return true
		}
	}

	return false
}

completion_items_attributes: []CompletionResult

@(init)
_init_completion_items_attributes :: proc "contextless" () {
	context = runtime.default_context()
	attributes := make([dynamic]CompletionResult, 0, len(attribute_docs), allocator = context.allocator)
	for name, doc in attribute_docs {
		documentation := MarkupContent {
			kind  = "markdown",
			value = doc,
		}
		append(
			&attributes,
			CompletionResult {
				completion_item = CompletionItem{label = name, kind = .Keyword, documentation = documentation},
			},
		)
	}
	completion_items_attributes = attributes[:]
}

get_attribute_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	append(results, ..completion_items_attributes[:])
	return false
}

struct_directive_names :: []string {
	"align",
	"all_or_none",
	"max_field_align",
	"min_field_align",
	"no_copy",
	"packed",
	"raw_union",
	"simple",
}

union_directive_names :: []string {
	"align",
	"no_nil",
	"shared_nil",
}

switch_directive_names :: []string {
	"partial",
}

range_directive_names :: []string {
	"reverse",
	"unroll",
}

for_directive_names :: []string {
	"unroll",
}

procedure_directive_names :: []string {
	"bounds_check",
	"no_bounds_check",
	"optional_allocator_error",
	"optional_ok",
	"type_assert",
	"no_type_assert",
}

general_directive_names :: []string {
	"any_int",
	"assert",
	"branch_location",
	"bounds_check",
	"by_ptr",
	"caller_expression",
	"caller_location",
	"config",
	"c_vararg",
	"defined",
	"directory",
	"exists",
	"file",
	"force_inline",
	"force_no_inline",
	"hash",
	"line",
	"load",
	"load_directory",
	"load_hash",
	"location",
	"must_tail",
	"no_alias",
	"no_bounds_check",
	"no_broadcast",
	"no_capture",
	"no_type_assert",
	"optional_allocator_error",
	"optional_ok",
	"panic",
	"partial",
	"procedure",
	"reverse",
	"row_major",
	"column_major",
	"simd",
	"soa",
	"soa_split",
	"sparse",
	"subtype",
	"type",
	"type_assert",
	"unroll",
}

@(private = "file")
append_directive_completions :: proc(results: ^[dynamic]CompletionResult, names: []string) {
	for name in names {
		item := CompletionItem {
			label = name,
			kind  = .Constant,
		}
		if doc, ok := directive_docs[name]; ok {
			item.documentation = MarkupContent {
				kind  = "markdown",
				value = doc,
			}
		}
		append(results, CompletionResult{completion_item = item})
	}
}

@(private = "file")
directive_is_before_body :: proc(position_context: ^DocumentPositionContext, keyword: tokenizer.Pos) -> bool {
	start := max(keyword.offset, 0)
	end := min(position_context.position, len(position_context.file.src))
	for i := start; i < end; i += 1 {
		if position_context.file.src[i] == '{' {
			return false
		}
	}
	return true
}

get_directive_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	is_incomplete := false

	if position_context.tag_stmt != nil &&
	   position_context.tag_stmt.stmt != nil &&
	   position_context.position < position_context.tag_stmt.stmt.pos.offset {
		#partial switch stmt in position_context.tag_stmt.stmt.derived {
		case ^ast.Switch_Stmt, ^ast.Type_Switch_Stmt:
			append_directive_completions(results, switch_directive_names)
			return is_incomplete
		case ^ast.Range_Stmt:
			append_directive_completions(results, range_directive_names)
			return is_incomplete
		case ^ast.For_Stmt:
			append_directive_completions(results, for_directive_names)
			return is_incomplete
		}
	}

	if position_context.struct_type != nil &&
	   directive_is_before_body(position_context, position_context.struct_type.pos) {
		append_directive_completions(results, struct_directive_names)
		return is_incomplete
	}

	if position_context.union_type != nil &&
	   directive_is_before_body(position_context, position_context.union_type.pos) {
		append_directive_completions(results, union_directive_names)
		return is_incomplete
	}

	if position_context.switch_stmt != nil && position_context.position < position_context.switch_stmt.pos.offset {
		append_directive_completions(results, switch_directive_names)
		return is_incomplete
	}

	if position_context.switch_type_stmt != nil &&
	   position_context.position < position_context.switch_type_stmt.pos.offset {
		append_directive_completions(results, switch_directive_names)
		return is_incomplete
	}

	if position_context.function != nil &&
	   position_context.function.type != nil &&
	   position_context.position > position_context.function.type.end.offset &&
	   (position_context.function.body == nil ||
	    position_context.position < position_context.function.body.pos.offset) {
		append_directive_completions(results, procedure_directive_names)
		return is_incomplete
	}

	append_directive_completions(results, general_directive_names)
	return is_incomplete
}

get_comp_lit_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
	config: ^common.Config,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	if symbol, ok := resolve_comp_literal(ast_context, position_context); ok {
		#partial switch v in symbol.value {
		case SymbolStructValue:
			for name, i in v.names {
				if name == "_" {
					continue
				}

				if is_struct_field_hidden(name, symbol, ast_context, config) do continue
				
				set_ast_package_set_scoped(ast_context, symbol.pkg)

				if resolved, ok := resolve_type_expression(ast_context, v.types[i]); ok {
					if field_exists_in_comp_lit(position_context.comp_lit, name) {
						continue
					}

					construct_struct_field_symbol(&resolved, symbol.name, v, i)
					append(results, CompletionResult{symbol = resolved})
				}
			}
			return false
		case SymbolBitFieldValue:
			for name, i in v.names {
				if name == "_" {
					continue
				}

				set_ast_package_set_scoped(ast_context, symbol.pkg)

				if resolved, ok := resolve_type_expression(ast_context, v.types[i]); ok {
					if field_exists_in_comp_lit(position_context.comp_lit, name) {
						continue
					}

					construct_bit_field_field_symbol(&resolved, symbol.name, v, i)
					append(results, CompletionResult{symbol = resolved})
				}
			}
			return false

		case SymbolFixedArrayValue:
			symbol := resolve_type_expression(ast_context, v.len) or_break
			enum_value := symbol.value.(SymbolEnumValue) or_break
			append_enum_completion_items(enum_value, ast_context, position_context, results, dot_before_label=true)
			return false
		}
		return get_identifier_completion(ast_context, position_context, results, config)
	}

	return false
}

add_soa_field_completion :: proc(
	ast_context: ^AstContext,
	selector: Symbol,
	expr: ^ast.Expr,
	size: ^ast.Expr,
	results: ^[dynamic]CompletionResult,
	parent_name: string,
) {
	if .Soa not_in selector.flags && .SoaPointer not_in selector.flags {
		return
	}
	if symbol, ok := resolve_type_expression(ast_context, expr); ok {
		if v, ok := symbol.value.(SymbolStructValue); ok {
			for name, i in v.names {
				if name == "_" {
					continue
				}
				if i < len(v.from_usings) && v.from_usings[i] != -1 {
					continue
				}

				resolved := Symbol {
					type  = .Field,
					range = v.ranges[i],
					pkg   = parent_name,
				}
				if .SoaPointer in selector.flags {
					if s, ok := resolve_type_expression(ast_context, v.types[i]); ok {
						resolved.value = s.value
						resolved.pkg = symbol.name
					} else {
						continue
					}
				} else if size != nil {
					resolved.value = SymbolFixedArrayValue {
						expr = v.types[i],
						len  = size,
					}
				} else {
					resolved.value = SymbolMultiPointerValue {
						expr = v.types[i],
					}
				}
				resolved.name = name
				build_documentation(ast_context, &resolved)
				append(results, CompletionResult{symbol = resolved})
			}
		}
	}
}

// Keep indexed procedure groups intact for completion. Resolving one would
// choose an overload before the user has supplied arguments.
get_indexed_objc_method :: proc(expr: ^ast.Expr) -> (symbol: Symbol, found: bool) {
	if expr == nil do return
	selector, selector_ok := expr.derived.(^ast.Selector_Expr)
	if !selector_ok || selector.field == nil do return
	base, base_ok := selector.expr.derived.(^ast.Ident)
	if !base_ok do return
	if pkg, ok := indexer.index.collection.packages[base.name]; ok {
		return pkg.symbols[selector.field.name]
	}
	return
}

is_arrow_selector_access :: proc(position_context: ^DocumentPositionContext) -> bool {
	if position_context.selector_expr != nil {
		if expr, ok := position_context.selector_expr.derived.(^ast.Selector_Expr); ok {
			return expr.op.kind == .Arrow_Right
		}
	}
	return position_context.arrow
}

get_selector_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
	config: ^common.Config,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	ast_context.current_package = ast_context.document_package

	selector: Symbol
	ok: bool
	is_incomplete := false

	reset_ast_context(ast_context)

	selector, ok = resolve_type_expression(ast_context, position_context.selector)

	if !ok {
		return is_incomplete
	}

	is_objc_class := selector.type == .Struct && .Variable not_in selector.flags && .ObjC in selector.flags
	if selector.type != .Variable &&
	   selector.type != .Field &&
	   selector.type != .Package &&
	   selector.type != .Enum &&
	   selector.type != .Function &&
	   (selector.type == .Struct && .Variable not_in selector.flags && !is_objc_class) {
		// We don't want completions for struct types, but we do want completions for constant variables.
		// See tests `ast_global_non_mutable_completion` vs `ast_completion_global_selector_from_local_scope`
		return is_incomplete
	}

	set_ast_package_from_symbol_scoped(ast_context, selector)

	field: string

	if position_context.field != nil && position_in_node(position_context.field, position_context.position) {
		#partial switch v in position_context.field.derived {
		case ^ast.Ident:
			field = v.name
		}
	}

	receiver_start := position_context.selector.expr_base.pos.offset
	receiver_end := position_context.selector.expr_base.end.offset
	receiver := position_context.file.src[receiver_start:receiver_end]
	// Use the outer selector's operator to decide which completions to show.
	// For `self.impl->`, we need `->`, not the `.` used to access `impl`.
	access_expr := position_context.selector_expr
	if access_expr == nil {
		access_expr = position_context.selector
	}
	is_arrow_access := is_arrow_selector_access(position_context)

	if s, ok := selector.value.(SymbolProcedureValue); ok {
		if len(s.return_types) == 1 {
			if selector, ok = resolve_type_expression(ast_context, s.return_types[0].type); !ok {
				return false
			}
		}
	}

	if config.enable_fake_method && !is_objc_class {
		append_method_completion(ast_context, selector, position_context, results, receiver)
	}

	#partial switch v in selector.value {
	case SymbolFixedArrayValue:
		is_incomplete = true
		append_magic_array_like_completion(position_context, selector, results)
		if .Soa not_in selector.flags {
			add_fixed_array_selector_completions(v, field, results)
		}
		add_soa_field_completion(ast_context, selector, v.expr, v.len, results, selector.name)
	case SymbolUnionValue:
		is_incomplete = false

		append_magic_union_completion(position_context, receiver, results)

		for type in v.types {
			if symbol, ok := resolve_type_expression(ast_context, type); ok {
				base := get_symbol_pkg_name(ast_context, &symbol)

				item := CompletionItem {
					kind          = .EnumMember,
					detail        = fmt.tprintf("%v", selector.name),
					documentation = symbol.doc,
				}

				//Might be a hack...
				_, is_selector := type.derived.(^ast.Selector_Expr)

				if symbol.pkg == ast_context.document_package ||
				   base == "runtime" ||
				   base == "$builtin" ||
				   is_selector ||
				   is_using_package(ast_context, symbol.pkg) {
					item.label = fmt.tprintf(
						"(%v%v)",
						repeat("^", symbol.pointers, context.temp_allocator),
						node_to_string(type, true),
					)
				} else {
					item.label = fmt.tprintf(
						"(%v%v.%v)",
						repeat("^", symbol.pointers, context.temp_allocator),
						get_symbol_pkg_name(ast_context, &symbol),
						node_to_string(type, true),
					)
				}
				append(results, CompletionResult{completion_item = item})
			}
		}

	case SymbolEnumValue:
		is_incomplete = false

		for name in v.names {
			item := CompletionItem {
				label  = name,
				kind   = .EnumMember,
				detail = fmt.tprintf("%v.%v", selector.name, name),
			}
			append(results, CompletionResult{completion_item = item})
		}

	case SymbolBitSetValue:
		is_incomplete = false

		enumv, ok := unwrap_bitset(ast_context, selector)
		if !ok {break}

		remove_edit, rok := create_remove_edit(position_context, true)
		if !rok {break}

		// Sublime Text will remove the original `.` for some reason
		is_sublime := config.client_name == "Sublime Text LSP"

		for name in enumv.names {
			append(
				results,
				CompletionResult {
					completion_item = CompletionItem {
						label = fmt.tprintf(".%s", name),
						kind = .EnumMember,
						detail = fmt.tprintf("%s.%s", selector.name, name),
						additionalTextEdits = remove_edit,
					},
				},
			)
			in_text := fmt.tprintf(".%s in %s", name, receiver)
			append(
				results,
				CompletionResult {
					completion_item = CompletionItem {
						label = fmt.tprintf(".%s in", name),
						kind = .EnumMember,
						detail = in_text,
						insertText = is_sublime ? in_text : in_text[1:],
						additionalTextEdits = remove_edit,
					},
				},
			)
			not_in_text := fmt.tprintf(".%s not_in %s", name, receiver)
			append(
				results,
				CompletionResult {
					completion_item = CompletionItem {
						label = fmt.tprintf(".%s not_in", name),
						kind = .EnumMember,
						detail = not_in_text,
						insertText = is_sublime ? not_in_text : not_in_text[1:],
						additionalTextEdits = remove_edit,
					},
				},
			)
		}

	case SymbolStructValue:
		is_incomplete = false
		is_objc_value := .ObjC in selector.flags || len(v.objc_ivars) > 0

		// The same Objective-C type can be reached through several using paths.
		// Resolve each type's methods only through its nearest path.
		skipped_usings := make(map[int]bool, context.temp_allocator)
		if is_objc_value && is_arrow_access {
			nearest_usings := make(map[ObjcStructKey]int, context.temp_allocator)
			for using_index in v.usings {
				using_type := resolve_type_expression(ast_context, v.types[using_index]) or_continue
				if .ObjC not_in using_type.flags do continue
				key := ObjcStructKey{pkg = using_type.pkg, name = using_type.name}
				if previous, seen := nearest_usings[key]; seen {
					if previous == using_index do continue
					depth := 0
					for index := using_index; index != -1; index = v.from_usings[index] do depth += 1
					previous_depth := 0
					for index := previous; index != -1; index = v.from_usings[index] do previous_depth += 1
					if depth < previous_depth {
						skipped_usings[previous] = true
						nearest_usings[key] = using_index
					} else {
						skipped_usings[using_index] = true
					}
				} else {
					nearest_usings[key] = using_index
				}
			}
		}

		objc_field: for name, i in v.names {
			for using_index := v.from_usings[i]; using_index != -1; using_index = v.from_usings[using_index] {
				if skipped_usings[using_index] do continue objc_field
			}
			is_objc_ivar := symbol_struct_value_has_objc_ivar(v, i)

			// Value dot access only needs ivars. Fake methods are already added above,
			// so resolving expanded Objective-C methods would be wasted work.
			if is_objc_value && !is_arrow_access && !is_objc_ivar && !is_objc_class {
				continue
			}
			if is_objc_class && is_objc_ivar {
				continue
			}
			if name == "_" {
				if is_struct_field_using(v, i) {
					if symbol, ok := resolve_type_expression(ast_context, v.types[i]); ok {
						if value, ok := symbol.value.(SymbolFixedArrayValue); ok {
							add_fixed_array_selector_completions(value, field, results)
						}
					}
				}
				continue
			}

			if is_struct_field_hidden(name, selector, ast_context, config) do continue
			indexed_symbol, indexed := get_indexed_objc_method(v.types[i])
			if is_objc_class && indexed && .ObjCIsClassMethod not_in indexed_symbol.flags do continue

			symbol := indexed_symbol
			_, is_objc_group := indexed_symbol.value.(SymbolProcedureGroupValue)
			ok := indexed && .ObjC in indexed_symbol.flags && is_objc_group
			if !ok {
				symbol, ok = resolve_type_expression(ast_context, v.types[i])
			}
			if ok {
				if is_objc_class && .ObjCIsClassMethod not_in symbol.flags {
					continue
				}
				if expr, ok := access_expr.derived.(^ast.Selector_Expr); ok {
					if is_arrow_access {
						if !is_objc_ivar && symbol.type != .Function && symbol.type != .Type_Function {
							continue
						}
						if .ObjCIsClassMethod in symbol.flags {
							assert(.ObjC in symbol.flags)
							continue
						}
					} else if .ObjC in selector.flags && !is_objc_ivar && !is_objc_class {
						continue
					}
				}

				construct_struct_field_symbol(&symbol, selector.name, v, i)
				result := CompletionResult{symbol = symbol}
				if is_objc_ivar {
					// Keep ivars ahead of methods regardless of package scoring.
					result.score = 2
				} else if is_objc_class || (is_objc_value && is_arrow_access) {
					// Each using hop ranks below a method declared on the nearer class.
					using_index := v.from_usings[i]
					for using_index != -1 {
						result.score -= 2
						using_index = v.from_usings[using_index]
					}
				}
				append(results, result)

				if is_struct_field_using(v, i) {
					if value, ok := symbol.value.(SymbolFixedArrayValue); ok {
						add_fixed_array_selector_completions(value, field, results)
					}
				}
			} else {
				//just give some generic symbol with name.
				item := CompletionItem {
					label         = symbol.name,
					kind          = .Field,
					detail        = fmt.tprintf("%v: %v", name, node_to_string(v.types[i])),
					documentation = symbol.doc,
				}

				append(results, CompletionResult{completion_item = item})
			}
		}
	case SymbolBitFieldValue:
		is_incomplete = false

		for name, i in v.names {
			if name == "_" {
				continue
			}

			set_ast_package_from_symbol_scoped(ast_context, selector)

			if symbol, ok := resolve_type_expression(ast_context, v.types[i]); ok {
				item := CompletionItem {
					label         = name,
					kind          = .Field,
					detail        = fmt.tprintf(
						"%v.%v: %v",
						selector.name,
						name,
						type_to_string(ast_context, v.types[i]),
					),
					documentation = symbol.doc,
				}

				append(results, CompletionResult{completion_item = item})
			} else {
				//just give some generic symbol with name.
				item := CompletionItem {
					label         = symbol.name,
					kind          = .Field,
					detail        = fmt.tprintf("%v: %v", name, node_to_string(v.types[i])),
					documentation = symbol.doc,
				}
				append(results, CompletionResult{completion_item = item})
			}
		}

	case SymbolPackageValue:
		is_incomplete = true

		packages := make([dynamic]string, context.temp_allocator)
		if is_builtin_pkg(selector.pkg) {
			append(&packages, "$builtin")
			for built in indexer.builtin_packages {
				append(&packages, built)
			}
		} else {
			append(&packages, selector.pkg)
		}

		if searched, ok := fuzzy_search(field, packages[:], ast_context.fullpath); ok {
			for search in searched {
				symbol := search.symbol

				resolve_unresolved_symbol(ast_context, &symbol)
				append(results, CompletionResult{symbol = symbol})
			}
		} else {
			log.errorf("Failed to fuzzy search, field: %v, package: %v", field, selector.pkg)
			return is_incomplete
		}
	case SymbolDynamicArrayValue:
		is_incomplete = false
		append_magic_array_like_completion(position_context, selector, results)
		add_soa_field_completion(ast_context, selector, v.expr, nil, results, selector.name)
	case SymbolSliceValue:
		is_incomplete = false
		append_magic_array_like_completion(position_context, selector, results)
		add_soa_field_completion(ast_context, selector, v.expr, nil, results, selector.name)
	case SymbolMapValue:
		is_incomplete = false
		append_magic_map_completion(position_context, selector, results)

	case SymbolBasicValue:
		if selector.name == "any" {
			append(
				results,
				CompletionResult {
					completion_item = CompletionItem {
						label = "data",
						kind = .Field,
						detail = fmt.tprintf("%v.data", selector.name),
					},
				},
			)
			append(
				results,
				CompletionResult {
					completion_item = CompletionItem {
						label = "id",
						kind = .Field,
						detail = fmt.tprintf("%v.id", selector.name),
					},
				},
			)
		}
		if selector.signature == "string" {
			append_magic_array_like_completion(position_context, selector, results)
		}
	case SymbolUntypedValue:
		if v.type == .String {
			append_magic_array_like_completion(position_context, selector, results)
		}
	}

	return is_incomplete
}

add_fixed_array_selector_completions :: proc(
	v: SymbolFixedArrayValue,
	field: string,
	results: ^[dynamic]CompletionResult,
) {
	containsColor := 1
	containsCoord := 1

	expr_len := 0

	if v.len != nil {
		if basic, ok := v.len.derived.(^ast.Basic_Lit); ok {
			if expr_len, ok = strconv.parse_int(basic.tok.text); !ok {
				expr_len = 0
			}
		}
	}

	if field != "" {
		for i := 0; i < len(field); i += 1 {
			c := field[i]
			if _, ok := swizzle_color_map[c]; ok {
				containsColor += 1
			} else if _, ok := swizzle_coord_map[c]; ok {
				containsCoord += 1
			} else {
				return
			}
		}
	}

	if containsColor == 1 && containsCoord == 1 {
		save := expr_len
		for k in swizzle_color_components {
			if expr_len <= 0 {
				break
			}

			expr_len -= 1

			item := CompletionItem {
				label  = fmt.tprintf("%v%v", field, k),
				kind   = .Property,
				detail = fmt.tprintf("%v%v: %v", field, k, node_to_string(v.expr)),
			}
			append(results, CompletionResult{completion_item = item})
		}

		expr_len = save

		for k in swizzle_coord_components {
			if expr_len <= 0 {
				break
			}

			expr_len -= 1

			item := CompletionItem {
				label  = fmt.tprintf("%v%v", field, k),
				kind   = .Property,
				detail = fmt.tprintf("%v%v: %v", field, k, node_to_string(v.expr)),
			}
			append(results, CompletionResult{completion_item = item})
		}
	}

	if containsColor > 1 {
		for k in swizzle_color_components {
			if expr_len <= 0 {
				break
			}

			expr_len -= 1

			item := CompletionItem {
				label  = fmt.tprintf("%v%v", field, k),
				kind   = .Property,
				detail = fmt.tprintf("%v%v: [%v]%v", field, k, containsColor, node_to_string(v.expr)),
			}
			append(results, CompletionResult{completion_item = item})
		}
	} else if containsCoord > 1 {
		for k in swizzle_coord_components {
			if expr_len <= 0 {
				break
			}

			expr_len -= 1

			item := CompletionItem {
				label  = fmt.tprintf("%v%v", field, k),
				kind   = .Property,
				detail = fmt.tprintf("%v%v: [%v]%v", field, k, containsCoord, node_to_string(v.expr)),
			}
			append(results, CompletionResult{completion_item = item})
		}
	}
}

@(private = "file")
has_nearer_implicit_selector_context :: proc(
	position_context: ^DocumentPositionContext,
	start, end: int,
) -> bool {
	span := end - start

	if position_context.call != nil {
		call_span := position_context.call.end.offset - position_context.call.pos.offset
		if call_span < span &&
		   start <= position_context.call.pos.offset &&
		   position_context.call.end.offset <= end {
			return true
		}
	}
	if position_context.index != nil {
		index_span := position_context.index.end.offset - position_context.index.pos.offset
		if index_span < span &&
		   start <= position_context.index.pos.offset &&
		   position_context.index.end.offset <= end {
			return true
		}
	}

	return false
}

@(private = "file")
append_implicit_selector_result_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	result: Implicit_Selector_Result,
	results: ^[dynamic]CompletionResult,
) -> bool {
	#partial switch v in result.symbol.value {
	case SymbolEnumValue:
		if result.source == .Comp_Lit {
			for _, i in v.names {
				item := create_enum_completion_item(position_context, v, i)
				append(results, CompletionResult{completion_item = item})
			}
		} else {
			append_enum_completion_items(v, ast_context, position_context, results)
		}
		return true
	case SymbolUnionValue:
		if enum_value, ok := unwrap_super_enum(ast_context, v); ok {
			append_enum_completion_items(enum_value, ast_context, position_context, results, true)
			return true
		}
	case SymbolBitSetValue:
		if enum_value, ok := unwrap_bitset(ast_context, result.symbol); ok {
			append_enum_completion_items(enum_value, ast_context, position_context, results)
			return true
		}
	}
	return false
}

get_implicit_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	is_incomplete := false

	selector: Symbol

	reset_ast_context(ast_context)

	set_ast_package_from_symbol_scoped(ast_context, selector)

	if result, ok := resolve_implicit_selector_result(ast_context, position_context); ok {
		if append_implicit_selector_result_completion(ast_context, position_context, result, results) {
			return is_incomplete
		}
	}

	reset_ast_context(ast_context)
	set_ast_package_from_symbol_scoped(ast_context, selector)

	//value decl infer a : My_Enum = .*
	if position_context.value_decl != nil && position_context.value_decl.type != nil &&
	   !has_nearer_implicit_selector_context(
		   position_context,
		   position_context.value_decl.pos.offset,
		   position_context.value_decl.end.offset,
	   ) {

		if enum_value, unwrapped_super_enum, is_enum := unwrap_enum(ast_context, position_context.value_decl.type); is_enum {
			append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
			return is_incomplete
		}

		if position_context.comp_lit != nil {
			if symbol, ok := resolve_comp_literal(ast_context, position_context); ok {
				#partial switch v in symbol.value {
				case SymbolFixedArrayValue:
					symbol := resolve_type_expression(ast_context, v.len) or_break
					enum_value := symbol.value.(SymbolEnumValue) or_break
					append_enum_completion_items(enum_value, ast_context, position_context, results)
					return is_incomplete
				case SymbolStructValue:
					if position_context.field_value == nil do break
					symbol := resolve_implicit_selector_comp_literal(ast_context, position_context, symbol) or_break
					enum_value := symbol.value.(SymbolEnumValue) or_break
					append_enum_completion_items(enum_value, ast_context, position_context, results)
					return is_incomplete
				}
			}
		}
	}

	//enum switch infer
	if position_context.switch_stmt != nil &&
	   position_context.case_clause != nil &&
	   position_context.switch_stmt.cond != nil &&
	   !has_nearer_implicit_selector_context(
		   position_context,
		   position_context.switch_stmt.pos.offset,
		   position_context.switch_stmt.end.offset,
	   ) {
		used_enums := make(map[string]struct{}, 5, context.temp_allocator)

		if block, ok := position_context.switch_stmt.body.derived.(^ast.Block_Stmt); ok {
			for stmt in block.stmts {
				if case_clause, ok := stmt.derived.(^ast.Case_Clause); ok {
					for name in case_clause.list {
						if implicit, ok := name.derived.(^ast.Implicit_Selector_Expr); ok {
							used_enums[implicit.field.name] = {}
						}
					}
				}
			}
		}

		if enum_value, unwrapped_super_enum, is_enum := unwrap_enum(ast_context, position_context.switch_stmt.cond); is_enum {
			append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
			return is_incomplete
		}
	}

	if position_context.comp_lit != nil &&
	   position_context.parent_binary != nil &&
	   is_bitset_binary_operator(position_context.binary.op.text) {
		//bitsets
		if symbol, ok := resolve_first_symbol_from_binary_expression(ast_context, position_context.parent_binary); ok {
			set_ast_package_set_scoped(ast_context, symbol.pkg)

			if enum_value, ok := unwrap_bitset(ast_context, symbol); ok {
				append_enum_completion_items(enum_value, ast_context, position_context, results)
				return is_incomplete
			}
		}

		reset_ast_context(ast_context)
	}

	//infer bitset and enums based on the identifier comp_lit, i.e. a := My_Struct { my_ident = . }
	infer_bitset_enum: if position_context.comp_lit != nil && position_context.parent_comp_lit != nil {
		symbol := resolve_comp_literal(ast_context, position_context) or_break infer_bitset_enum
		comp_symbol := resolve_implicit_selector_comp_literal(ast_context, position_context, symbol) or_break infer_bitset_enum

		if enum_value, is_enum := comp_symbol.value.(SymbolEnumValue); is_enum {
			for _, i in enum_value.names {
				item := create_enum_completion_item(position_context, enum_value, i)
				append(results, CompletionResult{completion_item = item})
			}
			return is_incomplete
		}
		else if enum_value, is_bitset := unwrap_bitset(ast_context, comp_symbol); is_bitset {
			append_enum_completion_items(enum_value, ast_context, position_context, results)
			return is_incomplete
		}
	}

	if position_context.binary != nil &&
	   !has_nearer_implicit_selector_context(
		   position_context,
		   position_context.binary.pos.offset,
		   position_context.binary.end.offset,
	   ) {
		#partial switch position_context.binary.op.kind {
		case .Cmp_Eq, .Not_Eq, .In, .Not_In, .Lt, .Lt_Eq, .Gt, .Gt_Eq:
			context_node: ^ast.Expr
			enum_node: ^ast.Expr

			if position_in_node(position_context.binary.right, position_context.position) {
				context_node = position_context.binary.right
				enum_node = position_context.binary.left
			} else if position_in_node(position_context.binary.left, position_context.position) {
				context_node = position_context.binary.left
				enum_node = position_context.binary.right
			}

			if context_node != nil && enum_node != nil {
				if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, enum_node); ok {
					append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
					return is_incomplete
				}
			}

			reset_ast_context(ast_context)
		}
	}

	if position_context.returns != nil && position_context.function != nil &&
	   !has_nearer_implicit_selector_context(
		   position_context,
		   position_context.returns.pos.offset,
		   position_context.returns.end.offset,
	   ) {
		return_index: int

		if position_context.returns.results == nil {
			return is_incomplete
		}

		for result, i in position_context.returns.results {
			if position_in_node(result, position_context.position) {
				return_index = i
				break
			}
		}

		if position_context.function.type == nil {
			return is_incomplete
		}

		if position_context.function.type.results == nil {
			return is_incomplete
		}

		if len(position_context.function.type.results.list) > return_index {
			type_expr := position_context.function.type.results.list[return_index].type
			if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, type_expr); ok {
				append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
				return is_incomplete
			}
		}

		reset_ast_context(ast_context)
	}

	if position_context.index != nil &&
	   !has_nearer_implicit_selector_context(
		   position_context,
		   position_context.index.pos.offset,
		   position_context.index.end.offset,
	   ) {
		symbol: Symbol
		ok := false
		if position_context.previous_index != nil {
			symbol, ok = resolve_type_expression(ast_context, position_context.previous_index)
			if !ok {
				return is_incomplete
			}
		} else {
			symbol, ok = resolve_type_expression(ast_context, position_context.index.expr)
		}

		#partial switch v in symbol.value {
		case SymbolFixedArrayValue:
			if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, v.len); ok {
				append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
				return is_incomplete
			}
		case SymbolMapValue:
			if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, v.key); ok {
				append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
				return is_incomplete
			}
		}
	}

	if position_context.call != nil {
		if call, ok := position_context.call.derived.(^ast.Call_Expr); ok {
			parameter_index, parameter_ok := find_position_in_call_param(position_context, call^)
			old := ast_context.resolve_specific_overload
			ast_context.resolve_specific_overload = true
			old_call := ast_context.call
			ast_context.call = call
			defer {
				ast_context.resolve_specific_overload = old
				ast_context.call = old_call
			}
			if symbol, ok := resolve_type_expression(ast_context, call.expr); ok && parameter_ok {
				set_ast_package_set_scoped(ast_context, symbol.pkg)

				//Selector call expression always set the first argument to be the type of struct called, so increment it.
				if position_context.selector_expr != nil {
					if selector_call, ok := position_context.selector_expr.derived.(^ast.Selector_Call_Expr); ok {
						if selector_call.call == position_context.call {
							parameter_index += 1
						}
					}
				}

				#partial switch v in symbol.value {
				case SymbolProcedureValue:
					arg_type, arg_type_ok := get_proc_arg_type_from_index(v, parameter_index)
					if !arg_type_ok {
						return is_incomplete
					}
					if position_context.field_value != nil {
						// we are using a named param so we want to ensure we use that type and not the
						// type at the index
						if name, ok := position_context.field_value.field.derived.(^ast.Ident); ok {
							if i, ok := get_field_list_name_index(name.name, v.arg_types); ok {
								arg_type = v.arg_types[i]
							}
						}
					}
					type := arg_type.type
					if type == nil {
						if comp_lit, ok := arg_type.default_value.derived.(^ast.Comp_Lit); ok {
							type = comp_lit.type
						} else if selector, ok := arg_type.default_value.derived.(^ast.Selector_Expr); ok {
							type = selector.expr
						} else {
							type = arg_type.default_value
						}
					}

					if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, type); ok {
						append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
						return is_incomplete
					}
					if bitset_symbol, ok := resolve_type_expression(ast_context, type); ok {
						if enum_value, ok := unwrap_bitset(ast_context, bitset_symbol); ok {
							append_enum_completion_items(enum_value, ast_context, position_context, results)
							return is_incomplete
						}
					}
				case SymbolEnumValue:
					append_enum_completion_items(v, ast_context, position_context, results)
					return is_incomplete
				case SymbolStructValue:
					if type, ok := get_field_list_type_at_index(v.poly.list, parameter_index); ok {
						if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, type); ok {
							append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
						}
					}
					return is_incomplete
				case SymbolUnionValue:
					if type, ok := get_field_list_type_at_index(v.poly.list, parameter_index); ok {
						if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, type); ok {
							append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
						}
					}
					return is_incomplete
				}
			}
		}

		reset_ast_context(ast_context)
	}

	if position_context.assign != nil &&
	   position_context.assign.lhs != nil &&
	   len(position_context.assign.lhs) == 1 &&
	   is_bitset_assignment_operator(position_context.assign.op.text) {
		//bitsets
		if symbol, ok := resolve_type_expression(ast_context, position_context.assign.lhs[0]); ok {
			set_ast_package_set_scoped(ast_context, symbol.pkg)
			if value, ok := unwrap_bitset(ast_context, symbol); ok {
				for name in value.names {
					if position_context.comp_lit != nil && field_exists_in_comp_lit(position_context.comp_lit, name) {
						continue
					}

					item := CompletionItem {
						label  = name,
						kind   = .EnumMember,
						detail = name,
					}

					append(results, CompletionResult{completion_item = item})
				}

				return is_incomplete
			}
		}

		reset_ast_context(ast_context)
	}

	if position_context.assign != nil && position_context.assign.rhs != nil && position_context.assign.lhs != nil {
		rhs_index: int

		for elem in position_context.assign.rhs {
			if position_in_node(elem, position_context.position) {
				break
			} else {
				//procedures are the only types that can return more than one value
				if symbol, ok := resolve_type_expression(ast_context, elem); ok {
					if procedure, ok := symbol.value.(SymbolProcedureValue); ok {
						if procedure.return_types == nil {
							return is_incomplete
						}

						rhs_index += len(procedure.return_types)
					} else {
						rhs_index += 1
					}
				}
			}
		}

		if len(position_context.assign.lhs) > rhs_index {
			expr := position_context.assign.lhs[rhs_index]
			if enum_value, unwrapped_super_enum, ok := unwrap_enum(ast_context, expr); ok {
				append_enum_completion_items(enum_value, ast_context, position_context, results, unwrapped_super_enum)
				return is_incomplete
			}
		}

		reset_ast_context(ast_context)
	}

	return is_incomplete
}

add_implicit_selector_remove_edit :: proc(
	position_context: ^DocumentPositionContext,
	item: ^CompletionItem,
	name: string,
	valid_names: []string,
) {
	get_name :: proc(full_name: string) -> string {
		split_name := strings.split(full_name, ".", context.temp_allocator)
		return split_name[len(split_name) - 1]
	}

	enum_variant_name := get_name(name)
	found_match := false
	for valid_name in valid_names {
		if name == valid_name {
			continue
		}
		if enum_variant_name == get_name(valid_name) {
			found_match = true
			break
		}
	}

	if found_match {
		remove_edit, ok := create_implicit_selector_remove_edit(position_context)
		if !ok {
			return
		}
		item.additionalTextEdits = remove_edit
	} else {
		item.insertText = enum_variant_name
	}
}

create_implicit_selector_remove_edit :: proc(position_context: ^DocumentPositionContext) -> ([]TextEdit, bool) {
	if position_context.implicit_selector_expr != nil {
		range := common.get_token_range(position_context.implicit_selector_expr, position_context.file.src)

		end := range.start
		end.character += len(position_context.implicit_selector_expr.field.name)
		remove_range := common.Range {
			start = range.start,
			end   = end,
		}

		remove_edit := TextEdit {
			range   = remove_range,
			newText = "",
		}

		additionalTextEdits := make([]TextEdit, 1, context.temp_allocator)
		additionalTextEdits[0] = remove_edit

		return additionalTextEdits, true
	}

	return nil, false
}

get_identifier_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
	config: ^common.Config,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	lookup_name := ""
	is_incomplete := true

	if position_context.value_decl != nil {
		for value in position_context.value_decl.values {
			if struct_type, ok := value.derived.(^ast.Struct_Type); ok {
				if struct_type.fields != nil {
					for field in struct_type.fields.list {
						for name in field.names {
							if position_in_node(name, position_context.position) {
								return false
							}
						}
					}
				}
			} else if bit_field_type, ok := value.derived.(^ast.Bit_Field_Type); ok {
				for field in bit_field_type.fields {
					if position_in_node(field.name, position_context.position) {
						return false
					}
				}
			}
		}
	}

	if position_context.identifier != nil {
		if ident, ok := position_context.identifier.derived.(^ast.Ident); ok {
			lookup_name = ident.name
		} else if poly, ok := position_context.identifier.derived.(^ast.Poly_Type); ok {
			if poly.specialization != nil {
				if ident, ok := poly.specialization.derived.(^ast.Ident); ok {
					lookup_name = ident.name
				}
			}
		}
	}

	pkgs := make([dynamic]string, context.temp_allocator)

	usings := get_using_packages(ast_context)

	for u in usings {
		append(&pkgs, u)
	}

	append(&pkgs, ast_context.document_package)
	append(&pkgs, "$builtin")

	if fuzzy_results, ok := fuzzy_search(
		lookup_name,
		pkgs[:],
		ast_context.fullpath,
		resolve_fields = config.enable_fuzzy_field_search,
		field_depth = config.fuzzy_field_search_depth,
	); ok {
		for r in fuzzy_results {
			r := r
			resolve_unresolved_symbol(ast_context, &r.symbol)
			uri, _ := common.parse_uri(r.symbol.uri, context.temp_allocator)
			if uri.path != ast_context.fullpath {
				append(results, CompletionResult{score = r.score, symbol = r.symbol})
			}
		}
	}

	matcher := common.make_fuzzy_matcher(lookup_name)


	if position_context.call != nil {
		if call, ok := position_context.call.derived.(^ast.Call_Expr); ok {
			if call_symbol, ok := resolve_type_expression(ast_context, call.expr); ok {
				if value, ok := call_symbol.value.(SymbolProcedureValue); ok {
					for arg in value.orig_arg_types {
						// For now we just add params with default values, could add everything we more logic in the future
						if arg.default_value != nil {
							for name in arg.names {
								if ident, ok := name.derived.(^ast.Ident); ok {
									if symbol, ok := resolve_type_expression(ast_context, arg.default_value); ok {
										if score, ok := common.fuzzy_match(matcher, ident.name); ok == 1 {
											symbol.type_name = symbol.name
											symbol.type_pkg = symbol.pkg
											symbol.name = clean_ident(ident.name)
											symbol.type = .Field
											append(results, CompletionResult{score = score * 1.1, symbol = symbol})
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}

	global: for k, v in ast_context.globals {
		if position_context.global_lhs_stmt {
			break
		}

		//combined is sorted and should do binary search instead.
		for result in results {
			if result.symbol.name == k {
				continue global
			}
		}

		reset_ast_context(ast_context)

		ast_context.current_package = ast_context.document_package

		ident := new_type(ast.Ident, v.expr.pos, v.expr.end, context.temp_allocator)
		ident.name = k

		if symbol, ok := resolve_type_identifier(ast_context, ident^); ok {
			if score, ok := common.fuzzy_match(matcher, ident.name); ok == 1 {
				symbol.type_name = symbol.name
				symbol.type_pkg = symbol.pkg
				symbol.name = clean_ident(ident.name)
				append(results, CompletionResult{score = score * 1.1, symbol = symbol})
			}
		}
	}

	#reverse for local in ast_context.locals {
		for k, v in local {
			if position_context.global_lhs_stmt {
				break
			}

			local_offset := get_local_offset(ast_context, position_context.position, k)

			if local_offset == -1 {
				continue
			}

			reset_ast_context(ast_context)

			ast_context.current_package = ast_context.document_package

			ident := new_type(ast.Ident, {offset = local_offset}, {offset = local_offset}, context.temp_allocator)
			ident.name = k

			if symbol, ok := resolve_type_identifier(ast_context, ident^); ok {
				if score, ok := common.fuzzy_match(matcher, ident.name); ok == 1 {
					construct_ident_symbol_info(&symbol, clean_ident(ident.name), ast_context.document_package)
					append(results, CompletionResult{score = score * 1.7, symbol = symbol})
				}
			}
		}
	}

	for pkg in ast_context.imports {
		if position_context.global_lhs_stmt {
			break
		}

		symbol := Symbol {
			name  = pkg.base,
			type  = .Package,
			pkg   = pkg.name,
			value = SymbolPackageValue{},
		}
		try_build_package(symbol.pkg)
		if resolved, ok := resolve_symbol_return(ast_context, symbol); ok {
			symbol = resolved
		}

		if score, ok := common.fuzzy_match(matcher, symbol.name); ok == 1 {
			append(results, CompletionResult{score = score * 1.1, symbol = symbol})
		}
	}

	for keyword, docs in keywords_docs {
		item := CompletionItem {
			label         = keyword,
			kind          = .Keyword,
			documentation = docs,
		}

		if score, ok := common.fuzzy_match(matcher, keyword); ok == 1 {
			append(results, CompletionResult{score = score * 1.1, completion_item = item})
		}
	}

	if config.enable_snippets {
		for k, v in snippets {
			if score, ok := common.fuzzy_match(matcher, k); ok == 1 {
				symbol := Symbol {
					name = k,
				}
				append(results, CompletionResult{score = score * 1.1, snippet = v, symbol = symbol})
			}
		}
	}

	for _, label in ast_context.labels {
		symbol := make_symbol_label_from_ast(ast_context, label)
		append(results, CompletionResult{symbol = symbol})
	}

	return is_incomplete
}

get_package_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
	config: ^common.Config,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	is_incomplete := false

	without_quotes := position_context.import_stmt.fullpath

	// Strip the opening quote, if one exists.
	if len(without_quotes) > 0 && without_quotes[0] == '"' {
		without_quotes = without_quotes[1:]
	}

	// Strip the closing quote, if one exists.
	if len(without_quotes) > 0 && without_quotes[len(without_quotes) - 1] == '"' {
		without_quotes = without_quotes[:len(without_quotes) - 1]
	}

	absolute_path := without_quotes
	colon_index := strings.index(without_quotes, ":")

	if colon_index >= 0 {
		c := without_quotes[0:colon_index]

		if colon_index + 1 < len(without_quotes) {
			absolute_path, _ = filepath.join(
				elems = {
					config.collections[c],
					filepath.dir(without_quotes[colon_index + 1:]),
				},
				allocator = context.temp_allocator,
			)
		} else {
			absolute_path = config.collections[c]
		}
	} else {
		import_file_dir := filepath.dir(position_context.import_stmt.pos.file)
		import_dir := filepath.dir(without_quotes)
		absolute_path, _ = filepath.join(elems = {import_file_dir, import_dir}, allocator = context.temp_allocator)
	}

	if !strings.contains(position_context.import_stmt.fullpath, "/") &&
	   !strings.contains(position_context.import_stmt.fullpath, ":") {
		for key, _ in config.collections {
			item := CompletionItem {
				detail = "collection",
				label  = key,
				kind   = .Module,
			}

			append(results, CompletionResult{completion_item = item})
		}
	}

	for pkg in search_for_packages(absolute_path) {
		item := CompletionItem {
			detail = pkg,
			label  = filepath.base(pkg),
			kind   = .Folder,
		}

		if item.label[0] == '.' {
			continue
		}

		append(results, CompletionResult{completion_item = item})
	}

	return is_incomplete
}

clean_ident :: proc(ident: string) -> string {
	//Identifiers can be attached with $ for poly types, but we don't want to show those on completion.
	name, _ := strings.replace(ident, "$", "", 1, context.temp_allocator)
	return name
}

search_for_packages :: proc(fullpath: string) -> []string {
	packages := make([dynamic]string, context.temp_allocator)

	fh, err := os.open(fullpath)

	if err != nil {
		return {}
	}

	if files, err := os.read_dir(fh, 0, context.temp_allocator); err == nil {
		for file in files {
			if file.type == .Directory {
				append(&packages, file.fullpath)
			}
		}

	}

	return packages[:]
}

get_used_switch_name :: proc(node: ^ast.Expr) -> (string, bool) {
	#partial switch n in node.derived {
	case ^ast.Ident:
		return n.name, true
	case ^ast.Selector_Expr:
		return n.field.name, true
	case ^ast.Implicit_Selector_Expr:
		return n.field.name, true
	case ^ast.Pointer_Type:
		return get_used_switch_name(n.elem)
	}
	return "", false
}

//handles pointers / packages
get_qualified_union_case_name :: proc(
	symbol: ^Symbol,
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> string {
	sb := strings.builder_make(context.temp_allocator)
	pointer_prefix := repeat("^", symbol.pointers, ast_context.allocator)
	strings.write_string(&sb, pointer_prefix)
	if symbol.pkg != ast_context.document_package {
		strings.write_string(&sb, get_symbol_pkg_name(ast_context, symbol))
		strings.write_string(&sb, ".")
	}
	strings.write_string(&sb, symbol.name)
	#partial switch v in symbol.value {
	case SymbolUnionValue:
		write_poly_names(&sb, v.poly_names)
	case SymbolStructValue:
		write_poly_names(&sb, v.poly_names)
	}

	return strings.to_string(sb)
}

get_union_case_type_name :: proc(
	symbol: ^Symbol,
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	type_expr: ^ast.Expr,
) -> string {
	if .Anonymous in symbol.flags && type_expr != nil {
		return node_to_string(type_expr)
	}
	if symbol.name == "" {
		return get_signature(ast_context, symbol^)
	}
	return get_qualified_union_case_name(symbol, ast_context, position_context)
}

write_poly_names :: proc(sb: ^strings.Builder, poly_names: []string) {
	if len(poly_names) > 0 {
		strings.write_string(sb, "(")
		for name, i in poly_names {
			strings.write_string(sb, name)
			if i != len(poly_names) - 1 {
				strings.write_string(sb, ", ")
			}
		}
		strings.write_string(sb, ")")
	}
}


get_type_switch_completion :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	results: ^[dynamic]CompletionResult,
) -> bool {
	spall.trace(#procedure, ast_context.fullpath)

	is_incomplete := false

	used_unions := make(map[string]struct{}, 5, context.temp_allocator)

	if block, ok := position_context.switch_type_stmt.body.derived.(^ast.Block_Stmt); ok {
		for stmt in block.stmts {
			if case_clause, ok := stmt.derived.(^ast.Case_Clause); ok {
				for name in case_clause.list {
					if n, ok := get_used_switch_name(name); ok {
						used_unions[n] = {}
					} else {
						used_unions[node_to_string(&name.expr_base)] = {}
					}
				}
			}
		}
	}

	reset_ast_context(ast_context)

	if assign, ok := position_context.switch_type_stmt.tag.derived.(^ast.Assign_Stmt);
	   ok && assign.rhs != nil && len(assign.rhs) == 1 {
		if union_value, ok := unwrap_union(ast_context, assign.rhs[0]); ok {
			for type, i in union_value.types {
				if symbol, ok := resolve_type_expression(ast_context, union_value.types[i]); ok {
					name := symbol.name
					if .Anonymous in symbol.flags {
						name = node_to_string(union_value.types[i])
					} else if name == "" {
						name = get_signature(ast_context, symbol)
					}
					if name in used_unions {
						continue
					}

					item := CompletionItem {
						kind = .EnumMember,
					}
					item.label = get_union_case_type_name(
						&symbol,
						ast_context,
						position_context,
						union_value.types[i],
					)
					item.detail = item.label
					if position_context.implicit_selector_expr != nil {
						if remove_edit, ok := create_implicit_selector_remove_edit(position_context); ok {
							item.additionalTextEdits = remove_edit
						}
					}

					append(results, CompletionResult{completion_item = item})
				}
			}
		}
	}

	return is_incomplete
}

/*
	Returns the zero indexed line where a new import statement should be inserted.

	The ast positions are one indexed, while the lsp positions are zero indexed.
*/
get_import_insert_line :: proc(ast_context: ^AstContext) -> int {
	if len(ast_context.file.imports) > 0 {
		first_import_line := max(int)
		for import_decl in ast_context.file.imports {
			first_import_line = min(first_import_line, import_decl.pos.line)
		}

		//the zero indexed line of the first import
		return first_import_line - 1
	}
	//directly below the package declaration, the one indexed line number of the
	//package declaration is the zero indexed line number of the line below it
	return ast_context.file.pkg_decl.end.line
}

get_core_insert_package_if_non_existent :: proc(ast_context: ^AstContext, pkg: string) -> (TextEdit, bool) {
	for imp in ast_context.imports {
		if imp.base == pkg {
			return {}, false
		}
	}
	import_edit := get_import_edit(ast_context, "core", pkg)
	return import_edit, true
}

get_range_from_selection_start_to_dot :: proc(position_context: ^DocumentPositionContext) -> (common.Range, bool) {
	if position_context.selector != nil {
		range := common.get_token_range(position_context.selector, position_context.file.src)
		range.end.character += 1
		return range, true
	}

	return {}, false
}

Completion_Ranges :: struct {
	remove:  common.Range, //the selector and the operator that follows it
	replace: common.Range, //the text that was typed after the operator
}

get_selector_completion_ranges :: proc(position_context: ^DocumentPositionContext) -> (ranges: Completion_Ranges, ok: bool) {
	if position_context.selector == nil {
		return {}, false
	}

	src := transmute([]u8)position_context.file.src
	cursor := position_context.position

	if cursor < 0 || cursor > len(src) {
		return {}, false
	}

	selector_end := position_context.selector.end.offset

	// The cursor has to be behind the selector, otherwise the completion is
	// not for the selector.
	if cursor <= selector_end {
		return {}, false
	}

	//The text that was typed after the operator. It never reaches behind the
	//selector, in that case the completion is not for the selector.
	word_start, word_end := cursor, cursor

	for word_start > selector_end {
		r, width := utf8.decode_last_rune(src[:word_start])
		if width == 0 || (!tokenizer.is_letter(r) && !tokenizer.is_digit(r)) do break
		word_start -= width
	}

	for word_end < len(src) {
		r, width := utf8.decode_rune(src[word_end:])
		if width == 0 || (!tokenizer.is_letter(r) && !tokenizer.is_digit(r)) do break
		word_end += width
	}

	cursor_position := common.get_relative_token_position(cursor, src, 0)

	start_character := cursor_position.character -
		common.get_character_offset_u8_to_u16(cursor - word_start, src[word_start:cursor])
	end_character := cursor_position.character +
		common.get_character_offset_u8_to_u16(word_end - cursor, src[cursor:word_end])

	selector_range := common.get_token_range(position_context.selector, position_context.file.src)

	return Completion_Ranges {
		remove  = {start = selector_range.start, end = {line = cursor_position.line, character = start_character}},
		replace = {
			start = {line = cursor_position.line, character = start_character},
			end   = {line = cursor_position.line, character = end_character},
		},
	}, true
}

/*
	Returns the one based indexed line of the bottom most declaration, comment or import in the file.
*/
find_most_bottom_line_number :: proc(ast_context: ^AstContext) -> int {
	most_bottom_line := 0
	for decl in ast_context.file.decls {
		most_bottom_line = max(decl.end.line, most_bottom_line)
	}

	for comment_node in ast_context.file.comments {
		most_bottom_line = max(comment_node.end.line, most_bottom_line)
	}

	for import_node in ast_context.file.imports {
		most_bottom_line = max(import_node.end.line, most_bottom_line)
	}

	return most_bottom_line
}

/*
	Returns the text edit that adds an import statement.
*/
get_import_edit :: proc(ast_context: ^AstContext, collection, pkg: string) -> TextEdit {
	insert_line := get_import_insert_line(ast_context)
	return {
		range = {
			start = {line = insert_line, character = 0},
			end = {line = insert_line, character = 0},
		},
		newText = fmt.tprintf("import \"%v:%v\"\n", collection, pkg),
	}
}

/*
	Returns the text edit that adds an import statement at the bottom of the file.
*/
get_import_to_bottom_edit :: proc(ast_context: ^AstContext, collection, pkg: string) -> TextEdit {
	most_bottom_line := find_most_bottom_line_number(ast_context)
	most_bottom_line -= 1 //go to zero based indexing

	//the package declaration is always there, so this is always a line of the file
	insert_line := max(most_bottom_line, ast_context.file.pkg_decl.end.line - 1)

	insert_col := 0
	if col, ok := common.get_last_column(insert_line, transmute([]u8)ast_context.file.src); ok {
		insert_col = col
	}

	return {
		range = {
			start = {line = insert_line, character = insert_col},
			end = {line = insert_line, character = insert_col},
		},
		newText = fmt.tprintf("\nimport \"%v:%v\"", collection, pkg),
	}
}

append_non_imported_packages :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	items: ^[dynamic]CompletionItem,
	config: ^common.Config,
) {
	// Keep these as is for now with the completion items as they are a special case
	if !config.enable_auto_import {
		return
	}

	i := len(items)
	for collection, pkgs in build_cache.pkg_aliases {
		for pkg in pkgs {
			fullpath := path.join({config.collections[collection], pkg}, context.temp_allocator)
			found := false

			for doc_pkg in ast_context.imports {
				if fullpath == doc_pkg.name {
					found = true
				}
			}

			if !found {
				import_edit : TextEdit

				if config.enable_add_import_to_bottom {
					import_edit = get_import_to_bottom_edit(ast_context, collection, pkg)
				} else {
					import_edit = get_import_edit(ast_context, collection, pkg)
				}

				additionalTextEdits := make([]TextEdit, 1, context.temp_allocator)
				additionalTextEdits[0] = import_edit

				item := CompletionItem {
					label = pkg,
					kind = .Module,
					documentation = MarkupContent {
						kind = "markdown",
						value = fmt.tprintf("```odin\n%v\n```", import_edit.newText),
					},
					insertText = path.base(pkg),
					additionalTextEdits = additionalTextEdits,
					insertTextFormat = .PlainText,
					InsertTextMode = .adjustIndentation,
					sortText = fmt.tprintf("%05d", i),
				}

				append(items, item)
				i += 1
			}
		}
	}
}

append_enum_completion_items :: proc (
	enum_value:           SymbolEnumValue,
	ast_context:          ^AstContext,
	position_context:     ^DocumentPositionContext,
	results:              ^[dynamic]CompletionResult,
	unwrapped_super_enum: bool = false,
	dot_before_label:     bool = false,
) {
	for name, i in enum_value.names {
		if position_context.comp_lit != nil && field_exists_in_comp_lit(position_context.comp_lit, name) {
			continue
		}

		item := create_enum_completion_item(position_context, enum_value, i, unwrapped_super_enum, dot_before_label)
		append(results, CompletionResult{completion_item = item})
	}
}

create_enum_completion_item :: proc(
	position_context: ^DocumentPositionContext,
	value: SymbolEnumValue,
	index: int,
	unwrapped_super_enum: bool = false,
	dot_before_label: bool = false,
) -> CompletionItem {

	name := value.names[index]
	label := strings.concatenate({".", name}, context.temp_allocator) if dot_before_label else name
	doc := get_comment(value.docs[index], context.temp_allocator)
	comment := get_comment(value.comments[index], context.temp_allocator)
	documentation := build_markup_content(
		get_enum_field_signature(value, index, !unwrapped_super_enum),
		construct_docs(doc, comment),
	)

	item := CompletionItem {
		label         = label,
		kind          = .EnumMember,
		documentation = documentation,
	}

	if unwrapped_super_enum {
		add_implicit_selector_remove_edit(position_context, &item, name, value.names)
	}

	return item
}

append_magic_map_completion :: proc(
	position_context: ^DocumentPositionContext,
	symbol: Symbol,
	results: ^[dynamic]CompletionResult,
) {
	ranges, ok := get_selector_completion_ranges(position_context)

	if !ok {
		return
	}

	// allocator
	{
		item := CompletionItem {
			label  = "allocator",
			kind   = .Field,
			detail = fmt.tprintf("%v.%v: %v", "Raw_Map", "allocator", "runtime.Allocator"),
		}
		append(results, CompletionResult{completion_item = item})
	}

	remove_edit := TextEdit {
		range   = ranges.remove,
		newText = "",
	}

	additionalTextEdits := make([]TextEdit, 1, context.temp_allocator)
	additionalTextEdits[0] = remove_edit

	symbol_str := get_expression_string_from_position_context(position_context)
	deref_suffix := ""
	if symbol.pointers > 1 {
		deref_suffix = repeat("^", symbol.pointers - 1, context.temp_allocator)
	}
	dereferenced_symbol_str := fmt.tprint(symbol_str, deref_suffix, sep = "")

	//for
	{
		item := CompletionItem {
			label = "for",
			kind = .Snippet,
			detail = "for",
			additionalTextEdits = additionalTextEdits,
			textEdit = TextEdit {
				newText = fmt.tprintf("for ${{1:k}}, ${{2:v}} in %v {{\n\t$0 \n}}", dereferenced_symbol_str),
				range = ranges.replace,
			},
			insertTextFormat = .Snippet,
			InsertTextMode = .adjustIndentation,
		}

		append(results, CompletionResult{completion_item = item})
	}

	//len
	{
		text := fmt.tprintf("len(%v)", dereferenced_symbol_str)

		item := CompletionItem {
			label = "len",
			kind = .Function,
			detail = "len",
			textEdit = TextEdit{newText = text, range = ranges.replace},
			additionalTextEdits = additionalTextEdits,
		}

		append(results, CompletionResult{completion_item = item})
	}

	//cap
	{
		text := fmt.tprintf("cap(%v)", dereferenced_symbol_str)

		item := CompletionItem {
			label = "cap",
			kind = .Function,
			detail = "cap",
			textEdit = TextEdit{newText = text, range = ranges.replace},
			additionalTextEdits = additionalTextEdits,
		}

		append(results, CompletionResult{completion_item = item})
	}

	prefix := "&"
	suffix := ""
	if symbol.pointers > 0 {
		prefix = ""
		suffix = repeat("^", symbol.pointers - 1, context.temp_allocator)
	}
	ptr_symbol_str := fmt.tprint(prefix, symbol_str, suffix, sep = "")

	map_builtins_no_arg := []string{"clear", "shrink"}

	for name in map_builtins_no_arg {
		item := CompletionItem {
			label = name,
			kind = .Function,
			detail = name,
			textEdit = TextEdit {
				newText = fmt.tprintf("%s(%v)", name, ptr_symbol_str),
				range = ranges.replace,
			},
			additionalTextEdits = additionalTextEdits,
		}

		append(results, CompletionResult{completion_item = item})
	}

	map_builtins_with_args := []string{"delete_key", "reserve", "map_insert", "map_upsert", "map_entry"}

	for name in map_builtins_with_args {
		item := CompletionItem {
			label = name,
			kind = .Function,
			detail = name,
			additionalTextEdits = additionalTextEdits,
			textEdit = TextEdit {
				newText = fmt.tprintf("%s(%v, $0)", name, ptr_symbol_str),
				range = ranges.replace,
			},
			insertTextFormat = .Snippet,
			InsertTextMode = .adjustIndentation,
		}

		append(results, CompletionResult{completion_item = item})
	}
}

get_expression_string_from_position_context :: proc(position_context: ^DocumentPositionContext) -> string {
	src := position_context.file.src
	if position_context.selector != nil {
		return src[position_context.selector.pos.offset:position_context.selector.end.offset]
	}

	if position_context.call != nil {
		if call_expr, ok := position_context.call.derived.(^ast.Call_Expr); ok {
			if position_in_node(call_expr.expr, position_context.position) {
				return src[position_context.call.pos.offset:position_context.call.end.offset]
			}
		}

	}

	if position_context.field != nil {
		return src[position_context.field.pos.offset:position_context.field.end.offset]
	}

	return ""
}

append_magic_array_like_completion :: proc(
	position_context: ^DocumentPositionContext,
	symbol: Symbol,
	results: ^[dynamic]CompletionResult,
) {
	// Can't iterate over an soa pointer
	// eg foos: #soa^#soa[]struct{}
	if .SoaPointer in symbol.flags {
		return
	}

	ranges, ok := get_selector_completion_ranges(position_context)

	if !ok {
		return
	}

	remove_edit := TextEdit {
		range   = ranges.remove,
		newText = "",
	}

	additionalTextEdits := make([]TextEdit, 1, context.temp_allocator)
	additionalTextEdits[0] = remove_edit

	symbol_str := get_expression_string_from_position_context(position_context)
	deref_suffix := ""
	if symbol.pointers > 1 {
		deref_suffix = repeat("^", symbol.pointers - 1, context.temp_allocator)
	}
	dereferenced_symbol_str := fmt.tprint(symbol_str, deref_suffix, sep = "")

	//len
	{
		text := fmt.tprintf("len(%v)", dereferenced_symbol_str)

		item := CompletionItem {
			label = "len",
			kind = .Function,
			detail = "len",
			textEdit = TextEdit{newText = text, range = ranges.replace},
			additionalTextEdits = additionalTextEdits,
		}

		append(results, CompletionResult{completion_item = item})
	}

	//for
	{
		item := CompletionItem {
			label = "for",
			kind = .Snippet,
			detail = "for",
			additionalTextEdits = additionalTextEdits,
			textEdit = TextEdit {
				newText = fmt.tprintf("for i in %v {{\n\t$0 \n}}", dereferenced_symbol_str),
				range = ranges.replace,
			},
			insertTextFormat = .Snippet,
			InsertTextMode = .adjustIndentation,
		}

		append(results, CompletionResult{completion_item = item})
	}

	// This proc is shared between slices and dynamic arrays.
	if _, ok := symbol.value.(SymbolDynamicArrayValue); !ok {
		return
	}

	//cap
	{
		text := fmt.tprintf("cap(%v)", dereferenced_symbol_str)

		item := CompletionItem {
			label = "cap",
			kind = .Function,
			detail = "cap",
			textEdit = TextEdit{newText = text, range = ranges.replace},
			additionalTextEdits = additionalTextEdits,
		}

		append(results, CompletionResult{completion_item = item})
	}

	// allocator
	{
		item := CompletionItem {
			label  = "allocator",
			kind   = .Field,
			detail = fmt.tprintf("%v.%v: %v", "Raw_Dynamic_Array", "allocator", "runtime.Allocator"),
		}
		append(results, CompletionResult{completion_item = item})
	}

	prefix := "&"
	suffix := ""
	if symbol.pointers > 0 {
		prefix = ""
		suffix = repeat("^", symbol.pointers - 1, context.temp_allocator)
	}
	ptr_symbol_str := fmt.tprint(prefix, symbol_str, suffix, sep = "")

	dynamic_array_builtins_no_arg := []string{"pop", "pop_safe", "pop_front", "pop_front_safe", "clear"}

	for name in dynamic_array_builtins_no_arg {
		item := CompletionItem {
			label = name,
			kind = .Function,
			detail = name,
			textEdit = TextEdit {
				newText = fmt.tprintf("%s(%v)", name, ptr_symbol_str),
				range = ranges.replace,
			},
			additionalTextEdits = additionalTextEdits,
		}

		append(results, CompletionResult{completion_item = item})
	}

	dynamic_array_builtins := []string {
		"append",
		"unordered_remove",
		"ordered_remove",
		"remove_range",
		"resize",
		"reserve",
		"shrink",
		"inject_at",
		"assign_at",
		"non_zero_append",
		"non_zero_reserve",
		"non_zero_resize",
	}

	for name in dynamic_array_builtins {
		item := CompletionItem {
			label = name,
			kind = .Function,
			detail = name,
			additionalTextEdits = additionalTextEdits,
			textEdit = TextEdit {
				newText = fmt.tprintf("%s(%v, $0)", name, ptr_symbol_str),
				range = ranges.replace,
			},
			insertTextFormat = .Snippet,
			InsertTextMode = .adjustIndentation,
		}

		append(results, CompletionResult{completion_item = item})
	}
}

append_magic_union_completion :: proc(
	position_context: ^DocumentPositionContext,
	receiver: string,
	items: ^[dynamic]CompletionResult,
) {
	ranges, ok := get_selector_completion_ranges(position_context)

	if !ok {
		return
	}

	remove_edit := TextEdit {
		range   = ranges.remove,
		newText = "",
	}

	additionalTextEdits := make([]TextEdit, 1, context.temp_allocator)
	additionalTextEdits[0] = remove_edit

	//switch
	{
		item := CompletionItem {
			label = "switch",
			kind = .Snippet,
			detail = "switch",
			additionalTextEdits = additionalTextEdits,
			textEdit = TextEdit {
				newText = fmt.tprintf("switch v in %v {{\n\t$0 \n}}", receiver),
				range = ranges.replace,
			},
			insertTextFormat = .Snippet,
			InsertTextMode = .adjustIndentation,
		}

		append(items, CompletionResult{completion_item = item})
	}
}

is_struct_field_hidden :: proc(name: string, selector: Symbol, ast_context: ^AstContext, config: ^common.Config) -> bool {
	if strings.starts_with(name, "_") {
		switch config.struct_fields_underscore_visibility {
			case .None: {}
			case .Private_Package: if ast_context.document_package != selector.pkg do return true
			case .Private_File: if ast_context.uri != selector.uri do return true
			
		}
	}

	return false
}

bitset_operators: map[string]struct{} = {
	"|"  = {},
	"&"  = {},
	"~"  = {},
	"<"  = {},
	">"  = {},
	"==" = {},
}

bitset_assignment_operators: map[string]struct{} = {
	"|=" = {},
	"&=" = {},
	"~=" = {},
	"<=" = {},
	">=" = {},
	"="  = {},
	"+=" = {},
}

is_bitset_binary_operator :: proc(op: string) -> bool {
	return op in bitset_operators
}

is_bitset_assignment_operator :: proc(op: string) -> bool {
	return op in bitset_assignment_operators
}

swizzle_color_map: map[u8]struct{} = {
	'r' = {},
	'g' = {},
	'b' = {},
	'a' = {},
}

swizzle_color_components: []string = {"r", "g", "b", "a"}

swizzle_coord_map: map[u8]struct{} = {
	'x' = {},
	'y' = {},
	'z' = {},
	'w' = {},
}

swizzle_coord_components: []string = {"x", "y", "z", "w"}
