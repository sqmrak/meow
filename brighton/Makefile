BRIGHTON_SWIFT ?= swift
BRIGHTON_JOBS ?= 4
BRIGHTON_HOST_CC ?= $(shell dirname "$$(readlink -f "$$(command -v $(BRIGHTON_SWIFT))")")/clang
BRIGHTON_HOST_LDFLAGS ?= -fuse-ld=lld
# gold assigns local version indices to exported swift session symbols
BRIGHTON_HOST_LINKER ?= lld

.PHONY: ios-gl-texture-shadow-test ios-gl-count rust ios-ctl-test pvrtc-test ios-gl-format-test stats-test test net-test core abi-test ios-gl-test ios-gl-host-library ios-gl-memory-test ios-gl-dispatch-test ios-gl-driver-test ios-gl-bench ios-gl-stream-test ios-gl-shadow-test android

BRIGHTON_NET_SOURCES = $(wildcard core/net/*.c core/net/lwip/src/core/*.c core/net/lwip/src/core/ipv4/*.c)

rust:
	./scripts/build_rust.sh host
	@case "$$(uname -m)" in aarch64|arm64) python3 -B scripts/check_rust_registers.py build/rust/host/libbrighton_rs.a ;; esac
	cd core/rust && PATH="$$HOME/.cargo/bin:$$PATH" cargo test --features std

test: rust net-test ios-ctl-test pvrtc-test ios-gl-format-test stats-test thread-test frame-test
	python3 -B -m unittest discover -s tests -p 'test_*.py'
	@case "$$(uname -m)" in aarch64|arm64) ;; *) \
	    echo 'the jit execution tests need an arm64 host' >&2; exit 1 ;; esac
	$(BRIGHTON_SWIFT) test --build-system native --jobs $(BRIGHTON_JOBS)

core: rust
	$(BRIGHTON_SWIFT) build --build-system native --configuration release \
	    --product BrightonCore --jobs $(BRIGHTON_JOBS) -Xswiftc -use-ld=$(BRIGHTON_HOST_LINKER)

.PHONY: thread-test
thread-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -Icore/jit/include \
	    core/jit/brighton_thread.c tests/thread_test.c -o .build/app-tests/thread-test
	.build/app-tests/thread-test

abi-test: core
	@set -eu; bin_dir="$$($(BRIGHTON_SWIFT) build --build-system native --configuration release --show-bin-path)"; \
	    $(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -Icore/session tests/session_abi.c \
	    $(BRIGHTON_HOST_LDFLAGS) -L"$$bin_dir" -lBrightonCore -Wl,-rpath,"$$bin_dir" -o "$$bin_dir/brighton-session-abi"; \
	    "$$bin_dir/brighton-session-abi"

android:
	./scripts/build_core_android.sh

# the end to end checks open sockets on 127.0.0.1 and resolve localhost
net-test:
	@mkdir -p .build/net-tests
	$(BRIGHTON_HOST_CC) -std=gnu99 -Wall -Wextra -Werror -DCONNECT_TIMEOUT_MS=1500u -Icore/net -Icore/net/include \
	    -Icore/net/port -Icore/net/lwip/src/include $(BRIGHTON_NET_SOURCES) tests/net_test.c \
	    -lpthread -o .build/net-tests/net-test
	.build/net-tests/net-test

.PHONY: ios-wifi-test
ios-wifi-test: rust
	@test -n "$$BRIGHTON_WIFI_IPAD" || { echo 'set BRIGHTON_WIFI_IPAD to a prepared 9B206 directory, its disk and NOR are copied' >&2; exit 1; }
	@mkdir -p .build/wifi-guest
	./tests/ios/build_wifi_probe.sh .build/wifi-guest/probe
	$(BRIGHTON_SWIFT) test --build-system native --configuration release --jobs $(BRIGHTON_JOBS) \
	    --filter BrightonIOS5WiFiTests.testGuestFrameworkScanAndAssociation

.PHONY: ios-prep
ios-prep:
	$(BRIGHTON_SWIFT) build --build-system native --configuration release \
	    --product BrightonIOSPrep --jobs $(BRIGHTON_JOBS) -Xswiftc -use-ld=$(BRIGHTON_HOST_LINKER)

# requires an EGL driver with an ES 3.1 context
BRIGHTON_GPU_LIBS ?= -lEGL -lGLESv2 -lpthread -lm


# desktop uses the same guest GL driver as the android app
BRIGHTON_GL_SOURCES = $(addprefix app/native/,brighton_egl.c brighton_stats.c brighton_ios_gl.c brighton_ios_gl_transfer.c brighton_ios_gl_extra.c brighton_ios_gl_format.c brighton_pvrtc.c brighton_ios_gl_fixed.c brighton_ios_gl_fixed_program.c)

.PHONY: desktop frame-test
desktop: core ios-prep
	@set -eu; bin_dir="$$($(BRIGHTON_SWIFT) build --build-system native --configuration release --show-bin-path)"; \
	    $(BRIGHTON_HOST_CC) -std=c99 -O2 -Wall -Wextra -Iapp/native -Icore/session -Icore/display \
	    tools/desktop/main.c core/display/brighton_frame.c $(BRIGHTON_GL_SOURCES) $(BRIGHTON_GPU_LIBS) $(BRIGHTON_HOST_LDFLAGS) \
	    -L"$$bin_dir" -lBrightonCore -Wl,-rpath,'$$ORIGIN' -o "$$bin_dir/brighton-desktop"

frame-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -Icore/display \
	    core/display/brighton_frame.c tests/frame_test.c -o .build/app-tests/frame-test
	.build/app-tests/frame-test

ios-ctl-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -D_POSIX_C_SOURCE=200809L -Wall -Wextra -Werror -O2 -Iios-tools/brighton_ctl \
	    ios-tools/brighton_ctl/zip.c ios-tools/brighton_ctl/tzif.c tests/ios_ctl_test.c -lz -o .build/app-tests/ios-ctl-test
	.build/app-tests/ios-ctl-test

pvrtc-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native app/native/brighton_pvrtc.c tests/pvrtc_test.c -o .build/app-tests/pvrtc-test
	.build/app-tests/pvrtc-test

ios-gl-format-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native app/native/brighton_ios_gl_format.c tests/ios_gl_format_test.c -o .build/app-tests/ios-gl-format-test
	.build/app-tests/ios-gl-format-test

ios-gl-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_gpu_test.c \
	    $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-gpu-test
	.build/app-tests/ios-gl-gpu-test

stats-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native app/native/brighton_stats.c tests/stats_test.c -o .build/app-tests/stats-test
	.build/app-tests/stats-test

ios-gl-host-library:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -fPIC -shared -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_frame_probe.c \
	    $(BRIGHTON_GPU_LIBS) -o .build/app-tests/libBrightonGLTest.so

ios-gl-texture-shadow-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_texture_shadow_test.c \
	    -Wl,--wrap=glGetIntegerv -Wl,--wrap=glGetTexLevelParameteriv $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-texture-shadow-test
	EGL_PLATFORM=surfaceless .build/app-tests/ios-gl-texture-shadow-test

ios-gl-stream-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_stream_test.c \
	    $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-stream-test
	EGL_PLATFORM=surfaceless .build/app-tests/ios-gl-stream-test

ios-gl-shadow-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_shadow_test.c \
	    -DBRIGHTON_WRAPPED_QUERIES -Wl,--wrap=glGetVertexAttribiv -Wl,--wrap=glGetVertexAttribPointerv -Wl,--wrap=glGetBufferParameteriv \
	    $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-shadow-test
	EGL_PLATFORM=surfaceless .build/app-tests/ios-gl-shadow-test

comma := ,
BRIGHTON_GL_WRAPPED = glGetIntegerv glGetFloatv glGetVertexAttribiv glGetVertexAttribfv glGetVertexAttribPointerv glGetBufferParameteriv \
    glGetTexParameteriv glGetTexParameterfv glGetTexLevelParameteriv glGetProgramiv glGetShaderiv glGetError glGetUniformLocation \
    glGetAttribLocation glGetString glGetStringi glFinish glFlush glBindBuffer glBindTexture glBindVertexArray glUseProgram glActiveTexture \
    glBufferData glBufferSubData glVertexAttribPointer glEnableVertexAttribArray glDisableVertexAttribArray glDrawArrays glDrawElements \
    glUniform1i glUniform4fv glUniformMatrix4fv glIsEnabled glReadPixels glFenceSync glClientWaitSync

# the bench with the host gl calls of every row listed under it
ios-gl-count:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_bench.c tests/ios_gl_count.c \
	    $(addprefix -Wl$(comma)--wrap=,$(BRIGHTON_GL_WRAPPED)) $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-count
	EGL_PLATFORM=surfaceless .build/app-tests/ios-gl-count

ios-gl-bench:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_bench.c \
	    $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-bench
	EGL_PLATFORM=surfaceless .build/app-tests/ios-gl-bench

ios-gl-memory-test: ios-gl-host-library
	BRIGHTON_GL_HOST_LIBRARY="$(CURDIR)/.build/app-tests/libBrightonGLTest.so" \
	    $(BRIGHTON_SWIFT) test --build-system native --jobs $(BRIGHTON_JOBS) --filter BrightonIOSGLMemoryTests

ios-gl-dispatch-test: ios-gl-host-library
	@test -n "$(BRIGHTON_GL_CACHE)" || { echo 'set BRIGHTON_GL_CACHE to the extracted read-only 10B500 cache' >&2; exit 1; }
	python3 -B scripts/audit_ios_gl.py "$(BRIGHTON_GL_CACHE)" > .build/app-tests/ios-gl-abi.json
	BRIGHTON_GL_CACHE="$(BRIGHTON_GL_CACHE)" BRIGHTON_GL_ABI="$(CURDIR)/.build/app-tests/ios-gl-abi.json" \
	    BRIGHTON_GL_HOST_LIBRARY="$(CURDIR)/.build/app-tests/libBrightonGLTest.so" \
	    $(BRIGHTON_SWIFT) test --build-system native --jobs $(BRIGHTON_JOBS) --filter BrightonIOSGLDispatchTests

.PHONY: ios5-gl-test
ios5-gl-test: ios-gl-host-library
	@test -n "$(BRIGHTON_GL_IOS5_CACHE)" || { echo 'set BRIGHTON_GL_IOS5_CACHE to the extracted read-only 9B206 cache' >&2; exit 1; }
	python3 -B scripts/audit_ios_gl.py "$(BRIGHTON_GL_IOS5_CACHE)" > .build/app-tests/ios5-gl-abi.json
	BRIGHTON_GL_IOS5_CACHE="$(BRIGHTON_GL_IOS5_CACHE)" BRIGHTON_GL_HOST_LIBRARY="$(CURDIR)/.build/app-tests/libBrightonGLTest.so" \
	    $(BRIGHTON_SWIFT) test --build-system native --jobs $(BRIGHTON_JOBS) --filter BrightonIOSGLDriverTests.testIOS5

ios-gl-driver-test: ios-gl-host-library
	@test -n "$(BRIGHTON_GL_CACHE)" || { echo 'set BRIGHTON_GL_CACHE to the extracted read-only 10B500 cache' >&2; exit 1; }
	BRIGHTON_GL_CACHE="$(BRIGHTON_GL_CACHE)" BRIGHTON_GL_HOST_LIBRARY="$(CURDIR)/.build/app-tests/libBrightonGLTest.so" \
	    $(BRIGHTON_SWIFT) test --build-system native --jobs $(BRIGHTON_JOBS) --filter BrightonIOSGLDriverTests

.PHONY: ios-gl-present-bench
ios-gl-present-bench:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_present_bench.c \
	    $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-present-bench
	EGL_PLATFORM=surfaceless .build/app-tests/ios-gl-present-bench

.PHONY: ios3-gl-test
ios3-gl-test: ios-gl-host-library
	@test -n "$(BRIGHTON_IOS3_INPUT)" || { echo 'set BRIGHTON_IOS3_INPUT to a prepared 7C145 directory' >&2; exit 1; }
	@test -n "$(BRIGHTON_IOS3_GL_OUTPUT)" || { echo 'set BRIGHTON_IOS3_GL_OUTPUT to a new directory for the disposable disk and frames' >&2; exit 1; }
	EGL_PLATFORM=surfaceless BRIGHTON_GL_HOST_LIBRARY="$(CURDIR)/.build/app-tests/libBrightonGLTest.so" \
	    $(BRIGHTON_SWIFT) test --build-system native --configuration release --jobs $(BRIGHTON_JOBS) \
	    --filter BrightonIOS3GLTests.testSystemCompositorUsesHostGPU

.PHONY: ios-gl-capability-test
ios-gl-capability-test:
	@mkdir -p .build/app-tests
	$(BRIGHTON_HOST_CC) -std=c99 -Wall -Wextra -Werror -O2 -Iapp/native -Icore/session \
	    app/native/brighton_egl.c app/native/brighton_stats.c app/native/brighton_ios_gl.c app/native/brighton_ios_gl_transfer.c app/native/brighton_ios_gl_extra.c app/native/brighton_ios_gl_format.c app/native/brighton_pvrtc.c app/native/brighton_ios_gl_fixed.c app/native/brighton_ios_gl_fixed_program.c tests/ios_gl_gpu_test.c tests/ios_gl_capabilities.c \
	    -Wl,--wrap=glGetString $(BRIGHTON_GPU_LIBS) -o .build/app-tests/ios-gl-capability-test
	EGL_PLATFORM=surfaceless BRIGHTON_TEST_GL_HIDE=GL_EXT_copy_image .build/app-tests/ios-gl-capability-test --copy-levels
	EGL_PLATFORM=surfaceless BRIGHTON_TEST_GL_HIDE=GL_KHR_debug .build/app-tests/ios-gl-capability-test --markers
	EGL_PLATFORM=surfaceless BRIGHTON_TEST_GL_HIDE=GL_EXT_separate_shader_objects .build/app-tests/ios-gl-capability-test --pipelines
	EGL_PLATFORM=surfaceless BRIGHTON_TEST_GL_HIDE=GL_EXT_geometry_shader .build/app-tests/ios-gl-capability-test --smoothing
