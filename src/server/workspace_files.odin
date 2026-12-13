package server

import "base:runtime"

import "core:log"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:os"
import path "core:path/slashpath"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "src:common"

WORKSPACE_DOCUMENT_BYTE_BUDGET :: 16 * 1024 * 1024

// Files changed outside the editor are seen by the next request after at most this long. Watcher
// events, saves and document opens or closes make the next request walk the workspace at once.
WORKSPACE_REVALIDATE_INTERVAL :: time.Second

// Per workspace file facts that let find-references skip files without reading them.
// Refreshed by the workspace walk when the size or modification time changed.
Workspace_File :: struct {
	fullpath:          string,
	size:              i64,
	modification_time: i64,
	is_link:           bool,
	scanned:           bool,
	word_hashes:       []u32, // sorted and unique hashes of every word in the file, comments and strings included
	imports:           []string, // import paths as written, quotes included
	unknown_import:    bool, // an `import` whose path could not be read: the file may import anything
	parse_failed:      bool,
	document:          ^Workspace_Document,
	seen_generation:   int,
	dir:               string, // directory of the file, as the parser names its package
	import_names:      []string, // packages the imports resolve to, valid while names_generation matches the cache
	names_generation:  int,
}

// A parsed workspace file, kept between requests until its file changes or the byte budget evicts it.
Workspace_Document :: struct {
	arena:      virtual.Arena,
	document:   Document,
	file:       ^Workspace_File,
	decl_words: [][]u32, // per top-level declaration: sorted unique word hashes of its source; nil when unusable
	bytes:      int,
	last_used:  int,
}

Workspace_Dir :: struct {
	fullpath:          string,
	modification_time: i64,
}

Workspace_File_Cache :: struct {
	files:                  map[string]^Workspace_File,
	order:                  [dynamic]^Workspace_File, // the files of the last walk, in walk order
	dirs:                   [dynamic]Workspace_Dir, // non-excluded directories of the last walk (posix fast revalidate)
	walk_generation:        int,
	walked:                 bool,
	walked_epoch:           int,
	walked_at:              time.Tick,
	walk_key:               string,
	generation:             int,
	documents_bytes:        int,
	collections:            map[string]string,
	collections_generation: int,
}

// Each thread that searches has its own cache, so the test runner threads do not share one.
@(thread_local)
workspace_file_cache: Workspace_File_Cache

// Bumped by workspace_files_invalidate on any thread, so the next request walks the workspace.
workspace_files_epoch: int

// Files found by a walk. Open documents are searched from memory, the rest through the cache.
Workspace_Search :: struct {
	files:     [dynamic]^Workspace_File,
	documents: [dynamic]^Document,
}

Workspace_Scan_Task :: struct {
	task:        Pool_Task,
	file:        ^Workspace_File,
	read_failed: bool,
}

Workspace_Parse_Task :: struct {
	task:  Pool_Task,
	file:  ^Workspace_File,
	entry: ^Workspace_Document,
}

// Resolves the imports of a parsed document. The packages are not loaded here: resolution loads the ones it reaches.
Workspace_Imports_Task :: struct {
	task:  Pool_Task,
	entry: ^Workspace_Document,
}

// Called when the workspace may have changed. Until the first walk, the walk is started in the background
// now, so that the first request adopts it instead of listing and scanning every file itself.
workspace_files_invalidate :: proc() {
	sync.atomic_add(&workspace_files_epoch, 1)
	workspace_snapshot_discard_stale()
	if !workspace_file_cache.walked {
		workspace_snapshot_start()
	}
}

@(private = "file")
workspace_snapshot_discard_stale :: proc() {
	sync.lock(&workspace_snapshot_mutex)
	defer sync.unlock(&workspace_snapshot_mutex)
	if workspace_snapshot.state == .Ready && time.tick_diff(workspace_snapshot.started_at, time.tick_now()) >= WORKSPACE_REVALIDATE_INTERVAL {
		workspace_snapshot_clear_locked()
	}
}

@(private = "file")
workspace_file_cache_init :: proc() {
	if workspace_file_cache.files == nil {
		workspace_file_cache.files = make(map[string]^Workspace_File, 256, runtime.heap_allocator())
		workspace_file_cache.collections_generation = 1
	}
}

is_word_byte :: proc(char: u8) -> bool {
	return ('a' <= char && char <= 'z') || ('A' <= char && char <= 'Z') || ('0' <= char && char <= '9') || char == '_' || char >= 0x80
}

target_name_is_word :: proc(name: string) -> bool {
	if name == "" {
		return false
	}

	for i in 0 ..< len(name) {
		if !is_word_byte(name[i]) {
			return false
		}
	}
	return true
}

word_hash :: proc(word: string) -> u32 {
	hash: u32 = 2166136261
	for char in transmute([]u8)word {
		hash = (hash ~ u32(char)) * 16777619
	}
	return hash
}

// Byte offset of the next occurrence of word in text, starting at from, that is not part of a longer word.
text_word_next :: proc(text: string, word: string, from: int) -> int {
	cursor := from
	for cursor < len(text) {
		found := strings.index(text[cursor:], word)
		if found < 0 {
			return -1
		}

		start := cursor + found
		end := start + len(word)
		starts_word := start == 0 || !is_word_byte(text[start - 1])
		ends_word := end == len(text) || !is_word_byte(text[end])
		if starts_word && ends_word {
			return start
		}
		cursor = start + 1
	}
	return -1
}

