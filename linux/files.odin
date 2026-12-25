package clipsync

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import cc "../core"

// Every Ctrl+C in a file manager is sent, also when it was only meant for this
// PC, so leave out what would keep the network busy for long.
@(private = "file") MAX_COPIED :: 100 * 1024 * 1024

GNOME_FILES :: "x-special/gnome-copied-files" // Used by Nautilus, Thunar, Nemo and Caja.

// Files from a phone that are complete and on disk. `image` holds a PNG version
// if they are a single picture.
Received :: struct {
	paths: []string,
	image: []byte,
}

received_destroy :: proc(r: Received) {
	for p in r.paths { delete(p) }
	delete(r.paths)
	delete(r.image)
}

// Where a phone's batch of files is written while it arrives.
Inbox :: struct {
	dir:    string,
	files:  []cc.File_Entry, // Copies, owned by the inbox.
	index:  int,
	left:   i64,
	file:   ^os.File,
	failed: bool,
}

inbox_begin :: proc(in_: ^Inbox, files: []cc.File_Entry) {
	inbox_abort(in_)
	dir, ok := batch_dir()
	in_.dir = dir
	in_.failed = !ok
	in_.files = make([]cc.File_Entry, len(files))
	for f, i in files { in_.files[i] = {strings.clone(f.name), f.size, f.rendition} }
	in_.index = -1
	next_file(in_)
}

inbox_write :: proc(in_: ^Inbox, data: []byte) {
	data := data
	for len(data) > 0 && !in_.failed && in_.file != nil {
		n := int(min(i64(len(data)), in_.left))
		if written, err := os.write(in_.file, data[:n]); err != nil || written != n {
			fmt.eprintln("Can't save a file from the phone:", err)
			in_.failed = true
			return
		}
		data = data[n:]
		in_.left -= i64(n)
		if in_.left == 0 { next_file(in_) }
	}
}

inbox_end :: proc(in_: ^Inbox, complete: bool) -> (received: Received, ok: bool) {
	if !complete || in_.failed || in_.file != nil {
		inbox_abort(in_)
		return
	}
	paths: [dynamic]string
	for f in in_.files {
		path := inbox_path(in_, f)
		if !f.rendition { append(&paths, strings.clone(path)); continue }
		if data, err := os.read_entire_file(path, context.allocator); err == nil { received.image = data }
	}
	received.paths = paths[:]
	inbox_reset(in_)
	return received, true
}

// Drops an unfinished batch along with its files.
inbox_abort :: proc(in_: ^Inbox) {
	if in_.file != nil { os.close(in_.file) }
	if in_.dir != "" { os.remove_all(in_.dir) }
	inbox_reset(in_)
}

// Saves an image that came as plain data, so that it can be pasted as a file.
inbox_store_image :: proc(png: []byte) -> (received: Received, ok: bool) {
	dir := batch_dir() or_return
	defer delete(dir)
	y, mon, d := time.date(time.now())
	h, m, s := time.clock(time.now())
	path := fmt.aprintf("%s/Phone image %d-%02d-%02d %02d%02d%02d.png", dir, y, int(mon), d, h, m, s)
	if os.write_entire_file(path, png) != nil { delete(path); return }
	received.paths = make([]string, 1)
	received.paths[0] = path
	received.image = make([]byte, len(png))
	copy(received.image, png)
	return received, true
}

@(private = "file")
inbox_reset :: proc(in_: ^Inbox) {
	cc.files_destroy(in_.files)
	delete(in_.dir)
	in_^ = {}
}

@(private = "file")
inbox_path :: proc(in_: ^Inbox, f: cc.File_Entry) -> string {
	return strings.concatenate({in_.dir, "/.rendition/" if f.rendition else "/", f.name}, context.temp_allocator)
}

@(private = "file")
next_file :: proc(in_: ^Inbox) {
	if in_.file != nil { os.close(in_.file); in_.file = nil }
	for !in_.failed {
		in_.index += 1
		if in_.index >= len(in_.files) { return }
		f := in_.files[in_.index]
		if f.rendition { os.make_directory(strings.concatenate({in_.dir, "/.rendition"}, context.temp_allocator)) }
		file, err := os.create(inbox_path(in_, f))
		if err != nil {
			fmt.eprintln("Can't save a file from the phone:", err)
			in_.failed = true
			return
		}
		in_.left = f.size
		if f.size > 0 { in_.file = file; return }
		os.close(file)
	}
}

