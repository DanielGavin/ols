package server

import "core:mem"
import "core:odin/ast"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:strings"

import "src:common"
import "src:spall"

SymbolCollection :: struct {
	allocator:                     mem.Allocator,
	config:                        ^common.Config,
	packages:                      map[string]SymbolPackage,
	unique_strings:                map[string]string, //store all our strings as unique strings and reference them to save memory.
	methods_need_alias_resolution: bool,
	pending_fake_methods:          map[Method]struct{},
}

ObjcFunction :: struct {
	physical_name: string,
	logical_name:  string,
	fullpath:      string,
}

ObjcStruct :: struct {
	functions:  [dynamic]ObjcFunction,
	pkg:        string,
	ranges:     [dynamic]common.Range,
	ivar:       ^ast.Expr,
	superclass: ^ast.Expr,
}

Method :: struct {
	pkg:  string,
	name: string,
}

SymbolPackage :: struct {
	symbols:            map[string]Symbol,
	objc_structs:       map[string]ObjcStruct, //mapping from struct name to function
	methods:            map[Method][dynamic]Symbol,
	imports:            [dynamic]string, //Used for references to figure whether the package is even able to reference the symbol
	proc_group_members: map[string]bool, // Tracks procedure names that are part of proc groups (used by fake methods)
	doc:                map[string]string, // Tracks package doc strings in the file, indexed by the file uri
	comment:            map[string]string, // Tracks package comments in the file, indexed by file uri
}

get_index_unique_string :: proc {
	get_index_unique_string_collection,
	get_index_unique_string_collection_raw,
}

get_index_unique_string_collection :: proc(collection: ^SymbolCollection, s: string) -> string {
	return get_index_unique_string_collection_raw(&collection.unique_strings, collection.allocator, s)
}

get_index_unique_string_collection_raw :: proc(
	unique_strings: ^map[string]string,
	allocator: mem.Allocator,
	s: string,
) -> string {
	if _, ok := unique_strings[s]; !ok {
		str := strings.clone(s, allocator)
		unique_strings[str] = str
	}

	return unique_strings[s]
}

make_symbol_collection :: proc(config: ^common.Config, allocator := context.allocator) -> SymbolCollection {
	return SymbolCollection {
		allocator = allocator,
		config = config,
		packages = make(map[string]SymbolPackage, 16, allocator),
		unique_strings = make(map[string]string, 16, allocator),
		pending_fake_methods = make(map[Method]struct{}, 16, allocator),
	}
}

