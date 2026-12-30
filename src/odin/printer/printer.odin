package odin_printer

import "core:mem"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:slice"
import "core:strings"

Printer :: struct {
	string_builder:       strings.Builder,
	config:               Config,
	comments:             [dynamic]^ast.Comment_Group,
	comments_option:      map[int]Line_Suffix_Option,
	latest_comment_index: int,
	allocator:            mem.Allocator,
	file:                 ^ast.File,
	source_position:      tokenizer.Pos,
	last_source_position: tokenizer.Pos,
	skip_semicolon:       bool,
	current_line_index:   int,
	last_line_index:      int,
	document:             ^Document,
	indentation:          string,
	newline:              string,
	indentation_width:    int,
	disabled_lines:       map[int]Disabled_Info,
	disabled_until_line:  int,
	group_modes:          map[string]Document_Group_Mode,
	force_statement_fit:  bool,
	src:                  string,
	errored_out:          bool,
	render_line:          int, //Output line counter, used to group aligned comments.
	line_indentation:     int, //Indentation depth of the current line.
	trailing_comments:    [dynamic]Trailing_Comment_Record,
	constant_alignment:   map[int]int,
}

Disabled_Info :: struct {
	text:       string,
	empty:      bool,
	start_line: int,
	end_line:   int,
	// Where `text` starts in the source. A suppressed declaration can begin earlier than this,
	// since its attributes sit above the directive, so visit_disabled emits those separately.
	begin:      int,
}

Trailing_Comment_Record :: struct {
	offset:      int, //Byte index in string_builder.buf where the comment begins.
	code_column: int, //Column where the code ends.
	indentation: int, //Indentation depth of the comment's line.
	line_index:  int, //Output line the comment is on.
}

Config :: struct {
	character_width:              int,
	spaces:                       int,  //Spaces per indentation
	newline_limit:                int,  //The limit of newlines between statements and declarations.
	tabs:                         bool, //Enable or disable tabs
	tabs_width:                   int,
	convert_do:                   bool, //Convert all do statements to brace blocks
	brace_style:                  Brace_Style,
	indent_cases:                 bool,
	newline_style:                Newline_Style,
	sort_imports:                 bool,
	inline_single_stmt_case:      bool,
	spaces_around_colons:         bool, //Put spaces to the left of a colon as well as the right. `foo: bar` => `foo : bar`
	space_single_line_blocks:     bool,
	align_struct_fields:          bool,
	align_struct_values:          bool,
	align_struct_declarations:    bool,
	align_constant_definitions:   bool,
	align_comments:               bool, //Align trailing line comments to the same column.
	multiline_composite_literals: bool,
	preserve_struct_blank_lines:  bool,
}

Brace_Style :: enum {
	_1TBS,
	Allman,
	Stroustrup,
	K_And_R,
}

Block_Type :: enum {
	None,
	If_Stmt,
	Proc,
	Generic,
	Comp_Lit,
	Switch_Stmt,
}

Expr_Called_Type :: enum {
	Generic,
	Value_Decl,
	Assignment_Stmt,
	Call_Expr,
	Binary_Expr,
}

Newline_Style :: enum {
	CRLF,
	LF,
}

Line_Suffix_Option :: enum {
	Default,
	Indent,
}

when ODIN_OS == .Windows {
	default_style := Config {
		spaces                       = 4,
		newline_limit                = 2,
		convert_do                   = false,
		tabs                         = true,
		tabs_width                   = 4,
		brace_style                  = ._1TBS,
		indent_cases                 = false,
		newline_style                = .CRLF,
		character_width              = 100,
		sort_imports                 = true,
		spaces_around_colons         = false,
		align_struct_fields          = true,
		align_struct_values          = true,
		align_struct_declarations    = false,
		align_constant_definitions   = false,
		align_comments               = false,
		multiline_composite_literals = false,
		preserve_struct_blank_lines  = false,
	}
} else {
	default_style := Config {
		spaces                       = 4,
		newline_limit                = 2,
		convert_do                   = false,
		tabs                         = true,
		tabs_width                   = 4,
		brace_style                  = ._1TBS,
		indent_cases                 = false,
		newline_style                = .LF,
		character_width              = 100,
		sort_imports                 = true,
		spaces_around_colons         = false,
		align_struct_fields          = true,
		align_struct_values          = true,
		align_struct_declarations    = false,
		align_constant_definitions   = false,
		align_comments               = false,
		multiline_composite_literals = false,
		preserve_struct_blank_lines  = false,
	}
}

make_printer :: proc(config: Config, allocator := context.allocator) -> Printer {
	return {config = config, allocator = allocator}
}

