package server

import "base:runtime"

import "core:hash"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:slice"
import "core:strings"

import "src:common"
import "src:spall"

// Semantic tokens and inlay hints are computed per top-level declaration and kept as plain values with no pointers
// into the AST. After an edit, a declaration whose text is unchanged, and whose environment (everything outside
// procedure bodies, the imports, the index and the config) is unchanged, keeps its values and is not resolved again.

ANALYSIS_LINE_MARGIN :: 20

AnalysisHint :: struct {
	offset:       int, // anchor offset from the declaration's start
	line_offset:  int, // anchor line from the line the start is on
	column_delta: int, // anchor byte column minus the column its offset gives in its line
	kind:         InlayHintKind,
	label:        string,
}

// Offsets and lines are relative to start (lines from the line start is on), so a record stays valid when the text moves.
AnalysisDecl :: struct {
	start:       int, // where the declaration's span starts
	pos_line:    int,
	end_line:    int,
	tokens:      []SemanticToken, // delta-encoded from start; the first token's delta is patched when merged
	first_token: int,
	first_line:  int,
	last_token:  int,
	last_line:   int,
	hints:       []AnalysisHint,
	packages:    []string, // the packages its symbols live in, for the unused imports check
}

DocumentAnalysis :: struct {
	valid:            bool,
	parse_generation: u64,
	index_generation: int,
	config_signature: u64,
	text:             []u8, // the text the declarations were analysed from
	env:              []u8, // everything a declaration can observe other than its own text
	decls:            []AnalysisDecl,
	full_tokens:      []SemanticToken, // cached merged tokens for full-file requests
	has_full_tokens:  bool,
}

analysis_config_signature :: proc(config: ^common.Config) -> u64 {
	h: u64 = 14695981039346656037
	mix_bytes :: proc(h: ^u64, data: []u8) {
		for b in data {
			h^ = (h^ ~ u64(b)) * 1099511628211
		}
		h^ = (h^ ~ 0xff) * 1099511628211
	}
	mix_bytes(&h, transmute([]u8)config.profile.os)
	mix_bytes(&h, transmute([]u8)config.profile.arch)
	mix_bytes(&h, transmute([]u8)config.builtin_path)
	flags: u64
	flags |= u64(config.struct_fields_underscore_visibility) << 8
	if config.enable_inlay_hints_params do flags |= 1 << 0
	if config.enable_inlay_hints_default_params do flags |= 1 << 1
	if config.enable_inlay_hints_implicit_return do flags |= 1 << 2
	if config.enable_inlay_hints_optional_result do flags |= 1 << 3
	if config.enable_inlay_hints_variable_types do flags |= 1 << 4
	h = (h ~ flags) * 1099511628211
	// Order-independent XOR/sum over defines map so iteration order does not affect signature.
	defines_mix: u64
	for key, value in config.profile.defines {
		entry := hash.fnv64a(transmute([]u8)key) * 1099511628211 ~ hash.fnv64a(transmute([]u8)value)
		defines_mix += entry
	}
	h = (h ~ defines_mix) * 1099511628211
	return h
}

// Byte offset where the line containing offset starts.
analysis_line_start :: proc(text: string, offset: int) -> int {
	newline := strings.last_index_byte(text[:offset], '\n')
	if newline < 0 {
		return 0
	}
	return newline + 1
}

// The UTF-16 column of offset, counted from the start of its line, as the server reports positions.
analysis_utf16_column :: proc(text: string, offset: int) -> int {
	column := 0
	for r in text[analysis_line_start(text, offset):offset] {
		if r >= 0x10000 {
			column += 2
		} else {
			column += 1
		}
	}
	return column
}

analysis_decl_first_offset :: proc(decl: ^ast.Node) -> int {
	first := decl.pos.offset
	attributes: []^ast.Attribute
	#partial switch value in decl.derived {
	case ^ast.Value_Decl:
		attributes = value.attributes[:]
	case ^ast.Import_Decl:
		attributes = value.attributes[:]
	case ^ast.Foreign_Block_Decl:
		attributes = value.attributes[:]
	case ^ast.Foreign_Import_Decl:
		attributes = value.attributes[:]
	}
	for attribute in attributes {
		first = min(first, attribute.pos.offset)
	}
	return first
}

// Declarations own the text from their first token up to the next declaration, so the spans cover the whole file.
analysis_decl_starts :: proc(decls: []^ast.Stmt, allocator: runtime.Allocator) -> []int {
	starts := make([]int, len(decls), allocator)
	for decl, i in decls {
		start := analysis_decl_first_offset(decl)
		if i == 0 {
			start = 0
		} else {
			start = max(start, starts[i - 1])
		}
		starts[i] = start
	}
	return starts
}

