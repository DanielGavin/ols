package server

import "base:runtime"

import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

// Tasks run on one pool of worker threads, shared by every thread that submits a batch. A task runs
// with the indexer and build cache of the thread that submitted its batch, so workers only read the
// index. A worker never loads a package: it notes the packages that are not loaded, and the task runs
// again on the submitting thread once the batch is done.

Pool_Batch :: struct {
	indexer:     ^Indexer,
	build_cache: ^BuildCache,
	logger:      log.Logger,
	remaining:   int,
	finished:    sync.Cond,
}

Pool_Task :: struct {
	run:              proc(task: ^Pool_Task),
	batch:            ^Pool_Batch,
	missing_packages: [dynamic]string,
	needs_retry:      bool,
}

Task_Pool :: struct {
	mutex:   sync.Mutex,
	queued:  sync.Cond,
	pending: [dynamic]^Pool_Task,
	head:    int,
	workers: int,
	started: bool,
}

// Batches with fewer tasks run on the calling thread.
POOL_PARALLEL_MIN_TASKS :: 4

task_pool: Task_Pool

@(thread_local)
pool_task_current: ^Pool_Task

// One core is left to the thread that submits the batches, which also runs tasks while it waits.
POOL_WORKERS_MAX :: 8

// Called with the mutex held.
pool_start_locked :: proc() {
	if task_pool.started {
		return
	}
	context.allocator = runtime.heap_allocator()
	task_pool.started = true
	task_pool.workers = max(0, min(os.get_processor_core_count() - 1, POOL_WORKERS_MAX))
	task_pool.pending = make([dynamic]^Pool_Task, 0, 64, runtime.heap_allocator())
	for _ in 0 ..< task_pool.workers {
		thread.create_and_start(pool_worker_main)
	}
}

pool_has_workers :: proc() -> bool {
	sync.lock(&task_pool.mutex)
	defer sync.unlock(&task_pool.mutex)
	pool_start_locked()
	return task_pool.workers > 0
}

pool_worker_count :: proc() -> int {
	sync.lock(&task_pool.mutex)
	defer sync.unlock(&task_pool.mutex)
	pool_start_locked()
	return task_pool.workers
}

pool_worker_main :: proc() {
	temp_arena: virtual.Arena
	_ = virtual.arena_init_growing(&temp_arena, 256 * mem.Kilobyte)
	defer virtual.arena_destroy(&temp_arena)
	context.temp_allocator = virtual.arena_allocator(&temp_arena)

	sync.lock(&task_pool.mutex)
	for {
		for pool_pending_count_locked() == 0 {
			sync.cond_wait(&task_pool.queued, &task_pool.mutex)
		}
		task := pool_pop_locked()
		sync.unlock(&task_pool.mutex)

		pool_task_run(task, true)
		virtual.arena_free_all(&temp_arena)

		sync.lock(&task_pool.mutex)
		pool_task_finish_locked(task)
	}
}

pool_pending_count_locked :: proc() -> int {
	return len(task_pool.pending) - task_pool.head
}

pool_pop_locked :: proc() -> ^Pool_Task {
	task := task_pool.pending[task_pool.head]
	task_pool.head += 1
	pool_reset_locked()
	return task
}

// The first queued task of the batch. The submitting thread only runs its own tasks while it waits.
pool_pop_batch_locked :: proc(batch: ^Pool_Batch) -> ^Pool_Task {
	for i in task_pool.head ..< len(task_pool.pending) {
		if task_pool.pending[i].batch == batch {
			task := task_pool.pending[i]
			ordered_remove(&task_pool.pending, i)
			pool_reset_locked()
			return task
		}
	}
	return nil
}

@(private = "file")
pool_reset_locked :: proc() {
	if task_pool.head == len(task_pool.pending) {
		clear(&task_pool.pending)
		task_pool.head = 0
	}
}

pool_task_finish_locked :: proc(task: ^Pool_Task) {
	batch := task.batch
	batch.remaining -= 1
	if batch.remaining == 0 {
		sync.cond_broadcast(&batch.finished)
	}
}

// as_worker is true when the task runs next to other tasks of its batch. Then packages are not loaded.
pool_task_run :: proc(task: ^Pool_Task, as_worker: bool) {
	batch := task.batch

	previous_indexer := indexer
	previous_build_cache := build_cache
	previous_task := pool_task_current
	previous_logger := context.logger

	indexer = batch.indexer
	build_cache = batch.build_cache
	context.logger = batch.logger
	if as_worker {
		pool_task_current = task
	} else {
		pool_task_current = nil
	}

	if context.temp_allocator.procedure == virtual.arena_allocator_proc {
		arena := cast(^virtual.Arena)context.temp_allocator.data
		mark := virtual.arena_temp_begin(arena)
		task.run(task)
		virtual.arena_temp_end(mark)
	} else {
		mark := runtime.default_temp_allocator_temp_begin()
		task.run(task)
		runtime.default_temp_allocator_temp_end(mark)
	}

	indexer = previous_indexer
	build_cache = previous_build_cache
	pool_task_current = previous_task
	context.logger = previous_logger
}

// Runs the task on a worker without waiting for it. The batch and the task must outlive the run, and the
// batch must not be used for another submission until the task is done.
pool_submit_async :: proc(task: ^Pool_Task, batch: ^Pool_Batch) {
	task.batch = batch
	task.needs_retry = false

	sync.lock(&task_pool.mutex)
	batch.remaining = 1
	pool_start_locked()
	append(&task_pool.pending, task)
	sync.cond_broadcast(&task_pool.queued)
	sync.unlock(&task_pool.mutex)
}

