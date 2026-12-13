#+feature dynamic-literals
package server

import "base:runtime"
import "core:slice"

import "core:fmt"
import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "src:common"
import "src:spall"

platform_os: map[string]struct{} = {
	"windows" = {},
	"linux"   = {},
	"js"      = {},
	"freebsd" = {},
	"darwin"  = {},
	"wasm32"  = {},
	"openbsd" = {},
	"wasi"    = {},
	"wasm"    = {},
	"netbsd"  = {},
	"freebsd" = {},
}


os_enum_to_string: [runtime.Odin_OS_Type]string = {
	.Windows      = "windows",
	.Darwin       = "darwin",
	.Linux        = "linux",
	.FreeBSD      = "freebsd",
	.WASI         = "wasi",
	.JS           = "js",
	.Freestanding = "freestanding",
	.OpenBSD      = "openbsd",
	.NetBSD       = "netbsd",
	.Orca         = "orca",
	.Unknown      = "unknown",
}

os_string_to_enum: map[string]runtime.Odin_OS_Type = {
	"Windows"      = .Windows,
	"windows"      = .Windows,
	"Darwin"       = .Darwin,
	"darwin"       = .Darwin,
	"Linux"        = .Linux,
	"linux"        = .Linux,
	"Freebsd"      = .FreeBSD,
	"freebsd"      = .FreeBSD,
	"FreeBSD"      = .FreeBSD,
	"Wasi"         = .WASI,
	"wasi"         = .WASI,
	"WASI"         = .WASI,
	"Js"           = .JS,
	"js"           = .JS,
	"JS"           = .JS,
	"Freestanding" = .Freestanding,
	"freestanding" = .Freestanding,
	"Wasm"         = .JS,
	"wasm"         = .JS,
	"Openbsd"      = .OpenBSD,
	"openbsd"      = .OpenBSD,
	"OpenBSD"      = .OpenBSD,
	"Netbsd"       = .NetBSD,
	"netbsd"       = .NetBSD,
	"NetBSD"       = .NetBSD,
	"Orca"         = .Orca,
	"orca"         = .Orca,
	"Unknown"      = .Unknown,
	"unknown"      = .Unknown,
}

@(private = "file")
is_bsd_variant :: proc(name: string) -> bool {
	return(
		common.config.profile.os == os_enum_to_string[.FreeBSD] ||
		common.config.profile.os == os_enum_to_string[.OpenBSD] ||
		common.config.profile.os == os_enum_to_string[.NetBSD] \
	)
}

@(private = "file")
is_unix_variant :: proc(name: string) -> bool {
	return(
		common.config.profile.os == os_enum_to_string[.Linux] ||
		common.config.profile.os == os_enum_to_string[.Darwin] \
	)
}

skip_file :: proc(filename: string) -> bool {
	last_underscore_index := strings.last_index(filename, "_")
	last_dot_index := strings.last_index(filename, ".")

	if last_underscore_index + 1 < last_dot_index {
		name_between := filename[last_underscore_index + 1:last_dot_index]

		if name_between == "unix" {
			return !is_unix_variant(name_between)
		}

		if name_between == "bsd" {
			return !is_bsd_variant(name_between)
		}

		if _, ok := platform_os[name_between]; ok {
			return name_between != common.config.profile.os
		}
	}

	return false
}

// Finds all packages under the provided path by walking the file system
// and appends them to the provided dynamic array
append_packages :: proc(
	path: string,
	pkgs: ^[dynamic]string,
	skip: map[string]struct{},
	allocator := context.temp_allocator,
	skip_hidden := false,
) {
	if path in skip {
		return
	}

	seen := make(map[string]struct{}, context.temp_allocator)
	for pkg in pkgs {
		seen[pkg] = {}
	}

	w := os.walker_create(path)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if info.type == .Directory {
			if info.fullpath in skip || (skip_hidden && strings.has_prefix(info.name, ".")) {
				os.walker_skip_dir(&w)
			}
			continue
		}

		if filepath.ext(info.name) == ".odin" {
			dir := filepath.dir(info.fullpath)
			if dir not_in seen {
				seen[dir] = {}
				append(pkgs, strings.clone(dir, allocator))
			}
		}
	}
}

