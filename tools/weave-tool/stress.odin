package main

// STRESS_RUNS (2): runs of each test binary. STRESS_TIMEOUT (300): seconds per run.

import "core:fmt"
import "core:os"
import "core:sys/posix"

_ :: posix // unused on Windows

STRESS_PACKAGES :: []string{".", "tests/consumer", "tests/host_loop", "containerfs", "archivefs"}

Stress_Config :: struct {
	name, mode, threads: string,
}

STRESS_CONFIGS :: []Stress_Config{
	{"debug",   "-debug",   "4"},
	{"debug16", "-debug",   "16"},
	{"speed",   "-o:speed", "4"},
	{"speed16", "-o:speed", "16"},
}

// Builds each test package once per configuration, then repeats the binary.
stress :: proc() -> int {
	runs, limit := env_int("STRESS_RUNS", 2), env_int("STRESS_TIMEOUT", 300)
	odin := verify_compiler()
	print_nasm(use_nasm())
	when ODIN_OS != .Windows {
		no_core := posix.rlimit{}
		posix.setrlimit(.CORE, &no_core)
	}

	src, out := scratch("src"), scratch("out")
	make_dir(out)
	snapshot(src)
	for pkg in STRESS_PACKAGES {
		if !os.is_directory(join(src, pkg)) {
			die("required test package missing: %s", pkg)
		}
	}

	for config in STRESS_CONFIGS {
		for pkg in STRESS_PACKAGES {
			label := fmt.tprintf("%s_%s", "root" if pkg == "." else os.base(pkg), config.name)
			binary := join(out, fmt.tprintf("%s%s", label, EXE))
			built := step(label, limit, src, {
				odin, "test", pkg, config.mode, "-keep-executable",
				fmt.tprintf("-define:ODIN_TEST_THREADS=%s", config.threads), fmt.tprintf("-out:%s", binary),
			}, .Tests)
			if !built {
				continue
			}
			if !is_executable(binary) {
				fail(label, "test executable missing after a successful build")
				continue
			}
			for i in 2..=runs {
				step(fmt.tprintf("%s_repeat_%d", label, i), limit, src, {binary}, .Tests)
			}
		}
	}
	return summarize()
}
