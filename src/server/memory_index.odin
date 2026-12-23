package server

import "core:fmt"
import "core:odin/ast"
import "core:slice"
import "core:strings"

import "src:common"

MemoryIndex :: struct {
	collection:        SymbolCollection,
	last_package_name: string,
	last_package:      map[string]Symbol,
}

make_memory_index :: proc(collection: SymbolCollection) -> MemoryIndex {
	return MemoryIndex{collection = collection}
}

memory_index_clear_cache :: proc(index: ^MemoryIndex) {
	index.last_package_name = ""
	index.last_package = nil
}

memory_index_lookup :: proc(index: ^MemoryIndex, name: string, pkg: string) -> (Symbol, bool) {
	if index.last_package_name == pkg && index.last_package != nil {
		return index.last_package[name]
	}

	if _pkg, ok := index.collection.packages[pkg]; ok {
		index.last_package = _pkg.symbols
		index.last_package_name = pkg
		return _pkg.symbols[name]
	} else {
		index.last_package = nil
		index.last_package_name = ""
	}

	return {}, false
}

score_name :: proc(matchers: []^common.FuzzyMatcher, name: string) -> (f32, bool) {
	score := f32(1)
	for matcher in matchers {
		s, ok := common.fuzzy_match(matcher, name)
		if ok != 1 {
			return 0, false
		}
		score *= s
	}

	return score, true
}

Default_Fuzzy_Field_Depth :: 4
Max_Fuzzy_Field_Depth :: 8
Max_Field_Type_Resolution_Depth :: 8

@(private = "file")
memory_index_resolve_type_alias :: proc(
	index: ^MemoryIndex,
	symbol: Symbol,
	depth: int,
) -> (Symbol, bool) {
	if depth_limit_reached(depth, Max_Field_Type_Resolution_Depth) {
		return {}, false
	}

	if generic, ok := symbol.value.(SymbolGenericValue); ok && generic.expr != nil {
		if resolved, resolved_ok := memory_index_resolve_field_type(index, symbol.pkg, generic.expr, depth + 1); resolved_ok {
			return resolved, true
		}
	}

	return symbol, true
}

@(private = "file")
memory_index_resolve_field_type :: proc(
	index: ^MemoryIndex,
	pkg: string,
	expr: ^ast.Expr,
	depth := 0,
) -> (Symbol, bool) {
	if expr == nil || depth_limit_reached(depth, Max_Field_Type_Resolution_Depth) {
		return {}, false
	}

	#partial switch v in expr.derived {
	case ^ast.Paren_Expr:
		return memory_index_resolve_field_type(index, pkg, v.expr, depth + 1)
	case ^ast.Helper_Type:
		return memory_index_resolve_field_type(index, pkg, v.type, depth + 1)
	case ^ast.Pointer_Type:
		if symbol, ok := memory_index_resolve_field_type(index, pkg, v.elem, depth + 1); ok {
			symbol.pointers += 1
			return symbol, true
		}
	case ^ast.Multi_Pointer_Type:
		if symbol, ok := memory_index_resolve_field_type(index, pkg, v.elem, depth + 1); ok {
			symbol.pointers += 1
			return symbol, true
		}
	case ^ast.Ident:
		if symbol, ok := memory_index_lookup(index, v.name, pkg); ok {
			return memory_index_resolve_type_alias(index, symbol, depth + 1)
		}
		if pkg != "$builtin" {
			if symbol, ok := memory_index_lookup(index, v.name, "$builtin"); ok {
				return memory_index_resolve_type_alias(index, symbol, depth + 1)
			}
		}
	case ^ast.Selector_Expr:
		ident, ok := v.expr.derived.(^ast.Ident)
		if !ok {
			break
		}

		if symbol, ok := memory_index_lookup(index, v.field.name, ident.name); ok {
			return memory_index_resolve_type_alias(index, symbol, depth + 1)
		}

		suffix := fmt.tprintf("/%s", ident.name)
		for path in index.collection.packages {
			if path == ident.name || strings.has_suffix(path, suffix) {
				if symbol, ok := memory_index_lookup(index, v.field.name, path); ok {
					return memory_index_resolve_type_alias(index, symbol, depth + 1)
				}
			}
		}
	}

	return {}, false
}

@(private = "file")
Nested_Field_Kind :: enum {
	Struct,
	Bit_Field,
}

