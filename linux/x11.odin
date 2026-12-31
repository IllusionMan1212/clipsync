package clipsync

import "core:dynlib"
import "core:strings"
import "core:sync"
import "core:thread"

// Owning the X11 clipboard ourselves. xclip can only offer one format, but a
// picture from the phone should paste as an image into an editor and as a file
// into a file manager, which takes several formats side by side. It also answers
// a request for Latin-1 text with UTF-8, which x11vnc passes on garbled.

OWN_MARK :: "application/x-clipsync" // Tells our watcher to look away.

Display :: distinct rawptr
Event   :: [24]int // Xlib's XEvent union. The fields sit at the offsets used below.

x: struct {
	XInitThreads:         proc "c" () -> i32,
	XOpenDisplay:         proc "c" (name: cstring) -> Display,
	XCloseDisplay:        proc "c" (d: Display) -> i32,
	XSetErrorHandler:     proc "c" (handler: proc "c" (d: Display, e: rawptr) -> i32) -> rawptr,
	XDefaultRootWindow:   proc "c" (d: Display) -> uint,
	XCreateSimpleWindow:  proc "c" (d: Display, parent: uint, x, y: i32, w, h, border: u32, border_color, background: uint) -> uint,
	XInternAtom:          proc "c" (d: Display, name: cstring, only_if_exists: i32) -> uint,
	XNextEvent:           proc "c" (d: Display, event: ^Event) -> i32,
	XSendEvent:           proc "c" (d: Display, window: uint, propagate: i32, mask: int, event: ^Event) -> i32,
	XSelectInput:         proc "c" (d: Display, window: uint, mask: int) -> i32,
	XFlush:               proc "c" (d: Display) -> i32,
	XSetSelectionOwner:   proc "c" (d: Display, selection, window, time: uint) -> i32,
	XGetSelectionOwner:   proc "c" (d: Display, selection: uint) -> uint,
	XChangeProperty:      proc "c" (d: Display, window, property, type: uint, format, mode: i32, data: rawptr, count: i32) -> i32,
}

// Loaded at run time, so that building needs no X development packages.
x11_load :: proc() -> bool {
	@(static) once: sync.Once
	@(static) ok: bool
	sync.once_do(&once, proc() {
		_, ok = dynlib.initialize_symbols(&x, "libX11.so.6")
		if !ok { return }
		x.XInitThreads()
		// A window that disappears while we answer it is no reason to exit.
		x.XSetErrorHandler(proc "c" (d: Display, e: rawptr) -> i32 { return 0 })
	})
	return ok
}

@(private = "file")
Format :: struct { atom: uint, data: []byte }

@(private = "file")
Owner :: struct {
	display:   Display,
	window:    uint,
	clipboard: uint,
	formats:   [dynamic]Format,
	buffers:   [dynamic][]byte, // What the formats point into, which they can share.
}

// A transfer too large for one property, sent piece by piece (ICCCM's INCR).
@(private = "file")
Transfer :: struct { window, property, type: uint, rest: []byte }

@(private = "file") CHUNK :: 128 * 1024

// Each offer takes the clipboard, and serves it until another program does.
// Takes ownership of nothing.
offer_files :: proc(r: Received) -> bool {
	o := owner_open() or_return
	if len(r.image) > 0 { add(o, string(r.image), "image/png") }
	add(o, strings.concatenate({"copy\n", uri_list(r.paths, "\n")}, context.temp_allocator), GNOME_FILES)
	add(o, strings.concatenate({uri_list(r.paths, "\r\n"), "\r\n"}, context.temp_allocator), "text/uri-list")
	return take(o)
}

offer_text :: proc(text: string) -> bool {
	o := owner_open() or_return
	add(o, text, "UTF8_STRING", "text/plain;charset=utf-8", "text/plain")
	// STRING is Latin-1, so only answer it where that is the same as UTF-8. A
	// program that asks for nothing else must not get text it will misread.
	ascii := true
	for c in transmute([]byte)text { if c >= 0x80 { ascii = false; break } }
	if ascii { append(&o.formats, Format{XA_STRING, o.buffers[len(o.buffers) - 1]}) }
	return take(o)
}

@(private = "file") XA_STRING :: 31

