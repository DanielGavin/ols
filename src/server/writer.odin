package server

import "core:fmt"
import "core:sync"

WriterFn :: proc(_: rawptr, _: []byte) -> (int, int)

Writer :: struct {
	writer_fn:      WriterFn,
	writer_context: rawptr,
	writer_mutex:   sync.Mutex,
	buffer:         [dynamic]u8, // guarded by writer_mutex, holds the header slot followed by the body
}

HEADER_SLOT_SIZE :: 64
WRITER_BUFFER_KEEP_SIZE :: 4 * 1024 * 1024

make_writer :: proc(writer_fn: WriterFn, writer_context: rawptr) -> Writer {
	writer := Writer {
		writer_context = writer_context,
		writer_fn      = writer_fn,
	}
	return writer
}

write_all :: proc(writer: ^Writer, data: []byte) -> bool {
	written := 0
	for written < len(data) {
		count, err := writer.writer_fn(writer.writer_context, data[written:])
		if err != 0 || count <= 0 {
			return false
		}
		written += count
	}
	return true
}

// Marshals the value and writes it with its header in a single write, under the writer lock.
write_message :: proc(writer: ^Writer, value: any) -> bool {
	sync.mutex_lock(&writer.writer_mutex)
	defer sync.mutex_unlock(&writer.writer_mutex)

	if cap(writer.buffer) > WRITER_BUFFER_KEEP_SIZE {
		delete(writer.buffer)
		writer.buffer = nil
	}

	clear(&writer.buffer)
	resize(&writer.buffer, HEADER_SLOT_SIZE)

	if marshal_json(&writer.buffer, value) != .None {
		return false
	}

	body_length := len(writer.buffer) - HEADER_SLOT_SIZE
	header_storage: [HEADER_SLOT_SIZE]u8
	header := fmt.bprintf(header_storage[:], "Content-Length: %v\r\n\r\n", body_length)

	header_start := HEADER_SLOT_SIZE - len(header)
	copy(writer.buffer[header_start:], header)

	return write_all(writer, writer.buffer[header_start:])
}