@(private = "file")
traverse_nested_record :: proc(
	index: ^MemoryIndex,
	symbol: Symbol,
	prefix: string,
	matchers: []^common.FuzzyMatcher,
	symbols: ^[dynamic]FuzzyResult,
	depth: int,
	max_depth: int,
	active: ^map[rawptr]struct{},
	names: []string,
	types: []^ast.Expr,
	kind: Nested_Field_Kind,
) {
	if len(names) == 0 {
		return
	}
	key := rawptr(raw_data(names))
	if _, ok := active^[key]; ok {
		return
	}
	active^[key] = {}
	defer delete_key(active, key)

	for name, i in names {
		full_name := fmt.tprintf("%s.%s", prefix, name)

		field_type: Symbol
		has_field_type := false
		if i < len(types) {
			field_type, has_field_type = memory_index_resolve_field_type(index, symbol.pkg, types[i])
		}

		if score, ok := score_name(matchers, full_name); ok {
			s := symbol
			if has_field_type {
				s = field_type
			}
			#partial switch kind {
			case .Struct:
				if value, value_ok := symbol.value.(SymbolStructValue); value_ok {
					construct_struct_field_symbol(&s, prefix, value, i)
				}
			case .Bit_Field:
				if value, value_ok := symbol.value.(SymbolBitFieldValue); value_ok {
					construct_bit_field_field_symbol(&s, prefix, value, i)
				}
			}
			s.name = full_name
			result := FuzzyResult {
				symbol = s,
				score  = score,
			}

			append(symbols, result)
		}

		if depth < max_depth && has_field_type {
			traverse_nested_fields(index, field_type, full_name, matchers, symbols, depth + 1, max_depth, active)
		}
	}
}

@(private = "file")
traverse_nested_fields :: proc(
	index: ^MemoryIndex,
	symbol: Symbol,
	prefix: string,
	matchers: []^common.FuzzyMatcher,
	symbols: ^[dynamic]FuzzyResult,
	depth: int,
	max_depth: int,
	active: ^map[rawptr]struct{},
) {
	#partial switch v in symbol.value {
	case SymbolStructValue:
		traverse_nested_record(
			index,
			symbol,
			prefix,
			matchers,
			symbols,
			depth,
			max_depth,
			active,
			v.names,
			v.types,
			.Struct,
		)
	case SymbolBitFieldValue:
		traverse_nested_record(
			index,
			symbol,
			prefix,
			matchers,
			symbols,
			depth,
			max_depth,
			active,
			v.names,
			v.types,
			.Bit_Field,
		)
	case SymbolGenericValue:
		for name, i in v.field_names {
			full_name := fmt.tprintf("%s.%s", prefix, name)
			if score, ok := score_name(matchers, full_name); ok {
				s := symbol
				s.name = full_name
				s.type = .Field
				s.range = v.ranges[i]
				result := FuzzyResult {
					symbol = s,
					score  = score,
				}

				append(symbols, result)
			}
		}
	}
}

memory_index_fuzzy_search :: proc(
	index: ^MemoryIndex,
	name: string,
	pkgs: []string,
	current_file: string,
	resolve_fields := false,
	field_depth := Default_Fuzzy_Field_Depth,
	limit := 0,
) -> (
	[]FuzzyResult,
	bool,
) {
	symbols := make([dynamic]FuzzyResult, 0, context.temp_allocator)

	fields := strings.fields(name, context.temp_allocator)
	matchers := make([dynamic]^common.FuzzyMatcher, 0, len(fields), context.temp_allocator)
	for field in fields {
		append(&matchers, common.make_fuzzy_matcher(field))
	}
	current_pkg := get_package_from_filepath(current_file)
	current_file_uri := common.create_uri(current_file, context.temp_allocator).uri

	top := 100
	active := make(map[rawptr]struct{}, 16, context.temp_allocator)

	for pkg in pkgs {
		if pkg, ok := index.collection.packages[pkg]; ok {
			for _, symbol in pkg.symbols {
				if should_skip_private_symbol(symbol, current_pkg, current_file_uri) {
					continue
				}
				if resolve_fields {
					traverse_nested_fields(index, symbol, symbol.name, matchers[:], &symbols, 0, field_depth, &active)
				}
				if score, ok := score_name(matchers[:], symbol.name); ok {
					result := FuzzyResult {
						symbol = symbol,
						score  = score,
					}

					append(&symbols, result)
				}
			}
		}
	}

	slice.sort_by(symbols[:], proc(i, j: FuzzyResult) -> bool {
		return j.score < i.score
	})

	if limit > 0 {
		return symbols[:min(limit, len(symbols))], true
	} else if name == "" {
		return symbols[:], true
	} else {
		return symbols[:min(top, len(symbols))], true
	}
}
