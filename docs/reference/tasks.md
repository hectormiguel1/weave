# Package `tasks`

Re-exported task, future, promise, scope, and group APIs from the root package (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures).

Source: [`tasks/`](https://github.com/hectormiguel1/weave/blob/main/tasks).

| Constants | Types | Procedures | Groups | Variables | Total |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 28 | 0 | 8 | 0 | 40 |

## Constants

### `POOL_NATIVE_RING_SUPPORTED`

```odin
POOL_NATIVE_RING_SUPPORTED :: w.POOL_NATIVE_RING_SUPPORTED
```

Defined at [`tasks/aliases.odin:106`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L106).

### `POOL_QUEUE_CAPACITY_DEFAULT`

```odin
POOL_QUEUE_CAPACITY_DEFAULT :: w.POOL_QUEUE_CAPACITY_DEFAULT
```

Defined at [`tasks/aliases.odin:105`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L105).

### `POOL_WORKERS_DEFAULT`

```odin
POOL_WORKERS_DEFAULT :: w.POOL_WORKERS_DEFAULT
```

Worker pools and parallel loops.

Defined at [`tasks/aliases.odin:104`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L104).

### `TRACE_CAPACITY`

```odin
TRACE_CAPACITY :: w.TRACE_CAPACITY
```

Defined at [`tasks/aliases.odin:135`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L135).

## Types

### `Captured_Future`

```odin
Captured_Future :: w.Captured_Future
```

Defined at [`tasks/aliases.odin:12`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L12).

### `Completion_Queue`

```odin
Completion_Queue :: w.Completion_Queue
```

Defined at [`tasks/aliases.odin:47`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L47).

### `Error`

```odin
Error :: w.Error
```

Common result and unit types.

Defined at [`tasks/aliases.odin:6`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L6).

### `Fiber_Mutex`

```odin
Fiber_Mutex :: w.Fiber_Mutex
```

Defined at [`tasks/aliases.odin:88`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L88).

### `Future`

```odin
Future :: w.Future
```

Futures, launch forms, transforms, and cancellation.

Defined at [`tasks/aliases.odin:10`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L10).

### `Future_Status`

```odin
Future_Status :: w.Future_Status
```

Defined at [`tasks/aliases.odin:11`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L11).

### `Options`

```odin
Options :: w.Options
```

Runtime lifecycle, checkpoints, deadlines, and blocking regions.

Defined at [`tasks/aliases.odin:64`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L64).

### `Parallel_Options`

```odin
Parallel_Options :: w.Parallel_Options
```

Defined at [`tasks/aliases.odin:120`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L120).

### `Pool`

```odin
Pool :: w.Pool
```

Defined at [`tasks/aliases.odin:108`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L108).

### `Pool_Kind`

```odin
Pool_Kind :: w.Pool_Kind
```

Defined at [`tasks/aliases.odin:107`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L107).

### `Promise`

```odin
Promise :: w.Promise
```

Promises, shared futures, group operations, and completion queues.

Defined at [`tasks/aliases.odin:32`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L32).

### `Ring_Fallback`

```odin
Ring_Fallback :: w.Ring_Fallback
```

Defined at [`tasks/aliases.odin:129`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L129).

### `Runtime_Info`

```odin
Runtime_Info :: w.Runtime_Info
```

Defined at [`tasks/aliases.odin:127`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L127).

### `Runtime_Status`

```odin
Runtime_Status :: w.Runtime_Status
```

Defined at [`tasks/aliases.odin:128`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L128).

### `Scope_Options`

```odin
Scope_Options :: w.Scope_Options
```

Defined at [`tasks/aliases.odin:57`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L57).

### `Scope_Policy`

```odin
Scope_Policy :: w.Scope_Policy
```

Structured scopes.

Defined at [`tasks/aliases.odin:56`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L56).

### `Scope_Report`

```odin
Scope_Report :: w.Scope_Report
```

Defined at [`tasks/aliases.odin:58`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L58).

### `Semaphore`

```odin
Semaphore :: w.Semaphore
```

Cooperative synchronization primitives.

Defined at [`tasks/aliases.odin:81`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L81).

### `Shared_Future`

```odin
Shared_Future :: w.Shared_Future
```

Defined at [`tasks/aliases.odin:37`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L37).

### `Stack_Usage`

```odin
Stack_Usage :: w.Stack_Usage
```

Linux amd64 stack usage inspection.

Defined at [`tasks/stack_usage_linux_amd64.odin:6`](https://github.com/hectormiguel1/weave/blob/main/tasks/stack_usage_linux_amd64.odin#L6).

### `Task_Info`

```odin
Task_Info :: w.Task_Info
```

Defined at [`tasks/aliases.odin:126`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L126).

### `Task_Ref`

```odin
Task_Ref :: w.Task_Ref
```

Defined at [`tasks/aliases.odin:125`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L125).

### `Task_Status`

```odin
Task_Status :: w.Task_Status
```

Runtime diagnostics and trace records.

Defined at [`tasks/aliases.odin:124`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L124).

### `Trace_Kind`

```odin
Trace_Kind :: w.Trace_Kind
```

Defined at [`tasks/aliases.odin:136`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L136).

### `Trace_Record`

```odin
Trace_Record :: w.Trace_Record
```

Defined at [`tasks/aliases.odin:137`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L137).

### `Unit`

```odin
Unit :: w.Unit
```

Defined at [`tasks/aliases.odin:7`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L7).

### `Wait_Group`

```odin
Wait_Group :: w.Wait_Group
```

Defined at [`tasks/aliases.odin:95`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L95).

### `Wait_Reason`

```odin
Wait_Reason :: w.Wait_Reason
```

Defined at [`tasks/aliases.odin:130`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L130).

## Procedure groups

### `async`

```odin
async :: w.async
```

Defined at [`tasks/aliases.odin:17`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L17).

### `async_scope`

```odin
async_scope :: w.async_scope
```

Defined at [`tasks/aliases.odin:61`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L61).

### `scope`

```odin
scope :: w.scope
```

Defined at [`tasks/aliases.odin:59`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L59).

### `scope_report`

```odin
scope_report :: w.scope_report
```

Defined at [`tasks/aliases.odin:60`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L60).

### `spawn`

```odin
spawn :: w.spawn
```

Defined at [`tasks/aliases.odin:18`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L18).

### `then`

```odin
then :: w.then
```

Defined at [`tasks/aliases.odin:14`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L14).

### `then_on`

```odin
then_on :: w.then_on
```

Defined at [`tasks/aliases.odin:15`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L15).

### `then_on_owned`

```odin
then_on_owned :: w.then_on_owned
```

Defined at [`tasks/aliases.odin:16`](https://github.com/hectormiguel1/weave/blob/main/tasks/aliases.odin#L16).

