// The Android app's door into the core. Everything crosses as a byte array or
// an integer, so the Kotlin side stays a thin declaration in Core.kt.
package clipjni

import "base:runtime"
import "core:slice"
import "core:sys/android"

import cc "../core"

Env   :: android.JNIEnv
Bytes :: android.jbyteArray

@(private) EVENT_READY :: 1
@(private) EVENT_PONG  :: 2
@(private) EVENT_CLIP  :: 3
@(private) EVENT_FILES_BEGIN :: 4
@(private) EVENT_FILES_DATA  :: 5
@(private) EVENT_FILES_END   :: 6

@(private)
take :: proc(env: ^Env, a: Bytes) -> []byte {
	if a == nil { return nil }
	n := env.GetArrayLength(env, a)
	out := make([]byte, n)
	if n > 0 { env.GetByteArrayRegion(env, a, 0, n, cast(^i8)raw_data(out)) }
	return out
}

@(private)
give :: proc(env: ^Env, b: []byte) -> Bytes {
	a := env.NewByteArray(env, i32(len(b)))
	if a != nil && len(b) > 0 { env.SetByteArrayRegion(env, a, 0, i32(len(b)), cast(^i8)raw_data(b)) }
	return a
}

@(private)
take_key :: proc(env: ^Env, a: Bytes) -> (k: cc.Key) {
	b := take(env, a)
	defer { slice.zero(b); delete(b) }
	copy(k[:], b)
	return
}

@(private)
session :: proc(handle: i64) -> ^cc.Session { return cast(^cc.Session)uintptr(handle) }

@(export)
Java_dev_clipsync_Core_generateKey :: proc "c" (env: ^Env, _: rawptr) -> Bytes {
	context = runtime.default_context()
	key, ok := cc.generate_key()
	return give(env, key[:]) if ok else nil
}

// Returns the raw pairing fields: key, secret, port, then four bytes per address.
@(export)
Java_dev_clipsync_Core_decodePairing :: proc "c" (env: ^Env, _: rawptr, text: Bytes) -> Bytes {
	context = runtime.default_context()
	t := take(env, text)
	defer delete(t)
	p, ok := cc.pairing_decode(string(t))
	if !ok { return nil }
	out: [dynamic]byte
	defer delete(out)
	append(&out, ..p.key[:])
	append(&out, ..p.secret[:])
	append(&out, u8(p.port >> 8), u8(p.port))
	for &a in p.addresses[:p.count] { append(&out, ..a[:]) }
	return give(env, out[:])
}

@(export)
Java_dev_clipsync_Core_discoveryPacket :: proc "c" (env: ^Env, _: rawptr, pc: Bytes, reply: u8) -> Bytes {
	context = runtime.default_context()
	packet := cc.discovery_packet("CSR1" if reply != 0 else "CSQ1", take_key(env, pc))
	return give(env, packet[:])
}

@(export)
Java_dev_clipsync_Core_connect :: proc "c" (env: ^Env, _: rawptr, key, peer, secret, name: Bytes) -> i64 {
	context = runtime.default_context()
	sec, nam := take(env, secret), take(env, name)
	defer { delete(sec); delete(nam) }
	one_time: cc.Secret
	copy(one_time[:], sec)
	s := new(cc.Session)
	if cc.session_connect(s, take_key(env, key), take_key(env, peer), one_time, string(nam)) != .None {
		cc.session_destroy(s)
		free(s)
		return 0
	}
	return i64(uintptr(s))
}

@(export)
Java_dev_clipsync_Core_destroy :: proc "c" (env: ^Env, _: rawptr, handle: i64) {
	context = runtime.default_context()
	cc.session_destroy(session(handle))
	free(session(handle))
}

@(export)
Java_dev_clipsync_Core_feed :: proc "c" (env: ^Env, _: rawptr, handle: i64, bytes: Bytes) -> i32 {
	context = runtime.default_context()
	b := take(env, bytes)
	defer delete(b)
	return i32(cc.session_feed(session(handle), b))
}

