#+feature dynamic-literals
package server

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

import "src:common"
import "src:spall"

OLS_CONFIG_JSON_NAME  :: "ols.json"
OLS_CONFIG_JSONC_NAME :: "ols.jsonc"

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

Request :: struct {
	// Nil id means it's a notification - do not respond
	id:       RequestId,
	value:    json.Value,
	sequence: int,
}


requests_semaphore: sync.Sema
requests_mutex: sync.Mutex

requests: [dynamic]Request
deletings: [dynamic]Request

request_sequence:                int
latest_document_change_sequence: int
active_request_sequence:         int

thread_request_main :: proc(data: rawptr) {
	spall.thread("request")

	request_data := cast(^RequestThreadData)data

	for common.config.running {
		context.logger = request_data.logger^

		header, success := read_and_parse_header(request_data.reader)

		if (!success) {
			log.error("Failed to read and parse header")
			return
		}

		value: json.Value
		value, success = read_and_parse_body(request_data.reader, header)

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
					json.destroy_value(root)
					continue
				}
			case json.Integer:
				id = v
			case:
				id = 0
			}
		}

		sync.mutex_lock(&requests_mutex)

		method := root["method"].(json.String)

		spall.trace("request", fmt.tprint(method, id))

		if method == "$/cancelRequest" {
			append(&deletings, Request{id = id})
			json.destroy_value(root)
		} else {
			request_sequence += 1
			if method == "textDocument/didChange" {
				intrinsics.atomic_store(&latest_document_change_sequence, request_sequence)
			}
			append(&requests, Request{id = id, value = root, sequence = request_sequence})
			sync.sema_post(&requests_semaphore)
		}

		sync.mutex_unlock(&requests_mutex)

		free_all(context.temp_allocator)
	}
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

read_and_parse_body :: proc(reader: ^Reader, header: Header) -> (json.Value, bool) {
	value: json.Value

	data := make([]u8, header.content_length, context.temp_allocator)

	if !read_sized(reader, data) {
		log.error("Failed to read body")
		return value, false
	}

	err: json.Error
	s := ensure_valid_utf8(string(data), context.temp_allocator)
	value, err = json.parse_string(data = s, allocator = context.allocator, parse_integers = true)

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
	"textDocument/didChange"            = notification_did_change,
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
	temp_requests := make([dynamic]Request, 0, context.allocator)
	defer delete(temp_requests)

	if sync.atomic_exchange(&semantics_store.refresh, false) && config.enable_compiler_semantics {
		semantics_refresh(config, writer)
	}

	sync.mutex_lock(&requests_mutex)

	for d in deletings {
		delete_index := -1
		for request, i in requests {
			if request.id == d.id {
				delete_index := i
				break
			}
		}
		if delete_index != -1 {
			cancel(requests[delete_index].value, requests[delete_index].id, writer, config)
			ordered_remove(&requests, delete_index)
		}
	}
	clear(&deletings)

	for request in requests {
		append(&temp_requests, request)
	}

	sync.mutex_unlock(&requests_mutex)

	request_index := 0

	for ; request_index < len(temp_requests); request_index += 1 {
		request := temp_requests[request_index]
		active_request_sequence = request.sequence
		call(request.value, request.id, writer, config)
		clear_index_cache()
		free_all(context.temp_allocator)
	}

	sync.mutex_lock(&requests_mutex)

	for i := 0; i < request_index; i += 1 {
		pop_front(&requests)
	}

	sync.mutex_unlock(&requests_mutex)

	if request_index != len(temp_requests) {
		sync.sema_post(&requests_semaphore)
	}

	if common.config.running {
		sync.sema_wait(&requests_semaphore)
	}

	return true
}

semantic_tokens_request_is_stale :: proc() -> bool {
	return intrinsics.atomic_load(&latest_document_change_sequence) > active_request_sequence
}


