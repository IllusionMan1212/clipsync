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

clipboard_watch :: proc(on_copy: On_Copy) {
	if os.get_env("WAYLAND_DISPLAY", context.temp_allocator) != "" {
		watch_wayland(on_copy)
		fmt.println("This desktop has no data-control protocol (or wl-clipboard is missing). Using X11 instead.")
	}
	watch_x11(on_copy)
}

clipboard_apply :: proc(clip: cc.Clip) {
	if clip.mime != "text/plain" && clip.mime != "image/png" { return }
	sync.guard(&lock)
	digest := digest_of(clip)
	if digest == current { return }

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
changed :: proc(on_copy: On_Copy) {
	clip, ok := read_clipboard()
	if !ok { return }
	defer cc.clip_destroy(&clip)
	{
		sync.guard(&lock)
		digest := digest_of(clip)
		if digest == current { return }
		current = digest
	}
	on_copy(clip)
}

@(private = "file")
capture :: proc(command: ..string) -> (out: []byte, ok: bool) {
	r, w, pipe_err := os.pipe()
	if pipe_err != nil { return }
	defer os.close(r)
	sync.lock(&lock)
	process, err := os.process_start({command = command, stdout = w})
	sync.unlock(&lock)
	os.close(w)
	if err != nil { return }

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
read_clipboard :: proc() -> (clip: cc.Clip, ok: bool) {
	listing: []byte
	if wayland { listing = capture("wl-paste", "--list-types") or_return
	} else { listing = capture("xclip", "-selection", "clipboard", "-o", "-t", "TARGETS") or_return }
	defer delete(listing)
	types := strings.split_lines(strings.trim_space(string(listing)), context.temp_allocator)
	has :: proc(types: []string, type: string) -> bool { return slice.contains(types, type) }

	// Copied files would arrive as paths that mean nothing on another device.
	if has(types, "x-special/gnome-copied-files") || has(types, "application/x-kde-cutselection") { return }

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
	if len(clip.data) == 0 { delete(clip.data); return {}, false }
	clip.mime = strings.clone(mime)
	return clip, true
}

// Returns only if watching isn't possible or stops.
@(private = "file")
watch_wayland :: proc(on_copy: On_Copy) {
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
		changed(on_copy)
	}
	_, _ = os.process_wait(process)
	// It worked before, so the compositor went away. Let the service restart us.
	if wayland { die("Lost the Wayland compositor") }
}

@(private = "file")
watch_x11 :: proc(on_copy: On_Copy) {
	Display :: distinct rawptr
	x: struct {
		XOpenDisplay:       proc "c" (name: cstring) -> Display,
		XDefaultRootWindow: proc "c" (d: Display) -> uint,
		XInternAtom:        proc "c" (d: Display, name: cstring, only_if_exists: i32) -> uint,
		XNextEvent:         proc "c" (d: Display, event: ^[24]int) -> i32,
	}
	fixes: struct {
		XFixesQueryExtension:       proc "c" (d: Display, event_base, error_base: ^i32) -> i32,
		XFixesSelectSelectionInput: proc "c" (d: Display, window, selection, mask: uint),
	}
	// Loaded at run time, so that a pure Wayland system needs no X libraries.
	_, x_ok := dynlib.initialize_symbols(&x, "libX11.so.6")
	_, fixes_ok := dynlib.initialize_symbols(&fixes, "libXfixes.so.3")
	if !x_ok || !fixes_ok { die("Can't load libX11 and libXfixes") }

	d := x.XOpenDisplay(nil)
	if d == nil { die("No graphical session found: neither a usable WAYLAND_DISPLAY nor DISPLAY") }
	event_base, error_base: i32
	if fixes.XFixesQueryExtension(d, &event_base, &error_base) == 0 { die("The X server lacks XFixes") }
	fixes.XFixesSelectSelectionInput(d, x.XDefaultRootWindow(d), x.XInternAtom(d, "CLIPBOARD", 0), 1)

	changed(on_copy)
	event: [24]int
	for {
		free_all(context.temp_allocator)
		x.XNextEvent(d, &event) // If the server goes away, Xlib exits the process.
		if (cast(^i32)&event)^ != event_base { continue }
		time.sleep(20 * time.Millisecond) // Let the new owner settle.
		changed(on_copy)
	}
}
