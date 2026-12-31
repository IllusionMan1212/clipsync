package clipsync

import "core:crypto/hash"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import cc "../core"

// Copies are read with xclip, which already handles large transfers, and offered
// by ourselves (x11.odin). XFixes events tell us of changes, so nothing is polled.

// Digest of what the clipboard holds as far as sync is concerned. A change that
// matches it is our own write coming back, and must not be sent out again.
@(private = "file") current: [32]byte
@(private = "file") lock: sync.Mutex // Guards `current` and starting processes.

On_Copy :: #type proc(clip: cc.Clip)

// The receiver owns the paths, and the slice that holds them.
On_Copy_Files :: #type proc(paths: []string)

@(private = "file") on_copy: On_Copy
@(private = "file") on_copy_files: On_Copy_Files

clipboard_watch :: proc(copied: On_Copy, copied_files: On_Copy_Files) {
	on_copy, on_copy_files = copied, copied_files
	watch_x11()
}

clipboard_apply :: proc(clip: cc.Clip) {
	if clip.mime != "text/plain" && clip.mime != "image/png" { return }
	sync.guard(&lock)
	digest := digest_of(clip)
	if digest == current { return }

	if clip.mime == "text/plain" {
		if offer_text(string(clip.data)) { current = digest } else { fmt.eprintln("Can't take the clipboard for the text") }
		return
	}
	if received, ok := inbox_store_image(clip.data); ok {
		defer received_destroy(received)
		if offer_files(received) { current = digest; return }
	}

	// Without a file to offer, the picture alone will do.
	command := []string{"xclip", "-selection", "clipboard", "-t", clip.mime}

	// xclip forks to keep serving the selection, so only stdin is ours.
	r, w, pipe_err := os.pipe()
	if pipe_err != nil { return }
	process, err := os.process_start({command = command, stdin = r})
	os.close(r)
	if err != nil {
		os.close(w)
		fmt.eprintln("Can't run", command[0], "- is it installed?")
		return
	}
	previous := current
	current = digest
	_, write_err := os.write(w, clip.data)
	os.close(w)
	state, _ := os.process_wait(process)
	if write_err != nil || state.exit_code != 0 {
		current = previous
		fmt.eprintln(command[0], "failed to set the clipboard")
	}
}

// Offers received files, all of which are already on disk.
clipboard_apply_files :: proc(received: Received) {
	sync.guard(&lock)
	defer received_destroy(received)
	fmt.println("Received", len(received.paths), "files" if len(received.paths) != 1 else "file")
	if offer_files(received) { current = {} } else { fmt.eprintln("Can't take the clipboard for the files") }
}

@(private = "file")
digest_of :: proc(clip: cc.Clip) -> (digest: [32]byte) {
	h: hash.Context
	hash.init(&h, .SHA256)
	hash.update(&h, transmute([]byte)clip.mime)
	hash.update(&h, clip.data)
	hash.final(&h, digest[:])
	return
}

@(private = "file")
is_new :: proc(clip: cc.Clip) -> bool {
	sync.guard(&lock)
	digest := digest_of(clip)
	if digest == current { return false }
	current = digest
	return true
}

@(private = "file")
changed :: proc() {
	clip, paths, ok := read_clipboard()
	if !ok { return }
	if paths != nil {
		if is_new({mime = "files", data = transmute([]byte)files_fingerprint(paths)}) {
			on_copy_files(paths)
		} else {
			for p in paths { delete(p) }
			delete(paths)
		}
		return
	}
	defer cc.clip_destroy(&clip)
	if is_new(clip) { on_copy(clip) }
}

@(private = "file")
capture :: proc(command: ..string) -> (out: []byte, ok: bool) {
	sync.lock(&lock)
	process, r, started := start_reading(command)
	sync.unlock(&lock)
	if !started { return }
	return read_all(process, r)
}

