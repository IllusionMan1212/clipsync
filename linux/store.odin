package clipsync

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import cc "../core"

// State lives in ~/.config/clipsync, readable only by its owner:
//   key      this PC's private key
//   devices  one paired phone per line: public key in hex, then its name
//   offer    the open pairing offer: expiry and secret, written by `clipsync pair`
//   paired   the last accepted offer: secret, then the phone's name
//
// The offer and paired files are how `clipsync pair` talks to the daemon.

@(private = "file") PRIVATE :: os.Permissions{.Read_User, .Write_User}
@(private = "file") dir: string

Device :: struct { key: cc.Key, name: string }

store_open :: proc() {
	config, err := os.user_config_dir(context.allocator)
	if err != nil { die("Can't find your config folder") }
	dir = strings.concatenate({config, "/clipsync"})
	if make_err := os.make_directory_all(dir, PRIVATE + {.Execute_User}); make_err != nil && !os.exists(dir) {
		die("Can't create", dir, make_err)
	}
}

path_of :: proc(name: string) -> string {
	return strings.concatenate({dir, "/", name}, context.temp_allocator)
}

// Replaces the file in one step, so that a reader never sees half of it.
@(private = "file")
save :: proc(name, data: string) {
	temp := strings.concatenate({path_of(name), ".new"}, context.temp_allocator)
	err := os.write_entire_file(temp, data, PRIVATE)
	if err == nil { err = os.rename(temp, path_of(name)) }
	if err != nil { die("Can't write", path_of(name), err) }
}

@(private = "file")
load :: proc(name: string) -> (string, bool) {
	data, err := os.read_entire_file(path_of(name), context.temp_allocator)
	return string(data), err == nil
}

@(private = "file")
hex_of :: proc(b: []byte) -> string { return string(hex.encode(b, context.temp_allocator)) }

@(private = "file")
from_hex :: proc(text: string, out: []byte) -> bool {
	b, err := hex.decode(transmute([]byte)text, context.temp_allocator)
	return err == nil && copy(out, b) == len(out) && len(b) == len(out)
}

key_load :: proc() -> (key: cc.Key) {
	if text, found := load("key"); found {
		if !from_hex(strings.trim_space(text), key[:]) { die("This PC's key file is damaged:", path_of("key")) }
		return
	}
	if os.exists(path_of("key")) { die("Can't read", path_of("key")) }
	ok: bool
	key, ok = cc.generate_key()
	if !ok { die("Can't generate a key") }
	save("key", hex_of(key[:]))
	return
}

devices_load :: proc() -> []Device {
	text, _ := load("devices")
	devices := make([dynamic]Device, context.temp_allocator)
	for line in strings.split_lines_iterator(&text) {
		if len(line) < 66 { continue }
		d := Device{name = line[65:]}
		if from_hex(line[:64], d.key[:]) { append(&devices, d) }
	}
	return devices[:]
}

@(private = "file")
devices_save :: proc(devices: []Device) {
	b := strings.builder_make(context.temp_allocator)
	for d in devices {
		d := d
		fmt.sbprintfln(&b, "%s %s", hex_of(d.key[:]), d.name)
	}
	save("devices", strings.to_string(b))
}

device_known :: proc(key: cc.Key) -> bool {
	for d in devices_load() { if d.key == key { return true } }
	return false
}

device_add :: proc(key: cc.Key, name: string) {
	kept := make([dynamic]Device, context.temp_allocator)
	for d in devices_load() { if d.key != key { append(&kept, d) } }
	append(&kept, Device{key, name if name != "" else "Phone"})
	devices_save(kept[:])
}

device_forget :: proc(name: string) -> bool {
	kept := make([dynamic]Device, context.temp_allocator)
	devices := devices_load()
	for d in devices { if d.name != name { append(&kept, d) } }
	if len(kept) == len(devices) { return false }
	devices_save(kept[:])
	return true
}

offer_create :: proc(valid_for: time.Duration) -> (secret: cc.Secret) {
	crypto.rand_bytes(secret[:])
	expiry := time.to_unix_seconds(time.time_add(time.now(), valid_for))
	os.remove(path_of("paired"))
	save("offer", fmt.tprintf("%d %s", expiry, hex_of(secret[:])))
	return
}

@(private = "file")
offer_load :: proc() -> (secret: cc.Secret, ok: bool) {
	text := load("offer") or_return
	space := strings.index_byte(text, ' ')
	if space < 0 { return }
	expiry := strconv.parse_i64(text[:space]) or_return
	if time.to_unix_seconds(time.now()) > expiry {
		os.remove(path_of("offer"))
		return
	}
	ok = from_hex(text[space + 1:], secret[:])
	return
}

offer_pending :: proc() -> bool {
	_, ok := offer_load()
	return ok
}

// Checks a phone's secret and uses the offer up if it matches.
offer_take :: proc(secret: cc.Secret, name: string) -> bool {
	secret := secret
	want, ok := offer_load()
	if !ok || crypto.compare_constant_time(want[:], secret[:]) != 1 { return false }
	save("paired", fmt.tprintf("%s %s", hex_of(secret[:]), name))
	os.remove(path_of("offer"))
	return true
}

offer_result :: proc(secret: cc.Secret) -> (name: string, ok: bool) {
	secret := secret
	text := load("paired") or_return
	if !strings.has_prefix(text, hex_of(secret[:])) { return }
	return strings.clone(text[len(secret) * 2 + 1:]), true
}
