package server

import "base:runtime"

import "core:math/bits"
import "core:mem"
import "core:reflect"
import "core:strconv"
import "core:unicode/utf8"

Marshal_Data_Error :: enum {
	None,
	Unsupported_Type,
}

// Writes the value as compact JSON, with ", " between items and ": " after keys (the format clients have always received).
marshal_json :: proc(buffer: ^[dynamic]u8, value: any) -> Marshal_Data_Error {
	if value == nil {
		append_text(buffer, "null")
		return .None
	}

	return marshal_value(buffer, value.data, value.id)
}

marshal_value :: proc(buffer: ^[dynamic]u8, data: rawptr, id: typeid) -> Marshal_Data_Error {
	info := runtime.type_info_base(type_info_of(id))

	#partial switch variant in info.variant {
	case ^runtime.Type_Info_Integer:
		write_integer(buffer, data, variant, info.size)

	case ^runtime.Type_Info_Rune:
		r := (^rune)(data)^
		buf: [4]u8
		encoded, width := utf8.encode_rune(r)
		copy(buf[:], encoded[:width])
		write_quoted_string(buffer, string(buf[:width]))

	case ^runtime.Type_Info_Float:
		write_float(buffer, data, info.size)

	case ^runtime.Type_Info_Complex:
		part_size := info.size / 2
		append_byte(buffer, '[')
		write_float(buffer, data, part_size)
		append_text(buffer, ", ")
		write_float(buffer, rawptr(uintptr(data) + uintptr(part_size)), part_size)
		append_byte(buffer, ']')

	case ^runtime.Type_Info_String:
		text: string
		if variant.is_cstring {
			text = string((^cstring)(data)^)
		} else {
			text = (^string)(data)^
		}
		write_quoted_string(buffer, text)

	case ^runtime.Type_Info_Boolean:
		if read_unsigned(data, info.size) != 0 {
			append_text(buffer, "true")
		} else {
			append_text(buffer, "false")
		}

	case ^runtime.Type_Info_Array:
		return write_array(buffer, data, variant.count, variant.elem, variant.elem_size)

	case ^runtime.Type_Info_Enumerated_Array:
		return write_array(buffer, data, variant.count, variant.elem, variant.elem_size)

	case ^runtime.Type_Info_Dynamic_Array:
		array := (^mem.Raw_Dynamic_Array)(data)
		return write_array(buffer, array.data, array.len, variant.elem, variant.elem_size)

	case ^runtime.Type_Info_Slice:
		slice := (^mem.Raw_Slice)(data)
		return write_array(buffer, slice.data, slice.len, variant.elem, variant.elem_size)

	case ^runtime.Type_Info_Map:
		return write_map(buffer, data, variant)

	case ^runtime.Type_Info_Struct:
		return write_struct(buffer, data, variant)

	case ^runtime.Type_Info_Union:
		if data == nil {
			append_text(buffer, "null")
			return .None
		}
		tag := read_unsigned(rawptr(uintptr(data) + variant.tag_offset), variant.tag_type.size)
		if tag == 0 {
			append_text(buffer, "null")
			return .None
		}
		return marshal_value(buffer, data, variant.variants[tag - 1].id)

	case ^runtime.Type_Info_Enum:
		base := runtime.type_info_base(variant.base)
		base_integer := base.variant.(^runtime.Type_Info_Integer)
		write_integer(buffer, data, base_integer, base.size)

	case:
		return .Unsupported_Type
	}

	return .None
}

write_struct :: proc(buffer: ^[dynamic]u8, data: rawptr, info: ^runtime.Type_Info_Struct) -> Marshal_Data_Error {
	append_byte(buffer, '{')

	written := 0
	for name, i in info.names[0:info.field_count] {
		field_data := rawptr(uintptr(data) + info.offsets[i])
		field_info := runtime.type_info_base(info.types[i])

		if _, is_union := field_info.variant.(^runtime.Type_Info_Union); is_union && name != "result" {
			if bytes_are_zero(field_data, field_info.size) {
				continue
			}
		}

		if written > 0 {
			append_text(buffer, ", ")
		}
		written += 1

		json_name := string(reflect.struct_tag_get(auto_cast info.tags[i], "json"))
		if json_name == "" {
			json_name = name
		}
		write_quoted_string(buffer, json_name)
		append_text(buffer, ": ")

		if err := marshal_value(buffer, field_data, info.types[i].id); err != .None {
			return err
		}
	}

	append_byte(buffer, '}')
	return .None
}

