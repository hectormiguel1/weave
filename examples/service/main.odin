package main

// First demonstration from README.md, on one scheduler worker by default:
//   - a stalled TCP read (client connected, sends nothing) stays parked,
//   - a second TCP client is served by an echo task while the first is stalled,
//   - a timer runs,
//   - a file is read,
//   - the stalled read is cancelled and joined,
//   - every socket, future and file is closed on every path.
//
// Usage: main [workers]   (default workers = 1)
// The README.md read is located relative to this source file on Linux. On Windows it is
// read from the working directory, so run that build from the repository root.

import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import w "../.."

// read_one parks until the peer sends data or the task is cancelled.
read_one :: proc(sock: w.TCP_Socket) -> (int, w.Error) {
	buf: [64]u8
	return w.recv(sock, buf[:])
}

// echo_once receives one chunk and sends it back.
echo_once :: proc(sock: w.TCP_Socket) -> (int, w.Error) {
	buf: [64]u8
	n, err := w.recv(sock, buf[:])
	if err != .None {
		return 0, err
	}
	_, err = w.send_all(sock, buf[:n])
	return n, err
}

// read_readme reads the project README.md. On Linux the path is found relative to this
// source file. On Windows, #directory names a build-machine path that is not present
// at run time, so the file is read from the working directory: run the example from
// the repository root.
read_readme :: proc() -> ([]byte, w.Error) {
	when ODIN_OS == .Windows {
		readme_path, jerr := filepath.join({"README.md"})
		if jerr != nil {
			return nil, .Out_Of_Memory
		}
		defer delete(readme_path)
		return w.read_entire_file(readme_path)
	} else {
		readme_path, jerr := filepath.join({#directory, "..", "..", "README.md"})
		if jerr != nil {
			return nil, .Out_Of_Memory
		}
		defer delete(readme_path)
		return w.read_entire_file(readme_path)
	}
}

app :: proc() -> w.Error {
	bind := net.Endpoint{address = net.IP4_Loopback, port = 0}
	listener, lerr := w.listen_tcp(bind)
	if lerr != .None {
		return lerr
	}
	defer w.close(listener)

	bound, berr := w.local_endpoint(listener)
	if berr != .None {
		return berr
	}
	fmt.printfln("listening on 127.0.0.1:%d", bound.port)

	// Client A: connects and then stays silent.
	stalled_client, aerr := w.dial_tcp(bound)
	if aerr != .None {
		return aerr
	}
	defer w.close(stalled_client)

	// Client B: connects and drives the echo exchange.
	echo_client, cerr := w.dial_tcp(bound)
	if cerr != .None {
		return cerr
	}
	defer w.close(echo_client)

	// Accept in connect order: A first, then B.
	stalled_conn, _, serr := w.accept(listener)
	if serr != .None {
		return serr
	}
	defer w.close(stalled_conn)

	echo_conn, _, eaerr := w.accept(listener)
	if eaerr != .None {
		return eaerr
	}
	defer w.close(echo_conn)

	// Start the stalled read. Its cancel-and-join is deferred so it runs before
	// the socket above is closed (defers run in reverse order).
	stalled := w.async(read_one, stalled_conn)
	stalled_done := false
	defer {
		if !stalled_done {
			_ = w.cancel_and_join(stalled)
		}
	}

	// Serve client B while A is stalled.
	echo := w.async(echo_once, echo_conn)
	echo_done := false
	defer {
		if !echo_done {
			_ = w.cancel_and_join(echo)
		}
	}

	msg := "hello weave\n"
	if _, err := w.send_all(echo_client, transmute([]u8)msg); err != .None {
		return err
	}
	reply: [64]u8
	n, rerr := w.recv(echo_client, reply[:])
	if rerr != .None {
		return rerr
	}
	fmt.printfln("echo: %q", string(reply[:n]))

	echoed, jerr := w.await(echo)
	echo_done = true
	if jerr != .None {
		return jerr
	}
	fmt.printfln("server echoed %d bytes", echoed)

	// Timer while the stalled read is still parked.
	if err := w.sleep(20 * time.Millisecond); err != .None {
		return err
	}
	fmt.println("timer: fired")

	// Read a known file: the project README.md (see read_readme).
	content, ferr := read_readme()
	if ferr != .None {
		return ferr
	}
	defer delete(content)
	text := string(content)
	first_line, _ := strings.split_lines_iterator(&text)
	fmt.printfln("file: %d bytes, first line %q", len(content), first_line)

	// Cancel the stalled read and confirm it reports cancellation.
	if err := w.cancel(stalled); err != .None {
		return err
	}
	_, stalled_err := w.await(stalled)
	stalled_done = true
	if stalled_err != .Cancelled {
		fmt.eprintfln("stalled read: expected Cancelled, got %v", stalled_err)
		return .Invalid
	}
	fmt.println("stalled read: cancelled")

	fmt.println("done: all tasks joined, sockets closed")
	return .None
}

main :: proc() {
	workers := 1
	if len(os.args) > 1 {
		n, ok := strconv.parse_int(os.args[1])
		if !ok || n < 1 {
			fmt.eprintln("usage: main [workers >= 1]")
			os.exit(2)
		}
		workers = n
	}
	fmt.printfln("workers: %d", workers)
	if err := w.run(app, w.Options{workers = workers}); err != .None {
		fmt.eprintln("weave error:", err)
		os.exit(1)
	}
}
