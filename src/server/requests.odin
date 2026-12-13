#+feature dynamic-literals
package server

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

import "src:common"
import "src:spall"

Header :: struct {
	content_length: int,
	content_type:   string,
}

RequestInfo :: struct {
	root:     json.Value,
	params:   json.Value,
	document: ^Document,
	id:       RequestId,
	config:   ^common.Config,
	writer:   ^Writer,
	result:   common.Error,
}

make_response_message :: proc(id: RequestId, params: ResponseParams) -> ResponseMessage {
	return ResponseMessage{jsonrpc = "2.0", id = id, result = params}
}

make_response_message_error :: proc(id: RequestId, error: ResponseError) -> ResponseMessageError {
	return ResponseMessageError{jsonrpc = "2.0", id = id, error = error}
}

RequestThreadData :: struct {
	reader: ^Reader,
	writer: ^Writer,
	logger: ^log.Logger,
}

// A parsed message. Its json value lives in `arena`, which is recycled once the message is handled.
Request :: struct {
	// Nil id means it's a notification - do not respond
	id:           RequestId,
	method:       string,
	document_uri: string, // textDocument.uri, empty when the message has none
	value:        json.Value,
	sequence:     int,
	arena:        ^virtual.Arena,
	dropped:      bool, // answered with drop_error, kept in the queue until the head passes it
	drop_error:   common.Error,
}

// Requests of the same method for the same document: an older one is dropped when a newer one is queued.
Request_Key :: struct {
	method:       string,
	document_uri: string,
}

requests_semaphore: sync.Sema
requests_mutex: sync.Mutex

requests: [dynamic]Request
requests_head: int // requests before this index have been handled or dropped
deletings: [dynamic]RequestId // ids from $/cancelRequest, heap allocated, guarded by requests_mutex
request_arena_pool: [dynamic]^virtual.Arena // guarded by requests_mutex

request_sequence:                int
latest_document_change_sequence: int
active_request_sequence:         int

thread_request_main :: proc(data: rawptr) {
	spall.thread("request")

	temp_arena: virtual.Arena
	_ = virtual.arena_init_growing(&temp_arena, 256 * mem.Kilobyte)
	defer virtual.arena_destroy(&temp_arena)
	context.temp_allocator = virtual.arena_allocator(&temp_arena)

	request_data := cast(^RequestThreadData)data

	for common.config.running {
		context.logger = request_data.logger^

		header, success := read_and_parse_header(request_data.reader)

		if (!success) {
			log.error("Failed to read and parse header")
			return
		}

		arena := request_arena_get()

		value: json.Value
		value, success = read_and_parse_body(request_data.reader, header, virtual.arena_allocator(arena))

		if (!success) {
			log.error("Failed to read and parse body")
			return
		}

		root, ok := value.(json.Object)

		if !ok {
			log.error("No root object")
			return
		}

		id: RequestId = nil
		id_value, id_ok := root["id"]

		if id_ok {
			#partial switch v in id_value {
			case json.String:
				id = v
				//Hack to support dynamic registering without changing too much
				if v == "REGISTER_DYNAMIC_CAPABILITIES" {
					request_arena_release(arena)
					continue
				}
			case json.Integer:
				id = v
			case:
				id = 0
			}
		}

		method, method_ok := root["method"].(json.String)

		if !method_ok {
			log.error("Message has no method")
			request_arena_release(arena)
			continue
		}

		spall.trace("request", fmt.tprint(method, id))

		sync.mutex_lock(&requests_mutex)

		if method == "$/cancelRequest" {
			if cancel_id, has_cancel_id := cancel_request_id(root); has_cancel_id {
				append(&deletings, cancel_id)
			}
			request_arena_recycle(arena)
		} else {
			request_sequence += 1
			if method == "textDocument/didChange" {
				intrinsics.atomic_store(&latest_document_change_sequence, request_sequence)
			}
			append(
				&requests,
				Request {
					id = id,
					method = method,
					document_uri = document_uri_of(root),
					value = root,
					sequence = request_sequence,
					arena = arena,
				},
			)
			sync.sema_post(&requests_semaphore)
		}

		sync.mutex_unlock(&requests_mutex)

		free_all(context.temp_allocator)
	}
}

request_arena_get :: proc() -> ^virtual.Arena {
	sync.mutex_lock(&requests_mutex)
	defer sync.mutex_unlock(&requests_mutex)

	if len(request_arena_pool) > 0 {
		return pop(&request_arena_pool)
	}

	arena := new(virtual.Arena)
	_ = virtual.arena_init_growing(arena)
	return arena
}

// Requires requests_mutex to be held.
request_arena_recycle :: proc(arena: ^virtual.Arena) {
	virtual.arena_free_all(arena)
	append(&request_arena_pool, arena)
}

request_arena_release :: proc(arena: ^virtual.Arena) {
	sync.mutex_lock(&requests_mutex)
	defer sync.mutex_unlock(&requests_mutex)

	request_arena_recycle(arena)
}

cancel_request_id :: proc(root: json.Object) -> (RequestId, bool) {
	params, ok := root["params"].(json.Object)
	if !ok {
		return nil, false
	}

	id_value, id_ok := params["id"]
	if !id_ok {
		return nil, false
	}

	#partial switch v in id_value {
	case json.String:
		return strings.clone(v), true
	case json.Integer:
		return v, true
	}
	return nil, false
}

delete_request_id :: proc(id: RequestId) {
	if text, is_string := id.(string); is_string {
		delete(text)
	}
}

document_uri_of :: proc(root: json.Object) -> string {
	params, params_ok := root["params"].(json.Object)
	if !params_ok {
		return ""
	}

	text_document, text_document_ok := params["textDocument"].(json.Object)
	if !text_document_ok {
		return ""
	}

	uri, _ := text_document["uri"].(json.String)
	return uri
}

read_and_parse_header :: proc(reader: ^Reader) -> (Header, bool) {
	header: Header

	builder := strings.builder_make(context.temp_allocator)

	found_content_length := false

	for true {
		strings.builder_reset(&builder)

		if !read_until_delimiter(reader, '\n', &builder) {
			log.error("Failed to read with delimiter")
			return header, false
		}

		message := strings.to_string(builder)

		if len(message) < 2 || message[len(message) - 2] != '\r' {
			log.error("No carriage return")
			return header, false
		}

		if len(message) == 2 {
			break
		}

		index := strings.last_index_byte(message, ':')

		if index == -1 {
			log.error("Failed to find semicolon")
			return header, false
		}

		header_name := message[0:index]
		header_value := message[len(header_name) + 2:len(message) - 2]

		if strings.compare(header_name, "Content-Length") == 0 {
			if len(header_value) == 0 {
				log.error("Header value has no length")
				return header, false
			}

			value, ok := strconv.parse_int(header_value)

			if !ok {
				log.error("Failed to parse content length value")
				return header, false
			}

			header.content_length = value

			found_content_length = true
		} else if strings.compare(header_name, "Content-Type") == 0 {
			if len(header_value) == 0 {
				log.error("Header value has no length")
				return header, false
			}
		}
	}

	return header, found_content_length
}

