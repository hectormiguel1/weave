#+test
package weave

import "core:testing"

@(test)
file_ranges_keeps_late_pool_cancel_and_deadline :: proc(t: ^testing.T) {
	for pool_err in ([2]Error{.Cancelled, .Deadline}) {
		// The worker finished its last range cleanly. The waiting task still
		// observes cancellation or expiry before pool_run returns.
		testing.expect_value(t, file_ranges_pool_error(.None, pool_err), pool_err)
	}
	// A worker's own partial-batch error takes precedence over a later wait error.
	testing.expect_value(t, file_ranges_pool_error(.IO, .Cancelled), Error.IO)
}