// Submits a batch of tasks to the workers without waiting. Wait with pool_wait_batch before reusing batch.
pool_submit_batch_async :: proc(batch: ^Pool_Batch, tasks: []^Pool_Task) {
	batch.indexer = indexer
	batch.build_cache = build_cache
	batch.logger = context.logger
	for task in tasks {
		task.batch = batch
		task.needs_retry = false
	}

	sync.lock(&task_pool.mutex)
	batch.remaining = len(tasks)
	pool_start_locked()
	for task in tasks {
		append(&task_pool.pending, task)
	}
	sync.cond_broadcast(&task_pool.queued)
	sync.unlock(&task_pool.mutex)
}

// Waits for a batch submitted with pool_submit_batch_async, helping with its remaining tasks while waiting.
pool_wait_batch :: proc(batch: ^Pool_Batch, tasks: []^Pool_Task) {
	sync.lock(&task_pool.mutex)
	for batch.remaining > 0 {
		task := pool_pop_batch_locked(batch)
		if task != nil {
			sync.unlock(&task_pool.mutex)

			pool_task_run(task, true)

			sync.lock(&task_pool.mutex)
			pool_task_finish_locked(task)
		} else {
			sync.cond_wait(&batch.finished, &task_pool.mutex)
		}
	}
	sync.unlock(&task_pool.mutex)

	for task in tasks {
		task.batch = nil
	}
}

// Runs the tasks and returns when all of them are done. A task that needed a package that is not loaded
// runs again once the packages it noted are loaded: in parallel for a few rounds, then here, serially.
// With retry_missing false, the noted packages are left alone.
pool_run_all :: proc(tasks: []^Pool_Task, retry_missing := true) {
	if len(tasks) == 0 {
		return
	}

	batch := new(Pool_Batch, context.temp_allocator)
	batch.indexer = indexer
	batch.build_cache = build_cache
	batch.logger = context.logger
	for task in tasks {
		task.batch = batch
		task.needs_retry = false
	}
	defer {
		for task in tasks {
			task.batch = nil
		}
	}

	parallel := len(tasks) >= POOL_PARALLEL_MIN_TASKS && pool_has_workers()
	pool_batch_run(batch, tasks, parallel)
	if !retry_missing {
		for task in tasks {
			pool_task_forget_missing(task)
		}
		return
	}

	pending := pool_flagged_tasks(tasks)
	for round := 0; len(pending) > 0 && round < POOL_RETRY_ROUNDS; round += 1 {
		pool_load_missing_packages(pending)
		pool_batch_run(batch, pending, parallel)
		pending = pool_flagged_tasks(pending)
	}
	for task in pending {
		pool_task_run(task, false)
	}
}

POOL_RETRY_ROUNDS :: 4

// Runs the tasks of the batch. In parallel, the tasks run next to each other and the calling thread
// helps with its own tasks while it waits.
@(private = "file")
pool_batch_run :: proc(batch: ^Pool_Batch, tasks: []^Pool_Task, parallel: bool) {
	if !parallel {
		for task in tasks {
			pool_task_run(task, false)
		}
		return
	}

	sync.lock(&task_pool.mutex)
	batch.remaining = len(tasks)
	for task in tasks {
		append(&task_pool.pending, task)
	}
	sync.cond_broadcast(&task_pool.queued)

	for batch.remaining > 0 {
		task := pool_pop_batch_locked(batch)
		if task != nil {
			sync.unlock(&task_pool.mutex)

			pool_task_run(task, true)

			sync.lock(&task_pool.mutex)
			pool_task_finish_locked(task)
		} else {
			sync.cond_wait(&batch.finished, &task_pool.mutex)
		}
	}
	sync.unlock(&task_pool.mutex)
}

@(private = "file")
pool_flagged_tasks :: proc(tasks: []^Pool_Task) -> []^Pool_Task {
	flagged := make([dynamic]^Pool_Task, context.temp_allocator)
	for task in tasks {
		if task.needs_retry {
			append(&flagged, task)
		}
	}
	return flagged[:]
}

// Loads the packages the tasks noted, once each, and clears what they noted.
@(private = "file")
pool_load_missing_packages :: proc(tasks: []^Pool_Task) {
	names := make([dynamic]string, context.temp_allocator)
	for task in tasks {
		for name in task.missing_packages {
			if !slice.contains(names[:], name) {
				append(&names, name)
			}
		}
	}
	try_build_packages(names[:])

	for task in tasks {
		pool_task_forget_missing(task)
	}
}

@(private = "file")
pool_task_forget_missing :: proc(task: ^Pool_Task) {
	heap := runtime.heap_allocator()
	for name in task.missing_packages {
		delete(name, heap)
	}
	clear(&task.missing_packages)
	task.needs_retry = false
}

// Records the packages a worker needed and that are not loaded. Called instead of loading them.
pool_task_note_missing_packages :: proc(pkg_names: []string) {
	task := pool_task_current
	heap := runtime.heap_allocator()
	for name in pkg_names {
		if package_is_loaded(name) {
			continue
		}

		task.needs_retry = true
		if task.missing_packages == nil {
			task.missing_packages = make([dynamic]string, heap)
		}
		if !slice.contains(task.missing_packages[:], name) {
			append(&task.missing_packages, strings.clone(name, heap))
		}
	}
}
