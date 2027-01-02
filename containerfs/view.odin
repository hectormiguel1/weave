package containerfs

import "core:log"
import "core:sync"
import w ".."

// A View owns one lease. Its bytes are read-only and remain valid until
// release_view. Transfer ownership by convention. Never release a copy.
View :: struct { bytes: []byte, owner: ^Container, slot: ^Decode_Slot, blob: ^Edit_Blob }

@(private) View_Request :: struct { c: ^Container, path: string, offset, size: i64 }

// try_view borrows mapped or already decoded bytes without waiting.
// An edited mount also uses a try-lock for the directory index. A cold compressed entry returns .Busy. A size
// of -1 selects the rest of the member. Explicit ranges must fit exactly.
try_view :: proc(c: ^Container, path: string, offset: i64 = 0, size: i64 = -1) -> (View, w.Error) {
	return borrow({c, path, offset, size}, false)
}

@(private) borrow :: proc(req: View_Request, allow_decode: bool) -> (view: View, err: w.Error) {
	if req.offset < 0 || req.size < -1 { return {}, .Invalid }
	_, r, blob := select_entry(req, allow_decode) or_return
	return borrow_selected(req, r, blob, allow_decode)
}

// Pins the container and takes a reference to the version of the entry. The caller owns both.
@(private) select_entry :: proc{select_mounted, select_in_catalog}

@(private) select_mounted :: proc(req: View_Request, wait: bool) -> (c: ^Container, r: ^Record, blob: ^Edit_Blob, err: w.Error) {
	c = req.c
	if c == nil { return nil, nil, nil, .Invalid }
	pin(c) or_return
	r, blob, err = member(c, req.path, wait)
	if err != .None { unpin(c) }
	return
}

// Takes ownership of both the mount pin and the selected version reference.
// No directory lookup is needed after the catalog reservation is dropped.
@(private)
borrow_selected :: proc(
	req: View_Request, r: ^Record, blob: ^Edit_Blob, allow_decode: bool,
) -> (view: View, err: w.Error) {
	c := req.c
	keep := false
	defer if !keep {
		drop_blob(blob)
		unpin(c)
	}
	length := node_info({record = r, blob = blob}).size
	if req.offset > length || req.size > length-req.offset { return {}, .Invalid }
	end := length
	if req.size >= 0 { end = req.offset + req.size }
	bytes: []byte
	if blob != nil {
		keep = true
		return View{bytes = blob.bytes[req.offset:end], owner = c, blob = blob}, .None
	}
	if r.slot != nil && !allow_decode {
		if !try_borrow(r.slot) { return {}, .Busy }
		bytes = r.slot.data[:]
	} else {
		bytes = entry_bytes(c, r) or_return
	}
	keep = true
	return View{bytes[req.offset:end], c, r.slot, nil}, .None
}

@(private) View_Result :: struct { view: View, err: w.Error }

@(private) lookup_view :: proc{borrow, catalog_borrow}

// Both sources first try a warm lookup. A cancelled cold lookup still owns
// any lease the worker acquired before the cancellation reached its caller.
@(private) request_view :: proc(req: $Q) -> (View, w.Error) {
	v, err := lookup_view(req, false)
	if err != .Busy { return v, err }
	res, wait_err := w.blocking(proc(q: Q) -> View_Result {
		v, e := lookup_view(q, true)
		return {v, e}
	}, req)
	if wait_err != .None {
		log.debugf("containerfs: view request %q failed after wait (%v); releasing view", req.path, wait_err)
		release_view(&res.view)
		return {}, wait_err
	}
	if res.err != .None {
		log.debugf("containerfs: view request %q failed (%v)", req.path, res.err)
	}
	return res.view, res.err
}

// view is the task API. Cold decodes and contended edits use a pool job.
// If cancellation wins during a decode, release the worker's lease here.
view :: proc(c: ^Container, path: string, offset: i64 = 0, size: i64 = -1) -> (View, w.Error) {
	return request_view(View_Request{c, path, offset, size})
}

// A subview has its own lease and may outlive the original View.
subview :: proc(parent: ^View, offset, size: int) -> (view: View, err: w.Error) {
	if parent == nil || parent.owner == nil || offset < 0 || size < 0 || offset > len(parent.bytes)-size {
		return {}, .Invalid
	}
	pin(parent.owner) or_return
	if parent.slot != nil && !try_borrow(parent.slot) {
		unpin(parent.owner)
		return {}, .Closed
	}
	if parent.blob != nil { sync.atomic_add(&parent.blob.refs, 1) }
	return View{parent.bytes[offset:offset+size], parent.owner, parent.slot, parent.blob}, .None
}

release_view :: proc(v: ^View) {
	if v == nil || v.owner == nil { return }
	release_bytes(v.slot)
	drop_blob(v.blob)
	unpin(v.owner)
	v^ = {}
}
