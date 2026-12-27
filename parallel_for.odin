package weave
import "core:sync"
import "core:time"

Parallel_Options :: struct {
	concurrency: int, // zero selects scheduler worker count
	policy:      Scope_Policy, // Fail_Fast or Wait_All
	timeout:     time.Duration,
	errors:      []Error, // optional per-index results for items that ran
}

@(private) Parallel_Work :: struct($T: typeid) {
	values:  []T,
	fn:      proc(_: T) -> Error,
	options: Parallel_Options,
	next:    int,
}

// Only concurrency children exist, regardless of the input length. The
// frame lives on the blocked caller until the entire worker scope joins.
parallel_for :: proc(values: []$T, fn: proc(_: T) -> Error, options: Parallel_Options = {}) -> Error {
	if fn == nil ||
	   options.concurrency < 0 ||
	   options.timeout < 0 ||
	   (options.policy != .Fail_Fast && options.policy != .Wait_All) ||
	   (len(options.errors) != 0 && len(options.errors) < len(values)) {return .Invalid}
	if tls_runtime == nil || tls_task == 0 {return .No_Scope}
	if len(values) == 0 {return .None}
	job := Parallel_Work(T){values = values, fn = fn, options = options}
	body := proc(p: ^Parallel_Work(T)) -> Error {
		worker := proc(j: ^Parallel_Work(T)) -> Error {
			first: Error
			for {
				check_cancel() or_return
				i := sync.atomic_add(&j.next, 1)
				if i >= len(j.values) {return first}
				e := j.fn(j.values[i])
				if len(j.options.errors) != 0 {j.options.errors[i] = e}
				if e != .None {
					if j.options.policy == .Fail_Fast {return e}
					if first == .None {first = e}
				}
			}
		}
		n := p.options.concurrency
		if n == 0 {n = tls_runtime.base_workers}
		for _ in 0 ..< min(n, len(p.values)) {spawn(worker, p) or_return}
		return .None
	}
	return scope(body, &job, Scope_Options{policy = options.policy, timeout = options.timeout})
}