text_has_word :: proc(text: string, word: string) -> bool {
	return text_word_next(text, word, 0) >= 0
}

@(private = "file")
skip_space :: proc(source: string, pos: int) -> int {
	cursor := pos
	for cursor < len(source) && (source[cursor] == ' ' || source[cursor] == '\t' || source[cursor] == '\r' || source[cursor] == '\n') {
		cursor += 1
	}
	return cursor
}

// Reads the path of an import that starts right after the `import` keyword.
@(private = "file")
import_path_after_keyword :: proc(source: string, pos: int) -> (string, bool) {
	cursor := skip_space(source, pos)
	if cursor < len(source) && is_word_byte(source[cursor]) {
		for cursor < len(source) && is_word_byte(source[cursor]) {
			cursor += 1
		}
		cursor = skip_space(source, cursor)
	}

	if cursor >= len(source) || source[cursor] != '"' {
		return "", false
	}

	end := cursor + 1
	for end < len(source) && source[end] != '"' && source[end] != '\n' {
		end += 1
	}
	if end >= len(source) || source[end] != '"' {
		return "", false
	}
	return source[cursor:end + 1], true
}

@(private = "file")
workspace_file_clear_scan :: proc(file: ^Workspace_File) {
	heap := runtime.heap_allocator()
	delete(file.word_hashes, heap)
	for raw in file.imports {
		delete(raw, heap)
	}
	delete(file.imports, heap)

	file.word_hashes = nil
	file.imports = nil
	for name in file.import_names {
		delete(name, runtime.heap_allocator())
	}
	delete(file.import_names, runtime.heap_allocator())
	file.import_names = nil
	file.names_generation = 0
	file.unknown_import = false
	file.scanned = false
	file.parse_failed = false
	workspace_document_release(file)
}

@(private = "file")
workspace_document_release :: proc(file: ^Workspace_File) {
	entry := file.document
	if entry == nil {
		return
	}

	file.document = nil
	workspace_file_cache.documents_bytes -= entry.bytes
	// The index cache may hold a package name that lives in this arena.
	clear_index_cache()
	virtual.arena_destroy(&entry.arena)
	free(entry, runtime.heap_allocator())
}

// Reads and parses a workspace file. Runs on any thread: it touches neither the index nor the caches.
@(private = "file")
workspace_document_parse :: proc(file: ^Workspace_File) -> ^Workspace_Document {
	entry := new(Workspace_Document, runtime.heap_allocator())
	_ = virtual.arena_init_growing(&entry.arena)
	entry.file = file

	allocator := virtual.arena_allocator(&entry.arena)
	context.allocator = allocator

	data, err := os.read_entire_file(file.fullpath, allocator)
	if err != nil {
		log.errorf("failed to read entire file for indexing %v: %v", file.fullpath, err)
		virtual.arena_destroy(&entry.arena)
		free(entry, runtime.heap_allocator())
		return nil
	}

	dir := filepath.dir(file.fullpath)
	base := filepath.base(dir)

	p := parser.Parser {
		flags = {.Optional_Semicolons},
	}
	if !is_ols_builtin_file(file.fullpath) {
		p.err = log_error_handler
		p.warn = log_warning_handler
	}

	pkg := new(ast.Package)
	pkg.kind = .Normal
	pkg.fullpath = strings.clone(file.fullpath)
	pkg.name = base

	if base == "runtime" {
		pkg.kind = .Runtime
	}

	ast_file := ast.File {
		fullpath = pkg.fullpath,
		src      = string(data),
		pkg      = pkg,
	}

	if !parse_file(&p, &ast_file, allocator) {
		if !is_ols_builtin_file(file.fullpath) {
			log.errorf("error in parse file for indexing %v", file.fullpath)
		}
		virtual.arena_destroy(&entry.arena)
		free(entry, runtime.heap_allocator())
		return nil
	}

	entry.document.ast = ast_file
	entry.document.uri = common.create_uri(file.fullpath, allocator)
	entry.document.text = transmute([]u8)ast_file.src
	entry.document.used_text = len(ast_file.src)

	document_setup(&entry.document)
	entry.decl_words = references_decl_word_hashes(&entry.document.ast, allocator)

	entry.bytes = int(entry.arena.total_used)
	return entry
}

// Resolves the imports of a parsed workspace document, which loads the packages they name.
@(private = "file")
workspace_document_imports :: proc(entry: ^Workspace_Document) {
	context.allocator = virtual.arena_allocator(&entry.arena)
	parse_imports(&entry.document, &common.config)
}

@(private = "file")
workspace_parse_run :: proc(task: ^Pool_Task) {
	parse := cast(^Workspace_Parse_Task)task
	parse.entry = workspace_document_parse(parse.file)
}

@(private = "file")
workspace_imports_run :: proc(task: ^Pool_Task) {
	imports := cast(^Workspace_Imports_Task)task
	workspace_document_imports(imports.entry)
}