// Odins json parser will assert when encountering invalid utf8.
// This ensures the input is valid utf8.
ensure_valid_utf8 :: proc(s: string, allocator := context.temp_allocator) -> string {
	if !utf8.valid_string(s) {
		sb := strings.builder_make_len_cap(0, len(s), allocator)
		for r in s {
			// On invalid utf8, r will be utf8.RUNE_ERROR, which is a valid utf8 symbol so we just use that
			strings.write_rune(&sb, r)
		}
		s2 := strings.to_string(sb)
		log.error(s2)
		return s2
	}
	return s
}

// The parsed value copies every string, so the body buffer can be reused for the next message.
read_and_parse_body :: proc(reader: ^Reader, header: Header, allocator: mem.Allocator) -> (json.Value, bool) {
	value: json.Value

	data, read_ok := read_body(reader, header.content_length)
	if !read_ok {
		log.error("Failed to read body")
		return value, false
	}

	err: json.Error
	s := ensure_valid_utf8(string(data), context.temp_allocator)
	value, err = json.parse_string(data = s, allocator = allocator, parse_integers = true)

	if (err != json.Error.None) {
		log.error("Failed to parse body", err)
		return value, false
	}

	return value, true
}

call_map: map[string]proc(_: json.Value, _: RequestId, _: ^common.Config, _: ^Writer) -> common.Error = {
	"initialize"                        = request_initialize,
	"initialized"                       = request_initialized,
	"shutdown"                          = request_shutdown,
	"exit"                              = notification_exit,
	"textDocument/didOpen"              = notification_did_open,
	"textDocument/didClose"             = notification_did_close,
	"textDocument/didSave"              = notification_did_save,
	"textDocument/definition"           = request_definition,
	"textDocument/typeDefinition"       = request_type_definition,
	"textDocument/completion"           = request_completion,
	"textDocument/signatureHelp"        = request_signature_help,
	"textDocument/documentSymbol"       = request_document_symbols,
	"textDocument/semanticTokens/full"  = request_semantic_token_full,
	"textDocument/semanticTokens/range" = request_semantic_token_range,
	"textDocument/hover"                = request_hover,
	"textDocument/formatting"           = request_format_document,
	"textDocument/inlayHint"            = request_inlay_hint,
	"textDocument/documentLink"         = request_document_links,
	"textDocument/rename"               = request_rename,
	"textDocument/prepareRename"        = request_prepare_rename,
	"textDocument/references"           = request_references,
	"textDocument/documentHighlight"    = request_highlights,
	"textDocument/codeAction"           = request_code_action,
	"window/progress"                   = request_noop,
	"workspace/symbol"                  = request_workspace_symbols,
	"workspace/didChangeConfiguration"  = notification_workspace_did_change_configuration,
	"workspace/didChangeWatchedFiles"   = notification_did_change_watched_files,
}

notification_map: map[string]struct{} = {
	"textDocument/didOpen"            = {},
	"textDocument/didChange"          = {},
	"textDocument/didClose"           = {},
	"textDocument/didSave"            = {},
	"initialized"                     = {},
	"window/progress"                 = {},
	"workspace/didChangeWatchedFiles" = {},
}

consume_requests :: proc(config: ^common.Config, writer: ^Writer) -> bool {
	if sync.atomic_exchange(&semantics_store.refresh, false) && config.enable_compiler_semantics {
		semantics_refresh(config, writer)
	}

	for {
		request, has_request := request_pop(writer)
		if !has_request {
			break
		}

		request_handle(&request, config, writer)
	}

	if common.config.running {
		sync.sema_wait(&requests_semaphore)
	}

	return true
}

request_handle :: proc(request: ^Request, config: ^common.Config, writer: ^Writer) {
	active_request_sequence = request.sequence

	if request.method == "textDocument/didChange" {
		did_change_handle_run(request, config, writer)
	} else {
		call(request.value, request.id, writer, config)
	}

	clear_index_cache()
	request_release(request)
	free_all(context.temp_allocator)
}

// Applies every didChange for the document that is next in the queue, then parses and publishes once.
did_change_handle_run :: proc(request: ^Request, config: ^common.Config, writer: ^Writer) {
	applied := false
	if _, err := did_change_apply(request_params(request.value)); err == .None {
		applied = true
	}

	for {
		follower, has_follower := request_pop(writer, request.document_uri)
		if !has_follower {
			break
		}

		if _, err := did_change_apply(request_params(follower.value)); err == .None {
			applied = true
		}
		request_release(&follower)
	}

	if applied {
		did_change_finish(request.document_uri, config, writer)
	}
}

request_release :: proc(request: ^Request) {
	request_arena_release(request.arena)
	request.arena = nil
}

// Takes the next live request. With `coalesce_uri` set, only a didChange for that document is taken.
// Cancelled requests and older requests superseded by a newer one are answered with RequestCancelled here.
request_pop :: proc(writer: ^Writer, coalesce_uri: Maybe(string) = nil) -> (Request, bool) {
	dropped := make([dynamic]Request, context.temp_allocator)

	sync.mutex_lock(&requests_mutex)

	request_drop_locked(&dropped)

	for requests_head < len(requests) && requests[requests_head].dropped {
		requests_head += 1
	}

	next: Request
	found := false
	if requests_head < len(requests) {
		head := requests[requests_head]
		take := true
		if document_uri, coalescing := coalesce_uri.?; coalescing {
			take = head.method == "textDocument/didChange" && head.document_uri == document_uri
		}
		if take {
			next = head
			requests_head += 1
			found = true
		}
	}

	if requests_head == len(requests) {
		clear(&requests)
		requests_head = 0
	} else if requests_head > 64 && requests_head * 2 > len(requests) {
		remaining := len(requests) - requests_head
		copy(requests[:remaining], requests[requests_head:])
		resize(&requests, remaining)
		requests_head = 0
	}

	sync.mutex_unlock(&requests_mutex)

	for request in dropped {
		send_error(
			make_response_message_error(id = request.id, error = ResponseError{code = request.drop_error, message = ""}),
			writer,
		)
	}
	if len(dropped) > 0 {
		sync.mutex_lock(&requests_mutex)
		for request in dropped {
			request_arena_recycle(request.arena)
		}
		sync.mutex_unlock(&requests_mutex)
	}

	return next, found
}

