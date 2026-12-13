package server

import "base:runtime"

import "core:log"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "src:common"
import "src:spall"

prepare_references :: proc(
	document: ^Document,
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	symbol: Symbol,
	resolve_flag: ResolveReferenceFlag,
	ok: bool,
) {
	spall.trace(#procedure, document.fullpath)

	pkg := ""

	if position_context.label != nil && position_in_node(position_context.label, position_context.position) {
		if symbol, ok := resolve_label(ast_context, position_context.label.name); ok {
			return symbol, .Identifier, true
		}
	}

	if position_context.enum_type != nil {
		found := false
		done_enum: for field in position_context.enum_type.fields {
			if ident, ok := field.derived.(^ast.Ident); ok {
				if position_in_node(ident, position_context.position) {
					symbol = Symbol {
						pkg   = ast_context.current_package,
						range = common.get_token_range(ident, ast_context.file.src),
					}
					found = true
					resolve_flag = .Field
					break done_enum
				}
			} else if value, ok := field.derived.(^ast.Field_Value); ok {
				if position_in_node(value.field, position_context.position) {
					symbol = Symbol {
						range = common.get_token_range(value.field, ast_context.file.src),
						pkg   = ast_context.current_package,
					}
					found = true
					resolve_flag = .Field
					break done_enum
				} else if position_in_node(value.value, position_context.position) {
					if ident, ok := value.value.derived.(^ast.Ident); ok {
						symbol, ok = resolve_location_identifier(ast_context, ident^)
						if !ok {
							return
						}

						found = true
						resolve_flag = .Identifier
						break done_enum
					}
				}
			}
		}
		if !found {
			return
		}
	} else if position_context.bitset_type != nil {
		if position_in_node(position_context.bitset_type.elem, position_context.position) {
			symbol, ok = resolve_location_type_expression(ast_context, position_context.bitset_type.elem)
			if !ok {
				return
			}
			resolve_flag = .Identifier
		}
		return
	} else if position_context.union_type != nil {
		found := false
		for variant in position_context.union_type.variants {
			if position_in_node(variant, position_context.position) {
				if ident, _, ok := unwrap_pointer_ident(variant); ok {
					symbol, ok = resolve_location_identifier(ast_context, ident)
					resolve_flag = .Identifier

					if !ok {
						return
					}

					found = true

					break
				} else {
					return
				}
			}
		}
		if !found {
			return
		}

	} else if position_context.field_value != nil &&
	   !is_expr_basic_lit(position_context.field_value.field) &&
	   position_in_node(position_context.field_value.field, position_context.position) {
		if position_context.comp_lit != nil {
			symbol, ok = resolve_location_comp_lit_field(ast_context, position_context)
			if !ok {
				return
			}
		} else if position_context.call != nil {
			symbol, ok = resolve_location_proc_param_name(ast_context, position_context)
			if !ok {
				return
			}
		}

		resolve_flag = .Field
	} else if position_context.selector_expr != nil {
		if position_in_node(position_context.selector, position_context.position) &&
		   position_context.identifier != nil {
			ident := position_context.identifier.derived.(^ast.Ident)

			symbol, ok = resolve_location_identifier(ast_context, ident^)

			if !ok {
				return
			}

			resolve_flag = .Identifier
		} else {
			symbol, ok = resolve_location_selector(ast_context, position_context.selector_expr)
			symbol.flags -= {.Local}

			resolve_flag = .Field
		}
	} else if position_context.implicit {
		resolve_flag = .Field

		symbol, ok = resolve_location_implicit_selector(
			ast_context,
			position_context,
			position_context.implicit_selector_expr,
		)
		symbol.flags -= {.Local}

		if !ok {
			return
		}
	} else {
		// The order of these is important as a lot of the above can be defined within a struct so we
		// need to make sure we resolve that last
		if position_context.bit_field_type != nil {
			for field in position_context.bit_field_type.fields {
				if position_in_node(field.name, position_context.position) {
					symbol = Symbol {
						range = common.get_token_range(field.name, ast_context.file.src),
						pkg   = ast_context.current_package,
						uri   = document.uri.uri,
					}
					return symbol, .Field, true
				}
				if position_in_node(field.type, position_context.position) {
					node := get_desired_expr(field.type, position_context.position)
					if symbol, ok = resolve_location_type_expression(ast_context, node); ok {
						return symbol, .Identifier, true
					}
				}
			}
		}

		if position_context.struct_type != nil {
			for field in position_context.struct_type.fields.list {
				for name in field.names {
					if position_in_node(name, position_context.position) {
						symbol = Symbol {
							range = common.get_token_range(name, ast_context.file.src),
							pkg   = ast_context.current_package,
							uri   = document.uri.uri,
						}
						return symbol, .Field, true
					}
				}
				if position_in_node(field.type, position_context.position) {
					node := get_desired_expr(field.type, position_context.position)
					if symbol, ok = resolve_location_type_expression(ast_context, node); ok {
						return symbol, .Identifier, true
					}
				}
			}
		}

		if position_context.identifier != nil {
			ident := position_context.identifier.derived.(^ast.Ident)
			symbol, ok = resolve_location_identifier(ast_context, ident^)

			resolve_flag = .Identifier

			if !ok {
				return
			}
		} else {
			return
		}
	}
	if symbol.uri == "" {
		symbol.uri = document.uri.uri
	}

	return symbol, resolve_flag, true
}

get_target_name :: proc(position_context: ^DocumentPositionContext, resolve_flag: ResolveReferenceFlag) -> string {
	if resolve_flag == .Field {
		if position_context.field != nil {
			if ident, ok := position_context.field.derived.(^ast.Ident); ok {
				return ident.name
			}
		}

		if position_context.implicit_selector_expr != nil {
			return position_context.implicit_selector_expr.field.name
		}
	}

	if position_context.identifier != nil {
		if ident, ok := position_context.identifier.derived.(^ast.Ident); ok {
			return ident.name
		}
	}

	return ""
}

// Where a top-level declaration's source starts, attributes included. A declaration runs up to the next one.
@(private = "file")
decl_region_start :: proc(decl: ^ast.Node) -> int {
	start := decl.pos.offset

	attributes: []^ast.Attribute
	#partial switch node in decl.derived {
	case ^ast.Value_Decl:
		attributes = node.attributes[:]
	case ^ast.Import_Decl:
		attributes = node.attributes[:]
	case ^ast.Foreign_Block_Decl:
		attributes = node.attributes[:]
	case ^ast.Foreign_Import_Decl:
		attributes = node.attributes[:]
	}

	for attribute in attributes {
		start = min(start, attribute.pos.offset)
	}
	return start
}

