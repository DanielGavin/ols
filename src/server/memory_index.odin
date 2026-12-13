package server

import "core:mem"
import "core:slice"
import "core:strings"

import "src:common"

MemoryIndex :: struct {
	collection: SymbolCollection,
}

make_memory_index :: proc(collection: SymbolCollection) -> MemoryIndex {
	return MemoryIndex{collection = collection}
}

memory_index_lookup :: proc(index: ^MemoryIndex, name: string, pkg: string) -> (Symbol, bool) {
	if index_pkg, found := index.collection.packages[pkg]; found {
		if symbol, ok := index_pkg.symbols[name]; ok {
			return symbol^, true
		}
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

FuzzyFieldKind :: enum {
	None,
	Struct,
	Bit_Field,
	Generic,
}

// Refers to the symbol by pointer, so only the winners are copied out.
FuzzyCandidate :: struct {
	score:       f32,
	name:        string,
	pkg:         string,
	symbol:      ^Symbol,
	field_kind:  FuzzyFieldKind,
	field_index: int,
}

fuzzy_candidate_before :: proc(candidate, other: FuzzyCandidate) -> bool {
	if candidate.score != other.score {
		return candidate.score > other.score
	}
	if candidate.name != other.name {
		return candidate.name < other.name
	}
	if candidate.pkg != other.pkg {
		return candidate.pkg < other.pkg
	}
	return candidate.field_index < other.field_index
}

// bound 0 keeps every candidate
fuzzy_candidates_add :: proc(candidates: ^[dynamic]FuzzyCandidate, candidate: FuzzyCandidate, bound: int) {
	new_candidate := candidate
	if bound > 0 && len(candidates) == bound {
		if !fuzzy_candidate_before(new_candidate, candidates^[bound - 1]) {
			return
		}
		pop(candidates)
	}

	if new_candidate.field_kind != .None {
		new_candidate.name = strings.clone(new_candidate.name, context.temp_allocator)
	}

	insert_idx := len(candidates)
	append(candidates, new_candidate)
	for insert_idx > 0 && fuzzy_candidate_before(new_candidate, candidates^[insert_idx - 1]) {
		candidates^[insert_idx] = candidates^[insert_idx - 1]
		insert_idx -= 1
	}
	candidates^[insert_idx] = new_candidate
}

fuzzy_result_from_candidate :: proc(candidate: FuzzyCandidate) -> FuzzyResult {
	symbol := candidate.symbol^
	switch candidate.field_kind {
	case .None:
	case .Struct:
		value := symbol.value.(SymbolStructValue)
		construct_struct_field_symbol(&symbol, symbol.name, value, candidate.field_index)
		symbol.name = candidate.name
	case .Bit_Field:
		value := symbol.value.(SymbolBitFieldValue)
		construct_bit_field_field_symbol(&symbol, symbol.name, value, candidate.field_index)
		symbol.name = candidate.name
	case .Generic:
		value := symbol.value.(SymbolGenericValue)
		symbol.name = candidate.name
		symbol.type = .Field
		symbol.range = value.ranges[candidate.field_index]
	}
	return FuzzyResult{symbol = symbol, score = candidate.score}
}

symbol_package_ensure_search :: proc(pkg: ^SymbolPackage, allocator: mem.Allocator) {
	if !pkg.search_dirty {
		return
	}
	pkg.search_dirty = false

	count := len(pkg.symbols)
	if pkg.search_names.allocator.procedure == nil {
		pkg.search_names = make([dynamic]string, 0, count, allocator)
		pkg.search_masks = make([dynamic]u64, 0, count, allocator)
		pkg.search_symbols = make([dynamic]^Symbol, 0, count, allocator)
	} else {
		clear(&pkg.search_names)
		clear(&pkg.search_masks)
		clear(&pkg.search_symbols)
		reserve(&pkg.search_names, count)
		reserve(&pkg.search_masks, count)
		reserve(&pkg.search_symbols, count)
	}

	for _, symbol in pkg.symbols {
		append(&pkg.search_names, symbol.name)
		append(&pkg.search_masks, common.fuzzy_ascii_word_mask(symbol.name))
		append(&pkg.search_symbols, symbol)
	}
}

memory_index_fuzzy_search :: proc(
	index: ^MemoryIndex,
	name: string,
	pkgs: []string,
	current_file: string,
	resolve_fields := false,
	limit := 0,
	exclude_current_file := false,
) -> (
	[]FuzzyResult,
	bool,
) {
	fields := strings.fields(name, context.temp_allocator)
	matchers := make([dynamic]^common.FuzzyMatcher, 0, len(fields), context.temp_allocator)
	combined_mask: u64
	for field in fields {
		matcher := common.make_fuzzy_matcher(field)
		append(&matchers, matcher)
		combined_mask |= matcher.pattern_mask
	}
	current_file_info := common.file_info(current_file)
	current_pkg := current_file_info.pkg
	current_file_uri := current_file_info.uri

	bound := 100
	if limit > 0 {
		bound = limit
	} else if name == "" {
		bound = 0
	}

	candidates := make([dynamic]FuzzyCandidate, 0, context.temp_allocator)
	field_name_builder := strings.builder_make(context.temp_allocator)

	for pkg_name in pkgs {
		pkg := &index.collection.packages[pkg_name]
		if pkg == nil {
			continue
		}
		symbol_package_ensure_search(pkg, index.collection.allocator)

		masks := pkg.search_masks[:]
		names := pkg.search_names[:]
		symbols := pkg.search_symbols[:]

		if !resolve_fields {
			for mask, i in masks {
				if combined_mask & ~mask != 0 {
					continue
				}
				sym_name := names[i]
				score, ok := score_name(matchers[:], sym_name)
				if !ok {
					continue
				}
				symbol := symbols[i]
				if .PrivateFile in symbol.flags || .PrivatePackage in symbol.flags {
					if should_skip_private_symbol(symbol^, current_pkg, current_file_uri) {
						continue
					}
				}
				if exclude_current_file && symbol.uri == current_file_uri {
					continue
				}
				fuzzy_candidates_add(&candidates, FuzzyCandidate{score = score, name = sym_name, pkg = symbol.pkg, symbol = symbol}, bound)
			}
			continue
		}

		for symbol, i in symbols {
			if .PrivateFile in symbol.flags || .PrivatePackage in symbol.flags {
				if should_skip_private_symbol(symbol^, current_pkg, current_file_uri) {
					continue
				}
			}
			if exclude_current_file && symbol.uri == current_file_uri {
				continue
			}

			// TODO: this only does the top level fields, we may want to travers all the way down in the future
			#partial switch v in symbol.value {
			case SymbolStructValue:
				for field_name, j in v.names {
					full_name := fuzzy_field_name(&field_name_builder, symbol.name, field_name)
					if score, ok := score_name(matchers[:], full_name); ok {
						fuzzy_candidates_add(&candidates, FuzzyCandidate{score = score, name = full_name, pkg = symbol.pkg, symbol = symbol, field_kind = .Struct, field_index = j}, bound)
					}
				}
			case SymbolBitFieldValue:
				for field_name, j in v.names {
					full_name := fuzzy_field_name(&field_name_builder, symbol.name, field_name)
					if score, ok := score_name(matchers[:], full_name); ok {
						fuzzy_candidates_add(&candidates, FuzzyCandidate{score = score, name = full_name, pkg = symbol.pkg, symbol = symbol, field_kind = .Bit_Field, field_index = j}, bound)
					}
				}
			case SymbolGenericValue:
				for field_name, j in v.field_names {
					full_name := fuzzy_field_name(&field_name_builder, symbol.name, field_name)
					if score, ok := score_name(matchers[:], full_name); ok {
						fuzzy_candidates_add(&candidates, FuzzyCandidate{score = score, name = full_name, pkg = symbol.pkg, symbol = symbol, field_kind = .Generic, field_index = j}, bound)
					}
				}
			}

			if combined_mask & ~masks[i] == 0 {
				if score, ok := score_name(matchers[:], names[i]); ok {
					fuzzy_candidates_add(&candidates, FuzzyCandidate{score = score, name = names[i], pkg = symbol.pkg, symbol = symbol}, bound)
				}
			}
		}
	}

	if bound == 0 {
		slice.sort_by(candidates[:], proc(candidate, other: FuzzyCandidate) -> bool {
			return fuzzy_candidate_before(candidate, other)
		})
	}

	results := make([]FuzzyResult, len(candidates), context.temp_allocator)
	for candidate, i in candidates {
		results[i] = fuzzy_result_from_candidate(candidate)
	}

	return results, true
}

fuzzy_field_name :: proc(builder: ^strings.Builder, parent_name: string, field_name: string) -> string {
	strings.builder_reset(builder)
	strings.write_string(builder, parent_name)
	strings.write_byte(builder, '.')
	strings.write_string(builder, field_name)
	return strings.to_string(builder^)
}