// Requires requests_mutex to be held. Marks the requests to drop, the caller answers them.
request_drop_locked :: proc(dropped: ^[dynamic]Request) {
	for cancel_id in deletings {
		for i in requests_head ..< len(requests) {
			request := &requests[i]
			if !request.dropped && request.id == cancel_id {
				request.dropped = true
				request.drop_error = .RequestCancelled
				append(dropped, request^)
				break
			}
		}
		delete_request_id(cancel_id)
	}
	clear(&deletings)

	if len(requests) - requests_head < 2 {
		return
	}

	newer_seen := make(map[Request_Key]struct{}, context.temp_allocator)
	for i := len(requests) - 1; i >= requests_head; i -= 1 {
		request := &requests[i]
		if request.dropped || !request_is_superseded_kind(request) {
			continue
		}

		key := Request_Key{method = request.method, document_uri = request.document_uri}
		if key in newer_seen {
			request.dropped = true
			request.drop_error = .ContentModified
			append(dropped, request^)
		} else {
			newer_seen[key] = {}
		}
	}
}

request_is_superseded_kind :: proc(request: ^Request) -> bool {
	if request.id == nil || request.document_uri == "" {
		return false
	}

	switch request.method {
	case "textDocument/completion",
	     "textDocument/signatureHelp",
	     "textDocument/hover",
	     "textDocument/documentHighlight",
	     "textDocument/documentSymbol":
		return true
	}
	return false
}

semantic_tokens_request_is_stale :: proc() -> bool {
	return intrinsics.atomic_load(&latest_document_change_sequence) > active_request_sequence
}

call :: proc(value: json.Value, id: RequestId, writer: ^Writer, config: ^common.Config) {
	root := value.(json.Object)

	method, ok := root["method"].(json.String)

	if !ok {
		log.errorf("Failed to find method: %#v", root)
		// nil id == notification - do not respond
		if id != nil  {
			response := make_response_message_error(id = id, error = ResponseError{code = .MethodNotFound, message = ""})
			send_error(response, writer)
		}
		return
	}

	if fn, ok := call_map[method]; !ok {
		// nil id == notification - do not respond
		if id != nil {
		response := make_response_message_error(
			id = id,
			error = ResponseError{code = .MethodNotFound, message = ""},
		)
		send_error(response, writer)
		}
	} else {
		params := root["params"]
		spall.trace(method)
		err := fn(params, id, config, writer)
		// nil id == notification - do not respond
		if err != .None && id != nil {
			response := make_response_message_error(id = id, error = ResponseError{code = err, message = ""})
			send_error(response, writer)
		}
	}
}