// Start of each top-level declaration's source region. ok is false when the starts are not in order.
references_decl_starts :: proc(file: ^ast.File) -> (starts: []int, ok: bool) {
	starts = make([]int, len(file.decls), context.temp_allocator)
	for decl, i in file.decls {
		starts[i] = decl_region_start(decl)
		if i > 0 && starts[i] < starts[i - 1] {
			return nil, false
		}
	}
	return starts, true
}

// Marks the top-level declarations that must be resolved for target_name, or only the one that
// contains local_offset when it is given. Returns nil when every declaration has to be resolved.
references_decls_needed :: proc(file: ^ast.File, target_name: string, local_offset: int) -> []bool {
	starts, ok := references_decl_starts(file)
	if !ok {
		return nil
	}
	decl_count := len(starts)
	needed := make([]bool, decl_count, context.temp_allocator)

	if local_offset >= 0 {
		decl_idx := -1
		for start, i in starts {
			if start > local_offset {
				break
			}
			decl_idx = i
		}
		if decl_idx >= 0 {
			needed[decl_idx] = true
			return needed
		}
	}

	if !target_name_is_word(target_name) {
		return nil
	}

	decl_idx := -1
	occurrence := text_word_next(file.src, target_name, 0)
	for occurrence >= 0 {
		for decl_idx + 1 < decl_count && starts[decl_idx + 1] <= occurrence {
			decl_idx += 1
		}
		if decl_idx >= 0 {
			needed[decl_idx] = true
		}
		occurrence = text_word_next(file.src, target_name, occurrence + 1)
	}
	return needed
}

// For each top-level declaration, the sorted unique word hashes of its source. Built once per parsed
// workspace document, so that repeated requests do not scan the source again. Nil when unusable.
references_decl_word_hashes :: proc(file: ^ast.File, allocator: runtime.Allocator) -> [][]u32 {
	starts, ok := references_decl_starts(file)
	if !ok {
		return nil
	}

	result := make([][]u32, len(starts), allocator)
	hashes := make([dynamic]u32, context.temp_allocator)
	for start, i in starts {
		end := len(file.src)
		if i + 1 < len(starts) {
			end = starts[i + 1]
		}

		clear(&hashes)
		text_word_hashes_append(file.src[start:end], &hashes)
		slice.sort(hashes[:])
		result[i] = sorted_unique_hashes_clone(hashes[:], allocator)
	}
	return result
}