// Parses the workspace files that have no document yet, in parallel, and then resolves their imports.
// Every file in files keeps its document for the rest of the request.
workspace_documents_prepare :: proc(files: []^Workspace_File) {
	cache := &workspace_file_cache

	parses := make([dynamic]^Workspace_Parse_Task, context.temp_allocator)
	for file in files {
		if file.document != nil || file.parse_failed {
			continue
		}
		parse := new(Workspace_Parse_Task, context.temp_allocator)
		parse.task.run = workspace_parse_run
		parse.file = file
		append(&parses, parse)
	}

	tasks := make([dynamic]^Pool_Task, 0, len(parses), context.temp_allocator)
	for parse in parses {
		append(&tasks, &parse.task)
	}
	pool_run_all(tasks[:])

	imports := make([dynamic]^Pool_Task, 0, len(parses), context.temp_allocator)
	for parse in parses {
		if parse.entry == nil {
			parse.file.parse_failed = true
			continue
		}
		parse.file.document = parse.entry
		parse.entry.file = parse.file
		cache.documents_bytes += parse.entry.bytes

		task := new(Workspace_Imports_Task, context.temp_allocator)
		task.task.run = workspace_imports_run
		task.entry = parse.entry
		append(&imports, &task.task)
	}
	pool_run_all(imports[:], retry_missing = false)

	for file in files {
		if file.document != nil {
			file.document.last_used = cache.generation
		}
	}
	workspace_documents_enforce_budget()
}

// Drops the least recently used documents until the budget holds. Documents used by the current
// request are kept, because they were used after the last generation began.
@(private = "file")
workspace_documents_enforce_budget :: proc() {
	cache := &workspace_file_cache

	for cache.documents_bytes > WORKSPACE_DOCUMENT_BYTE_BUDGET {
		victim: ^Workspace_File
		for _, file in cache.files {
			if file.document == nil || file.document.last_used == cache.generation {
				continue
			}
			if victim == nil || file.document.last_used < victim.document.last_used {
				victim = file
			}
		}
		if victim == nil {
			return
		}
		workspace_document_release(victim)
	}
}

// Documents hold the import names they were parsed with, so they go when the collections change.
@(private = "file")
workspace_collections_sync :: proc() {
	cache := &workspace_file_cache
	config_collections := common.config.collections

	same := len(cache.collections) == len(config_collections)
	if same {
		for name, dir in config_collections {
			if cached, found := cache.collections[name]; !found || cached != dir {
				same = false
				break
			}
		}
	}
	if same {
		return
	}

	for _, file in cache.files {
		workspace_document_release(file)
	}

	heap := runtime.heap_allocator()
	for name, dir in cache.collections {
		delete(name, heap)
		delete(dir, heap)
	}
	delete(cache.collections)
	cache.collections = make(map[string]string, len(config_collections), heap)
	cache.collections_generation += 1
	for name, dir in config_collections {
		cache.collections[strings.clone(name, heap)] = strings.clone(dir, heap)
	}
}

// Open addressing set of word hashes. A slot holds its hash with the top bit set, so zero marks an empty slot.
Hash_Set :: struct {
	slots: []u64,
	count: int,
}

HASH_SET_OCCUPIED :: u64(1) << 32

hash_set_make :: proc(initial_size: int, allocator: runtime.Allocator) -> Hash_Set {
	return Hash_Set{slots = make([]u64, initial_size, allocator)}
}

hash_set_add :: proc(set: ^Hash_Set, hash: u32, allocator: runtime.Allocator) {
	if 2 * (set.count + 1) > len(set.slots) {
		hash_set_grow(set, allocator)
	}

	key := HASH_SET_OCCUPIED | u64(hash)
	mask := len(set.slots) - 1
	index := int(hash * 2654435761) & mask
	for {
		slot := set.slots[index]
		if slot == 0 {
			set.slots[index] = key
			set.count += 1
			return
		}
		if slot == key {
			return
		}
		index = (index + 1) & mask
	}
}

@(private = "file")
hash_set_grow :: proc(set: ^Hash_Set, allocator: runtime.Allocator) {
	old := set.slots
	set.slots = make([]u64, 2 * len(old), allocator)
	set.count = 0
	for slot in old {
		if slot != 0 {
			hash_set_add(set, u32(slot), allocator)
		}
	}
}

// Scans the whole source once. Every word counts, including ones in comments and strings, so the
// result is a superset of the identifiers the parser sees.
@(private = "file")
workspace_file_scan :: proc(file: ^Workspace_File, source: string) {
	heap := runtime.heap_allocator()
	temp := context.temp_allocator

	words := hash_set_make(1024, temp)
	imports := make([dynamic]string, heap)
	cursor := 0
	for cursor < len(source) {
		if !is_word_byte(source[cursor]) {
			cursor += 1
			continue
		}

		start := cursor
		hash: u32 = 2166136261
		for cursor < len(source) && is_word_byte(source[cursor]) {
			hash = (hash ~ u32(source[cursor])) * 16777619
			cursor += 1
		}
		hash_set_add(&words, hash, temp)

		if cursor - start == len("import") && source[start:cursor] == "import" {
			if raw, ok := import_path_after_keyword(source, cursor); ok {
				append(&imports, strings.clone(raw, heap))
			} else {
				file.unknown_import = true
			}
		}
	}

	sorted := make([dynamic]u32, 0, words.count, temp)
	for slot in words.slots {
		if slot != 0 {
			append(&sorted, u32(slot))
		}
	}
	slice.sort(sorted[:])

	file.word_hashes = sorted_unique_hashes_clone(sorted[:], heap)
	file.imports = imports[:]
}

