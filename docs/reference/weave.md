# Package `weave`

Root cooperative task runtime, scheduler, scopes, channels, streams, files, and networking.

Source: [repository root](https://github.com/hectormiguel1/weave).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 21 | 100 | 302 | 11 | 16 | 450 |

## Constants

### `FIBER_MIN_STACK_SIZE`

```odin
FIBER_MIN_STACK_SIZE :: 4 * 1024
```

Defined at [`fiber_posix.odin:30`](https://github.com/hectormiguel1/weave/blob/main/fiber_posix.odin#L30).

### `FIBER_STACK_GUARD_SIZE`

```odin
FIBER_STACK_GUARD_SIZE :: 64 * 1024
```

Defined at [`fiber_stack_posix.odin:7`](https://github.com/hectormiguel1/weave/blob/main/fiber_stack_posix.odin#L7).

### `NET_DEFAULT_MAX_SOCKETS`

```odin
NET_DEFAULT_MAX_SOCKETS :: 4096
```

Defined at [`net_common.odin:15`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L15).

### `NET_MAX_SOCKETS_LIMIT`

```odin
NET_MAX_SOCKETS_LIMIT :: 1 << 20
```

Defined at [`net_common.odin:16`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L16).

### `NET_SEND_CHUNK`

```odin
NET_SEND_CHUNK :: 64 << 10
```

Defined at [`net_common.odin:21`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L21).

### `NET_SLOT_BITS`

```odin
NET_SLOT_BITS :: 20
```

generation = (sequence &lt;&lt; NET_SLOT_BITS) | slot. The sequence starts at 1, so a generation is never 0.

Defined at [`net_common.odin:18`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L18).

### `NET_SLOT_MASK`

```odin
NET_SLOT_MASK: u64 : (u64(1) << NET_SLOT_BITS) - 1
```

Defined at [`net_common.odin:19`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L19).

### `NET_STATE_OPEN`

```odin
NET_STATE_OPEN: u64 : u64(1) << 0
```

Net_Entry.state bit layout (atomic):
  bit 0:      NET_STATE_OPEN (1 while entry is live and accepting new operations)
  bits 1..63: in-flight nonblocking syscall refcount (each pin adds NET_STATE_REF)
An entry's fd and generation are immutable while OPEN is set or in-flight &gt; 0.
close() clears OPEN under e.mu and waits for in-flight to reach 0 before closing fd
and recycling the slot, so a descriptor can never be closed or reused mid-syscall.

Defined at [`net.odin:20`](https://github.com/hectormiguel1/weave/blob/main/net.odin#L20).

### `NET_STATE_REF`

```odin
NET_STATE_REF: u64 : u64(1) << 1
```

Defined at [`net.odin:21`](https://github.com/hectormiguel1/weave/blob/main/net.odin#L21).

### `POOL_FINISHED_EXPIRED`

```odin
POOL_FINISHED_EXPIRED :: 2
```

its deadline passed while queued; it was never invoked

Defined at [`pools.odin:33`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L33).

### `POOL_FINISHED_NONE`

```odin
POOL_FINISHED_NONE :: 0
```

POOL_FINISHED_* is the state of one submitted job, written by the worker and read by the caller.
A job that is refused before it is queued never leaves POOL_FINISHED_NONE.

Defined at [`pools.odin:31`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L31).

### `POOL_FINISHED_RAN`

```odin
POOL_FINISHED_RAN :: 1
```

invoked; the result is valid

Defined at [`pools.odin:32`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L32).

### `POOL_NATIVE_RING_SUPPORTED`

```odin
POOL_NATIVE_RING_SUPPORTED :: ODIN_OS == .Linux
```

POOL_NATIVE_RING_SUPPORTED reports whether this platform has the native submission ring (Linux io_uring).
Elsewhere Options.enable_uring is accepted and ignored: positional file I/O uses the blocking pool.

Defined at [`pools.odin:15`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L15).

### `POOL_QUEUE_CAPACITY_DEFAULT`

```odin
POOL_QUEUE_CAPACITY_DEFAULT :: 64
```

Defined at [`pools.odin:11`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L11).

### `POOL_WORKERS_DEFAULT`

```odin
POOL_WORKERS_DEFAULT :: 2
```

Defined at [`pools.odin:10`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L10).

### `SCHEDULER_IDLE_SPIN_NS`

```odin
SCHEDULER_IDLE_SPIN_NS :: 20_000
```

SCHEDULER_IDLE_SPIN_NS bounds how long a thread spins for work that is expected within
microseconds before it sleeps. It is a little longer than a futex sleep and wake round trip,
and it is the most CPU time one idle transition can spend.

Defined at [`scheduler.odin:666`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L666).

### `SCHEDULER_SPIN_ENABLED`

```odin
SCHEDULER_SPIN_ENABLED :: #config(WEAVE_IDLE_SPIN, true)
```

Defined at [`scheduler.odin:667`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L667).

### `TRACE_CAPACITY`

```odin
TRACE_CAPACITY :: 256
```

Defined at [`diagnostics_trace.odin:16`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_trace.odin#L16).

### `URING_ENTER_RETRY_DELAY`

```odin
URING_ENTER_RETRY_DELAY: Duration : 1 * time.Millisecond
```

Defined at [`uring.odin:23`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L23).

### `URING_ENTER_RETRY_LIMIT`

```odin
URING_ENTER_RETRY_LIMIT :: 64
```

URING_ENTER_RETRY_LIMIT bounds the consecutive enter calls that make no progress. EINTR retries at
once. EAGAIN, EBUSY and zero progress wait URING_ENTER_RETRY_DELAY between attempts. Past the limit,
the entries the kernel has not accepted fail.

Defined at [`uring.odin:22`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L22).

### `URING_MAX_OUTSTANDING`

```odin
URING_MAX_OUTSTANDING :: 32
```

Defined at [`uring.odin:17`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L17).

## Types

### `Blob`

```odin
Blob :: memory.Blob
```

Defined at [`blob.odin:8`](https://github.com/hectormiguel1/weave/blob/main/blob.odin#L8).

### `Buffer_Pool`

```odin
Buffer_Pool :: memory.Buffer_Pool
```

Buffer pool mechanism lives in memory/.

Defined at [`buffers.odin:6`](https://github.com/hectormiguel1/weave/blob/main/buffers.odin#L6).

### `Byte_Lease`

```odin
Byte_Lease :: memory.Byte_Lease
```

Blob and lease mechanisms live in memory/. This file keeps the high-level loaders.

Defined at [`blob.odin:7`](https://github.com/hectormiguel1/weave/blob/main/blob.odin#L7).

### `Captured_Future`

```odin
Captured_Future :: distinct struct(T, C) {}
```

Binding copies the capture and aliases the future. Only the continuation
consumes the future. Use the free form of then to change the result type.

Defined at [`future.odin:52`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L52).

### `Chan`

```odin
Chan :: distinct struct(T) {}
```

Chan is a typed FIFO channel. Capacity zero selects rendezvous behavior.
A channel is safe to use from multiple Weave workers.

A buffered channel with a non-zero-sized T retains context.allocator from
chan_init/chan_make solely to free its buffer in chan_destroy. The caller must
keep that allocator alive and safe to use on the thread calling chan_destroy.
Zero-sized and rendezvous channels do not allocate or retain an allocator.

Invariants, maintained under the channel lock:
  - A receiver waits only while the buffer is empty, so a sender that finds a
    live receiver hands the value to it directly and never buffers it.
  - A sender waits only while the buffer is full, or while a capacity-zero
    channel has no receiver.
  - A waiter record is linked into a queue only while its owning operation is
    blocked, and the owner unlinks every record before it returns. Queues never
    hold a record address that outlives its wait.
Peers complete a waiter only through wait_wake on the waiter's token. That call
is first-wins, so a select that is registered in several queues is completed by
exactly one peer. Losing registrations are skipped and removed by their peers.

Defined at [`channel.odin:26`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L26).

### `Chan_Queue`

```odin
Chan_Queue :: distinct struct(T) {}
```

The waiter lives in the suspended select frame. Link it directly to
keep FIFO enqueue, dequeue and timeout removal constant-time without
growing a shared array through a task's allocator. Caller holds chan_lock.

Defined at [`channel.odin:84`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L84).

### `Chan_Waiter`

```odin
Chan_Waiter :: distinct struct(T) {}
```

One record per registration. Every registration of one blocked operation shares
the same Wait_Token, so the first successful peer wake decides the operation.

Defined at [`channel.odin:39`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L39).

### `Completion_Queue`

```odin
Completion_Queue :: distinct struct(T) {}
```

Defined at [`completion.odin:19`](https://github.com/hectormiguel1/weave/blob/main/completion.odin#L19).

### `Dir_Entry`

```odin
Dir_Entry :: fsmodel.Dir_Entry
```

Defined at [`fs_ops.odin:12`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L12).

### `Dispatcher`

```odin
Dispatcher :: distinct struct {
	mutex: Mutex,
	items: []Dispatcher_Item,
	allocator: Allocator,
	head: int,
	count: int,
	reserved: int,
	listeners: int,
	active_pumps: int,
	active_wakes: int,
	active_discards: int,
	owner_thread: int,
	attached: bool,
	closed: bool,
	wake: Dispatcher_Wake,
	wake_data: rawptr,
}
```

Defined at [`dispatcher.odin:17`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L17).

### `Dispatcher_Callback`

```odin
Dispatcher_Callback :: distinct proc(data: rawptr)
```

Bounded MPSC queue. Posts may come from any thread and pumping runs on the
attached OS thread. The caller owns the Dispatcher storage. A zero value
returns .Invalid until initialized with a capacity and allocator. That
allocator owns the item array and then_on completions, must outlive the
Dispatcher, and must be safe on threads that post, pump, or discard. Destroyed
values return .Closed.

Defined at [`dispatcher.odin:13`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L13).

### `Dispatcher_Cleanup`

```odin
Dispatcher_Cleanup :: distinct proc(data: rawptr)
```

Defined at [`dispatcher.odin:15`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L15).

### `Dispatcher_Completion`

```odin
Dispatcher_Completion :: distinct struct(T) {}
```

Defined at [`dispatcher.odin:334`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L334).

### `Dispatcher_Item`

```odin
Dispatcher_Item :: distinct struct {
	fn: Dispatcher_Callback,
	data: rawptr,
	cleanup: Dispatcher_Cleanup,
	stream: bool,
}
```

Defined at [`dispatcher.odin:16`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L16).

### `Dispatcher_Wake`

```odin
Dispatcher_Wake :: distinct proc(data: rawptr)
```

Defined at [`dispatcher.odin:14`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L14).

### `Error`

```odin
Error :: common.Error
```

Defined at [`error.odin:5`](https://github.com/hectormiguel1/weave/blob/main/error.odin#L5).

### `FS`

```odin
FS :: distinct struct {
	using methods: ^FS_Methods($T=FS),
	data: rawptr,
	load: proc(data: rawptr, path: string, allocator: Allocator) -> ([]u8, Error),
	read_at: proc(data: rawptr, path: string, dst: []u8, offset: i64) -> Transfer,
	ops: ^FS_Ops,
}
```

Pluggable path operations.

FS lets a caller supply the bytes of a path instead of the operating system. A zero FS (data, load, ops
and read_at all nil) uses the native file APIs in files.odin. Any other FS is custom: each proc it
leaves nil makes the matching call return .Unsupported. A custom FS never falls back to the host
file system, so it cannot read a file it was not given.

Callbacks run synchronously on a blocking-pool worker, never on a fiber, so they may block. A
callback runs with the worker's default context. It must not use the calling task's context or
call weave task APIs. The pool parks the caller until the callback returns, so the path and the
destination buffer stay valid for the whole call.

Deadlines follow the blocking pool. An expired call, or one whose deadline passes while queued,
never invokes the callback. A callback that started runs to completion, and whatever it returned
is kept together with .Deadline or .Cancelled.

Defined at [`fs.odin:22`](https://github.com/hectormiguel1/weave/blob/main/fs.odin#L22).

### `FS_Change`

```odin
FS_Change :: fsmodel.FS_Change
```

Defined at [`fs_ops.odin:14`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L14).

### `FS_Handle`

```odin
FS_Handle :: distinct struct {
	using methods: ^Handle_Methods,
	backend: Open_File,
	users: int,
	port_runtime: u64,
	lock: Mutex,
}
```

Defined at [`fs_handles.odin:19`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L19).

### `FS_Info`

```odin
FS_Info :: fsmodel.FS_Info
```

Defined at [`fs_ops.odin:11`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L11).

### `FS_Kind`

```odin
FS_Kind :: fsmodel.FS_Kind
```

Defined at [`fs_ops.odin:10`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L10).

### `FS_Methods`

```odin
FS_Methods :: distinct struct(T) {}
```

Shared task-side methods. T is a small handle or a pointer to a stable
mount. The adapter only supplies the receiver. Scheduling, ownership and
deadlines follow the corresponding free procedures.

Defined at [`fs_methods.odin:6`](https://github.com/hectormiguel1/weave/blob/main/fs_methods.odin#L6).

### `FS_Op`

```odin
FS_Op :: fsmodel.FS_Op
```

Defined at [`fs_ops.odin:13`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L13).

### `FS_Ops`

```odin
FS_Ops :: distinct struct {
	borrow: proc(data: rawptr, path: string) -> (Byte_Lease, Error),
	open: proc(data: rawptr, path: string, mode: Open_Mode) -> (Open_File, Error),
	stat: proc(data: rawptr, path: string) -> (FS_Info, Error),
	list: proc(data: rawptr, path: string, allocator: Allocator) -> ([]Dir_Entry, Error),
	change: proc(data: rawptr, request: FS_Change) -> Transfer,
}
```

The callbacks run on a blocking worker. Return independent allocations for
the list and each name using the supplied allocator. No callback may retain
a borrowed path or buffer. Missing callbacks yield Unsupported.

Defined at [`fs_ops.odin:19`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L19).

### `Fiber_Context`

```odin
Fiber_Context :: distinct rawptr
```

Defined at [`fiber_posix.odin:29`](https://github.com/hectormiguel1/weave/blob/main/fiber_posix.odin#L29).

### `Fiber_Mutex`

```odin
Fiber_Mutex :: distinct struct {semaphore: Semaphore}
```

Defined at [`sync.odin:38`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L38).

### `File`

```odin
File :: distinct struct {handle: ^File, ring_eligible: bool, busy: u32}
```

File is an owned handle to an operating-system file. The zero value is a closed file.

Each operation parks the calling task while a worker thread or enabled Linux io_uring performs
the system call. One operation may be in flight per File. A second operation started while one
runs returns .Busy. Do not copy a File while an operation may be in flight.

Defined at [`files.odin:23`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L23).

### `File_Info`

```odin
File_Info :: distinct struct {
	size: i64,
	mode: Permissions,
	type: File_Type,
	modification_time: Time,
}
```

File_Info is the subset of file metadata that weave reports.

Defined at [`files.odin:30`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L30).

### `File_Port`

```odin
File_Port :: distinct struct {}
```

Defined at [`pools.odin:25`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L25).

### `File_Range`

```odin
File_Range :: distinct struct {buffer: []u8, offset: i64}
```

A single absolute read or write on one open file. The caller owns the buffer.

Defined at [`file_ranges.odin:7`](https://github.com/hectormiguel1/weave/blob/main/file_ranges.odin#L7).

### `Frame0_Error`

```odin
Frame0_Error :: distinct struct(T) {}
```

Defined at [`future.odin:78`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L78).

### `Frame0_Status`

```odin
Frame0_Status :: distinct struct {result: Result($T=Unit), fn: proc() -> Error}
```

Defined at [`future.odin:80`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L80).

### `Frame0_Value`

```odin
Frame0_Value :: distinct struct(T) {}
```

Frames own a copy of the procedure and its argument. Each lives on the heap
until task_release (or scope reap) invokes its cleanup exactly once.

Defined at [`future.odin:77`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L77).

### `Frame0_Void`

```odin
Frame0_Void :: distinct struct {result: Result($T=Unit), fn: proc()}
```

Defined at [`future.odin:79`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L79).

### `Frame1_Error`

```odin
Frame1_Error :: distinct struct(A, T) {}
```

Defined at [`future.odin:82`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L82).

### `Frame1_Status`

```odin
Frame1_Status :: distinct struct(A) {}
```

Defined at [`future.odin:84`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L84).

### `Frame1_Value`

```odin
Frame1_Value :: distinct struct(A, T) {}
```

Defined at [`future.odin:81`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L81).

### `Frame1_Void`

```odin
Frame1_Void :: distinct struct(A) {}
```

Defined at [`future.odin:83`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L83).

### `Future`

```odin
Future :: distinct struct(T) {}
```

Future is a single-consumer handle owned by the task that launched it.
Copies are aliases of the same child token. The first await, cancel_and_join
or release that consumes the token makes every alias stale: the generation
check in the scheduler then rejects it with .Invalid_Future.

Defined at [`future.odin:13`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L13).

### `Future_Status`

```odin
Future_Status :: distinct enum int {
	Launch_Failed,
	Pending,
	Ready,
	Cancelled,
	Stale,
}
```

Defined at [`future.odin:37`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L37).

### `Load_Result`

```odin
Load_Result :: distinct struct {blob: Blob, err: Error}
```

One lease per successful output, including duplicates. No cache survives
the call. Unstarted items keep their Cancelled sentinel on interruption.

Defined at [`load_many.odin:9`](https://github.com/hectormiguel1/weave/blob/main/load_many.odin#L9).

### `Native_Fd`

```odin
Native_Fd :: linux.Fd
```

Defined at [`proc_io_linux.odin:10`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L10).

### `Net_Entry`

```odin
Net_Entry :: distinct struct #align((64)) {
	state: u64,
	generation: u64,
	fd: Fd,
	read_seq: u64,
	write_seq: u64,
	mu: Mutex,
	registered: bool,
	read_active: bool,
	write_active: bool,
	read_wait: Wait_Token,
	write_wait: Wait_Token,
}
```

Aligned to 64 bytes so adjacent sockets do not share cache lines across workers.
Sockets are registered once in epoll with EPOLLET on their first wait. The reactor
increments read_seq / write_seq under e.mu on every edge, and callers snapshot the
sequence before a syscall and recheck it under e.mu before parking, eliminating both
per-wait epoll_ctl(.MOD) syscalls and lost wakeups.

Defined at [`net.odin:42`](https://github.com/hectormiguel1/weave/blob/main/net.odin#L42).

### `Net_Runtime`

```odin
Net_Runtime :: distinct struct {
	table_mu: Mutex,
	epoll: Fd,
	wake: Fd,
	thread: ^Thread,
	stopping: bool,
	dead: bool,
	entries: []Net_Entry,
	free_slots: []u32,
	free_count: int,
	sequence: u64,
	logger: Logger,
}
```

Defined at [`net.odin:23`](https://github.com/hectormiguel1/weave/blob/main/net.odin#L23).

### `Net_Runtimes`

```odin
Net_Runtimes :: map[u64]^Net_Runtime
```

Defined at [`net_common.odin:23`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L23).

### `Open_File`

```odin
Open_File :: distinct struct {
	data: rawptr,
	read: proc(_: rawptr, _: []u8, _: i64) -> Transfer,
	write: proc(_: rawptr, _: []u8, _: i64) -> Transfer,
	close: proc(_: rawptr) -> Error,
	serial: bool,
}
```

Defined at [`fs_handles.odin:11`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L11).

### `Open_Mode`

```odin
Open_Mode :: distinct enum int {
	Read,
	Read_Write,
	Create,
}
```

A successful provider open transfers this descriptor to Weave. Callbacks
run on blocking workers. Set serial for a provider with a mutable cursor.

Defined at [`fs_handles.odin:10`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L10).

### `Options`

```odin
Options :: distinct struct {
	workers: int,
	stack_size: int,
	max_tasks: int,
	spare_workers: int,
	detect_deadlock: bool,
	trace: bool,
	max_sockets: int,
	blocking_workers: int,
	cpu_workers: int,
	pool_capacity: int,
	enable_uring: bool,
	enable_iocp: bool,
}
```

Defined at [`scheduler.odin:15`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L15).

### `Parallel_Options`

```odin
Parallel_Options :: distinct struct {
	concurrency: int,
	policy: Scope_Policy,
	timeout: Duration,
	errors: []Error,
}
```

Defined at [`parallel_for.odin:5`](https://github.com/hectormiguel1/weave/blob/main/parallel_for.odin#L5).

### `Pio_Status`

```odin
Pio_Status :: distinct enum int {
	None,
	Would_Block,
	Interrupted,
	Closed,
	Failed,
}
```

Pio_Status classifies one kernel read or send for the loops below.

Defined at [`proc_io.odin:20`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L20).

### `Pipe_Reader`

```odin
Pipe_Reader :: distinct struct {
	fd: Fd,
	open: bool,
	socket_pair: bool,
	state: Pipe_State,
}
```

A successful endpoint owns one descriptor; do not copy it after use.

Defined at [`proc_io.odin:23`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L23).

### `Pipe_Writer`

```odin
Pipe_Writer :: distinct struct {fd: Fd, open: bool, state: Pipe_State}
```

Defined at [`proc_io.odin:24`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L24).

### `Pool`

```odin
Pool :: distinct struct {
	lock: Mutex,
	ready: Cond,
	jobs: []Pool_Job,
	head: int,
	count: int,
	closed: bool,
	threads: [dynamic]^Thread,
	waiting: int,
	spinning: int,
	submit_seq: u64,
	spin: bool,
}
```

Defined at [`pools.odin:48`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L48).

### `Pool_Call`

```odin
Pool_Call :: distinct struct(A, R) {}
```

Defined at [`pools.odin:407`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L407).

### `Pool_Job`

```odin
Pool_Job :: distinct struct {
	direct: Direct_Entry,
	slot: u32,
	invoke: proc(_: rawptr),
	data: rawptr,
	wait: Wait_Token,
	deadline_ns: i64,
	finished: ^int,
	rt: ^Runtime,
}
```

Defined at [`pools.odin:35`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L35).

### `Pool_Kind`

```odin
Pool_Kind :: distinct enum int {
	Blocking,
	CPU,
}
```

Defined at [`pools.odin:27`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L27).

### `Pools_Ring_State`

```odin
Pools_Ring_State :: struct {
	lock: Mutex,
	notify: Fd,
	kernel: Ring,
	worker: ^Thread,
	requests: [32]Uring_Request,
	active: int,
	available: bool,
	closing: bool,
	closed: bool,
	logger: Logger,
}
```

Defined at [`pools.odin:20`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L20).

### `Pools_Runtime`

```odin
Pools_Runtime :: distinct struct {
	id: u64,
	blocking: Pool,
	cpu: Pool,
	uring: Ring,
	file_port: File_Port,
	uring_enabled: bool,
	refs: int,
}
```

Defined at [`pools.odin:67`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L67).

### `Process_Args`

```odin
Process_Args :: distinct struct {desc: Process_Desc}
```

Defined at [`proc_io.odin:155`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L155).

### `Process_Result`

```odin
Process_Result :: distinct struct {state: Process_State, stdout: [dynamic]u8, stderr: [dynamic]u8}
```

Defined at [`process.odin:8`](https://github.com/hectormiguel1/weave/blob/main/process.odin#L8).

### `Promise`

```odin
Promise :: distinct struct(T) {}
```

An external producer can complete a pending operation exactly once.
Tokens stay safe to reject after the consumer or its runtime disappears.

Defined at [`promise.odin:8`](https://github.com/hectormiguel1/weave/blob/main/promise.odin#L8).

### `Provider_Ops`

```odin
Provider_Ops :: distinct struct(T) {}
```

Embed with "using callbacks: w.Provider_Ops(^MyFS)" or supply a
subset of these fields on the provider directly. Callbacks are optional.

Defined at [`fs_provider.odin:8`](https://github.com/hectormiguel1/weave/blob/main/fs_provider.odin#L8).

### `Read_Range`

```odin
Read_Range :: distinct struct {path: string, dst: []u8, offset: i64}
```

Read_Range is one request in a batch: read up to len(dst) bytes of `path` starting at absolute `offset`.
The strings and slices are borrowed. They must stay valid until read_files_at returns.

Defined at [`fs_batch.odin:8`](https://github.com/hectormiguel1/weave/blob/main/fs_batch.odin#L8).

### `Resolved_Addresses`

```odin
Resolved_Addresses :: distinct struct {
	ip4: Endpoint,
	ip6: Endpoint,
	has_ip4: bool,
	has_ip6: bool,
}
```

Resolved_Addresses holds the first IPv4 and IPv6 endpoints found for a name.
An absent family leaves its `has_*` flag false and its endpoint zeroed.

Defined at [`dns.odin:9`](https://github.com/hectormiguel1/weave/blob/main/dns.odin#L9).

### `Result`

```odin
Result :: distinct struct(T) {}
```

Result is the first field of every future frame. Await reads it through the
frame pointer without needing the procedure shape.

Defined at [`future.odin:73`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L73).

### `Ring`

```odin
Ring :: distinct struct {
	lock: Mutex,
	notify: Fd,
	kernel: Ring,
	worker: ^Thread,
	requests: [32]Uring_Request,
	active: int,
	available: bool,
	closing: bool,
	closed: bool,
	logger: Logger,
}
```

Ring owns its kernel ring and dispatcher thread. Buffers remain borrowed until
read/write returns. A request is either accepted by the kernel, in which case its completion is
drained before the caller regains the buffer, or refused, in which case it fails and the kernel
never sees it.

Defined at [`uring.odin:44`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L44).

### `Ring_Fallback`

```odin
Ring_Fallback :: distinct enum int {
	None,
	Unsupported_Platform,
	Unavailable,
	Unknown,
}
```

Ring_Fallback explains why a requested native ring (Options.enable_uring) is not active.

Defined at [`status.odin:6`](https://github.com/hectormiguel1/weave/blob/main/status.odin#L6).

### `Runtime_Info`

```odin
Runtime_Info :: distinct struct {
	runtime: u64,
	workers: int,
	base_workers: int,
	blocked_workers: int,
	stopping: bool,
	detect_deadlock: bool,
	trace_enabled: bool,
	tasks_in_use: int,
	queued: int,
	running: int,
	parked: int,
	complete: int,
	live: int,
	timers: int,
	stack_allocations: int,
	stack_reuses: int,
	trace_records: u64,
	written: int,
}
```

Defined at [`diagnostics.odin:29`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L29).

### `Runtime_Status`

```odin
Runtime_Status :: distinct struct {
	runtime: u64,
	stopping: bool,
	caller_cancelled: bool,
	root_cancelled: bool,
	cancelled_tasks: int,
	draining_tasks: int,
	task_capacity: int,
	tasks_in_use: int,
	free_tasks: int,
	live_tasks: int,
	active_tasks: int,
	runnable_tasks: int,
	held_tasks: int,
	waiting_tasks: int,
	interruptible_waits: int,
	noninterruptible_waits: int,
	completed_unconsumed: int,
	timers: int,
	workers: int,
	base_workers: int,
	spare_workers: int,
	blocked_workers: int,
	idle_workers: int,
	active_workers: int,
	blocking_workers: int,
	cpu_workers: int,
	pool_capacity: int,
	ring_supported: bool,
	ring_requested: bool,
	ring_active: bool,
	ring_fallback: Ring_Fallback,
	ring_max_outstanding: int,
	iocp_supported: bool,
	iocp_active: bool,
}
```

Runtime_Status is a value-only snapshot of the calling runtime. It contains no pointers
and may become stale as soon as runtime_status returns.

Task slot invariants across slots 1..&lt;len(rt.tasks) (slot 0 is reserved):
  tasks_in_use = active_tasks + runnable_tasks + held_tasks + waiting_tasks + completed_unconsumed
  waiting_tasks = interruptible_waits + noninterruptible_waits
  free_tasks = task_capacity - tasks_in_use
  queued tasks (Runtime_Info.queued) = runnable_tasks + held_tasks

Defined at [`status.odin:22`](https://github.com/hectormiguel1/weave/blob/main/status.odin#L22).

### `Scope_Options`

```odin
Scope_Options :: distinct struct {
	policy: Scope_Policy,
	timeout: Duration,
	max_concurrency: int,
	quorum: int,
	errors: []Error,
}
```

Scope_Options configures one scope. A zero value selects Fail_Fast. When
errors is nonempty, each child outcome is stored at its zero-based launch
index when that slot fits. Keep it alive until scope returns, or until an
async_scope future resolves.

Defined at [`scope.odin:19`](https://github.com/hectormiguel1/weave/blob/main/scope.odin#L19).

### `Scope_Policy`

```odin
Scope_Policy :: distinct enum int {
	Fail_Fast,
	Wait_All,
	First_Complete,
	First_Success,
	Supervisor,
	Quorum,
}
```

Scope_Policy controls how a scope resolves after its children finish.

Defined at [`scope.odin:6`](https://github.com/hectormiguel1/weave/blob/main/scope.odin#L6).

### `Scope_Report`

```odin
Scope_Report :: distinct struct {
	submitted: int,
	rejected: int,
	completed: int,
	succeeded: int,
	failed: int,
	cancelled: int,
	skipped: int,
	first_error: Error,
	winner: int,
	errors_written: int,
}
```

Scope_Report describes children submitted to a scope. winner is the
zero-based launch index, or -1 when the policy has no winner.

Defined at [`scope.odin:28`](https://github.com/hectormiguel1/weave/blob/main/scope.odin#L28).

### `Select_Case`

```odin
Select_Case :: distinct struct(T) {}
```

One case of chan_select. All cases share the element type T.

Defined at [`select.odin:17`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L17).

### `Select_Op`

```odin
Select_Op :: distinct enum int {
	Recv,
	Send,
}
```

Defined at [`select.odin:14`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L14).

### `Semaphore`

```odin
Semaphore :: distinct struct {tokens: Chan($T=Unit), limit: int}
```

Semaphore counts tokens in a bounded channel. Acquire takes one token and release
returns one. Blocking acquires report the .Semaphore wait reason.

Defined at [`sync.odin:8`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L8).

### `Shared_Future`

```odin
Shared_Future :: distinct struct(T) {}
```

Defined at [`shared.odin:20`](https://github.com/hectormiguel1/weave/blob/main/shared.odin#L20).

### `Sink`

```odin
Sink :: distinct struct(T) {}
```

Copy endpoints freely. Their Stream must outlive all producers and consumers.

Defined at [`stream.odin:22`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L22).

### `Source`

```odin
Source :: distinct struct(T) {}
```

Defined at [`stream.odin:23`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L23).

### `Stack_Usage`

```odin
Stack_Usage :: distinct struct {
	base: uintptr,
	top: uintptr,
	sp: uintptr,
	size: int,
	used: int,
	headroom: int,
}
```

Defined at [`stack_usage_linux_amd64.odin:6`](https://github.com/hectormiguel1/weave/blob/main/stack_usage_linux_amd64.odin#L6).

### `Stream`

```odin
Stream :: distinct struct(T) {}
```

Stream owns its channel storage. Keep the Stream value at a stable address
while any borrowed Sink or Source is in use. Close it and drain it before destroying it.

Defined at [`stream.odin:7`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L7).

### `TCP_Socket`

```odin
TCP_Socket :: distinct struct {runtime: u64, fd: Fd, generation: u64}
```

TCP_Socket and UDP_Socket are generation checked handles. Copying a handle is
permitted; close invalidates every copy. A handle is usable only inside the runtime
that created it, and only while its generation matches the live table entry.

Defined at [`net_common.odin:12`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L12).

### `Task_Info`

```odin
Task_Info :: distinct struct {
	id: Task_Ref,
	parent: Task_Ref,
	status: Task_Status,
	wait_reason: Wait_Reason,
	interruptible: bool,
	owner: int,
	deadline_ns: i64,
	wait_deadline_ns: i64,
	cancelled: bool,
	detached: bool,
}
```

Defined at [`diagnostics.odin:18`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L18).

### `Task_Ref`

```odin
Task_Ref :: distinct struct {runtime: u64, slot: u32, generation: u32}
```

Names one task in one runtime. The zero value means no task.

Defined at [`diagnostics.odin:16`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L16).

### `Task_Status`

```odin
Task_Status :: distinct enum int {
	Free,
	Queued,
	Running,
	Parked,
	Complete,
}
```

Defined at [`diagnostics.odin:13`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L13).

### `Timer_Entry`

```odin
Timer_Entry :: distinct struct {
	deadline_ns: i64,
	task_slot: u32,
	task_generation: u32,
	wait_generation: u32,
	outcome: Error,
}
```

Defined at [`scheduler.odin:28`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L28).

### `Trace_Kind`

```odin
Trace_Kind :: distinct enum int {
	Submit,
	Dispatch,
	Park,
	Wake,
	Complete,
}
```

Defined at [`diagnostics_trace.odin:18`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_trace.odin#L18).

### `Trace_Record`

```odin
Trace_Record :: distinct struct {
	seq: u64,
	at_ns: i64,
	slot: u32,
	generation: u32,
	worker: int,
	kind: Trace_Kind,
}
```

Defined at [`diagnostics_trace.odin:20`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_trace.odin#L20).

### `Transfer`

```odin
Transfer :: distinct struct {n: int, err: Error}
```

Transfer reports one read or write. `n` counts bytes completed before `err`
was observed, so a failure still reports progress. Use `n` even when `err != .None`.

Defined at [`files.odin:13`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L13).

### `UDP_Socket`

```odin
UDP_Socket :: distinct struct {runtime: u64, fd: Fd, generation: u64}
```

Defined at [`net_common.odin:13`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L13).

### `Unit`

```odin
Unit :: common.Unit
```

Defined at [`error.odin:6`](https://github.com/hectormiguel1/weave/blob/main/error.odin#L6).

### `Uring_Enter_Proc`

```odin
Uring_Enter_Proc :: proc(fd: linux.Fd, to_submit: u32) -> (accepted: u32, err: linux.Errno)
```

Uring_Enter_Proc asks the kernel to consume up to to_submit prepared entries. It returns how many
entries the kernel accepted. On error the kernel accepted none of them. Tests replace the seam
`uring_enter` to inject failures.

Defined at [`uring.odin:60`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L60).

### `Uring_Kind`

```odin
Uring_Kind :: distinct enum int {
	Read,
	Write,
}
```

Defined at [`uring.odin:25`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L25).

### `Uring_Request`

```odin
Uring_Request :: distinct struct {
	batch_leader: int,
	batch_left: int,
	used: bool,
	queued: bool,
	submitted: bool,
	kind: Uring_Kind,
	fd: Fd,
	buffer: []u8,
	offset: i64,
	count: int,
	error: Error,
	wait: Wait_Token,
	deadline_ns: i64,
	done: bool,
}
```

Defined at [`uring.odin:26`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L26).

### `Value_Result`

```odin
Value_Result :: distinct struct(T) {}
```

Value_Result carries the value of a blocking job together with that job's error.

Defined at [`files.odin:16`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L16).

### `Wait_Group`

```odin
Wait_Group :: distinct struct {mutex: Mutex, count: int, waiters: Chan_Queue($T=Unit)}
```

Wait_Group blocks tasks until count returns to zero. Waiters park on their own
wait tokens, kept under the group lock. The group owns no channel, so a
zero-to-positive transition never replaces storage that a waiter still uses.
Use the zero value, or wait_group_init, before the first wait.

Defined at [`sync.odin:58`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L58).

### `Wait_Reason`

```odin
Wait_Reason :: distinct enum int {
	Other,
	Sleep,
	Join,
	Channel_Send,
	Channel_Receive,
	Select,
	Semaphore,
	Wait_Group,
	Socket_Read,
	Socket_Write,
	Pool_Job,
	File_IO,
	Explicit,
}
```

Defined at [`scheduler.odin:24`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L24).

### `Walk_Entry`

```odin
Walk_Entry :: distinct struct {path: string, using entry: Dir_Entry}
```

Defined at [`walk.odin:8`](https://github.com/hectormiguel1/weave/blob/main/walk.odin#L8).

### `Walk_Options`

```odin
Walk_Options :: distinct struct {recursive: bool, deadline_ns: i64, max_depth: int}
```

Defined at [`walk.odin:7`](https://github.com/hectormiguel1/weave/blob/main/walk.odin#L7).

### `Walker`

```odin
Walker :: distinct struct {
	using methods: ^Walk_Methods,
	fs: FS,
	options: Walk_Options,
	levels: [dynamic]Walk_Level,
	path: string,
	descend: bool,
	err: Error,
}
```

Defined at [`walk.odin:10`](https://github.com/hectormiguel1/weave/blob/main/walk.odin#L10).

### `uring_result`

```odin
uring_result :: distinct struct {count: int, error: Error}
```

Defined at [`uring.odin:55`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L55).

## Procedures

### `accept`

```odin
accept :: proc(sock: TCP_Socket, deadline_ns: i64 = 0) -> (child: TCP_Socket, peer: Endpoint, err: Error)
```

Defined at [`net_transfer.odin:107`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L107).

### `alloc_frame`

```odin
alloc_frame :: proc(F: F) -> (^F, bool)
```

Defined at [`future.odin:96`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L96).

### `append_file`

```odin
append_file :: proc(path: string, src: []u8, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer
```

Defined at [`fs_paths.odin:104`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L104).

### `async0_error`

```odin
async0_error :: proc(fn: proc() -> (T, Error)) -> Future(T)
```

Defined at [`future.odin:171`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L171).

### `async0_value`

```odin
async0_value :: proc(fn: proc() -> T) -> Future(T)
```

Defined at [`future.odin:169`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L169).

### `async0_void`

```odin
async0_void :: proc(fn: proc()) -> Future($T=Unit)
```

Defined at [`future.odin:175`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L175).

### `async1_error`

```odin
async1_error :: proc(fn: proc(_: A) -> (T, Error), arg: A) -> Future(T)
```

Defined at [`future.odin:181`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L181).

### `async1_value`

```odin
async1_value :: proc(fn: proc(_: A) -> T, arg: A) -> Future(T)
```

Defined at [`future.odin:177`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L177).

### `async1_void`

```odin
async1_void :: proc(fn: proc(_: A), arg: A) -> Future($T=Unit)
```

Defined at [`future.odin:185`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L185).

### `async_accept`

```odin
async_accept :: proc(listener: TCP_Socket, peer: ^Endpoint = nil, deadline_ns: i64 = 0) -> Future($T=TCP_Socket)
```

Defined at [`io_async.odin:127`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L127).

### `async_append_file`

```odin
async_append_file :: proc(path: string, src: []u8, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`fs_paths.odin:108`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L108).

### `async_close_file`

```odin
async_close_file :: proc(f: ^File) -> Future($T=Unit)
```

Defined at [`io_async.odin:31`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L31).

### `async_copy_file`

```odin
async_copy_file :: proc(src: string, dst: string, from: FS, to: FS, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`fs_paths.odin:146`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L146).

### `async_create_file`

```odin
async_create_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`fs_paths.odin:84`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L84).

### `async_dial_tcp`

```odin
async_dial_tcp :: proc(endpoint: Endpoint, deadline_ns: i64 = 0) -> Future($T=TCP_Socket)
```

owned_async owns a connected TCP_Socket until consumption, closing an
unclaimed socket in frame cleanup so discarded accepts/dials never leak.

Defined at [`io_async.odin:123`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L123).

### `async_file_stat`

```odin
async_file_stat :: proc(f: ^File, deadline_ns: i64 = 0) -> Future($T=File_Info)
```

Defined at [`io_async.odin:35`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L35).

### `async_file_sync`

```odin
async_file_sync :: proc(f: ^File, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`io_async.odin:41`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L41).

### `async_load`

```odin
async_load :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=Blob)
```

Defined at [`blob.odin:49`](https://github.com/hectormiguel1/weave/blob/main/blob.odin#L49).

### `async_ls`

```odin
async_ls :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=[]Dir_Entry)
```

Defined at [`fs_paths.odin:23`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L23).

### `async_mkdir`

```odin
async_mkdir :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`fs_paths.odin:68`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L68).

### `async_mkdir_all`

```odin
async_mkdir_all :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`fs_paths.odin:76`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L76).

### `async_open_file_into`

```odin
async_open_file_into :: proc(f: ^File, path: string, flags: File_Flags = {.Read}, perm: Permissions = os.Permissions_Default_File, deadline_ns: i64 = 0) -> Future($T=Unit)
```

The caller owns the opened handle even if it later discards the future.
Use a zero File and check for a live handle after joining.

Defined at [`io_async.odin:14`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L14).

### `async_pipe_read`

```odin
async_pipe_read :: proc(r: ^Pipe_Reader, dst: []u8, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:170`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L170).

### `async_pipe_write`

```odin
async_pipe_write :: proc(w: ^Pipe_Writer, src: []u8, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:174`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L174).

### `async_process_into`

```odin
async_process_into :: proc(out: ^Process_Result, argv: []string, deadline_ns: i64 = 0, output_limit: int = 8 * 1024 * 1024) -> Future($T=Unit)
```

Supply an exclusive, empty output. Delete both dynamic arrays after joining.

Defined at [`io_async.odin:179`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L179).

### `async_read_at`

```odin
async_read_at :: proc(f: ^File, dst: []u8, offset: i64, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:57`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L57).

### `async_read_file`

```odin
async_read_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=[]u8)
```

Starts a whole-file read on a child task and returns its Future. The result is allocated on the heap, not with
the launcher's allocator, because the child runs with the default context. Consume it with await (or try_await,
await_until) and free it with delete(data, runtime.heap_allocator()).

`path` is borrowed and must stay valid until the Future completes. It is copied into nothing. A result that
nobody awaits is freed when the scheduler releases the child (cancel_and_join, a task that ends without
awaiting, or scope reap), so an unclaimed Future does not leak its bytes.

Defined at [`fs.odin:99`](https://github.com/hectormiguel1/weave/blob/main/fs.odin#L99).

### `async_read_file_at`

```odin
async_read_file_at :: proc(path: string, dst: []u8, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:88`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L88).

### `async_read_files_at`

```odin
async_read_files_at :: proc(requests: []Read_Range, results: []Transfer, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:100`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L100).

### `async_read_full_at`

```odin
async_read_full_at :: proc(f: ^File, dst: []u8, offset: i64, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:61`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L61).

### `async_read_ranges_at`

```odin
async_read_ranges_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:69`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L69).

### `async_recv`

```odin
async_recv :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:162`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L162).

### `async_recv_from`

```odin
async_recv_from :: proc(sock: UDP_Socket, buf: []u8, peer: ^Endpoint = nil, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:154`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L154).

### `async_remove_path`

```odin
async_remove_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`fs_paths.odin:132`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L132).

### `async_rename_path`

```odin
async_rename_path :: proc(path: string, destination: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`fs_paths.odin:124`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L124).

### `async_resolve`

```odin
async_resolve :: proc(name: string, deadline_ns: i64 = 0) -> Future($T=Resolved_Addresses)
```

Defined at [`io_async.odin:115`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L115).

### `async_send`

```odin
async_send :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:144`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L144).

### `async_send_all`

```odin
async_send_all :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:166`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L166).

### `async_send_to`

```odin
async_send_to :: proc(sock: UDP_Socket, buf: []u8, endpoint: Endpoint, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:148`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L148).

### `async_stat_path`

```odin
async_stat_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=FS_Info)
```

As with async_read_file, all inputs are borrowed until the child completes.

Defined at [`fs_paths.odin:4`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L4).

### `async_truncate_file`

```odin
async_truncate_file :: proc(path: string, size: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=Unit)
```

Defined at [`fs_paths.odin:116`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L116).

### `async_write_at`

```odin
async_write_at :: proc(f: ^File, src: []u8, offset: i64, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:65`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L65).

### `async_write_file`

```odin
async_write_file :: proc(path: string, src: []u8, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`fs_paths.odin:92`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L92).

### `async_write_file_at`

```odin
async_write_file_at :: proc(path: string, src: []u8, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`fs_paths.odin:100`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L100).

### `async_write_ranges_at`

```odin
async_write_ranges_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`io_async.odin:75`](https://github.com/hectormiguel1/weave/blob/main/io_async.odin#L75).

### `await`

```odin
await :: proc(f: Future($T)) -> (T, Error)
```

await joins the child without interruption, so a cancelled waiter still drains
the child. It returns the value and error together, then releases the frame. A
second await on the same handle or any alias returns .Invalid_Future. Inside a
blocking region it returns .Invalid before touching the handle, so a live frame
is never read or released.

Defined at [`future.odin:247`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L247).

### `await_all`

```odin
await_all :: proc(futures: []Future($T), values: []T, errors: []Error, deadline_ns: i64 = 0) -> Error
```

await_all waits for all futures and writes each value and child error into
caller-owned buffers. It returns a wait/validation error; child errors remain
in errors[i]. A timeout or cancellation leaves live handles unconsumed for retry.

Defined at [`group.odin:116`](https://github.com/hectormiguel1/weave/blob/main/group.odin#L116).

### `await_any`

```odin
await_any :: proc(futures: []Future($T), deadline_ns: i64 = 0) -> (index: int, value: T, err: Error)
```

await_any consumes and returns the first future that completes. A timeout or
cancellation leaves all pending futures owned by the caller for a later retry.

Defined at [`group.odin:98`](https://github.com/hectormiguel1/weave/blob/main/group.odin#L98).

### `await_timeout`

```odin
await_timeout :: proc(f: Future($T), timeout: Duration) -> (T, Error)
```

await_timeout is the duration-based form of await_until. A nonpositive
duration is an immediate poll; zero is not an infinite wait.

Defined at [`future.odin:276`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L276).

### `await_until`

```odin
await_until :: proc(f: Future($T), deadline_ns: i64) -> (T, Error)
```

await_until waits for the child until deadline_ns (monotonic, from
deadline_after). A zero deadline sets no timeout of its own: the wait ends only
when the child completes or the waiter is cancelled. If the deadline passes or
the waiter is cancelled first, the call returns .Deadline or .Cancelled and
leaves the handle unconsumed, so the caller may wait again. Once the child has
completed, the result is consumed even when its own error is .Deadline or
.Cancelled. Inside a blocking region it returns .Invalid before touching the
handle.

Defined at [`future.odin:260`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L260).

### `await_until_outcome`

```odin
await_until_outcome :: proc(f: Future($T), deadline_ns: i64) -> (value: T, err: Error, completed: bool)
```

await_until_outcome reports whether the child completed and its
result was consumed. completed is false for launch failures, stale/foreign
handles, blocking-region rejection, waiter cancellation, and timeout. When
completed is true, err belongs to the child (including .Deadline or
.Cancelled returned by the child), never to the waiter's deadline.

Defined at [`future.odin:270`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L270).

### `bind_fs`

```odin
bind_fs :: proc(fs: FS) -> FS
```

Attach arrow syntax to an existing callback record. A raw FS{} continues
to work with the free procedures. Use native_fs() for arrow calls.

Defined at [`fs_methods.odin:133`](https://github.com/hectormiguel1/weave/blob/main/fs_methods.odin#L133).

### `blocking`

```odin
blocking :: proc(fn: proc(_: A) -> R, arg: A) -> (R, Error)
```

Defined at [`pools.odin:522`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L522).

### `blocking_region_active`

```odin
blocking_region_active :: proc() -> bool
```

blocking_region_active lets scheduler park/yield paths reject suspension
while a task has handed its worker to a synchronous native call.

Defined at [`blocking_region.odin:17`](https://github.com/hectormiguel1/weave/blob/main/blocking_region.odin#L17).

### `blocking_region_finish_task`

```odin
blocking_region_finish_task :: proc() -> bool
```

blocking_region_finish_task is called by the scheduler after a task entry
returns. It releases accidental leaked accounting and reports that the task
returned without leaving its blocking region so the scheduler can mark the
task invalid.

Defined at [`blocking_region.odin:82`](https://github.com/hectormiguel1/weave/blob/main/blocking_region.odin#L82).

### `blocking_until`

```odin
blocking_until :: proc(fn: proc(_: A) -> R, arg: A, deadline_ns: i64) -> (R, Error)
```

blocking_until is blocking with an absolute deadline (deadline_now_ns clock, 0 = none). See pool_submit_wait.

Defined at [`pools.odin:525`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L525).

### `blocking_until_outcome`

```odin
blocking_until_outcome :: proc(fn: proc(_: A) -> R, arg: A, deadline_ns: i64) -> (value: R, err: Error, ran: bool)
```

blocking_until_outcome is blocking_until that also reports whether the job started. Use it when a
side effect may have happened after an error. `ran` is false when the job was never invoked: it was
refused, skipped in the queue, or never queued. It is true when a worker invoked the job. A started
job always completes, so `value` is its result even when `err` is .Deadline or .Cancelled.

Defined at [`pools.odin:542`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L542).

### `cancel`

```odin
cancel :: proc(f: Future($T)) -> Error
```

cancel requests cooperative cancellation of the child. It does not consume
the handle and does not wait for the child to finish.

Defined at [`future.odin:350`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L350).

### `cancel_all`

```odin
cancel_all :: proc(futures: []Future($T)) -> Error
```

cancel_all requests cancellation of every valid child and returns the first
handle/admission error. It does not join or consume any future.

Defined at [`group.odin:141`](https://github.com/hectormiguel1/weave/blob/main/group.odin#L141).

### `cancel_and_join`

```odin
cancel_and_join :: proc(f: Future($T)) -> Error
```

cancel_and_join cancels the child, drains it without interruption, and
releases its frame. It returns the child's join result. A consumed, foreign
or failed handle does nothing and returns its error, so the call is safe as a
defer that runs after resource cleanup. Inside a blocking region it returns
.Invalid without cancelling, joining or releasing anything.

Defined at [`future.odin:360`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L360).

### `cancel_children`

```odin
cancel_children :: proc() -> Error
```

Defined at [`scheduler.odin:1256`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L1256).

### `capture`

```odin
capture :: proc(f: Future($T), value: C) -> (Captured_Future(T, C))
```

Defined at [`future.odin:59`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L59).

### `capture_pipe_make`

```odin
capture_pipe_make :: proc() -> (Pipe_Reader, Pipe_Writer, Error)
```

capture_pipe_make is a pipe whose read end alone is nonblocking, so the child's
write end stays blocking, as a child stdout must be. Both ends are close-on-exec.

Defined at [`proc_io.odin:180`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L180).

### `chan_closed`

```odin
chan_closed :: proc(c: ^Chan($T)) -> bool
```

Defined at [`channel.odin:224`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L224).

### `chan_destroy`

```odin
chan_destroy :: proc(c: ^Chan($T)) -> Error
```

Defined at [`channel.odin:230`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L230).

### `chan_init`

```odin
chan_init :: proc(T: T, capacity: int) -> (Chan(T), Error)
```

Defined at [`channel.odin:48`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L48).

### `chan_lock`

```odin
chan_lock :: proc(c: ^Chan($T))
```

Defined at [`channel.odin:78`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L78).

### `chan_make`

```odin
chan_make :: proc(T: T, capacity: int) -> (Chan(T), Error)
```

Defined at [`channel.odin:76`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L76).

### `chan_peer_linked`

```odin
chan_peer_linked :: proc(list: Chan_Queue($T), self: Wait_Token) -> bool
```

True when a waiter other than self is linked to the list. It decides only whether
publication must retry. The retry performs the completion through the poll.

Defined at [`select.odin:31`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L31).

### `chan_poll_all`

```odin
chan_poll_all :: proc(cases: []Select_Case($T)) -> (index: int, value: T, err: Error, done: bool)
```

Polls every case once, starting from a rotating position. Returns the first case
that completes, or done = false when none can complete now.

Defined at [`select.odin:101`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L101).

### `chan_poll_case`

```odin
chan_poll_case :: proc(cs: Select_Case($T)) -> (value: T, done: bool, err: Error)
```

Polls one case under its channel lock without registering it.

Defined at [`select.odin:56`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L56).

### `chan_recv`

```odin
chan_recv :: proc(c: ^Chan($T)) -> (T, Error)
```

Receives one value, blocking until a sender offers one or the channel closes.

Defined at [`channel.odin:177`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L177).

### `chan_recv_deadline`

```odin
chan_recv_deadline :: proc(c: ^Chan($T), deadline_ns: i64) -> (T, Error)
```

Like chan_recv, but gives up at the absolute monotonic deadline_ns (zero waits
without a timeout). On .Deadline no value was taken and no registration remains.

Defined at [`channel.odin:181`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L181).

### `chan_recv_step_locked`

```odin
chan_recv_step_locked :: proc(c: ^Chan($T)) -> (value: T, done: bool, err: Error)
```

Caller holds the channel lock. Completes a receive now if the channel allows it.
A value taken from a full buffer is replaced by the first live waiting sender,
so the buffer keeps its FIFO order and the sender's wake is consumed.

Defined at [`channel.odin:141`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L141).

### `chan_select`

```odin
chan_select :: proc(cases: []Select_Case($T), default_case: bool = false, deadline_ns: i64 = 0) -> (index: int, value: T, err: Error)
```

Blocks until one case completes, the deadline passes, or the task is cancelled.
Returns the index of the completed case and, for a receive, its value. The index is
-1 when no case completed. Cancellation returns .Cancelled and an expired deadline
returns .Deadline. A default_case select polls once, never blocks, and ignores
deadline_ns.

Defined at [`select.odin:71`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L71).

### `chan_select_block`

```odin
chan_select_block :: proc(cases: []Select_Case($T), deadline_ns: i64, reason: Wait_Reason) -> (index: int, value: T, err: Error)
```

Slow path of chan_select. Each pass checks for cancellation, polls, then begins a
wait, sets its deadline, publishes every case under its channel lock, parks once,
and unlinks all records before reading the winner. A pass that ends without a
winner starts again with the poll, so a peer that was ready during publication is
completed rather than skipped. A pass that finds the deadline passed reports
.Deadline only after its poll, so a case that is ready at expiry still completes.

Defined at [`select.odin:122`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L122).

### `chan_select_reason`

```odin
chan_select_reason :: proc(cases: []Select_Case($T), default_case: bool, deadline_ns: i64, reason: Wait_Reason) -> (index: int, value: T, err: Error)
```

chan_select with the task-diagnostics reason of the calling operation.

Defined at [`select.odin:78`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L78).

### `chan_send`

```odin
chan_send :: proc(c: ^Chan($T), value: T) -> Error
```

Sends value, blocking until a receiver takes it or the channel closes.

Defined at [`channel.odin:161`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L161).

### `chan_send_deadline`

```odin
chan_send_deadline :: proc(c: ^Chan($T), value: T, deadline_ns: i64) -> Error
```

Like chan_send, but gives up at the absolute monotonic deadline_ns (zero waits
without a timeout). On .Deadline the value was not delivered and no registration
remains.

Defined at [`channel.odin:166`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L166).

### `chan_send_step_locked`

```odin
chan_send_step_locked :: proc(c: ^Chan($T), value: T) -> (done: bool, err: Error)
```

Caller holds the channel lock. Completes a send now if the channel allows it.
A receiver that cannot be woken is stale and is dropped; the value then goes to
the next receiver or into the buffer.

Defined at [`channel.odin:124`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L124).

### `chan_try_recv`

```odin
chan_try_recv :: proc(c: ^Chan($T)) -> (T, Error)
```

Defined at [`channel.odin:199`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L199).

### `chan_try_send`

```odin
chan_try_send :: proc(c: ^Chan($T), value: T) -> Error
```

Defined at [`channel.odin:191`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L191).

### `chan_unlock`

```odin
chan_unlock :: proc(c: ^Chan($T))
```

Defined at [`channel.odin:79`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L79).

### `chan_would_complete_locked`

```odin
chan_would_complete_locked :: proc(c: ^Chan($T), op: Select_Op, self: Wait_Token) -> bool
```

Caller holds the channel lock. Reports whether the case could complete now, not
counting registrations that belong to self.

Defined at [`select.odin:40`](https://github.com/hectormiguel1/weave/blob/main/select.odin#L40).

### `check_cancel`

```odin
check_cancel :: proc() -> Error
```

Defined at [`scheduler.odin:1287`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L1287).

### `checkpoint`

```odin
checkpoint :: proc() -> Error
```

Defined at [`scheduler.odin:1306`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L1306).

### `close_channel`

```odin
close_channel :: proc(c: ^Chan($T)) -> Error
```

Closes the channel and wakes each waiter that it can claim. A waiter that a
different case already completed is skipped, so its claim is not overwritten.

Defined at [`channel.odin:209`](https://github.com/hectormiguel1/weave/blob/main/channel.odin#L209).

### `close_file`

```odin
close_file :: proc(f: ^File) -> Error
```

Closes the file. The descriptor is released even when the OS reports an error.
Closing an already closed file returns .Closed. If the operation is rejected before it
reaches the OS (for example .Busy or a cancelled caller), the file stays open. Call
close_file again, or release it on a cleanup path that must not be refused.

Cancellation that arrives while the close runs does not stop it. The handle is cleared,
and the result is .Cancelled unless the close itself failed.

Defined at [`files.odin:89`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L89).

### `close_file_cleanup`

```odin
close_file_cleanup :: proc(f: ^File) -> Error
```

close_file_cleanup releases an owned descriptor even when the current task is
cancelled. It waits for pool capacity and reports cancellation only after the
close has completed. It returns .Busy if another file operation is in flight.

Defined at [`files.odin:94`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L94).

### `close_stream`

```odin
close_stream :: proc(s: ^Stream($T)) -> Error
```

Defined at [`stream.odin:86`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L86).

### `completion_destroy`

```odin
completion_destroy :: proc(q: Completion_Queue($T))
```

Detach any outstanding futures. Their owner can still await them, or
leave them for structured scope cleanup.

Defined at [`completion.odin:174`](https://github.com/hectormiguel1/weave/blob/main/completion.odin#L174).

### `completion_next`

```odin
completion_next :: proc(q: Completion_Queue($T), deadline_ns: i64 = 0) -> (int, T, Error)
```

Defined at [`completion.odin:131`](https://github.com/hectormiguel1/weave/blob/main/completion.odin#L131).

### `completion_pending`

```odin
completion_pending :: proc(q: Completion_Queue($T)) -> int
```

Defined at [`completion.odin:125`](https://github.com/hectormiguel1/weave/blob/main/completion.odin#L125).

### `completion_queue`

```odin
completion_queue :: proc(T: T, capacity: int) -> (q: Completion_Queue(T))
```

Defined at [`completion.odin:34`](https://github.com/hectormiguel1/weave/blob/main/completion.odin#L34).

### `completion_submit`

```odin
completion_submit :: proc(q: Completion_Queue($T), f: Future($T)) -> Error
```

A failed admission leaves the future with the caller. Successful submit
transfers consumption to the queue until next or destroy.

Defined at [`completion.odin:100`](https://github.com/hectormiguel1/weave/blob/main/completion.odin#L100).

### `completion_try_next`

```odin
completion_try_next :: proc(q: Completion_Queue($T)) -> (int, T, Error)
```

Defined at [`completion.odin:135`](https://github.com/hectormiguel1/weave/blob/main/completion.odin#L135).

### `copy_file`

```odin
copy_file :: proc(src: string, dst: string, from: FS, to: FS, deadline_ns: i64 = 0) -> Transfer
```

Copy one complete logical file across providers. Both endpoints are explicit
so choosing the native destination is deliberate. The write replaces dst and
may report partial progress. Use a distinct path from any live mapping.

Defined at [`fs_paths.odin:139`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L139).

### `cpu`

```odin
cpu :: proc(fn: proc(_: A) -> R, arg: A) -> (R, Error)
```

Defined at [`pools.odin:530`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L530).

### `cpu_until`

```odin
cpu_until :: proc(fn: proc(_: A) -> R, arg: A, deadline_ns: i64) -> (R, Error)
```

cpu_until is cpu with an absolute deadline (deadline_now_ns clock, 0 = none). See pool_submit_wait.

Defined at [`pools.odin:533`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L533).

### `cpu_until_outcome`

```odin
cpu_until_outcome :: proc(fn: proc(_: A) -> R, arg: A, deadline_ns: i64) -> (value: R, err: Error, ran: bool)
```

cpu_until_outcome is cpu_until that also reports whether the job started. See blocking_until_outcome.

Defined at [`pools.odin:548`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L548).

### `create_file`

```odin
create_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`fs_paths.odin:80`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L80).

### `deadline_after`

```odin
deadline_after :: proc(d: Duration) -> i64
```

Defined at [`scheduler.odin:552`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L552).

### `deadlock_reason_internal`

```odin
deadlock_reason_internal :: proc(reason: Wait_Reason) -> bool
```

True for the reasons whose completion depends only on other tasks of this runtime.

Defined at [`diagnostics_deadlock.odin:12`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_deadlock.odin#L12).

### `deadlock_timer_live_locked`

```odin
deadlock_timer_live_locked :: proc(rt: ^Runtime, e: Timer_Entry) -> bool
```

True when a timer entry still belongs to the current wait of a parked task. Entries
left behind by finished waits are stale and do not count.

Defined at [`diagnostics_deadlock.odin:22`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_deadlock.odin#L22).

### `deadlock_wake_locked`

```odin
deadlock_wake_locked :: proc(rt: ^Runtime, slot: u32)
```

Caller holds rt.mutex. Wakes one parked task with .Deadlock and queues it on its owner.

Defined at [`diagnostics_deadlock.odin:31`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_deadlock.odin#L31).

### `deferred`

```odin
deferred :: proc(T: T) -> (Future(T), Promise(T))
```

Defined at [`promise.odin:53`](https://github.com/hectormiguel1/weave/blob/main/promise.odin#L53).

### `detect_deadlock_locked`

```odin
detect_deadlock_locked :: proc(rt: ^Runtime) -> bool
```

Caller holds rt.mutex. Reports and resolves an internal stall. See the file comment.

Defined at [`diagnostics_deadlock.odin:38`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_deadlock.odin#L38).

### `dial_tcp`

```odin
dial_tcp :: proc(endpoint: Endpoint, deadline_ns: i64 = 0) -> (result: TCP_Socket, err: Error)
```

Deadlines bound time spent waiting for readiness. Zero means no deadline.

Defined at [`net_transfer.odin:97`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L97).

### `dispatcher_attach`

```odin
dispatcher_attach :: proc(d: ^Dispatcher) -> (err: Error)
```

Binds pumping to the calling OS thread. Pumping requires attachment.
Closing does not, and attaching after close returns .Closed.

Defined at [`dispatcher.odin:56`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L56).

### `dispatcher_close`

```odin
dispatcher_close :: proc(d: ^Dispatcher, discard_pending: bool = false) -> Error
```

Stops new admissions. Returns .Busy without changing state if a listener or
reservation exists, or if pending items exist and discard_pending is false.
Close attached streams and drain their final batches first. A listener keeps
its slot while its callback runs.

With discard_pending, close and the reservation check happen under one lock.
This prevents a reservation from surviving the close point. Pending items are
then discarded without the lock. Each cleanup runs once, and close returns
only after all those cleanups finish. Ordinary post data remains caller-owned.

Defined at [`dispatcher.odin:242`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L242).

### `dispatcher_destroy`

```odin
dispatcher_destroy :: proc(d: ^Dispatcher) -> Error
```

Frees the item array and resets the Dispatcher to an uninitialized, closed
state. A zero value returns .Invalid, a destroyed value returns .Closed, and
a live Dispatcher returns .Busy. A closed Dispatcher must have no pending
items, reservations, listeners, pumps, wakes, or discard cleanups in flight.

Producers must be quiescent before destroy. Calls made afterward return
.Closed. Post data and discarded then_on values remain caller-owned. The caller
must release any owned result values, for example by freeing its arena after
destroy.

Defined at [`dispatcher.odin:290`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L290).

### `dispatcher_init`

```odin
dispatcher_init :: proc(d: ^Dispatcher, capacity: int, wake: Dispatcher_Wake = nil, wake_data: rawptr = nil) -> Error
```

Binds storage to context.allocator. Returns .Busy while the Dispatcher holds
storage or is attached, and .Invalid when capacity &lt;= 0.

Defined at [`dispatcher.odin:34`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L34).

### `dispatcher_post`

```odin
dispatcher_post :: proc(d: ^Dispatcher, fn: Dispatcher_Callback, data: rawptr) -> Error
```

Queues fn(data) for the attached thread. The caller owns data. Reserved slots
count toward capacity.

Defined at [`dispatcher.odin:83`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L83).

### `dispatcher_pump`

```odin
dispatcher_pump :: proc(d: ^Dispatcher, max_count: int, budget_ns: i64 = 0) -> (ran: int, err: Error)
```

Runs up to max_count callbacks without the lock. A nonpositive budget_ns
disables the time limit.

Defined at [`dispatcher.odin:197`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L197).

### `emit`

```odin
emit :: proc(s: Sink($T), value: T, deadline_ns: i64 = 0) -> Error
```

Defined at [`stream.odin:38`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L38).

### `enter_blocking`

```odin
enter_blocking :: proc() -> Error
```

Defined at [`blocking_region.odin:19`](https://github.com/hectormiguel1/weave/blob/main/blocking_region.odin#L19).

### `enter_error`

```odin
enter_error :: proc(err: Errno) -> Error
```

Defined at [`uring.odin:292`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L292).

### `entry0_status`

```odin
entry0_status :: proc(data: rawptr) -> Error
```

Defined at [`future.odin:118`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L118).

### `entry0_void`

```odin
entry0_void :: proc(data: rawptr) -> Error
```

Non-generic entries for void and error-only procedures.

Defined at [`future.odin:113`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L113).

### `fiber_mutex_init`

```odin
fiber_mutex_init :: proc(m: ^Fiber_Mutex) -> Error
```

Defined at [`sync.odin:40`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L40).

### `fiber_mutex_lock`

```odin
fiber_mutex_lock :: proc(m: ^Fiber_Mutex) -> Error
```

Defined at [`sync.odin:42`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L42).

### `fiber_mutex_lock_deadline`

```odin
fiber_mutex_lock_deadline :: proc(m: ^Fiber_Mutex, deadline_ns: i64) -> Error
```

Like fiber_mutex_lock, with the same absolute deadline rule as
semaphore_acquire_deadline.

Defined at [`sync.odin:46`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L46).

### `fiber_mutex_try_lock`

```odin
fiber_mutex_try_lock :: proc(m: ^Fiber_Mutex) -> Error
```

Defined at [`sync.odin:50`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L50).

### `fiber_mutex_unlock`

```odin
fiber_mutex_unlock :: proc(m: ^Fiber_Mutex) -> Error
```

Defined at [`sync.odin:52`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L52).

### `fiber_prepare`

```odin
fiber_prepare :: proc "contextless"(stack: []u8, entry: proc "cdecl"(_: rawptr), arg: rawptr) -> Fiber_Context
```

The first switch calls entry(arg) with the caller's floating-point state.
The stack must outlive the fiber. Returning from entry traps.

Defined at [`fiber_posix.odin:47`](https://github.com/hectormiguel1/weave/blob/main/fiber_posix.odin#L47).

### `fiber_stack_alloc`

```odin
fiber_stack_alloc :: proc "contextless"(size: int) -> ([]u8, bool)
```

Round up to the system page size. The guard below the returned stack
must occupy whole pages, including on 16 KiB and 64 KiB systems.

Defined at [`fiber_stack_posix.odin:11`](https://github.com/hectormiguel1/weave/blob/main/fiber_stack_posix.odin#L11).

### `fiber_stack_free`

```odin
fiber_stack_free :: proc "contextless"(stack: []u8)
```

Supply the exact usable slice from fiber_stack_alloc to free both regions.

Defined at [`fiber_stack_posix.odin:26`](https://github.com/hectormiguel1/weave/blob/main/fiber_stack_posix.odin#L26).

### `fiber_switch`

```odin
fiber_switch :: proc "cdecl"(from: ^Fiber_Context, to: Fiber_Context)
```

Save the current stack pointer in from and resume to. A suspended
context may be resumed exactly once until its next suspension.

Defined at [`fiber_posix.odin:36`](https://github.com/hectormiguel1/weave/blob/main/fiber_posix.odin#L36).

### `file_stat`

```odin
file_stat :: proc(f: ^File) -> (File_Info, Error)
```

Returns the size and metadata of the open file.

Defined at [`files.odin:153`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L153).

### `file_stat_until`

```odin
file_stat_until :: proc(f: ^File, deadline_ns: i64) -> (info: File_Info, err: Error)
```

file_stat_until is file_stat with an absolute deadline. A stat that ran after the deadline returns its
info with .Deadline.

Defined at [`files.odin:157`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L157).

### `file_stream`

```odin
file_stream :: proc(f: ^File) -> Stream
```

Returns a `core:io.Stream` that reads and writes the file through the same blocking jobs as the
positional API. The stream has its own cursor, which starts at the file's current position.

Ownership: the stream borrows `f`. `f` must stay at the same address and open for as long as the
stream is used, and the caller still owns it. `io.close(stream)` closes the underlying file, the
same as `close_file(f)`. `io.destroy` does nothing.

Mapping: weave errors that have no io.Error equivalent (for example .Busy, .Cancelled or .Capacity)
become io.Error.Unknown. Call the File API directly when the exact cause matters.
Flush is a no-op because File is unbuffered. Use `file_sync` for durability.

Defined at [`files_stream.odin:18`](https://github.com/hectormiguel1/weave/blob/main/files_stream.odin#L18).

### `file_sync`

```odin
file_sync :: proc(f: ^File) -> Error
```

Commits the file's data and metadata to stable storage. Linux uses fsync. Darwin uses F_FULLFSYNC, which also
flushes the drive's cache, and falls back to fsync where the file system refuses it. When a cancellation arrives
during the sync, the sync still completes and the result is .Cancelled unless the sync itself failed.

Defined at [`files.odin:172`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L172).

### `file_sync_until`

```odin
file_sync_until :: proc(f: ^File, deadline_ns: i64) -> Error
```

file_sync_until is file_sync with an absolute deadline. A sync that is skipped because the deadline
passed first leaves the data unsynced; one that completed after the deadline reports .Deadline.

Defined at [`files.odin:176`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L176).

### `finish`

```odin
finish :: proc(token: Task_Token) -> Error
```

finish joins a validated child without interruption and releases its frame
exactly once. The frame is released only when the join completed, so a join
that did not finish never frees a live frame.

Defined at [`future.odin:198`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L198).

### `frame_free`

```odin
frame_free :: proc(data: rawptr)
```

Defined at [`future.odin:92`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L92).

### `free_listing`

```odin
free_listing :: proc(entries: []Dir_Entry)
```

Defined at [`fs_ops.odin:69`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L69).

### `fs_change`

```odin
fs_change :: proc(request: FS_Change, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer
```

A started change can take effect even when its wait returns Cancelled or Deadline.

Defined at [`fs_ops.odin:94`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L94).

### `fs_methods`

```odin
fs_methods :: proc(T: T, as_fs: proc(_: T) -> FS) -> ^FS_Methods(T)
```

Defined at [`fs_methods.odin:40`](https://github.com/hectormiguel1/weave/blob/main/fs_methods.odin#L40).

### `future_snapshot`

```odin
future_snapshot :: proc(f: Future($T)) -> (Future_Status, bool)
```

future_snapshot reads task state under the scheduler lock. It does not
reserve or consume the future; state can change as soon as it returns.

Defined at [`future.odin:321`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L321).

### `handle_async_read`

```odin
handle_async_read :: proc(h: ^FS_Handle, dst: []u8, offset: i64, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`fs_handles.odin:195`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L195).

### `handle_async_write`

```odin
handle_async_write :: proc(h: ^FS_Handle, src: []u8, offset: i64, deadline_ns: i64 = 0) -> Future($T=int)
```

Defined at [`fs_handles.odin:198`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L198).

### `handle_close`

```odin
handle_close :: proc(h: ^FS_Handle) -> Error
```

Join all users before closing. A successful close consumes the pointer.
Outstanding async operations retain the handle through consumption.

Defined at [`fs_handles.odin:121`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L121).

### `handle_read`

```odin
handle_read :: proc(h: ^FS_Handle, dst: []u8, offset: i64, deadline_ns: i64 = 0) -> Transfer
```

Defined at [`fs_handles.odin:189`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L189).

### `handle_write`

```odin
handle_write :: proc(h: ^FS_Handle, src: []u8, offset: i64, deadline_ns: i64 = 0) -> Transfer
```

Defined at [`fs_handles.odin:192`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L192).

### `is_cancelled`

```odin
is_cancelled :: proc(f: Future($T)) -> bool
```

Defined at [`future.odin:343`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L343).

### `is_ready`

```odin
is_ready :: proc(f: Future($T)) -> bool
```

Defined at [`future.odin:338`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L338).

### `launch`

```odin
launch :: proc(T: T, frame: ^F, entry: Task_Entry) -> Future(T)
```

launch submits a frame. On admission failure it frees the frame here, so the
caller never has to clean up a frame that was not accepted.

Defined at [`future.odin:103`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L103).

### `leave_blocking`

```odin
leave_blocking :: proc()
```

Defined at [`blocking_region.odin:55`](https://github.com/hectormiguel1/weave/blob/main/blocking_region.odin#L55).

### `listen_tcp`

```odin
listen_tcp :: proc(endpoint: Endpoint, reuse_address: bool = ODIN_OS != .Windows) -> (TCP_Socket, Error)
```

`reuse_address` frees the port right after a server stops. On Windows it would also let another program take a port in use.

Defined at [`net_transfer.odin:88`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L88).

### `load_blob`

```odin
load_blob :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> (Blob, Error)
```

Defined at [`blob.odin:29`](https://github.com/hectormiguel1/weave/blob/main/blob.odin#L29).

### `load_many`

```odin
load_many :: proc(paths: []string, out: []Load_Result, fs: FS = {}, concurrency: int = 0, deadline_ns: i64 = 0) -> Error
```

Coalesce identical path bytes within one call. Provider-specific aliases
remain distinct. Workers drain even when another path fails.

Defined at [`load_many.odin:29`](https://github.com/hectormiguel1/weave/blob/main/load_many.odin#L29).

### `ls`

```odin
ls :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> ([]Dir_Entry, Error)
```

Immediate children, sorted by name. Release the snapshot with free_listing.

Defined at [`fs_ops.odin:60`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L60).

### `mkdir`

```odin
mkdir :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`fs_paths.odin:64`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L64).

### `mkdir_all`

```odin
mkdir_all :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`fs_paths.odin:72`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L72).

### `native_fs`

```odin
native_fs :: proc() -> FS
```

Defined at [`fs_methods.odin:139`](https://github.com/hectormiguel1/weave/blob/main/fs_methods.odin#L139).

### `net_init`

```odin
net_init :: proc(id: u64, max_sockets: int = 0) -> Error
```

Creates the socket table and reactor for scheduler runtime `id`. max_sockets = 0 means
NET_DEFAULT_MAX_SOCKETS. Negative values and values above NET_MAX_SOCKETS_LIMIT are .Invalid.

Defined at [`net_common.odin:34`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L34).

### `net_shutdown`

```odin
net_shutdown :: proc(id: u64)
```

Stops the reactor, closes every socket still tracked by the runtime, and frees its table.
Called after the runtime's workers have joined, so no task is parked on these sockets.

Defined at [`net_common.odin:113`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L113).

### `open_file`

```odin
open_file :: proc(path: string, flags: File_Flags = {.Read}, perm: Permissions = os.Permissions_Default_File) -> (File, Error)
```

Opens the file at `path`. The default flags open the file for reading.
Pass `{.Create, .Trunc, .Write}` and similar flags to write.

Ownership: the returned File owns the descriptor. Release it with `close_file` or
`close_file_cleanup` from a cleanup path.
On error the File is closed and the result is the zero File. A cancellation that arrives
while the open runs also yields .Cancelled and the zero File: the descriptor is released
before returning, so nothing leaks.

Defined at [`files.odin:47`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L47).

### `open_file_until`

```odin
open_file_until :: proc(path: string, deadline_ns: i64, flags: File_Flags = {.Read}, perm: Permissions = os.Permissions_Default_File) -> (File, Error)
```

Like open_file, with an absolute deadline (deadline_now_ns clock, 0 = none). An expired call is refused
before the open runs. A deadline that passes while the open is queued skips it. An open that ran
always completes: when it succeeds after the deadline, the descriptor is closed and the result is
.Deadline with the zero File.

Defined at [`files.odin:59`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L59).

### `open_path`

```odin
open_path :: proc(path: string, mode: Open_Mode = .Read, fs: FS = {}, deadline_ns: i64 = 0) -> (^FS_Handle, Error)
```

Defined at [`fs_handles.odin:81`](https://github.com/hectormiguel1/weave/blob/main/fs_handles.odin#L81).

### `owned_data`

```odin
owned_data :: proc(token: Task_Token) -> (rawptr, Error)
```

owned_data validates a token and checks that the calling task launched it.
It does not join, consume or release anything.

Defined at [`future.odin:193`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L193).

### `parallel_for`

```odin
parallel_for :: proc(values: []T, fn: proc(_: T) -> Error, options: Parallel_Options = {}) -> Error
```

Only concurrency children exist, regardless of the input length. The
frame lives on the blocked caller until the entire worker scope joins.

Defined at [`parallel_for.odin:21`](https://github.com/hectormiguel1/weave/blob/main/parallel_for.odin#L21).

### `pio_capture_pair`

```odin
pio_capture_pair :: proc() -> (r: Fd, w: Fd, ok: bool)
```

pio_capture_pair is pipe2 with only the read end nonblocking. Both ends are close-on-exec.

Defined at [`proc_io_linux.odin:25`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L25).

### `pio_close`

```odin
pio_close :: proc(fd: Fd)
```

Defined at [`proc_io_linux.odin:57`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L57).

### `pio_dup`

```odin
pio_dup :: proc(fd: Fd) -> (Fd, bool)
```

Defined at [`proc_io_linux.odin:59`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L59).

### `pio_read`

```odin
pio_read :: proc(fd: Fd, dst: []u8) -> (int, Pio_Status)
```

Defined at [`proc_io_linux.odin:42`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L42).

### `pio_send`

```odin
pio_send :: proc(fd: Fd, src: []u8) -> (int, Pio_Status)
```

pio_send never raises SIGPIPE: a peer that has gone yields .Closed.

Defined at [`proc_io_linux.odin:49`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L49).

### `pio_shutdown_read`

```odin
pio_shutdown_read :: proc(fd: Fd)
```

Defined at [`proc_io_linux.odin:56`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L56).

### `pio_stream_pair`

```odin
pio_stream_pair :: proc() -> (a: Fd, b: Fd, ok: bool)
```

pio_stream_pair returns two connected Unix stream sockets, both nonblocking and
close-on-exec, set atomically at creation.

Defined at [`proc_io_linux.odin:14`](https://github.com/hectormiguel1/weave/blob/main/proc_io_linux.odin#L14).

### `pipe_make`

```odin
pipe_make :: proc() -> (Pipe_Reader, Pipe_Writer, Error)
```

pipe_make returns a connected pair of nonblocking endpoints. The stream is a
Unix stream socket pair, not a pipe, because a socket can refuse SIGPIPE per
descriptor: a write after the reader closed returns .Closed instead of raising
SIGPIPE (MSG_NOSIGNAL on Linux, SO_NOSIGPIPE on Darwin).

Defined at [`proc_io.odin:80`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L80).

### `pipe_read`

```odin
pipe_read :: proc(r: ^Pipe_Reader, dst: []u8, deadline_ns: i64 = 0) -> (int, Error)
```

Reads finish after one successful syscall. Writes drain the buffer, keeping
the number of bytes accepted if the peer closes or the wait is interrupted.

Defined at [`proc_io.odin:111`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L111).

### `pipe_reader_close`

```odin
pipe_reader_close :: proc(r: ^Pipe_Reader)
```

Defined at [`proc_io.odin:86`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L86).

### `pipe_write`

```odin
pipe_write :: proc(w: ^Pipe_Writer, src: []u8, deadline_ns: i64 = 0) -> (int, Error)
```

Defined at [`proc_io.odin:115`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L115).

### `pipe_writer_close`

```odin
pipe_writer_close :: proc(w: ^Pipe_Writer)
```

Defined at [`proc_io.odin:99`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L99).

### `pool_init`

```odin
pool_init :: proc(p: ^Pool, workers: int, capacity: int) -> Error
```

Defined at [`pools.odin:83`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L83).

### `pool_invoke`

```odin
pool_invoke :: proc(A: A, R: R) -> (proc(_: rawptr))
```

Defined at [`pools.odin:414`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L414).

### `pool_run`

```odin
pool_run :: proc(kind: Pool_Kind, fn: proc(_: A) -> R, arg: A, gate: bool, deadline_ns: i64 = 0, inherit_deadline: bool = false) -> (result: R, ran: bool, err: Error)
```

pool_run runs fn on a pool worker and parks the caller until the job finishes or is skipped.

`ran` reports whether `fn` was invoked. If true, `result` is valid even with .Cancelled or
.Deadline. If false, `err` explains why it never started, such as .Deadline, .Cancelled,
.Capacity, or .Closed. `gate`, absolute `deadline_ns`, and `inherit_deadline` go to
pool_submit_wait. Zero means no deadline. Inherited task deadlines are read in the same critical
section as the gate.

Defined at [`pools.odin:467`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L467).

### `pool_run_cleanup`

```odin
pool_run_cleanup :: proc(kind: Pool_Kind, fn: proc(_: A) -> R, arg: A) -> (result: R, ran: bool, err: Error)
```

pool_run_cleanup runs a job whose effect must happen, such as closing a descriptor. It ignores
cancellation and has no deadline, so the caller's timeout cannot skip the effect. On .Capacity it
yields and retries. A refused job was never queued, so the retry is safe. Other errors, such as
.Closed during shutdown, return without retrying.

Defined at [`pools.odin:514`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L514).

### `pool_shutdown`

```odin
pool_shutdown :: proc(p: ^Pool)
```

Defined at [`pools.odin:146`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L146).

### `pool_submit_wait`

```odin
pool_submit_wait :: proc(pool: ^Pool, invoke: proc(_: rawptr), data: rawptr, finished: ^int, gate: bool = true, deadline_ns: i64 = 0, inherit_deadline: bool = false) -> Error
```

pool_submit_wait queues one job and parks the calling task until a worker finishes with it.

The noninterruptible park keeps argument storage valid until the worker publishes `finished`,
even if parking reports an error after enqueue. `gate` rejects callers that are already cancelled
before enqueue, and cleanup disables it. A queued job can still run after cancellation.
`deadline_ns` is absolute on the deadline_now_ns clock, and 0 means none. The caller checks it
before enqueue and after the job returns, and the worker checks it on dequeue. The worker skips
expired queued jobs. Started jobs finish, and their result stays valid with .Deadline or .Cancelled.

Defined at [`pools.odin:431`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L431).

### `pool_worker`

```odin
pool_worker :: proc(p: ^Pool)
```

Defined at [`pools.odin:195`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L195).

### `pools_acquire`

```odin
pools_acquire :: proc(id: u64) -> ^Pools_Runtime
```

pools_acquire finds the runtime and takes a reference that keeps it alive. Pair every non-nil result
with pools_release. A runtime being shut down is not found, so the call fails with .Closed.

Defined at [`pools.odin:382`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L382).

### `pools_find`

```odin
pools_find :: proc(id: u64) -> ^Pools_Runtime
```

pools_find looks up a runtime without taking a reference. It is for inspection in tests and must
not be used to reach the pools, because shutdown may free the runtime after this returns.

Defined at [`pools.odin:374`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L374).

### `pools_init`

```odin
pools_init :: proc(id: u64, blocking_workers: int = 0, cpu_workers: int = 0, pool_capacity: int = 0, enable_uring: bool = false, enable_iocp: bool = false) -> Error
```

Defined at [`pools.odin:235`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L235).

### `pools_init_with_limits`

```odin
pools_init_with_limits :: proc(id: u64, blocking_workers: int, cpu_workers: int, capacity: int) -> Error
```

Defined at [`pools.odin:247`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L247).

### `pools_release`

```odin
pools_release :: proc(runtime: ^Pools_Runtime)
```

Defined at [`pools.odin:390`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L390).

### `pools_shutdown`

```odin
pools_shutdown :: proc(id: u64)
```

Runtime lifecycle hook. Shutdown waits for outstanding borrows and
must run on the host after worker joins, never on a scheduler task.

Defined at [`pools.odin:334`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L334).

### `process_cleanup`

```odin
process_cleanup :: proc(p: Process)
```

process_cleanup must only receive a child that has started and has not been
reaped; a reaped pid may already belong to another process.

Defined at [`proc_io.odin:170`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L170).

### `process_reap_cleanup`

```odin
process_reap_cleanup :: proc(p: Process) -> Unit
```

process_reap_cleanup kills a child that has not been reaped yet, then waits for it.

Defined at [`proc_io.odin:162`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L162).

### `process_run`

```odin
process_run :: proc(argv: []string, deadline_ns: i64 = 0, output_limit: int = 8 * 1024 * 1024, allocator: Allocator = context.allocator) -> (result: Process_Result, err: Error)
```

Run argv directly with null stdin. Drain both pipes once more after exit,
without waiting for EOF from handles inherited by grandchildren.

Defined at [`process.odin:42`](https://github.com/hectormiguel1/weave/blob/main/process.odin#L42).

### `process_start_blocking`

```odin
process_start_blocking :: proc(a: Process_Args) -> (struct {p: Process, e: Error})
```

Defined at [`proc_io.odin:156`](https://github.com/hectormiguel1/weave/blob/main/proc_io.odin#L156).

### `promise_resolve`

```odin
promise_resolve :: proc(p: Promise($T), value: T, err: Error = .None) -> (reject: Error)
```

A successful call transfers ownership of a Blob. A refusal leaves it
with the producer. The caller must never mutate a published result.

Defined at [`promise.odin:57`](https://github.com/hectormiguel1/weave/blob/main/promise.odin#L57).

### `provider_fs`

```odin
provider_fs :: proc(provider: ^T) -> FS
```

A provider can declare any subset of the typed procedure fields above,
directly or via a using table. The receiver and table are borrowed through
completion. These callbacks run on pool workers and must not call task APIs.

Defined at [`fs_provider.odin:29`](https://github.com/hectormiguel1/weave/blob/main/fs_provider.odin#L29).

### `read_at`

```odin
read_at :: proc(f: ^File, p: []u8, offset: i64) -> Transfer
```

Reads up to len(p) bytes starting at absolute `offset`. The file cursor is not used or changed.
Follows the io.ReaderAt convention. When fewer than len(p) bytes were available, `n` is the count
read and `err = .EOF`. At or past end of file the result is `n = 0, err = .EOF`. A read that
fills `p` returns `err = .None`. Use `read_full_at` to require a full buffer.

Defined at [`files.odin:102`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L102).

### `read_at_until`

```odin
read_at_until :: proc(f: ^File, p: []u8, offset: i64, deadline_ns: i64) -> Transfer
```

Like read_at, with an absolute deadline (deadline_now_ns clock, 0 = none). Progress is kept: `n` counts
the bytes read before the deadline, and a transfer that ran completes with its count and .Deadline
when the deadline passed during it. An expired call transfers nothing.

Defined at [`files.odin:111`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L111).

### `read_entire_file`

```odin
read_entire_file :: proc(path: string) -> ([]u8, Error)
```

Reads the whole file at `path` into memory.

Ownership: the slice is allocated with `context.allocator` at the call. The caller owns it in
every case and must free it with `delete(data)`, even when `err != .None`. `delete` on nil is safe.
On error the slice holds whatever was read before the failure, including after a cancellation.
Open and stat errors return nil. The descriptor is released on every path, cancelled or not.

Defined at [`files.odin:194`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L194).

### `read_entire_file_until`

```odin
read_entire_file_until :: proc(path: string, deadline_ns: i64) -> ([]u8, Error)
```

Like read_entire_file, with one absolute deadline (deadline_now_ns clock, 0 = none) for the open, the
stat and every read. Use this form where the function cannot be passed as a value with extra arguments
(for example to async). A deadline that passes mid-read keeps the bytes read so far and reports
.Deadline. The descriptor is still released on every path, including a deadline that passes
before the open runs.

Defined at [`files.odin:203`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L203).

### `read_file`

```odin
read_file :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> ([]u8, Error)
```

Reads the whole file at `path` through `fs` (zero FS = native).

Ownership: the caller owns the returned slice and frees it with delete(data, context.allocator). The slice is
allocated with context.allocator at the call, in every case, including on error. A custom load writes into a
heap scratch buffer that weave frees before returning. On error the slice holds the bytes read before the
failure, and it is nil for a refused or missing file. A cancelled or expired call keeps its partial bytes.

Borrowed lifetime: `path` must stay valid until the call returns. It is not copied.

Defined at [`fs.odin:53`](https://github.com/hectormiguel1/weave/blob/main/fs.odin#L53).

### `read_file_at`

```odin
read_file_at :: proc(path: string, dst: []u8, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer
```

Reads into `dst` at absolute `offset` through `fs` (zero FS = native). Follows read_at: `n` counts the bytes
placed in dst before any error. Progress is kept under cancellation and deadline. The caller keeps ownership
of dst, and it is borrowed for the call only. A negative offset is .Invalid, and a custom FS without read_at
is .Unsupported.

Defined at [`fs.odin:63`](https://github.com/hectormiguel1/weave/blob/main/fs.odin#L63).

### `read_files_at`

```odin
read_files_at :: proc(requests: []Read_Range, results: []Transfer, fs: FS = {}, deadline_ns: i64 = 0) -> (completed: int, err: Error)
```

read_files_at runs a batch of positional reads in request order, storing request i's result in
results[i], and returns the processed count with an aggregate error.

completed is the processed-prefix length: only results[:completed] is written, each invoked or
refused as invalid. An errored request still counts; its error and progress sit in results[i],
never in the aggregate err. The aggregate covers only dispatch and timing: .Invalid, .Unsupported,
.No_Scope (outside a task with work to do), .Cancelled, .Deadline, or a pool error; .None means all
ran. A negative offset yields .Invalid without dispatch; every other request, empty path included,
runs in order under backend-owned errors. An empty batch returns (0, .None) with no pool trip.

One pool trip serves the batch. Custom callbacks run in order on one blocking worker, which checks
the caller's cancel flag and effective deadline (own or inherited) between callbacks only: a started
callback runs to completion, and an already-expired queued batch skips whole with completed 0.
Native reads open and close per path (ring-staged when io_uring is on), keeping progress and
stopping the batch on interruption. Fields set with read_at nil is .Unsupported; never host fallback.

A callback runs on a blocking worker with no task context: no weave blocking/file/pool calls and no
waiting on tasks, or it can deadlock. deadline_ns is absolute on deadline_now_ns; 0 is none.

Defined at [`fs_batch.odin:42`](https://github.com/hectormiguel1/weave/blob/main/fs_batch.odin#L42).

### `read_full_at`

```odin
read_full_at :: proc(f: ^File, p: []u8, offset: i64) -> Transfer
```

Reads until `p` is full or the file ends. If the file ends first the result is `err = .EOF`
with the number of bytes read. Errors keep the progress made before them.

Defined at [`files.odin:132`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L132).

### `read_full_at_until`

```odin
read_full_at_until :: proc(f: ^File, p: []u8, offset: i64, deadline_ns: i64) -> Transfer
```

read_full_at_until is read_full_at with one absolute deadline for the whole read. The deadline is
checked before each chunk, so a read stops with the bytes it has and .Deadline.

Defined at [`files.odin:138`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L138).

### `read_ranges_at`

```odin
read_ranges_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> (int, Error)
```

One file operation gate covers the entire, ordered batch. Each result in the
completed prefix reports its own progress, including invalid offsets and EOF.
Dispatch failure or cancellation stops the batch and leaves the suffix alone.

Defined at [`file_ranges.odin:12`](https://github.com/hectormiguel1/weave/blob/main/file_ranges.odin#L12).

### `read_ranges_concurrent_at`

```odin
read_ranges_concurrent_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> (int, Error)
```

Independent positional reads. Each wave drains before cancellation is
reported. Results retain input order. A short read is reported as EOF.
Falls back to a single pool job when native batching is unavailable.

Defined at [`file_ranges.odin:19`](https://github.com/hectormiguel1/weave/blob/main/file_ranges.odin#L19).

### `ready_future`

```odin
ready_future :: proc(value: T, err: Error = .None) -> Future(T)
```

Defined at [`promise.odin:48`](https://github.com/hectormiguel1/weave/blob/main/promise.odin#L48).

### `receive`

```odin
receive :: proc(s: Source($T), deadline_ns: i64 = 0) -> (T, Error)
```

Defined at [`stream.odin:52`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L52).

### `receive_many`

```odin
receive_many :: proc(s: Source($T), dst: []T, deadline_ns: i64 = 0) -> (count: int, err: Error)
```

Waits for the first value, then drains immediately available values. If any
value was received, closure during the drain still returns .None.

Defined at [`stream.odin:64`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L64).

### `recv`

```odin
recv :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (n: int, err: Error)
```

Defined at [`net_transfer.odin:115`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L115).

### `recv_from`

```odin
recv_from :: proc(sock: UDP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (n: int, peer: Endpoint, err: Error)
```

Defined at [`net_transfer.odin:127`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L127).

### `remove_path`

```odin
remove_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`fs_paths.odin:128`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L128).

### `rename_path`

```odin
rename_path :: proc(path: string, destination: string, fs: FS = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`fs_paths.odin:120`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L120).

### `request_shutdown`

```odin
request_shutdown :: proc(runtime_id: u64) -> Error
```

request_shutdown marks the runtime root and all of its descendants cancelled.
It is safe to call from a host thread or from a task in any runtime. Cancellation
wakes interruptible waits; running code and non-interruptible pool jobs keep their
stacks until they return cooperatively. The root run result is the root task's
ordinary result: it is .Cancelled only when the root returns that error (usually
after an interruptible operation or check_cancel observes cancellation).

Defined at [`shutdown.odin:13`](https://github.com/hectormiguel1/weave/blob/main/shutdown.odin#L13).

### `resolve`

```odin
resolve :: proc(hostname_and_maybe_port: string) -> (Resolved_Addresses, Error)
```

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

Defined at [`dns.odin:33`](https://github.com/hectormiguel1/weave/blob/main/dns.odin#L33).

### `resolve_until`

```odin
resolve_until :: proc(hostname_and_maybe_port: string, deadline_ns: i64) -> (addrs: Resolved_Addresses, err: Error)
```

Like resolve, with an absolute deadline (deadline_now_ns clock, 0 = none). An expired call is refused
without a lookup, and a lookup still queued when the deadline passes is skipped. A lookup that ran is
never abandoned: when it finishes after the deadline, its addresses are returned with .Deadline.
A cancellation during the lookup still discards the addresses, as in resolve.

Defined at [`dns.odin:43`](https://github.com/hectormiguel1/weave/blob/main/dns.odin#L43).

### `ring_close`

```odin
ring_close :: proc(r: ^Ring)
```

Defined at [`uring.odin:361`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L361).

### `ring_expire_locked`

```odin
ring_expire_locked :: proc(r: ^Ring, waits: ^[32]Wait_Token) -> int
```

ring_expire_locked fails every queued request whose deadline has passed. It runs before any entry
is prepared, so an expired request never reaches the kernel. Its waiter is collected here and woken
by the caller after r.lock is released. Accepted requests are not touched: they always drain.

Defined at [`uring.odin:142`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L142).

### `ring_fail_refused`

```odin
ring_fail_refused :: proc(r: ^Ring, idxs: []int, err: Error)
```

Defined at [`uring.odin:319`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L319).

### `ring_init`

```odin
ring_init :: proc(r: ^Ring, entries: u32 = URING_MAX_OUTSTANDING) -> Error
```

A zero Ring is a usable blocking-pool backend. If setup returns .Unsupported,
ring_read and ring_write continue to work through blocking. Close prevents later calls.

Defined at [`uring.odin:86`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L86).

### `ring_io`

```odin
ring_io :: proc(r: ^Ring, kind: Uring_Kind, fd: Fd, buffer: []u8, offset: i64, explicit_deadline_ns: i64) -> (int, Error)
```

Cancellation semantics. A request is either refused before it is queued (a cancelled caller gets .Cancelled and
no I/O), or accepted and then run to completion. A cancellation that arrives while an accepted request runs
is reported only after its completion, and the transferred count stands. ring_close drains queued and accepted
requests and then returns. Refused requests fail with the reason.

Defined at [`uring.odin:381`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L381).

### `ring_mark_accepted`

```odin
ring_mark_accepted :: proc(r: ^Ring, idxs: []int)
```

Defined at [`uring.odin:300`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L300).

### `ring_next_deadline_locked`

```odin
ring_next_deadline_locked :: proc(r: ^Ring) -> i64
```

ring_next_deadline_locked returns the earliest deadline among queued requests, or 0 when none has one.

Defined at [`uring.odin:154`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L154).

### `ring_poll_timeout`

```odin
ring_poll_timeout :: proc(next_ns: i64) -> i32
```

ring_poll_timeout converts the earliest queued deadline into a poll timeout in milliseconds, rounded
up so the sweep runs no earlier than the deadline. Zero means no queued request has a deadline.

Defined at [`uring.odin:165`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L165).

### `ring_read`

```odin
ring_read :: proc(r: ^Ring, fd: Fd, buffer: []u8, offset: i64) -> (int, Error)
```

Defined at [`uring.odin:416`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L416).

### `ring_read_until`

```odin
ring_read_until :: proc(r: ^Ring, fd: Fd, buffer: []u8, offset: i64, deadline_ns: i64) -> (int, Error)
```

ring_read_until and ring_write_until take an absolute deadline (deadline_now_ns clock, 0 = none).
A request whose deadline passes before the kernel accepts it fails with .Deadline and never reaches
the kernel. An accepted request drains, and its count stands alongside .Deadline if the deadline
passed while it ran.

Defined at [`uring.odin:427`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L427).

### `ring_reap`

```odin
ring_reap :: proc(r: ^Ring)
```

ring_reap copies the ready completions and delivers each accepted request's result.

Defined at [`uring.odin:332`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L332).

### `ring_submit_batch`

```odin
ring_submit_batch :: proc(r: ^Ring, batch: []int)
```

ring_submit_batch hands the prepared entries to the kernel until each one is accepted or the
kernel refuses the rest. An accepted entry becomes active. Its completion is drained by ring_reap
before the caller regains its buffer. A refused entry is withdrawn from the submission queue, so the
kernel can never run it later, and it fails. Only the caller that queued it sees that failure.

Defined at [`uring.odin:255`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L255).

### `ring_wake_fd`

```odin
ring_wake_fd :: proc(fd: Fd)
```

Defined at [`uring.odin:122`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L122).

### `ring_withdraw`

```odin
ring_withdraw :: proc(r: ^Ring)
```

ring_withdraw removes every unconsumed submission entry. The kernel consumes entries in order, so the
shared head marks the first entry it did not accept. Resetting the tail to it leaves nothing for the kernel to run.

Defined at [`uring.odin:311`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L311).

### `ring_worker`

```odin
ring_worker :: proc(r: ^Ring)
```

ring_worker is the only thread that touches the kernel ring. Each pass fails any expired queued
request, prepares the rest, hands them to the kernel, and then waits for completions or the next
queued deadline. Nothing is marked submitted until the kernel has accepted it.

Defined at [`uring.odin:177`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L177).

### `ring_write`

```odin
ring_write :: proc(r: ^Ring, fd: Fd, buffer: []u8, offset: i64) -> (int, Error)
```

Defined at [`uring.odin:419`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L419).

### `ring_write_until`

```odin
ring_write_until :: proc(r: ^Ring, fd: Fd, buffer: []u8, offset: i64, deadline_ns: i64) -> (int, Error)
```

Defined at [`uring.odin:430`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L430).

### `run`

```odin
run :: proc(app: proc() -> Error, options: Options = {}) -> Error
```

Defined at [`run_data.odin:8`](https://github.com/hectormiguel1/weave/blob/main/run_data.odin#L8).

### `run_with_data`

```odin
run_with_data :: proc(app: proc(_: A) -> Error, arg: A, options: Options = {}) -> Error
```

Defined at [`run_data.odin:13`](https://github.com/hectormiguel1/weave/blob/main/run_data.odin#L13).

### `runtime_current_id`

```odin
runtime_current_id :: proc() -> u64
```

Id of the runtime that owns the calling task or worker, or 0 outside a runtime.
Pass it to runtime_snapshot and runtime_trace_copy from any thread.

Defined at [`diagnostics.odin:134`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L134).

### `runtime_snapshot`

```odin
runtime_snapshot :: proc(runtime_id: u64, out: []Task_Info) -> (info: Runtime_Info, err: Error)
```

Fills out with the tasks in use, in slot order, and returns the counters.
Entries past len(out) are counted but not copied. Returns .Invalid when no live
runtime has the given id, for example before run starts or after it returns.

Defined at [`diagnostics.odin:110`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L110).

### `runtime_status`

```odin
runtime_status :: proc() -> (Runtime_Status, Error)
```

runtime_status returns a point-in-time, value-only status view of the caller's runtime.
Returns .Invalid when called outside a runtime worker or task.

Pool and ring state are read before taking rt.mutex so no locks nest across subsystems.
Task slots are scanned only when this procedure is called.

Defined at [`status.odin:77`](https://github.com/hectormiguel1/weave/blob/main/status.odin#L77).

### `runtime_trace_copy`

```odin
runtime_trace_copy :: proc(runtime_id: u64, out: []Trace_Record) -> (written: int, total: u64, err: Error)
```

Copies the most recent records that fit in out, oldest first, and returns how many
were copied and the total ever recorded. Records older than the ring are gone.
Returns .Invalid when no live runtime has the given id.

Defined at [`diagnostics_trace.odin:51`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_trace.odin#L51).

### `scheduler_find_locked`

```odin
scheduler_find_locked :: proc(runtime_id: u64) -> ^Runtime
```

Caller holds scheduler_registry_mutex.

Defined at [`diagnostics.odin:46`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L46).

### `scheduler_stack_stats`

```odin
scheduler_stack_stats :: proc() -> (allocations: int, reuses: int)
```

Defined at [`scheduler.odin:1089`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L1089).

### `semaphore_acquire`

```odin
semaphore_acquire :: proc(s: ^Semaphore) -> Error
```

Defined at [`sync.odin:22`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L22).

### `semaphore_acquire_deadline`

```odin
semaphore_acquire_deadline :: proc(s: ^Semaphore, deadline_ns: i64) -> Error
```

Like semaphore_acquire, but gives up at the absolute monotonic deadline_ns (zero
waits without a timeout). On .Deadline no token was taken.

Defined at [`sync.odin:26`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L26).

### `semaphore_init`

```odin
semaphore_init :: proc(s: ^Semaphore, limit: int, initial: int) -> Error
```

Defined at [`sync.odin:10`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L10).

### `semaphore_release`

```odin
semaphore_release :: proc(s: ^Semaphore) -> Error
```

Defined at [`sync.odin:36`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L36).

### `semaphore_try_acquire`

```odin
semaphore_try_acquire :: proc(s: ^Semaphore) -> Error
```

Defined at [`sync.odin:31`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L31).

### `send`

```odin
send :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (n: int, err: Error)
```

Defined at [`net_transfer.odin:121`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L121).

### `send_all`

```odin
send_all :: proc(sock: TCP_Socket, buf: []u8, deadline_ns: i64 = 0) -> (done: int, err: Error)
```

Bound uninterrupted progress without yielding again after a Linux reactor park.

Defined at [`net_transfer.odin:142`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L142).

### `send_to`

```odin
send_to :: proc(sock: UDP_Socket, buf: []u8, endpoint: Endpoint, deadline_ns: i64 = 0) -> (n: int, err: Error)
```

Defined at [`net_transfer.odin:134`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L134).

### `set_deadline_ns`

```odin
set_deadline_ns :: proc(absolute_ns: i64) -> Error
```

Defined at [`scheduler.odin:560`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L560).

### `shared`

```odin
shared :: proc(f: Future($T)) -> (s: Shared_Future(T))
```

Defined at [`shared.odin:32`](https://github.com/hectormiguel1/weave/blob/main/shared.odin#L32).

### `shared_await`

```odin
shared_await :: proc(f: Shared_Future($T), deadline_ns: i64 = 0) -> (out: T, err: Error)
```

Defined at [`shared.odin:112`](https://github.com/hectormiguel1/weave/blob/main/shared.odin#L112).

### `shared_release`

```odin
shared_release :: proc(f: Shared_Future($T))
```

Defined at [`shared.odin:94`](https://github.com/hectormiguel1/weave/blob/main/shared.odin#L94).

### `shared_retain`

```odin
shared_retain :: proc(f: Shared_Future($T)) -> Shared_Future(T)
```

Defined at [`shared.odin:89`](https://github.com/hectormiguel1/weave/blob/main/shared.odin#L89).

### `sink`

```odin
sink :: proc(stream: ^Stream($T)) -> Sink(T)
```

Defined at [`stream.odin:30`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L30).

### `sleep`

```odin
sleep :: proc(duration: Duration) -> Error
```

Defined at [`scheduler.odin:1340`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L1340).

### `source`

```odin
source :: proc(stream: ^Stream($T)) -> Source(T)
```

Defined at [`stream.odin:34`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L34).

### `spawn0_status`

```odin
spawn0_status :: proc(fn: proc() -> Error) -> Error
```

Defined at [`future.odin:384`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L384).

### `spawn0_void`

```odin
spawn0_void :: proc(fn: proc()) -> Error
```

Defined at [`future.odin:383`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L383).

### `spawn1_status`

```odin
spawn1_status :: proc(fn: proc(_: A) -> Error, arg: A) -> Error
```

Defined at [`future.odin:386`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L386).

### `spawn1_void`

```odin
spawn1_void :: proc(fn: proc(_: A), arg: A) -> Error
```

Defined at [`future.odin:385`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L385).

### `spawn_submit`

```odin
spawn_submit :: proc(frame: ^F, entry: Task_Entry) -> Error
```

Defined at [`future.odin:388`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L388).

### `stack_current_high_water`

```odin
stack_current_high_water :: proc "contextless"() -> (bytes: int, ok: bool)
```

High-water usage of the running task's stack, as stack_resident_high_water
measures it. ok is false outside a task.

Defined at [`stack_usage_linux_amd64.odin:99`](https://github.com/hectormiguel1/weave/blob/main/stack_usage_linux_amd64.odin#L99).

### `stack_headroom`

```odin
stack_headroom :: proc "contextless"() -> (int, bool)
```

Bytes still available below the current frame in the running task's stack.
Returns (0, false) when stack_usage_current fails.

Defined at [`stack_usage_linux_amd64.odin:46`](https://github.com/hectormiguel1/weave/blob/main/stack_usage_linux_amd64.odin#L46).

### `stack_resident_high_water`

```odin
stack_resident_high_water :: proc "contextless"(stack: []u8) -> (bytes: int, ok: bool)
```

Bytes from the top of the stack down to the lowest page that is resident in
RAM. For demand-paged anonymous memory that is the deepest page touched since
the stack was mapped or since its pages were last discarded. Pages that were
touched and later discarded with MADV_DONTNEED are not resident and do not
count. The result is page-granular and can be below the true deepest frame
when a frame skipped its lowest page.

Cost: the scan runs upward from the base in 2 MiB mincore calls and stops at
the first resident page, so it makes about (size - high water) / 2 MiB calls.
Use it for diagnostics, not on hot paths. ok is false for an empty slice or
when mincore fails.

Defined at [`stack_usage_linux_amd64.odin:67`](https://github.com/hectormiguel1/weave/blob/main/stack_usage_linux_amd64.odin#L67).

### `stack_usage_current`

```odin
stack_usage_current :: proc "contextless"() -> (usage: Stack_Usage, ok: bool)
```

Usage of the stack of the task running on this thread. ok is false when the
caller is not inside a task, when the task has no stack, or when the current
stack pointer lies outside that stack (for example on a native thread stack).

Defined at [`stack_usage_linux_amd64.odin:24`](https://github.com/hectormiguel1/weave/blob/main/stack_usage_linux_amd64.odin#L24).

### `stat_path`

```odin
stat_path :: proc(path: string, fs: FS = {}, deadline_ns: i64 = 0) -> (FS_Info, Error)
```

Defined at [`fs_ops.odin:41`](https://github.com/hectormiguel1/weave/blob/main/fs_ops.odin#L41).

### `status`

```odin
status :: proc(f: Future($T)) -> Future_Status
```

Defined at [`future.odin:333`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L333).

### `stream_destroy`

```odin
stream_destroy :: proc(s: ^Stream($T)) -> Error
```

Destruction requires a closed, drained stream with no attached listener.
Destruction must not race with any other Stream operation.

Defined at [`stream.odin:95`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L95).

### `stream_make`

```odin
stream_make :: proc(T: T, capacity: int) -> (stream: Stream(T), err: Error)
```

Defined at [`stream.odin:25`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L25).

### `task_info_locked`

```odin
task_info_locked :: proc(rt: ^Runtime, slot: u32, t: ^Task_Record) -> Task_Info
```

Caller holds rt.mutex. Copies plain fields only.

Defined at [`diagnostics.odin:54`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L54).

### `task_join_until`

```odin
task_join_until :: proc(tok: Task_Token, deadline_ns: i64) -> (completed: bool, err: Error)
```

Defined at [`scheduler.odin:1378`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L1378).

### `task_status_of`

```odin
task_status_of :: proc(state: Task_Status) -> Task_Status
```

Defined at [`diagnostics.odin:43`](https://github.com/hectormiguel1/weave/blob/main/diagnostics.odin#L43).

### `tcp_stream`

```odin
tcp_stream :: proc(s: ^TCP_Socket) -> Stream
```

Returns a `core:io.Stream` over a TCP socket. Read calls recv, Write calls send_all (so it
writes the whole buffer or fails), and Close closes the socket.

Ownership: the stream borrows `s`. `s` must stay at the same address, and the stream must not
outlive the runtime that created the socket. The stream does not own the socket: `io.close`
closes it, the same as `close(s^)`. `io.destroy` does nothing.

Mapping: weave errors with no io.Error equivalent (for example .Busy, .Cancelled, .Deadline)
become io.Error.Unknown. Call the socket API directly when the exact cause matters. Flush is a
no-op because sockets are unbuffered. The stream has no deadline, so use recv/send_all directly
with a deadline_ns for bounded waits.

Defined at [`net_stream.odin:18`](https://github.com/hectormiguel1/weave/blob/main/net_stream.odin#L18).

### `trace_locked`

```odin
trace_locked :: proc(rt: ^Runtime, slot: u32, kind: Trace_Kind)
```

Caller holds rt.mutex.

Defined at [`diagnostics_trace.odin:34`](https://github.com/hectormiguel1/weave/blob/main/diagnostics_trace.odin#L34).

### `truncate_file`

```odin
truncate_file :: proc(path: string, size: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Error
```

Defined at [`fs_paths.odin:112`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L112).

### `try_await`

```odin
try_await :: proc(f: Future($T)) -> (value: T, err: Error, completed: bool)
```

try_await consumes and returns a completed child result. If the child is
still running, it returns T{}, .None, false without parking the caller.

Defined at [`future.odin:282`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L282).

### `try_emit`

```odin
try_emit :: proc(s: Sink($T), value: T) -> Error
```

Defined at [`stream.odin:45`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L45).

### `try_receive`

```odin
try_receive :: proc(s: Source($T)) -> (T, Error)
```

Defined at [`stream.odin:57`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L57).

### `try_receive_many`

```odin
try_receive_many :: proc(s: Source($T), dst: []T) -> (int, Error)
```

Defined at [`stream.odin:73`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L73).

### `udp_socket`

```odin
udp_socket :: proc(endpoint: Endpoint) -> (UDP_Socket, Error)
```

Defined at [`net_transfer.odin:92`](https://github.com/hectormiguel1/weave/blob/main/net_transfer.odin#L92).

### `uring_enter_kernel`

```odin
uring_enter_kernel :: proc(fd: Fd, to_submit: u32) -> (accepted: u32, err: Errno)
```

Defined at [`uring.odin:62`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L62).

### `uring_errno`

```odin
uring_errno :: proc(err: Errno) -> Error
```

Defined at [`uring.odin:70`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L70).

### `uring_read_blocking`

```odin
uring_read_blocking :: proc(arg: struct {fd: Fd, buffer: []u8, offset: i64}) -> uring_result
```

Defined at [`uring.odin:75`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L75).

### `uring_write_blocking`

```odin
uring_write_blocking :: proc(arg: struct {fd: Fd, buffer: []u8, offset: i64}) -> uring_result
```

Defined at [`uring.odin:79`](https://github.com/hectormiguel1/weave/blob/main/uring.odin#L79).

### `wait_group_add`

```odin
wait_group_add :: proc(wg: ^Wait_Group, delta: int) -> Error
```

Adds delta to the count. Reaching zero wakes every waiter. Going below zero is
Invalid and leaves the count unchanged.

Defined at [`sync.odin:83`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L83).

### `wait_group_destroy`

```odin
wait_group_destroy :: proc(wg: ^Wait_Group) -> Error
```

Checks that all waiters have been released. Busy while a count is outstanding or a task still waits.

Defined at [`sync.odin:69`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L69).

### `wait_group_done`

```odin
wait_group_done :: proc(wg: ^Wait_Group) -> Error
```

Marks one unit complete. Returns .Invalid if the count is already zero.

Defined at [`sync.odin:151`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L151).

### `wait_group_init`

```odin
wait_group_init :: proc(wg: ^Wait_Group) -> Error
```

Defined at [`sync.odin:63`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L63).

### `wait_group_lock`

```odin
wait_group_lock :: proc(wg: ^Wait_Group)
```

Defined at [`sync.odin:60`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L60).

### `wait_group_unlock`

```odin
wait_group_unlock :: proc(wg: ^Wait_Group)
```

Defined at [`sync.odin:61`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L61).

### `wait_group_wait`

```odin
wait_group_wait :: proc(wg: ^Wait_Group) -> Error
```

Blocks the calling task until the count is zero. Returns .Cancelled if the task
is cancelled while it waits. Returns immediately when the count is already zero.

Defined at [`sync.odin:105`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L105).

### `wait_group_wait_deadline`

```odin
wait_group_wait_deadline :: proc(wg: ^Wait_Group, deadline_ns: i64) -> Error
```

Like wait_group_wait, but gives up at the absolute monotonic deadline_ns (zero
waits without a timeout). On .Deadline the task is no longer in the waiter list.
A count that reaches zero at the same time still returns .None.

Defined at [`sync.odin:110`](https://github.com/hectormiguel1/weave/blob/main/sync.odin#L110).

### `wait_set_deadline`

```odin
wait_set_deadline :: proc(w: Wait_Token, absolute_ns: i64) -> Error
```

Defined at [`scheduler.odin:536`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L536).

### `wait_shutdown_until`

```odin
wait_shutdown_until :: proc(runtime_id: u64, deadline_ns: i64) -> Error
```

wait_shutdown_until waits for the runtime to leave the registry. `deadline_ns`
is an absolute deadline from deadline_after/deadline_now_ns; zero is invalid.
This host-only function refuses calls from any Weave task or worker, and never
holds a runtime pointer between registry checks. On timeout the runtime may still
be running; inspect it with runtime_snapshot. It never kills workers or frees stacks.

Defined at [`shutdown.odin:29`](https://github.com/hectormiguel1/weave/blob/main/shutdown.odin#L29).

### `walk`

```odin
walk :: proc(path: string, options: Walk_Options = {}, fs: FS = {}) -> ^Walker
```

Caller owns the iterator. Entry strings are borrowed until next/close.

Defined at [`walk.odin:26`](https://github.com/hectormiguel1/weave/blob/main/walk.odin#L26).

### `walk_close`

```odin
walk_close :: proc(it: ^Walker)
```

Defined at [`walk.odin:55`](https://github.com/hectormiguel1/weave/blob/main/walk.odin#L55).

### `walk_next`

```odin
walk_next :: proc(it: ^Walker, out: ^Walk_Entry) -> bool
```

Defined at [`walk.odin:63`](https://github.com/hectormiguel1/weave/blob/main/walk.odin#L63).

### `write_at`

```odin
write_at :: proc(f: ^File, p: []u8, offset: i64) -> Transfer
```

Writes all of `p` starting at absolute `offset`, unless an error interrupts the write. The file
cursor is not used or changed. `n` reports the bytes written before any error.

Defined at [`files.odin:119`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L119).

### `write_at_until`

```odin
write_at_until :: proc(f: ^File, p: []u8, offset: i64, deadline_ns: i64) -> Transfer
```

write_at_until is write_at with an absolute deadline. Progress and .Deadline behave as in read_at_until.

Defined at [`files.odin:124`](https://github.com/hectormiguel1/weave/blob/main/files.odin#L124).

### `write_file`

```odin
write_file :: proc(path: string, src: []u8, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer
```

Defined at [`fs_paths.odin:88`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L88).

### `write_file_at`

```odin
write_file_at :: proc(path: string, src: []u8, offset: i64, fs: FS = {}, deadline_ns: i64 = 0) -> Transfer
```

Defined at [`fs_paths.odin:96`](https://github.com/hectormiguel1/weave/blob/main/fs_paths.odin#L96).

### `write_ranges_at`

```odin
write_ranges_at :: proc(f: ^File, ranges: []File_Range, results: []Transfer, deadline_ns: i64 = 0) -> (int, Error)
```

Writes follow input order, including overlapping ranges. No rollback on error.

Defined at [`file_ranges.odin:26`](https://github.com/hectormiguel1/weave/blob/main/file_ranges.odin#L26).

### `yield`

```odin
yield :: proc()
```

Defined at [`scheduler.odin:1312`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L1312).

## Procedure groups

### `async`

```odin
async :: proc{async0_value, async0_error, async0_void, async1_value, async1_error, async1_void}
```

Defined at [`future.odin:189`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L189).

### `async_scope`

```odin
async_scope :: proc{async_scope0_opts, async_scope0_policy, async_scope1_opts, async_scope1_policy}
```

Defined at [`scope.odin:40`](https://github.com/hectormiguel1/weave/blob/main/scope.odin#L40).

### `close`

```odin
close :: proc{_net_close_tcp, _net_close_udp}
```

Defined at [`net_common.odin:186`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L186).

### `listen`

```odin
listen :: proc{listen_task, listen_task_error, listen_task_plain, listen_task_plain_error, listen_host, listen_host_plain}
```

Without a dispatcher, listen starts one cooperative task and returns its
future. With a dispatcher, it registers one batched host-thread callback.

Defined at [`stream.odin:109`](https://github.com/hectormiguel1/weave/blob/main/stream.odin#L109).

### `local_endpoint`

```odin
local_endpoint :: proc{_net_local_tcp, _net_local_udp}
```

Defined at [`net_common.odin:190`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L190).

### `scope`

```odin
scope :: proc{scope0_opts, scope0_policy, scope1_opts, scope1_policy}
```

Defined at [`scope.odin:38`](https://github.com/hectormiguel1/weave/blob/main/scope.odin#L38).

### `scope_report`

```odin
scope_report :: proc{scope0_report_opts, scope0_report_policy, scope1_report_opts, scope1_report_policy}
```

Defined at [`scope.odin:39`](https://github.com/hectormiguel1/weave/blob/main/scope.odin#L39).

### `spawn`

```odin
spawn :: proc{spawn0_void, spawn0_status, spawn1_void, spawn1_status}
```

spawn takes a result-free child. Its token is not returned, so the scheduler
reaps it: detached children release their frame through scope reap, and an
error from a `proc() -> Error` body is kept as the detached task result for
that reap to report.

Defined at [`future.odin:372`](https://github.com/hectormiguel1/weave/blob/main/future.odin#L372).

### `then`

```odin
then :: proc{then_plain, then_captured}
```

The input of a transform is borrowed until the callback returns.
A Blob returned from the callback must own its own lease.

Defined at [`shared.odin:204`](https://github.com/hectormiguel1/weave/blob/main/shared.odin#L204).

### `then_on`

```odin
then_on :: proc{then_on_plain, then_on_captured}
```

Runs in f's owning Weave task and queues its result for the Dispatcher's
attached OS thread. Call from a background task. A latency-sensitive host UI
callback should not wait for f.

then_on checks admission before consuming f. If admission fails, f remains
available to await. After admission, then_on consumes f. If publishing the
result fails, the result is dropped and callback does not run. Pointers in
capture must remain valid through callback delivery or discard.

Defined at [`dispatcher.odin:364`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L364).

### `then_on_owned`

```odin
then_on_owned :: proc{then_on_owned_plain, then_on_owned_captured}
```

then_on_owned transfers the result and, for the captured form, capture to
exactly one callback after await consumes f. Admission errors leave f and
capture caller-owned. Delivery and discard callbacks run without the queue
mutex, on the attached thread and closing thread respectively. Callback data
must remain valid until its selected callback returns.

Defined at [`dispatcher.odin:381`](https://github.com/hectormiguel1/weave/blob/main/dispatcher.odin#L381).

## Variables

### `net_mu`

```odin
net_mu: Mutex
```

Defined at [`net_common.odin:24`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L24).

### `net_registry_epoch`

```odin
net_registry_epoch: u64
```

bumped atomically on net_shutdown to invalidate worker TLS caches

Defined at [`net_common.odin:26`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L26).

### `net_runtimes`

```odin
net_runtimes: map[u64]^Net_Runtime
```

Defined at [`net_common.odin:25`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L25).

### `pools`

```odin
pools: [32]^Pools_Runtime
```

Defined at [`pools.odin:80`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L80).

### `pools_count`

```odin
pools_count: int
```

Defined at [`pools.odin:81`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L81).

### `pools_lock`

```odin
pools_lock: Mutex
```

Defined at [`pools.odin:79`](https://github.com/hectormiguel1/weave/blob/main/pools.odin#L79).

### `tls_blocking_region`

```odin
tls_blocking_region: bool
```

Defined at [`blocking_region.odin:11`](https://github.com/hectormiguel1/weave/blob/main/blocking_region.odin#L11).

### `tls_blocking_runtime`

```odin
tls_blocking_runtime: ^Runtime
```

Defined at [`blocking_region.odin:12`](https://github.com/hectormiguel1/weave/blob/main/blocking_region.odin#L12).

### `tls_blocking_task`

```odin
tls_blocking_task: Task_Token
```

Defined at [`blocking_region.odin:13`](https://github.com/hectormiguel1/weave/blob/main/blocking_region.odin#L13).

### `tls_generation`

```odin
tls_generation: u32
```

Defined at [`scheduler.odin:137`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L137).

### `tls_net_epoch`

```odin
tls_net_epoch: u64
```

Defined at [`net_common.odin:29`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L29).

### `tls_net_id`

```odin
tls_net_id: u64
```

Defined at [`net_common.odin:28`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L28).

### `tls_net_rt`

```odin
tls_net_rt: ^Net_Runtime
```

Defined at [`net_common.odin:30`](https://github.com/hectormiguel1/weave/blob/main/net_common.odin#L30).

### `tls_runtime`

```odin
tls_runtime: ^Runtime
```

Defined at [`scheduler.odin:134`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L134).

### `tls_task`

```odin
tls_task: u32
```

Defined at [`scheduler.odin:136`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L136).

### `tls_worker`

```odin
tls_worker: int
```

Defined at [`scheduler.odin:135`](https://github.com/hectormiguel1/weave/blob/main/scheduler.odin#L135).

