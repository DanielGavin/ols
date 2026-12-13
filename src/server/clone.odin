package server

import "base:intrinsics"

import "core:mem"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:reflect"
import "core:strings"

// Where a clone's nodes live, and how its strings are stored.
// Nodes and copied text go to `allocator`. Interned strings go to `persistent`,
// because the unique string map outlives any one clone.
Clone_Context :: struct {
	allocator:           mem.Allocator,
	persistent:          mem.Allocator,
	unique_strings:      ^map[string]string, // nil: no interning
	file_path:           string, // interned path stamped on every node; "" copies each node's own path
	drop_literals:       bool, // leave out the elements of long literals whose length is not inferred
	package_map:         ^map[string]string, // nil: no inline package alias replacement
	interned_idents:     ^map[string]^ast.Ident, // per-file ident deduplication; nil: disabled
	interned_directives: ^map[string]^ast.Basic_Directive, // per-file directive deduplication; nil: disabled
	interned_implicits:  ^map[string]^ast.Implicit, // per-file implicit (`context`) deduplication; nil: disabled
	no_alias:            bool, // true when cloning names/fields that must not undergo package alias replacement
	no_intern:           bool, // true when cloning declaration names whose per-node pos must stay distinct
}

// Long tables are the bulk of a generated package, and the index only needs their type.
DROPPED_LITERAL_ELEMS :: 64

literal_length_is_inferred :: proc(type: ^ast.Expr) -> bool {
	array, is_array := type.derived.(^ast.Array_Type)
	if !is_array {
		return false
	}
	if array.len == nil {
		return true
	}
	#partial switch _ in array.len.derived {
	case ^ast.Implicit, ^ast.Ellipsis:
		return true
	}
	return false
}

new_type :: proc($T: typeid, pos, end: tokenizer.Pos, allocator: mem.Allocator) -> ^T {
	n, _ := mem.new(T, allocator)
	n.pos = pos
	n.end = end
	n.derived = n
	base: ^ast.Node = n // dummy check
	_ = base // "Use" type to make -vet happy
	when intrinsics.type_has_field(T, "derived_expr") {
		n.derived_expr = n
	}
	when intrinsics.type_has_field(T, "derived_stmt") {
		n.derived_stmt = n
	}
	return n
}

clone_type :: proc {
	clone_node,
	clone_expr,
	clone_array,
	clone_dynamic_array,
	clone_comment_group,
}

clone_in :: proc {
	clone_node_in,
	clone_expr_in,
	clone_array_in,
	clone_dynamic_array_in,
	clone_comment_group_in,
}

clone_context_for :: proc(allocator: mem.Allocator, unique_strings: ^map[string]string) -> Clone_Context {
	return Clone_Context{allocator = allocator, persistent = allocator, unique_strings = unique_strings}
}

clone_array :: proc(array: $A/[]^$T, allocator: mem.Allocator, unique_strings: ^map[string]string) -> []^T {
	context_ := clone_context_for(allocator, unique_strings)
	return clone_array_in(array, &context_)
}

clone_dynamic_array :: proc(array: $A/[dynamic]^$T, allocator: mem.Allocator, unique_strings: ^map[string]string) -> []^T {
	context_ := clone_context_for(allocator, unique_strings)
	return clone_dynamic_array_in(array, &context_)
}

clone_expr :: proc(node: ^ast.Expr, allocator: mem.Allocator, unique_strings: ^map[string]string) -> ^ast.Expr {
	context_ := clone_context_for(allocator, unique_strings)
	return clone_expr_in(node, &context_)
}

clone_node :: proc(node: ^ast.Node, allocator: mem.Allocator, unique_strings: ^map[string]string) -> ^ast.Node {
	context_ := clone_context_for(allocator, unique_strings)
	return clone_node_in(node, &context_)
}

clone_comment_group :: proc(
	node: ^ast.Comment_Group,
	allocator: mem.Allocator,
	unique_strings: ^map[string]string,
) -> ^ast.Comment_Group {
	context_ := clone_context_for(allocator, unique_strings)
	return clone_comment_group_in(node, &context_)
}

clone_array_in :: proc(array: $A/[]^$T, c: ^Clone_Context) -> []^T {
	if len(array) == 0 {
		return nil
	}
	res := make([]^T, len(array), c.allocator)
	for elem, i in array {
		res[i] = cast(^T)clone_node_in(elem, c)
	}
	return res
}