read_ols_initialize_options :: proc(config: ^common.Config, ols_config: OlsConfig, uri: common.Uri) {
	if v, ok := ols_config.enable_parser_errors.(bool); ok {
		config.enable_parser_errors = v
	} else if v, ok := ols_config.disable_parser_errors.(bool); ok {
		config.enable_parser_errors = !v
	}
	config.enable_diagnostics = ols_config.enable_diagnostics.(bool) or_else config.enable_diagnostics
	config.thread_count = ols_config.thread_pool_count.(int) or_else config.thread_count
	config.enable_document_symbols = ols_config.enable_document_symbols.(bool) or_else config.enable_document_symbols
	config.enable_completions = ols_config.enable_completions.(bool) or_else config.enable_completions
	config.enable_format = ols_config.enable_format.(bool) or_else config.enable_format
	config.enable_hover = ols_config.enable_hover.(bool) or_else config.enable_hover
	config.enable_hover_layout = ols_config.enable_hover_layout.(bool) or_else config.enable_hover_layout
	config.enable_semantic_tokens = ols_config.enable_semantic_tokens.(bool) or_else config.enable_semantic_tokens
	config.enable_unused_imports_reporting =
		ols_config.enable_unused_imports_reporting.(bool) or_else config.enable_unused_imports_reporting
	config.enable_unused_imports_on_change =
		ols_config.enable_unused_imports_on_change.(bool) or_else config.enable_unused_imports_on_change
	config.enable_procedure_context =
		ols_config.enable_procedure_context.(bool) or_else config.enable_procedure_context
	config.enable_snippets = ols_config.enable_snippets.(bool) or_else config.enable_snippets
	config.enable_references = ols_config.enable_references.(bool) or_else config.enable_references
	config.enable_document_highlights =
		ols_config.enable_document_highlights.(bool) or_else config.enable_document_highlights
	config.enable_completion_matching =
		ols_config.enable_completion_matching.(bool) or_else config.enable_completion_matching
	config.enable_document_links = ols_config.enable_document_links.(bool) or_else config.enable_document_links
	config.enable_comp_lit_signature_help =
		ols_config.enable_comp_lit_signature_help.(bool) or_else config.enable_comp_lit_signature_help
	config.enable_comp_lit_signature_help_use_docs =
		ols_config.enable_comp_lit_signature_help_use_docs.(bool) or_else config.enable_comp_lit_signature_help_use_docs
	config.enable_code_action_invert_if =
		ols_config.enable_code_action_invert_if.(bool) or_else config.enable_code_action_invert_if
	config.verbose = ols_config.verbose.(bool) or_else config.verbose
	config.file_log = ols_config.file_log.(bool) or_else config.file_log

	config.enable_procedure_snippet =
		ols_config.enable_procedure_snippet.(bool) or_else config.enable_procedure_snippet

	config.enable_auto_import = ols_config.enable_auto_import.(bool) or_else config.enable_auto_import
	config.enable_auto_import_skip_hidden_paths =
		ols_config.enable_auto_import_skip_hidden_paths.(bool) or_else config.enable_auto_import_skip_hidden_paths
	config.enable_add_import_to_bottom = ols_config.enable_add_import_to_bottom.(bool) or_else config.enable_add_import_to_bottom

	config.enable_checker_only_saved =
		ols_config.enable_checker_only_saved.(bool) or_else config.enable_checker_only_saved

	config.enable_checker_workspace_diagnostics =
		ols_config.enable_checker_workspace_diagnostics.(bool) or_else config.enable_checker_workspace_diagnostics

	config.enable_checker_on_change = ols_config.enable_checker_on_change.(bool) or_else config.enable_checker_on_change
	config.checker_on_change_delay  = ols_config.checker_on_change_delay.(int)   or_else config.checker_on_change_delay

	config.enable_compiler_semantics =
		ols_config.enable_compiler_semantics.(bool) or_else config.enable_compiler_semantics

	config.enable_fade_untaken_when_branches =
		ols_config.enable_fade_untaken_when_branches.(bool) or_else config.enable_fade_untaken_when_branches

	if ols_config.odin_command != "" {
		config.odin_command = strings.clone(ols_config.odin_command, context.temp_allocator)

		allocated: bool
		config.odin_command, allocated = common.resolve_home_dir(config.odin_command)
		if !allocated {
			config.odin_command = strings.clone(config.odin_command, context.allocator)
		}
	}

	if ols_config.odin_root_override != "" {
		config.odin_root_override = strings.clone(ols_config.odin_root_override, context.temp_allocator)

		allocated: bool
		config.odin_root_override, allocated = common.resolve_home_dir(config.odin_root_override)
		if !allocated {
			config.odin_root_override = strings.clone(config.odin_root_override, context.allocator)
		}
	}

	if ols_config.checker_args != "" {
		config.checker_args = strings.clone(ols_config.checker_args, context.allocator)
	}

	if len(ols_config.checker_skip_packages) > 0 {
		if config.checker_skip_packages == nil {
			config.checker_skip_packages = make(map[string]struct{}, context.allocator)
		}
		for pkg in ols_config.checker_skip_packages {
			full_path := pkg
			if !filepath.is_abs(full_path) {
				full_path = path.join({uri.path, pkg}, context.allocator)
			}
			config.checker_skip_packages[full_path] = {}
		}
	}

	if len(ols_config.completion_exclude_attributes) > 0 {
		if config.completion_exclude_attributes == nil {
			config.completion_exclude_attributes = make(map[string]struct{}, context.allocator)
		}
		for name in ols_config.completion_exclude_attributes {
			config.completion_exclude_attributes[strings.clone(name, context.allocator)] = {}
		}
	}

	if ols_config.struct_fields_underscore_visibility == "file" {
		config.struct_fields_underscore_visibility = .Private_File
	} else if ols_config.struct_fields_underscore_visibility == "package" {
		config.struct_fields_underscore_visibility = .Private_Package
	}

	for profile in ols_config.profiles {
		if ols_config.profile == profile.name {
			config.profile.checker_path = make([dynamic]string, len(profile.checker_path))
			config.profile.exclude_path = make([dynamic]string, len(profile.exclude_path))

			for checker_path, i in profile.checker_path {
				config.profile.checker_path[i] = path.join(elems = {uri.path, checker_path})
			}
			for exclude_path, i in profile.exclude_path {
				config.profile.exclude_path[i] = path.join(elems = {uri.path, exclude_path})
			}

			config.profile.os = strings.clone(profile.os)
			config.profile.arch = strings.clone(profile.arch)

			for key, value in profile.defines {
				config.profile.defines[strings.clone(key)] = strings.clone(value)
			}

			break
		}
	}

	if config.profile.os == "" {
		config.profile.os = os_enum_to_string[ODIN_OS]
	}

	if config.profile.arch == "" {
		config.profile.arch = fmt.aprint(ODIN_ARCH)
	}

	config.checker_targets = slice.clone(ols_config.checker_targets, context.allocator)

	config.enable_inlay_hints_params =
		ols_config.enable_inlay_hints_params.(bool) or_else config.enable_inlay_hints_params
	config.enable_inlay_hints_default_params =
		ols_config.enable_inlay_hints_default_params.(bool) or_else config.enable_inlay_hints_default_params
	config.enable_inlay_hints_implicit_return =
		ols_config.enable_inlay_hints_implicit_return.(bool) or_else config.enable_inlay_hints_implicit_return
	config.enable_inlay_hints_optional_result =
		ols_config.enable_inlay_hints_optional_result.(bool) or_else config.enable_inlay_hints_optional_result
	config.enable_inlay_hints_variable_types =
		ols_config.enable_inlay_hints_variable_types.(bool) or_else config.enable_inlay_hints_variable_types

	config.enable_fake_method = ols_config.enable_fake_methods.(bool) or_else config.enable_fake_method
	config.enable_overload_resolution =
		ols_config.enable_overload_resolution.(bool) or_else config.enable_overload_resolution

	// Delete overriding collections.
	for it in ols_config.collections {
		overrides := make([dynamic]string)
		defer delete(overrides)
		for k, v in config.collections {
			if it.name == k {
				append(&overrides, k)
			}
		}
		for k in overrides {
			delete(config.collections[k])
			delete_key(&config.collections, k)
			delete(k)
		}
	}

	// Apply custom collections.
	for it in ols_config.collections {
		forward_path, _ := filepath.replace_separators(it.path, '/', context.temp_allocator)

		forward_path = common.resolve_home_dir(forward_path, context.temp_allocator)

		final_path := ""

		when ODIN_OS == .Windows {
			if filepath.is_abs(it.path) {
				final_path, _ = filepath.replace_separators(
					common.get_case_sensitive_path(forward_path, context.temp_allocator),
					'/',
					context.temp_allocator,
				)
			} else {
				final_path, _ = filepath.replace_separators(
					common.get_case_sensitive_path(
						path.join(elems = {uri.path, forward_path}, allocator = context.temp_allocator),
						context.temp_allocator,
					),
					'/',
					context.temp_allocator,
				)
			}

			final_path = strings.clone(final_path, context.temp_allocator)
		} else {
			if filepath.is_abs(it.path) {
				final_path = strings.clone(forward_path, context.temp_allocator)
			} else {
				final_path = path.join({uri.path, forward_path}, context.temp_allocator)
			}
		}

		abs_final_path, err := filepath.abs(final_path, context.temp_allocator)
		if err != nil {
			log.errorf("Failed to find absolute address of collection: %v", final_path, err)
			config.collections[strings.clone(it.name)] = strings.clone(final_path)
		} else {
			slashed_path, _ := filepath.replace_separators(abs_final_path, '/', context.temp_allocator)

			config.collections[strings.clone(it.name)] = strings.clone(slashed_path)
		}
	}
}