should_collect_file :: proc(file_tags: parser.File_Tags) -> bool {
	if file_tags.ignore {
		return false
	}

	if len(file_tags.build) > 0 {
		when_expr_map := make(map[string]When_Expr, context.temp_allocator)

		for key, value in common.config.profile.defines {
			when_expr_map[key] = resolve_when_ident(when_expr_map, value) or_continue
		}

		if when_expr, ok := resolve_when_ident(when_expr_map, "ODIN_OS"); ok {
			if s, ok := when_expr.(string); ok {
				if used_os, ok := os_string_to_enum[when_expr.(string)]; ok {
					found := false
					for tag in file_tags.build {
						if used_os in tag.os {
							found = true
							break
						}
					}
					if !found {
						return false
					}
				}
			}
		}
	}
	return true
}

// One source file of a package being loaded. The worker reads and parses it into its own arena;
// the main thread collects the result in package order and then frees the arena.
Parse_Job :: struct {
	task:         Pool_Task,
	fullpath:     string,
	uri:          common.Uri,
	arena:        virtual.Arena,
	file:         ast.File,
	content_hash: u64,
	read_error:   string,
	parsed:       bool,
	messages:     [dynamic]string,
}

// How many files per thread a batch parses ahead of the collection.
PARSE_WINDOW_PER_THREAD :: 2

parse_job_log_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {
	job := cast(^Parse_Job)context.user_ptr
	append(&job.messages, fmt.aprintf("%v %v %v", pos, msg, args, allocator = context.allocator))
}

// Runs on a worker thread. It must not touch the index or the thread local caches.
parse_job_run :: proc(job: ^Parse_Job) {
	_ = virtual.arena_init_growing(&job.arena, PARSE_ARENA_BLOCK_SIZE)
	arena_allocator := virtual.arena_allocator(&job.arena)

	data, read_err := os.read_entire_file(job.fullpath, arena_allocator)
	if read_err != nil {
		job.read_error = fmt.aprintf("%v", read_err, allocator = runtime.heap_allocator())
		return
	}
	job.content_hash = file_content_hash(string(data))
	job.messages = make([dynamic]string, arena_allocator)

	context.allocator = arena_allocator
	context.user_ptr = job

	p := parser.Parser {
		flags = {.Optional_Semicolons},
	}
	if !is_ols_builtin_file(job.fullpath) {
		p.err = parse_job_log_handler
		p.warn = parse_job_log_handler
	}

	dir := filepath.base(filepath.dir(job.fullpath))

	pkg := new(ast.Package)
	pkg.kind = .Normal
	pkg.fullpath = job.uri.path
	pkg.name = dir

	if dir == "runtime" || strings.contains(job.fullpath, "base/runtime") {
		pkg.kind = .Runtime
	}

	job.file = ast.File {
		fullpath = job.uri.path,
		src      = string(data),
		pkg      = pkg,
	}

	job.parsed = parse_file(&p, &job.file)
}

parse_job_task :: proc(task: ^Pool_Task) {
	job := cast(^Parse_Job)task
	parse_job_run(job)
}

// Collects a parsed file into the index on the main thread, then frees its arena.
parse_job_collect :: proc(job: ^Parse_Job) {
	for message in job.messages {
		log.warn(message)
	}

	if job.read_error != "" {
		log.errorf("failed to read entire file for indexing %v: %v", job.fullpath, job.read_error)
		delete(job.read_error, runtime.heap_allocator())
	} else if !job.parsed {
		if !is_ols_builtin_file(job.fullpath) {
			log.errorf("error in parse file for indexing %v", job.fullpath)
		}
	} else {
		collect_symbols(&indexer.index.collection, job.file, job.uri.uri)
		indexed_file_set_hash(&indexer.index.collection, job.uri.uri, job.content_hash)
	}

	virtual.arena_destroy(&job.arena)
}

Package_Files :: struct {
	pkg_name: string,
	files:    []string,
}

