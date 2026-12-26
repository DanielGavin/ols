package tests

import "core:os"
import "core:strings"
import "core:path/filepath"
import "core:testing"

import "src:common"

@(test)
test_path_exclusions_matches :: proc(t: ^testing.T) {

	path :: proc(src: string) -> string {
		out := src
		when filepath.SEPARATOR_STRING != "/" {
			out, _ = strings.replace_all(src, "/", filepath.SEPARATOR_STRING, context.temp_allocator)
		}
		return out
	}

	testing.expect(t, common.path_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees")}),
		"Literal matches base",
	)
	testing.expect(t, !common.path_is_excluded(
		path("/project/.worktrees/feature/src"), {path("/project/.worktrees")}),
		"Literal matches descendants",
	)
	testing.expect(t, !common.path_subtree_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees")}),
		"Literal excludes subtree",
	)

	testing.expect(t, common.path_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/**")}),
		"Double-star aliases literal base",
	)
	testing.expect(t, common.path_is_excluded(
		path("/project/.worktrees/feature/src"), {path("/project/.worktrees/**")}),
		"Double-star alias matches descendants",
	)
	testing.expect(t, common.path_subtree_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/**")}),
		"Double-star alias excludes subtree",
	)

	testing.expect(t, !common.path_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/*")}),
		"Single-star does not match base",
	)
	testing.expect(t, common.path_is_excluded(
		path("/project/.worktrees/feature/src"), {path("/project/.worktrees/*")}),
		"Single-star matches descendants",
	)
	testing.expect(t, common.path_is_excluded(
		path("/project/.worktrees/feature/src/internal"), {path("/project/.worktrees/*")}),
		"Single-star matches nested descendants",
	)
	testing.expect(t, common.path_subtree_is_excluded(
		path("/project/.worktrees"), {path("/project/.worktrees/*")}),
		"Single-star skips walking children",
	)

	testing.expect(t, !common.path_is_excluded(
		path("/project/.worktrees-ols"), {path("/project/.worktrees")}),
		"Sibling with similar name")
	testing.expect(t, !common.path_is_excluded(
		path("/project/src/.worktrees"), {path("/project/.worktrees")}),
		"Different path")

	testing.expect(t, !common.path_is_excluded("foo", {}), "Everything allowed")
}

@(test)
test_path_exclusions_search_for_odin_files :: proc(t: ^testing.T) {

	root, err := os.make_directory_temp("", "ols-references-*", context.temp_allocator)
	assert(err == nil)
	defer os.remove_all(root)

	root, err = os.get_absolute_path(root, context.temp_allocator)
	assert(err == nil)

	excluded_dir, dir_err := filepath.join({root, "excluded"}, context.temp_allocator)
	assert(dir_err == nil)
	assert(os.make_directory(excluded_dir) == nil)

	excluded_source := ```
	package test
	excluded :: proc() {}
	```
	excluded_file, file_err := filepath.join({excluded_dir, "excluded.odin"}, context.temp_allocator)
	assert(file_err == nil)
	assert(os.write_entire_file(excluded_file, excluded_source) == nil)

	workspace_uri := common.create_uri(root, context.temp_allocator)
	workspace_folders := make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&workspace_folders, {name = "references-test", uri = workspace_uri.uri})

	exclude_paths := make([dynamic]string, context.temp_allocator)
	excluded_subtree := strings.concatenate({excluded_dir, "/**"}, context.temp_allocator)
	append(&exclude_paths, excluded_subtree)

	workspace_files := make([dynamic]string, context.temp_allocator)
	common.search_for_odin_files(root, "test/main.odin", &workspace_files, exclude_paths[:])
	found_excluded := false
	for path in workspace_files {
		found_excluded ||= strings.has_suffix(path, "excluded.odin")
	}
	testing.expect(t, !found_excluded)
}
