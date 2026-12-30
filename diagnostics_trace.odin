package weave

import "core:sync"

// Bounded per-runtime trace. The ring is a fixed array inside Runtime, so recording
// never allocates. Old records are overwritten; Trace_State.next keeps the total.
// Options.trace sets rt.trace_enabled. When it is false, trace_locked returns at once.
//
// Hook points (the scheduler calls trace_locked under rt.mutex):
//   Submit    task_submit, after the slot is claimed
//   Dispatch  worker_main, when a queued task starts or resumes on its fiber
//   Park      wait_park, when a task parks
//   Wake      wait_wake or a timer completion, when a parked task is queued again
//   Complete  scheduler_publish_terminal, when a task reaches Complete or Free

TRACE_CAPACITY :: 256

Trace_Kind :: enum { Submit, Dispatch, Park, Wake, Complete }

Trace_Record :: struct {
	seq:        u64,       // index among all records of the runtime, starting at 0
	at_ns:      i64,       // deadline_now_ns clock
	slot, generation: u32,
	worker:     int,       // worker index of the recording thread; -1 when not a worker
	kind:       Trace_Kind,
}

@(private) Trace_State :: struct {
	records: [TRACE_CAPACITY]Trace_Record,
	next:    u64, // records written so far; zero value is an empty trace
}

// Caller holds rt.mutex.
@(private) trace_locked :: proc(rt: ^Runtime, slot: u32, kind: Trace_Kind) {
	if !rt.trace_enabled { return }
	worker := -1
	if tls_runtime == rt { worker = tls_worker }
	generation: u32
	if int(slot) < len(rt.tasks) { generation = rt.tasks[slot].generation }
	rec := &rt.trace.records[rt.trace.next % TRACE_CAPACITY]
	rec^ = Trace_Record{
		seq = rt.trace.next, at_ns = deadline_now_ns(), kind = kind,
		slot = slot, generation = generation, worker = worker,
	}
	rt.trace.next += 1
}

// Copies the most recent records that fit in out, oldest first, and returns how many
// were copied and the total ever recorded. Records older than the ring are gone.
// Returns .Invalid when no live runtime has the given id.
runtime_trace_copy :: proc(runtime_id: u64, out: []Trace_Record) -> (written: int, total: u64, err: Error) {
	sync.guard(&scheduler_registry_mutex)
	rt := scheduler_find_locked(runtime_id)
	if rt == nil { return 0, 0, .Invalid }
	sync.guard(&rt.mutex)
	total = rt.trace.next
	kept := min(total, u64(TRACE_CAPACITY))
	written = int(min(u64(len(out)), kept))
	first := total - u64(written)
	for k in 0..<written {
		out[k] = rt.trace.records[(first + u64(k)) % TRACE_CAPACITY]
	}
	return written, total, .None
}