resolve_default_collections :: proc(config: ^common.Config, uri: common.Uri) {
	odin_core_env: string
	if config.odin_root_override != "" {
		odin_core_env = config.odin_root_override
		if !filepath.is_abs(odin_core_env) {
			odin_core_env = path.join({uri.path, odin_core_env})
		}
	} else {
		odin_bin := "odin" if config.odin_command == "" else config.odin_command

		// If we don't have an absolute path
		if !filepath.is_abs(odin_bin) {
			// Join with the project path
			tmp_path := path.join(elems = {uri.path, odin_bin})
			if os.is_file(tmp_path) {
				odin_bin = tmp_path
			}
		}

		root_buf: [1024]byte
		root_slice := root_buf[:]
		root_command := strings.concatenate({odin_bin, " root"}, context.temp_allocator)
		code, ok, out := common.run_executable(root_command, &root_slice)
		if ok && !strings.contains(string(out), "Usage") {
			odin_core_env = string(out)
		} else {
			log.warnf("failed executing %q with code %v", root_command, code)

			// User is probably on an older Odin version, let's try our best.

			odin_core_env = os.get_env("ODIN_ROOT", context.temp_allocator)
			if odin_core_env == "" {
				if os.exists(odin_bin) {
					odin_core_env = filepath.dir(odin_bin)
				} else if exe_path, ok := common.lookup_in_path(odin_bin); ok {
					odin_core_env = filepath.dir(exe_path)
				}
			}

			if odin_core_env != "" {
				if abs_core_env, err := filepath.abs(odin_core_env, context.temp_allocator); err == nil {
					odin_core_env = abs_core_env
				}
			}
		}
	}

	log.infof("resolved odin root to: %q", odin_core_env)

	// Insert the default collections if they are not specified in the config.
	if odin_core_env != "" {
		forward_path, _ := filepath.replace_separators(odin_core_env, '/', context.temp_allocator)

		// base
		if "base" not_in config.collections {
			config.collections[strings.clone("base")] = path.join(
				elems = {forward_path, "base"},
				allocator = context.allocator,
			)
		}

		// core
		if "core" not_in config.collections {
			config.collections[strings.clone("core")] = path.join(
				elems = {forward_path, "core"},
				allocator = context.allocator,
			)
		}

		// vendor
		if "vendor" not_in config.collections {
			config.collections[strings.clone("vendor")] = path.join(
				elems = {forward_path, "vendor"},
				allocator = context.allocator,
			)
		}

		// shared
		if "shared" not_in config.collections {
			shared_path := path.join(elems = {forward_path, "shared"}, allocator = context.allocator)
			if os.exists(shared_path) {
				config.collections[strings.clone("shared")] = shared_path
			} else {
				delete(shared_path)
			}
		}
	}

	log.info(config.collections)
}

request_initialize :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	initialize_params: RequestInitializeParams

	if err := unmarshal(params, initialize_params, context.temp_allocator); err != nil {
		return .ParseError
	}

	config.client_name = strings.clone(initialize_params.clientInfo.name)
	config.workspace_folders = make([dynamic]common.WorkspaceFolder)

	for s in initialize_params.workspaceFolders {
		workspace: common.WorkspaceFolder
		workspace.uri = strings.clone(s.uri)
		append(&config.workspace_folders, workspace)
	}

	config.enable_hover = true
	config.enable_hover_layout = false
	config.enable_format = true

	config.enable_inlay_hints_params = false
	config.enable_inlay_hints_default_params = false
	config.enable_inlay_hints_implicit_return = false
	config.enable_inlay_hints_variable_types = false

	config.enable_parser_errors = true
	config.enable_diagnostics = true
	config.thread_count = 2
	config.enable_document_symbols = true
	config.enable_completions = true
	config.enable_format = true
	config.enable_hover = true
	config.enable_hover_layout = false
	config.enable_semantic_tokens = false
	config.enable_unused_imports_reporting = true
	config.enable_unused_imports_on_change = false
	config.enable_procedure_context = false
	config.enable_snippets = false
	config.enable_references = true
	config.enable_document_highlights = true
	config.enable_completion_matching = true
	config.enable_document_links = true
	config.enable_comp_lit_signature_help = false
	config.verbose = false
	config.file_log = false
	config.odin_command = ""
	config.checker_args = ""
	config.enable_fake_method = false
	config.enable_procedure_snippet = true
	config.enable_checker_only_saved = true
	config.enable_checker_workspace_diagnostics = false
	config.enable_checker_on_change = false
	config.checker_on_change_delay = 400
	config.enable_compiler_semantics = false
	config.enable_fade_untaken_when_branches = true
	config.enable_auto_import = true
	config.enable_auto_import_skip_hidden_paths = true

	read_ols_config :: proc(file: string, config: ^common.Config, uri: common.Uri) -> (ok: bool) {
		data, err := os.read_entire_file(file, context.temp_allocator)
		if err != nil {
			log.warnf("Failed to read/find %v: %v", file, err)
			return
		}
		ols_config: OlsConfig

		json_err := json.unmarshal(data, &ols_config, allocator = context.temp_allocator)
		if json_err == nil {
			read_ols_initialize_options(config, ols_config, uri)
			ok = true
		} else {
			log.errorf("Failed to unmarshal %v: %v", file, json_err)
		}
		return
	}

	project_uri := ""

	if len(config.workspace_folders) > 0 {
		project_uri = config.workspace_folders[0].uri
	} else if initialize_params.rootUri != "" {
		project_uri = initialize_params.rootUri
	}

	// Get the global ols config path.
	global_ols_config_path := path.join(
		elems = {filepath.dir(os.args[0]), "ols.json"},
		allocator = context.temp_allocator,
	)

	uri, uri_ok := common.parse_uri(project_uri, context.temp_allocator)

	global_config_loaded := read_ols_config(global_ols_config_path, config, uri)
	read_ols_initialize_options(config, initialize_params.initializationOptions, uri)
	if uri_ok {
		// Apply ols.json config.
		ols_config_path := path.join(elems = {uri.path, "ols.json"}, allocator = context.temp_allocator)
		read_ols_config(ols_config_path, config, uri)
	}
	resolve_default_collections(config, uri)

	for format in initialize_params.capabilities.textDocument.hover.contentFormat {
		if format == "markdown" {
			config.hover_support_md = true
		}
	}

	for format in initialize_params.capabilities.textDocument.completion.documentationFormat {
		if format == "markdown" {
			config.completion_support_md = true
		}
	}

	config.enable_label_details =
		initialize_params.capabilities.textDocument.completion.completionItem.labelDetailsSupport
	config.completion_insert_replace_support =
		initialize_params.capabilities.textDocument.completion.completionItem.insertReplaceSupport

	client_snippet_supprot := initialize_params.capabilities.textDocument.completion.completionItem.snippetSupport
	config.enable_snippets &= client_snippet_supprot
	config.enable_fake_method &= client_snippet_supprot
	config.enable_procedure_snippet &= client_snippet_supprot

	config.signature_offset_support =
		initialize_params.capabilities.textDocument.signatureHelp.signatureInformation.parameterInformation.labelOffsetSupport

	completionTriggerCharacters := []string{".", ">", "#", "\"", "/", ":"}
	signatureTriggerCharacters := []string{"(", ","}
	signatureRetriggerCharacters := []string{","}

	semantic_range_support := initialize_params.capabilities.textDocument.semanticTokens.requests.range

	response := make_response_message(
		params = ResponseInitializeParams {
			capabilities = ServerCapabilities {
				textDocumentSync = TextDocumentSyncOptions{openClose = true, change = 2, save = {includeText = true}},
				renameProvider = RenameOptions{prepareProvider = true},
				workspaceSymbolProvider = true,
				referencesProvider = config.enable_references,
				documentHighlightProvider = config.enable_document_highlights,
				definitionProvider = true,
				typeDefinitionProvider = true,
				completionProvider = CompletionOptions {
					resolveProvider = false,
					triggerCharacters = completionTriggerCharacters,
					completionItem = {labelDetailsSupport = true},
				},
				signatureHelpProvider = SignatureHelpOptions {
					triggerCharacters = signatureTriggerCharacters,
					retriggerCharacters = signatureRetriggerCharacters,
				},
				semanticTokensProvider = SemanticTokensOptions {
					range = config.enable_semantic_tokens && semantic_range_support,
					full = config.enable_semantic_tokens,
					legend = SemanticTokensLegend {
						tokenTypes = semantic_token_type_names,
						tokenModifiers = semantic_token_modifier_names,
					},
				},
				inlayHintProvider = (config.enable_inlay_hints_params ||
					config.enable_inlay_hints_default_params ||
					config.enable_inlay_hints_implicit_return ||
					config.enable_inlay_hints_optional_result ||
					config.enable_inlay_hints_variable_types),
				documentSymbolProvider = config.enable_document_symbols,
				hoverProvider = config.enable_hover,
				documentFormattingProvider = config.enable_format,
				documentLinkProvider = {resolveProvider = false},
				codeActionProvider = {resolveProvider = false, codeActionKinds = {"refactor.rewrite", "source.organizeImports"}},
			},
		},
		id = id,
	)

	/*
		Add runtime package
	*/

	indexer_ensure()
	if base, ok := config.collections["base"]; ok {
		indexer.runtime_package = path.join({base, "runtime"})
		append(&indexer.builtin_packages, indexer.runtime_package)
	}

	builtin_path := get_builtin_path(context.allocator)
	config.builtin_path = builtin_path
	// we still need to ensure the index is setup even if the builtin folder was not found
	setup_index(builtin_path)

	for pkg in indexer.builtin_packages {
		try_build_package(pkg)
	}

	find_all_package_aliases(config)

	// Finish synchronous setup before announcing that the server is ready.
	send_response(response, writer)

	if initialize_params.capabilities.workspace.didChangeWatchedFiles.dynamicRegistration {
		register_dynamic_capabilities(writer)
	}

	return .None
}