@(private = "file")
workspace_scan_run :: proc(task: ^Pool_Task) {
	scan := cast(^Workspace_Scan_Task)task

	data, err := os.read_entire_file(scan.file.fullpath, context.temp_allocator)
	if err != nil {
		log.errorf("failed to read entire file for indexing %v: %v", scan.file.fullpath, err)
		scan.read_failed = true
		return
	}

	workspace_file_scan(scan.file, string(data))
	scan.file.scanned = true
}

@(private = "file")
workspace_file_remove :: proc(fullpath: string) {
	file, found := workspace_file_cache.files[fullpath]
	if !found {
		return
	}

	delete_key(&workspace_file_cache.files, file.fullpath)
	workspace_file_clear_scan(file)

	heap := runtime.heap_allocator()
	delete(file.fullpath, heap)
	delete(file.dir, heap)
	free(file, heap)
}

// The workspace folders and exclusions a walk depends on. A change in either makes the next request walk.
@(private = "file")
workspace_walk_key :: proc() -> string {
	parts := make([dynamic]string, 0, len(common.config.workspace_folders) + len(common.config.profile.exclude_path), context.temp_allocator)
	for workspace in common.config.workspace_folders {
		append(&parts, workspace.uri)
	}
	for exclude_path in common.config.profile.exclude_path {
		append(&parts, exclude_path)
	}
	return strings.join(parts[:], "\n", context.temp_allocator)
}

@(private = "file")
workspace_walk_due :: proc(walk_key: string) -> bool {
	cache := &workspace_file_cache
	if !cache.walked || cache.walked_epoch != sync.atomic_load(&workspace_files_epoch) {
		return true
	}
	if time.tick_diff(cache.walked_at, time.tick_now()) >= WORKSPACE_REVALIDATE_INTERVAL {
		return true
	}
	return cache.walk_key != walk_key
}

// Exclusions in the form the walk compares them with: lowercase, forward slashes, no trailing "/**".
@(private = "file")
workspace_walk_excludes :: proc() -> []string {
	excludes := make([dynamic]string, 0, len(common.config.profile.exclude_path), context.temp_allocator)
	for exclude_path in common.config.profile.exclude_path {
		forward, _ := filepath.replace_separators(exclude_path, '/', context.temp_allocator)
		trimmed := strings.trim_suffix(forward, "**")
		trimmed = strings.trim_right(trimmed, "/")
		append(&excludes, strings.to_lower(trimmed, context.temp_allocator))
	}
	return excludes[:]
}

Workspace_Dir_Stat_Task :: struct {
	task:    Pool_Task,
	dirs:    []Workspace_Dir,
	changed: bool,
}

Workspace_File_Stat_Task :: struct {
	task:        Pool_Task,
	files:       []^Workspace_File,
	changed:     [dynamic]^Workspace_File,
	new_sizes:   [dynamic]i64,
	new_mtimes:  [dynamic]i64,
	new_links:   [dynamic]bool,
	missing:     bool,
}

@(private = "file")
workspace_dir_stat_run :: proc(task: ^Pool_Task) {
	when ODIN_OS != .Windows {
		stat_task := cast(^Workspace_Dir_Stat_Task)task
		for dir in stat_task.dirs {
			mtime, ok := common.fast_stat_dir_mtime(dir.fullpath)
			if !ok || mtime != dir.modification_time {
				stat_task.changed = true
				return
			}
		}
	}
}

@(private = "file")
workspace_file_stat_run :: proc(task: ^Pool_Task) {
	when ODIN_OS != .Windows {
		stat_task := cast(^Workspace_File_Stat_Task)task
		heap := runtime.heap_allocator()
		for file in stat_task.files {
			size, mtime, is_link, ok := common.fast_lstat_file(file.fullpath)
			if !ok {
				stat_task.missing = true
				return
			}
			if !file.scanned || is_link || file.size != size || file.modification_time != mtime {
				if stat_task.changed == nil {
					stat_task.changed = make([dynamic]^Workspace_File, heap)
					stat_task.new_sizes = make([dynamic]i64, heap)
					stat_task.new_mtimes = make([dynamic]i64, heap)
					stat_task.new_links = make([dynamic]bool, heap)
				}
				append(&stat_task.changed, file)
				append(&stat_task.new_sizes, size)
				append(&stat_task.new_mtimes, mtime)
				append(&stat_task.new_links, is_link)
			}
		}
	}
}

