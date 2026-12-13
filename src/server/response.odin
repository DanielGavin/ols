package server

send_notification :: proc(notification: Notification, writer: ^Writer) -> bool {
	return write_message(writer, notification)
}

send_request :: proc(request: RequestMessage, writer: ^Writer) -> bool {
	return write_message(writer, request)
}

send_response :: proc(response: ResponseMessage, writer: ^Writer) -> bool {
	return write_message(writer, response)
}

send_error :: proc(response: ResponseMessageError, writer: ^Writer) -> bool {
	return write_message(writer, response)
}
