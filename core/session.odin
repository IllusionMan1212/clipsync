// The transport-agnostic heart of ClipSync, shared by the Linux daemon and the
// Android app. A Session never touches a socket: feed it received bytes, send
// whatever lands in `out`, and drain `events`.
//
// Security: every connection is a Noise IK handshake. The phone (initiator)
// knows the PC's key from the pairing QR code, and the PC only accepts phones
// it has paired with, or one that presents the current one-time pairing secret.
package clipcore

import "core:crypto/ecdh"
import "core:crypto/noise"
import "core:slice"
import "core:strings"

KEY_SIZE    :: 32
SECRET_SIZE :: 16
PORT        :: 47823
MAX_CLIP    :: 16 * 1024 * 1024

@(private) PROTOCOL :: "Noise_IK_25519_ChaChaPoly_BLAKE2s"
@(private) PROLOGUE :: "clipsync/1"
@(private) CHUNK    :: 32 * 1024
@(private) MAX_MESSAGE :: MAX_CLIP + 512
@(private) MAX_NAME :: 64

Key    :: [KEY_SIZE]byte
Secret :: [SECRET_SIZE]byte

Clip :: struct {
	sensitive: bool,
	mime:      string,
	data:      []byte,
}

Ready :: struct {} // The peer has proven that it holds its key.
Pong  :: struct {}

// Events are owned by whoever drains them; release them with event_destroy.
Event :: union { Ready, Pong, Clip, Files_Begin, Files_Data, Files_End }

Error :: enum { None, Closed, Bad_Key, Handshake, Unauthorized, Decrypt, Malformed, Too_Large, Not_Ready }

Authorize :: #type proc(user: rawptr, peer: Key, secret: Secret, name: string) -> bool

@(private) Kind  :: enum u8 { Ping = 1, Pong = 2, Clip = 3, Files_Begin = 4, Files_Data = 5, Files_End = 6 }
@(private) Phase :: enum { Handshake, Unconfirmed, Open, Failed }

Session :: struct {
	peer:      Key,
	peer_name: string,
	out:       [dynamic]byte,
	events:    [dynamic]Event,

	initiator: bool,
	phase:     Phase,
	hs:        noise.Handshake_State,
	cs:        noise.Cipher_States,
	name:      string,
	input:     [dynamic]byte,
	message:   [dynamic]byte,
	expected:  i64, // Bytes still to come in the incoming batch of files.
	receiving: bool,
	authorize: Authorize,
	user:      rawptr,
}

generate_key :: proc() -> (key: Key, ok: bool) {
	priv: ecdh.Private_Key
	defer ecdh.private_key_clear(&priv)
	ecdh.private_key_generate(&priv, .X25519) or_return
	ecdh.private_key_bytes(&priv, key[:])
	return key, true
}

public_key :: proc(key: Key) -> (pub: Key, ok: bool) {
	key := key
	priv: ecdh.Private_Key
	defer ecdh.private_key_clear(&priv)
	ecdh.private_key_set_bytes(&priv, .X25519, key[:]) or_return
	ecdh.private_key_public_bytes(&priv, pub[:])
	return pub, true
}

// session_connect starts the phone's side. `secret` is only non-zero while pairing.
session_connect :: proc(s: ^Session, key, peer: Key, secret: Secret, name: string) -> Error {
	key, peer, secret := key, peer, secret
	priv: ecdh.Private_Key
	pub:  ecdh.Public_Key
	defer ecdh.private_key_clear(&priv)
	if !ecdh.private_key_set_bytes(&priv, .X25519, key[:]) || !ecdh.public_key_set_bytes(&pub, .X25519, peer[:]) {
		return .Bad_Key
	}
	s.initiator = true
	s.peer = peer
	s.name = strings.clone(clamp_name(name))
	if noise.handshake_init(&s.hs, true, transmute([]byte)string(PROLOGUE), &priv, &pub, PROTOCOL) != .Ok {
		return fail(s, .Handshake)
	}

	hello: [dynamic]byte
	defer delete(hello)
	append(&hello, ..secret[:])
	append(&hello, s.name)
	message, status := noise.handshake_write_message(&s.hs, hello[:])
	defer delete(message)
	if status != .Ok && status != .Handshake_Pending {
		return fail(s, .Handshake)
	}
	put_frame(s, message)
	return .None
}

// session_accept prepares the PC's side, which waits for a phone's hello.
session_accept :: proc(s: ^Session, key: Key, name: string, authorize: Authorize, user: rawptr) -> Error {
	key := key
	priv: ecdh.Private_Key
	defer ecdh.private_key_clear(&priv)
	if !ecdh.private_key_set_bytes(&priv, .X25519, key[:]) {
		return .Bad_Key
	}
	s.name = strings.clone(clamp_name(name))
	s.authorize = authorize
	s.user = user
	if noise.handshake_init(&s.hs, false, transmute([]byte)string(PROLOGUE), &priv, nil, PROTOCOL) != .Ok {
		return fail(s, .Handshake)
	}
	return .None
}

session_destroy :: proc(s: ^Session) {
	noise.handshake_reset(&s.hs)
	noise.cipherstates_reset(&s.cs)
	for &e in s.events { event_destroy(&e) }
	slice.zero(s.message[:])
	delete(s.events)
	delete(s.out)
	delete(s.input)
	delete(s.message)
	delete(s.name)
	delete(s.peer_name)
	s^ = {}
}

clip_destroy :: proc(c: ^Clip) {
	delete(c.mime)
	delete(c.data)
	c^ = {}
}

event_destroy :: proc(event: ^Event) {
	#partial switch &e in event {
	case Clip:        clip_destroy(&e)
	case Files_Begin: files_destroy(e.files)
	case Files_Data:  delete(e.data)
	}
}

