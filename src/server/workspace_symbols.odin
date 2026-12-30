package server

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "src:common"
import "src:spall"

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
					if common.path_subtree_is_excluded(dir, common.config.profile.exclude_path[:]) {
						os.walker_skip_dir(&w)
					}
					if common.path_is_excluded(dir, common.config.profile.exclude_path[:]) {
						continue
					}
					append(&pkgs, dir)
				}
			}

			_pkg: for pkg in pkgs {
				matches, err := filepath.glob(fmt.tprintf("%v/*.odin", pkg), context.temp_allocator)

				if len(matches) == 0 {
					continue
				}

				if common.path_is_excluded(pkg, common.config.profile.exclude_path[:]) {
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