analysis_span :: proc(text: string, starts: []int, index: int) -> string {
	end := len(text)
	if index + 1 < len(starts) {
		end = starts[index + 1]
	}
	return text[starts[index]:end]
}

// The body of a procedure literal is the only text that other declarations cannot observe.
analysis_proc_body_range :: proc(decl: ^ast.Node) -> (int, int, bool) {
	value_decl, is_value := decl.derived.(^ast.Value_Decl)
	if !is_value || len(value_decl.values) != 1 {
		return 0, 0, false
	}
	proc_lit, is_proc := value_decl.values[0].derived.(^ast.Proc_Lit)
	if !is_proc || proc_lit.body == nil {
		return 0, 0, false
	}
	block, is_block := proc_lit.body.derived.(^ast.Block_Stmt)
	if !is_block {
		return 0, 0, false
	}
	return block.pos.offset, block.close.offset + 1, true
}

analysis_write_flag :: proc(builder: ^strings.Builder, flag: bool) {
	if flag {
		strings.write_byte(builder, '1')
	} else {
		strings.write_byte(builder, '0')
	}
}

analysis_env_key :: proc(document: ^Document, config: ^common.Config, starts: []int) -> string {
	src := document.ast.src
	env := strings.builder_make(context.temp_allocator)

	for decl, i in document.ast.decls {
		span_end := len(src)
		if i + 1 < len(starts) {
			span_end = starts[i + 1]
		}
		body_start, body_end, has_body := analysis_proc_body_range(decl)
		if has_body && body_start >= starts[i] && body_end <= span_end {
			strings.write_string(&env, src[starts[i]:body_start])
			strings.write_string(&env, src[body_end:span_end])
		} else {
			strings.write_string(&env, src[starts[i]:span_end])
		}
		strings.write_byte(&env, 0)
	}

	for imp in document.imports {
		strings.write_string(&env, imp.name)
		strings.write_byte(&env, 0)
		strings.write_string(&env, imp.base)
		strings.write_byte(&env, 0)
	}

	strings.write_int(&env, index_generation)
	strings.write_byte(&env, 0)

	strings.write_string(&env, config.profile.os)
	strings.write_byte(&env, 0)
	strings.write_string(&env, config.profile.arch)
	strings.write_byte(&env, 0)
	for key, value in config.profile.defines {
		strings.write_string(&env, key)
		strings.write_byte(&env, '=')
		strings.write_string(&env, value)
		strings.write_byte(&env, 0)
	}
	strings.write_string(&env, config.builtin_path)
	strings.write_byte(&env, 0)
	strings.write_int(&env, int(config.struct_fields_underscore_visibility))
	analysis_write_flag(&env, config.enable_inlay_hints_params)
	analysis_write_flag(&env, config.enable_inlay_hints_default_params)
	analysis_write_flag(&env, config.enable_inlay_hints_implicit_return)
	analysis_write_flag(&env, config.enable_inlay_hints_optional_result)
	analysis_write_flag(&env, config.enable_inlay_hints_variable_types)

	return strings.to_string(env)
}

analysis_decl_destroy :: proc(decl: ^AnalysisDecl) {
	allocator := runtime.heap_allocator()
	for hint in decl.hints {
		delete(hint.label, allocator)
	}
	for pkg in decl.packages {
		delete(pkg, allocator)
	}
	delete(decl.packages, allocator)
	delete(decl.hints, allocator)
	delete(decl.tokens, allocator)
	decl^ = {}
}

document_analysis_destroy :: proc(analysis: ^DocumentAnalysis) {
	allocator := runtime.heap_allocator()
	for &decl in analysis.decls {
		analysis_decl_destroy(&decl)
	}
	delete(analysis.decls, allocator)
	delete(analysis.text, allocator)
	delete(analysis.env, allocator)
	delete(analysis.full_tokens, allocator)
	analysis^ = {}
}

analysis_decl_packages :: proc(symbols: SymbolAndNodeMap, allocator: runtime.Allocator) -> []string {
	packages := make([dynamic]string, allocator)
	for _, symbol_and_node in symbols {
		pkg := symbol_and_node.symbol.pkg
		if !slice.contains(packages[:], pkg) {
			append(&packages, strings.clone(pkg, allocator))
		}
	}
	return packages[:]
}

// The packages that the symbols of the whole document live in.
document_used_packages :: proc(document: ^Document) -> map[string]struct{} {
	document_analysis_refresh(document, &common.config, nil)

	used := make(map[string]struct{}, context.temp_allocator)
	for decl in document.analysis.decls {
		for pkg in decl.packages {
			used[pkg] = {}
		}
	}
	return used
}