@(export)
Java_dev_clipsync_Core_ping :: proc "c" (env: ^Env, _: rawptr, handle: i64) -> i32 {
	context = runtime.default_context()
	return i32(cc.session_ping(session(handle)))
}

@(export)
Java_dev_clipsync_Core_sendClip :: proc "c" (env: ^Env, _: rawptr, handle: i64, sensitive: u8, mime, data: Bytes) -> i32 {
	context = runtime.default_context()
	m, d := take(env, mime), take(env, data)
	defer { delete(m); slice.zero(d); delete(d) }
	return i32(cc.session_send_clip(session(handle), {sensitive != 0, string(m), d}))
}

// Files go out as begin, any number of data calls, then end. The manifest is in
// the wire format described in core/files.odin.
@(export)
Java_dev_clipsync_Core_filesBegin :: proc "c" (env: ^Env, _: rawptr, handle: i64, manifest: Bytes) -> i32 {
	context = runtime.default_context()
	m := take(env, manifest)
	defer delete(m)
	files, ok := cc.manifest_decode(m)
	defer cc.files_destroy(files)
	if !ok { return i32(cc.Error.Malformed) }
	return i32(cc.session_files_begin(session(handle), files))
}

@(export)
Java_dev_clipsync_Core_filesData :: proc "c" (env: ^Env, _: rawptr, handle: i64, data: Bytes) -> i32 {
	context = runtime.default_context()
	d := take(env, data)
	defer delete(d)
	return i32(cc.session_files_data(session(handle), d))
}

@(export)
Java_dev_clipsync_Core_filesEnd :: proc "c" (env: ^Env, _: rawptr, handle: i64, complete: u8) -> i32 {
	context = runtime.default_context()
	return i32(cc.session_files_end(session(handle), complete != 0))
}

// Everything that must be written to the socket, in order.
@(export)
Java_dev_clipsync_Core_output :: proc "c" (env: ^Env, _: rawptr, handle: i64) -> Bytes {
	context = runtime.default_context()
	s := session(handle)
	a := give(env, s.out[:])
	clear(&s.out)
	return a
}

@(export)
Java_dev_clipsync_Core_peerName :: proc "c" (env: ^Env, _: rawptr, handle: i64) -> Bytes {
	context = runtime.default_context()
	return give(env, transmute([]byte)session(handle).peer_name)
}

// The next event or null. The first byte is the kind. A clip continues with a
// sensitive flag, the length of its MIME type, the MIME type and the data. A
// batch of files begins with its manifest and ends with a completeness flag.
@(export)
Java_dev_clipsync_Core_nextEvent :: proc "c" (env: ^Env, _: rawptr, handle: i64) -> Bytes {
	context = runtime.default_context()
	s := session(handle)
	if len(s.events) == 0 { return nil }
	event := s.events[0]
	defer cc.event_destroy(&event)
	ordered_remove(&s.events, 0)

	out: [dynamic]byte
	defer { slice.zero(out[:]); delete(out) }
	switch &e in event {
	case cc.Ready: append(&out, EVENT_READY)
	case cc.Pong:  append(&out, EVENT_PONG)
	case cc.Clip:
		reserve(&out, 3 + len(e.mime) + len(e.data))
		append(&out, EVENT_CLIP, u8(e.sensitive), u8(len(e.mime)))
		append(&out, e.mime)
		append(&out, ..e.data)
	case cc.Files_Begin:
		append(&out, EVENT_FILES_BEGIN)
		cc.manifest_encode(&out, e.files)
	case cc.Files_Data:
		append(&out, EVENT_FILES_DATA)
		append(&out, ..e.data)
	case cc.Files_End:
		append(&out, EVENT_FILES_END, u8(e.complete))
	}
	return give(env, out[:])
}
