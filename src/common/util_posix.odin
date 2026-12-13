#+build darwin, linux, freebsd, openbsd, netbsd
package common

import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private = "file")
fast_path_to_cstring :: proc(path: string, stack_buf: ^[1024]u8) -> cstring {
	if len(path) < len(stack_buf) {
		mem.copy(&stack_buf[0], raw_data(path), len(path))
		stack_buf[len(path)] = 0
		return cstring(&stack_buf[0])
	}
	return strings.clone_to_cstring(path, context.temp_allocator)
}

fast_stat_dir_mtime :: proc(path: string) -> (i64, bool) {
	buf: [1024]u8
	cname := fast_path_to_cstring(path, &buf)
	st: posix.stat_t
	if posix.stat(cname, &st) != .OK {
		return 0, false
	}
	if !posix.S_ISDIR(st.st_mode) {
		return 0, false
	}
	return i64(st.st_mtim.tv_sec) * 1_000_000_000 + i64(st.st_mtim.tv_nsec), true
}

fast_lstat_file :: proc(path: string) -> (size: i64, mtime: i64, is_link: bool, ok: bool) {
	buf: [1024]u8
	cname := fast_path_to_cstring(path, &buf)
	st: posix.stat_t
	if posix.lstat(cname, &st) != .OK {
		return 0, 0, false, false
	}
	mtime = i64(st.st_mtim.tv_sec) * 1_000_000_000 + i64(st.st_mtim.tv_nsec)
	return i64(st.st_size), mtime, posix.S_ISLNK(st.st_mode), true
}