analysis_decl_tokens :: proc(
	decl: ^ast.Node,
	src: string,
	origin: int,
	base_line: int,
	symbols: SymbolAndNodeMap,
	semantics: ^Semantics_File,
	allocator: runtime.Allocator,
) -> AnalysisDecl {
	builder := SemanticTokenBuilder {
		tokens        = make([dynamic]SemanticToken, 0, 128, context.temp_allocator),
		symbols       = symbols,
		src           = src,
		current_start = origin,
		first_start   = -1,
		semantics     = semantics,
	}
	visit_node(decl, &builder)

	record := AnalysisDecl {
		start     = origin,
		pos_line  = decl.pos.line - base_line,
		end_line  = decl.end.line - base_line,
		tokens    = make([]SemanticToken, len(builder.tokens), allocator),
	}
	copy(record.tokens, builder.tokens[:])
	if len(builder.tokens) > 0 {
		record.first_token = builder.first_start - origin
		record.first_line = strings.count(src[origin:builder.first_start], "\n")
		record.last_token = builder.current_start - origin
		record.last_line = strings.count(src[origin:builder.current_start], "\n")
	}
	return record
}

// Resolves the declarations that changed and reuses the records of the others. Returns false when cancelled, in
// which case the previous analysis is left as it was. Resolving can index packages that were not loaded yet; when that
// happens the analysis is redone once, so that the next request can reuse it.
document_analysis_refresh :: proc(document: ^Document, config: ^common.Config, should_cancel: ResolveCancelProc) -> bool {
	analysis := &document.analysis
	config_sig := analysis_config_signature(config)
	if analysis.valid &&
	   document.ast.syntax_error_count == 0 &&
	   analysis.parse_generation == document.parse_generation &&
	   analysis.index_generation == index_generation &&
	   analysis.config_signature == config_sig {
		return true
	}

	for _ in 0 ..< 2 {
		index_generation_start := index_generation
		if !analysis_refresh_once(document, config, config_sig, should_cancel) {
			return false
		}
		if index_generation == index_generation_start {
			return true
		}
	}
	return true
}

