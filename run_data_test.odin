#+test
package weave

import "core:testing"
import "core:thread"
import "core:time"

Run_Data_Test_Arg :: struct { value: int, observed: ^int }
Run_Data_Test_Host :: struct { arg: Run_Data_Test_Arg, result: Error }

run_data_test_app :: proc(arg: Run_Data_Test_Arg) -> Error {
	for i in 0..<5 {
		arg.observed^ += arg.value + i
		if err := sleep(1 * time.Millisecond); err != .None { return err }
	}
	return .None
}

run_data_test_host :: proc(th: ^thread.Thread) {
	host := (^Run_Data_Test_Host)(th.data)
	host.result = run_with_data(run_data_test_app, host.arg, Options{workers = 2, max_tasks = 16})
}

@(test)
run_with_data_concurrent_hosts :: proc(t: ^testing.T) {
	for _ in 0..<8 {
		a_observed := 0
		b_observed := 0
		a := Run_Data_Test_Host{arg = Run_Data_Test_Arg{value = 3, observed = &a_observed}}
		b := Run_Data_Test_Host{arg = Run_Data_Test_Arg{value = 11, observed = &b_observed}}
		first := thread.create(run_data_test_host)
		second := thread.create(run_data_test_host)
		testing.expect_value(t, first != nil && second != nil, true)
		if first == nil || second == nil { return }
		first.data = rawptr(&a)
		second.data = rawptr(&b)
		thread.start(first)
		thread.start(second)
		thread.join(first)
		thread.join(second)
		thread.destroy(first)
		thread.destroy(second)
		testing.expect_value(t, a.result, Error.None)
		testing.expect_value(t, b.result, Error.None)
		testing.expect_value(t, a_observed, 25)
		testing.expect_value(t, b_observed, 65)
	}
}