// Width of a constant's name as it'll render, counting "using " and the ", "
// between multiple names.
@(private)
get_constant_name_width :: proc(v: ^ast.Value_Decl) -> int {
	width := v.is_using ? 6 : 0 // "using "
	for name, i in v.names {
		width += get_node_length(name)
		if i < len(v.names) - 1 {
			width += 2 // ", "
		}
	}
	return width
}

// Figures out how much padding each constant needs so consecutive ones line up
// their :: or :. A blank line or a change in type annotation starts a new group,
// since :: and : don't share an alignment point.
@(private)
compute_constant_alignment :: proc(p: ^Printer, decls: []^ast.Stmt) {
	i := 0
	for i < len(decls) {
		decl := cast(^ast.Decl)decls[i]
		v, ok := decl.derived.(^ast.Value_Decl)
		// Mutable decls use :=, not ::, so they're not constants
		if !ok || v.is_mutable {
			i += 1
			continue
		}

		has_type := v.type != nil
		group_start := i
		max_width := get_constant_name_width(v)

		j := i + 1
		for j < len(decls) {
			next := cast(^ast.Decl)decls[j]
			nv, is_value := next.derived.(^ast.Value_Decl)
			if !is_value || nv.is_mutable {
				break
			}
			// Different type annotation means a different alignment point
			if (nv.type != nil) != has_type {
				break
			}
			// Stop at blank lines
			prev := cast(^ast.Decl)decls[j - 1]
			if next.pos.line > prev.end.line + 1 {
				break
			}
			max_width = max(max_width, get_constant_name_width(nv))
			j += 1
		}

		// A lone constant doesn't need alignment
		if j > group_start + 1 {
			for k := group_start; k < j; k += 1 {
				kd := cast(^ast.Decl)decls[k]
				kv := kd.derived.(^ast.Value_Decl)
				p.constant_alignment[kd.pos.offset] = max_width - get_constant_name_width(kv)
			}
		}

		i = j
	}
}


@(private)
build_disabled_lines_info :: proc(p: ^Printer) {
	found_disable := false
	disable_position: tokenizer.Pos
	empty := true

	for group in p.comments {
		for comment in group.list {

			if !strings.starts_with(comment.text, "//") do continue
			comment_text := strings.trim_left_space(comment.text[len("//"):])

			if !strings.starts_with(comment_text, "odinfmt:") do continue
			action := strings.trim_space(comment_text[len("odinfmt:"):])

			if action == "disable" {
				found_disable = true
				empty = true
				disable_position = comment.pos
			} else if found_disable && action == "enable" {
				begin := disable_position.offset - (disable_position.column - 1)
				end := comment.pos.offset + len(comment.text)

				disabled_info := Disabled_Info {
					start_line = disable_position.line,
					end_line   = comment.pos.line,
					text       = p.src[begin:end],
					empty      = empty,
					begin      = begin,
				}

				for line in disable_position.line ..= comment.pos.line {
					p.disabled_lines[line] = disabled_info
				}

				found_disable = false
			}
		}
		empty = false
	}
}

@(private)
set_comment_option :: proc(p: ^Printer, line: int, option: Line_Suffix_Option) {
	p.comments_option[line] = option
}

print :: proc {
	print_file,
	print_expr,
}

print_expr :: proc(p: ^Printer, expr: ^ast.Expr) -> string {
	p.document = empty()
	p.document = cons(p.document, visit_expr(p, expr))
	p.string_builder = strings.builder_make(p.allocator)
	context.allocator = p.allocator

	list := make([dynamic]Tuple, p.allocator)

	append(&list, Tuple{document = p.document, indentation = 0})

	format(p.config.character_width, &list, &p.string_builder, p)

	return strings.to_string(p.string_builder)
}

