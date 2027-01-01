# Package `net`

Re-exported TCP, UDP, DNS, and async socket transfer APIs (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures).

Source: [`net/`](https://github.com/hectormiguel1/weave/blob/main/net).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 5 | 5 | 0 | 2 | 0 | 12 |

## Constants

### `NET_DEFAULT_MAX_SOCKETS`

```odin
NET_DEFAULT_MAX_SOCKETS :: w.NET_DEFAULT_MAX_SOCKETS
```

Defined at [`net/aliases.odin:12`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L12).

### `NET_MAX_SOCKETS_LIMIT`

```odin
NET_MAX_SOCKETS_LIMIT :: w.NET_MAX_SOCKETS_LIMIT
```

Defined at [`net/aliases.odin:13`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L13).

### `NET_SEND_CHUNK`

```odin
NET_SEND_CHUNK :: w.NET_SEND_CHUNK
```

Defined at [`net/aliases.odin:16`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L16).

### `NET_SLOT_BITS`

```odin
NET_SLOT_BITS :: w.NET_SLOT_BITS
```

Defined at [`net/aliases.odin:14`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L14).

### `NET_SLOT_MASK`

```odin
NET_SLOT_MASK: u64 : w.NET_SLOT_MASK
```

Defined at [`net/aliases.odin:15`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L15).

## Types

### `Error`

```odin
Error :: w.Error
```

Common result and unit types.

Defined at [`net/aliases.odin:6`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L6).

### `Resolved_Addresses`

```odin
Resolved_Addresses :: w.Resolved_Addresses
```

Hostname resolution.

Defined at [`net/aliases.odin:35`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L35).

### `TCP_Socket`

```odin
TCP_Socket :: w.TCP_Socket
```

Generation-checked socket handles, limits, and table lifecycle.

Defined at [`net/aliases.odin:10`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L10).

### `UDP_Socket`

```odin
UDP_Socket :: w.UDP_Socket
```

Defined at [`net/aliases.odin:11`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L11).

### `Unit`

```odin
Unit :: w.Unit
```

Defined at [`net/aliases.odin:7`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L7).

## Procedure groups

### `close`

```odin
close :: w.close
```

Socket setup, transfer, and core:io adapter.

Defined at [`net/aliases.odin:21`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L21).

### `local_endpoint`

```odin
local_endpoint :: w.local_endpoint
```

Defined at [`net/aliases.odin:22`](https://github.com/hectormiguel1/weave/blob/main/net/aliases.odin#L22).

