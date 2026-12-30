package weave_net

import w ".."

// Common result and unit types.
Error :: w.Error
Unit :: w.Unit

// Generation-checked socket handles, limits, and table lifecycle.
TCP_Socket :: w.TCP_Socket
UDP_Socket :: w.UDP_Socket
NET_DEFAULT_MAX_SOCKETS :: w.NET_DEFAULT_MAX_SOCKETS
NET_MAX_SOCKETS_LIMIT :: w.NET_MAX_SOCKETS_LIMIT
NET_SLOT_BITS :: w.NET_SLOT_BITS
NET_SLOT_MASK :: w.NET_SLOT_MASK
NET_SEND_CHUNK :: w.NET_SEND_CHUNK
net_init :: w.net_init
net_shutdown :: w.net_shutdown

// Socket setup, transfer, and core:io adapter.
close :: w.close
local_endpoint :: w.local_endpoint
listen_tcp :: w.listen_tcp
udp_socket :: w.udp_socket
dial_tcp :: w.dial_tcp
accept :: w.accept
recv :: w.recv
send :: w.send
recv_from :: w.recv_from
send_to :: w.send_to
send_all :: w.send_all
tcp_stream :: w.tcp_stream

// Hostname resolution.
Resolved_Addresses :: w.Resolved_Addresses
resolve :: w.resolve
resolve_until :: w.resolve_until

// Async DNS and socket operations.
async_resolve :: w.async_resolve
async_dial_tcp :: w.async_dial_tcp
async_accept :: w.async_accept
async_send :: w.async_send
async_send_all :: w.async_send_all
async_recv :: w.async_recv
async_send_to :: w.async_send_to
async_recv_from :: w.async_recv_from