get_builtin_path :: proc(allocator := context.allocator) -> string {
	dir_exe := common.get_executable_path(context.temp_allocator)
	builtin_path := path.join({dir_exe, "builtin"}, context.temp_allocator)

	search_paths := make([dynamic]string, context.temp_allocator)
	append(&search_paths, builtin_path)
	when ODIN_OS == .Linux || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD {
		append(&search_paths, "/usr/share/ols/builtin")
	} else when ODIN_OS == .Darwin {
		append(&search_paths, "/Library/Application Support/ols/builtin")
	}
	env_var_name :: "OLS_BUILTIN_FOLDER"
	if env := os.get_env(env_var_name, context.temp_allocator); env != "" {
		env = common.resolve_home_dir(env, context.temp_allocator)
		append(&search_paths, env)
	}
	for path in search_paths {
		if os.exists(path) {
			return strings.clone(path, allocator)
		}
	}
	log.errorf(
		"Failed to find the builtin folder at `%v`\n" +
		"Please ensure the `builtin` folder that ships with `ols` is located next to the `ols` binary as it is required for ols to work with builtins.\n" +
		"Alternatively you can specify this path using the `%v` environment variable.",
		builtin_path,
		env_var_name,
	)
	return builtin_path
}

register_dynamic_capabilities :: proc(writer: ^Writer) {
	params: RegistrationParams

	registration: Registration

	registration.id = "GLOBAL_ODIN_FILES"
	registration.method = "workspace/didChangeWatchedFiles"
	registration.registerOptions = DidChangeWatchedFilesRegistrationOptions {
		watchers = []FileSystemWatcher{{globPattern = "**/*.odin"}},
	}

	params.registrations = {registration}

	request_message := RequestMessage {
		jsonrpc = "2.0",
		method  = "client/registerCapability",
		params  = params,
		id      = "REGISTER_DYNAMIC_CAPABILITIES",
	}

	send_request(request_message, writer)
}

request_initialized :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	if config.enable_checker_workspace_diagnostics {
		queue_check_request(.Workspace, {}, config)
	}
	return .None
}

request_shutdown :: proc(params: json.Value, id: RequestId, config: ^common.Config, writer: ^Writer) -> common.Error {
	response := make_response_message(params = nil, id = id)

	send_response(response, writer)

	return .None
}

