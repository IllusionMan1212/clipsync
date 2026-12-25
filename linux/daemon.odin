package clipsync

import "core:fmt"
import "core:net"
import "core:slice"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "core:time"

import cc "../core"

// One connected phone. `lock` covers the session and writes to the socket, so
// that frames leave in the order they were encrypted.
Peer :: struct {
	socket:  net.TCP_Socket,
	session: cc.Session,
	lock:    sync.Mutex,
	ready:   bool, // Guarded by daemon.lock, like the list itself.
}

@(private = "file")
daemon: struct {
	key:          cc.Key,
	name:         string,
	lock:         sync.Mutex,
	peers:        [dynamic]^Peer,
	store_lock:   sync.Mutex,
	skip_secrets: bool,
}

@(private = "file") MAX_PEERS :: 32

run :: proc(skip_secrets: bool) {
	// A phone that vanishes mid-write must not take the daemon down.
	ignore := linux.Sig_Action{special = .SIG_IGN}
	linux.rt_sigaction(.SIGPIPE, &ignore, nil)

	daemon.key = key_load()
	daemon.name = host_name()
	daemon.skip_secrets = skip_secrets

	listener, err := net.listen_tcp({net.IP4_Any, cc.PORT})
	if err != nil { die("Can't listen on port", cc.PORT, "- is ClipSync already running?", err) }
	thread.create_and_start(answer_discovery, self_cleanup = true)
	thread.create_and_start(proc() { clipboard_watch(broadcast) }, self_cleanup = true)
	fmt.println("ClipSync is running on port", cc.PORT)

	for {
		socket, _, accept_err := net.accept_tcp(listener)
		if accept_err != nil {
			time.sleep(100 * time.Millisecond)
			continue
		}
		sync.lock(&daemon.lock)
		full := len(daemon.peers) >= MAX_PEERS
		peer: ^Peer
		if !full {
			peer = new(Peer)
			peer.socket = socket
			append(&daemon.peers, peer)
		}
		sync.unlock(&daemon.lock)
		if full { net.close(socket); continue }
		thread.create_and_start_with_poly_data(peer, serve, self_cleanup = true)
	}
}

daemon_running :: proc() -> bool {
	socket, err := net.dial_tcp(net.IP4_Loopback, cc.PORT)
	if err != nil { return false }
	net.close(socket)
	return true
}

@(private = "file")
serve :: proc(peer: ^Peer) {
	defer {
		sync.lock(&daemon.lock)
		if i, found := slice.linear_search(daemon.peers[:], peer); found { unordered_remove(&daemon.peers, i) }
		sync.unlock(&daemon.lock)
		// Out of the list, so nobody new can take the peer's lock. Wait out
		// anyone who still holds it.
		sync.lock(&peer.lock)
		net.close(peer.socket)
		if peer.ready { fmt.println("Disconnected:", peer.session.peer_name) }
		cc.session_destroy(&peer.session)
		sync.unlock(&peer.lock)
		free(peer)
	}
	net.set_option(peer.socket, .Send_Timeout, 10 * time.Second)
	net.set_option(peer.socket, .Receive_Timeout, 10 * time.Second) // Only for the handshake.
	if cc.session_accept(&peer.session, daemon.key, daemon.name, authorize, nil) != .None { return }

	buffer := make([]byte, 64 * 1024)
	defer delete(buffer)
	for {
		free_all(context.temp_allocator)
		n, err := net.recv_tcp(peer.socket, buffer)
		if err == .Interrupted { continue }
		if err != nil || n == 0 { return }

		sync.lock(&peer.lock)
		result := cc.session_feed(&peer.session, buffer[:n])
		sent := flush(peer)
		events := slice.clone(peer.session.events[:])
		clear(&peer.session.events)
		sync.unlock(&peer.lock)
		defer delete(events)

		for &event in events {
			switch &e in event {
			case cc.Ready:
				net.set_option(peer.socket, .Receive_Timeout, time.Duration(0))
				net.set_option(peer.socket, .Keep_Alive, true)
				admit(peer)
			case cc.Pong:
			case cc.Clip:
				clipboard_apply(e)
				cc.clip_destroy(&e)
			}
		}
		if result == .Unauthorized { fmt.println("Refused a phone that isn't paired:", peer.session.peer_name) }
		if result != .None || !sent { return }
	}
}

@(private = "file")
authorize :: proc(_: rawptr, key: cc.Key, secret: cc.Secret, name: string) -> bool {
	sync.guard(&daemon.store_lock)
	if secret != {} && offer_take(secret, name) {
		device_add(key, name)
		return true
	}
	return device_known(key)
}

// A phone that reconnects replaces its older connection, which may be half dead.
@(private = "file")
admit :: proc(peer: ^Peer) {
	sync.guard(&daemon.lock)
	for other in daemon.peers {
		if other != peer && other.ready && other.session.peer == peer.session.peer {
			net.shutdown(other.socket, .Both)
		}
	}
	peer.ready = true
	fmt.println("Connected:", peer.session.peer_name)
}

@(private = "file")
flush :: proc(peer: ^Peer) -> bool {
	defer clear(&peer.session.out)
	_, err := net.send_tcp(peer.socket, peer.session.out[:])
	return err == nil
}

// Sends a local copy to every phone. The phone passes it on to other PCs.
@(private = "file")
broadcast :: proc(clip: cc.Clip) {
	if clip.sensitive && daemon.skip_secrets { return }
	if len(clip.data) > cc.MAX_CLIP {
		fmt.println("Skipped a copy that is over 16 MB")
		return
	}
	sync.lock(&daemon.store_lock)
	devices := devices_load() // Unpairing takes effect here and on reconnect.
	sync.unlock(&daemon.store_lock)

	sync.guard(&daemon.lock)
	for peer in daemon.peers {
		if !peer.ready { continue }
		known := false
		for d in devices { known |= d.key == peer.session.peer }
		sync.guard(&peer.lock)
		if !known || cc.session_send_clip(&peer.session, clip) != .None || !flush(peer) {
			net.shutdown(peer.socket, .Both)
		}
	}
}

@(private = "file")
answer_discovery :: proc() {
	socket, err := net.make_bound_udp_socket(net.IP4_Any, cc.PORT)
	if err != nil {
		fmt.eprintln("Discovery is off, phones will only try known addresses:", err)
		return
	}
	pub, _ := cc.public_key(daemon.key)
	probe := cc.discovery_packet("CSQ1", pub)
	reply := cc.discovery_packet("CSR1", pub)
	buffer: [64]byte
	for {
		n, from, recv_err := net.recv_udp(socket, buffer[:])
		if recv_err != nil { time.sleep(100 * time.Millisecond); continue }
		if n == cc.PROBE_SIZE && slice.equal(buffer[:n], probe[:]) { net.send_udp(socket, reply[:], from) }
	}
}
