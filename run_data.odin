package weave

@(private) Run_Data_Frame :: struct($A: typeid) {
	app: proc(A) -> Error,
	arg: A,
}

run :: proc(app: proc() -> Error, options: Options = {}) -> Error {
	if app == nil { return .Invalid }
	return run_with_data(proc(fn: proc() -> Error) -> Error { return fn() }, app, options)
}

run_with_data :: proc(app: proc($A) -> Error, arg: A, options: Options = {}) -> Error {
	if app == nil { return .Invalid }
	frame := Run_Data_Frame(A){app = app, arg = arg}
	entry := proc(data: rawptr) -> Error {
		f := (^Run_Data_Frame(A))(data)
		return f.app(f.arg)
	}
	return run_with_entry(entry, rawptr(&frame), options)
}
