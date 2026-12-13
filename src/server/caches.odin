package server

import "src:common"

import "base:runtime"

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

BuildCache :: struct {
	loaded_pkgs: map[string]PackageCacheInfo,
	pkg_aliases: map[string][dynamic]string,
}

PackageCacheInfo :: struct {
	timestamp: time.Time,
}

@(thread_local)
build_cache: ^BuildCache

build_cache_ensure :: proc() {
	if build_cache == nil {
		build_cache = new(BuildCache, runtime.heap_allocator())
	}
}


clear_all_package_aliases :: proc() {
	for collection_name, alias_array in build_cache.pkg_aliases {
		for alias in alias_array {
			delete(alias)
		}
		delete(alias_array)
	}

	clear(&build_cache.pkg_aliases)
}

//Go through all the collections to find all the possible packages that exists
find_all_package_aliases :: proc(config: ^common.Config) {
	for k, v in config.collections {
		pkgs := make([dynamic]string, context.temp_allocator)
		append_packages(
			v,
			&pkgs,
			{},
			context.temp_allocator,
			skip_hidden = config.enable_auto_import_skip_hidden_paths,
		)

		resolved_collection := ""
		if resolved, err := filepath.abs(v, context.temp_allocator); err == nil {
			resolved_collection = resolved
		}

		for pkg in pkgs {
			if pkg, ok := relative_package_path(v, resolved_collection, pkg); ok {
				forward_pkg, _ := filepath.replace_separators(pkg, '/', context.temp_allocator)
				if k not_in build_cache.pkg_aliases {
					build_cache.pkg_aliases[k] = make([dynamic]string)
				}

				aliases := &build_cache.pkg_aliases[k]

				append(aliases, strings.clone(forward_pkg))
			}
		}
	}
}

relative_package_path :: proc(
	collection_path: string,
	resolved_collection_path: string,
	pkg: string,
	allocator := context.temp_allocator,
) -> (string, bool) {
	if rel, err := filepath.rel(collection_path, pkg, allocator); err == .None {
		if !is_escaping_relative_path(rel) {
			return rel, true
		}
	}

	if resolved_collection_path != "" {
		if rel, err := filepath.rel(resolved_collection_path, pkg, allocator); err == .None {
			if !is_escaping_relative_path(rel) {
				return rel, true
			}
		}
	}

	return "", false
}

is_escaping_relative_path :: proc(rel: string) -> bool {
	if rel == ".." {
		return true
	}

	if strings.has_prefix(rel, "../") {
		return true
	}

	when ODIN_OS == .Windows {
		if strings.has_prefix(rel, "..\\") {
			return true
		}
	}

	return false
}

refresh_package_aliases_if_hidden_paths_changed :: proc(
	previous_value: bool,
	config: ^common.Config,
) -> bool {
	if previous_value == config.enable_auto_import_skip_hidden_paths {
		return false
	}

	clear_all_package_aliases()
	find_all_package_aliases(config)

	return true
}