// Fast timer-expiry check on POSIX: stats cached directories and files in parallel. If no directory's
// modification time changed, no files were added, removed, or renamed, so only modified files are re-scanned.
@(private = "file")
workspace_files_revalidate_fast :: proc(walk_key: string) -> bool {
	when ODIN_OS == .Windows {
		return false
	} else {
		cache := &workspace_file_cache
		epoch := sync.atomic_load(&workspace_files_epoch)
		if !cache.walked || cache.walked_epoch != epoch || cache.walk_key != walk_key || len(cache.dirs) == 0 {
			return false
		}

		DIR_CHUNK :: 32
		FILE_CHUNK :: 64

		dir_task_count := (len(cache.dirs) + DIR_CHUNK - 1) / DIR_CHUNK
		file_task_count := (len(cache.order) + FILE_CHUNK - 1) / FILE_CHUNK
		dir_tasks := make([]Workspace_Dir_Stat_Task, dir_task_count, context.temp_allocator)
		file_tasks := make([]Workspace_File_Stat_Task, file_task_count, context.temp_allocator)
		pool_tasks := make([dynamic]^Pool_Task, 0, dir_task_count + file_task_count, context.temp_allocator)

		for i in 0 ..< dir_task_count {
			start := i * DIR_CHUNK
			end := min(start + DIR_CHUNK, len(cache.dirs))
			dir_tasks[i] = Workspace_Dir_Stat_Task {
				task = Pool_Task{run = workspace_dir_stat_run},
				dirs = cache.dirs[start:end],
			}
			append(&pool_tasks, &dir_tasks[i].task)
		}

		for i in 0 ..< file_task_count {
			start := i * FILE_CHUNK
			end := min(start + FILE_CHUNK, len(cache.order))
			file_tasks[i] = Workspace_File_Stat_Task {
				task  = Pool_Task{run = workspace_file_stat_run},
				files = cache.order[start:end],
			}
			append(&pool_tasks, &file_tasks[i].task)
		}

		pool_run_all(pool_tasks[:], retry_missing = false)

		defer {
			for &ft in file_tasks {
				delete(ft.changed)
				delete(ft.new_sizes)
				delete(ft.new_mtimes)
				delete(ft.new_links)
			}
		}

		for &dt in dir_tasks {
			if dt.changed {
				return false
			}
		}
		for &ft in file_tasks {
			if ft.missing {
				return false
			}
		}

		scans := make([dynamic]^Workspace_Scan_Task, context.temp_allocator)
		for &ft in file_tasks {
			for file, i in ft.changed {
				workspace_file_clear_scan(file)
				file.size = ft.new_sizes[i]
				file.modification_time = ft.new_mtimes[i]
				file.is_link = ft.new_links[i]

				scan := new(Workspace_Scan_Task, context.temp_allocator)
				scan.task.run = workspace_scan_run
				scan.file = file
				append(&scans, scan)
			}
		}

		if len(scans) > 0 {
			scan_tasks := make([dynamic]^Pool_Task, 0, len(scans), context.temp_allocator)
			for scan in scans {
				append(&scan_tasks, &scan.task)
			}
			pool_run_all(scan_tasks[:], retry_missing = false)
			for scan in scans {
				if scan.read_failed {
					return false
				}
			}
		}

		cache.walked_at = time.tick_now()
		return true
	}
}

@(private = "file")
workspace_dirs_free :: proc(dirs: ^[dynamic]Workspace_Dir) {
	heap := runtime.heap_allocator()
	for dir in dirs^ {
		delete(dir.fullpath, heap)
	}
	delete(dirs^)
	dirs^ = {}
}

// Walks the workspace folders and updates the file list. Files whose size or modification time changed,
// and symlinks, are scanned again, in parallel. A walk made in the background is adopted when it is current.
@(private = "file")
workspace_files_walk :: proc(walk_key: string) {
	cache := &workspace_file_cache
	heap := runtime.heap_allocator()

	epoch := sync.atomic_load(&workspace_files_epoch)
	if snapshot_files, snapshot_dirs, ok := workspace_snapshot_take(walk_key); ok {
		workspace_files_adopt(snapshot_files, snapshot_dirs, walk_key, epoch)
		return
	}

	if workspace_files_revalidate_fast(walk_key) {
		return
	}

	excludes := workspace_walk_excludes()

	found := make([dynamic]common.Odin_File, context.temp_allocator)
	found_dirs := make([dynamic]common.Odin_Dir, context.temp_allocator)
	for workspace in common.config.workspace_folders {
		uri, _ := common.parse_uri(workspace.uri, context.temp_allocator)
		common.search_for_odin_files(uri.path, excludes, dir_blacklist, &found, &found_dirs)
	}

	dirs := make([dynamic]Workspace_Dir, 0, len(found_dirs), heap)
	for dir in found_dirs {
		append(&dirs, Workspace_Dir{fullpath = strings.clone(dir.fullpath, heap), modification_time = dir.modification_time})
	}

	cache.walk_generation += 1
	generation := cache.walk_generation

	order := make([dynamic]^Workspace_File, 0, len(found), heap)
	scans := make([dynamic]^Workspace_Scan_Task, context.temp_allocator)

	// Nested workspace folders can list a file twice; a single folder cannot.
	seen: map[string]struct{}
	if len(common.config.workspace_folders) > 1 {
		seen = make(map[string]struct{}, len(found), context.temp_allocator)
	}

	for odin_file in found {
		odin_file := odin_file
		when ODIN_OS == .Windows {
			odin_file.fullpath, _ = filepath.replace_separators(odin_file.fullpath, '/', context.temp_allocator)
		}
		if seen != nil {
			if odin_file.fullpath in seen {
				continue
			}
			seen[odin_file.fullpath] = {}
		}

		file, known := workspace_file_cache.files[odin_file.fullpath]
		unchanged := known && file.scanned && !odin_file.is_link && file.size == odin_file.size && file.modification_time == odin_file.modification_time
		if !unchanged {
			if known {
				workspace_file_clear_scan(file)
			} else {
				file = new(Workspace_File, heap)
				file.fullpath = strings.clone(odin_file.fullpath, heap)
				file.dir = path.dir(file.fullpath, heap)
				workspace_file_cache.files[file.fullpath] = file
			}
			file.size = odin_file.size
			file.modification_time = odin_file.modification_time
			file.is_link = odin_file.is_link

			scan := new(Workspace_Scan_Task, context.temp_allocator)
			scan.task.run = workspace_scan_run
			scan.file = file
			append(&scans, scan)
		}
		file.seen_generation = generation
		append(&order, file)
	}

	tasks := make([dynamic]^Pool_Task, 0, len(scans), context.temp_allocator)
	for scan in scans {
		append(&tasks, &scan.task)
	}
	pool_run_all(tasks[:])

	for scan in scans {
		if scan.read_failed {
			scan.file.seen_generation = 0
		}
	}

	kept := 0
	for file in order {
		if file.seen_generation == generation {
			order[kept] = file
			kept += 1
		}
	}
	resize(&order, kept)

	stale := make([dynamic]string, context.temp_allocator)
	for fullpath, file in workspace_file_cache.files {
		if file.seen_generation != generation {
			append(&stale, fullpath)
		}
	}
	for fullpath in stale {
		workspace_file_remove(fullpath)
	}

	workspace_walk_finish(order, dirs, walk_key, epoch)
}