write_map :: proc(buffer: ^[dynamic]u8, data: rawptr, info: ^runtime.Type_Info_Map) -> Marshal_Data_Error {
	append_byte(buffer, '{')

	m := (^mem.Raw_Map)(data)
	if m != nil {
		if info.map_info == nil {
			return .Unsupported_Type
		}

		key_info := runtime.type_info_base(info.key)
		if _, is_string := key_info.variant.(^runtime.Type_Info_String); !is_string {
			return .Unsupported_Type
		}

		map_cap := uintptr(runtime.map_cap(m^))
		ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(m^, info.map_info)

		written := 0
		for bucket_index in 0 ..< map_cap {
			if !runtime.map_hash_is_valid(hs[bucket_index]) {
				continue
			}

			key := rawptr(runtime.map_cell_index_dynamic(ks, info.map_info.ks, bucket_index))
			value := rawptr(runtime.map_cell_index_dynamic(vs, info.map_info.vs, bucket_index))

			if written > 0 {
				append_text(buffer, ", ")
			}
			written += 1

			write_quoted_string(buffer, (^string)(key)^)
			append_text(buffer, ": ")
			if err := marshal_value(buffer, value, info.value.id); err != .None {
				return err
			}
		}
	}

	append_byte(buffer, '}')
	return .None
}

TWO_DIGIT_PAIRS :: "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"

write_u32_array :: proc(buffer: ^[dynamic]u8, values: [^]u32, count: int) {
	// Max 10 digits + ", " per u32, plus '[' and ']'.
	needed := len(buffer) + count * 12 + 2
	if cap(buffer) < needed {
		reserve(buffer, needed)
	}

	raw := (^mem.Raw_Dynamic_Array)(buffer)
	out := cast([^]u8)raw.data
	cursor := raw.len
	out[cursor] = '['
	cursor += 1

	two_digit_pairs: string = TWO_DIGIT_PAIRS
	pairs := raw_data(two_digit_pairs)
	for i in 0 ..< count {
		if i > 0 {
			out[cursor] = ','
			out[cursor + 1] = ' '
			cursor += 2
		}

		value := values[i]
		if value < 10 {
			out[cursor] = '0' + u8(value)
			cursor += 1
		} else if value < 100 {
			pair := value * 2
			out[cursor] = pairs[pair]
			out[cursor + 1] = pairs[pair + 1]
			cursor += 2
		} else if value < 10000 {
			high := value / 100
			low := (value % 100) * 2
			if high < 10 {
				out[cursor] = '0' + u8(high)
				cursor += 1
			} else {
				high_pair := high * 2
				out[cursor] = pairs[high_pair]
				out[cursor + 1] = pairs[high_pair + 1]
				cursor += 2
			}
			out[cursor] = pairs[low]
			out[cursor + 1] = pairs[low + 1]
			cursor += 2
		} else {
			digits: [10]u8
			start := len(digits)
			remaining := value
			for remaining >= 100 {
				pair := (remaining % 100) * 2
				remaining /= 100
				start -= 2
				digits[start] = pairs[pair]
				digits[start + 1] = pairs[pair + 1]
			}
			if remaining < 10 {
				start -= 1
				digits[start] = '0' + u8(remaining)
			} else {
				pair := remaining * 2
				start -= 2
				digits[start] = pairs[pair]
				digits[start + 1] = pairs[pair + 1]
			}
			digit_len := len(digits) - start
			mem.copy(out[cursor:], &digits[start], digit_len)
			cursor += digit_len
		}
	}

	out[cursor] = ']'
	cursor += 1
	raw.len = cursor
}

