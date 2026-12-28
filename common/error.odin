package common

// Result kinds shared by every Weave package. The weave root aliases these names.
Error :: enum {
	None, Cancelled, Deadline, Closed, Busy, Capacity,
	Invalid_Future, No_Scope,
	IO, EOF, Invalid, Unsupported, Out_Of_Memory, Deadlock,
}

Unit :: struct {}
