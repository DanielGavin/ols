package server

import "src:common"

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
build_cache: BuildCache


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

		// The directory walker resolves the symlinks of the paths it returns, while the
		// collection path may still contain symlinks itself, e.g. `ODIN_ROOT/core` being
		// a link to the actual core library. Resolving the collection root the same way
		// keeps the relative path of a package inside of the collection.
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

/*
	Computes the path of a package relative to the collection it belongs to.

	`collection_path` is the path of the collection as it was configured and
	`resolved_collection_path` is the same path with all of its symlinks resolved,
	which is empty if it could not be resolved.

	Returns false if the package does not live inside of the collection, as it
	cannot be imported with a collection relative path in that case.
*/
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

/*
	Returns whether the given relative path points outside of the directory it is
	relative to.
*/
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
