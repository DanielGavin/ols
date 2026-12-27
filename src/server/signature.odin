package server

import "core:log"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:strings"

import "src:common"
import "src:spall"

SignatureInformationCapabilities :: struct {
	parameterInformation: ParameterInformationCapabilities,
}

SignatureHelpClientCapabilities :: struct {
	dynamicRegistration:  bool,
	signatureInformation: SignatureInformationCapabilities,
	contextSupport:       bool,
}

SignatureHelpOptions :: struct {
	triggerCharacters:   []string,
	retriggerCharacters: []string,
}

SignatureHelp :: struct {
	signatures:      []SignatureInformation,
	activeSignature: int,
	activeParameter: int,
}

SignatureInformation :: struct {
	label:         string,
	documentation: MarkupContent,
	parameters:    []ParameterInformation,
}

ParameterInformation :: struct {
	label: string,
}

split_all_field_arguments :: proc(symbol: ^Symbol, allocator := context.temp_allocator) {
	#partial switch &value in symbol.value {
	case SymbolProcedureValue:
		value.orig_arg_types = separate_fields(value.orig_arg_types, allocator)
	case SymbolStructValue:
		if value.poly != nil {
			poly := new_clone(value.poly^, allocator)
			poly.list = separate_fields(value.poly.list, allocator)
			value.poly = poly
		}
	case SymbolUnionValue:
		if value.poly != nil {
			poly := new_clone(value.poly^, allocator)
			poly.list = separate_fields(value.poly.list, allocator)
			value.poly = poly
		}
	}
}

separate_fields :: proc(list: []^ast.Field, allocator := context.allocator) -> []^ast.Field {
	fields := make([dynamic]^ast.Field, allocator)
	for arg, i in list {
		if arg == nil {
			continue
		}
		if len(arg.names) <= 1 {
			append(&fields, arg)
			continue
		}

		for name in arg.names {
			field: ^ast.Field = new_type(ast.Field, arg.pos, arg.end, allocator)
			field.names = make([]^ast.Expr, 1, allocator)
			field.names[0] = name
			field.type = arg.type
			append(&fields, field)
		}
	}
	return fields[:]
}

get_signature_information :: proc(
	document: ^Document,
	position: common.Position,
	config: ^common.Config,
	allocator := context.temp_allocator,
) -> (
	SignatureHelp,
	bool,
) {
	spall.trace(#procedure, document.fullpath)

	signature_help: SignatureHelp

	ast_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
	)

	position_context, ok := get_document_position_context(document, position, .SignatureHelp)
	if !ok {
		log.warn("Failed to get position context")
		return signature_help, true
	}
	ast_context.position_hint = position_context.hint

	//TODO(should probably not be an ast.Expr, but ast.Call_Expr)
	if position_context.call == nil && !config.enable_comp_lit_signature_help {
		return signature_help, true
	}

	get_globals(document.ast, &ast_context)
	get_locals(&ast_context, &position_context)

	signature_information := make([dynamic]SignatureInformation, allocator)

	if position_context.call != nil {
		signature_help.activeParameter = add_proc_signature(&ast_context, &position_context, &signature_information, allocator)
	}

	if config.enable_comp_lit_signature_help {
		if symbol, ok := resolve_comp_literal(&ast_context, &position_context); ok {
			if config.enable_comp_lit_signature_help_use_docs {
				build_documentation(&ast_context, &symbol, short_signature = true)
				signature := get_signature(symbol, allocator)
				build_documentation(&ast_context, &symbol, short_signature = false)
				append(
					&signature_information,
					SignatureInformation{label = signature, documentation = write_hover_content(&ast_context, symbol, allocator)},
				)
			} else {
				build_documentation(&ast_context, &symbol, short_signature = false)
				append(
					&signature_information,
					SignatureInformation{label = get_signature(symbol, allocator), documentation = write_markdown_doc(symbol, allocator)},
				)
			}
		}
	}

	signature_help.signatures = signature_information[:]

	return signature_help, true
}

