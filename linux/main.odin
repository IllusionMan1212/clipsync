// The ClipSync daemon and its small command line.
package clipsync

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"

import cc "../core"

USAGE :: `clipsync, clipboard sync between this PC and your phone

  clipsync run             sync until stopped (this is what the service runs)
  clipsync pair            show a QR code for a new phone
  clipsync devices         list paired phones
  clipsync unpair <name>   forget a phone

  run also takes --skip-secrets, to not send copies that a password manager
  marks as sensitive.`

main :: proc() {
	args := os.args[1:]
	command := args[0] if len(args) > 0 else "help"
	store_open()
	switch command {
	case "run":
		skip_secrets := len(args) > 1 && args[1] == "--skip-secrets"
		run(skip_secrets)
	case "pair":
		pair()
	case "devices":
		devices := devices_load()
		if len(devices) == 0 { fmt.println("No phones paired yet. Run: clipsync pair") }
		for d in devices { fmt.println(d.name) }
	case "unpair":
		if len(args) < 2 { die("Which phone? See: clipsync devices") }
		name := strings.join(args[1:], " ")
		if !device_forget(name) { die("No paired phone is called", name) }
		fmt.println("Forgot", name)
	case "help", "--help", "-h":
		fmt.println(USAGE)
	case:
		die(USAGE)
	}
}

die :: proc(args: ..any) -> ! {
	fmt.eprintln(..args)
	os.exit(1)
}

pair :: proc() {
	PAIR_MINUTES :: 5
	pub, ok := cc.public_key(key_load())
	if !ok { die("This PC's key file is damaged:", path_of("key")) }

	if !daemon_running() { die("The daemon isn't running. Start it with: systemctl --user start clipsync") }

	p := cc.Pairing{key = pub, port = cc.PORT}
	p.count = local_addresses(p.addresses[:])
	if p.count == 0 { die("This PC has no network address. Connect it to your network first.") }
	p.secret = offer_create(PAIR_MINUTES * time.Minute)

	code := cc.pairing_encode(p)
	qr, _ := cc.qr_encode(code)
	print_qr(qr)
	fmt.println("Scan this in the ClipSync app, or paste the code below into it.")
	fmt.println(code)
	fmt.printfln("\nWaiting for the phone, for up to %d minutes...", PAIR_MINUTES)

	for offer_pending() { time.sleep(300 * time.Millisecond) }
	if name, paired := offer_result(p.secret); paired {
		fmt.println("Paired with", name)
	} else {
		die("The code expired or was replaced. Run clipsync pair again.")
	}
}

print_qr :: proc(qr: cc.QR) {
	QUIET :: 2
	qr := qr
	dark :: proc(qr: ^cc.QR, x, y: int) -> bool {
		return x >= 0 && y >= 0 && x < cc.QR_SIZE && y < cc.QR_SIZE && qr[y][x]
	}
	// Two modules per character cell, in fixed black on white so that it also
	// scans from a dark terminal.
	for y := -QUIET; y < cc.QR_SIZE + QUIET; y += 2 {
		fmt.print("\x1b[30;107m")
		for x in -QUIET ..< cc.QR_SIZE + QUIET {
			top, bottom := dark(&qr, x, y), dark(&qr, x, y + 1)
			fmt.print("█" if top && bottom else "▀" if top else "▄" if bottom else " ")
		}
		fmt.println("\x1b[0m")
	}
}

local_addresses :: proc(out: [][4]byte) -> (count: int) {
	interfaces, err := net.enumerate_interfaces()
	if err != nil { return }
	defer net.destroy_interfaces(interfaces)
	for i in interfaces {
		// Container bridges are never reachable from a phone.
		name := i.adapter_name
		if strings.has_prefix(name, "docker") || strings.has_prefix(name, "br-") ||
		   strings.has_prefix(name, "veth") || strings.has_prefix(name, "virbr") {
			continue
		}
		for lease in i.unicast {
			a := lease.address.(net.IP4_Address) or_continue
			if a[0] == 127 || a[0] == 169 && a[1] == 254 || count == len(out) { continue }
			out[count] = transmute([4]byte)a
			count += 1
		}
	}
	return
}

host_name :: proc() -> string {
	data, err := os.read_entire_file("/proc/sys/kernel/hostname", context.allocator)
	name := strings.trim_space(string(data))
	return name if err == nil && name != "" else "Linux PC"
}
