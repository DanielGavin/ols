package server

import "core:hash"
import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:slice"
import "core:strings"

import "src:common"
import "src:spall"

SymbolCollection :: struct {
	allocator:      mem.Allocator, // persistent: packages, interned strings, method lists
	config:         ^common.Config,
	packages:       map[string]SymbolPackage,
	unique_strings: map[string]string, //store all our strings as unique strings and reference them to save memory.
	files:          map[string]^IndexedFile, // keyed by the interned uri
	clone:          Clone_Context, // allocator is the arena of the file being collected
	file:           ^IndexedFile,
	intrinsics_dir: string,
}

// Everything one file put into the index, so re-indexing or removing it touches only those entries.
IndexedFile :: struct {
	arena:        virtual.Arena, // owns the clones and symbols of this file
	content_hash: u64,
	doc_pkg:      string, // package whose doc/comment maps hold this file's entries
	symbols:      [dynamic]IndexedSymbolKey,
	methods:      [dynamic]IndexedMethodKey,
}

IndexedSymbolKey :: struct {
	pkg:  string,
	name: string,
}

IndexedMethodKey :: struct {
	pkg:    string,
	method: Method,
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
	symbols:            map[string]^Symbol, // symbols live in their file's arena
	search_names:       [dynamic]string, // flat SoA view of symbols for fast fuzzy scanning
	search_masks:       [dynamic]u64,
	search_symbols:     [dynamic]^Symbol,
	search_dirty:       bool,
	objc_structs:       map[string]ObjcStruct, //mapping from struct name to function
	methods:            map[Method][dynamic]^Symbol, // entries point at symbols owned by their file's arena
	imports:            [dynamic]string, //Used for references to figure whether the package is even able to reference the symbol
	proc_group_members: map[string]bool, // Tracks procedure names that are part of proc groups (used by fake methods)
	doc:                map[string]string, // Tracks package doc strings in the file, indexed by the file uri
	comment:            map[string]string, // Tracks package comments in the file, indexed by file uri
}

// Virtual arenas return their pages when destroyed. Malloc'd parse blocks stayed resident, about 60 MB on the core library.
PARSE_ARENA_BLOCK_SIZE :: 1 * mem.Megabyte
INDEXED_FILE_ARENA_BLOCK_SIZE :: 64 * mem.Kilobyte

// Clone context for the persistent objc data, which is not owned by any file.
collection_persistent_clone :: proc(collection: ^SymbolCollection) -> Clone_Context {
	return Clone_Context{allocator = collection.allocator, persistent = collection.allocator, unique_strings = &collection.unique_strings}
}

get_index_unique_string :: proc(collection: ^SymbolCollection, s: string) -> string {
	if interned, ok := collection.unique_strings[s]; ok {
		return interned
	}

	interned := strings.clone(s, collection.allocator)
	collection.unique_strings[interned] = interned
	return interned
}

make_symbol_collection :: proc(config: ^common.Config, allocator := context.allocator) -> SymbolCollection {
	collection := SymbolCollection {
		allocator      = allocator,
		config         = config,
		packages       = make(map[string]SymbolPackage, allocator),
		unique_strings = make(map[string]string, allocator),
		files          = make(map[string]^IndexedFile, allocator),
	}
	return collection
}

