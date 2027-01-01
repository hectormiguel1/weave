# Package `streams`

Re-exported channel, select, stream, sink, source, and dispatcher APIs (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures).

Source: [`streams/`](https://github.com/hectormiguel1/weave/blob/main/streams).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 12 | 0 | 3 | 0 | 15 |

## Types

### `Chan`

```odin
Chan :: w.Chan
```

Channels and multi-channel select.

Defined at [`streams/aliases.odin:10`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L10).

### `Dispatcher`

```odin
Dispatcher :: w.Dispatcher
```

Defined at [`streams/aliases.odin:48`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L48).

### `Dispatcher_Callback`

```odin
Dispatcher_Callback :: w.Dispatcher_Callback
```

Host-thread MPSC dispatcher and future delivery.

Defined at [`streams/aliases.odin:45`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L45).

### `Dispatcher_Cleanup`

```odin
Dispatcher_Cleanup :: w.Dispatcher_Cleanup
```

Defined at [`streams/aliases.odin:47`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L47).

### `Dispatcher_Wake`

```odin
Dispatcher_Wake :: w.Dispatcher_Wake
```

Defined at [`streams/aliases.odin:46`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L46).

### `Error`

```odin
Error :: w.Error
```

Common result and unit types.

Defined at [`streams/aliases.odin:6`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L6).

### `Select_Case`

```odin
Select_Case :: w.Select_Case
```

Defined at [`streams/aliases.odin:24`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L24).

### `Select_Op`

```odin
Select_Op :: w.Select_Op
```

Defined at [`streams/aliases.odin:23`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L23).

### `Sink`

```odin
Sink :: w.Sink
```

Defined at [`streams/aliases.odin:29`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L29).

### `Source`

```odin
Source :: w.Source
```

Defined at [`streams/aliases.odin:30`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L30).

### `Stream`

```odin
Stream :: w.Stream
```

Streams and sink/source endpoints.

Defined at [`streams/aliases.odin:28`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L28).

### `Unit`

```odin
Unit :: w.Unit
```

Defined at [`streams/aliases.odin:7`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L7).

## Procedure groups

### `listen`

```odin
listen :: w.listen
```

Defined at [`streams/aliases.odin:42`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L42).

### `then_on`

```odin
then_on :: w.then_on
```

Defined at [`streams/aliases.odin:55`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L55).

### `then_on_owned`

```odin
then_on_owned :: w.then_on_owned
```

Defined at [`streams/aliases.odin:56`](https://github.com/hectormiguel1/weave/blob/main/streams/aliases.odin#L56).

