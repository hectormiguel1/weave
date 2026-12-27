package weave

import "base:runtime"

CACHE_FRAMES :: #config(WEAVE_FRAME_CACHE, false)

// Only idle blocks live in thread-local storage. Outstanding results can be
// released by any thread, including one that outlives the original runtime.
@(private) Frame_Block :: struct #align (16) { storage: [128]byte }
@(private) Frame_Cache :: struct { active: bool, count: int, blocks: [64]^Frame_Block }
@(thread_local, private)
frame_cache: Frame_Cache

@(private) frame_cache_flush :: proc() {
	for b in frame_cache.blocks[:frame_cache.count] {free(b, runtime.heap_allocator())}
	frame_cache = {}
}

@(private) recycle_small_frame :: proc(data: rawptr) {
	if frame_cache.active && frame_cache.count < len(frame_cache.blocks) {
		frame_cache.blocks[frame_cache.count] = (^Frame_Block)(data)
		frame_cache.count += 1
	} else {frame_free(data)}
}

@(private) task_frame :: proc($F: typeid) -> (^F, bool) {
	when CACHE_FRAMES && size_of(F) <=
		size_of(Frame_Block) && align_of(F) <= align_of(Frame_Block) {
		if frame_cache.count > 0 {
			frame_cache.count -= 1
			f := (^F)(rawptr(frame_cache.blocks[frame_cache.count]))
			f^ = {}
			return f, true
		}
		block, e := new(Frame_Block, runtime.heap_allocator())
		return (^F)(rawptr(block)), e == nil
	} else {
		return alloc_frame(F)
	}
}

@(private) task_frame_cleanup :: proc($F: typeid) -> Task_Cleanup {
	when CACHE_FRAMES && size_of(F) <=
		size_of(Frame_Block) && align_of(F) <= align_of(Frame_Block) {
		return recycle_small_frame
	} else {return frame_free}
}