write_array :: proc(
	buffer: ^[dynamic]u8,
	data: rawptr,
	count: int,
	elem: ^runtime.Type_Info,
	elem_size: int,
) -> Marshal_Data_Error {
	elem_info := runtime.type_info_base(elem)
	if integer_info, is_integer := elem_info.variant.(^runtime.Type_Info_Integer); is_integer {
		if elem_info.size == 4 && !integer_info.signed && !integer_needs_byte_swap(integer_info) {
			write_u32_array(buffer, cast([^]u32)data, count)
			return .None
		}
		append_byte(buffer, '[')
		for i in 0 ..< count {
			if i > 0 {
				append_text(buffer, ", ")
			}
			write_integer(buffer, rawptr(uintptr(data) + uintptr(i * elem_size)), integer_info, elem_info.size)
		}
		append_byte(buffer, ']')
		return .None
	}

	append_byte(buffer, '[')
	for i in 0 ..< count {
		if i > 0 {
			append_text(buffer, ", ")
		}
		if err := marshal_value(buffer, rawptr(uintptr(data) + uintptr(i * elem_size)), elem.id); err != .None {
			return err
		}
	}

	append_byte(buffer, ']')
	return .None
}

write_integer :: proc(buffer: ^[dynamic]u8, data: rawptr, info: ^runtime.Type_Info_Integer, size: int) {
	if size > 8 {
		digits: [40]u8
		value := (^u128)(data)^
		text := strconv.write_bits_128(digits[:], value, 10, info.signed, 8 * size, "0123456789", nil)
		append_text(buffer, text)
		return
	}

	raw := read_unsigned(data, size)
	if integer_needs_byte_swap(info) {
		raw = byte_swap_size(raw, size)
	}

	if info.signed {
		shift := u64(64 - 8 * size)
		value := i64(raw << shift) >> shift
		append_signed(buffer, value)
	} else {
		append_unsigned(buffer, raw)
	}
}

write_float :: proc(buffer: ^[dynamic]u8, data: rawptr, size: int) {
	buf: [386]u8
	value: f64
	switch size {
	case 2:
		value = f64((^f16)(data)^)
	case 4:
		value = f64((^f32)(data)^)
	case 8:
		value = (^f64)(data)^
	}
	text, _ := strconv.write_float(buf[:], value, 'f', 2 * size, 8 * size)
	append_text(buffer, text)
}

append_unsigned :: proc(buffer: ^[dynamic]u8, value: u64) {
	digits: [20]u8
	start := len(digits)
	remaining := value
	for {
		start -= 1
		digits[start] = '0' + u8(remaining % 10)
		remaining /= 10
		if remaining == 0 {
			break
		}
	}
	append_text(buffer, string(digits[start:]))
}

append_signed :: proc(buffer: ^[dynamic]u8, value: i64) {
	if value < 0 {
		append_byte(buffer, '-')
		append_unsigned(buffer, u64(-(value + 1)) + 1)
	} else {
		append_unsigned(buffer, u64(value))
	}
}

// Writes a JSON string. Printable ASCII strings take a single bulk copy with no per-character appends.
write_quoted_string :: proc(buffer: ^[dynamic]u8, text: string) {
	needed := len(buffer) + len(text) + 2
	if cap(buffer) < needed {
		reserve(buffer, needed)
	}

	fast_end := 0
	for fast_end < len(text) {
		c := text[fast_end]
		if c < 0x20 || c >= 0x7f || c == '"' || c == '\\' {
			break
		}
		fast_end += 1
	}

	if fast_end == len(text) {
		raw := (^mem.Raw_Dynamic_Array)(buffer)
		out := cast([^]u8)raw.data
		cursor := raw.len
		out[cursor] = '"'
		cursor += 1
		if len(text) > 0 {
			mem.copy(out[cursor:], raw_data(text), len(text))
			cursor += len(text)
		}
		out[cursor] = '"'
		raw.len = cursor + 1
		return
	}

	append_byte(buffer, '"')
	append_text(buffer, text[:fast_end])

	run_start := fast_end
	i := fast_end
	for i < len(text) {
		c := text[i]

		if c < utf8.RUNE_SELF {
			if c >= 0x20 && c != 0x7f && c != '"' && c != '\\' {
				i += 1
				continue
			}

			append_text(buffer, text[run_start:i])
			write_escaped_rune(buffer, rune(c))
			i += 1
			run_start = i
			continue
		}

		r, width := utf8.decode_rune_in_string(text[i:])
		if width == 1 && r == utf8.RUNE_ERROR {
			append_text(buffer, text[run_start:i])
			append_text(buffer, REPLACEMENT_CHARACTER_TEXT)
			i += 1
			run_start = i
			continue
		}

		if utf8.is_printable(r) {
			i += width
			continue
		}

		append_text(buffer, text[run_start:i])
		write_escaped_rune(buffer, r)
		i += width
		run_start = i
	}

	append_text(buffer, text[run_start:])
	append_byte(buffer, '"')
}