analysis_refresh_once :: proc(document: ^Document, config: ^common.Config, config_sig: u64, should_cancel: ResolveCancelProc) -> bool {
	spall.trace(#procedure, document.fullpath)

	src := document.ast.src
	starts := analysis_decl_starts(document.ast.decls[:], context.temp_allocator)
	env := analysis_env_key(document, config, starts)
	index_generation_start := index_generation

	analysis := &document.analysis
	reusable := analysis.valid && document.ast.syntax_error_count == 0 && env == string(analysis.env)
	if reusable && src == string(analysis.text) {
		analysis.parse_generation = document.parse_generation
		analysis.index_generation = index_generation_start
		analysis.config_signature = config_sig
		return true
	}

	old_decls := analysis.decls
	old_text := string(analysis.text)
	old_starts := make([]int, len(old_decls), context.temp_allocator)
	for &decl, i in old_decls {
		old_starts[i] = decl.start
	}

	new_count := len(document.ast.decls)
	old_count := len(old_decls)

	prefix, suffix := 0, 0
	if reusable {
		for prefix < min(new_count, old_count) &&
		    analysis_span(src, starts, prefix) == analysis_span(old_text, old_starts, prefix) {
			prefix += 1
		}
		for suffix < min(new_count, old_count) - prefix {
			new_index := new_count - 1 - suffix
			old_index := old_count - 1 - suffix
			if analysis_span(src, starts, new_index) != analysis_span(old_text, old_starts, old_index) {
				break
			}
			suffix += 1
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
	position_context: DocumentPositionContext
	position_context.functions = make([dynamic]^ast.Proc_Lit, context.temp_allocator)
	get_globals(document.ast, &ast_context, include_comments = false)
	ast_context.current_package = ast_context.document_package

	heap := runtime.heap_allocator()
	new_decls := make([]AnalysisDecl, new_count, heap)

	line := 1
	counted_to := 0
	for i in 0 ..< new_count {
		line += strings.count(src[counted_to:starts[i]], "\n")
		counted_to = starts[i]

		if i < prefix {
			new_decls[i] = old_decls[i]
			new_decls[i].start = starts[i]
			continue
		}
		if i >= new_count - suffix {
			old_index := i - new_count + old_count
			new_decls[i] = old_decls[old_index]
			new_decls[i].start = starts[i]
			continue
		}

		decl := document.ast.decls[i]
		symbols := make(SymbolAndNodeMap, 16, context.temp_allocator)
		if !resolve_document_decl(&position_context, &ast_context, document, decl, &symbols, should_cancel) {
			for j in prefix ..< new_count - suffix {
				analysis_decl_destroy(&new_decls[j])
			}
			delete(new_decls, heap)
			return false
		}
		new_decls[i] = analysis_decl_tokens(decl, src, starts[i], line, symbols, nil, heap)
		new_decls[i].hints = inlay_hints_collect_decl(document, decl, symbols, config, starts[i], line, heap)
		new_decls[i].packages = analysis_decl_packages(symbols, heap)
	}

	for j in prefix ..< old_count - suffix {
		analysis_decl_destroy(&old_decls[j])
	}
	delete(old_decls, heap)
	delete(analysis.text, heap)
	delete(analysis.env, heap)
	delete(analysis.full_tokens, heap)
	analysis.full_tokens = nil
	analysis.has_full_tokens = false

	analysis.decls = new_decls
	analysis.text = make([]u8, len(src), heap)
	copy(analysis.text, src)
	analysis.env = make([]u8, len(env), heap)
	copy(analysis.env, env)
	analysis.valid = document.ast.syntax_error_count == 0 && index_generation == index_generation_start
	analysis.parse_generation = document.parse_generation
	analysis.index_generation = index_generation_start
	analysis.config_signature = config_sig
	return true
}

document_semantic_tokens :: proc(
	document: ^Document,
	range: common.Range,
	should_cancel: ResolveCancelProc,
) -> ([]SemanticToken, bool) {
	if common.config.enable_compiler_semantics {
		symbols, completed := resolve_entire_file_cancellable(document, should_cancel)
		if !completed {
			return nil, false
		}
		return get_semantic_tokens(document, range, symbols), true
	}

	if !document_analysis_refresh(document, &common.config, should_cancel) {
		return nil, false
	}

	if range.start.line <= 0 && range.end.line >= 1_000_000 {
		analysis := &document.analysis
		if !analysis.has_full_tokens {
			analysis.full_tokens = analysis_semantic_tokens_merge(document, analysis.decls, range, runtime.heap_allocator())
			analysis.has_full_tokens = true
		}
		return analysis.full_tokens, true
	}

	return analysis_semantic_tokens_merge(document, document.analysis.decls, range, context.temp_allocator), true
}

// The range is not applied: the original server returned every hint, so the editor gets the same answer.
document_inlay_hints :: proc(document: ^Document, config: ^common.Config) -> ([]InlayHint, bool) {
	if !document_analysis_refresh(document, config, nil) {
		return nil, false
	}
	return analysis_inlay_hints_merge(document, document.analysis.decls, context.temp_allocator), true
}

// Walks the records in order, giving each one the line its start is on in the current text.
analysis_semantic_tokens_merge :: proc(
	document: ^Document,
	decls: []AnalysisDecl,
	range: common.Range,
	allocator: runtime.Allocator,
) -> []SemanticToken {
	src := document.ast.src

	total := 0
	for decl in decls {
		total += len(decl.tokens)
	}
	tokens := make([]SemanticToken, total, allocator)
	count := 0

	line := 1
	counted_to := 0
	previous_line := 0 // zero based, as the protocol counts
	previous_column := 0
	for decl in decls {
		line += strings.count(src[counted_to:decl.start], "\n")
		counted_to = decl.start
		if len(decl.tokens) == 0 {
			continue
		}
		if range.start.line - ANALYSIS_LINE_MARGIN > line + decl.end_line ||
		   line + decl.pos_line > range.end.line + ANALYSIS_LINE_MARGIN {
			continue
		}

		first_line := line - 1 + decl.first_line
		first_column := analysis_utf16_column(src, decl.start + decl.first_token)
		copy(tokens[count:], decl.tokens)
		tokens[count].delta_line = cast(u32)(first_line - previous_line)
		tokens[count].delta_char = cast(u32)first_column
		if first_line == previous_line {
			tokens[count].delta_char = cast(u32)(first_column - previous_column)
		}
		count += len(decl.tokens)

		previous_line = line - 1 + decl.last_line
		previous_column = analysis_utf16_column(src, decl.start + decl.last_token)
	}
	return tokens[:count]
}

analysis_inlay_hints_merge :: proc(
	document: ^Document,
	decls: []AnalysisDecl,
	allocator: runtime.Allocator,
) -> []InlayHint {
	src := document.ast.src
	text := string(document.text)

	hints := make([dynamic]InlayHint, 0, 64, allocator)
	line := 1
	counted_to := 0
	for decl in decls {
		line += strings.count(src[counted_to:decl.start], "\n")
		counted_to = decl.start
		for hint in decl.hints {
			offset := decl.start + hint.offset
			pos := tokenizer.Pos {
				offset = offset,
				line   = line + hint.line_offset,
				column = offset - analysis_line_start(src, offset) + 1 + hint.column_delta,
			}
			append(
				&hints,
				InlayHint{position = common.token_pos_to_position(pos, text), kind = hint.kind, label = hint.label},
			)
		}
	}
	return hints[:]
}
