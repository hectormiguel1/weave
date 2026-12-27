package main

import "core:fmt"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

import cf "../../containerfs"
import w "../.."
import asset "../../../ff13-studio/sdk/asset"
import vfs "../../../ff13-studio/sdk/vfs"

WINDOW :: 32
Signal :: struct { waiting: bool, sema: sync.Sema }

signal :: proc(user: rawptr) {
	s := (^Signal)(user)
	if sync.atomic_exchange(&s.waiting, false) { sync.sema_post(&s.sema) }
}

run_loop :: proc(p: rawptr) {
	err := w.run_with_data(proc(r: ^cf.View_Ring) -> w.Error {
		_, e := cf.view_ring_run(r)
		return e
	}, (^cf.View_Ring)(p), w.Options{workers = 1})
	assert(err == .None)
}

queued_pass :: proc(offsets: []int, s: ^Signal, r: ^cf.View_Ring, loader: ^vfs.Vfs, blob: ^asset.Blob) -> (u64, i64) {
	sum: u64
	start := time.tick_now()
	for base := 0; base < len(offsets); base += WINDOW {
		for off in offsets[base:base+WINDOW] {
			if loader != nil {
				_, err := vfs.submit(loader, vfs.Slice{blob = blob, path = "file", offset = off, size = RANGE})
				assert(err == .None)
			} else {
				_, err := cf.view_ring_submit(r, "file", i64(off), RANGE)
				assert(err == .None)
			}
		}
		for _ in 0..<WINDOW {
			// Poll first. Arm and poll again before sleeping to cover a
			// completion racing the first empty observation.
			for {
				if loader != nil {
					if item, ready := vfs.poll(loader); ready {
						assert(item.reason == "" && item.asset != nil)
						data := item.asset.data
						sum += u64(data[0]) + u64(data[RANGE-1])
						asset.destroy(item.asset)
						break
					}
				} else {
					item, err := cf.view_ring_poll(r)
					if err == .None {
						assert(item.err == .None)
						data := item.view.bytes
						sum += u64(data[0]) + u64(data[RANGE-1])
						cf.release_view(&item.view)
						break
					}
					assert(err == .Busy)
				}
				if sync.atomic_exchange(&s.waiting, true) {
					assert(sync.sema_wait_with_timeout(&s.sema, 5*time.Second))
				}
			}
			sync.atomic_store(&s.waiting, false)
		}
	}
	return sum, i64(time.tick_diff(start, time.tick_now()))
}

queued :: proc(offsets: []int, expected: u64, c: ^cf.Container, blob: ^asset.Blob) {
	assert(len(offsets)%WINDOW == 0)
	signals: [2]Signal
	loader, reason := vfs.init({workers = 1, slots = WINDOW, reserve = -1, wake = signal, user = &signals[0]})
	assert(loader != nil && reason == "")
	defer vfs.destroy(loader)
	r: cf.View_Ring
	assert(cf.view_ring_init(&r, c, WINDOW, signal, &signals[1]) == .None)
	defer cf.view_ring_destroy(&r)
	th := thread.create_and_start_with_data(&r, run_loop)
	defer {
		cf.view_ring_close(&r)
		thread.join(th)
		thread.destroy(th)
	}
	times: [2][REPS]i64
	for pass in 0..=REPS {
		for i in 0..<2 {
			k := (pass+i)%2
			sum, ns := queued_pass(offsets, &signals[k], &r, loader if k == 0 else nil, blob)
			assert(sum == expected)
			if pass > 0 { times[k][pass-1] = ns }
		}
	}
	for &samples, k in times {
		slice.sort(samples[:])
		fmt.printf("%s %.2f ns/range\n", "Vfs_Slice" if k == 0 else "View_Ring", f64(samples[REPS/2])/f64(len(offsets)))
	}
}