Workspace_Snapshot_State :: enum {
	Idle,
	Running,
	Ready,
}

// A walk of the workspace made on a pool worker, for the next request to adopt. At most one exists at a time.
Workspace_Snapshot :: struct {
	task:       Pool_Task,
	batch:      Pool_Batch,
	state:      Workspace_Snapshot_State,
	walk_key:   string,
	epoch:      int,
	started_at: time.Tick,
	roots:      []string,
	excludes:   []string,
	files:      [dynamic]^Workspace_File,
	dirs:       [dynamic]Workspace_Dir,
}

workspace_snapshot: Workspace_Snapshot
workspace_snapshot_mutex: sync.Mutex

// Starts a walk on a worker, unless one is running or there are no workers to run it.
workspace_snapshot_start :: proc() {
	if !pool_has_workers() {
		return
	}

	heap := runtime.heap_allocator()
	sync.lock(&workspace_snapshot_mutex)
	defer sync.unlock(&workspace_snapshot_mutex)

	if workspace_snapshot.state == .Running {
		return
	}
	if workspace_snapshot.state == .Ready {
		workspace_snapshot_clear_locked()
	}

	snapshot := &workspace_snapshot
	snapshot.epoch = sync.atomic_load(&workspace_files_epoch)
	snapshot.started_at = time.tick_now()
	snapshot.walk_key = strings.clone(workspace_walk_key(), heap)
	snapshot.roots = workspace_walk_roots(heap)
	excludes := workspace_walk_excludes()
	snapshot.excludes = make([]string, len(excludes), heap)
	for exclude, i in excludes {
		snapshot.excludes[i] = strings.clone(exclude, heap)
	}
	snapshot.state = .Running
	snapshot.task.run = workspace_snapshot_run
	snapshot.batch.logger = context.logger
	pool_submit_async(&snapshot.task, &snapshot.batch)
}

@(private = "file")
workspace_snapshot_run :: proc(task: ^Pool_Task) {
	snapshot := &workspace_snapshot
	files, dirs := workspace_files_list_scanned(snapshot.roots, snapshot.excludes)

	sync.lock(&workspace_snapshot_mutex)
	snapshot.files = files
	snapshot.dirs = dirs
	snapshot.state = .Ready
	sync.unlock(&workspace_snapshot_mutex)
}

// Frees a finished snapshot that nothing took. Called with the mutex held.
@(private = "file")
workspace_snapshot_clear_locked :: proc() {
	heap := runtime.heap_allocator()
	for file in workspace_snapshot.files {
		workspace_file_free(file)
	}
	delete(workspace_snapshot.files)
	workspace_snapshot.files = {}
	workspace_dirs_free(&workspace_snapshot.dirs)
	delete(workspace_snapshot.walk_key, heap)
	workspace_snapshot.walk_key = ""
	for root in workspace_snapshot.roots {
		delete(root, heap)
	}
	delete(workspace_snapshot.roots, heap)
	workspace_snapshot.roots = nil
	for exclude in workspace_snapshot.excludes {
		delete(exclude, heap)
	}
	delete(workspace_snapshot.excludes, heap)
	workspace_snapshot.excludes = nil
	workspace_snapshot.state = .Idle
}

