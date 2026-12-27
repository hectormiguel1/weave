package fiber_abi_darwin_test

// Darwin amd64 helper bindings. The helpers are in abi_helpers_darwin_amd64.asm.
// Only the file-name suffix selects this file, so it builds on darwin_amd64 only.

import weave "../.."

foreign import abi_helpers "abi_helpers_darwin_amd64.asm"

foreign abi_helpers {
	@(link_name = "weave_test_canary_switch")
	canary_switch :: proc "c" (from: ^weave.Fiber_Context, to: weave.Fiber_Context, magic: u64) -> u64 ---

	@(link_name = "weave_test_sp_probe")
	sp_probe :: proc "c" () -> uintptr ---

	@(link_name = "weave_test_get_fp_control")
	get_fp_control :: proc "c" () -> u64 ---

	@(link_name = "weave_test_set_fp_control")
	set_fp_control :: proc "c" (mxcsr: u64) ---
}

// The SysV AMD64 ABI calls with rsp % 16 == 0, so a probe called from a
// function entry sees rsp % 16 == 8 (the return address is pushed).
PROBE_SP_MOD16 :: 8

// MXCSR rounding control (bits 13-14). Round toward zero is 0b11.
FP_ROUND_MASK :: u64(0x0000_6000)
FP_ROUND_ZERO :: u64(0x0000_6000)
