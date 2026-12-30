package common

import "core:path/filepath"
import "core:slice"
import "core:strings"

normalize_path_for_exclusion :: proc(path: string) -> string {
	native, _ := filepath.replace_separators(path, filepath.SEPARATOR, context.temp_allocator)
	return strings.to_lower(strings.trim_right(native, "/\\"), context.temp_allocator)
}

path_exclusion_base :: proc(exclude_path: string) -> (base: string, mode: bit_set[enum {Self, Descendants}]) {
	pattern := normalize_path_for_exclusion(exclude_path)

	if strings.has_suffix(pattern, filepath.SEPARATOR_STRING+"**") {
		return pattern[:len(pattern)-3], {.Self, .Descendants}
	}

	if strings.has_suffix(pattern, filepath.SEPARATOR_STRING+"*") {
		return pattern[:len(pattern)-2], {.Descendants}
	}

	return pattern, {.Self}
}

path_is_descendant :: proc(path, base: string) -> bool {
	return strings.has_prefix(path, base) &&
	       len(path) > len(base) &&
	       path[len(base)] == filepath.SEPARATOR
}

path_has_component :: proc(path: string, components: []string) -> bool {
	for it := path; component in strings.split_iterator(&it, filepath.SEPARATOR_STRING) {
		if slice.contains(components, component) {
			return true
		}
	}
	return false
}

dir_blacklist :: []string{"node_modules", ".git"}

path_is_excluded :: proc(path: string, exclude_paths: []string) -> bool {
	path := normalize_path_for_exclusion(path)

	if path_has_component(path, dir_blacklist) {
		return true
	}

	for exclude_path in exclude_paths {
		base, mode := path_exclusion_base(exclude_path)
		if base == "" do continue

		if .Self in mode && path == base {
			return true
		}
		if .Descendants in mode && path_is_descendant(path, base) {
			return true
		}
	}

	return false
}

path_subtree_is_excluded :: proc(path: string, exclude_paths: []string) -> bool {
	path := normalize_path_for_exclusion(path)

	if path_has_component(path, dir_blacklist) {
		return true
	}

	for exclude_path in exclude_paths {
		base, mode := path_exclusion_base(exclude_path)
		if base == "" do continue

		if .Descendants in mode && (path == base || path_is_descendant(path, base)) {
			return true
		}
	}

	return false
}
