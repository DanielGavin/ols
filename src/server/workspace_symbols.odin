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

WorkspaceCache :: struct {
	time: time.Time,
	pkgs: [dynamic]string,
}

@(thread_local, private = "file")
cache: WorkspaceCache

workspace_package_excluded :: proc(pkg: string, excludes: []string) -> bool {
	for exclude_forward in excludes {
		if exclude_forward[len(exclude_forward) - 2:] == "**" {
			if strings.contains(pkg, exclude_forward[:len(exclude_forward) - 3]) {
				return true
			}
		} else if pkg == exclude_forward {
			return true
		}
	}
	return false
}

// Walks the workspace folders once, collects every directory's .odin files without extra globs,
// loads the packages that are not loaded yet in one batch, and keeps the list of packages in walk order.
workspace_packages_refresh :: proc() {
	for pkg in cache.pkgs {
		delete(pkg)
	}
	clear(&cache.pkgs)

	excludes := make([dynamic]string, 0, len(common.config.profile.exclude_path), context.temp_allocator)
	for exclude_path in common.config.profile.exclude_path {
		exclude_forward, _ := filepath.replace_separators(exclude_path, '/', context.temp_allocator)
		if exclude_forward[len(exclude_forward) - 2:] == "**" {
			append(&excludes, strings.to_lower(exclude_forward[:len(exclude_forward) - 3], context.temp_allocator))
		} else {
			append(&excludes, strings.to_lower(exclude_forward, context.temp_allocator))
		}
	}

	candidates := make([dynamic]string, 0, context.temp_allocator)
	candidate_seen := make(map[string]struct{}, 64, context.temp_allocator)
	dir_files := make(map[string][dynamic]string, 64, context.temp_allocator)

	add_candidate :: proc(candidates: ^[dynamic]string, seen: ^map[string]struct{}, dir: string) {
		if dir not_in seen^ {
			seen^[dir] = {}
			append(candidates, dir)
		}
	}

	for workspace in common.config.workspace_folders {
		uri := common.parse_uri(workspace.uri, context.temp_allocator) or_continue
		add_candidate(&candidates, &candidate_seen, uri.path)

		w := os.walker_create(uri.path)
		defer os.walker_destroy(&w)
		for info in os.walker_walk(&w) {
			if info.type == .Directory {
				dir, _ := filepath.replace_separators(info.fullpath, '/', context.temp_allocator)
				dir_name := filepath.base(dir)
				if slice.contains(dir_blacklist, dir_name) {
					os.walker_skip_dir(&w)
				} else {
					add_candidate(&candidates, &candidate_seen, dir)
				}
			} else if strings.has_suffix(info.name, ".odin") {
				fullpath, _ := filepath.replace_separators(info.fullpath, '/', context.temp_allocator)
				cloned_path := strings.clone(fullpath, context.temp_allocator)
				dir := filepath.dir(cloned_path)
				files := &dir_files[dir]
				if files == nil {
					dir_files[dir] = make([dynamic]string, 0, 4, context.temp_allocator)
					files = &dir_files[dir]
				}
				append(files, cloned_path)
			}
		}
	}

	pending_pkgs := make([dynamic]Package_Files, 0, context.temp_allocator)
	for pkg in candidates {
		lower_pkg := strings.to_lower(pkg, context.temp_allocator)
		if workspace_package_excluded(lower_pkg, excludes[:]) {
			continue
		}

		if pkg not_in build_cache.loaded_pkgs {
			files, has_files := dir_files[pkg]
			if !has_files || len(files) == 0 {
				continue
			}
			append(&pending_pkgs, Package_Files{pkg_name = pkg, files = files[:]})
		}
		append(&cache.pkgs, strings.clone(pkg, context.allocator))
	}

	try_build_packages_with_files(pending_pkgs[:])
}

get_workspace_symbols :: proc(query: string) -> (workspace_symbols: []WorkspaceSymbol, ok: bool) {
	spall.trace(#procedure, query)

	if time.since(cache.time) > 20 * time.Second {
		workspace_packages_refresh()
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