@(private = "file")
owner_open :: proc() -> (o: ^Owner, ok: bool) {
	if !x11_load() { return }
	d := x.XOpenDisplay(nil)
	if d == nil { return }
	o = new(Owner)
	o.display = d
	o.window = x.XCreateSimpleWindow(d, x.XDefaultRootWindow(d), 0, 0, 1, 1, 0, 0, 0)
	o.clipboard = x.XInternAtom(d, "CLIPBOARD", 0)
	add(o, "1", OWN_MARK)
	return o, true
}

@(private = "file")
add :: proc(o: ^Owner, data: string, names: ..cstring) {
	buffer := transmute([]byte)strings.clone(data)
	append(&o.buffers, buffer)
	for name in names { append(&o.formats, Format{x.XInternAtom(o.display, name, 0), buffer}) }
}

@(private = "file")
take :: proc(o: ^Owner) -> bool {
	x.XSetSelectionOwner(o.display, o.clipboard, o.window, 0)
	if x.XGetSelectionOwner(o.display, o.clipboard) != o.window {
		release(o)
		return false
	}
	thread.create_and_start_with_poly_data(o, serve_selection, self_cleanup = true)
	return true
}

@(private = "file")
release :: proc(o: ^Owner) {
	x.XCloseDisplay(o.display)
	for b in o.buffers { delete(b) }
	delete(o.buffers)
	delete(o.formats)
	free(o)
}

@(private = "file")
serve_selection :: proc(o: ^Owner) {
	DESTROY_NOTIFY, PROPERTY_NOTIFY, SELECTION_CLEAR, SELECTION_REQUEST, SELECTION_NOTIFY :: 17, 28, 29, 30, 31
	PROPERTY_CHANGE_MASK, STRUCTURE_NOTIFY_MASK :: 1 << 22, 1 << 17
	XA_ATOM, XA_INTEGER :: 4, 19

	d := o.display
	targets := x.XInternAtom(d, "TARGETS", 0)
	incr := x.XInternAtom(d, "INCR", 0)
	transfers: [dynamic]Transfer
	defer delete(transfers)
	defer release(o)

	lost := false
	event: Event
	for !lost || len(transfers) > 0 { // Finish what a program is still reading.
		x.XNextEvent(d, &event)
		switch (^i32)(&event)^ {
		case SELECTION_CLEAR:
			lost = true
		case SELECTION_REQUEST:
			requestor, selection, target, property, time :=
				uint(event[5]), uint(event[6]), uint(event[7]), uint(event[8]), uint(event[9])
			if property == 0 { property = target }

			answered := false
			if target == targets {
				atoms := make([dynamic]uint, context.temp_allocator)
				append(&atoms, targets)
				for f in o.formats { append(&atoms, f.atom) }
				x.XChangeProperty(d, requestor, property, XA_ATOM, 32, 0, raw_data(atoms), i32(len(atoms)))
				answered = true
			}
			for f in o.formats {
				if f.atom != target { continue }
				answered = true
				if len(f.data) <= CHUNK {
					x.XChangeProperty(d, requestor, property, target, 8, 0, raw_data(f.data), i32(len(f.data)))
					break
				}
				size := len(f.data)
				x.XSelectInput(d, requestor, PROPERTY_CHANGE_MASK | STRUCTURE_NOTIFY_MASK)
				x.XChangeProperty(d, requestor, property, incr, 32, 0, &size, 1)
				append(&transfers, Transfer{requestor, property, target, f.data})
			}

			reply: Event
			(^i32)(&reply)^ = SELECTION_NOTIFY
			reply[4], reply[5], reply[6] = int(requestor), int(selection), int(target)
			reply[7], reply[8] = int(property) if answered else 0, int(time)
			x.XSendEvent(d, requestor, 0, 0, &reply)
			x.XFlush(d)
		case DESTROY_NOTIFY: // A reader quit half way.
			#reverse for t, i in transfers {
				if t.window == uint(event[5]) { unordered_remove(&transfers, i) }
			}
		case PROPERTY_NOTIFY: // The reader deleted a piece, so it wants the next.
			window, atom, state := uint(event[4]), uint(event[5]), (^i32)(&event[7])^
			if state != 1 { continue }
			for &t, i in transfers {
				if t.window != window || t.property != atom { continue }
				n := min(len(t.rest), CHUNK)
				x.XChangeProperty(d, window, atom, t.type, 8, 0, raw_data(t.rest), i32(n))
				x.XFlush(d)
				t.rest = t.rest[n:]
				if n == 0 { unordered_remove(&transfers, i) } // The empty piece ends it.
				break
			}
		}
		free_all(context.temp_allocator)
	}
}
