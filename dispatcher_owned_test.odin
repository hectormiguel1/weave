#+test
package weave

import "core:testing"

Dispatcher_Owned_Test_State :: struct {
	delivered: int,
	discarded: int,
	releases:  int,
	tag:       int,
	err:       Error,
	length:    int,
}

dispatcher_owned_test_state: ^Dispatcher_Owned_Test_State

dispatcher_owned_test_release :: proc(user: rawptr, _: []byte) {
	state := (^Dispatcher_Owned_Test_State)(user)
	state.releases += 1
}

dispatcher_owned_test_record :: proc(value: Blob, err: Error, tag: int, discarded: bool) {
	state := dispatcher_owned_test_state
	if discarded { state.discarded += 1 } else { state.delivered += 1 }
	state.tag, state.err, state.length = tag, err, len(value.bytes)
	blob_release(value)
}

dispatcher_owned_test_plain :: proc(value: Blob, err: Error) {
	dispatcher_owned_test_record(value, err, 0, false)
}

dispatcher_owned_test_plain_discard :: proc(value: Blob, err: Error) {
	dispatcher_owned_test_record(value, err, 0, true)
}

Dispatcher_Owned_Test_Capture :: struct {
	state: ^Dispatcher_Owned_Test_State,
	tag:   int,
}

dispatcher_owned_test_captured :: proc(capture: Dispatcher_Owned_Test_Capture, value: Blob, err: Error) {
	dispatcher_owned_test_state = capture.state
	dispatcher_owned_test_record(value, err, capture.tag, false)
}

dispatcher_owned_test_captured_discard :: proc(capture: Dispatcher_Owned_Test_Capture, value: Blob, err: Error) {
	dispatcher_owned_test_state = capture.state
	dispatcher_owned_test_record(value, err, capture.tag, true)
}

dispatcher_owned_test_noop :: proc(data: rawptr) { _ = data }

dispatcher_owned_test_app :: proc() -> Error {
	state: Dispatcher_Owned_Test_State
	dispatcher_owned_test_state = &state
	defer dispatcher_owned_test_state = nil

	d: Dispatcher
	if err := dispatcher_init(&d, 1); err != .None { return err }
	defer dispatcher_cleanup(&d)
	if err := dispatcher_attach(&d); err != .None { return err }

	plain_bytes: [8]byte
	copy(plain_bytes[:], "delivery")
	plain, plain_err := blob_adopt({bytes = plain_bytes[:], user = &state, release = dispatcher_owned_test_release})
	if plain_err != .None { return plain_err }
	if then_on_owned(ready_future(plain), &d, dispatcher_owned_test_plain, dispatcher_owned_test_plain_discard) != .None { return .Invalid }
	ran, pump_err := dispatcher_pump(&d, 1)
	if pump_err != .None || ran != 1 || state.delivered != 1 || state.discarded != 0 || state.length != 8 || state.releases != 1 {
		return .Invalid
	}

	// Capacity refusal leaves the future available for a later await.
	if dispatcher_post(&d, dispatcher_owned_test_noop, nil) != .None { return .Invalid }
	await_bytes: [5]byte
	await_blob, await_blob_err := blob_adopt({bytes = await_bytes[:], user = &state, release = dispatcher_owned_test_release})
	if await_blob_err != .None { return await_blob_err }
	await_future := ready_future(await_blob)
	if then_on_owned(await_future, &d, dispatcher_owned_test_plain, dispatcher_owned_test_plain_discard) != .Capacity { return .Invalid }
	got, got_err := await(await_future)
	if got_err != .None || len(got.bytes) != len(await_bytes) { blob_release(got); return .Invalid }
	blob_release(got)
	ran, pump_err = dispatcher_pump(&d, 1)
	if pump_err != .None || ran != 1 || state.releases != 2 { return .Invalid }

	// The same refusal leaves the future available for retry after capacity drains.
	if dispatcher_post(&d, dispatcher_owned_test_noop, nil) != .None { return .Invalid }
	retry_bytes: [5]byte
	retry_blob, retry_blob_err := blob_adopt({bytes = retry_bytes[:], user = &state, release = dispatcher_owned_test_release})
	if retry_blob_err != .None { return retry_blob_err }
	retry_future := ready_future(retry_blob)
	if then_on_owned(retry_future, &d, dispatcher_owned_test_plain, dispatcher_owned_test_plain_discard) != .Capacity { return .Invalid }
	ran, pump_err = dispatcher_pump(&d, 1)
	if pump_err != .None || ran != 1 { return .Invalid }
	if then_on_owned(retry_future, &d, dispatcher_owned_test_plain, dispatcher_owned_test_plain_discard) != .None { return .Invalid }
	ran, pump_err = dispatcher_pump(&d, 1)
	if pump_err != .None || ran != 1 || state.delivered != 2 || state.discarded != 0 || state.releases != 3 { return .Invalid }

	if dispatcher_close(&d) != .None || dispatcher_destroy(&d) != .None { return .Invalid }

	// Closing with pending owned completions calls each matching discard callback.
	if err := dispatcher_init(&d, 2); err != .None { return err }
	if err := dispatcher_attach(&d); err != .None { return err }
	plain_discard_bytes: [6]byte
	plain_discard, pd_err := blob_adopt({bytes = plain_discard_bytes[:], user = &state, release = dispatcher_owned_test_release})
	if pd_err != .None { return pd_err }
	captured_discard_bytes: [7]byte
	captured_discard, cd_err := blob_adopt({bytes = captured_discard_bytes[:], user = &state, release = dispatcher_owned_test_release})
	if cd_err != .None { blob_release(plain_discard); return cd_err }
	if then_on_owned(ready_future(plain_discard), &d, dispatcher_owned_test_plain, dispatcher_owned_test_plain_discard) != .None { return .Invalid }
	capture := Dispatcher_Owned_Test_Capture{state = &state, tag = 42}
	if then_on_owned(ready_future(captured_discard), &d, capture, dispatcher_owned_test_captured, dispatcher_owned_test_captured_discard) != .None { return .Invalid }
	if dispatcher_close(&d, true) != .None { return .Invalid }
	if state.delivered != 2 || state.discarded != 2 || state.tag != 42 || state.releases != 5 { return .Invalid }
	if dispatcher_destroy(&d) != .None { return .Invalid }
	return .None
}

@(test)
dispatcher_then_on_owned_delivery_refusal_retry_and_discard :: proc(t: ^testing.T) {
	err := run_serialised(dispatcher_owned_test_app)
	testing.expect_value(t, err, Error.None)
}
