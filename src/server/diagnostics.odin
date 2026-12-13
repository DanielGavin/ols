package server

import "src:common"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sync"

import "src:spall"

DiagnosticType :: enum {
	Syntax,
	Unused,
	Check,
	Inactive,
}

// Per URI: whether its diagnostics changed since the last publish, and whether the last publish was not empty.
Diagnostic_Publish_State :: struct {
	dirty:     bool,
	published: bool,
}

diagnostics: [DiagnosticType]map[string][dynamic]Diagnostic
diagnostic_mutex: sync.Mutex
diagnostic_publish_states: map[string]Diagnostic_Publish_State // keys are heap allocated, guarded by diagnostic_mutex

// Requires diagnostic_mutex to be held.
diagnostic_mark_dirty :: proc(uri: string) {
	state, found := diagnostic_publish_states[uri]
	if !found {
		diagnostic_publish_states[strings.clone(uri)] = Diagnostic_Publish_State{dirty = true}
		return
	}
	state.dirty = true
	diagnostic_publish_states[uri] = state
}

@(private = "file")
remove_diagnostics_locked :: proc(type: DiagnosticType, uri: string) {
	spall.trace(#procedure, uri)

	diagnostic_type := &diagnostics[type]
	if diagnostic_type == nil {
		log.errorf("Diagnostic type did not exist: %v", type)
		return
	}

	diagnostic_array := &diagnostic_type[uri]

	if diagnostic_array == nil || len(diagnostic_array) == 0 {
		return
	}

	for diagnostic in diagnostic_array {
		delete(diagnostic.message)
		delete(diagnostic.code)
		if diagnostic.tags != nil {
			delete(diagnostic.tags)
		}
	}

	clear(diagnostic_array)
	diagnostic_mark_dirty(uri)
}

add_diagnostics :: proc(type: DiagnosticType, uri: string, diagnostic: Diagnostic) {
	spall.trace(#procedure, uri)

	if !common.config.enable_diagnostics {
		return
	}

	sync.lock(&diagnostic_mutex)
	defer sync.unlock(&diagnostic_mutex)

	diagnostic_type := &diagnostics[type]

	if diagnostic_type == nil {
		log.errorf("Diagnostic type did not exist: %v", type)
		return
	}

	diagnostic_array := &diagnostic_type[uri]

	if diagnostic_array == nil {
		diagnostic_type[strings.clone(uri)] = make([dynamic]Diagnostic)
		diagnostic_array = &diagnostic_type[uri]
	}

	diagnostic := diagnostic

	diagnostic.message = strings.clone(diagnostic.message)
	diagnostic.code = strings.clone(diagnostic.code)
	if diagnostic.tags != nil {
		diagnostic.tags = slice.clone(diagnostic.tags)
	}

	append(diagnostic_array, diagnostic)
	diagnostic_mark_dirty(uri)
}

remove_diagnostics :: proc(type: DiagnosticType, uri: string) {
	sync.lock(&diagnostic_mutex)
	defer sync.unlock(&diagnostic_mutex)

	remove_diagnostics_locked(type, uri)
}

// Forgets the diagnostics of the type together with the publish state of every URI. Used when tearing down.
clear_diagnostics :: proc(type: DiagnosticType) {
	sync.lock(&diagnostic_mutex)
	defer sync.unlock(&diagnostic_mutex)

	diagnostic_type := &diagnostics[type]

	if diagnostic_type == nil {
		log.errorf("Diagnostic type did not exist: %v", type)
		return
	}

	for _, &diagnostic_array in diagnostic_type {
		for diagnostic in diagnostic_array {
			delete(diagnostic.message)
			delete(diagnostic.code)
			delete(diagnostic.tags)
		}
		clear(&diagnostic_array)
	}

	for uri in diagnostic_publish_states {
		delete(uri)
	}
	delete(diagnostic_publish_states)
	diagnostic_publish_states = nil
}

get_merged_diagnostics :: proc() -> map[string][dynamic]Diagnostic {
	sync.lock(&diagnostic_mutex)
	defer sync.unlock(&diagnostic_mutex)

	merged_diagnostics := make(map[string][dynamic]Diagnostic, context.temp_allocator)

	for diagnostic_type in diagnostics {
		for k, v in diagnostic_type {
			diagnostic_array := &merged_diagnostics[k]

			if diagnostic_array == nil {
				merged_diagnostics[k] = make([dynamic]Diagnostic, context.temp_allocator)
				diagnostic_array = &merged_diagnostics[k]
			}

			append(diagnostic_array, ..v[:])
		}
	}
	return merged_diagnostics
}

// Publishes the URIs whose diagnostics changed since their last publish. A URI that became empty is published once more, empty, to clear it.
push_diagnostics :: proc(writer: ^Writer) {
	if writer == nil {
		return
	}

	sync.lock(&diagnostic_mutex)
	defer sync.unlock(&diagnostic_mutex)

	for uri, &state in diagnostic_publish_states {
		if !state.dirty {
			continue
		}
		state.dirty = false

		merged := make([dynamic]Diagnostic, context.temp_allocator)
		for diagnostic_type in diagnostics {
			for diagnostic in diagnostic_type[uri] {
				append(&merged, diagnostic)
			}
		}

		if len(merged) == 0 && !state.published {
			continue
		}
		state.published = len(merged) > 0

		notification := Notification {
			jsonrpc = "2.0",
			method  = "textDocument/publishDiagnostics",
			params  = NotificationPublishDiagnosticsParams{uri = uri, diagnostics = merged[:]},
		}
		send_notification(notification, writer)
	}
}
