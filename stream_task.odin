package weave

@(require)
import "core:log"

// A listener task owns only its copied arguments. The source remains borrowed
// from the caller, and the stream is never closed by the listener.
@(private)
Listen_Task_Args :: struct($T: typeid, $C: typeid, $F: typeid) {
	src:      Source(T),
	capture:  C,
	callback: F,
}

@(private)
listen_task_run :: proc(a: Listen_Task_Args($T, $C, $F)) -> (int, Error) {
	count := 0
	for {
		value, err := receive(a.src)
		if err == .Closed { return count, .None }
		if err != .None {
			log.debugf("weave/stream: listener task stopped after %d item(s) (%v)", count, err)
			return count, err
		}

		when F == (proc(C, T)) {
			a.callback(a.capture, value)
		} else when F == (proc(T)) {
			a.callback(value)
		} else when F == (proc(T) -> Error) {
			err = a.callback(value)
		} else {
			err = a.callback(a.capture, value)
		}
		if err != .None {
			log.debugf("weave/stream: listener callback failed after %d item(s) (%v)", count, err)
			return count, err
		}
		count += 1
		if count % 32 == 0 {
			yield()
			if stop := check_cancel(); stop != .None { return count, stop }
		}
	}
}

@(private)
start_listener :: proc(src: Source($T), capture: $C, callback: $F) -> Future(int) {
	if src.stream == nil || callback == nil { return future_launch_failed(int, .Invalid) }
	Args :: Listen_Task_Args(T, C, F)
	run: proc(Args) -> (int, Error) = listen_task_run
	return async(run, Args{src, capture, callback})
}

@(private) listen_task :: proc(src: Source($T), capture: $C, callback: proc(C, T)) -> Future(int) {
	return start_listener(src, capture, callback)
}

@(private) listen_task_error :: proc(src: Source($T), capture: $C, callback: proc(C, T) -> Error) -> Future(int) {
	return start_listener(src, capture, callback)
}

@(private) listen_task_plain :: proc(src: Source($T), callback: proc(T)) -> Future(int) {
	return start_listener(src, Unit{}, callback)
}

@(private) listen_task_plain_error :: proc(src: Source($T), callback: proc(T) -> Error) -> Future(int) {
	return start_listener(src, Unit{}, callback)
}