request_definition :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	definition_params: TextDocumentPositionParams

	if unmarshal(params, definition_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(definition_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	locations, ok2 := get_definition_location(document, definition_params.position, config)

	if !ok2 {
		log.warn("Failed to get definition location")
	}

	if len(locations) == 1 {
		response := make_response_message(params = locations[0], id = id)
		send_response(response, writer)
	} else {
		response := make_response_message(params = locations, id = id)
		send_response(response, writer)
	}

	return .None
}

request_type_definition :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	definition_params: TextDocumentPositionParams

	if unmarshal(params, definition_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(definition_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	locations, ok2 := get_type_definition_locations(document, definition_params.position)
	if !ok2 {
		log.warn("Failed to get type definition location")
	}

	if len(locations) == 1 {
		response := make_response_message(params = locations[0], id = id)
		send_response(response, writer)
	} else {
		response := make_response_message(params = locations, id = id)
		send_response(response, writer)
	}

	return .None
}

request_completion :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	if !config.enable_completions {
		response := make_response_message(params = CompletionList{}, id = id)
		send_response(response, writer)
		return .None
	}

	completition_params: CompletionParams

	if unmarshal(params, completition_params, context.temp_allocator) != nil {
		log.error("Failed to unmarshal completion request")
		return .ParseError
	}

	document := document_get(completition_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	list: CompletionList
	list, ok = get_completion_list(document, completition_params.position, completition_params.context_, config)

	if !ok {
		return .InternalError
	}

	response := make_response_message(params = list, id = id)

	send_response(response, writer)

	return .None
}

request_signature_help :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	signature_params: SignatureHelpParams

	if unmarshal(params, signature_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(signature_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	help: SignatureHelp
	help, ok = get_signature_information(document, signature_params.position, config)

	if !ok {
		return .InternalError
	}

	if len(help.signatures) == 0 {
		response := make_response_message(params = nil, id = id)
		send_response(response, writer)
	} else {
		response := make_response_message(params = help, id = id)
		send_response(response, writer)
	}


	return .None
}

request_format_document :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	format_params: DocumentFormattingParams

	if unmarshal(params, format_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(format_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	edit: []TextEdit
	edit, ok = get_complete_format(document, config)

	if !ok {
		return .InternalError
	}

	response := make_response_message(params = edit, id = id)

	send_response(response, writer)

	return .None
}

notification_exit :: proc(params: json.Value, id: RequestId, config: ^common.Config, writer: ^Writer) -> common.Error {
	config.running = false
	return .None
}

notification_did_open :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	workspace_files_invalidate()
	params_object, ok := params.(json.Object)

	if !ok {
		log.error("Failed to parse open document notification")
		return .ParseError
	}

	open_params: DidOpenTextDocumentParams

	if unmarshal(params, open_params, context.allocator) != nil {
		log.error("Failed to parse open document notification")
		return .ParseError
	}

	defer delete(open_params.textDocument.uri)

	if n := document_open(open_params.textDocument.uri, open_params.textDocument.text, config, writer); n != .None {
		return .InternalError
	}

	document := document_get(open_params.textDocument.uri)
	if document != nil {
		document.version = open_params.textDocument.version
	}

	if document != nil && config.enable_compiler_semantics {
		// a workspace file is checked when opened, so the compiler's semantics are there before the first save
		sync.mutex_lock(&semantics_store.mutex)
		checked := semantics_file_of(document) != nil
		sync.mutex_unlock(&semantics_store.mutex)
		if !checked {
			key := semantics_key(document.fullpath)
			for workspace in config.workspace_folders {
				uri := common.parse_uri(workspace.uri, context.temp_allocator) or_continue
				if strings.has_prefix(key, fmt.tprintf("%s/", strings.trim_right(semantics_key(uri.path), "/"))) {
					queue_check_request(.Saved, document.fullpath, config)
					break
				}
			}
		}
	}

	check_unused_imports(document, config)

	push_diagnostics(writer)

	return .None
}

// Applies the text edits of one didChange message. The document is parsed once by did_change_finish.
did_change_apply :: proc(params: json.Value) -> (string, common.Error) {
	change_params: DidChangeTextDocumentParams

	if unmarshal(params, change_params, context.temp_allocator) != nil {
		return "", .ParseError
	}

	err := document_apply_changes(
		change_params.textDocument.uri,
		change_params.contentChanges,
		change_params.textDocument.version,
	)
	return change_params.textDocument.uri, err
}

notification_did_change :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	uri, err := did_change_apply(params)
	if err != .None {
		return err
	}

	did_change_finish(uri, config, writer)
	return .None
}

request_params :: proc(value: json.Value) -> json.Value {
	root, ok := value.(json.Object)
	if !ok {
		return nil
	}
	return root["params"]
}

did_change_finish :: proc(document_uri: string, config: ^common.Config, writer: ^Writer) {
	if document_refresh_uri(document_uri, config, writer) != .None {
		return
	}

	if config.enable_unused_imports_on_change {
		document := document_get(document_uri)
		if document != nil {
			check_unused_imports(document, config)
		}
		push_diagnostics(writer)
	}

	if config.enable_checker_on_change {
		document := document_get(document_uri)
		if document != nil {
			queue_check_request(.Changed, document.fullpath, config)
		}
		document_release(document)
	}
}

notification_did_close :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	workspace_files_invalidate()
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	close_params: DidCloseTextDocumentParams

	if unmarshal(params, close_params, context.temp_allocator) != nil {
		return .ParseError
	}

	if n := document_close(close_params.textDocument.uri); n != nil {
		return .InternalError
	}

	return .None
}

// Hash of the text each file was last indexed with, so a file watcher event for the same content can be skipped.
indexed_file_hashes: map[string]u64

indexed_file_hash_record :: proc(path_key: string, text_hash: u64) {
	if _, found := indexed_file_hashes[path_key]; found {
		indexed_file_hashes[path_key] = text_hash
	} else {
		indexed_file_hashes[strings.clone(path_key)] = text_hash
	}
}

indexed_file_hash_forget :: proc(path_key: string) {
	stored_key, _ := delete_key(&indexed_file_hashes, path_key)
	if stored_key != "" {
		delete(stored_key)
	}
}

notification_did_save :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	workspace_files_invalidate()
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	save_params: DidSaveTextDocumentParams

	if unmarshal(params, save_params, context.temp_allocator) != nil {
		return .ParseError
	}

	uri: common.Uri

	if uri, ok = common.parse_uri(save_params.textDocument.uri, context.temp_allocator); !ok {
		return .ParseError
	}

	if result := index_file(uri, save_params.text); result != .None {
		return result
	}
	indexed_file_hash_record(uri.path, hash.fnv64a(transmute([]u8)save_params.text))

	fullpath := uri.path

	when ODIN_OS == .Windows {
		correct := common.get_case_sensitive_path(fullpath, context.temp_allocator)
		fullpath, _ = filepath.replace_separators(correct, '/', context.temp_allocator)
	}

	corrected_uri := common.create_uri(fullpath, context.temp_allocator)

	// NOTE(bill): we queue first so that the check runes whilst unused imports are found
	// Meaning it can resolve the whole file still
	queue_check_request(.Saved, corrected_uri.path, config)

	document := document_get(save_params.textDocument.uri)
	if document != nil && (!config.enable_compiler_semantics || !sync.atomic_load(&semantics_store.loaded)) {
		check_unused_imports(document, config)
	}

	push_diagnostics(writer)

	return .None
}

request_semantic_token_full :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	semantic_params: SemanticTokensParams

	if unmarshal(params, semantic_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(semantic_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	range := common.Range {
		start = common.Position{line = 0},
		end = common.Position{line = 9000000}, //should be enough
	}

	tokens_params: SemanticTokensResponseParams

	if config.enable_semantic_tokens {
		tokens, completed := document_semantic_tokens(document, range, semantic_tokens_request_is_stale)
		if !completed {
			return .RequestCancelled
		}

		tokens_params = semantic_tokens_to_response_params(tokens)
	}

	response := make_response_message(params = tokens_params, id = id)

	send_response(response, writer)

	return .None
}

request_semantic_token_range :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .None
	}

	semantic_params: SemanticTokensRangeParams

	if unmarshal(params, semantic_params, context.temp_allocator) != nil {
		return .None
	}

	document := document_get(semantic_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	tokens_params: SemanticTokensResponseParams

	if config.enable_semantic_tokens {
		tokens, completed := document_semantic_tokens(document, semantic_params.range, semantic_tokens_request_is_stale)
		if !completed {
			return .RequestCancelled
		}

		tokens_params = semantic_tokens_to_response_params(tokens)
	}

	response := make_response_message(params = tokens_params, id = id)

	send_response(response, writer)

	return .None
}

