#+test
#+build windows

package weave

import stdnet "core:net"
import win "core:sys/windows"
import "core:testing"

@(test)
net_windows_outbound_address_lengths :: proc(t: ^testing.T) {
	v4, v4_err := _net_address(stdnet.Endpoint{address = stdnet.IP4_Address{127, 0, 0, 1}, port = 1234})
	testing.expect_value(t, v4_err, Error.None)
	v4_len, v4_len_err := _net_address_len(&v4)
	testing.expect_value(t, v4_len_err, Error.None)
	testing.expect_value(t, v4_len, win.c_int(size_of(win.sockaddr_in)))
	testing.expect(t, v4_len < win.c_int(size_of(Net_Sockaddr)))

	v6, v6_err := _net_address(stdnet.Endpoint{address = stdnet.IP6_Address{0, 0, 0, 0, 0, 0, 0, 1}, port = 1234})
	testing.expect_value(t, v6_err, Error.None)
	v6_len, v6_len_err := _net_address_len(&v6)
	testing.expect_value(t, v6_len_err, Error.None)
	testing.expect_value(t, v6_len, win.c_int(size_of(win.sockaddr_in6)))
	testing.expect(t, v6_len < win.c_int(size_of(Net_Sockaddr)))
}

@(test)
net_windows_rejects_unexpected_address_families :: proc(t: ^testing.T) {
	nil_len, nil_err := _net_address_len(nil)
	testing.expect_value(t, nil_len, win.c_int(0))
	testing.expect_value(t, nil_err, Error.Invalid)

	unspec: Net_Sockaddr
	unspec_len, unspec_err := _net_address_len(&unspec)
	testing.expect_value(t, unspec_len, win.c_int(0))
	testing.expect_value(t, unspec_err, Error.Invalid)

	bogus := Net_Sockaddr{ss_family = win.ADDRESS_FAMILY(99)}
	bogus_len, bogus_err := _net_address_len(&bogus)
	testing.expect_value(t, bogus_len, win.c_int(0))
	testing.expect_value(t, bogus_err, Error.Invalid)

	for bind in ([2]bool{false, true}) {
		for tcp in ([2]bool{false, true}) {
			_, err := _net_open(nil, tcp, bind)
			testing.expect_value(t, err, Error.Invalid)
			_, err = _net_open(&unspec, tcp, bind)
			testing.expect_value(t, err, Error.Invalid)
			_, err = _net_open(&bogus, tcp, bind)
			testing.expect_value(t, err, Error.Invalid)
		}
	}

	payload := []u8{1}
	for a in ([3]^Net_Sockaddr{nil, &unspec, &bogus}) {
		n, step := _net_try(win.INVALID_SOCKET, .Send_To, payload, a, false)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, step, Net_Step.Failed)

		n, step = _net_try(win.INVALID_SOCKET, .Connect, nil, a, false)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, step, Net_Step.Failed)
	}
}
