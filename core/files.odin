package clipcore

import "core:strings"

// Files travel as a batch: a manifest, then the bytes of all files back to back,
// then an end marker. They are streamed, so their size isn't limited by memory,
// and clips and pings can pass in between.
//
// Manifest: a 16 bit count, then for each file a flags byte (1: rendition),
// a 64 bit size, the length of the name in one byte, and the name. Big endian.

MAX_FILES :: 1000
MAX_BATCH :: 2 * 1024 * 1024 * 1024

@(private) MAX_FILE_NAME :: 200

File_Entry :: struct {
	name: string,
	size: i64,
	// A PNG version of the batch's one image, for pasting into editors. It isn't
	// a file that anyone copied, and shouldn't show up as one.
	rendition: bool,
}

Files_Begin :: struct { files: []File_Entry }
Files_Data  :: struct { data: []byte }
Files_End   :: struct { complete: bool }

files_destroy :: proc(files: []File_Entry) {
	for f in files { delete(f.name) }
	delete(files)
}

manifest_encode :: proc(out: ^[dynamic]byte, files: []File_Entry) {
	append(out, u8(len(files) >> 8), u8(len(files)))
	for f in files {
		append(out, u8(f.rendition))
		for shift := 56; shift >= 0; shift -= 8 { append(out, u8(f.size >> uint(shift))) }
		name := f.name[:min(len(f.name), 255)]
		append(out, u8(len(name)))
		append(out, name)
	}
}

// Decodes a peer's manifest. The names that come out are safe to create in a
// folder, and unique.
manifest_decode :: proc(raw: []byte) -> (files: []File_Entry, ok: bool) {
	if len(raw) < 2 { return }
	count := int(raw[0]) << 8 | int(raw[1])
	if count == 0 || count > MAX_FILES { return }
	files = make([]File_Entry, count)
	defer if !ok { files_destroy(files); files = nil }

	rest := raw[2:]
	total: i64
	for &f, i in files {
		if len(rest) < 10 { return }
		f.rendition = rest[0] & 1 != 0
		for b in rest[1:9] { f.size = f.size << 8 | i64(b) }
		n := int(rest[9])
		if f.size < 0 || f.size > MAX_BATCH || len(rest) < 10 + n { return }
		total += f.size
		f.name = safe_file_name(string(rest[10:][:n]), files[:i])
		rest = rest[10 + n:]
	}
	return files, total <= MAX_BATCH
}

session_files_begin :: proc(s: ^Session, files: []File_Entry) -> Error {
	if s.phase != .Open { return .Not_Ready }
	message: [dynamic]byte
	defer delete(message)
	append(&message, u8(Kind.Files_Begin))
	manifest_encode(&message, files)
	return send(s, message[:])
}

session_files_data :: proc(s: ^Session, data: []byte) -> Error {
	if s.phase != .Open { return .Not_Ready }
	message := make([dynamic]byte, 0, len(data) + 1)
	defer delete(message)
	append(&message, u8(Kind.Files_Data))
	append(&message, ..data)
	return send(s, message[:])
}

// `complete` is false when the sender gave up part way.
session_files_end :: proc(s: ^Session, complete: bool) -> Error {
	if s.phase != .Open { return .Not_Ready }
	return send(s, {u8(Kind.Files_End), u8(complete)})
}

@(private)
files_message :: proc(s: ^Session, kind: Kind, body: []byte) -> Error {
	#partial switch kind {
	case .Files_Begin: // Replaces an unfinished batch.
		files, ok := manifest_decode(body)
		if !ok { return .Malformed }
		s.expected, s.receiving = 0, true
		for f in files { s.expected += f.size }
		append(&s.events, Files_Begin{files})
	case .Files_Data:
		if !s.receiving || i64(len(body)) > s.expected { return .Malformed }
		s.expected -= i64(len(body))
		data := make([]byte, len(body))
		copy(data, body)
		append(&s.events, Files_Data{data})
	case .Files_End:
		if !s.receiving || len(body) < 1 { return .Malformed }
		s.receiving = false
		append(&s.events, Files_End{body[0] != 0 && s.expected == 0})
	}
	return .None
}

// A name from the other side must never reach outside the folder it's saved in.
@(private)
safe_file_name :: proc(name: string, taken: []File_Entry) -> string {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for r in name {
		if strings.builder_len(b) + 4 > MAX_FILE_NAME { break }
		switch r {
		case 0 ..< ' ', 0x7f, '/', '\\', ':', '\uFFFD': strings.write_byte(&b, '_')
		case: strings.write_rune(&b, r)
		}
	}
	clean := strings.trim_left(strings.trim_space(strings.to_string(b)), ".")
	if clean == "" { clean = "file" }

	is_taken :: proc(name: string, taken: []File_Entry) -> bool {
		for t in taken { if t.name == name { return true } }
		return false
	}
	if !is_taken(clean, taken) { return strings.clone(clean) }
	for n := 2; ; n += 1 {
		digits: [8]byte
		at := len(digits)
		for v := n; v > 0; v /= 10 { at -= 1; digits[at] = u8('0' + v % 10) }
		numbered := strings.concatenate({string(digits[at:]), " ", clean})
		if !is_taken(numbered, taken) { return numbered }
		delete(numbered)
	}
}