@(private = "file")
get_signature :: proc(symbol: Symbol, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	write_symbol_name(&sb, symbol)
	strings.write_string(&sb, " :: ")
	strings.write_string(&sb, symbol.signature)
	return strings.to_string(sb)
}

@(private = "file")
add_proc_signature :: proc(
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	signature_information: ^[dynamic]SignatureInformation,
	allocator := context.temp_allocator,
) -> (
	active_parameter: int,
) {
	if position_context.arrow {
		active_parameter = 1
	}

	if call_expr, ok := position_context.call.derived.(^ast.Call_Expr); ok {
		prev_offset := call_expr.open.offset

		for arg, i in call_expr.args {
			bad_expr, is_bad_expr := arg.derived.(^ast.Bad_Expr)
			if !is_bad_expr && arg.pos.offset > position_context.position {
				break
			}

			if is_bad_expr {
				if prev_offset < position_context.position {
					text := ast_context.file.src[prev_offset:position_context.position]
					active_parameter += strings.count(text, ",")
					if i != 0 {
						// ensure we remove the trailing comma from the previous arg expr
						active_parameter -= 1
					}
				}
			}

			if position_in_node(arg, position_context.position) {
				break
			}

			if !is_bad_expr {
				prev_offset = arg.end.offset
				active_parameter += 1
			}
		}
	}

	call, ok := resolve_type_expression(ast_context, position_context.call)
	if !ok {
		return active_parameter
	}

	split_all_field_arguments(&call, allocator)

	if value, ok := call.value.(SymbolProcedureValue); ok {
		add_signature_info(call, value.orig_arg_types, &active_parameter, signature_information, allocator)
	} else if value, ok := call.value.(SymbolStructValue); ok && value.poly != nil && value.poly.list != nil {
		add_signature_info(call, value.poly.list, &active_parameter, signature_information, allocator)
	} else if value, ok := call.value.(SymbolUnionValue); ok && value.poly != nil && value.poly.list != nil {
		add_signature_info(call, value.poly.list, &active_parameter, signature_information, allocator)
	} else if value, ok := call.value.(SymbolAggregateValue); ok {
		//function overloaded procedures
		for symbol in value.symbols {
			symbol := symbol

			if value, ok := symbol.value.(SymbolProcedureValue); ok {
				add_signature_info(symbol, value.orig_arg_types, &active_parameter, signature_information, allocator)
			}
		}
	}
	return active_parameter
}

add_signature_info :: proc(
	call: Symbol,
	args: []^ast.Field,
	active_parameter: ^int,
	signature_information: ^[dynamic]SignatureInformation,
	allocator := context.temp_allocator,
) {
	parameters := make([]ParameterInformation, len(args), allocator)
	call := call

	for arg, i in args {
		if arg.type != nil {
			if _, is_ellipsis := arg.type.derived.(^ast.Ellipsis); is_ellipsis {
				active_parameter^ = min(i, active_parameter^)
			}
		}

		parameters[i].label = node_to_string(arg, allocator = allocator)
	}

	sb := strings.builder_make(allocator)
	#partial switch &value in call.value {
	case SymbolProcedureValue:
		write_procedure_symbol_signature(&sb, value, detailed_signature = false)
	case SymbolStructValue:
		strings.write_string(&sb, "struct")
		write_poly_list(&sb, value.poly, {})
	case SymbolUnionValue:
		strings.write_string(&sb, "union")
		write_poly_list(&sb, value.poly, {})
	}
	call.signature = strings.to_string(sb)

	info := SignatureInformation {
		label         = get_signature(call, allocator),
		documentation = write_markdown_doc(call, allocator),
		parameters    = parameters,
	}
	append(signature_information, info)
}

@(private = "file")
write_markdown_doc :: proc(symbol: Symbol, allocator := context.temp_allocator) -> MarkupContent {
	doc := construct_symbol_docs(symbol, allocator)
	return MarkupContent{kind = "markdown", value = doc}
}