// Which declarations of a parsed workspace document can mention target_name. Nil means all of them.
workspace_document_decls_needed :: proc(entry: ^Workspace_Document, target_name: string) -> []bool {
	if entry.decl_words == nil || !target_name_is_word(target_name) {
		return nil
	}

	hash := word_hash(target_name)
	needed := make([]bool, len(entry.decl_words), context.temp_allocator)
	for words, i in entry.decl_words {
		_, found := slice.binary_search(words, hash)
		needed[i] = found
	}
	return needed
}

// Declarations resolved by one task. A document is split into several tasks so that a large file
// does not keep one worker busy while the others wait.
REFERENCE_CHUNK_DECLS :: 8

Reference_Task :: struct {
	task:                Pool_Task,
	document:            ^Document,
	symbol:              Symbol,
	resolve_flag:        ResolveReferenceFlag,
	target_name:         string,
	include_declaration: bool,
	needed_decls:        []bool, // nil when every declaration is needed
	first_decl:          int,
	end_decl:            int,
	locations:           [dynamic]common.Location,
}

reference_task_run :: proc(task: ^Pool_Task) {
	reference := cast(^Reference_Task)task
	clear(&reference.locations)

	chunk_decls := make([]bool, len(reference.document.ast.decls), context.temp_allocator)
	for i in reference.first_decl ..< reference.end_decl {
		chunk_decls[i] = reference.needed_decls == nil || reference.needed_decls[i]
	}

	symbols_and_nodes := resolve_entire_file_for_references(
		reference.document,
		context.temp_allocator,
		reference.resolve_flag,
		reference.target_name,
		chunk_decls,
	)
	references_append_matches(
		&reference.locations,
		symbols_and_nodes,
		reference.symbol,
		reference.document.ast.src,
		reference.include_declaration,
	)
}

// Adds the tasks that resolve the declarations of document that may mention the target.
reference_tasks_add :: proc(
	tasks: ^[dynamic]^Reference_Task,
	document: ^Document,
	needed_decls: []bool,
	symbol: Symbol,
	resolve_flag: ResolveReferenceFlag,
	target_name: string,
	include_declaration: bool,
) {
	decl_count := len(document.ast.decls)
	first := 0
	chosen := 0
	for i in 0 ..< decl_count {
		if needed_decls != nil && !needed_decls[i] {
			continue
		}

		chosen += 1
		if chosen == REFERENCE_CHUNK_DECLS {
			reference_tasks_append(tasks, document, needed_decls, first, i + 1, symbol, resolve_flag, target_name, include_declaration)
			first = i + 1
			chosen = 0
		}
	}
	if chosen > 0 {
		reference_tasks_append(tasks, document, needed_decls, first, decl_count, symbol, resolve_flag, target_name, include_declaration)
	}
}

@(private = "file")
reference_tasks_append :: proc(
	tasks: ^[dynamic]^Reference_Task,
	document: ^Document,
	needed_decls: []bool,
	first_decl: int,
	end_decl: int,
	symbol: Symbol,
	resolve_flag: ResolveReferenceFlag,
	target_name: string,
	include_declaration: bool,
) {
	reference := new(Reference_Task, context.temp_allocator)
	reference.task.run = reference_task_run
	reference.document = document
	reference.symbol = symbol
	reference.resolve_flag = resolve_flag
	reference.target_name = target_name
	reference.include_declaration = include_declaration
	reference.needed_decls = needed_decls
	reference.first_decl = first_decl
	reference.end_decl = end_decl
	reference.locations = make([dynamic]common.Location, runtime.heap_allocator())
	append(tasks, reference)
}

