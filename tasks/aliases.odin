package tasks

import w ".."

// Common result and unit types.
Error :: w.Error
Unit :: w.Unit

// Futures, launch forms, transforms, and cancellation.
Future :: w.Future
Future_Status :: w.Future_Status
Captured_Future :: w.Captured_Future
capture :: w.capture
then :: w.then
then_on :: w.then_on
then_on_owned :: w.then_on_owned
async :: w.async
spawn :: w.spawn
await :: w.await
await_until :: w.await_until
await_until_outcome :: w.await_until_outcome
await_timeout :: w.await_timeout
try_await :: w.try_await
future_snapshot :: w.future_snapshot
status :: w.status
is_ready :: w.is_ready
is_cancelled :: w.is_cancelled
cancel :: w.cancel
cancel_and_join :: w.cancel_and_join

// Promises, shared futures, group operations, and completion queues.
Promise :: w.Promise
ready_future :: w.ready_future
deferred :: w.deferred
promise_resolve :: w.promise_resolve

Shared_Future :: w.Shared_Future
shared :: w.shared
shared_retain :: w.shared_retain
shared_release :: w.shared_release
shared_await :: w.shared_await

await_any :: w.await_any
await_all :: w.await_all
cancel_all :: w.cancel_all

Completion_Queue :: w.Completion_Queue
completion_queue :: w.completion_queue
completion_submit :: w.completion_submit
completion_pending :: w.completion_pending
completion_next :: w.completion_next
completion_try_next :: w.completion_try_next
completion_destroy :: w.completion_destroy

// Structured scopes.
Scope_Policy :: w.Scope_Policy
Scope_Options :: w.Scope_Options
Scope_Report :: w.Scope_Report
scope :: w.scope
scope_report :: w.scope_report
async_scope :: w.async_scope

// Runtime lifecycle, checkpoints, deadlines, and blocking regions.
Options :: w.Options
run :: w.run
run_with_data :: w.run_with_data
sleep :: w.sleep
yield :: w.yield
check_cancel :: w.check_cancel
checkpoint :: w.checkpoint
cancel_children :: w.cancel_children
request_shutdown :: w.request_shutdown
wait_shutdown_until :: w.wait_shutdown_until
deadline_after :: w.deadline_after
set_deadline_ns :: w.set_deadline_ns
blocking_region_active :: w.blocking_region_active
enter_blocking :: w.enter_blocking
leave_blocking :: w.leave_blocking

// Cooperative synchronization primitives.
Semaphore :: w.Semaphore
semaphore_init :: w.semaphore_init
semaphore_acquire :: w.semaphore_acquire
semaphore_acquire_deadline :: w.semaphore_acquire_deadline
semaphore_try_acquire :: w.semaphore_try_acquire
semaphore_release :: w.semaphore_release

Fiber_Mutex :: w.Fiber_Mutex
fiber_mutex_init :: w.fiber_mutex_init
fiber_mutex_lock :: w.fiber_mutex_lock
fiber_mutex_lock_deadline :: w.fiber_mutex_lock_deadline
fiber_mutex_try_lock :: w.fiber_mutex_try_lock
fiber_mutex_unlock :: w.fiber_mutex_unlock

Wait_Group :: w.Wait_Group
wait_group_init :: w.wait_group_init
wait_group_destroy :: w.wait_group_destroy
wait_group_add :: w.wait_group_add
wait_group_wait :: w.wait_group_wait
wait_group_wait_deadline :: w.wait_group_wait_deadline
wait_group_done :: w.wait_group_done

// Worker pools and parallel loops.
POOL_WORKERS_DEFAULT :: w.POOL_WORKERS_DEFAULT
POOL_QUEUE_CAPACITY_DEFAULT :: w.POOL_QUEUE_CAPACITY_DEFAULT
POOL_NATIVE_RING_SUPPORTED :: w.POOL_NATIVE_RING_SUPPORTED
Pool_Kind :: w.Pool_Kind
Pool :: w.Pool
pool_init :: w.pool_init
pool_shutdown :: w.pool_shutdown
pools_init :: w.pools_init
pools_init_with_limits :: w.pools_init_with_limits
pools_shutdown :: w.pools_shutdown
blocking :: w.blocking
blocking_until :: w.blocking_until
blocking_until_outcome :: w.blocking_until_outcome
cpu :: w.cpu
cpu_until :: w.cpu_until
cpu_until_outcome :: w.cpu_until_outcome
Parallel_Options :: w.Parallel_Options
parallel_for :: w.parallel_for

// Runtime diagnostics and trace records.
Task_Status :: w.Task_Status
Task_Ref :: w.Task_Ref
Task_Info :: w.Task_Info
Runtime_Info :: w.Runtime_Info
Runtime_Status :: w.Runtime_Status
Ring_Fallback :: w.Ring_Fallback
Wait_Reason :: w.Wait_Reason
task_status_of :: w.task_status_of
runtime_snapshot :: w.runtime_snapshot
runtime_status :: w.runtime_status
runtime_current_id :: w.runtime_current_id
TRACE_CAPACITY :: w.TRACE_CAPACITY
Trace_Kind :: w.Trace_Kind
Trace_Record :: w.Trace_Record
runtime_trace_copy :: w.runtime_trace_copy
