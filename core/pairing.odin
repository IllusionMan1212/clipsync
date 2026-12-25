package clipcore

import "core:crypto/hash"
import "core:encoding/base64"
import "core:strings"

PAIR_PREFIX   :: "clipsync:"
MAX_ADDRESSES :: 3

@(private) PAIR_VERSION :: 1

// What the QR code carries: the PC's identity, a one-time secret, and where to find it.
Pairing :: struct {
	key:       Key,
	secret:    Secret,
	port:      u16,
	addresses: [MAX_ADDRESSES][4]byte,
	count:     int,
}

pairing_encode :: proc(p: Pairing, allocator := context.allocator) -> string {
	p := p
	raw: [dynamic]byte
	defer delete(raw)
	append(&raw, PAIR_VERSION)
	append(&raw, ..p.key[:])
	append(&raw, ..p.secret[:])
	append(&raw, u8(p.port >> 8), u8(p.port), u8(p.count))
	for &a in p.addresses[:p.count] { append(&raw, ..a[:]) }
	body := base64.encode(raw[:], base64.ENC_URL_TABLE)
	defer delete(body)
	return strings.concatenate({PAIR_PREFIX, strings.trim_right(body, "=")}, allocator)
}

pairing_decode :: proc(text: string) -> (p: Pairing, ok: bool) {
	code := strings.trim_space(text)
	if !strings.has_prefix(code, PAIR_PREFIX) || len(code) > 200 { return }
	body, padding := code[len(PAIR_PREFIX):], "==="
	padded := strings.concatenate({body, padding[:(4 - len(body) % 4) % 4]})
	defer delete(padded)
	raw, err := base64.decode(padded, base64.DEC_URL_TABLE)
	defer delete(raw)
	if err != nil || len(raw) < 52 || raw[0] != PAIR_VERSION { return }
	copy(p.key[:], raw[1:])
	copy(p.secret[:], raw[33:])
	p.port = u16(raw[49]) << 8 | u16(raw[50])
	p.count = int(raw[51])
	if p.count > MAX_ADDRESSES || len(raw) != 52 + 4 * p.count { return }
	for i in 0 ..< p.count { copy(p.addresses[i][:], raw[52 + 4 * i:]) }
	return p, true
}

// Discovery: the phone broadcasts a probe naming the PC it wants, and that PC
// answers from its own address with the same bytes under a different tag. It
// only locates a PC. Trust always comes from the Noise handshake.
PROBE_SIZE :: 12

discovery_packet :: proc(tag: string, pc: Key) -> (packet: [PROBE_SIZE]byte) {
	pc := pc
	digest: [32]byte
	hash.hash_bytes_to_buffer(.SHA256, pc[:], digest[:])
	copy(packet[:4], tag)
	copy(packet[4:], digest[:8])
	return
}