@(private = "file")
start_reading :: proc(command: []string) -> (process: os.Process, r: ^os.File, ok: bool) {
	w: ^os.File
	err: os.Error
	r, w, err = os.pipe()
	if err != nil { return }
	defer os.close(w)
	process, err = os.process_start({command = command, stdout = w})
	if err != nil { os.close(r); return }
	return process, r, true
}

@(private = "file")
read_all :: proc(process: os.Process, r: ^os.File) -> (out: []byte, ok: bool) {
	defer os.close(r)

	data: [dynamic]byte
	buffer: [16 * 1024]byte
	for {
		n, read_err := os.read(r, buffer[:])
		if n > 0 { append(&data, ..buffer[:n]) }
		if read_err != nil || n <= 0 { break }
		if len(data) > cc.MAX_CLIP + 1 { // Enough to tell that it's too large.
			_ = os.process_kill(process)
			break
		}
	}
	state, _ := os.process_wait(process)
	return data[:], state.exit_code == 0 || len(data) > cc.MAX_CLIP
}

@(private = "file")
read_clipboard :: proc() -> (clip: cc.Clip, paths: []string, ok: bool) {
	listing := capture("xclip", "-selection", "clipboard", "-o", "-t", "TARGETS") or_return
	defer delete(listing)
	types := strings.split_lines(strings.trim_space(string(listing)), context.temp_allocator)
	has :: proc(types: []string, type: string) -> bool { return slice.contains(types, type) }

	if has(types, OWN_MARK) { return } // What we offer ourselves.

	// Files that are being moved stay here. Copied ones are sent.
	read_type :: proc(type: string) -> string {
		out, read_ok := capture("xclip", "-selection", "clipboard", "-o", "-t", type)
		return string(out) if read_ok else ""
	}
	if has(types, "application/x-kde-cutselection") {
		cut := read_type("application/x-kde-cutselection")
		defer delete(cut)
		if strings.has_prefix(cut, "1") { return }
	}
	for type in ([?]string{GNOME_FILES, "text/uri-list"}) {
		if !has(types, type) { continue }
		list := read_type(type)
		defer delete(list)
		if strings.has_prefix(list, "cut") { return }
		if found := parse_file_uris(list); found != nil { return {}, found, true }
	}

	clip.sensitive = has(types, "x-kde-passwordManagerHint")
	mime := "text/plain"
	switch {
	case has(types, "text/plain;charset=utf-8"), has(types, "UTF8_STRING"), has(types, "text/plain"):
		clip.data = capture("xclip", "-selection", "clipboard", "-o", "-t", "UTF8_STRING") or_return
	case has(types, "image/png"):
		mime = "image/png"
		clip.data = capture("xclip", "-selection", "clipboard", "-o", "-t", "image/png") or_return
	case:
		return
	}
	if len(clip.data) == 0 { delete(clip.data); return {}, nil, false }
	clip.mime = strings.clone(mime)
	return clip, nil, true
}

@(private = "file")
watch_x11 :: proc() {
	fixes: struct {
		XFixesQueryExtension:       proc "c" (d: Display, event_base, error_base: ^i32) -> i32,
		XFixesSelectSelectionInput: proc "c" (d: Display, window, selection, mask: uint),
	}
	_, fixes_ok := dynlib.initialize_symbols(&fixes, "libXfixes.so.3")
	if !x11_load() || !fixes_ok { die("Can't load libX11 and libXfixes") }

	d := x.XOpenDisplay(nil)
	if d == nil { die("No X11 session found: DISPLAY is missing or unusable") }
	event_base, error_base: i32
	if fixes.XFixesQueryExtension(d, &event_base, &error_base) == 0 { die("The X server lacks XFixes") }
	fixes.XFixesSelectSelectionInput(d, x.XDefaultRootWindow(d), x.XInternAtom(d, "CLIPBOARD", 0), 1)

	changed()
	event: [24]int
	for {
		free_all(context.temp_allocator)
		x.XNextEvent(d, &event) // If the server goes away, Xlib exits the process.
		if (cast(^i32)&event)^ != event_base { continue }
		time.sleep(20 * time.Millisecond) // Let the new owner settle.
		changed()
	}
}
