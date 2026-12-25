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

// Contents move through wl-clipboard or xclip, which already handle every
// corner of selection ownership and large transfers. Changes are pushed to us,
// never polled:
//   Wayland  `wl-paste --watch`, on compositors with the data-control protocol
//   X11      XFixes events. GNOME has no data-control, but mirrors its
//            clipboard to XWayland, so it is served by this path too.

@(private = "file") wayland: bool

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
	if os.get_env("WAYLAND_DISPLAY", context.temp_allocator) != "" {
		watch_wayland()
		fmt.println("This desktop has no data-control protocol (or wl-clipboard is missing). Using X11 instead.")
	}
	watch_x11()
}

clipboard_apply :: proc(clip: cc.Clip) {
	if clip.mime != "text/plain" && clip.mime != "image/png" { return }
	sync.guard(&lock)
	digest := digest_of(clip)
	if digest == current { return }

	if clip.mime == "image/png" {
		if received, ok := inbox_store_image(clip.data); ok {
			defer received_destroy(received)
			if offer_all(received) { current = digest; return }
		}
	}

	command: []string
	switch {
	case wayland:                   command = {"wl-copy", "-t", clip.mime}
	case clip.mime == "text/plain": command = {"xclip", "-selection", "clipboard"}
	case:                           command = {"xclip", "-selection", "clipboard", "-t", clip.mime}
	}

	// Both tools fork to keep serving the selection, so only stdin is ours.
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

// Offers files, and a picture as data too, so that it pastes into an editor as
// well as into a file manager. That takes an X11 selection. Most Wayland
// compositors pass one on through XWayland, but not all, so look if it arrived.
@(private = "file")
offer_all :: proc(received: Received) -> bool {
	if !offer(received) { return false }
	if !wayland { return true }
	for _ in 0 ..< 10 {
		time.sleep(50 * time.Millisecond)
		types, ok := capture_unlocked("wl-paste", "--list-types")
		defer delete(types)
		if ok && strings.contains(string(types), OWN_MARK) { return true }
	}
	return false
}

// Offers received files, all of which are already on disk.
clipboard_apply_files :: proc(received: Received) {
	sync.guard(&lock)
	defer received_destroy(received)
	fmt.println("Received", len(received.paths), "files" if len(received.paths) != 1 else "file")
	if offer_all(received) { current = {}; return }
	if !wayland { return }
	// wl-copy offers a single type: the picture if there is one, else the files.
	type, data := "text/uri-list", transmute([]byte)uri_list(received.paths, "\r\n")
	digest := digest_of({mime = "files", data = transmute([]byte)files_fingerprint(received.paths)})
	if len(received.image) > 0 {
		type, data = "image/png", received.image
		digest = digest_of({mime = type, data = data})
	}
	r, w, pipe_err := os.pipe()
	if pipe_err != nil { return }
	process, err := os.process_start({command = {"wl-copy", "-t", type}, stdin = r})
	os.close(r)
	if err != nil { os.close(w); return }
	current = digest
	_, _ = os.write(w, data)
	os.close(w)
	_, _ = os.process_wait(process)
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

// For callers that hold `lock` already.
@(private = "file")
capture_unlocked :: proc(command: ..string) -> (out: []byte, ok: bool) {
	process, r := start_reading(command) or_return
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
	listing: []byte
	if wayland { listing = capture("wl-paste", "--list-types") or_return
	} else { listing = capture("xclip", "-selection", "clipboard", "-o", "-t", "TARGETS") or_return }
	defer delete(listing)
	types := strings.split_lines(strings.trim_space(string(listing)), context.temp_allocator)
	has :: proc(types: []string, type: string) -> bool { return slice.contains(types, type) }

	if has(types, OWN_MARK) { return } // What we offer ourselves.

	// Files that are being moved stay here. Copied ones are sent.
	read_type :: proc(type: string) -> string {
		out: []byte
		read_ok: bool
		if wayland { out, read_ok = capture("wl-paste", "--no-newline", "--type", type)
		} else { out, read_ok = capture("xclip", "-selection", "clipboard", "-o", "-t", type) }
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
		if wayland { clip.data = capture("wl-paste", "--no-newline", "--type", "text") or_return
		} else { clip.data = capture("xclip", "-selection", "clipboard", "-o", "-t", "UTF8_STRING") or_return }
	case has(types, "image/png"):
		mime = "image/png"
		if wayland { clip.data = capture("wl-paste", "--type", "image/png") or_return
		} else { clip.data = capture("xclip", "-selection", "clipboard", "-o", "-t", "image/png") or_return }
	case:
		return
	}
	if len(clip.data) == 0 { delete(clip.data); return {}, nil, false }
	clip.mime = strings.clone(mime)
	return clip, nil, true
}

// Returns only if watching isn't possible or stops.
@(private = "file")
watch_wayland :: proc() {
	r, w, pipe_err := os.pipe()
	if pipe_err != nil { return }
	defer os.close(r)
	sync.lock(&lock)
	process, err := os.process_start({command = {"wl-paste", "--watch", "echo"}, stdout = w})
	sync.unlock(&lock)
	os.close(w)
	if err != nil { return }

	buffer: [256]byte
	for { // One line per change, and lines that pile up count as one.
		free_all(context.temp_allocator)
		n, read_err := os.read(r, buffer[:])
		if read_err != nil || n <= 0 { break }
		wayland = true
		changed()
	}
	_, _ = os.process_wait(process)
	// It worked before, so the compositor went away. Let the service restart us.
	if wayland { die("Lost the Wayland compositor") }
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
	if d == nil { die("No graphical session found: neither a usable WAYLAND_DISPLAY nor DISPLAY") }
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