delete_symbol_collection :: proc(collection: SymbolCollection) {
	spall.trace(#procedure)

	for pkg_name in collection.packages {
		pkg := collection.packages[pkg_name]
		delete_symbol_package(pkg, allocator=collection.allocator)
	}
	delete(collection.packages)

	for k, _ in collection.unique_strings {
		delete(k, collection.allocator)
	}
	delete(collection.unique_strings)
	delete(collection.pending_fake_methods)
}

delete_symbol_package :: proc (pkg: SymbolPackage, allocator := context.allocator) {
	spall.trace(#procedure)

	// Symbol keys are interned (owned by unique_strings), free only values here

	for _, symbol in pkg.symbols {
		free_symbol(symbol, allocator)
	}
	delete(pkg.symbols)

	for _, vec in pkg.methods {
		delete(vec)
	}
	delete(pkg.methods)

	for _, objc_struct in pkg.objc_structs {
		for fn in objc_struct.functions {
			delete(fn.fullpath, allocator)
		}
		delete(objc_struct.functions)
		delete(objc_struct.ranges)
		free_ast(objc_struct.ivar, allocator)
		free_ast(objc_struct.superclass, allocator)
	}
	delete(pkg.objc_structs)

	for _, v in pkg.doc {
		delete(v, allocator)
	}
	delete(pkg.doc)

	for _, v in pkg.comment {
		delete(v, allocator)
	}
	delete(pkg.comment)

	delete(pkg.imports)
	delete(pkg.proc_group_members)
}

collect_procedure_fields :: proc(
	collection: ^SymbolCollection,
	proc_type: ^ast.Proc_Type,
	arg_list: ^ast.Field_List,
	return_list: ^ast.Field_List,
	package_map: map[string]string,
	attributes: []^ast.Attribute,
	inlining: ast.Proc_Inlining,
	where_clauses: []^ast.Expr,
) -> SymbolProcedureValue {
	spall.trace(#procedure)

	returns := make([dynamic]^ast.Field, 0, collection.allocator)
	args := make([dynamic]^ast.Field, 0, collection.allocator)
	attrs := make([dynamic]^ast.Attribute, 0, collection.allocator)

	if return_list != nil {
		for ret in return_list.list {
			cloned := cast(^ast.Field)clone_type(ret, collection.allocator, &collection.unique_strings)
			replace_package_alias(cloned, package_map, collection)
			append(&returns, cloned)
		}
	}

	if arg_list != nil {
		for arg in arg_list.list {
			cloned := cast(^ast.Field)clone_type(arg, collection.allocator, &collection.unique_strings)
			replace_package_alias(cloned, package_map, collection)
			append(&args, cloned)
		}
	}

	for attr in attributes {
		cloned := cast(^ast.Attribute)clone_type(attr, collection.allocator, &collection.unique_strings)
		append(&attrs, cloned)
	}

	value := SymbolProcedureValue {
		return_types       = returns[:],
		orig_return_types  = returns[:],
		arg_types          = args[:],
		orig_arg_types     = args[:],
		generic            = is_procedure_generic(proc_type),
		diverging          = proc_type.diverging,
		calling_convention = clone_calling_convention(
			proc_type.calling_convention,
			collection.allocator,
			&collection.unique_strings,
		),
		tags               = proc_type.tags,
		attributes         = attrs[:],
		inlining           = inlining,
		where_clauses      = clone_array(where_clauses, collection.allocator, &collection.unique_strings),
	}

	return value
}

collect_struct_fields :: proc(
	collection: ^SymbolCollection,
	struct_type: ^ast.Struct_Type,
	package_map: map[string]string,
	file: ast.File,
) -> SymbolStructValue {
	spall.trace(#procedure)

	b := symbol_struct_value_builder_make(collection.allocator)

	for field in struct_type.fields.list {
		for n in field.names {
			if ident, ok := n.derived.(^ast.Ident); ok {
				append(&b.names, get_index_unique_string(collection, ident.name))
				append(&b.field_flags, field.flags)

				cloned := clone_type(field.type, collection.allocator, &collection.unique_strings)
				replace_package_alias(cloned, package_map, collection)
				append(&b.types, cloned)

				if .Using in field.flags {
					append(&b.unexpanded_usings, len(b.names) - 1)
					append(&b.usings, len(b.names) - 1)
				}

				append(&b.ranges, common.get_token_range(n, file.src))

				cloned_docs := clone_type(field.docs, collection.allocator, &collection.unique_strings)
				append(&b.docs, cloned_docs)
				cloned_comment := clone_type(field.comment, collection.allocator, &collection.unique_strings)
				append(&b.comments, cloned_comment)
				append(&b.from_usings, -1)
			}
		}
	}

	b.align = clone_expr(struct_type.align, collection.allocator, &collection.unique_strings)
	b.max_field_align = clone_expr(struct_type.max_field_align, collection.allocator, &collection.unique_strings)
	b.min_field_align = clone_expr(struct_type.min_field_align, collection.allocator, &collection.unique_strings)
	replace_package_alias(b.align, package_map, collection)
	replace_package_alias(b.max_field_align, package_map, collection)
	replace_package_alias(b.min_field_align, package_map, collection)
	if struct_type.is_all_or_none {
		b.tags |= {.Is_All_Or_None}
	}
	if struct_type.is_no_copy {
		b.tags |= {.Is_No_Copy}
	}
	if struct_type.is_packed {
		b.tags |= {.Is_Packed}
	}
	if struct_type.is_raw_union {
		b.tags |= {.Is_Raw_Union}
	}
	if struct_type.is_simple {
		b.tags |= {.Is_Simple}
	}

	b.poly = cast(^ast.Field_List)clone_type(struct_type.poly_params, collection.allocator, &collection.unique_strings)
	replace_package_alias(b.poly, package_map, collection)
	for clause in struct_type.where_clauses {
		append(&b.where_clauses, clone_expr(clause, collection.allocator, &collection.unique_strings))
	}
	value := to_symbol_struct_value(b)

	return value
}

collect_bit_field_fields :: proc(
	collection: ^SymbolCollection,
	bit_field_type: ^ast.Bit_Field_Type,
	package_map: map[string]string,
	file: ast.File,
) -> SymbolBitFieldValue {
	spall.trace(#procedure)

	names := make([dynamic]string, 0, len(bit_field_type.fields), collection.allocator)
	types := make([dynamic]^ast.Expr, 0, len(bit_field_type.fields), collection.allocator)
	ranges := make([dynamic]common.Range, 0, len(bit_field_type.fields), collection.allocator)
	docs := make([dynamic]^ast.Comment_Group, 0, collection.allocator)
	comments := make([dynamic]^ast.Comment_Group, 0, collection.allocator)
	bit_sizes := make([dynamic]^ast.Expr, 0, collection.allocator)

	for field, i in bit_field_type.fields {
		if ident, ok := field.name.derived.(^ast.Ident); ok {
			append(&names, get_index_unique_string(collection, ident.name))

			cloned := clone_type(field.type, collection.allocator, &collection.unique_strings)
			replace_package_alias(cloned, package_map, collection)
			append(&types, cloned)

			append(&ranges, common.get_token_range(ident, file.src))
			append(&docs, clone_comment_group(field.docs, collection.allocator, &collection.unique_strings))
			append(&comments, clone_comment_group(field.comments, collection.allocator, &collection.unique_strings))
			bit_size := clone_type(field.bit_size, collection.allocator, &collection.unique_strings)
			replace_package_alias(bit_size, package_map, collection)
			append(&bit_sizes, bit_size)
		}
	}

	backing_type := clone_type(bit_field_type.backing_type, collection.allocator, &collection.unique_strings)
	replace_package_alias(backing_type, package_map, collection)

	value := SymbolBitFieldValue {
		backing_type = backing_type,
		names        = names[:],
		types        = types[:],
		ranges       = ranges[:],
		docs         = docs[:],
		comments     = comments[:],
		bit_sizes    = bit_sizes[:],
	}

	return value
}

collect_enum_fields :: proc(
	collection: ^SymbolCollection,
	enum_type: ast.Enum_Type,
	package_map: map[string]string,
	file: ast.File,
	uri: string,
) -> SymbolEnumValue {
	spall.trace(#procedure)

	names := make([dynamic]string, 0, collection.allocator)
	ranges := make([dynamic]common.Range, 0, collection.allocator)
	values := make([dynamic]^ast.Expr, 0, collection.allocator)

	for n in enum_type.fields {
		name, range, value := get_enum_field_name_range_value(n, file.src)
		append(&names, strings.clone(name, collection.allocator))
		append(&ranges, range)
		cloned_value := clone_type(value, collection.allocator, &collection.unique_strings)
		replace_package_alias(cloned_value, package_map, collection)
		append(&values, cloned_value)
	}

	base_type := clone_type(enum_type.base_type, collection.allocator, &collection.unique_strings)
	replace_package_alias(base_type, package_map, collection)

	temp_docs, temp_comments := get_field_docs_and_comments(file, enum_type.fields, context.temp_allocator)
	docs := clone_dynamic_array(temp_docs, collection.allocator, &collection.unique_strings)
	comments := clone_dynamic_array(temp_comments, collection.allocator, &collection.unique_strings)

	value := SymbolEnumValue {
		names     = names[:],
		ranges    = ranges[:],
		uri       = uri,
		values    = values[:],
		base_type = base_type,
		comments  = comments[:],
		docs      = docs[:],
	}

	return value
}

collect_union_fields :: proc(
	collection: ^SymbolCollection,
	union_type: ast.Union_Type,
	package_map: map[string]string,
	file: ast.File,
) -> SymbolUnionValue {
	spall.trace(#procedure)

	types := make([dynamic]^ast.Expr, 0, collection.allocator)

	for variant in union_type.variants {
		cloned := clone_type(variant, collection.allocator, &collection.unique_strings)
		replace_package_alias(cloned, package_map, collection)
		append(&types, cloned)
	}

	temp_docs, temp_comments := get_field_docs_and_comments(file, union_type.variants, context.temp_allocator)
	docs := clone_dynamic_array(temp_docs, collection.allocator, &collection.unique_strings)
	comments := clone_dynamic_array(temp_comments, collection.allocator, &collection.unique_strings)

	value := SymbolUnionValue {
		types         = types[:],
		poly          = cast(^ast.Field_List)clone_type(union_type.poly_params, collection.allocator, &collection.unique_strings),
		comments      = comments[:],
		docs          = docs[:],
		kind          = union_type.kind,
		align         = clone_type(union_type.align, collection.allocator, &collection.unique_strings),
		where_clauses = clone_array(union_type.where_clauses, collection.allocator, &collection.unique_strings),
	}
	replace_package_alias(value.align, package_map, collection)
	replace_package_alias(value.poly, package_map, collection)

	return value
}

collect_bitset_field :: proc(
	collection: ^SymbolCollection,
	bitset_type: ast.Bit_Set_Type,
	package_map: map[string]string,
) -> SymbolBitSetValue {
	spall.trace(#procedure)

	expr := clone_type(bitset_type.elem, collection.allocator, &collection.unique_strings)
	underlying := clone_type(bitset_type.underlying, collection.allocator, &collection.unique_strings)
	replace_package_alias(expr, package_map, collection)
	replace_package_alias(underlying, package_map, collection)

	return SymbolBitSetValue{expr = expr, underlying = underlying}
}

collect_slice :: proc(
	collection: ^SymbolCollection,
	array: ast.Array_Type,
	package_map: map[string]string,
) -> SymbolSliceValue {
	spall.trace(#procedure)

	elem := clone_type(array.elem, collection.allocator, &collection.unique_strings)

	replace_package_alias(elem, package_map, collection)

	return SymbolSliceValue{expr = elem}
}

collect_array :: proc(
	collection: ^SymbolCollection,
	array: ast.Array_Type,
	package_map: map[string]string,
) -> SymbolFixedArrayValue {
	spall.trace(#procedure)

	elem := clone_type(array.elem, collection.allocator, &collection.unique_strings)
	len := clone_type(array.len, collection.allocator, &collection.unique_strings)

	replace_package_alias(elem, package_map, collection)
	replace_package_alias(len, package_map, collection)

	return SymbolFixedArrayValue{expr = elem, len = len}
}

collect_map :: proc(collection: ^SymbolCollection, m: ast.Map_Type, package_map: map[string]string) -> SymbolMapValue {
	spall.trace(#procedure)

	key := clone_type(m.key, collection.allocator, &collection.unique_strings)
	value := clone_type(m.value, collection.allocator, &collection.unique_strings)

	replace_package_alias(key, package_map, collection)
	replace_package_alias(value, package_map, collection)

	return SymbolMapValue{key = key, value = value}
}

collect_dynamic_array :: proc(
	collection: ^SymbolCollection,
	array: ast.Dynamic_Array_Type,
	package_map: map[string]string,
) -> SymbolDynamicArrayValue {
	spall.trace(#procedure)

	elem := clone_type(array.elem, collection.allocator, &collection.unique_strings)

	replace_package_alias(elem, package_map, collection)

	return SymbolDynamicArrayValue{expr = elem}
}

collect_fixed_cap_dynamic_array :: proc(
	collection: ^SymbolCollection,
	array: ast.Fixed_Capacity_Dynamic_Array_Type,
	package_map: map[string]string,
) -> SymbolDynamicArrayValue {
	spall.trace(#procedure)

	elem := clone_type(array.elem, collection.allocator, &collection.unique_strings)
	cap := clone_type(array.capacity, collection.allocator, &collection.unique_strings)

	replace_package_alias(elem, package_map, collection)
	replace_package_alias(cap, package_map, collection)

	return SymbolDynamicArrayValue{expr = elem, cap = cap}
}

collect_matrix :: proc(
	collection: ^SymbolCollection,
	mat: ast.Matrix_Type,
	package_map: map[string]string,
) -> SymbolMatrixValue {
	spall.trace(#procedure)

	elem := clone_type(mat.elem, collection.allocator, &collection.unique_strings)

	y := clone_type(mat.column_count, collection.allocator, &collection.unique_strings)

	x := clone_type(mat.row_count, collection.allocator, &collection.unique_strings)

	replace_package_alias(elem, package_map, collection)
	replace_package_alias(x, package_map, collection)
	replace_package_alias(y, package_map, collection)

	return SymbolMatrixValue{expr = elem, x = x, y = y}
}

collect_multi_pointer :: proc(
	collection: ^SymbolCollection,
	array: ast.Multi_Pointer_Type,
	package_map: map[string]string,
) -> SymbolMultiPointerValue {
	spall.trace(#procedure)

	elem := clone_type(array.elem, collection.allocator, &collection.unique_strings)

	replace_package_alias(elem, package_map, collection)

	return SymbolMultiPointerValue{expr = elem}
}


collect_generic :: proc(
	collection: ^SymbolCollection,
	expr: ^ast.Expr,
	package_map: map[string]string,
	uri: string,
) -> SymbolGenericValue {
	spall.trace(#procedure)

	//Bit hacky right now, but it's hopefully a temporary solution.
	//In the c package code it uses a documentation package(builtin).
	if selector, ok := expr.derived.(^ast.Selector_Expr); ok {
		if ident, ok := selector.expr.derived.(^ast.Ident); ok {
			if ident.name == "builtin" && strings.contains(uri, "/core/c/c.odin") {
				cloned := clone_type(selector.field, collection.allocator, &collection.unique_strings)
				replace_package_alias(cloned, package_map, collection)
				value := SymbolGenericValue {
					expr = cloned,
				}
				return value
			}
		}
	}

	cloned := clone_type(expr, collection.allocator, &collection.unique_strings)
	replace_package_alias(cloned, package_map, collection)

	value := SymbolGenericValue {
		expr = cloned,
	}

	return value
}

add_comp_lit_fields :: proc(
	collection: ^SymbolCollection,
	generic: ^SymbolGenericValue,
	comp_lit_type: ^ast.Comp_Lit,
	package_map: map[string]string,
	file: ast.File,
) {
	spall.trace(#procedure)

	names := make([dynamic]string, 0, len(comp_lit_type.elems), collection.allocator)
	ranges := make([dynamic]common.Range, 0, len(comp_lit_type.elems), collection.allocator)
	for elem in comp_lit_type.elems {
		if field_value, ok := elem.derived.(^ast.Field_Value); ok {
			if ident, ok := field_value.field.derived.(^ast.Ident); ok {
				name := get_index_unique_string(collection, ident.name)
				append(&names, name)
				append(&ranges, common.get_token_range(field_value, file.src))
			}
		}
	}
	generic.field_names = names[:]
	generic.ranges = ranges[:]
}

/*
	Records the names of procedures that are part of a proc group.
	This is used by the fake methods feature to hide individual procs
	when the proc group should be shown instead.
*/
record_proc_group_members :: proc(collection: ^SymbolCollection, group: ^ast.Proc_Group, pkg_name: string) {
	spall.trace(#procedure)

	pkg := get_or_create_package(collection, pkg_name)

	for arg in group.args {
		// Qualified members belong to another package: their standalone proc is still
		// visible in that package, so only hide local members.
		if ident, ok := arg.derived.(^ast.Ident); ok {
			pkg.proc_group_members[get_index_unique_string(collection, ident.name)] = true
		}
	}
}

@(private = "file")
get_or_create_package :: proc(collection: ^SymbolCollection, pkg_name: string) -> ^SymbolPackage {
	pkg := &collection.packages[pkg_name]
	if pkg == nil || pkg.symbols == nil {
		collection.packages[pkg_name] = {}
		pkg = &collection.packages[pkg_name]
		pkg.symbols = make(map[string]Symbol, 100, collection.allocator)
		pkg.methods = make(map[Method][dynamic]Symbol, 100, collection.allocator)
		pkg.objc_structs = make(map[string]ObjcStruct, 5, collection.allocator)
		pkg.proc_group_members = make(map[string]bool, 10, collection.allocator)
		pkg.doc = make(map[string]string, collection.allocator)
		pkg.comment = make(map[string]string, collection.allocator)
	}
	return pkg
}

@(private = "file")
add_pending_fake_method :: proc(collection: ^SymbolCollection, pkg, name: string) {
	key := Method {
		pkg  = get_index_unique_string(collection, pkg),
		name = get_index_unique_string(collection, name),
	}
	collection.pending_fake_methods[key] = {}
}

/*
	Collects a fake method from an alias if references a proc.
*/
collect_alias_method :: proc(
	collection: ^SymbolCollection,
	symbol: Symbol,
	visited: ^map[^Symbol]struct {},
) -> (complete: bool) {
	return collect_alias_method_internal(collection, symbol, symbol, visited)
}

@(private = "file")
collect_alias_method_internal :: proc(
	collection: ^SymbolCollection,
	symbol: Symbol,
	origin: Symbol,
	visited: ^map[^Symbol]struct {},
) -> (
	complete: bool,
) {
	pkg_map, pkg_ok := collection.packages[symbol.pkg]
	if !pkg_ok {
		add_pending_fake_method(collection, origin.pkg, origin.name)
		return false
	}

	value, is_generic := symbol.value.(SymbolGenericValue)
	if !is_generic || value.expr == nil {
		return true
	}

	resolved: ^Symbol
	lookup_failed := false
	#partial switch v in value.expr.derived {
	case ^ast.Ident:
		if _, ok := pkg_map.symbols[v.name]; ok {
			resolved = &pkg_map.symbols[v.name]
		} else {
			lookup_failed = true
		}
	case ^ast.Selector_Expr:
		if v.expr == nil || v.field == nil {
			return true
		}
		pkg_ident, pkg_ident_ok := v.expr.derived.(^ast.Ident)
		field_ident, field_ident_ok := v.field.derived.(^ast.Ident)
		if !pkg_ident_ok || !field_ident_ok {
			return true
		}
		if alias_pkg, ok := collection.packages[pkg_ident.name]; ok {
			if _, found := alias_pkg.symbols[field_ident.name]; found {
				resolved = &alias_pkg.symbols[field_ident.name]
			} else {
				lookup_failed = true
			}
		} else {
			lookup_failed = true
		}
	case:
		return true
	}

	if resolved == nil {
		if lookup_failed {
			add_pending_fake_method(collection, origin.pkg, origin.name)
			return false
		}
		return true
	}

	// symbols can point to each other in a cycle
	if resolved in visited do return true
	visited[resolved] = {}

	target := resolved^
	alias_symbol := target
	alias_symbol.name = origin.name
	alias_symbol.pkg  = origin.pkg

	#partial switch _ in target.value {
	case SymbolProcedureValue:
		collect_method(collection, alias_symbol, target.pkg)
		return true
	case SymbolProcedureGroupValue:
		return collect_proc_group_method(collection, alias_symbol)
	case SymbolGenericValue:
		return collect_alias_method_internal(collection, target, origin, visited)
	}

	return true
}

/*
	Collects a procedure as a fake method if it's not part of a proc group.
*/
collect_method :: proc(collection: ^SymbolCollection, symbol: Symbol, first_arg_pkg := "") {
	spall.trace(#procedure)

	pkg := &collection.packages[symbol.pkg]

	if symbol.name in pkg.proc_group_members {
		return
	}

	value, ok := symbol.value.(SymbolProcedureValue)
	if !ok {
		return
	}
	if len(value.arg_types) == 0 {
		return
	}

	arg_pkg := first_arg_pkg if first_arg_pkg != "" else symbol.pkg
	method, method_ok := get_method_from_first_arg(collection, value.arg_types[0].type, arg_pkg)
	if !method_ok {
		return
	}
	add_symbol_to_method(collection, pkg, method, symbol)
}

/*
	Collects a proc group as a fake method based on its member procedures' first arguments.
	The proc group is registered as a method for each distinct first-argument type
	across all its members.
*/
collect_proc_group_method :: proc(collection: ^SymbolCollection, symbol: Symbol) -> (complete: bool) {
	spall.trace(#procedure)

	pkg := &collection.packages[symbol.pkg]

	group_value, ok := symbol.value.(SymbolProcedureGroupValue)
	if !ok {
		return true
	}

	proc_group, is_proc_group := group_value.group.derived.(^ast.Proc_Group)
	if !is_proc_group || len(proc_group.args) == 0 {
		return true
	}

	// Track which method keys we've already registered to avoid duplicates
	registered_methods := make(map[Method]bool, len(proc_group.args), context.temp_allocator)

	complete = true
	// Register the proc group as a method for each distinct first-argument type
	for member_expr in proc_group.args {
		member_symbol, member_pkg, member_ok := get_proc_group_member_proc(
			collection,
			symbol.pkg,
			member_expr,
		)
		if !member_ok {
			complete = false
			continue
		}

		member_proc, is_proc := member_symbol.value.(SymbolProcedureValue)
		if !is_proc || len(member_proc.arg_types) == 0 {
			complete = false
			continue
		}

		method, method_ok := get_method_from_first_arg(collection, member_proc.arg_types[0].type, member_pkg)
		if !method_ok {
			continue
		}

		if method not_in registered_methods {
			registered_methods[method] = true
			add_symbol_to_method(collection, pkg, method, symbol)
		}
	}

	if !complete {
		add_pending_fake_method(collection, symbol.pkg, symbol.name)
	}

	return complete
}

@(private = "file")
get_proc_group_member_symbol :: proc(
	collection: ^SymbolCollection,
	pkg_name: string,
	expr: ^ast.Expr,
) -> (symbol: Symbol, ok: bool) {
	if expr == nil {
		return {}, false
	}

	#partial switch v in expr.derived {
	case ^ast.Ident:
		// Prefer the package recorded on the node: an aliased proc group keeps the
		// member expression from its original package.
		if v.pos.file != "" {
			file_pkg := get_package_from_filepath(v.pos.file)
			if pkg, pkg_ok := collection.packages[file_pkg]; pkg_ok {
				if symbol, found := pkg.symbols[v.name]; found {
					return symbol, true
				}
			}
		}
		if pkg, pkg_ok := collection.packages[pkg_name]; pkg_ok {
			if symbol, found := pkg.symbols[v.name]; found {
				return symbol, true
			}
		}
	case ^ast.Selector_Expr:
		if v.expr == nil || v.field == nil {
			return {}, false
		}
		base, is_ident := v.expr.derived.(^ast.Ident)
		if !is_ident {
			return {}, false
		}
		if pkg, pkg_ok := collection.packages[base.name]; pkg_ok {
			if symbol, found := pkg.symbols[v.field.name]; found {
				return symbol, true
			}
		}
	}

	return {}, false
}

@(private = "file")
get_proc_group_member_proc :: proc(
	collection: ^SymbolCollection,
	pkg_name: string,
	expr: ^ast.Expr,
) -> (
	symbol: Symbol,
	proc_pkg: string,
	ok: bool,
) {
	current_expr := expr
	current_pkg := pkg_name
	visited: [16]Method

	for depth in 0 ..< len(visited) {
		member, found := get_proc_group_member_symbol(collection, current_pkg, current_expr)
		if !found {
			return {}, "", false
		}

		#partial switch value in member.value {
		case SymbolProcedureValue:
			return member, member.pkg, true
		case SymbolGenericValue:
			if value.expr == nil {
				return {}, "", false
			}

			visit := Method{pkg = member.pkg, name = member.name}
			for i in 0 ..< depth {
				if visited[i] == visit {
					return {}, "", false
				}
			}
			visited[depth] = visit

			current_expr = value.expr
			current_pkg = member.pkg
		case:
			return {}, "", false
		}
	}

	return {}, "", false
}

@(private = "file")
unwrap_method_receiver_expr :: proc(expr: ^ast.Expr) -> ^ast.Expr {
	current := expr
	for current != nil {
		#partial switch v in current.derived {
		case ^ast.Pointer_Type:
			current = v.elem
		case ^ast.Paren_Expr:
			current = v.expr
		case ^ast.Helper_Type:
			current = v.type
		case ^ast.Poly_Type:
			current = v.specialization
		case ^ast.Call_Expr:
			current = v.expr
		case:
			return current
		}
	}
	return nil
}

@(private = "file")
resolve_method_key_from_name_internal :: proc(
	collection: ^SymbolCollection,
	pkg: string,
	name: string,
	visited: ^[32]Method,
	depth: int,
) -> (
	method: Method,
	ok: bool,
) {
	if is_builtin_type_name(name) {
		return Method {
			pkg  = "$builtin",
			name = get_index_unique_string(collection, name),
		}, true
	}

	pkg_map, pkg_ok := collection.packages[pkg]
	if !pkg_ok {
		return Method {
			pkg  = get_index_unique_string(collection, pkg),
			name = get_index_unique_string(collection, name),
		}, true
	}

	symbol, found := pkg_map.symbols[name]
	if !found {
		return Method {
			pkg  = get_index_unique_string(collection, pkg),
			name = get_index_unique_string(collection, name),
		}, true
	}

	if .Distinct not_in symbol.flags {
		if generic, is_generic := symbol.value.(SymbolGenericValue); is_generic && generic.expr != nil {
			visit := Method{pkg = symbol.pkg, name = symbol.name}
			seen := false
			for i in 0 ..< depth {
				if visited[i] == visit {
					seen = true
					break
				}
			}

			if !seen && depth < len(visited) {
				visited[depth] = visit
				if key, expr_ok := resolve_method_key_from_expr(collection, generic.expr, symbol.pkg, visited, depth + 1); expr_ok {
					return key, true
				}
			}
		}
	}

	return Method {
		pkg  = get_index_unique_string(collection, symbol.pkg),
		name = get_index_unique_string(collection, symbol.name),
	}, true
}

@(private = "file")
resolve_method_key_from_expr :: proc(
	collection: ^SymbolCollection,
	expr: ^ast.Expr,
	default_pkg: string,
	visited: ^[32]Method,
	depth: int,
) -> (
	method: Method,
	ok: bool,
) {
	unwrapped := unwrap_method_receiver_expr(expr)
	if unwrapped == nil {
		return {}, false
	}

	#partial switch v in unwrapped.derived {
	case ^ast.Selector_Expr:
		if v.expr == nil || v.field == nil {
			return {}, false
		}
		base, is_ident := v.expr.derived.(^ast.Ident)
		if !is_ident {
			return {}, false
		}
		return resolve_method_key_from_name_internal(collection, base.name, v.field.name, visited, depth)
	case ^ast.Ident:
		return resolve_method_key_from_name_internal(collection, default_pkg, v.name, visited, depth)
	case:
		return {}, false
	}
}

@(private = "file")
get_method_from_first_arg :: proc(
	collection: ^SymbolCollection,
	first_arg_type: ^ast.Expr,
	default_pkg: string,
) -> (
	method: Method,
	ok: bool,
) {
	visited: [32]Method
	return resolve_method_key_from_expr(collection, first_arg_type, default_pkg, &visited, 0)
}

// Resolves a receiver's (package, name) pair through type aliases so that aliases
// share the same fake-method set as their underlying type.
resolve_method_key_for_name :: proc(collection: ^SymbolCollection, pkg, name: string) -> Method {
	visited: [32]Method
	method, _ := resolve_method_key_from_name_internal(collection, pkg, name, &visited, 0)
	return method
}

// Moves fake methods recorded under a type alias key to the canonical key once
// all symbols in the collection are available (aliases may be defined in a file
// indexed after the procedure that uses them).
resolve_method_aliases :: proc(collection: ^SymbolCollection) {
	if !collection.methods_need_alias_resolution {
		return
	}
	collection.methods_need_alias_resolution = false

	// Retry proc aliases and proc groups whose target symbols were not indexed yet.
	pending_keys := make([dynamic]Method, 0, len(collection.pending_fake_methods), context.temp_allocator)
	for key in collection.pending_fake_methods {
		append(&pending_keys, key)
	}
	for key in pending_keys {
		pkg, pkg_ok := collection.packages[key.pkg]
		if !pkg_ok {
			continue
		}
		symbol, symbol_ok := pkg.symbols[key.name]
		if !symbol_ok {
			continue
		}

		complete := true
		#partial switch _ in symbol.value {
		case SymbolProcedureValue:
			collect_method(collection, symbol)
		case SymbolProcedureGroupValue:
			complete = collect_proc_group_method(collection, symbol)
		case SymbolGenericValue:
			visited := make(map[^Symbol]struct{}, context.temp_allocator)
			complete = collect_alias_method(collection, symbol, &visited)
		}

		if complete {
			delete_key(&collection.pending_fake_methods, key)
		}
	}

	Move :: struct {
		from:    Method,
		to:      Method,
		symbols: [dynamic]Symbol,
	}

	moves := make([dynamic]Move, context.temp_allocator)
	defer delete(moves)

	for _, &pkg in collection.packages {
		clear(&moves)

		for key, symbols in pkg.methods {
			if key.pkg == "$builtin" || key.pkg == "" {
				continue
			}

			visited: [32]Method
			canonical, ok := resolve_method_key_from_name_internal(collection, key.pkg, key.name, &visited, 0)
			if !ok || canonical == key {
				continue
			}

			append(&moves, Move{from = key, to = canonical, symbols = symbols})
		}

		for move in moves {
			target := &pkg.methods[move.to]
			if target == nil {
				pkg.methods[move.to] = make([dynamic]Symbol, collection.allocator)
				target = &pkg.methods[move.to]
			}
			append(target, ..move.symbols[:])
			delete_key(&pkg.methods, move.from)
			delete(move.symbols)
		}
	}
}

is_builtin_type_name :: proc(name: string) -> bool {
	for names in untyped_map {
		for builtin_name in names {
			if name == builtin_name {
				return true
			}
		}
	}
	// Also check some other builtin types not in untyped_map
	switch name {
	case "rawptr", "uintptr", "typeid", "any", "rune":
		return true
	}
	return false
}

@(private = "file")
add_symbol_to_method :: proc(collection: ^SymbolCollection, pkg: ^SymbolPackage, method: Method, symbol: Symbol) {
	symbols := &pkg.methods[method]
	if symbols == nil {
		pkg.methods[method] = make([dynamic]Symbol, collection.allocator)
		symbols = &pkg.methods[method]
	}
	for existing in symbols {
		if existing.name == symbol.name &&
		   existing.pkg == symbol.pkg &&
		   existing.uri == symbol.uri {
			return
		}
	}
	append(symbols, symbol)
}

get_or_create_objc_struct :: proc(
	collection: ^SymbolCollection,
	pkg: ^SymbolPackage,
	name, pkg_name: string,
) -> ^ObjcStruct {
	objc_struct := &pkg.objc_structs[name]
	if objc_struct == nil {
		pkg.objc_structs[name] = {}
		objc_struct = &pkg.objc_structs[name]
		objc_struct.functions = make([dynamic]ObjcFunction, 0, 10, collection.allocator)
		objc_struct.ranges = make([dynamic]common.Range, 0, 10, collection.allocator)
		objc_struct.pkg = pkg_name
	}
	return objc_struct
}

collect_objc :: proc(
	collection: ^SymbolCollection,
	attributes: []^ast.Attribute,
	symbol: Symbol,
	package_map: map[string]string,
) {
	spall.trace(#procedure)

	pkg := &collection.packages[symbol.pkg]

	_, is_proc := symbol.value.(SymbolProcedureValue)
	_, is_group := symbol.value.(SymbolProcedureGroupValue)
	if is_proc || is_group {
		objc_name, found_objc_name := get_attribute_objc_name(attributes, symbol.name)

		if objc_type := get_attribute_objc_type(attributes); objc_type != nil && found_objc_name {

			if struct_ident, ok := objc_type.derived.(^ast.Ident); ok {
				struct_name := get_index_unique_string_collection(collection, struct_ident.name)
				objc_struct := get_or_create_objc_struct(collection, pkg, struct_name, symbol.pkg)

				append(&objc_struct.ranges, symbol.range)

				append(
					&objc_struct.functions,
					ObjcFunction {
						logical_name = get_index_unique_string_collection(collection, objc_name),
						physical_name = symbol.name,
						// Cache the method's own file so inherited definitions do not use the receiver's file.
						fullpath = common.uri_to_path(symbol.uri, collection.allocator),
					},
				)
			}
		}
	} else if _, ok := symbol.value.(SymbolStructValue); ok {
		objc_struct := get_or_create_objc_struct(collection, pkg, symbol.name, symbol.pkg)

		// The index outlives this file's AST, so keep our own copies of these types.
		// Replace import aliases with package paths so other files can resolve them.
		if ivar := get_attribute_objc_ivar(attributes); ivar != nil {
			objc_struct.ivar = clone_type(ivar, collection.allocator, &collection.unique_strings)
			replace_package_alias(objc_struct.ivar, package_map, collection)
		}
		if superclass := get_attribute_objc_superclass(attributes); superclass != nil {
			objc_struct.superclass = clone_type(superclass, collection.allocator, &collection.unique_strings)
			replace_package_alias(objc_struct.superclass, package_map, collection)
		}
	}
}

collect_imports :: proc(collection: ^SymbolCollection, file: ast.File, directory: string) {
	spall.trace(#procedure)

	_pkg := get_index_unique_string(collection, directory)

	if _pkg, ok := collection.packages[_pkg]; ok {

	}

}

@(private = "file")
get_symbol_package_name :: proc(
	collection: ^SymbolCollection,
	directory: string,
	uri: string,
	treat_as_builtin := false,
) -> string {
	if treat_as_builtin || strings.contains(uri, "builtin.odin") {
		return "$builtin"
	}

	intrinsics_path, _ := filepath.join(
		elems = {common.config.collections["base"], "/intrinsics"},
		allocator = context.temp_allocator,
	)
	intrinsics_path, _ = filepath.replace_separators(intrinsics_path, '/', context.temp_allocator)
	if directory == intrinsics_path {
		return get_index_unique_string(collection, intrinsics_path)
	}

	return get_index_unique_string(collection, directory)
}

@(private = "file")
get_package_decl_doc_comment :: proc(file: ast.File, allocator := context.temp_allocator) -> (string, string) {
	if file.pkg_decl != nil {
		docs := get_comment(file.pkg_decl.docs, allocator = allocator)
		comment := get_comment(file.pkg_decl.comment, allocator = allocator)
		return docs, comment
	}
	return "", ""
}

collect_symbols :: proc(collection: ^SymbolCollection, file: ast.File, uri: string) -> common.Error {

	spall.trace(#procedure, file.fullpath)

	forward, _ := filepath.replace_separators(file.fullpath, '/', context.temp_allocator)
	directory := path.dir(forward, context.temp_allocator)
	package_map := get_package_mapping(file, collection.config, directory)
	exprs := collect_globals(file)

	file_pkg_name := get_symbol_package_name(collection, directory, uri)
	file_pkg := get_or_create_package(collection, file_pkg_name)
	doc, comment := get_package_decl_doc_comment(file, collection.allocator)

	uri_key := get_index_unique_string(collection, uri)

	delete(file_pkg.doc[uri_key], collection.allocator)
	file_pkg.doc[uri_key] = doc

	delete(file_pkg.comment[uri_key], collection.allocator)
	file_pkg.comment[uri_key] = comment

	for expr in exprs {
		symbol: Symbol

		token: ast.Node
		token_type: SymbolType

		name := expr.name

		col_expr := expr.expr

		if helper, ok := col_expr.derived.(^ast.Helper_Type); ok {
			if helper.type != nil {
				col_expr = helper.type
			}
		}
		is_distinct := false

		if dist, ok := col_expr.derived.(^ast.Distinct_Type); ok {
			if dist.type != nil {
				col_expr = dist.type
				is_distinct = true
			}
		}

		spall.trace(#procedure + " expr", name)

		// Compute pkg early so it's available inside the switch
		symbol.pkg = get_symbol_package_name(collection, directory, uri, expr.builtin)

		#partial switch v in col_expr.derived {
		case ^ast.Matrix_Type:
			token = v^
			token_type = .Type
			symbol.value = collect_matrix(collection, v^, package_map)
		case ^ast.Proc_Lit:
			token = v^
			token_type = .Function

			if v.type != nil {
				symbol.value = collect_procedure_fields(
					collection,
					v.type,
					v.type.params,
					v.type.results,
					package_map,
					expr.attributes,
					v.inlining,
					v.where_clauses,
				)
			}

			if _, is_objc := get_attribute_objc_name(expr.attributes, expr.name); is_objc {
				symbol.flags |= {.ObjC}
				if get_attribute_objc_is_class_method(expr.attributes) {
					symbol.flags |= {.ObjCIsClassMethod}
				}
			}
		case ^ast.Proc_Type:
			token = v^
			token_type = .Type_Function
			symbol.value = collect_procedure_fields(
				collection,
				cast(^ast.Proc_Type)col_expr,
				v.params,
				v.results,
				package_map,
				expr.attributes,
				.None,
				nil,
			)
		case ^ast.Proc_Group:
			token = v^
			token_type = .Function
			group := clone_type(col_expr, collection.allocator, &collection.unique_strings)
			replace_package_alias(group, package_map, collection)
			symbol.value = SymbolProcedureGroupValue{group = group}
			if _, is_objc := get_attribute_objc_name(expr.attributes, expr.name); is_objc {
				symbol.flags |= {.ObjC}
				if get_attribute_objc_is_class_method(expr.attributes) {
					symbol.flags |= {.ObjCIsClassMethod}
				}
			}
			// Record proc group members for fake methods feature
			if collection.config != nil && collection.config.enable_fake_method {
				record_proc_group_members(collection, v, symbol.pkg)
			}
		case ^ast.Struct_Type:
			token = v^
			token_type = .Struct
			symbol.value = collect_struct_fields(collection, v, package_map, file)
			symbol.signature = "struct"

			if _, is_objc := get_attribute_objc_class_name(expr.attributes); is_objc {
				symbol.flags |= {.ObjC}
				if get_attribute_objc_is_class_method(expr.attributes) {
					symbol.flags |= {.ObjCIsClassMethod}
				}
			}
		case ^ast.Enum_Type:
			token = v^
			token_type = .Enum
			symbol.value = collect_enum_fields(collection, v^, package_map, file, uri_key)
			symbol.signature = "enum"
		case ^ast.Union_Type:
			token = v^
			token_type = .Union
			symbol.value = collect_union_fields(collection, v^, package_map, file)
			symbol.signature = "union"
		case ^ast.Bit_Set_Type:
			token = v^
			token_type = .Enum
			symbol.value = collect_bitset_field(collection, v^, package_map)
			symbol.signature = "bitset"
		case ^ast.Bit_Field_Type:
			token = v^
			token_type = .Struct
			symbol.value = collect_bit_field_fields(collection, v, package_map, file)
			symbol.signature = "bit_field"
		case ^ast.Map_Type:
			token = v^
			token_type = .Type
			symbol.value = collect_map(collection, v^, package_map)
		case ^ast.Array_Type:
			token = v^
			token_type = .Type
			if v.len == nil {
				symbol.value = collect_slice(collection, v^, package_map)
			} else {
				symbol.value = collect_array(collection, v^, package_map)
			}
		case ^ast.Dynamic_Array_Type:
			token = v^
			token_type = .Type
			symbol.value = collect_dynamic_array(collection, v^, package_map)
		case ^ast.Fixed_Capacity_Dynamic_Array_Type:
			token = v^
			token_type = .Type
			symbol.value = collect_fixed_cap_dynamic_array(collection, v^, package_map)
		case ^ast.Multi_Pointer_Type:
			token = v^
			token_type = .Type
			symbol.value = collect_multi_pointer(collection, v^, package_map)
		case ^ast.Typeid_Type:
			if v.specialization == nil {
				continue
			}

			ident := new_type(ast.Ident, v.pos, v.end, context.temp_allocator)
			ident.name = "typeid"

			symbol.value = collect_generic(collection, ident, package_map, uri)
		case ^ast.Basic_Lit:
			token = v^
			symbol.value = collect_generic(collection, col_expr, package_map, uri)
			token_type = .Unresolved
		case ^ast.Ident:
			token = v^
			symbol.value = collect_generic(collection, col_expr, package_map, uri)

			if .Mutable in expr.flags {
				token_type = .Variable
			} else {
				token_type = .Unresolved
			}
		case ^ast.Comp_Lit:
			generic := collect_generic(collection, col_expr, package_map, uri)

			if .Mutable in expr.flags {
				token_type = .Variable
			} else {
				token_type = .Unresolved
			}

			token = expr.expr

			add_comp_lit_fields(collection, &generic, v, package_map, file)
			symbol.value = generic
		case:
			// default
			symbol.value = collect_generic(collection, col_expr, package_map, uri)

			if .Mutable in expr.flags {
				token_type = .Variable
			} else {
				token_type = .Unresolved
			}

			token = expr.expr
		}

		spall.trace(#procedure + " common")

		symbol.range = common.get_token_range(expr.name_expr, file.src)
		symbol.name = get_index_unique_string(collection, name)
		symbol.type = token_type
		symbol.doc = get_comment(expr.docs, collection.allocator)
		symbol.uri = get_index_unique_string(collection, uri)
		symbol.type_expr = clone_type(expr.type_expr, collection.allocator, &collection.unique_strings)
		symbol.value_expr = clone_type(expr.value_expr, collection.allocator, &collection.unique_strings)
		replace_package_alias(symbol.type_expr, package_map, collection)
		replace_package_alias(symbol.value_expr, package_map, collection)
		symbol.comment = get_comment(expr.comment, collection.allocator)

		// symbol.pkg was already set earlier before the switch

		if is_distinct {
			symbol.flags |= {.Distinct}
		}

		if expr.builtin {
			symbol.flags |= {.Builtin}
		}

		if expr.deprecated {
			symbol.flags |= {.Deprecated}
		}

		if expr.private == .File {
			symbol.flags |= {.PrivateFile}
		}

		if expr.private == .Package {
			symbol.flags |= {.PrivatePackage}
		}

		if .Variable in expr.flags {
			symbol.flags |= {.Variable}
		}

		if .Mutable in expr.flags {
			symbol.flags |= {.Mutable}
		}

		pkg := get_or_create_package(collection, symbol.pkg)

		if .ObjC in symbol.flags {
			collect_objc(collection, expr.attributes, symbol, package_map)
		}

		if v, ok := pkg.symbols[symbol.name]; !ok || v.name == "" {
			pkg.symbols[symbol.name] = symbol
		} else {
			free_symbol(symbol, collection.allocator)
		}
	}

	// Second pass: collect fake methods after all symbols and proc group members are recorded
	if collection.config != nil && collection.config.enable_fake_method {
		collect_fake_methods(collection, exprs, directory, uri)
		collection.methods_need_alias_resolution = true
	}

	collect_imports(collection, file, directory)


	return .None
}

/*
	Collects fake methods for all procedures and proc groups.
	This is done as a second pass after all symbols are collected,
	so that we know which procedures are part of proc groups.
*/
@(private = "file")
collect_fake_methods :: proc(collection: ^SymbolCollection, exprs: []GlobalExpr, directory: string, uri: string) {
	spall.trace(#procedure)

	for expr in exprs {
		// Determine the package name (same logic as in collect_symbols)
		pkg_name := get_symbol_package_name(collection, directory, uri, expr.builtin)

		pkg := (&collection.packages[pkg_name]) or_continue
		symbol := pkg.symbols[expr.name] or_continue

		#partial switch _ in symbol.value {
		case SymbolProcedureValue:
			collect_method(collection, symbol)
		case SymbolProcedureGroupValue:
			collect_proc_group_method(collection, symbol)
		case SymbolGenericValue:
			visited := make(map[^Symbol]struct {}, context.temp_allocator)
			collect_alias_method(collection, symbol, &visited)
		}
	}
}

Reference :: struct {
	identifiers: [dynamic]common.Location,
	selectors:   map[string][dynamic]common.Range,
}

/*
	Gets the map from import alias to absolute package directory
*/
get_package_mapping :: proc(file: ast.File, config: ^common.Config, directory: string) -> map[string]string {
	package_map := make(map[string]string, 0, context.temp_allocator)

	for imp, index in file.imports {
		//collection specified
		if len(imp.fullpath) < 2 {
			continue
		}

		if i := strings.index(imp.fullpath, ":"); i != -1 && i != len(imp.fullpath) - 1 {
			collection := imp.fullpath[1:i]
			p := imp.fullpath[i + 1:len(imp.fullpath) - 1]

			dir, ok := config.collections[collection]

			if !ok {
				continue
			}

			name: string

			full := path.join(elems = {dir, p}, allocator = context.temp_allocator)

			if imp.name.text != "" {
				name = imp.name.text
			} else {
				name = path.base(full, false, context.temp_allocator)
			}

			package_map[name] = full
		} else {
			name: string
			pkg_name := imp.fullpath[1:len(imp.fullpath) - 1]
			full := path.join(elems = {directory, pkg_name}, allocator = context.temp_allocator)
			full = path.clean(full, context.temp_allocator)

			if imp.name.text != "" {
				name = imp.name.text
			} else {
				name = path.base(full, false, context.temp_allocator)
			}
			// Check if the package already exists in the index and use that path
			// This handles the case where packages are indexed separately (e.g., in tests)
			test_path := path.join(elems = {"test", pkg_name}, allocator = context.temp_allocator)
			if _, exists := indexer.index.collection.packages[test_path]; exists {
				full = test_path
			}

			package_map[name] = full
		}
	}

	return package_map
}

/*
	We can't have the alias names for packages with selector expression since that is specific to every files import, instead just replace it with the absolute
	package name(absolute directory path)
*/

replace_package_alias :: proc {
	replace_package_alias_node,
	replace_package_alias_expr,
	replace_package_alias_array,
	replace_package_alias_dynamic_array,
}

replace_package_alias_array :: proc(array: $A/[]^$T, package_map: map[string]string, collection: ^SymbolCollection) {
	for elem, i in array {
		replace_package_alias(elem, package_map, collection)
	}
}

replace_package_alias_dynamic_array :: proc(
	array: $A/[dynamic]^$T,
	package_map: map[string]string,
	collection: ^SymbolCollection,
) {
	for elem, i in array {
		replace_package_alias(elem, package_map, collection)
	}
}

replace_package_alias_expr :: proc(node: ^ast.Expr, package_map: map[string]string, collection: ^SymbolCollection) {
	replace_package_alias_node(node, package_map, collection)
}

replace_package_alias_node :: proc(node: ^ast.Node, package_map: map[string]string, collection: ^SymbolCollection) {
	if node == nil {
		return
	}

	#partial switch n in node.derived {
	case ^ast.Bad_Expr:
	case ^ast.Ident:
		// Replace stand-alone identifiers that are package aliases
		if package_name, ok := package_map[n.name]; ok {
			n.name = get_index_unique_string(collection, package_name)
		} else if strings.contains(n.name, "/") {
			n.name = get_index_unique_string(collection, n.name)
		}
	case ^ast.Implicit:
	case ^ast.Undef:
	case ^ast.Basic_Lit:
	case ^ast.Basic_Directive:
	case ^ast.Ellipsis:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Tag_Expr:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Unary_Expr:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Binary_Expr:
		replace_package_alias(n.left, package_map, collection)
		replace_package_alias(n.right, package_map, collection)
	case ^ast.Paren_Expr:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Selector_Expr:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Selector_Call_Expr:
		replace_package_alias(n.expr, package_map, collection)
		replace_package_alias(n.call, package_map, collection)
	case ^ast.Type_Cast:
		replace_package_alias(n.type, package_map, collection)
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Auto_Cast:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Deref_Expr:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Index_Expr:
		replace_package_alias(n.expr, package_map, collection)
		replace_package_alias(n.index, package_map, collection)
	case ^ast.Matrix_Index_Expr:
		replace_package_alias(n.expr, package_map, collection)
		replace_package_alias(n.row_index, package_map, collection)
		replace_package_alias(n.column_index, package_map, collection)
	case ^ast.Type_Assertion:
		replace_package_alias(n.expr, package_map, collection)
		replace_package_alias(n.type, package_map, collection)
	case ^ast.Slice_Expr:
		replace_package_alias(n.expr, package_map, collection)
		replace_package_alias(n.low, package_map, collection)
		replace_package_alias(n.high, package_map, collection)
	case ^ast.Attribute:
		replace_package_alias(n.elems, package_map, collection)
	case ^ast.Distinct_Type:
		replace_package_alias(n.type, package_map, collection)
	case ^ast.Proc_Type:
		replace_package_alias(n.params, package_map, collection)
		replace_package_alias(n.results, package_map, collection)
	case ^ast.Pointer_Type:
		replace_package_alias(n.elem, package_map, collection)
	case ^ast.Array_Type:
		replace_package_alias(n.len, package_map, collection)
		replace_package_alias(n.elem, package_map, collection)
	case ^ast.Dynamic_Array_Type:
		replace_package_alias(n.elem, package_map, collection)
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		replace_package_alias(n.elem, package_map, collection)
		replace_package_alias(n.capacity, package_map, collection)
	case ^ast.Matrix_Type:
		replace_package_alias(n.elem, package_map, collection)
		replace_package_alias(n.row_count, package_map, collection)
		replace_package_alias(n.column_count, package_map, collection)
	case ^ast.Struct_Type:
		replace_package_alias(n.poly_params, package_map, collection)
		replace_package_alias(n.align, package_map, collection)
		replace_package_alias(n.fields, package_map, collection)
	case ^ast.Field:
		// NOTE: Field.names are declared names, not references,
		//       so should not be replaced with package paths.
		replace_package_alias(n.type, package_map, collection)
		replace_package_alias(n.default_value, package_map, collection)
	case ^ast.Field_List:
		replace_package_alias(n.list, package_map, collection)
	case ^ast.Field_Value:
		if n.field != nil {
			// Keep bare field names and named arguments as written.
			if _, is_ident := n.field.derived.(^ast.Ident); !is_ident {
				replace_package_alias(n.field, package_map, collection)
			}
		}
		replace_package_alias(n.value, package_map, collection)
	case ^ast.Union_Type:
		replace_package_alias(n.poly_params, package_map, collection)
		replace_package_alias(n.align, package_map, collection)
		replace_package_alias(n.variants, package_map, collection)
	case ^ast.Enum_Type:
		replace_package_alias(n.base_type, package_map, collection)
		replace_package_alias(n.fields, package_map, collection)
	case ^ast.Bit_Set_Type:
		replace_package_alias(n.elem, package_map, collection)
		replace_package_alias(n.underlying, package_map, collection)
	case ^ast.Map_Type:
		replace_package_alias(n.key, package_map, collection)
		replace_package_alias(n.value, package_map, collection)
	case ^ast.Call_Expr:
		replace_package_alias(n.expr, package_map, collection)
		replace_package_alias(n.args, package_map, collection)
	case ^ast.Typeid_Type:
		replace_package_alias(n.specialization, package_map, collection)
	case ^ast.Ternary_If_Expr:
		replace_package_alias(n.x, package_map, collection)
		replace_package_alias(n.cond, package_map, collection)
		replace_package_alias(n.y, package_map, collection)
	case ^ast.Ternary_When_Expr:
		replace_package_alias(n.x, package_map, collection)
		replace_package_alias(n.cond, package_map, collection)
		replace_package_alias(n.y, package_map, collection)
	case ^ast.Or_Else_Expr:
		replace_package_alias(n.x, package_map, collection)
		replace_package_alias(n.y, package_map, collection)
	case ^ast.Or_Return_Expr:
		replace_package_alias(n.expr, package_map, collection)
	case ^ast.Poly_Type:
		replace_package_alias(n.specialization, package_map, collection)
	case ^ast.Proc_Group:
		replace_package_alias(n.args, package_map, collection)
	case ^ast.Comp_Lit:
		replace_package_alias(n.type, package_map, collection)
		replace_package_alias(n.elems, package_map, collection)
	case ^ast.Helper_Type:
		replace_package_alias(n.type, package_map, collection)
	case ^ast.Proc_Lit:
		replace_package_alias(n.type, package_map, collection)
	case ^ast.Multi_Pointer_Type:
		replace_package_alias(n.elem, package_map, collection)
	case ^ast.Bit_Field_Type:
		replace_package_alias(n.backing_type, package_map, collection)
		replace_package_alias(n.fields, package_map, collection)
	case ^ast.Bit_Field_Field:
		replace_package_alias(n.type, package_map, collection)
		replace_package_alias(n.bit_size, package_map, collection)
	case:
	}
}
