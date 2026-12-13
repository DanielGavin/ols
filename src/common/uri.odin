package common

import "base:runtime"

import "core:fmt"
import "core:mem"
import "core:path/filepath"
import "core:path/slashpath"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "src:spall"

Uri :: struct {
	uri:         string,
	path:        string,
}

//Note(Daniel, This is an extremely incomplete uri parser and for now ignores fragment and query and only handles file schema)
parse_uri :: proc(value: string, allocator: mem.Allocator) -> (Uri, bool) {
	uri: Uri
	starts := "file:///"

	start_index := len(starts)
	if !starts_with(value, starts) {
		return {}, false
	}

	when ODIN_OS != .Windows {
		start_index -= 1
	}

	return create_uri(value[start_index:], allocator), true
}

//Note(Daniel, Again some really incomplete and scuffed uri writer)
create_uri :: proc(path: string, allocator: mem.Allocator) -> Uri {

	spall.trace(#procedure, path)

	when ODIN_OS == .Windows && !ODIN_TEST {
		URI_PREFIX :: "file:///"
	} else {
		URI_PREFIX :: "file://"
	}

	// Most paths need neither separator replacement nor percent encoding, so the uri is just a prefixed copy
	needs_slow_path := false
	for i in 0 ..< len(path) {
		char := path[i]
		if char > 127 || char == ':' || char == ' ' || char == '%' || char == '\\' {
			needs_slow_path = true
			break
		}
	}

	if !needs_slow_path {
		buffer := make([]u8, len(URI_PREFIX) + len(path), allocator)
		copy(buffer, URI_PREFIX)
		copy(buffer[len(URI_PREFIX):], path)

		uri: Uri
		uri.uri = string(buffer)
		when ODIN_OS == .Windows {
			uri.path = uri_to_path(uri.uri, allocator)
		} else {
			uri.path = strings.clone(path, allocator)
		}
		return uri
	}

	path_forward, _ := filepath.replace_separators(path, '/', context.temp_allocator)

	builder := strings.builder_make(allocator)

	strings.write_string(&builder, URI_PREFIX)
	strings.write_string(&builder, encode_percent(path_forward, context.temp_allocator))

	uri: Uri

	uri.uri = strings.to_string(builder)
	// this seems kind of stupid but it's to ensure all there's no '%' encoded characters in the path
	uri.path = uri_to_path(uri.uri, allocator)

	return uri
}

File_Info :: struct {
	path: string,
	uri:  string,
	// directory of the file, which is how packages are named
	pkg:  string,
}

FILE_INFO_RECENT_COUNT :: 16

@(thread_local)
file_info_table: map[string]^File_Info
@(thread_local)
file_info_recent: [FILE_INFO_RECENT_COUNT]^File_Info

// Interned uri and package of a file path. The result lives for the rest of the program, so the
// resolver can hand out these strings without building them again for every symbol.
file_info :: proc(path: string) -> ^File_Info {
	slot := (uintptr(raw_data(path)) >> 4 ~ uintptr(len(path))) % FILE_INFO_RECENT_COUNT

	recent := file_info_recent[slot]
	if recent != nil && ((raw_data(recent.path) == raw_data(path) && len(recent.path) == len(path)) || recent.path == path) {
		return recent
	}

	if info, found := file_info_table[path]; found {
		file_info_recent[slot] = info
		return info
	}

	allocator := runtime.heap_allocator()
	if file_info_table == nil {
		file_info_table = make(map[string]^File_Info, 256, allocator)
	}

	info := new(File_Info, allocator)
	info.path = strings.clone(path, allocator)
	info.uri = create_uri(path, allocator).uri

	slashed, _ := filepath.replace_separators(path, '/', context.temp_allocator)
	info.pkg = slashpath.dir(slashed, allocator)

	file_info_table[info.path] = info
	file_info_recent[slot] = info

	return info
}

file_uri :: proc(path: string) -> string {
	return file_info(path).uri
}

file_package :: proc(path: string) -> string {
	return file_info(path).pkg
}

uri_to_path :: proc(uri: string, allocator: mem.Allocator) -> string {
	path := strings.trim_prefix(uri, "file://")
	if strings.index_byte(path, '%') >= 0 {
		path = decode_percent(path, context.temp_allocator) or_else path
	}
	when ODIN_OS == .Windows {
		// file:///C:/foo -> /C:/foo after trim, strip leading /
		path = strings.trim_prefix(path, "/")
	}
	return strings.clone(path, allocator)
}

delete_uri :: proc(uri: Uri, allocator := context.allocator, loc := #caller_location) {
	delete(uri.uri, allocator, loc)
	delete(uri.path, allocator, loc)
}

encode_percent :: proc(value: string, allocator: mem.Allocator) -> string {
	builder := strings.builder_make(allocator)

	data := transmute([]u8)value
	index: int

	for index < len(value) {
		r, w := utf8.decode_rune(data[index:])

		if r > 127 || r == ':' || r == ' ' {
			for i := 0; i < w; i += 1 {
				strings.write_string(
					&builder,
					strings.concatenate({"%", fmt.tprintf("%X", data[index + i])}, context.temp_allocator),
				)
			}
		} else {
			strings.write_byte(&builder, data[index])
		}

		index += w
	}

	return strings.to_string(builder)
}

@(private)
starts_with :: proc(value: string, starts_with: string) -> bool {
	if len(value) < len(starts_with) {
		return false
	}

	for i := 0; i < len(starts_with); i += 1 {
		if value[i] != starts_with[i] {
			return false
		}
	}

	return true
}

@(private)
decode_percent :: proc(value: string, allocator: mem.Allocator) -> (string, bool) {
	builder := strings.builder_make(allocator)

	for i := 0; i < len(value); i += 1 {
		if value[i] == '%' {
			if i + 2 < len(value) {
				v, ok := strconv.parse_i64_of_base(value[i + 1:i + 3], 16)

				if !ok {
					strings.builder_destroy(&builder)
					return "", false
				}

				strings.write_byte(&builder, cast(byte)v)

				i += 2
			} else {
				strings.builder_destroy(&builder)
				return "", false
			}
		} else {
			strings.write_byte(&builder, value[i])
		}
	}

	return strings.to_string(builder), true
}
