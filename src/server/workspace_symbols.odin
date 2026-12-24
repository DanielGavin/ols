package server

import "core:slice"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "src:common"
import "src:spall"

dir_blacklist :: []string{"node_modules", ".git"}

normalize_workspace_symbol_path :: proc(path: string) -> string {
	native, _ := filepath.replace_separators(path, filepath.SEPARATOR, context.temp_allocator)
	return strings.to_lower(strings.trim_right(native, "/\\"), context.temp_allocator)
}

workspace_symbol_exclusion_base :: proc(
	exclude_path: string,
) -> (base: string, mode: bit_set[enum {Self, Descenants}]) {

	pattern := normalize_workspace_symbol_path(exclude_path)

	if strings.has_suffix(pattern, filepath.SEPARATOR_STRING+"**") {
		return pattern[:len(pattern)-3], {.Self, .Descenants}
	}

	if strings.has_suffix(pattern, filepath.SEPARATOR_STRING+"*") {
		return pattern[:len(pattern)-2], {.Descenants}
	}

	return pattern, {.Self}
}

workspace_symbol_path_is_descendant :: proc(path, base: string) -> bool {
	return strings.has_prefix(path, base) &&
	       len(path) > len(base) &&
	       path[len(base)] == filepath.SEPARATOR
}

// Check if this exact package path should be excluded
workspace_symbol_path_is_excluded :: proc(pkg: string, exclude_paths: []string) -> bool {
	pkg := pkg
	pkg = normalize_workspace_symbol_path(pkg)

	for exclude_path in exclude_paths {
		base, mode := workspace_symbol_exclusion_base(exclude_path)
		if base == "" do continue

		if .Self in mode && pkg == base {
			return true
		}
		if .Descenants in mode && workspace_symbol_path_is_descendant(pkg, base) {
			return true
		}
	}

	return false
}

// Check if walking below this directory can be skipped
workspace_symbol_subtree_is_excluded :: proc(pkg: string, exclude_paths: []string) -> bool {
	pkg := pkg
	pkg = normalize_workspace_symbol_path(pkg)

	for exclude_path in exclude_paths {
		base, mode := workspace_symbol_exclusion_base(exclude_path)
		if base == "" do continue

		if .Descenants in mode && (pkg == base || workspace_symbol_path_is_descendant(pkg, base)) {
			return true
		}
	}

	return false
}

WorkspaceCache :: struct {
	time: time.Time,
	pkgs: [dynamic]string,
}

@(thread_local, private = "file")
cache: WorkspaceCache

get_workspace_symbols :: proc(query: string) -> (workspace_symbols: []WorkspaceSymbol, ok: bool) {
	spall.trace(#procedure, query)

	if time.since(cache.time) > 20 * time.Second {
		for pkg in cache.pkgs {
			delete(pkg)
		}
		clear(&cache.pkgs)
		for workspace in common.config.workspace_folders {
			uri := common.parse_uri(workspace.uri, context.temp_allocator) or_return
			pkgs := make([dynamic]string, 0, context.temp_allocator)
			append(&pkgs, uri.path)

			w := os.walker_create(uri.path)
			defer os.walker_destroy(&w)
			for info in os.walker_walk(&w) {
				if info.type == .Directory {
					dir, _ := filepath.replace_separators(info.fullpath, '/', context.temp_allocator)
					if workspace_symbol_subtree_is_excluded(dir, common.config.profile.exclude_path[:]) {
						os.walker_skip_dir(&w)
					}
					if workspace_symbol_path_is_excluded(dir, common.config.profile.exclude_path[:]) {
						continue
					}
					dir_name := filepath.base(dir)
					if slice.contains(dir_blacklist, dir_name) {
						os.walker_skip_dir(&w)
					} else {
						append(&pkgs, dir)
					}
				}
			}

			_pkg: for pkg in pkgs {
				matches, err := filepath.glob(fmt.tprintf("%v/*.odin", pkg), context.temp_allocator)

				if len(matches) == 0 {
					continue
				}

				if workspace_symbol_path_is_excluded(pkg, common.config.profile.exclude_path[:]) {
					continue _pkg
				}

				try_build_package(pkg)
				append(&cache.pkgs, strings.clone(pkg, context.allocator))
			}
		}
		cache.time = time.now()
	}

	limit :: 100
	symbols := make([dynamic]WorkspaceSymbol, 0, limit, context.temp_allocator)
	if results, ok := fuzzy_search(query, cache.pkgs[:], "", resolve_fields = false, limit = limit); ok {
		for result in results {
			symbol := WorkspaceSymbol {
				name = result.symbol.name,
				location = {range = result.symbol.range, uri = result.symbol.uri},
				kind = symbol_kind_to_type(result.symbol.type),
			}

			append(&symbols, symbol)
		}
	}


	return symbols[:], true
}