resolve_references :: proc(
	document: ^Document,
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	current_file_only := false,
	include_declaration := true,
) -> (
	[]common.Location,
	bool,
) {
	spall.trace(#procedure, document.fullpath)

	locations := make([dynamic]common.Location, 0, ast_context.allocator)

	cursor_offset := position_context.position

	symbol, resolve_flag, ok := prepare_references(document, ast_context, position_context)
	if !ok {
		return {}, true
	}

	target_name := get_target_name(position_context, resolve_flag)

	local_offset := -1
	if .Local in symbol.flags {
		local_offset = cursor_offset
	}
	needed_decls := references_decls_needed(&document.ast, target_name, local_offset)
	symbols_and_nodes := resolve_entire_file_for_references(
		document,
		ast_context.allocator,
		resolve_flag,
		target_name,
		needed_decls,
	)
	references_append_matches(&locations, symbols_and_nodes, symbol, ast_context.file.src, include_declaration)

	if .Local in symbol.flags || current_file_only {
		return locations[:], true
	}

	reset_ast_context(ast_context)

	search := workspace_search_collect(document.fullpath)
	defer clear_index_cache()

	// Open documents and the cached files that may mention the target are resolved in one batch, in
	// parallel. The results are merged in the order they were found in.
	reference_tasks := make([dynamic]^Reference_Task, context.temp_allocator)
	for open_document in search.documents {
		if target_name_is_word(target_name) && !text_has_word(open_document.ast.src, target_name) {
			continue
		}
		if !references_document_in_pkg(open_document, symbol.pkg) {
			continue
		}
		needed_decls := references_decls_needed(&open_document.ast, target_name, -1)
		reference_tasks_add(&reference_tasks, open_document, needed_decls, symbol, resolve_flag, target_name, include_declaration)
	}

	candidates := make([dynamic]^Workspace_File, context.temp_allocator)
	for file in search.files {
		if workspace_file_may_reference(file, target_name, symbol.pkg) {
			append(&candidates, file)
		}
	}
	workspace_documents_prepare(candidates[:])

	for file in candidates {
		entry := file.document
		if entry == nil || !references_document_in_pkg(&entry.document, symbol.pkg) {
			continue
		}
		needed_decls := workspace_document_decls_needed(entry, target_name)
		reference_tasks_add(&reference_tasks, &entry.document, needed_decls, symbol, resolve_flag, target_name, include_declaration)
	}

	pool_tasks := make([dynamic]^Pool_Task, 0, len(reference_tasks), context.temp_allocator)
	for reference in reference_tasks {
		append(&pool_tasks, &reference.task)
	}
	pool_run_all(pool_tasks[:])

	for reference in reference_tasks {
		append_elems(&locations, ..reference.locations[:])
		delete(reference.locations)
	}

	return locations[:], true
}

references_append_matches :: proc(
	locations: ^[dynamic]common.Location,
	symbols_and_nodes: SymbolAndNodeMap,
	symbol: Symbol,
	src: string,
	include_declaration: bool,
) {
	for _, value in symbols_and_nodes {
		if value.symbol.range != symbol.range || !strings.equal_fold(value.symbol.uri, symbol.uri) {
			continue
		}

		node_uri := common.file_uri(value.node.pos.file)
		range := common.get_token_range(value.node^, src)

		if !include_declaration && value.symbol.range == range && strings.equal_fold(node_uri, symbol.uri) {
			// This is the declaration and so we skip it
			continue
		}

		//We don't have to have the `.` with, otherwise it renames the dot.
		if _, ok := value.node.derived.(^ast.Implicit_Selector_Expr); ok {
			range.start.character += 1
		}

		append(locations, common.Location{range = range, uri = node_uri})
	}
}

get_references :: proc(
	document: ^Document,
	position: common.Position,
	current_file_only := false,
	include_declaration := true,
) -> (
	[]common.Location,
	bool,
) {
	if common.config.enable_compiler_semantics {
		if locations, ok := semantics_references(document, position, current_file_only, include_declaration); ok {
			return locations, true
		}
	}

	ast_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
		context.temp_allocator,
	)

	position_context, ok := get_document_position_context(document, position, .Hover)
	if !ok {
		log.warn("Failed to get position context")
		return {}, false
	}

	ast_context.position_hint = position_context.hint
	ast_context.current_package = ast_context.document_package

	get_globals(document.ast, &ast_context)
	get_locals(&ast_context, &position_context)

	locations, ok2 := resolve_references(
		document,
		&ast_context,
		&position_context,
		current_file_only,
		include_declaration = include_declaration,
	)

	temp_locations := make([dynamic]common.Location, 0, context.temp_allocator)

	for location in locations {
		temp_location := common.Location {
			range = location.range,
			uri   = strings.clone(location.uri, context.temp_allocator),
		}
		append(&temp_locations, temp_location)
	}

	return temp_locations[:], ok2
}
