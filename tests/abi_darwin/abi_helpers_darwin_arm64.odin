package fiber_abi_darwin_test

// Darwin arm64 helper bindings. The helpers are in abi_helpers_darwin_arm64.asm.
// Only the file-name suffix selects this file, so it builds on darwin_arm64 only.

import weave "../.."

foreign import abi_helpers "abi_helpers_darwin_arm64.asm"

foreign abi_helpers {
	@(link_name = "weave_test_canary_switch")
	canary_switch :: proc "c" (from: ^weave.Fiber_Context, to: weave.Fiber_Context, magic: u64) -> u64 ---

	@(link_name = "weave_test_sp_probe")
	sp_probe :: proc "c" () -> uintptr ---

	@(link_name = "weave_test_get_fp_control")
	get_fp_control :: proc "c" () -> u64 ---

	@(link_name = "weave_test_set_fp_control")
	set_fp_control :: proc "c" (fpcr: u64) ---
}

// AAPCS64 requires sp to be 16-byte aligned at every point it is used.
PROBE_SP_MOD16 :: 0

// FPCR rounding mode (bits 22-23). Round toward zero is 0b11.
FP_ROUND_MASK :: u64(0x00C0_0000)
FP_ROUND_ZERO :: u64(0x00C0_0000)
