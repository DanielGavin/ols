package server

import "core:strings"

READER_BUFFER_SIZE :: 64 * 1024

ReaderFn :: proc(_: rawptr, _: []byte) -> (int, int)

Reader :: struct {
	reader_fn:      ReaderFn,
	reader_context: rawptr,
	buffer:         []u8,
	buffer_start:   int,
	buffer_end:     int,
	body:           []u8, // reused for every message body, only the reader thread touches it
}

make_reader :: proc(reader_fn: ReaderFn, reader_context: rawptr) -> Reader {
	return Reader{reader_context = reader_context, reader_fn = reader_fn, buffer = make([]u8, READER_BUFFER_SIZE)}
}

// Refills the buffer when it is empty. Returns false on end of input or an error.
reader_fill :: proc(reader: ^Reader) -> bool {
	if reader.buffer_start < reader.buffer_end {
		return true
	}

	read, err := reader.reader_fn(reader.reader_context, reader.buffer)
	if err != 0 || read <= 0 {
		return false
	}

	reader.buffer_start = 0
	reader.buffer_end = read
	return true
}

read_until_delimiter :: proc(reader: ^Reader, delimiter: u8, builder: ^strings.Builder) -> bool {
	for {
		if !reader_fill(reader) {
			return false
		}

		pending := reader.buffer[reader.buffer_start:reader.buffer_end]
		for value, i in pending {
			if value == delimiter {
				strings.write_bytes(builder, pending[:i + 1])
				reader.buffer_start += i + 1
				return true
			}
		}

		strings.write_bytes(builder, pending)
		reader.buffer_start = reader.buffer_end
	}
}

read_sized :: proc(reader: ^Reader, data: []u8) -> (ok: bool) {
	n := 0

	for n < len(data) {
		if !reader_fill(reader) {
			return false
		}

		copied := copy(data[n:], reader.buffer[reader.buffer_start:reader.buffer_end])
		reader.buffer_start += copied
		n += copied
	}

	return true
}

// Reads a message body into the reused buffer. The result is only valid until the next call.
read_body :: proc(reader: ^Reader, content_length: int) -> ([]u8, bool) {
	if len(reader.body) < content_length {
		delete(reader.body)
		reader.body = make([]u8, content_length)
	}

	body := reader.body[:content_length]
	if !read_sized(reader, body) {
		return nil, false
	}

	return body, true
}