// The files of a finished background walk. ok is false when there is none, or when it is no longer
// current: the workspace changed or the walk interval passed. A walk still running is not waited for.
workspace_snapshot_take :: proc(walk_key: string) -> ([dynamic]^Workspace_File, [dynamic]Workspace_Dir, bool) {
	sync.lock(&workspace_snapshot_mutex)
	defer sync.unlock(&workspace_snapshot_mutex)

	if workspace_snapshot.state != .Ready {
		return {}, {}, false
	}

	snapshot := &workspace_snapshot
	current := snapshot.epoch == sync.atomic_load(&workspace_files_epoch) && snapshot.walk_key == walk_key && time.tick_diff(snapshot.started_at, time.tick_now()) < WORKSPACE_REVALIDATE_INTERVAL
	files := snapshot.files
	dirs := snapshot.dirs
	snapshot.files = {}
	snapshot.dirs = {}
	workspace_snapshot_clear_locked()
	if !current {
		for file in files {
			workspace_file_free(file)
		}
		delete(files)
		workspace_dirs_free(&dirs)
		return {}, {}, false
	}
	return files, dirs, true
}

// The roots of a walk, as paths.
@(private = "file")
workspace_walk_roots :: proc(allocator: runtime.Allocator) -> []string {
	roots := make([dynamic]string, 0, len(common.config.workspace_folders), allocator)
	for workspace in common.config.workspace_folders {
		uri, _ := common.parse_uri(workspace.uri, context.temp_allocator)
		append(&roots, strings.clone(uri.path, allocator))
	}
	return roots[:]
}

// Lists and scans every Odin file under the roots, on a worker. The files are on the heap, in walk order.
@(private = "file")
workspace_files_list_scanned :: proc(roots: []string, excludes: []string) -> ([dynamic]^Workspace_File, [dynamic]Workspace_Dir) {
	heap := runtime.heap_allocator()

	found := make([dynamic]common.Odin_File, context.temp_allocator)
	found_dirs := make([dynamic]common.Odin_Dir, context.temp_allocator)
	for root in roots {
		common.search_for_odin_files(root, excludes, dir_blacklist, &found, &found_dirs)
	}

	dirs := make([dynamic]Workspace_Dir, 0, len(found_dirs), heap)
	for dir in found_dirs {
		append(&dirs, Workspace_Dir{fullpath = strings.clone(dir.fullpath, heap), modification_time = dir.modification_time})
	}

	files := make([dynamic]^Workspace_File, 0, len(found), heap)
	seen: map[string]struct{}
	if len(roots) > 1 {
		seen = make(map[string]struct{}, len(found), context.temp_allocator)
	}
	for odin_file in found {
		odin_file := odin_file
		when ODIN_OS == .Windows {
			odin_file.fullpath, _ = filepath.replace_separators(odin_file.fullpath, '/', context.temp_allocator)
		}
		if seen != nil {
			if odin_file.fullpath in seen {
				continue
			}
			seen[odin_file.fullpath] = {}
		}

		file := new(Workspace_File, heap)
		file.fullpath = strings.clone(odin_file.fullpath, heap)
		file.dir = path.dir(file.fullpath, heap)
		file.size = odin_file.size
		file.modification_time = odin_file.modification_time
		file.is_link = odin_file.is_link

		data, err := os.read_entire_file(file.fullpath, context.temp_allocator)
		if err != nil {
			workspace_file_free(file)
			continue
		}
		workspace_file_scan(file, string(data))
		file.scanned = true
		append(&files, file)
	}
	return files, dirs
}

@(private = "file")
workspace_file_free :: proc(file: ^Workspace_File) {
	heap := runtime.heap_allocator()
	delete(file.fullpath, heap)
	delete(file.dir, heap)
	delete(file.word_hashes, heap)
	for raw in file.imports {
		delete(raw, heap)
	}
	delete(file.imports, heap)
	for name in file.import_names {
		delete(name, heap)
	}
	delete(file.import_names, heap)
	free(file, heap)
}

// Makes the walk's file list the cache's, keeping the cached files that did not change.
@(private = "file")
workspace_files_adopt :: proc(snapshot_files: [dynamic]^Workspace_File, snapshot_dirs: [dynamic]Workspace_Dir, walk_key: string, epoch: int) {
	cache := &workspace_file_cache

	cache.walk_generation += 1
	generation := cache.walk_generation

	order := make([dynamic]^Workspace_File, 0, len(snapshot_files), runtime.heap_allocator())
	for snapshot_file in snapshot_files {
		file := snapshot_file
		existing, known := cache.files[file.fullpath]
		if known && existing.scanned && !file.is_link && existing.size == file.size && existing.modification_time == file.modification_time {
			workspace_file_free(file)
			file = existing
		} else {
			if known {
				workspace_file_remove(existing.fullpath)
			}
			cache.files[file.fullpath] = file
		}
		file.seen_generation = generation
		append(&order, file)
	}
	delete(snapshot_files)

	stale := make([dynamic]string, context.temp_allocator)
	for fullpath, file in cache.files {
		if file.seen_generation != generation {
			append(&stale, fullpath)
		}
	}
	for fullpath in stale {
		workspace_file_remove(fullpath)
	}

	workspace_walk_finish(order, snapshot_dirs, walk_key, epoch)
}