delete_symbol_collection :: proc(collection: SymbolCollection) {
	spall.trace(#procedure)

	for pkg_name in collection.packages {
		pkg := collection.packages[pkg_name]
		delete_symbol_package(pkg, allocator = collection.allocator)
	}
	delete(collection.packages)

	for _, file in collection.files {
		virtual.arena_destroy(&file.arena)
		delete(file.symbols)
		delete(file.methods)
		free(file, collection.allocator)
	}
	delete(collection.files)

	for k, _ in collection.unique_strings {
		delete(k, collection.allocator)
	}
	delete(collection.unique_strings)
}

delete_symbol_package :: proc(pkg: SymbolPackage, allocator := context.allocator) {
	spall.trace(#procedure)

	delete(pkg.symbols)
	delete(pkg.search_names)
	delete(pkg.search_masks)
	delete(pkg.search_symbols)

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

// Removes everything one file contributed. Symbols are removed only from the entries that point at this file.
// Returns the package entry itself, so that writes through it reach the map.
package_get :: proc(collection: ^SymbolCollection, pkg_name: string) -> (^SymbolPackage, bool) {
	if _, found := collection.packages[pkg_name]; !found {
		return nil, false
	}
	return &collection.packages[pkg_name], true
}

// Bumped whenever a file enters or leaves the index, so cached resolutions notice that other files changed.
@(thread_local)
index_generation: int

indexed_file_remove :: proc(collection: ^SymbolCollection, uri: string) {
	file, found := collection.files[uri]
	if !found {
		return
	}
	index_generation += 1

	for key in file.symbols {
		pkg := package_get(collection, key.pkg) or_continue
		if symbol, ok := pkg.symbols[key.name]; ok && symbol.uri == uri {
			delete_key(&pkg.symbols, key.name)
			pkg.search_dirty = true
		}
	}

	for key in file.methods {
		pkg := package_get(collection, key.pkg) or_continue
		symbols, has_method := pkg.methods[key.method]
		if !has_method {
			continue
		}
		for i := len(symbols) - 1; i >= 0; i -= 1 {
			if symbols[i].uri == uri {
				unordered_remove(&symbols, i)
			}
		}
		pkg.methods[key.method] = symbols
	}

	if pkg, found := package_get(collection, file.doc_pkg); found {
		if doc, ok := pkg.doc[uri]; ok {
			delete(doc, collection.allocator)
			delete_key(&pkg.doc, uri)
		}
		if comment, ok := pkg.comment[uri]; ok {
			delete(comment, collection.allocator)
			delete_key(&pkg.comment, uri)
		}
	}

	virtual.arena_destroy(&file.arena)
	delete(file.symbols)
	delete(file.methods)
	free(file, collection.allocator)
	delete_key(&collection.files, uri)
}

indexed_file_begin :: proc(collection: ^SymbolCollection, uri: string) -> ^IndexedFile {
	if file, found := collection.files[uri]; found {
		return file
	}

	index_generation += 1
	file := new(IndexedFile, collection.allocator)
	_ = virtual.arena_init_growing(&file.arena, INDEXED_FILE_ARENA_BLOCK_SIZE)
	file.symbols = make([dynamic]IndexedSymbolKey, collection.allocator)
	file.methods = make([dynamic]IndexedMethodKey, collection.allocator)
	collection.files[uri] = file
	return file
}

indexed_file_set_hash :: proc(collection: ^SymbolCollection, uri: string, content_hash: u64) {
	if file, found := collection.files[uri]; found {
		file.content_hash = content_hash
	}
}

indexed_file_symbol_add :: proc(collection: ^SymbolCollection, uri: string, pkg: string, name: string) {
	if file, found := collection.files[uri]; found {
		append(&file.symbols, IndexedSymbolKey{pkg = pkg, name = name})
	}
}

indexed_file_method_add :: proc(collection: ^SymbolCollection, uri: string, pkg: string, method: Method) {
	if file, found := collection.files[uri]; found {
		append(&file.methods, IndexedMethodKey{pkg = pkg, method = method})
	}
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

	returns := make([dynamic]^ast.Field, 0, context.temp_allocator)
	args := make([dynamic]^ast.Field, 0, context.temp_allocator)
	attrs := make([dynamic]^ast.Attribute, 0, context.temp_allocator)

	if return_list != nil {
		for ret in return_list.list {
			cloned := cast(^ast.Field)clone_in(ret, &collection.clone)
			append(&returns, cloned)
		}
	}

	if arg_list != nil {
		for arg in arg_list.list {
			cloned := cast(^ast.Field)clone_in(arg, &collection.clone)
			append(&args, cloned)
		}
	}

	prev_no_alias := collection.clone.no_alias
	collection.clone.no_alias = true
	for attr in attributes {
		cloned := cast(^ast.Attribute)clone_in(attr, &collection.clone)
		append(&attrs, cloned)
	}
	cloned_where_clauses := clone_in(where_clauses, &collection.clone)
	collection.clone.no_alias = prev_no_alias

	return_types := clone_slice(returns[:], collection)
	arg_types := clone_slice(args[:], collection)

	value := SymbolProcedureValue {
		return_types       = return_types,
		orig_return_types  = return_types,
		arg_types          = arg_types,
		orig_arg_types     = arg_types,
		generic            = is_procedure_generic(proc_type),
		diverging          = proc_type.diverging,
		calling_convention = clone_calling_convention(proc_type.calling_convention, &collection.clone),
		tags               = proc_type.tags,
		attributes         = clone_slice(attrs[:], collection),
		inlining           = inlining,
		where_clauses      = cloned_where_clauses,
	}

	return value
}

// The comment groups belong to the parsed file, which is freed after collection, so each one is copied.
clone_comment_groups :: proc(groups: []^ast.Comment_Group, collection: ^SymbolCollection) -> []^ast.Comment_Group {
	has_any := false
	for group in groups {
		if group != nil {
			has_any = true
			break
		}
	}
	if !has_any {
		return nil
	}
	res := make([]^ast.Comment_Group, len(groups), collection.clone.allocator)
	for group, i in groups {
		res[i] = clone_in(group, &collection.clone)
	}
	return res
}

clone_non_nil_slice :: proc(source: []^$T, collection: ^SymbolCollection) -> []^T {
	has_any := false
	for item in source {
		if item != nil {
			has_any = true
			break
		}
	}
	if !has_any {
		return nil
	}
	return slice.clone(source, collection.clone.allocator)
}

// Copies a temp-allocated slice into the current file's arena, so the arena holds no growth slack.
clone_slice :: proc(source: []$T, collection: ^SymbolCollection) -> []T {
	if len(source) == 0 {
		return nil
	}
	return slice.clone(source, collection.clone.allocator)
}

collect_struct_fields :: proc(
	collection: ^SymbolCollection,
	struct_type: ^ast.Struct_Type,
	package_map: map[string]string,
	file: ast.File,
) -> SymbolStructValue {
	spall.trace(#procedure)

	b := symbol_struct_value_builder_make(context.temp_allocator)

	for field in struct_type.fields.list {
		for n in field.names {
			if ident, ok := n.derived.(^ast.Ident); ok {
				append(&b.names, get_index_unique_string(collection, ident.name))

				cloned := clone_in(field.type, &collection.clone)
				append(&b.types, cloned)

				if .Using in field.flags {
					append(&b.unexpanded_usings, len(b.names) - 1)
					append(&b.usings, len(b.names) - 1)
				}

				append(&b.ranges, common.get_token_range(n, file.src))

				append(&b.docs, clone_in(field.docs, &collection.clone))
				append(&b.comments, clone_in(field.comment, &collection.clone))
				append(&b.from_usings, -1)
			}
		}
	}

	b.align = clone_in(struct_type.align, &collection.clone)
	b.max_field_align = clone_in(struct_type.max_field_align, &collection.clone)
	b.min_field_align = clone_in(struct_type.min_field_align, &collection.clone)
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

	b.poly = cast(^ast.Field_List)clone_in(struct_type.poly_params, &collection.clone)
	prev_no_alias := collection.clone.no_alias
	collection.clone.no_alias = true
	for clause in struct_type.where_clauses {
		append(&b.where_clauses, clone_in(clause, &collection.clone))
	}
	collection.clone.no_alias = prev_no_alias

	value := to_symbol_struct_value(b)
	extra: ^SymbolStructExtra
	if value.extra != nil {
		extra = new(SymbolStructExtra, collection.clone.allocator)
		extra^ = SymbolStructExtra {
			unexpanded_usings = clone_slice(value.extra.unexpanded_usings, collection),
			where_clauses     = clone_slice(value.extra.where_clauses, collection),
			poly              = value.extra.poly,
			align             = value.extra.align,
			max_field_align   = value.extra.max_field_align,
			min_field_align   = value.extra.min_field_align,
		}
	}
	return SymbolStructValue {
		names       = clone_slice(value.names, collection),
		ranges      = clone_slice(value.ranges, collection),
		types       = clone_slice(value.types, collection),
		usings      = clone_slice(value.usings, collection),
		from_usings = clone_slice(value.from_usings, collection),
		docs        = clone_non_nil_slice(value.docs, collection),
		comments    = clone_non_nil_slice(value.comments, collection),
		extra       = extra,
		tags        = value.tags,
	}
}

collect_bit_field_fields :: proc(
	collection: ^SymbolCollection,
	bit_field_type: ^ast.Bit_Field_Type,
	package_map: map[string]string,
	file: ast.File,
) -> SymbolBitFieldValue {
	spall.trace(#procedure)

	field_count := len(bit_field_type.fields)
	names := make([dynamic]string, 0, field_count, context.temp_allocator)
	types := make([dynamic]^ast.Expr, 0, field_count, context.temp_allocator)
	ranges := make([dynamic]common.Range, 0, field_count, context.temp_allocator)
	docs := make([dynamic]^ast.Comment_Group, 0, field_count, context.temp_allocator)
	comments := make([dynamic]^ast.Comment_Group, 0, field_count, context.temp_allocator)
	bit_sizes := make([dynamic]^ast.Expr, 0, field_count, context.temp_allocator)

	for field in bit_field_type.fields {
		if ident, ok := field.name.derived.(^ast.Ident); ok {
			append(&names, get_index_unique_string(collection, ident.name))

			cloned := clone_in(field.type, &collection.clone)
			append(&types, cloned)

			append(&ranges, common.get_token_range(ident, file.src))
			append(&docs, clone_in(field.docs, &collection.clone))
			append(&comments, clone_in(field.comments, &collection.clone))
			bit_size := clone_in(field.bit_size, &collection.clone)
			append(&bit_sizes, bit_size)
		}
	}

	backing_type := clone_in(bit_field_type.backing_type, &collection.clone)

	value := SymbolBitFieldValue {
		backing_type = backing_type,
		names        = clone_slice(names[:], collection),
		types        = clone_slice(types[:], collection),
		ranges       = clone_slice(ranges[:], collection),
		docs         = clone_non_nil_slice(docs[:], collection),
		comments     = clone_non_nil_slice(comments[:], collection),
		bit_sizes    = clone_slice(bit_sizes[:], collection),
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

	field_count := len(enum_type.fields)
	names := make([dynamic]string, 0, field_count, context.temp_allocator)
	ranges := make([dynamic]common.Range, 0, field_count, context.temp_allocator)
	values := make([dynamic]^ast.Expr, 0, field_count, context.temp_allocator)

	for n in enum_type.fields {
		name, range, value := get_enum_field_name_range_value(n, file.src)
		append(&names, strings.clone(name, collection.clone.allocator))
		append(&ranges, range)
		cloned_value := clone_in(value, &collection.clone)
		append(&values, cloned_value)
	}

	base_type := clone_in(enum_type.base_type, &collection.clone)

	temp_docs, temp_comments := get_field_docs_and_comments(file, enum_type.fields, context.temp_allocator)

	value := SymbolEnumValue {
		names     = clone_slice(names[:], collection),
		ranges    = clone_slice(ranges[:], collection),
		uri       = uri,
		values    = clone_non_nil_slice(values[:], collection),
		base_type = base_type,
		comments  = clone_comment_groups(temp_comments[:], collection),
		docs      = clone_comment_groups(temp_docs[:], collection),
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

	types := make([dynamic]^ast.Expr, 0, len(union_type.variants), context.temp_allocator)

	for variant in union_type.variants {
		cloned := clone_in(variant, &collection.clone)
		append(&types, cloned)
	}

	temp_docs, temp_comments := get_field_docs_and_comments(file, union_type.variants, context.temp_allocator)

	prev_no_alias := collection.clone.no_alias
	collection.clone.no_alias = true
	cloned_where_clauses := clone_in(union_type.where_clauses, &collection.clone)
	collection.clone.no_alias = prev_no_alias

	value := SymbolUnionValue {
		types         = clone_slice(types[:], collection),
		poly          = cast(^ast.Field_List)clone_in(union_type.poly_params, &collection.clone),
		comments      = clone_comment_groups(temp_comments[:], collection),
		docs          = clone_comment_groups(temp_docs[:], collection),
		kind          = union_type.kind,
		align         = clone_in(union_type.align, &collection.clone),
		where_clauses = cloned_where_clauses,
	}

	return value
}

collect_bitset_field :: proc(
	collection: ^SymbolCollection,
	bitset_type: ast.Bit_Set_Type,
	package_map: map[string]string,
) -> SymbolBitSetValue {
	spall.trace(#procedure)

	expr := clone_in(bitset_type.elem, &collection.clone)
	underlying := clone_in(bitset_type.underlying, &collection.clone)

	return SymbolBitSetValue{expr = expr, underlying = underlying}
}

collect_slice :: proc(
	collection: ^SymbolCollection,
	array: ast.Array_Type,
	package_map: map[string]string,
) -> SymbolSliceValue {
	spall.trace(#procedure)

	elem := clone_in(array.elem, &collection.clone)

	return SymbolSliceValue{expr = elem}
}

collect_array :: proc(
	collection: ^SymbolCollection,
	array: ast.Array_Type,
	package_map: map[string]string,
) -> SymbolFixedArrayValue {
	spall.trace(#procedure)

	elem := clone_in(array.elem, &collection.clone)
	len := clone_in(array.len, &collection.clone)

	return SymbolFixedArrayValue{expr = elem, len = len}
}

collect_map :: proc(collection: ^SymbolCollection, m: ast.Map_Type, package_map: map[string]string) -> SymbolMapValue {
	spall.trace(#procedure)

	key := clone_in(m.key, &collection.clone)
	value := clone_in(m.value, &collection.clone)

	return SymbolMapValue{key = key, value = value}
}

collect_dynamic_array :: proc(
	collection: ^SymbolCollection,
	array: ast.Dynamic_Array_Type,
	package_map: map[string]string,
) -> SymbolDynamicArrayValue {
	spall.trace(#procedure)

	elem := clone_in(array.elem, &collection.clone)

	return SymbolDynamicArrayValue{expr = elem}
}

collect_fixed_cap_dynamic_array :: proc(
	collection: ^SymbolCollection,
	array: ast.Fixed_Capacity_Dynamic_Array_Type,
	package_map: map[string]string,
) -> SymbolDynamicArrayValue {
	spall.trace(#procedure)

	elem := clone_in(array.elem, &collection.clone)
	cap := clone_in(array.capacity, &collection.clone)

	return SymbolDynamicArrayValue{expr = elem, cap = cap}
}

collect_matrix :: proc(
	collection: ^SymbolCollection,
	mat: ast.Matrix_Type,
	package_map: map[string]string,
) -> SymbolMatrixValue {
	spall.trace(#procedure)

	elem := clone_in(mat.elem, &collection.clone)
	y := clone_in(mat.column_count, &collection.clone)
	x := clone_in(mat.row_count, &collection.clone)

	return SymbolMatrixValue{expr = elem, x = x, y = y}
}

collect_multi_pointer :: proc(
	collection: ^SymbolCollection,
	array: ast.Multi_Pointer_Type,
	package_map: map[string]string,
) -> SymbolMultiPointerValue {
	spall.trace(#procedure)

	elem := clone_in(array.elem, &collection.clone)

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
				cloned := clone_in(selector.field, &collection.clone)
				value := SymbolGenericValue {
					expr = cloned,
				}
				return value
			}
		}
	}

	cloned := clone_in(expr, &collection.clone)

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

	names := make([dynamic]string, 0, len(comp_lit_type.elems), context.temp_allocator)
	ranges := make([dynamic]common.Range, 0, len(comp_lit_type.elems), context.temp_allocator)
	for elem in comp_lit_type.elems {
		if field_value, ok := elem.derived.(^ast.Field_Value); ok {
			if ident, ok := field_value.field.derived.(^ast.Ident); ok {
				name := get_index_unique_string(collection, ident.name)
				append(&names, name)
				append(&ranges, common.get_token_range(field_value, file.src))
			}
		}
	}
	generic.field_names = clone_slice(names[:], collection)
	generic.ranges = clone_slice(ranges[:], collection)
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
		name := get_proc_group_member_name(arg) or_continue
		pkg.proc_group_members[get_index_unique_string(collection, name)] = true
	}
}

@(private = "file")
get_proc_group_member_name :: proc(expr: ^ast.Expr) -> (name: string, ok: bool) {
	#partial switch v in expr.derived {
	case ^ast.Ident:
		return v.name, true
	case ^ast.Selector_Expr:
		// For package.proc_name, we only care about the proc name
		if field, is_ident := v.field.derived.(^ast.Ident); is_ident {
			return field.name, true
		}
	}
	return "", false
}

get_or_create_package :: proc(collection: ^SymbolCollection, pkg_name: string) -> ^SymbolPackage {
	if _, found := collection.packages[pkg_name]; found {
		return &collection.packages[pkg_name]
	}

	collection.packages[pkg_name] = {}
	pkg := &collection.packages[pkg_name]
	pkg.symbols = make(map[string]^Symbol, collection.allocator)
	pkg.methods = make(map[Method][dynamic]^Symbol, collection.allocator)
	pkg.objc_structs = make(map[string]ObjcStruct, collection.allocator)
	pkg.proc_group_members = make(map[string]bool, collection.allocator)
	pkg.doc = make(map[string]string, collection.allocator)
	pkg.comment = make(map[string]string, collection.allocator)
	return pkg
}

/*
	Collects a fake method from an alias if references a proc.
*/
collect_alias_method :: proc(collection: ^SymbolCollection, symbol: ^Symbol, visited: ^map[^Symbol]struct {}) {

	pkg := &collection.packages[symbol.pkg]
	value := symbol.value.(SymbolGenericValue)

	resolved: ^Symbol
	#partial switch v in value.expr.derived {
	case ^ast.Ident:
		resolved = pkg.symbols[v.name] or_break
	case ^ast.Selector_Expr:
		pkg_ident := v.expr.derived.(^ast.Ident) or_break
		field_ident := v.field.derived.(^ast.Ident) or_break
		alias_pkg := (&collection.packages[pkg_ident.name]) or_break
		resolved = alias_pkg.symbols[field_ident.name] or_break
	}

	if resolved == nil do return

	// symbols can point to each other in a cycle
	if resolved in visited do return
	visited[resolved] = {}

	alias_symbol := resolved^
	alias_symbol.name = symbol.name
	alias_symbol.pkg  = symbol.pkg

	#partial switch _ in resolved.value {
	case SymbolProcedureValue:
		collect_method(collection, alias_symbol, nil)
	case SymbolProcedureGroupValue:
		collect_proc_group_method(collection, alias_symbol, nil)
	case SymbolGenericValue:
		collect_alias_method(collection, &alias_symbol, visited)
	}
}

// An alias is not stored in its package: its copy is made when it is listed as a method, in the arena
// of the file it is listed under, so the copy goes away with that file.
symbol_copy_in_file_arena :: proc(collection: ^SymbolCollection, symbol: Symbol) -> ^Symbol {
	file, found := collection.files[symbol.uri]
	if !found {
		return nil
	}
	copied := new(Symbol, virtual.arena_allocator(&file.arena))
	copied^ = symbol
	return copied
}

/*
	Collects a procedure as a fake method if it's not part of a proc group.
*/
collect_method :: proc(collection: ^SymbolCollection, symbol: Symbol, stored: ^Symbol) {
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

	method, method_ok := get_method_from_first_arg(collection, value.arg_types[0].type, symbol.pkg)
	if !method_ok {
		return
	}
	add_symbol_to_method(collection, pkg, method, symbol, stored)
}

/*
	Collects a proc group as a fake method based on its member procedures' first arguments.
	The proc group is registered as a method for each distinct first-argument type
	across all its members.
*/
collect_proc_group_method :: proc(collection: ^SymbolCollection, symbol: Symbol, stored: ^Symbol) {
	spall.trace(#procedure)

	pkg := &collection.packages[symbol.pkg]

	group_value, ok := symbol.value.(SymbolProcedureGroupValue)
	if !ok {
		return
	}

	proc_group, is_proc_group := group_value.group.derived.(^ast.Proc_Group)
	if !is_proc_group || len(proc_group.args) == 0 {
		return
	}

	// Track which method keys we've already registered to avoid duplicates
	registered_methods := make(map[Method]bool, len(proc_group.args), context.temp_allocator)

	// Register the proc group as a method for each distinct first-argument type
	for member_expr in proc_group.args {
		member_name, name_ok := get_proc_group_member_name(member_expr)
		if !name_ok {
			continue
		}

		member_symbol, found := pkg.symbols[member_name]
		if !found {
			continue
		}

		member_proc, is_proc := member_symbol.value.(SymbolProcedureValue)
		if !is_proc || len(member_proc.arg_types) == 0 {
			continue
		}

		method, method_ok := get_method_from_first_arg(collection, member_proc.arg_types[0].type, symbol.pkg)
		if !method_ok {
			continue
		}

		if method not_in registered_methods {
			registered_methods[method] = true
			add_symbol_to_method(collection, pkg, method, symbol, stored)
		}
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
	expr, _, unwrap_ok := unwrap_pointer_ident(first_arg_type)
	if !unwrap_ok {
		return {}, false
	}

	#partial switch v in expr.derived {
	case ^ast.Selector_Expr:
		ident, is_ident := v.expr.derived.(^ast.Ident)
		if !is_ident {
			return {}, false
		}
		method.pkg = get_index_unique_string(collection, ident.name)
		method.name = get_index_unique_string(collection, v.field.name)
	case ^ast.Ident:
		if is_builtin_type_name(v.name) {
			method.pkg = "$builtin"
		} else {
			method.pkg = default_pkg
		}
		method.name = get_index_unique_string(collection, v.name)
	case:
		return {}, false
	}

	return method, true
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
// `stored` is the symbol as the package keeps it, or nil for an alias that needs its own copy.
add_symbol_to_method :: proc(
	collection: ^SymbolCollection,
	pkg: ^SymbolPackage,
	method: Method,
	symbol: Symbol,
	stored: ^Symbol,
) {
	entry := stored
	if entry == nil {
		entry = symbol_copy_in_file_arena(collection, symbol)
		if entry == nil {
			return
		}
	}
	symbols := &pkg.methods[method]
	if symbols == nil {
		pkg.methods[method] = make([dynamic]^Symbol, collection.allocator)
		symbols = &pkg.methods[method]
	}
	append(symbols, entry)
	indexed_file_method_add(collection, entry.uri, entry.pkg, method)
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
				struct_name := get_index_unique_string(collection, struct_ident.name)
				objc_struct := get_or_create_objc_struct(collection, pkg, struct_name, symbol.pkg)

				append(&objc_struct.ranges, symbol.range)

				append(
					&objc_struct.functions,
					ObjcFunction {
						logical_name = get_index_unique_string(collection, objc_name),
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
		persistent := collection_persistent_clone(collection)
		if ivar := get_attribute_objc_ivar(attributes); ivar != nil {
			objc_struct.ivar = clone_in(ivar, &persistent)
			replace_package_alias(objc_struct.ivar, package_map, collection)
		}
		if superclass := get_attribute_objc_superclass(attributes); superclass != nil {
			objc_struct.superclass = clone_in(superclass, &persistent)
			replace_package_alias(objc_struct.superclass, package_map, collection)
		}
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

	if directory == collection.intrinsics_dir {
		return get_index_unique_string(collection, collection.intrinsics_dir)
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

// Hashes the content of a file so unchanged files can be skipped when they are indexed again.
file_content_hash :: proc(text: string) -> u64 {
	return hash.fnv64a(transmute([]u8)text)
}

// The value expression of a declaration is reused from the symbol value where possible, and omitted for
// type declarations whose full definition already lives in symbol.value.
collect_value_expr :: proc(
	collection: ^SymbolCollection,
	expr: GlobalExpr,
	col_expr: ^ast.Expr,
	value: SymbolValue,
	package_map: map[string]string,
) -> ^ast.Expr {
	if expr.value_expr == nil {
		return nil
	}

	// The signature already lives in arg_types and return_types, so a procedure keeps no copy of its literal.
	if _, is_procedure := value.(SymbolProcedureValue); is_procedure {
		return nil
	}

	// Plain type definitions already store their full structure in symbol.value, and neither hover nor
	// overload resolution needs a second AST copy.
	if expr.type_expr == nil && .Variable not_in expr.flags {
		#partial switch _ in value {
		case SymbolStructValue, SymbolEnumValue, SymbolUnionValue, SymbolBitSetValue, SymbolBitFieldValue, SymbolMapValue:
			return nil
		}
	}

	if expr.value_expr == col_expr {
		if built := value_expr_from_value(collection, col_expr, value); built != nil {
			return built
		}
	}

	cloned := clone_in(expr.value_expr, &collection.clone)
	return cloned
}

// Positions of nodes kept in the index must name the interned file path: the parsed file they
// came from is freed after collection.
index_pos :: proc(collection: ^SymbolCollection, pos: tokenizer.Pos) -> tokenizer.Pos {
	stamped := pos
	if collection.clone.file_path != "" {
		stamped.file = collection.clone.file_path
	}
	return stamped
}

value_expr_from_value :: proc(collection: ^SymbolCollection, col_expr: ^ast.Expr, value: SymbolValue) -> ^ast.Expr {
	alloc := collection.clone.allocator
	#partial switch v in value {
	case SymbolProcedureGroupValue:
		return v.group
	case SymbolStructValue:
		if struct_type, ok := col_expr.derived.(^ast.Struct_Type); ok {
			return cast(^ast.Expr)value_expr_struct(collection, struct_type, v)
		}
	case SymbolEnumValue:
		if enum_type, ok := col_expr.derived.(^ast.Enum_Type); ok {
			return cast(^ast.Expr)value_expr_enum(collection, enum_type, v)
		}
	case SymbolUnionValue:
		if union_type, ok := col_expr.derived.(^ast.Union_Type); ok {
			res := new_type(ast.Union_Type, index_pos(collection, union_type.pos), index_pos(collection, union_type.end), alloc)
			res.variants = v.types
			res.poly_params = v.poly
			res.align = v.align
			res.kind = v.kind
			res.where_clauses = v.where_clauses
			return cast(^ast.Expr)res
		}
	case SymbolBitSetValue:
		if bit_set_type, ok := col_expr.derived.(^ast.Bit_Set_Type); ok {
			res := new_type(ast.Bit_Set_Type, index_pos(collection, bit_set_type.pos), index_pos(collection, bit_set_type.end), alloc)
			res.elem = v.expr
			res.underlying = v.underlying
			return cast(^ast.Expr)res
		}
	case SymbolMapValue:
		if map_type, ok := col_expr.derived.(^ast.Map_Type); ok {
			res := new_type(ast.Map_Type, index_pos(collection, map_type.pos), index_pos(collection, map_type.end), alloc)
			res.key = v.key
			res.value = v.value
			return cast(^ast.Expr)res
		}
	case SymbolGenericValue:
		#partial switch _ in col_expr.derived {
		case ^ast.Selector_Expr, ^ast.Typeid_Type:
			return nil
		}
		return v.expr
	}
	return nil
}

value_expr_struct :: proc(collection: ^SymbolCollection, source: ^ast.Struct_Type, v: SymbolStructValue) -> ^ast.Struct_Type {
	alloc := collection.clone.allocator
	fields := make([dynamic]^ast.Field, 0, len(v.names), context.temp_allocator)
	for name, i in v.names {
		ident := new_type(ast.Ident, index_pos(collection, source.pos), index_pos(collection, source.end), alloc)
		ident.name = name

		field := new_type(ast.Field, index_pos(collection, source.pos), index_pos(collection, source.end), alloc)
		field.names = slice.clone([]^ast.Expr{cast(^ast.Expr)ident}, alloc)
		if i < len(v.types) {
			field.type = v.types[i]
		}
		if i < len(v.docs) {
			field.docs = v.docs[i]
		}
		if i < len(v.comments) {
			field.comment = v.comments[i]
		}
		if symbol_struct_value_has_using(v, i) {
			field.flags += {.Using}
		}
		append(&fields, field)
	}

	field_list := new_type(ast.Field_List, index_pos(collection, source.pos), index_pos(collection, source.end), alloc)
	field_list.list = slice.clone(fields[:], alloc)

	res := new_type(ast.Struct_Type, index_pos(collection, source.pos), index_pos(collection, source.end), alloc)
	res.fields = field_list
	res.poly_params = struct_poly(v)
	res.align = struct_align(v)
	res.min_field_align = struct_min_field_align(v)
	res.max_field_align = struct_max_field_align(v)
	res.where_clauses = struct_where_clauses(v)
	res.is_packed = .Is_Packed in v.tags
	res.is_raw_union = .Is_Raw_Union in v.tags
	res.is_no_copy = .Is_No_Copy in v.tags
	res.is_all_or_none = .Is_All_Or_None in v.tags
	res.is_simple = .Is_Simple in v.tags
	return res
}

value_expr_enum :: proc(collection: ^SymbolCollection, source: ^ast.Enum_Type, v: SymbolEnumValue) -> ^ast.Enum_Type {
	alloc := collection.clone.allocator
	members := make([dynamic]^ast.Expr, 0, len(v.names), context.temp_allocator)
	for name, i in v.names {
		ident := new_type(ast.Ident, index_pos(collection, source.pos), index_pos(collection, source.end), alloc)
		ident.name = name
		if i < len(v.values) && v.values[i] != nil {
			member := new_type(ast.Field_Value, index_pos(collection, source.pos), index_pos(collection, source.end), alloc)
			member.field = cast(^ast.Expr)ident
			member.value = v.values[i]
			append(&members, member)
		} else {
			append(&members, cast(^ast.Expr)ident)
		}
	}

	res := new_type(ast.Enum_Type, index_pos(collection, source.pos), index_pos(collection, source.end), alloc)
	res.base_type = v.base_type
	res.fields = slice.clone(members[:], alloc)
	return res
}

collect_symbols :: proc(collection: ^SymbolCollection, file: ast.File, uri: string) -> common.Error {

	spall.trace(#procedure, file.fullpath)

	forward, _ := filepath.replace_separators(file.fullpath, '/', context.temp_allocator)
	directory := path.dir(forward, context.temp_allocator)
	package_map := get_package_mapping(file, collection.config, directory)
	exprs := collect_globals(file)

	uri_key := get_index_unique_string(collection, uri)
	indexed := indexed_file_begin(collection, uri_key)
	collection.file = indexed
	defer collection.file = nil

	interned_idents := make(map[string]^ast.Ident, 64, context.temp_allocator)
	interned_directives := make(map[string]^ast.Basic_Directive, 8, context.temp_allocator)
	interned_implicits := make(map[string]^ast.Implicit, 4, context.temp_allocator)
	collection.clone = Clone_Context {
		allocator           = virtual.arena_allocator(&indexed.arena),
		persistent          = collection.allocator,
		unique_strings      = &collection.unique_strings,
		file_path           = get_index_unique_string(collection, file.fullpath),
		drop_literals       = true,
		package_map         = &package_map,
		interned_idents     = &interned_idents,
		interned_directives = &interned_directives,
		interned_implicits  = &interned_implicits,
	}
	defer collection.clone = {}

	collection.intrinsics_dir = ""
	if base, ok := collection.config.collections["base"]; ok {
		intrinsics_path, _ := filepath.join(elems = {base, "/intrinsics"}, allocator = context.temp_allocator)
		intrinsics_path, _ = filepath.replace_separators(intrinsics_path, '/', context.temp_allocator)
		collection.intrinsics_dir = intrinsics_path
	}

	file_pkg_name := get_symbol_package_name(collection, directory, uri)
	file_pkg := get_or_create_package(collection, file_pkg_name)
	doc, comment := get_package_decl_doc_comment(file, context.temp_allocator)

	indexed.doc_pkg = file_pkg_name
	if old_doc, found := file_pkg.doc[uri_key]; found {
		delete(old_doc, collection.allocator)
	}
	if old_comment, found := file_pkg.comment[uri_key]; found {
		delete(old_comment, collection.allocator)
	}
	file_pkg.doc[uri_key] = strings.clone(doc, collection.allocator)
	file_pkg.comment[uri_key] = strings.clone(comment, collection.allocator)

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
			group := clone_in(col_expr, &collection.clone)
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
		symbol.doc = get_comment(expr.docs, collection.clone.allocator)
		symbol.uri = uri_key
		symbol.type_expr = clone_in(expr.type_expr, &collection.clone)
		symbol.value_expr = collect_value_expr(collection, expr, col_expr, symbol.value, package_map)
		symbol.comment = get_comment(expr.comment, collection.clone.allocator)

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

		if existing, ok := pkg.symbols[symbol.name]; !ok || existing.name == "" {
			stored := new(Symbol, collection.clone.allocator)
			stored^ = symbol
			pkg.symbols[symbol.name] = stored
			pkg.search_dirty = true
			indexed_file_symbol_add(collection, uri_key, symbol.pkg, symbol.name)
		}
	}

	// Second pass: collect fake methods after all symbols and proc group members are recorded
	if collection.config != nil && collection.config.enable_fake_method {
		collect_fake_methods(collection, exprs, directory, uri)
	}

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
			collect_method(collection, symbol^, symbol)
		case SymbolProcedureGroupValue:
			collect_proc_group_method(collection, symbol^, symbol)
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
