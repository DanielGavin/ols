package server

import "core:encoding/json"
import "core:fmt"

@(private = "file")
send_message :: proc(message: $T, writer: ^Writer) -> bool {
	data, error := marshal(message, {}, context.temp_allocator)

	header := fmt.tprintf("Content-Length: %v\r\n\r\n", len(data))

	if error != nil {
		return false
	}

	if !write_sized(writer, transmute([]u8)header, data) {
		return false
	}

	return true
}

send_notification :: proc(notification: Notification, writer: ^Writer) -> bool {
	return send_message(notification, writer)
}

send_request :: proc(request: RequestMessage, writer: ^Writer) -> bool {
	return send_message(request, writer)
}

send_response :: proc(response: ResponseMessage, writer: ^Writer) -> bool {
	return send_message(response, writer)
}

send_error :: proc(response: ResponseMessageError, writer: ^Writer) -> bool {
	return send_message(response, writer)
}
