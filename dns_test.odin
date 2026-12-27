package weave

import "core:net"
import "core:testing"
import "core:time"

// These tests use only IP literals and "localhost". Both resolve without any external
// request: literals skip lookup, and "localhost" comes from /etc/hosts.

@(test)
test_resolve_ip4_literal :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		addrs, rerr := resolve("127.0.0.1:8080")
		if rerr != .None {
			return fail("resolve IPv4 literal", rerr)
		}
		if !addrs.has_ip4 || addrs.has_ip6 {
			return fail("IPv4 literal address families")
		}
		if addrs.ip4.port != 8080 {
			return fail("IPv4 literal port")
		}
		addr4, ok := addrs.ip4.address.(net.IP4_Address)
		if !ok || addr4 != net.IP4_Loopback {
			return fail("IPv4 literal address")
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_resolve_ip6_literal :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		addrs, rerr := resolve("[::1]:9000")
		if rerr != .None {
			return fail("resolve IPv6 literal", rerr)
		}
		if !addrs.has_ip6 || addrs.has_ip4 {
			return fail("IPv6 literal address families")
		}
		if addrs.ip6.port != 9000 {
			return fail("IPv6 literal port")
		}
		addr6, ok := addrs.ip6.address.(net.IP6_Address)
		if !ok || addr6 != net.IP6_Loopback {
			return fail("IPv6 literal address")
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_resolve_localhost :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		addrs, rerr := resolve("localhost:7")
		if rerr != .None {
			return fail("resolve localhost", rerr)
		}
		if !addrs.has_ip4 && !addrs.has_ip6 {
			return fail("localhost has no address")
		}
		if addrs.has_ip4 {
			addr4, ok := addrs.ip4.address.(net.IP4_Address)
			if !ok || addr4 != net.IP4_Loopback || addrs.ip4.port != 7 {
				return fail("localhost IPv4 is not loopback with port 7")
			}
		}
		if addrs.has_ip6 {
			addr6, ok := addrs.ip6.address.(net.IP6_Address)
			if !ok || addr6 != net.IP6_Loopback || addrs.ip6.port != 7 {
				return fail("localhost IPv6 is not loopback with port 7")
			}
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_resolve_rejects_malformed :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		if _, rerr := resolve("bad host name:notaport"); rerr != .Invalid {
			return fail("malformed name", rerr)
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

// An expired deadline refuses the lookup before it runs. A generous one lets the lookup finish.
@(test)
test_resolve_deadline :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		if _, rerr := resolve_until("localhost:7", deadline_now_ns() - 1); rerr != .Deadline {
			return fail("expired resolve", rerr)
		}
		addrs, rerr := resolve_until("localhost:7", deadline_after(10 * time.Second))
		if rerr != .None || !addrs.has_ip4 {
			return fail("resolve_until with a deadline", rerr)
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

// IP literals never reach the resolver, so these tests need no network on any platform.

@(test)
test_resolve_ip4_literal_without_port :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		addrs, rerr := resolve("192.0.2.7")
		if rerr != .None || !addrs.has_ip4 || addrs.has_ip6 {
			return fail("IPv4 literal without port", rerr)
		}
		if addrs.ip4.port != 0 {
			return fail("IPv4 literal without port keeps port 0")
		}
		addr4, ok := addrs.ip4.address.(net.IP4_Address)
		if !ok || addr4 != (net.IP4_Address{192, 0, 2, 7}) {
			return fail("IPv4 literal without port address")
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_resolve_ip6_literal_with_port :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		addrs, rerr := resolve("[2001:db8::1]:443")
		if rerr != .None || !addrs.has_ip6 || addrs.has_ip4 {
			return fail("IPv6 literal with port", rerr)
		}
		if addrs.ip6.port != 443 {
			return fail("IPv6 literal port")
		}
		addr6, ok := addrs.ip6.address.(net.IP6_Address)
		if !ok || addr6 != (net.IP6_Address{0x2001, 0x0db8, 0, 0, 0, 0, 0, 1}) {
			return fail("IPv6 literal address")
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

@(test)
test_resolve_literal_bad_port_is_invalid :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		if _, rerr := resolve("127.0.0.1:notaport"); rerr != .Invalid {
			return fail("non-numeric port on a literal", rerr)
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}

// A literal resolves without any lookup, so an expired deadline still refuses it before the pool runs.
@(test)
test_resolve_literal_expired_deadline :: proc(t: ^testing.T) {
	err := run_serialised(proc() -> Error {
		if _, rerr := resolve_until("127.0.0.1:8080", deadline_now_ns() - 1); rerr != .Deadline {
			return fail("expired literal resolve", rerr)
		}
		return .None
	})
	testing.expect_value(t, err, Error.None)
}
