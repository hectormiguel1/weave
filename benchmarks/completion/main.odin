package main

import w "../.."
import "core:fmt"
import "core:os"
import "core:time"

id :: proc(i: int) -> int { return i }

app :: proc() -> w.Error {
	pending := len(os.args) == 2
	for n in ([4]int{16, 64, 256, 1024}) {
		fs := make([]w.Future(int), n)
		defer delete(fs)
		vs := make([]int, n)
		defer delete(vs)
		errs := make([]w.Error, n)
		defer delete(errs)
		for r in 0 ..< 10 {
			for pass in 0 ..< 3 {
				mode := (pass + r) % 3
				for i in 0 ..< n {fs[i] = w.async(id, i)}
				// A single worker keeps every child pending until this task yields.
				if !pending {
					for !w.is_ready(fs[n - 1]) { w.yield() }
				}
				for f in fs {
					if w.is_ready(f) == pending { return .Invalid }
				}
				start := time.tick_now()
				sum := 0
				if mode == 0 {
					w.await_all(fs, vs, errs) or_return
					for v, i in vs {
						if errs[i] != .None || v != i { return .Invalid }
						sum += v
					}
				} else if mode == 2 {
					q := w.completion_queue(int, n)
					if q.err != .None {return q.err}
					for f in fs {q->submit(f) or_return}
					for _ in 0 ..< n {
						j, v, e := q->next()
						if e != .None || j < 0 || j >= n || v != j {return .Invalid}
						sum += v
					}
					q->destroy()
				} else {
					for k := n; k > 0; k -= 1 {
						j, v, e := w.await_any(fs[:k])
						if e != .None || j < 0 || j >= k {return .Invalid}
						sum += v
						fs[j] = fs[k - 1]
					}
				}
				d := time.tick_since(start)
				if sum != n * (n - 1) / 2 {return .Invalid}
				if r > 0 {fmt.println(n, mode, i64(d))}
			}
		}
	}
	return .None
}

main :: proc() {
	if len(os.args)>2 || (len(os.args)==2 && os.args[1]!="pending") {
		fmt.eprintln("Usage: completion [pending]")
		os.exit(2)
	}
	if e := w.run(app, w.Options{workers = 1, max_tasks = 1100}); e != .None {
		fmt.eprintln(e)
		os.exit(1)
	}
}