// Makes a new folder in the cache for a batch. The clipboard refers to these
// files until the next copy, so all but the latest few batches can go.
@(private = "file")
batch_dir :: proc() -> (dir: string, ok: bool) {
	KEEP :: 3
	cache, err := os.user_cache_dir(context.temp_allocator)
	if err != nil { return }
	root := strings.concatenate({cache, "/clipsync"}, context.temp_allocator)
	private := os.Permissions{.Read_User, .Write_User, .Execute_User}
	os.make_directory_all(root, private)

	for {
		old, list_err := os.read_all_directory_by_path(root, context.temp_allocator)
		if list_err != nil || len(old) < KEEP { break }
		oldest := old[0].fullpath
		for f in old { if f.fullpath < oldest { oldest = f.fullpath } } // Named by time.
		if os.remove_all(oldest) != nil { break }
	}
	dir = fmt.aprintf("%s/%d", root, time.to_unix_nanoseconds(time.now()))
	if os.make_directory(dir, private) != nil { delete(dir); return "", false }
	return dir, true
}

// Sizes up copied files. Not ok if any of them can't or shouldn't be sent.
describe_files :: proc(paths: []string) -> (files: []cc.File_Entry, ok: bool) {
	files = make([]cc.File_Entry, len(paths), context.temp_allocator)
	total: i64
	for path, i in paths {
		info, err := os.stat(path, context.temp_allocator)
		if err != nil { return }
		if info.type != .Regular {
			fmt.println("Skipped a copy: folders aren't synced yet")
			return
		}
		total += info.size
		files[i] = {name = path[strings.last_index_byte(path, '/') + 1:], size = info.size}
	}
	if total > MAX_COPIED {
		fmt.println("Skipped a copy of files that are over 100 MB together")
		return
	}
	return files, len(files) <= cc.MAX_FILES
}

// Changes when the selection of files or their contents do.
files_fingerprint :: proc(paths: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for path in paths {
		info, _ := os.stat(path, context.temp_allocator)
		fmt.sbprintln(&b, path, info.size, time.to_unix_nanoseconds(info.modification_time))
	}
	return strings.to_string(b)
}

uri_list :: proc(paths: []string, separator: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for path, i in paths {
		if i > 0 { strings.write_string(&b, separator) }
		strings.write_string(&b, "file://")
		for c in transmute([]byte)path {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~': strings.write_byte(&b, c)
			case: fmt.sbprintf(&b, "%%%02X", c)
			}
		}
	}
	return strings.to_string(b)
}

// Reads either format of file list. Nil unless every entry is a local file.
parse_file_uris :: proc(list: string) -> []string {
	list := list
	paths: [dynamic]string
	for raw in strings.split_lines_iterator(&list) {
		line := strings.trim_space(raw)
		if line == "" || line == "copy" || line[0] == '#' { continue }
		if !strings.has_prefix(line, "file://") {
			for p in paths { delete(p) }
			delete(paths)
			return nil
		}
		rest := line[len("file://"):]
		slash := strings.index_byte(rest, '/') // Skips an optional host name.
		if slash < 0 { continue }
		append(&paths, percent_decode(rest[slash:]))
	}
	return paths[:] if len(paths) > 0 else nil
}

@(private = "file")
percent_decode :: proc(text: string) -> string {
	digit :: proc(c: byte) -> int {
		switch c {
		case '0' ..= '9': return int(c - '0')
		case 'a' ..= 'f': return int(c - 'a') + 10
		case 'A' ..= 'F': return int(c - 'A') + 10
		}
		return -1
	}
	b := strings.builder_make()
	for i := 0; i < len(text); i += 1 {
		if text[i] == '%' && i + 2 < len(text) {
			hi, lo := digit(text[i + 1]), digit(text[i + 2])
			if hi >= 0 && lo >= 0 {
				strings.write_byte(&b, u8(hi << 4 | lo))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}