clone_dynamic_array_in :: proc(array: $A/[dynamic]^$T, c: ^Clone_Context) -> []^T {
	if len(array) == 0 {
		return nil
	}
	res := make([]^T, len(array), c.allocator)
	for elem, i in array {
		res[i] = cast(^T)clone_node_in(elem, c)
	}
	return res
}

clone_expr_in :: proc(node: ^ast.Expr, c: ^Clone_Context) -> ^ast.Expr {
	return cast(^ast.Expr)clone_node_in(node, c)
}

clone_comment_group_in :: proc(node: ^ast.Comment_Group, c: ^Clone_Context) -> ^ast.Comment_Group {
	return cast(^ast.Comment_Group)clone_node_in(node, c)
}

clone_struct :: proc(source: ^$T, c: ^Clone_Context) -> ^T {
	res, _ := mem.new(T, c.allocator)
	res^ = source^
	res.derived = res
	when intrinsics.type_has_field(T, "derived_expr") {
		res.derived_expr = res
	}
	when intrinsics.type_has_field(T, "derived_stmt") {
		res.derived_stmt = res
	}
	res.pos.file = clone_path(source.pos.file, c)
	res.end.file = clone_path(source.end.file, c)
	return res
}

clone_path :: proc(path: string, c: ^Clone_Context) -> string {
	if path == "" {
		return ""
	}
	if c.file_path != "" {
		return c.file_path
	}
	if c.unique_strings != nil {
		return intern_string(path, c)
	}
	return path
}

intern_string :: proc(s: string, c: ^Clone_Context) -> string {
	if c.unique_strings == nil {
		return strings.clone(s, c.allocator)
	}
	if interned, ok := c.unique_strings^[s]; ok {
		return interned
	}
	interned := strings.clone(s, c.persistent)
	c.unique_strings^[interned] = interned
	return interned
}

// Comment text is copied, not interned: it is only used by the clone that owns it.
clone_comment_text :: proc(s: string, c: ^Clone_Context) -> string {
	return strings.clone(s, c.allocator)
}

// Without a file path, each comment token owns its copy of the path, so freeing the comment is safe.
clone_comment_path :: proc(path: string, c: ^Clone_Context) -> string {
	if c.file_path != "" || path == "" {
		return clone_path(path, c)
	}
	return strings.clone(path, c.allocator)
}