print_file :: proc(p: ^Printer, file: ^ast.File) -> string {
	p.comments = file.comments
	p.string_builder = strings.builder_make(0, len(file.src) * 2, p.allocator)
	p.src = file.src
	context.allocator = p.allocator

	if p.config.tabs {
		p.indentation = "\t"
		p.indentation_width = p.config.tabs_width
	} else {
		p.indentation = strings.repeat(" ", p.config.spaces)
		p.indentation_width = p.config.spaces
	}

	if p.config.newline_style == .CRLF {
		p.newline = "\r\n"
	} else {
		p.newline = "\n"
	}

	build_disabled_lines_info(p)

	if p.config.align_constant_definitions {
		compute_constant_alignment(p, file.decls[:])
	}

	p.source_position.line = 1
	p.source_position.column = 1

	p.document = empty()

	// A leading `#!` shebang is parsed as a comment on line 1, but the file tags
	// below are printed at the very top of the file. Print any comments that sit
	// before the first tag (like a shebang) first, so the shebang stays on line
	// 1 and the file is still runnable as a script.
	if len(file.tags) > 0 {
		p.document = cons(p.document, move_line(p, file.tags[0].pos))
	}

	for tag in file.tags {
		p.document = cons(p.document, text(strings.trim(tag.text, "\r\n")), newline(1))
		pos := tag.pos
		pos.line += 1
		set_source_position(p, pos)
	}

	p.document = cons(p.document, move_line(p, file.pkg_token.pos))
	p.document = cons(p.document, cons_with_nopl(text(file.pkg_token.text), text(file.pkg_name)))

	// Keep track of the first import in a row, to sort them later.
	import_group_start: Maybe(int)

	prev_decl: ^ast.Stmt
	for decl, i in file.decls {
		decl := cast(^ast.Decl)decl
		defer {
			prev_decl = decl
		}

		if imp, is_import := decl.derived.(^ast.Import_Decl); p.config.sort_imports && is_import {
			// First import in this group.
			if import_group_start == nil {
				import_group_start = i
				continue
			}

			// If this import is on the next line, it is part of the group.
			if imp.pos.line - 1 == file.decls[i - 1].end.line {
				continue
			}

			// This is an import, but it is separated, lets sort the current group.
			print_sorted_imports(p, file.decls[import_group_start.?:i])
			import_group_start = i
		} else {
			// If there were imports before this declaration, sort and print them.
			if import_group_start != nil {
				print_sorted_imports(p, file.decls[import_group_start.?:i])
				import_group_start = nil
			}

			if prev_decl != nil && prev_decl.end.line == decl.pos.line && decl.pos.line not_in p.disabled_lines {
				p.document = cons(p.document, break_with("; "))
			}
			p.document = cons(p.document, visit_decl(p, decl))
		}
	}

	if p.errored_out {
		return ""
	}

	// If the file ends with imports.
	if import_group_start != nil {
		print_sorted_imports(p, file.decls[import_group_start.?:])
	}

	if len(p.comments) > 0 {
		infinite := p.comments[len(p.comments) - 1].end
		infinite.offset = 9999999
		document, _ := visit_comments(p, infinite)
		p.document = cons(p.document, document)
	}

	p.document = cons(p.document, newline(1))

	list := make([dynamic]Tuple, p.allocator)

	append(&list, Tuple{document = p.document, indentation = 0})

	format(p.config.character_width, &list, &p.string_builder, p)

	if p.config.align_comments {
		align_trailing_comments(p)
	}

	return strings.to_string(p.string_builder)
}

// Align trailing comments on consecutive lines to the same column
@(private)
align_trailing_comments :: proc(p: ^Printer) {
	records := p.trailing_comments[:]
	if len(records) == 0 {
		return
	}

	pads := make([]int, len(records), p.allocator)

	total := 0

	i := 0
	for i < len(records) {
		// Group runs of adjacent lines at the same indentation.
		j := i + 1
		for j < len(records) &&
		    records[j].line_index == records[j - 1].line_index + 1 &&
		    records[j].indentation == records[j - 1].indentation {
			j += 1
		}

		target := 0
		for k in i ..< j {
			target = max(target, records[k].code_column)
		}

		for k in i ..< j {
			pads[k] = target - records[k].code_column
			total += pads[k]
		}

		i = j
	}

	if total == 0 {
		return
	}

	// Rebuild the buffer with padding inserted; records are in ascending offset order.
	old := p.string_builder.buf[:]
	new_buf := make([dynamic]byte, 0, len(old) + total, p.allocator)

	prev := 0
	for rec, idx in records {
		if pads[idx] == 0 {
			continue
		}
		append(&new_buf, ..old[prev:rec.offset])
		for _ in 0 ..< pads[idx] {
			append(&new_buf, ' ')
		}
		prev = rec.offset
	}
	append(&new_buf, ..old[prev:])

	p.string_builder.buf = new_buf
}

// Sort the imports and add them to the document.
@(private)
print_sorted_imports :: proc(p: ^Printer, decls: []^ast.Stmt) {
	start_line := decls[0].pos.line

	slice.stable_sort_by(decls, proc(imp1, imp2: ^ast.Stmt) -> bool {
		return imp1.derived.(^ast.Import_Decl).fullpath < imp2.derived.(^ast.Import_Decl).fullpath
	})

	for decl, i in decls {
		decl.pos.line = start_line + i
		decl.end.line = start_line + i

		imp := decl.derived.(^ast.Import_Decl)
		for attr in imp.attributes {
			attr.pos.line = start_line + i
			attr.end.line = start_line + i
		}

		p.document = cons(p.document, visit_decl(p, cast(^ast.Decl)decl))
	}
}