// Loads packages whose .odin file lists were already discovered by a directory walk.
try_build_packages_with_files :: proc(packages: []Package_Files) {
	spall.trace(#procedure)

	if len(packages) == 0 {
		return
	}
	if pool_task_current != nil {
		names := make([]string, len(packages), context.temp_allocator)
		for entry, i in packages {
			names[i] = entry.pkg_name
		}
		pool_task_note_missing_packages(names)
		return
	}

	batch_names := make(map[string]struct{}, len(packages), context.temp_allocator)
	jobs := make([dynamic]^Parse_Job, 0, len(packages) * 2, context.temp_allocator)

	for entry in packages {
		if entry.pkg_name in build_cache.loaded_pkgs || entry.pkg_name in batch_names {
			continue
		}
		batch_names[entry.pkg_name] = {}

		for fullpath in entry.files {
			if skip_file(filepath.base(fullpath)) {
				continue
			}

			job := new(Parse_Job, context.temp_allocator)
			job.task.run = parse_job_task
			job.fullpath = fullpath
			job.uri = common.create_uri(fullpath, context.temp_allocator)
			append(&jobs, job)
		}
	}

	if len(jobs) > 1 {
		collect_parse_jobs_parallel(jobs[:])
	} else {
		for job in jobs {
			parse_job_run(job)
			parse_job_collect(job)
		}
	}

	for pkg_name in batch_names {
		build_cache.loaded_pkgs[strings.clone(pkg_name, indexer.index.collection.allocator)] = PackageCacheInfo {
			timestamp = time.now(),
		}
	}
}

// Loads the packages that are not loaded yet. Files are read and parsed on the thread pool,
// a bounded window ahead of the collection, which runs in package order on this thread.
try_build_packages :: proc(pkg_names: []string) {
	spall.trace(#procedure)

	if pool_task_current != nil {
		pool_task_note_missing_packages(pkg_names)
		return
	}

	batch_names := make(map[string]struct{}, context.temp_allocator)
	jobs := make([dynamic]^Parse_Job, context.temp_allocator)

	for pkg_name in pkg_names {
		if pkg_name in build_cache.loaded_pkgs || pkg_name in batch_names {
			continue
		}

		matches, err := filepath.glob(fmt.tprintf("%v/*.odin", pkg_name), context.temp_allocator)
		if err != nil && err != .Not_Exist {
			log.errorf("Failed to glob %v for indexing package: %v", pkg_name, err)
			continue
		}
		batch_names[pkg_name] = {}

		for fullpath in matches {
			if skip_file(filepath.base(fullpath)) {
				continue
			}

			job := new(Parse_Job, context.temp_allocator)
			job.task.run = parse_job_task
			job.fullpath = fullpath
			job.uri = common.create_uri(fullpath, context.temp_allocator)
			append(&jobs, job)
		}
	}

	if len(jobs) > 1 {
		collect_parse_jobs_parallel(jobs[:])
	} else {
		for job in jobs {
			parse_job_run(job)
			parse_job_collect(job)
		}
	}

	for pkg_name in batch_names {
		build_cache.loaded_pkgs[strings.clone(pkg_name, indexer.index.collection.allocator)] = PackageCacheInfo {
			timestamp = time.now(),
		}
	}
}

collect_parse_jobs_parallel :: proc(jobs: []^Parse_Job) {
	if !pool_has_workers() {
		for job in jobs {
			parse_job_run(job)
			parse_job_collect(job)
		}
		return
	}

	window := PARSE_WINDOW_PER_THREAD * max(1, pool_worker_count())
	batches: [2]Pool_Batch
	task_lists: [2][dynamic]^Pool_Task
	task_lists[0] = make([dynamic]^Pool_Task, 0, window, context.temp_allocator)
	task_lists[1] = make([dynamic]^Pool_Task, 0, window, context.temp_allocator)

	ranges: [2][2]int
	has_batch: [2]bool

	submit_window :: proc(
		jobs: []^Parse_Job,
		start: int,
		window: int,
		batch: ^Pool_Batch,
		tasks: ^[dynamic]^Pool_Task,
		range: ^[2]int,
	) -> bool {
		if start >= len(jobs) {
			return false
		}
		end := min(start + window, len(jobs))
		clear(tasks)
		for i in start ..< end {
			append(tasks, &jobs[i].task)
		}
		range^ = {start, end}
		pool_submit_batch_async(batch, tasks[:])
		return true
	}

	next_start := 0
	slot := 0
	has_batch[0] = submit_window(jobs, next_start, window, &batches[0], &task_lists[0], &ranges[0])
	if has_batch[0] {
		next_start = ranges[0][1]
	}

	for has_batch[slot] {
		other := 1 - slot
		if next_start < len(jobs) {
			has_batch[other] = submit_window(jobs, next_start, window, &batches[other], &task_lists[other], &ranges[other])
			if has_batch[other] {
				next_start = ranges[other][1]
			}
		} else {
			has_batch[other] = false
		}

		pool_wait_batch(&batches[slot], task_lists[slot][:])
		for i in ranges[slot][0] ..< ranges[slot][1] {
			parse_job_collect(jobs[i])
		}
		has_batch[slot] = false
		slot = other
	}
}

try_build_package :: proc(pkg_name: string) {
	spall.trace(#procedure, pkg_name)

	try_build_packages({pkg_name})
}

remove_index_file :: proc(uri: common.Uri) -> common.Error {
	fullpath := uri.path

	when ODIN_OS == .Windows {
		fullpath, _ = filepath.replace_separators(fullpath, '/', context.temp_allocator)
	}

	corrected_uri := common.create_uri(fullpath, context.temp_allocator)
	invalidate_document_symbol_caches()
	indexed_file_remove(&indexer.index.collection, corrected_uri.uri)
	return .None
}

index_file :: proc(uri: common.Uri, text: string) -> common.Error {
	spall.trace(#procedure, uri.path)

	fullpath := uri.path

	when ODIN_OS == .Windows {
		correct := common.get_case_sensitive_path(fullpath, context.temp_allocator)
		fullpath, _ = filepath.replace_separators(correct, '/', context.temp_allocator)
	}

	corrected_uri := common.create_uri(fullpath, context.temp_allocator)
	content_hash := file_content_hash(text)
	if indexed, found := indexer.index.collection.files[corrected_uri.uri]; found && indexed.content_hash == content_hash {
		return .None
	}

	p := parser.Parser {
		flags = {.Optional_Semicolons},
	}
	if !is_ols_builtin_file(fullpath) {
		p.err = log_error_handler
		p.warn = log_warning_handler
	}

	dir := filepath.base(filepath.dir(fullpath))

	pkg := new(ast.Package, context.temp_allocator)
	pkg.kind = .Normal
	pkg.fullpath = fullpath
	pkg.name = dir

	if dir == "runtime" || strings.contains(fullpath, "base/runtime") {
		pkg.kind = .Runtime
	}

	file := ast.File {
		fullpath = fullpath,
		src      = text,
		pkg      = pkg,
	}

	if !parse_file(&p, &file, context.temp_allocator) || file.syntax_error_count > 0 {
		if !is_ols_builtin_file(fullpath) {
			log.errorf("error in parse file for indexing %v", fullpath)
		}
		return .None
	}

	invalidate_document_symbol_caches()
	indexed_file_remove(&indexer.index.collection, corrected_uri.uri)

	if ret := collect_symbols(&indexer.index.collection, file, corrected_uri.uri); ret != .None {
		log.errorf("failed to collect symbols on save %v", ret)
	}
	indexed_file_set_hash(&indexer.index.collection, corrected_uri.uri, content_hash)

	return .None
}


setup_index :: proc(builtin_path: string) {
	indexer_ensure()
	build_cache_ensure()
	build_cache.loaded_pkgs = make(map[string]PackageCacheInfo, 50)
	symbol_collection := make_symbol_collection(&common.config)
	indexer.index = make_memory_index(symbol_collection)

	try_build_package(builtin_path)
}

free_index :: proc() {
	spall.trace(#procedure)

	for k in build_cache.loaded_pkgs {
		delete(k, indexer.index.collection.allocator)
	}
	delete(build_cache.loaded_pkgs)
	delete_symbol_collection(indexer.index.collection)
	build_cache.pkg_aliases = {}
}

log_error_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {
	log.warnf("%v %v %v", pos, msg, args)
}

log_warning_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {
	log.warnf("%v %v %v", pos, msg, args)
}