clone_node_in :: proc(node: ^ast.Node, c: ^Clone_Context) -> ^ast.Node {
	if node == nil {
		return nil
	}

	if node.derived == nil {
		res, _ := mem.new(ast.Node, c.allocator)
		res.pos = node.pos
		res.end = node.end
		res.pos.file = clone_path(node.pos.file, c)
		res.end.file = clone_path(node.end.file, c)
		return res
	}

	#partial switch n in node.derived {
	case ^ast.Package, ^ast.File:
		panic("Cannot clone this node type")
	case ^ast.Bad_Expr:
		return clone_struct(n, c)
	case ^ast.Ident:
		name := n.name
		if !c.no_alias && c.package_map != nil {
			if package_name, ok := c.package_map^[name]; ok {
				name = package_name
			}
		}
		interned_name := intern_string(name, c)
		if !c.no_intern && c.interned_idents != nil {
			if cached, ok := c.interned_idents^[interned_name]; ok {
				return cached
			}
			res := clone_struct(n, c)
			res.name = interned_name
			c.interned_idents^[interned_name] = res
			return res
		}
		res := clone_struct(n, c)
		res.name = interned_name
		return res
	case ^ast.Implicit:
		interned_text := intern_string(n.tok.text, c)
		if !c.no_intern && c.interned_implicits != nil {
			if cached, ok := c.interned_implicits^[interned_text]; ok {
				return cached
			}
			res := clone_struct(n, c)
			res.tok.text = interned_text
			c.interned_implicits^[interned_text] = res
			return res
		}
		res := clone_struct(n, c)
		res.tok.text = interned_text
		return res
	case ^ast.Undef:
		return clone_struct(n, c)
	case ^ast.Basic_Lit:
		res := clone_struct(n, c)
		res.tok.text = intern_string(n.tok.text, c)
		return res
	case ^ast.Basic_Directive:
		interned_name := intern_string(n.name, c)
		if !c.no_intern && c.interned_directives != nil {
			if cached, ok := c.interned_directives^[interned_name]; ok {
				return cached
			}
			res := clone_struct(n, c)
			res.name = interned_name
			c.interned_directives^[interned_name] = res
			return res
		}
		res := clone_struct(n, c)
		res.name = interned_name
		return res
	case ^ast.Ellipsis:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		return res
	case ^ast.Tag_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		return res
	case ^ast.Unary_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.op.text = intern_string(n.op.text, c)
		return res
	case ^ast.Binary_Expr:
		res := clone_struct(n, c)
		res.left = clone_expr_in(n.left, c)
		res.right = clone_expr_in(n.right, c)
		res.op.text = intern_string(n.op.text, c)
		return res
	case ^ast.Paren_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		return res
	case ^ast.Selector_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		prev_alias := c.no_alias
		c.no_alias = true
		res.field = auto_cast clone_node_in(n.field, c)
		c.no_alias = prev_alias
		return res
	case ^ast.Selector_Call_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.call = auto_cast clone_node_in(n.call, c)
		return res
	case ^ast.Implicit_Selector_Expr:
		res := clone_struct(n, c)
		prev_alias := c.no_alias
		c.no_alias = true
		res.field = auto_cast clone_node_in(n.field, c)
		c.no_alias = prev_alias
		return res
	case ^ast.Slice_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.low = clone_expr_in(n.low, c)
		res.high = clone_expr_in(n.high, c)
		return res
	case ^ast.Attribute:
		res := clone_struct(n, c)
		res.elems = clone_array_in(n.elems, c)
		return res
	case ^ast.Distinct_Type:
		res := clone_struct(n, c)
		res.type = clone_expr_in(n.type, c)
		return res
	case ^ast.Proc_Type:
		res := clone_struct(n, c)
		res.params = auto_cast clone_node_in(n.params, c)
		res.results = auto_cast clone_node_in(n.results, c)
		res.calling_convention = clone_calling_convention(n.calling_convention, c)
		return res
	case ^ast.Pointer_Type:
		res := clone_struct(n, c)
		res.tag = clone_expr_in(n.tag, c)
		res.elem = clone_expr_in(n.elem, c)
		return res
	case ^ast.Array_Type:
		res := clone_struct(n, c)
		res.len = clone_expr_in(n.len, c)
		res.elem = clone_expr_in(n.elem, c)
		res.tag = clone_expr_in(n.tag, c)
		return res
	case ^ast.Dynamic_Array_Type:
		res := clone_struct(n, c)
		res.elem = clone_expr_in(n.elem, c)
		res.tag = clone_expr_in(n.tag, c)
		return res
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		res := clone_struct(n, c)
		res.elem = clone_expr_in(n.elem, c)
		res.tag = clone_expr_in(n.tag, c)
		res.capacity = clone_expr_in(n.capacity, c)
		return res
	case ^ast.Struct_Type:
		res := clone_struct(n, c)
		res.poly_params = auto_cast clone_node_in(n.poly_params, c)
		res.align = clone_expr_in(n.align, c)
		res.fields = auto_cast clone_node_in(n.fields, c)
		prev_alias := c.no_alias
		c.no_alias = true
		res.where_clauses = clone_array_in(n.where_clauses, c)
		c.no_alias = prev_alias
		res.max_field_align = clone_expr_in(n.max_field_align, c)
		res.min_field_align = clone_expr_in(n.min_field_align, c)
		return res
	case ^ast.Field:
		res := clone_struct(n, c)
		prev_alias := c.no_alias
		prev_intern := c.no_intern
		c.no_alias = true
		c.no_intern = true
		res.names = clone_array_in(n.names, c)
		c.no_alias = prev_alias
		c.no_intern = prev_intern
		res.type = clone_expr_in(n.type, c)
		res.default_value = clone_expr_in(n.default_value, c)
		res.docs = clone_comment_group_in(n.docs, c)
		res.comment = clone_comment_group_in(n.comment, c)
		return res
	case ^ast.Field_List:
		res := clone_struct(n, c)
		res.list = clone_array_in(n.list, c)
		return res
	case ^ast.Field_Value:
		res := clone_struct(n, c)
		if n.field != nil {
			if _, is_ident := n.field.derived.(^ast.Ident); is_ident {
				prev_alias := c.no_alias
				c.no_alias = true
				res.field = clone_expr_in(n.field, c)
				c.no_alias = prev_alias
			} else {
				res.field = clone_expr_in(n.field, c)
			}
		}
		res.value = clone_expr_in(n.value, c)
		return res
	case ^ast.Union_Type:
		res := clone_struct(n, c)
		res.poly_params = auto_cast clone_node_in(n.poly_params, c)
		res.align = clone_expr_in(n.align, c)
		res.variants = clone_array_in(n.variants, c)
		prev_alias := c.no_alias
		c.no_alias = true
		res.where_clauses = clone_array_in(n.where_clauses, c)
		c.no_alias = prev_alias
		return res
	case ^ast.Enum_Type:
		res := clone_struct(n, c)
		res.base_type = clone_expr_in(n.base_type, c)
		res.fields = clone_array_in(n.fields, c)
		return res
	case ^ast.Bit_Set_Type:
		res := clone_struct(n, c)
		res.elem = clone_expr_in(n.elem, c)
		res.underlying = clone_expr_in(n.underlying, c)
		return res
	case ^ast.Map_Type:
		res := clone_struct(n, c)
		res.key = clone_expr_in(n.key, c)
		res.value = clone_expr_in(n.value, c)
		return res
	case ^ast.Call_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.args = clone_array_in(n.args, c)
		return res
	case ^ast.Typeid_Type:
		res := clone_struct(n, c)
		res.specialization = clone_expr_in(n.specialization, c)
		return res
	case ^ast.Ternary_When_Expr:
		res := clone_struct(n, c)
		res.x = clone_expr_in(n.x, c)
		res.cond = clone_expr_in(n.cond, c)
		res.y = clone_expr_in(n.y, c)
		return res
	case ^ast.Ternary_If_Expr:
		res := clone_struct(n, c)
		res.x = clone_expr_in(n.x, c)
		res.cond = clone_expr_in(n.cond, c)
		res.y = clone_expr_in(n.y, c)
		return res
	case ^ast.Poly_Type:
		res := clone_struct(n, c)
		prev_alias := c.no_alias
		prev_intern := c.no_intern
		c.no_alias = true
		c.no_intern = true
		res.type = auto_cast clone_node_in(n.type, c)
		c.no_alias = prev_alias
		c.no_intern = prev_intern
		res.specialization = clone_expr_in(n.specialization, c)
		return res
	case ^ast.Proc_Group:
		res := clone_struct(n, c)
		res.args = clone_array_in(n.args, c)
		return res
	case ^ast.Comp_Lit:
		res := clone_struct(n, c)
		res.type = clone_expr_in(n.type, c)
		long_literal := len(n.elems) > DROPPED_LITERAL_ELEMS && n.type != nil && !literal_length_is_inferred(n.type)
		if !(c.drop_literals && long_literal) {
			res.elems = clone_array_in(n.elems, c)
		}
		return res
	case ^ast.Proc_Lit:
		res := clone_struct(n, c)
		res.type = auto_cast clone_node_in(n.type, c)
		res.body = nil
		prev_alias := c.no_alias
		c.no_alias = true
		res.where_clauses = clone_array_in(n.where_clauses, c)
		c.no_alias = prev_alias
		return res
	case ^ast.Helper_Type:
		res := clone_struct(n, c)
		res.type = clone_expr_in(n.type, c)
		return res
	case ^ast.Type_Cast:
		res := clone_struct(n, c)
		res.type = clone_expr_in(n.type, c)
		res.expr = clone_expr_in(n.expr, c)
		return res
	case ^ast.Deref_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		return res
	case ^ast.Index_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.index = clone_expr_in(n.index, c)
		return res
	case ^ast.Multi_Pointer_Type:
		res := clone_struct(n, c)
		res.elem = clone_expr_in(n.elem, c)
		return res
	case ^ast.Matrix_Type:
		res := clone_struct(n, c)
		res.elem = clone_expr_in(n.elem, c)
		res.column_count = clone_expr_in(n.column_count, c)
		res.row_count = clone_expr_in(n.row_count, c)
		return res
	case ^ast.Type_Assertion:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.type = clone_expr_in(n.type, c)
		return res
	case ^ast.Relative_Type:
		res := clone_struct(n, c)
		res.tag = clone_expr_in(n.tag, c)
		res.type = clone_expr_in(n.type, c)
		return res
	case ^ast.Bit_Field_Type:
		res := clone_struct(n, c)
		res.backing_type = clone_expr_in(n.backing_type, c)
		res.fields = clone_array_in(n.fields, c)
		return res
	case ^ast.Bit_Field_Field:
		res := clone_struct(n, c)
		prev_alias := c.no_alias
		prev_intern := c.no_intern
		c.no_alias = true
		c.no_intern = true
		res.name = clone_expr_in(n.name, c)
		c.no_alias = prev_alias
		c.no_intern = prev_intern
		res.type = clone_expr_in(n.type, c)
		res.bit_size = clone_expr_in(n.bit_size, c)
		res.docs = clone_comment_group_in(n.docs, c)
		res.comments = clone_comment_group_in(n.comments, c)
		return res
	case ^ast.Or_Else_Expr:
		res := clone_struct(n, c)
		res.x = clone_expr_in(n.x, c)
		res.y = clone_expr_in(n.y, c)
		return res
	case ^ast.Or_Branch_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.label = clone_expr_in(n.label, c)
		return res
	case ^ast.Comment_Group:
		res := clone_struct(n, c)
		list := make([]tokenizer.Token, len(n.list), c.allocator)
		for token, i in n.list {
			list[i] = tokenizer.Token {
				text = clone_comment_text(token.text, c),
				kind = token.kind,
				pos  = tokenizer.Pos {
					file   = clone_comment_path(token.pos.file, c),
					offset = token.pos.offset,
					line   = token.pos.line,
					column = token.pos.column,
				},
			}
		}
		res.list = list
		return res
	case ^ast.Auto_Cast:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		return res
	case ^ast.Or_Return_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		return res
	case ^ast.Matrix_Index_Expr:
		res := clone_struct(n, c)
		res.expr = clone_expr_in(n.expr, c)
		res.row_index = clone_expr_in(n.row_index, c)
		res.column_index = clone_expr_in(n.column_index, c)
		return res
	case ^ast.Asm_Template:
		res := clone_struct(n, c)
		res.type = auto_cast clone_node_in(n.type, c)
		res.specs = clone_array_in(n.specs, c)
		res.clobbers = clone_array_in(n.clobbers, c)
		res.instructions = clone_array_in(n.instructions, c)
		return res
	case ^ast.Asm_Spec:
		res := clone_struct(n, c)
		res.name = auto_cast clone_node_in(n.name, c)
		res.tied_name = auto_cast clone_node_in(n.tied_name, c)
		res.type = clone_expr_in(n.type, c)
		res.value = clone_expr_in(n.value, c)
		res.directives = clone_array_in(n.directives, c)
		return res
	case ^ast.Asm_Register:
		res := clone_struct(n, c)
		res.name = intern_string(n.name, c)
		res.flag = intern_string(n.flag, c)
		return res
	case ^ast.Asm_Clobber:
		res := clone_struct(n, c)
		res.name = intern_string(n.name, c)
		res.value = clone_expr_in(n.value, c)
		return res
	case ^ast.Asm_Label:
		res := clone_struct(n, c)
		res.name = intern_string(n.name, c)
		return res
	case ^ast.Asm_Label_Decl:
		res := clone_struct(n, c)
		res.label = auto_cast clone_node_in(n.label, c)
		return res
	case ^ast.Asm_Instruction:
		res := clone_struct(n, c)
		res.name = auto_cast clone_node_in(n.name, c)
		res.operands = clone_array_in(n.operands, c)
		return res
	case ^ast.Asm_Memory_Operand:
		res := clone_struct(n, c)
		res.segment_override = clone_expr_in(n.segment_override, c)
		res.base = clone_expr_in(n.base, c)
		res.index = clone_expr_in(n.index, c)
		res.scale = clone_expr_in(n.scale, c)
		res.disp = clone_expr_in(n.disp, c)
		res.type = clone_expr_in(n.type, c)
		return res
	case ^ast.Asm_Register_Group:
		res := clone_struct(n, c)
		res.registers = clone_array_in(n.registers, c)
		res.type = clone_expr_in(n.type, c)
		return res
	case ^ast.Asm_Directive:
		res := clone_struct(n, c)
		res.name = intern_string(n.name, c)
		res.operands = clone_array_in(n.operands, c)
		return res
	}

	// Node kinds without a case above are only shallow copied, as they were before.
	variant := reflect.union_variant_type_info(node.derived)
	elem := variant.variant.(^reflect.Type_Info_Pointer).elem
	res := cast(^ast.Node)(mem.alloc(elem.size, elem.align, c.allocator) or_else panic("OOM"))
	mem.copy(res, (^rawptr)(&node.derived)^, elem.size)
	res.derived = node.derived
	(^rawptr)(&res.derived)^ = res
	res.pos.file = clone_path(node.pos.file, c)
	res.end.file = clone_path(node.end.file, c)
	return res
}

clone_calling_convention :: proc(cc: ast.Proc_Calling_Convention, c: ^Clone_Context) -> ast.Proc_Calling_Convention {
	if cc == nil {
		return nil
	}

	switch v in cc {
	case string:
		return intern_string(v, c)
	case ast.Proc_Calling_Convention_Extra:
		return v
	}
	return nil
}