request_document_symbols :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	symbol_params: DocumentSymbolParams

	if unmarshal(params, symbol_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(symbol_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	symbols := get_document_symbols(document)

	response := make_response_message(params = symbols, id = id)

	send_response(response, writer)

	return .None
}

request_hover :: proc(params: json.Value, id: RequestId, config: ^common.Config, writer: ^Writer) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	hover_params: HoverParams

	if unmarshal(params, hover_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(hover_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	hover: Hover
	valid: bool
	hover, valid, ok = get_hover_information(document, hover_params.position, config)

	if !ok {
		return .InternalError
	}

	if valid {
		response := make_response_message(params = hover, id = id)
		send_response(response, writer)
	} else {
		response := make_response_message(params = nil, id = id)
		send_response(response, writer)
	}

	return .None
}

request_inlay_hint :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {

	_, is_params_object := params.(json.Object)
	if !is_params_object do return .ParseError

	inlay_params: InlayParams
	if unmarshal(params, inlay_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(inlay_params.textDocument.uri)
	if document == nil do return .InternalError

	hints, hints_ok := document_inlay_hints(document, config)
	if !hints_ok do return .InternalError

	response := make_response_message(params = hints, id = id)
	send_response(response, writer)

	return .None
}

request_document_links :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	if !config.enable_document_links {
		links: []DocumentLink
		response := make_response_message(params = links, id = id)

		send_response(response, writer)
		return .None
	}

	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	link_params: DocumentLinkParams

	if unmarshal(params, link_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(link_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	links: []DocumentLink
	links, ok = get_document_links(document)

	if !ok {
		return .InternalError
	}

	response := make_response_message(params = links, id = id)

	send_response(response, writer)

	return .None
}

request_prepare_rename :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	rename_param: PrepareRenameParams

	if unmarshal(params, rename_param, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(rename_param.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	if range, ok := get_prepare_rename(document, rename_param.position); ok {
		response := make_response_message(params = range, id = id)
		send_response(response, writer)
	} else {
		response := make_response_message(params = nil, id = id)
		send_response(response, writer)
	}

	return .None
}

request_rename :: proc(params: json.Value, id: RequestId, config: ^common.Config, writer: ^Writer) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	rename_param: RenameParams

	if unmarshal(params, rename_param, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(rename_param.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	workspace_edit: WorkspaceEdit
	workspace_edit, ok = get_rename(document, rename_param.newName, rename_param.position)

	if !ok {
		return .InternalError
	}

	response := make_response_message(params = workspace_edit, id = id)

	send_response(response, writer)

	return .None
}

request_references :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	reference_param: ReferenceParams

	if unmarshal(params, reference_param, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(reference_param.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	locations: []common.Location
	locations, ok = get_references(
		document,
		reference_param.position,
		include_declaration = reference_param.context_.includeDeclaration,
	)

	if !ok {
		return .InternalError
	}

	response := make_response_message(params = locations, id = id)

	send_response(response, writer)

	return .None
}

request_highlights :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	highlight_param: HighlightParams

	if unmarshal(params, highlight_param, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(highlight_param.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	locations: []common.Location
	locations, ok = get_references(document, highlight_param.position, true)

	if !ok {
		return .InternalError
	}

	highlights := make([dynamic]DocumentHighlight, 0, context.temp_allocator)
	for location in locations {
		append(&highlights, DocumentHighlight{kind = .Text, range = location.range})
	}

	response := make_response_message(params = highlights[:], id = id)

	send_response(response, writer)

	return .None
}

request_code_action :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	code_action_params: CodeActionParams

	if unmarshal(params, code_action_params, context.temp_allocator) != nil {
		return .ParseError
	}

	document := document_get(code_action_params.textDocument.uri)

	if document == nil {
		return .InternalError
	}

	code_actions: []CodeAction
	code_actions, ok = get_code_actions(document, code_action_params.context_, code_action_params.range, config)
	if !ok {
		return .InternalError
	}
	defer delete(code_actions)
	response := make_response_message(params = code_actions, id = id)

	send_response(response, writer)

	return .None
}

notification_did_change_watched_files :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	workspace_files_invalidate()
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	did_change_watched_files_params: DidChangeWatchedFilesParams

	if unmarshal(params, did_change_watched_files_params, context.temp_allocator) != nil {
		return .ParseError
	}

	package_aliases_changed := false
	for change in did_change_watched_files_params.changes {
		if change.type == cast(int)FileChangeType.Deleted {
			if uri, ok := common.parse_uri(change.uri, context.temp_allocator); ok {
				remove_index_file(uri)
				indexed_file_hash_forget(uri.path)
			}
			package_aliases_changed = true
		} else {
			if uri, ok := common.parse_uri(change.uri, context.temp_allocator); ok {
				if data, err := os.read_entire_file(uri.path, context.temp_allocator); err == nil {
					text_hash := hash.fnv64a(data)
					known_hash, known := indexed_file_hashes[uri.path]
					if !known || known_hash != text_hash {
						index_file(uri, cast(string)data)
						indexed_file_hash_record(uri.path, text_hash)
					}
				}
			}
			if change.type == cast(int)FileChangeType.Created {
				package_aliases_changed = true
			}
		}
	}
	if package_aliases_changed {
		clear_all_package_aliases()
		find_all_package_aliases(config)
	}

	if config.enable_checker_workspace_diagnostics {
		queue_check_request(.Workspace, {}, config)
	}

	return .None
}

notification_workspace_did_change_configuration :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	if config.workspace_folders == nil {
		return .None
	}

	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	workspace_config_params: DidChangeConfigurationParams

	if unmarshal(params, workspace_config_params, context.temp_allocator) != nil {
		return .ParseError
	}

	previous_skip_hidden_paths := config.enable_auto_import_skip_hidden_paths
	ols_config := workspace_config_params.settings

	if uri, ok := common.parse_uri(config.workspace_folders[0].uri, context.temp_allocator); ok {
		read_ols_initialize_options(config, ols_config, uri)
		resolve_default_collections(config, uri)
	}
	refresh_package_aliases_if_hidden_paths_changed(previous_skip_hidden_paths, config)

	if config.enable_checker_workspace_diagnostics {
		queue_check_request(.Workspace, {}, config)
	}

	return .None
}

request_workspace_symbols :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	workspace_symbol_params: WorkspaceSymbolParams

	if unmarshal(params, workspace_symbol_params, context.temp_allocator) != nil {
		return .ParseError
	}

	symbols: []WorkspaceSymbol
	symbols, ok = get_workspace_symbols(workspace_symbol_params.query)

	if !ok {
		return .InternalError
	}

	response := make_response_message(params = symbols, id = id)

	send_response(response, writer)

	return .None
}

request_noop :: proc(params: json.Value, id: RequestId, config: ^common.Config, writer: ^Writer) -> common.Error {
	return .None
}