session_is_open :: proc(s: ^Session) -> bool { return s.phase == .Open }

// session_feed consumes received bytes. Any error is fatal to the connection.
session_feed :: proc(s: ^Session, bytes: []byte) -> Error {
	if s.phase == .Failed { return .Closed }
	append(&s.input, ..bytes)

	used := 0
	for len(s.input) - used >= 2 {
		size := int(s.input[used]) << 8 | int(s.input[used + 1])
		if len(s.input) - used - 2 < size { break }
		frame := s.input[used + 2:][:size]
		used += 2 + size

		err: Error
		if s.phase == .Handshake { err = handshake_frame(s, frame) } else { err = transport_frame(s, frame) }
		if err != .None { return fail(s, err) }
	}
	remove_range(&s.input, 0, used)
	return .None
}

session_ping :: proc(s: ^Session) -> Error {
	if s.phase != .Open { return .Not_Ready }
	return send(s, {u8(Kind.Ping)})
}

session_send_clip :: proc(s: ^Session, clip: Clip) -> Error {
	if s.phase != .Open { return .Not_Ready }
	if len(clip.data) > MAX_CLIP || len(clip.mime) > 255 { return .Too_Large }
	message := make([dynamic]byte, 0, len(clip.data) + len(clip.mime) + 3)
	defer { slice.zero(message[:]); delete(message) }
	append(&message, u8(Kind.Clip), u8(clip.sensitive), u8(len(clip.mime)))
	append(&message, clip.mime)
	append(&message, ..clip.data)
	return send(s, message[:])
}

@(private)
handshake_frame :: proc(s: ^Session, frame: []byte) -> Error {
	payload, status := noise.handshake_read_message(&s.hs, frame)
	defer delete(payload)

	if s.initiator {
		if status != .Handshake_Complete { return .Handshake }
		s.peer_name = strings.clone(clamp_name(string(payload)))
		if noise.handshake_split(&s.hs, &s.cs) != .Ok { return .Handshake }
		s.phase = .Open
		append(&s.events, Ready{})
		// The PC trusts the connection only once something decrypts, which also
		// makes a replayed hello useless.
		return session_ping(s)
	}

	if status != .Handshake_Pending || len(payload) < SECRET_SIZE { return .Handshake }
	ecdh.public_key_bytes(&s.hs.rs, s.peer[:])
	secret: Secret
	copy(secret[:], payload)
	s.peer_name = strings.clone(clamp_name(string(payload[SECRET_SIZE:])))
	if s.authorize == nil || !s.authorize(s.user, s.peer, secret, s.peer_name) { return .Unauthorized }

	reply, reply_status := noise.handshake_write_message(&s.hs, transmute([]byte)s.name)
	defer delete(reply)
	if reply_status != .Handshake_Complete { return .Handshake }
	if noise.handshake_split(&s.hs, &s.cs) != .Ok { return .Handshake }
	put_frame(s, reply)
	s.phase = .Unconfirmed
	return .None
}

@(private)
transport_frame :: proc(s: ^Session, frame: []byte) -> Error {
	plain, status := noise.open_message(&s.cs, nil, frame)
	defer delete(plain)
	if status != .Ok { return .Decrypt }
	if len(plain) < 1 { return .Malformed }
	if s.phase == .Unconfirmed {
		s.phase = .Open
		append(&s.events, Ready{})
	}
	if len(s.message) + len(plain) - 1 > MAX_MESSAGE { return .Too_Large }
	append(&s.message, ..plain[1:])
	if plain[0] == 0 { return .None } // More chunks follow.

	defer { slice.zero(s.message[:]); clear(&s.message) }
	m := s.message[:]
	if len(m) == 0 { return .Malformed }
	#partial switch Kind(m[0]) {
	case .Ping:
		return send(s, {u8(Kind.Pong)})
	case .Pong:
		append(&s.events, Pong{})
	case .Clip:
		if len(m) < 3 || len(m) < 3 + int(m[2]) { return .Malformed }
		mime, data := m[3:][:m[2]], m[3 + int(m[2]):]
		append(&s.events, Clip{m[1] & 1 != 0, strings.clone(string(mime)), slice.clone(data)})
	case .Files_Begin, .Files_Data, .Files_End:
		return files_message(s, Kind(m[0]), m[1:])
	case: // Ignore kinds added by newer versions.
	}
	return .None
}

@(private)
send :: proc(s: ^Session, message: []byte) -> Error {
	rest := message
	plain: [CHUNK + 1]byte
	defer slice.zero(plain[:])
	for {
		n := copy(plain[1:], rest)
		rest = rest[n:]
		plain[0] = u8(len(rest) == 0)
		sealed, status := noise.seal_message(&s.cs, nil, plain[:n + 1])
		defer delete(sealed)
		if status != .Ok { return fail(s, .Decrypt) }
		put_frame(s, sealed)
		if len(rest) == 0 { return .None }
	}
}

@(private)
put_frame :: proc(s: ^Session, frame: []byte) {
	append(&s.out, u8(len(frame) >> 8), u8(len(frame)))
	append(&s.out, ..frame)
}

@(private)
fail :: proc(s: ^Session, err: Error) -> Error {
	s.phase = .Failed
	return err
}

// Names end up in terminals and notifications, so cut at the first control
// character, and otherwise at a UTF-8 boundary.
@(private)
clamp_name :: proc(name: string) -> string {
	end := 0
	for r, i in name {
		if r < ' ' || r == 0x7f || r == '\uFFFD' || i > MAX_NAME - 4 { break }
		end = i + utf8_len(r)
	}
	return name[:end]
}

@(private)
utf8_len :: proc(r: rune) -> int {
	return 1 if r < 0x80 else 2 if r < 0x800 else 3 if r < 0x10000 else 4
}
