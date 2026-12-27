package tests

import "core:strings"
import "core:path/filepath"
import "core:testing"
import "src:server"

@(test)
workspace_symbol_exclude_path_matches :: proc(t: ^testing.T) {

	path :: proc(src: string) -> string {
		out := src
		when filepath.SEPARATOR_STRING != "/" {
			out, _ = strings.replace_all(src, "/", filepath.SEPARATOR_STRING, context.temp_allocator)
		}
		return out
	}

	testing.expect(t, server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees")}),
		"Literal matches base",
	)
	testing.expect(t, !server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees/feature/src"), {path("/project/.worktrees")}),
		"Literal matches descendants",
	)
	testing.expect(t, !server.workspace_symbol_subtree_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees")}),
		"Literal excludes subtree",
	)

	testing.expect(t, server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/**")}),
		"Double-star aliases literal base",
	)
	testing.expect(t, server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees/feature/src"), {path("/project/.worktrees/**")}),
		"Double-star alias matches descendants",
	)
	testing.expect(t, server.workspace_symbol_subtree_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/**")}),
		"Double-star alias excludes subtree",
	)

	testing.expect(t, !server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/*")}),
		"Single-star does not match base",
	)
	testing.expect(t, server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees/feature/src"), {path("/project/.worktrees/*")}),
		"Single-star matches descendants",
	)
	testing.expect(t, server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees/feature/src/internal"), {path("/project/.worktrees/*")}),
		"Single-star matches nested descendants",
	)
	testing.expect(t, server.workspace_symbol_subtree_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/*")}),
		"Single-star skips walking children",
	)

	testing.expect(t, !server.workspace_symbol_path_is_excluded(
		path("/project/.worktrees-ols"), {path("/project/.worktrees")}),
		"Sibling with similar name")
	testing.expect(t, !server.workspace_symbol_path_is_excluded(
		path("/project/src/.worktrees"), {path("/project/.worktrees")}),
		"Different path")

	testing.expect(t, !server.workspace_symbol_path_is_excluded("foo", {}), "Everything allowed")
}