// Escapes a rune that cannot be copied as it is, the same way core:encoding/json does.
write_escaped_rune :: proc(buffer: ^[dynamic]u8, r: rune) {
	if r < 0 || r > utf8.MAX_RUNE || utf8.SURROGATE_MIN <= r && r <= utf8.SURROGATE_MAX {
		append_text(buffer, REPLACEMENT_CHARACTER_TEXT)
		return
	}

	if r == '"' || r == '\\' {
		append_byte(buffer, '\\')
		append_byte(buffer, u8(r))
		return
	}

	if utf8.is_printable(r) {
		encoded, width := utf8.encode_rune(r)
		append_text(buffer, string(encoded[:width]))
		return
	}

	if r < 0x20 {
		switch r {
		case '\b':
			append_text(buffer, `\b`)
		case '\f':
			append_text(buffer, `\f`)
		case '\n':
			append_text(buffer, `\n`)
		case '\r':
			append_text(buffer, `\r`)
		case '\t':
			append_text(buffer, `\t`)
		case:
			append_text(buffer, `\u00`)
			append_byte(buffer, hex_digits[r >> 4 & 0xf])
			append_byte(buffer, hex_digits[r & 0xf])
		}
		return
	}

	if r <= 0xffff {
		append_text(buffer, `\u`)
		for shift := 12; shift >= 0; shift -= 4 {
			append_byte(buffer, hex_digits[r >> uint(shift) & 0xf])
		}
		return
	}

	surrogate_high, surrogate_low := utf16_surrogate_pair(r)
	append_text(buffer, `\u`)
	for shift := 12; shift >= 0; shift -= 4 {
		append_byte(buffer, hex_digits[surrogate_high >> uint(shift) & 0xf])
	}
	append_text(buffer, `\u`)
	for shift := 12; shift >= 0; shift -= 4 {
		append_byte(buffer, hex_digits[surrogate_low >> uint(shift) & 0xf])
	}
}

hex_digits := "0123456789abcdef"

REPLACEMENT_CHARACTER_TEXT :: "\uFFFD"

utf16_surrogate_pair :: proc(r: rune) -> (u16, u16) {
	value := u32(r) - 0x10000
	high := u16(0xd800 + (value >> 10))
	low := u16(0xdc00 + (value & 0x3ff))
	return high, low
}

// Reads an integer or boolean of the given size as its raw bits, without sign extension.
read_unsigned :: proc(data: rawptr, size: int) -> u64 {
	switch size {
	case 1:
		return u64((^u8)(data)^)
	case 2:
		return u64((^u16)(data)^)
	case 4:
		return u64((^u32)(data)^)
	case 8:
		return (^u64)(data)^
	}
	return 0
}

byte_swap_size :: proc(raw: u64, size: int) -> u64 {
	switch size {
	case 2:
		return u64(bits.byte_swap(u16(raw)))
	case 4:
		return u64(bits.byte_swap(u32(raw)))
	case 8:
		return bits.byte_swap(raw)
	}
	return raw
}

integer_needs_byte_swap :: proc(info: ^runtime.Type_Info_Integer) -> bool {
	switch info.endianness {
	case .Platform:
		return false
	case .Little:
		return ODIN_ENDIAN != .Little
	case .Big:
		return ODIN_ENDIAN != .Big
	}
	return false
}

bytes_are_zero :: proc(data: rawptr, size: int) -> bool {
	bytes := ([^]u8)(data)
	for i in 0 ..< size {
		if bytes[i] != 0 {
			return false
		}
	}
	return true
}

append_byte :: proc(buffer: ^[dynamic]u8, value: u8) {
	append(buffer, value)
}

append_text :: proc(buffer: ^[dynamic]u8, text: string) {
	append(buffer, ..transmute([]u8)text)
}