@(private = "file")
workspace_walk_finish :: proc(order: [dynamic]^Workspace_File, dirs: [dynamic]Workspace_Dir, walk_key: string, epoch: int) {
	cache := &workspace_file_cache
	heap := runtime.heap_allocator()

	delete(cache.order)
	cache.order = order
	workspace_dirs_free(&cache.dirs)
	cache.dirs = dirs
	delete(cache.walk_key, heap)
	cache.walk_key = strings.clone(walk_key, heap)
	cache.walked = true
	cache.walked_epoch = epoch
	cache.walked_at = time.tick_now()
}

// Brings the file list up to date when a walk is due, then splits the files into open documents and
// cached files. The current document is left out through exclude_path.
workspace_search_collect :: proc(exclude_path: string) -> (search: Workspace_Search) {
	workspace_file_cache_init()
	workspace_collections_sync()

	walk_key := workspace_walk_key()
	if workspace_walk_due(walk_key) {
		workspace_files_walk(walk_key)
	}

	cache := &workspace_file_cache
	cache.generation += 1

	open_documents := make(map[string]^Document, 16, context.temp_allocator)
	for _, &document in document_storage.documents {
		if document.client_owned {
			open_documents[document.fullpath] = &document
		}
	}

	search.files = make([dynamic]^Workspace_File, 0, len(cache.order), context.temp_allocator)
	search.documents = make([dynamic]^Document, context.temp_allocator)

	for file in cache.order {
		if strings.equal_fold(file.fullpath, exclude_path) {
			continue
		}

		if len(open_documents) > 0 {
			if document, is_open := open_documents[file.fullpath]; is_open {
				append(&search.documents, document)
				continue
			}
		}

		append(&search.files, file)
	}

	return
}

@(private = "file")
import_package_name :: proc(raw: string, package_dir: string) -> (string, bool) {
	if strings.index(raw, "\"") == -1 {
		return "", false
	}

	if colon := strings.index(raw, ":"); colon != -1 && colon > 1 && colon < len(raw) - 1 {
		dir, found := common.config.collections[raw[1:colon]]
		if !found {
			return "", false
		}
		joined := path.join(elems = {dir, raw[colon + 1:len(raw) - 1]}, allocator = context.temp_allocator)
		return joined, true
	}

	if len(raw) < 2 {
		return "", false
	}
	joined := path.join(elems = {package_dir, raw[1:len(raw) - 1]}, allocator = context.temp_allocator)
	return path.clean(joined, context.temp_allocator), true
}

// The package names of the file's imports, resolved against the current collections.
@(private = "file")
workspace_file_import_names :: proc(file: ^Workspace_File) -> []string {
	if file.names_generation == workspace_file_cache.collections_generation {
		return file.import_names
	}

	heap := runtime.heap_allocator()
	for name in file.import_names {
		delete(name, heap)
	}
	delete(file.import_names, heap)

	names := make([dynamic]string, heap)
	for raw in file.imports {
		if name, ok := import_package_name(raw, file.dir); ok {
			append(&names, strings.clone(name, heap))
		}
	}

	file.import_names = names[:]
	file.names_generation = workspace_file_cache.collections_generation
	return file.import_names
}

// Whether the file can refer to pkg: it is in that package, or imports it. Mirrors the check
// that runs on the parsed document, but needs no parse and builds no package.
workspace_file_imports_pkg :: proc(file: ^Workspace_File, pkg: string) -> bool {
	if file.unknown_import {
		return true
	}

	if file.dir == pkg {
		return true
	}

	for name in workspace_file_import_names(file) {
		if name == pkg {
			return true
		}
	}
	return false
}

workspace_file_may_reference :: proc(file: ^Workspace_File, target_name: string, pkg: string) -> bool {
	if target_name_is_word(target_name) {
		_, has_word := slice.binary_search(file.word_hashes, word_hash(target_name))
		if !has_word {
			return false
		}
	}
	return workspace_file_imports_pkg(file, pkg)
}

references_document_in_pkg :: proc(document: ^Document, pkg: string) -> bool {
	if pkg == document.package_name {
		return true
	}

	for imp in document.imports {
		if imp.name == pkg {
			return true
		}
	}
	return false
}

text_word_hashes_append :: proc(text: string, hashes: ^[dynamic]u32) {
	cursor := 0
	for cursor < len(text) {
		if !is_word_byte(text[cursor]) {
			cursor += 1
			continue
		}

		hash: u32 = 2166136261
		for cursor < len(text) && is_word_byte(text[cursor]) {
			hash = (hash ~ u32(text[cursor])) * 16777619
			cursor += 1
		}
		append(hashes, hash)
	}
}

// Expects sorted input.
sorted_unique_hashes_clone :: proc(sorted: []u32, allocator: runtime.Allocator) -> []u32 {
	unique_count := 0
	for hash, i in sorted {
		if i == 0 || hash != sorted[i - 1] {
			unique_count += 1
		}
	}

	unique := make([]u32, unique_count, allocator)
	unique_idx := 0
	for hash, i in sorted {
		if i == 0 || hash != sorted[i - 1] {
			unique[unique_idx] = hash
			unique_idx += 1
		}
	}
	return unique
}
