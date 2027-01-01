package weave

import "core:log"
import "core:mem/virtual"
import "core:net"

// Resolved_Addresses holds the first IPv4 and IPv6 endpoints found for a name.
// An absent family leaves its `has_*` flag false and its endpoint zeroed.
Resolved_Addresses :: struct { ip4: net.Endpoint, ip6: net.Endpoint, has_ip4: bool, has_ip6: bool }

/*
Resolves `hostname_and_maybe_port` (for example "example.com:443" or "localhost") through the
platform resolver in `core:net`. An IP literal returns immediately with no lookup. The returned
endpoints carry the port from the input, or 0 when none was given.

On Linux and Darwin the lookup reads /etc/hosts first, then queries the nameservers in /etc/resolv.conf.
Both use the same core:net resolver, so the code path is shared. A name found in /etc/hosts, such as
"localhost", needs no network traffic. Other names send queries to the configured nameserver. Names ending
in ".local" use mDNS multicast. Avoid them in offline tests. Darwin limit: core:net does not read the
macOS system resolver configuration (scutil, mDNSResponder, VPN or split-DNS profiles). Names that only
those resolve fail here, and a resolv.conf with no nameserver gives .IO. A native macOS run is still needed.
On Windows the lookup goes through the system resolver (DnsQuery) inside core:net. It runs on the
blocking pool like Linux, so it bounds the caller in the same way. Only IP literals are guaranteed
to resolve without the network on every platform.

Ownership: the result holds no allocations. Each lookup uses a job-local arena that is freed
before `resolve` returns.

Errors: .Invalid for a malformed name or port, .IO when the lookup fails or no address exists,
.Out_Of_Memory on allocation failure, and blocking errors as reported by `blocking`. Use resolve_until
to bound the wait by an absolute deadline. See its notes on .Deadline.
*/
resolve :: proc(hostname_and_maybe_port: string) -> (Resolved_Addresses, Error) {
	return resolve_until(hostname_and_maybe_port, 0)
}

/*
Like resolve, with an absolute deadline (deadline_now_ns clock, 0 = none). An expired call is refused
without a lookup, and a lookup still queued when the deadline passes is skipped. A lookup that ran is
never abandoned: when it finishes after the deadline, its addresses are returned with .Deadline.
A cancellation during the lookup still discards the addresses, as in resolve.
*/
resolve_until :: proc(hostname_and_maybe_port: string, deadline_ns: i64) -> (addrs: Resolved_Addresses, err: Error) {
	// The SDK handles numeric endpoints before consulting any OS resolver.
	// Keep this bounded fast path available even when every worker is busy.
	if tls_task != 0 && !blocking_region_active() && len(hostname_and_maybe_port) <= 128 {
		if ep, ok := net.parse_endpoint(hostname_and_maybe_port); ok {
			check_cancel() or_return
			if deadline_expired(deadline_ns) { return {}, .Deadline }
			if _, v4 := ep.address.(net.IP4_Address); v4 { return {ip4 = ep, has_ip4 = true}, .None }
			return {ip6 = ep, has_ip6 = true}, .None
		}
	}
	res, ran, berr := pool_run(.Blocking, resolve_job, hostname_and_maybe_port, true, deadline_ns, true)
	if !ran { return {}, berr }
	if berr == .Deadline && res.err == .None { return res.value, .Deadline }
	if berr != .None { return {}, berr }
	if res.err != .None { return {}, res.err }
	return res.value, .None
}

@(private) resolve_job :: proc(name: string) -> Value_Result(Resolved_Addresses) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != .None {
		log.errorf("weave/dns: failed to init arena for %q", name)
		return {err = .Out_Of_Memory}
	}
	defer virtual.arena_destroy(&arena)

	// net.resolve allocates intermediate records from context.temp_allocator.
	// Route them into this job's arena so nothing outlives the job.
	context.temp_allocator = virtual.arena_allocator(&arena)

	ep4, ep6, nerr := net.resolve(name)
	if nerr != nil {
		err := map_network_error(nerr)
		log.debugf("weave/dns: resolve %q failed: %v (err=%v)", name, nerr, err)
		return {err = err}
	}
	return {value = Resolved_Addresses{
		ip4     = ep4,
		ip6     = ep6,
		has_ip4 = ep4.address != nil,
		has_ip6 = ep6.address != nil,
	}}
}

@(private) map_network_error :: proc(err: net.Network_Error) -> Error {
	#partial switch e in err {
	case net.Parse_Endpoint_Error: return .Invalid
	case net.Resolve_Error:
		if e == .Allocation_Failure { return .Out_Of_Memory }
		return .IO
	case net.DNS_Error:
		if e == .Invalid_Hostname_Error { return .Invalid }
		return .IO
	}
	return .IO
}