cancel :: proc(value: json.Value, id: RequestId, writer: ^Writer, config: ^common.Config) {
	response := make_response_message(id = id, params = ResponseParams{})

	json.destroy_value(value)

	send_response(response, writer)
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

	read_ols_config_from_directory :: proc(dir: string, config: ^common.Config, uri: common.Uri) -> bool {
		json_path  := path.join(elems = {dir, OLS_CONFIG_JSON_NAME}, allocator = context.temp_allocator)
		jsonc_path := path.join(elems = {dir, OLS_CONFIG_JSONC_NAME}, allocator = context.temp_allocator)
		json_exists  := os.exists(json_path)
		jsonc_exists := os.exists(jsonc_path)
		if json_exists && jsonc_exists {
			log.warnf("Both %v and %v exist in %v; preferring %v",
				OLS_CONFIG_JSON_NAME, OLS_CONFIG_JSONC_NAME, dir, OLS_CONFIG_JSONC_NAME)
		}
		if jsonc_exists do return read_ols_config(jsonc_path, config, uri)
		if json_exists  do return read_ols_config(json_path, config, uri)
		return false
	}

	project_uri := ""

	if len(config.workspace_folders) > 0 {
		project_uri = config.workspace_folders[0].uri
	} else if initialize_params.rootUri != "" {
		project_uri = initialize_params.rootUri
	}

	uri, uri_ok := common.parse_uri(project_uri, context.temp_allocator)

	// Apply global ols config
	read_ols_config_from_directory(filepath.dir(os.args[0]), config, uri)

	read_ols_initialize_options(config, initialize_params.initializationOptions, uri)

	if uri_ok {
		// Apply workspace ols config
		read_ols_config_from_directory(uri.path, config, uri)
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

notification_did_change :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
	params_object, ok := params.(json.Object)

	if !ok {
		return .ParseError
	}

	change_params: DidChangeTextDocumentParams

	if unmarshal(params, change_params, context.temp_allocator) != nil {
		return .ParseError
	}

	if err := document_apply_changes(
		change_params.textDocument.uri,
		change_params.contentChanges,
		change_params.textDocument.version,
		config,
		writer,
	); err != .None {
		return err
	}

	if config.enable_unused_imports_on_change {
		document := document_get(change_params.textDocument.uri)
		if document != nil {
			check_unused_imports(document, config)
		}
		push_diagnostics(writer)
	}

	if config.enable_checker_on_change {
		document := document_get(change_params.textDocument.uri)
		if document != nil {
			queue_check_request(.Changed, document.fullpath, config)
		}
		document_release(document)
	}

	return .None
}

notification_did_close :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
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

notification_did_save :: proc(
	params: json.Value,
	id: RequestId,
	config: ^common.Config,
	writer: ^Writer,
) -> common.Error {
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
		symbols, completed := resolve_entire_file_cancellable(document, semantic_tokens_request_is_stale)
		if !completed {
			return .RequestCancelled
		}

		tokens := get_semantic_tokens(document, range, symbols)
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
		symbols, completed := resolve_entire_file_cancellable(document, semantic_tokens_request_is_stale)
		if !completed {
			return .RequestCancelled
		}

		tokens := get_semantic_tokens(document, semantic_params.range, symbols)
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

	symbols := resolve_entire_file(document)

	hints, hints_ok := get_inlay_hints(document, inlay_params.range, symbols, config)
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

	// Due to the field named `context`, we need to use json tags and this is the easiest way to handle that right now.
	data, err := json.marshal(params_object)
	if err != nil {
		return .ParseError
	}

	if err := json.unmarshal(data, &reference_param, allocator = context.temp_allocator); err != nil {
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
		include_declaration = reference_param.ctx.includeDeclaration,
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
			}
			package_aliases_changed = true
		} else {
			if uri, ok := common.parse_uri(change.uri, context.temp_allocator); ok {
				if data, err := os.read_entire_file(uri.path, context.temp_allocator); err == nil {
					index_file(uri, cast(string)data)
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
