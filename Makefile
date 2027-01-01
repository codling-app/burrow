# SPDX-License-Identifier: Apache-2.0
#
# make                 build the static library
# make test            run every test (arm64 Linux or macOS)
# make test-relocation run the relocation unit tests (any host)
# make test-jbroot     run the tests for finding the jailbreak root (any host)
# make test-loader     run the loader tests (macOS)
# make test-safemode   run the Safe Mode tests (macOS; they crash a test program)
# make test-scenarios  run the scenario benchmark with Safe Mode in the test
#                      runner (macOS; see docs/scenarios.md)
# make test-ios-simulator
#                      run the hooking and Substrate tests in an iOS Simulator
#                      on the newest iOS runtime (macOS with Xcode, and THEOS
#                      for the sample tweak; scripts/test-ios-simulator.sh)
#
# Cross-testing from another Linux machine:
#   make test CC=aarch64-linux-gnu-gcc RUN="qemu-aarch64 -L /usr/aarch64-linux-gnu"
#
# Testing on a jailbroken device (needs Xcode, ldid and dpkg):
#   make ios-tests-package PACKAGE_VERSION=0.1.0~rc.14~beta.1
# then install the package from build/packages and run "burrow-tests".
#
# The Burrow packages, for rootless jailbreaks and for RootHide:
#   make burrow-package PACKAGE_VERSION=0.1.0~rc.14~beta.1

CC ?= cc
AR ?= ar
CFLAGS ?= -O2 -g
BUILD ?= build
RUN ?=
SANITIZE ?= 0

WARNINGS := -Wall -Wextra -Werror -Wshadow -Wstrict-prototypes -Wmissing-prototypes
COMMON := -std=gnu11 $(WARNINGS) -fPIC -Iinclude -Isrc

ifeq ($(SANITIZE),1)
COMMON += -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
LDFLAGS += -fsanitize=address,undefined
endif

PORTABLE := src/arm64.c src/relocate.c src/memory_common.c
OBJC := src/objc.c src/objc_stubs.S
COMPAT := src/compat.c src/symbols.c
LOADER_TEST_SOURCES := src/loader.c src/jbroot.c daemon/state.m tests/loader/tweak.c tests/loader/target.c tests/loader_tests.c \
	$(wildcard tests/loader/TweakInject/*.plist) scripts/build-loader-tests.sh tests/ios.entitlements \
	$(wildcard safemode/*.h safemode/*.m daemon/*.h) daemon/inspect.m tests/safemode_tests.m \
	tests/safemode/crash_tweak.c \
	$(wildcard tests/safemode/CrashInject/*.plist tests/safemode/fixtures/*.ips) \
	tests/safemode/dpkg/status
DARWIN_LIBRARY := $(PORTABLE) src/hook.c src/memory_darwin.c $(OBJC)
SERVICE := safemode/crash_report.m safemode/crash_analysis.m safemode/safe_mode.m safemode/crash_log.m \
	safemode/crash_json.m safemode/packages.m safemode/service.m safemode/tweak_filters.m \
	daemon/state.m daemon/inspect.m src/jbroot.c
SERVICE_HEADERS := $(wildcard safemode/*.h daemon/*.h)
SCENARIO_SOURCES := $(wildcard tests/scenarios/*) scripts/build-scenarios.sh $(SERVICE) $(SERVICE_HEADERS) \
	daemon/burrowd.entitlements tests/ios.entitlements

ifeq ($(shell uname -s),Darwin)
LIBRARY := $(DARWIN_LIBRARY) $(COMPAT)
LDLIBS += -lobjc
OBJC_TESTS := $(BUILD)/objc-tests
MEMORY_TESTS := $(BUILD)/memory-tests
LOADER_TESTS := test-loader test-safemode test-scenarios
DL :=
else
LIBRARY := $(PORTABLE) src/hook.c src/memory_linux.c
LDLIBS += -pthread
DL := -ldl
OBJC_TESTS :=
MEMORY_TESTS :=
LOADER_TESTS :=
endif

IOS_CC ?= xcrun --sdk iphoneos clang
# The iOS Simulator: arm64 processes of the newest iOS runtime's user space
# (dyld, libobjc, libSystem) on the Mac's kernel. No pointer authentication,
# and Burrow writes code itself, as on macOS.
SIM_CC ?= xcrun --sdk iphonesimulator clang
SIM_FLAGS := -arch arm64 -mios-simulator-version-min=15.0
SIM_BUILD := $(BUILD)/ios-simulator
SIM_PROGRAMS := hook-tests memory-tests objc-tests relocation-tests substrate-tests \
	frameworks/CydiaSubstrate.framework/CydiaSubstrate BurrowSampleTweak.dylib
IOS_ARCHS := arm64 arm64e
IOS_BUILD := $(BUILD)/ios
IOS_PROGRAMS := hook-tests memory-tests relocation-tests objc-tests substrate-tests \
	frameworks/CydiaSubstrate.framework/CydiaSubstrate loader/loader-tests BurrowLoader.dylib
LDID ?= ldid
GNUMAKE ?= gmake
PACKAGE_VERSION ?= 0.0.0~dev
HEADERS := $(wildcard include/burrow/*.h src/*.h)
MODES := direct island adrp abs adrp-far abs-far

.PHONY: all test test-relocation test-jbroot test-preinst test-package test-loader test-safemode test-scenarios test-ios-simulator ios-tests ios-tests-package burrow-package clean

all: $(BUILD)/libburrow.a

$(BUILD)/lib:
	mkdir -p $@

$(BUILD)/lib/%.o: src/%.c $(HEADERS) | $(BUILD)/lib
	$(CC) $(COMMON) -fvisibility=hidden $(CFLAGS) -c $< -o $@

$(BUILD)/lib/%.o: src/%.S $(HEADERS) | $(BUILD)/lib
	$(CC) $(COMMON) $(CFLAGS) -c $< -o $@

$(BUILD)/libburrow.a: $(patsubst src/%,$(BUILD)/lib/%.o,$(basename $(LIBRARY)))
	$(AR) rcs $@ $^

$(BUILD)/relocation-tests: tests/relocation_tests.c $(PORTABLE) $(HEADERS) | $(BUILD)/lib
	$(CC) $(COMMON) $(CFLAGS) tests/relocation_tests.c $(PORTABLE) -o $@ $(LDFLAGS)

$(BUILD)/hook-tests: tests/hook_tests.c tests/targets.S $(LIBRARY) $(HEADERS) | $(BUILD)/lib
	$(CC) $(COMMON) -DBURROW_TESTING $(CFLAGS) tests/hook_tests.c tests/targets.S $(LIBRARY) -o $@ $(LDFLAGS) $(LDLIBS)

# How code is written on Darwin: through the jailbreak, or by Burrow itself.
$(BUILD)/memory-tests: tests/memory_tests.c tests/targets.S $(LIBRARY) $(HEADERS) | $(BUILD)/lib
	$(CC) $(COMMON) -DBURROW_TESTING $(CFLAGS) tests/memory_tests.c tests/targets.S $(LIBRARY) -o $@ $(LDFLAGS) $(LDLIBS)

test-relocation: $(BUILD)/relocation-tests
	$(RUN) $(BUILD)/relocation-tests

# Built as for a rootless jailbreak and as for RootHide.
$(BUILD)/jbroot-tests: tests/jbroot_tests.c src/jbroot.c src/jbroot.h | $(BUILD)/lib
	$(CC) $(COMMON) $(CFLAGS) tests/jbroot_tests.c src/jbroot.c -o $@ $(LDFLAGS) $(DL)

$(BUILD)/jbroot-tests-roothide: tests/jbroot_tests.c src/jbroot.c src/jbroot.h | $(BUILD)/lib
	$(CC) $(COMMON) -DBURROW_ROOTHIDE $(CFLAGS) tests/jbroot_tests.c src/jbroot.c -o $@ $(LDFLAGS) $(DL)

test-jbroot: $(BUILD)/jbroot-tests $(BUILD)/jbroot-tests-roothide
	$(RUN) $(BUILD)/jbroot-tests
	$(RUN) $(BUILD)/jbroot-tests-roothide

$(BUILD)/objc-tests: tests/objc_tests.c $(LIBRARY) $(HEADERS) | $(BUILD)/lib
	$(CC) $(COMMON) $(CFLAGS) tests/objc_tests.c $(LIBRARY) -o $@ $(LDFLAGS) $(LDLIBS)

# The loader tests build their own set of programs (see the script).
$(BUILD)/loader/loader-tests: $(LOADER_TEST_SOURCES) $(HEADERS)
	scripts/build-loader-tests.sh $(BUILD)/loader macos $(CC)

test-loader: $(BUILD)/loader/loader-tests
	$(RUN) $(BUILD)/loader/loader-tests $(BUILD)/loader

test-safemode: $(BUILD)/loader/loader-tests
	$(RUN) $(BUILD)/loader/safemode-tests $(BUILD)/loader

# The scenario benchmark: the test loader loads the scenario tweaks, and
# Safe Mode runs in the runner.
$(BUILD)/scenarios/burrow-scenarios: $(SCENARIO_SOURCES)
	scripts/build-scenarios.sh $(BUILD)/scenarios macos $(CC)

test-scenarios: $(BUILD)/loader/loader-tests $(BUILD)/scenarios/burrow-scenarios
	$(RUN) $(BUILD)/scenarios/burrow-scenarios --test $(BUILD)/scenarios/programs \
		$(BUILD)/loader/BurrowLoaderTesting.dylib $(BUILD)/scenarios/ScenarioInject $(BUILD)/scenarios/scratch

# The package's check for an A12 chip or newer.
test-preinst:
	sh tests/preinst_tests.sh

# The package with a real apt: Linux only, where apt is.
test-package:
	sh tests/package_tests.sh

test: test-relocation test-jbroot test-preinst $(BUILD)/hook-tests $(OBJC_TESTS) $(MEMORY_TESTS) $(LOADER_TESTS)
	@for mode in $(MODES); do $(RUN) $(BUILD)/hook-tests $$mode || exit 1; done
	@for program in $(OBJC_TESTS) $(MEMORY_TESTS); do $(RUN) $$program || exit 1; done

# The same test programs for the iOS Simulator, which runs them with
# "xcrun simctl spawn".
$(SIM_BUILD)/hook-tests: tests/hook_tests.c tests/targets.S $(DARWIN_LIBRARY) $(HEADERS)
	mkdir -p $(@D)
	$(SIM_CC) $(SIM_FLAGS) $(COMMON) -DBURROW_TESTING $(CFLAGS) tests/hook_tests.c tests/targets.S $(DARWIN_LIBRARY) -o $@ -lobjc

$(SIM_BUILD)/memory-tests: tests/memory_tests.c tests/targets.S $(DARWIN_LIBRARY) $(HEADERS)
	mkdir -p $(@D)
	$(SIM_CC) $(SIM_FLAGS) $(COMMON) -DBURROW_TESTING $(CFLAGS) tests/memory_tests.c tests/targets.S $(DARWIN_LIBRARY) -o $@ -lobjc

$(SIM_BUILD)/objc-tests: tests/objc_tests.c $(DARWIN_LIBRARY) $(HEADERS)
	mkdir -p $(@D)
	$(SIM_CC) $(SIM_FLAGS) $(COMMON) $(CFLAGS) tests/objc_tests.c $(DARWIN_LIBRARY) -o $@ -lobjc

$(SIM_BUILD)/relocation-tests: tests/relocation_tests.c $(PORTABLE) $(HEADERS)
	mkdir -p $(@D)
	$(SIM_CC) $(SIM_FLAGS) $(COMMON) $(CFLAGS) tests/relocation_tests.c $(PORTABLE) -o $@

# Burrow built as Cydia Substrate for the simulator, and the program that
# loads it through the sample tweak.
$(SIM_BUILD)/frameworks/CydiaSubstrate.framework/CydiaSubstrate: $(DARWIN_LIBRARY) $(COMPAT) $(HEADERS)
	mkdir -p $(@D)
	$(SIM_CC) $(SIM_FLAGS) $(COMMON) -fvisibility=hidden $(CFLAGS) -dynamiclib \
		-install_name @rpath/CydiaSubstrate.framework/CydiaSubstrate $(DARWIN_LIBRARY) $(COMPAT) -o $@ -lobjc

$(SIM_BUILD)/substrate-tests: tests/substrate_tests.c $(HEADERS)
	mkdir -p $(@D)
	$(SIM_CC) $(SIM_FLAGS) $(COMMON) $(CFLAGS) tests/substrate_tests.c -o $@ -lobjc

# The sample tweak for the simulator (needs THEOS): the same Logos source,
# through Theos's Logos with the Substrate generator that Theos uses for a
# device. Theos's own simulator target uses Logos's internal generator,
# which calls no Substrate function, so the tweak is compiled here and
# linked to Burrow's CydiaSubstrate.framework for the simulator.
$(SIM_BUILD)/tweak/Tweak.x.m: tests/tweak/Tweak.x
	mkdir -p $(@D)
	$(THEOS)/bin/logos.pl -c warnings=error -c generator=MobileSubstrate tests/tweak/Tweak.x > $@.tmp
	mv $@.tmp $@

# Compiled with Theos's Substrate header, which is in its
# CydiaSubstrate.framework, and linked to Burrow's.
$(SIM_BUILD)/tweak/Tweak.o: $(SIM_BUILD)/tweak/Tweak.x.m
	$(SIM_CC) $(SIM_FLAGS) -fobjc-arc -c -I$(THEOS)/vendor/include -F$(THEOS)/vendor/lib -include substrate.h \
		$< -o $@

$(SIM_BUILD)/BurrowSampleTweak.dylib: $(SIM_BUILD)/tweak/Tweak.o $(SIM_BUILD)/frameworks/CydiaSubstrate.framework/CydiaSubstrate
	$(SIM_CC) $(SIM_FLAGS) -fobjc-arc -dynamiclib -F$(SIM_BUILD)/frameworks -framework CydiaSubstrate -framework Foundation \
		-Wl,-U,_burrow_sample_target -install_name @rpath/BurrowSampleTweak.dylib $< -o $@

test-ios-simulator: $(addprefix $(SIM_BUILD)/,$(SIM_PROGRAMS))
	scripts/test-ios-simulator.sh $(SIM_BUILD) $(MODES)

# One set of test programs per architecture: build/ios/arm64, build/ios/arm64e.
$(IOS_BUILD)/%/hook-tests: tests/hook_tests.c tests/targets.S $(DARWIN_LIBRARY) $(HEADERS) tests/ios.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -DBURROW_TESTING $(CFLAGS) tests/hook_tests.c tests/targets.S $(DARWIN_LIBRARY) -o $@ -lobjc
	$(LDID) -Stests/ios.entitlements $@

$(IOS_BUILD)/%/memory-tests: tests/memory_tests.c tests/targets.S $(DARWIN_LIBRARY) $(HEADERS) tests/ios.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -DBURROW_TESTING $(CFLAGS) tests/memory_tests.c tests/targets.S $(DARWIN_LIBRARY) -o $@ -lobjc
	$(LDID) -Stests/ios.entitlements $@

$(IOS_BUILD)/%/objc-tests: tests/objc_tests.c $(DARWIN_LIBRARY) $(HEADERS) tests/ios.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) $(CFLAGS) tests/objc_tests.c $(DARWIN_LIBRARY) -o $@ -lobjc
	$(LDID) -Stests/ios.entitlements $@

$(IOS_BUILD)/%/relocation-tests: tests/relocation_tests.c $(PORTABLE) $(HEADERS) tests/ios.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) $(CFLAGS) tests/relocation_tests.c $(PORTABLE) -o $@
	$(LDID) -Stests/ios.entitlements $@

# Burrow built as Cydia Substrate: the library that tweaks load.
$(IOS_BUILD)/%/frameworks/CydiaSubstrate.framework/CydiaSubstrate: $(DARWIN_LIBRARY) $(COMPAT) $(HEADERS)
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -fvisibility=hidden $(CFLAGS) -dynamiclib \
		-install_name @rpath/CydiaSubstrate.framework/CydiaSubstrate $(DARWIN_LIBRARY) $(COMPAT) -o $@ -lobjc
	$(LDID) -S $@

# Does not link Burrow: it reaches Burrow through the tweak it loads.
$(IOS_BUILD)/%/substrate-tests: tests/substrate_tests.c $(HEADERS) tests/ios.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) $(CFLAGS) tests/substrate_tests.c -o $@ -lobjc
	$(LDID) -Stests/ios.entitlements $@

# The tweak loader. It finds the jailbreak root, and the tweak directory in
# it, when it starts (src/jbroot.h).
$(IOS_BUILD)/%/BurrowLoader.dylib: src/loader.c src/jbroot.c $(HEADERS)
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -fvisibility=hidden $(CFLAGS) -dynamiclib \
		-install_name @rpath/BurrowLoader.dylib src/loader.c src/jbroot.c -o $@ -framework CoreFoundation -lobjc
	$(LDID) -S $@

$(IOS_BUILD)/%/loader/loader-tests: $(LOADER_TEST_SOURCES) $(HEADERS)
	LDID="$(LDID)" scripts/build-loader-tests.sh $(IOS_BUILD)/$*/loader ios $(IOS_CC) -arch $* -mios-version-min=15.0

# burrowd and burrowctl: Objective-C, never loaded into other processes. Both
# read the system's crash reports, so they run outside any sandbox
# (daemon/burrowd.entitlements).
$(IOS_BUILD)/%/burrowd: daemon/burrowd.m $(SERVICE) $(SERVICE_HEADERS) daemon/burrowd.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -fobjc-arc -Isafemode -Idaemon $(CFLAGS) \
		daemon/burrowd.m $(SERVICE) -o $@ -framework Foundation
	$(LDID) -Sdaemon/burrowd.entitlements $@

$(IOS_BUILD)/%/burrowctl: daemon/burrowctl.m $(SERVICE) $(SERVICE_HEADERS) daemon/burrowd.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -fobjc-arc -Isafemode -Idaemon $(CFLAGS) \
		daemon/burrowctl.m $(SERVICE) -o $@ -framework Foundation
	$(LDID) -Sdaemon/burrowd.entitlements $@

# The crash probe for checking burrowd on a device (see the probe's source).
$(IOS_BUILD)/%/burrow-crash-probe: tests/safemode/probe/probe.c tests/ios.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) $(CFLAGS) tests/safemode/probe/probe.c -o $@
	$(LDID) -Stests/ios.entitlements $@

$(IOS_BUILD)/%/BurrowCrashProbe.dylib: tests/safemode/crash_tweak.c
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) $(CFLAGS) -dynamiclib -DBURROW_CRASH=1 \
		-install_name @rpath/BurrowCrashProbe.dylib tests/safemode/crash_tweak.c -o $@ -lobjc
	$(LDID) -S $@

# The SpringBoard probe for checking Safe Mode in SpringBoard on a device
# (see the probe tweak's source).
$(IOS_BUILD)/%/burrow-springboard-crash: tests/safemode/springboard/arm.c tests/ios.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) $(CFLAGS) tests/safemode/springboard/arm.c -o $@
	$(LDID) -Stests/ios.entitlements $@

$(IOS_BUILD)/%/BurrowSpringBoardProbe.dylib: tests/safemode/springboard/probe_tweak.c
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) $(CFLAGS) -dynamiclib \
		-install_name @rpath/BurrowSpringBoardProbe.dylib tests/safemode/springboard/probe_tweak.c -o $@
	$(LDID) -S $@

# The scenario benchmark for the device (see docs/scenarios.md).
$(IOS_BUILD)/%/scenarios/burrow-scenarios: $(SCENARIO_SOURCES)
	LDID="$(LDID)" scripts/build-scenarios.sh $(IOS_BUILD)/$*/scenarios ios $(IOS_CC) -arch $* -mios-version-min=15.0

# The same three for RootHide: they find the hidden root from where they are
# installed (src/jbroot.h).
IOS_ROOTHIDE := $(BUILD)/ios-roothide

$(IOS_ROOTHIDE)/%/BurrowLoader.dylib: src/loader.c src/jbroot.c $(HEADERS)
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -DBURROW_ROOTHIDE -fvisibility=hidden $(CFLAGS) -dynamiclib \
		-install_name @rpath/BurrowLoader.dylib src/loader.c src/jbroot.c -o $@ -framework CoreFoundation -lobjc
	$(LDID) -S $@

$(IOS_ROOTHIDE)/%/burrowd: daemon/burrowd.m $(SERVICE) $(SERVICE_HEADERS) daemon/burrowd.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -DBURROW_ROOTHIDE -fobjc-arc -Isafemode -Idaemon $(CFLAGS) \
		daemon/burrowd.m $(SERVICE) -o $@ -framework Foundation
	$(LDID) -Sdaemon/burrowd.entitlements $@

$(IOS_ROOTHIDE)/%/burrowctl: daemon/burrowctl.m $(SERVICE) $(SERVICE_HEADERS) daemon/burrowd.entitlements
	mkdir -p $(@D)
	$(IOS_CC) -arch $* -mios-version-min=15.0 $(COMMON) -DBURROW_ROOTHIDE -fobjc-arc -Isafemode -Idaemon $(CFLAGS) \
		daemon/burrowctl.m $(SERVICE) -o $@ -framework Foundation
	$(LDID) -Sdaemon/burrowd.entitlements $@

# Universal binaries for the packages: every process, arm64 or arm64e, can
# load the libraries.
IOS_UNIVERSAL := $(BUILD)/ios-universal
IOS_UNIVERSAL_ROOTHIDE := $(BUILD)/ios-universal-roothide
UNIVERSAL := BurrowLoader.dylib burrowd burrowctl
PROBE := burrow-crash-probe BurrowCrashProbe.dylib burrow-springboard-crash BurrowSpringBoardProbe.dylib

$(IOS_UNIVERSAL)/%: $(IOS_BUILD)/arm64/% $(IOS_BUILD)/arm64e/%
	mkdir -p $(@D)
	lipo -create $^ -output $@

$(IOS_UNIVERSAL)/CydiaSubstrate: $(foreach arch,$(IOS_ARCHS),$(IOS_BUILD)/$(arch)/frameworks/CydiaSubstrate.framework/CydiaSubstrate)
	mkdir -p $(@D)
	lipo -create $^ -output $@

# Every binary of the scenario benchmark, for arm64 and arm64e; the
# packages list is copied.
$(IOS_UNIVERSAL)/scenarios/burrow-scenarios: $(foreach arch,$(IOS_ARCHS),$(IOS_BUILD)/$(arch)/scenarios/burrow-scenarios)
	rm -rf $(@D)
	cd $(IOS_BUILD)/arm64/scenarios && find . -type f | while read -r file; do \
		mkdir -p "$(CURDIR)/$(@D)/$$(dirname "$$file")" || exit 1; \
		case "$$file" in \
		*.plist | *.txt) cp "$$file" "$(CURDIR)/$(@D)/$$file" ;; \
		*) lipo -create "$$file" "$(CURDIR)/$(IOS_BUILD)/arm64e/scenarios/$$file" \
			-output "$(CURDIR)/$(@D)/$$file" ;; \
		esac || exit 1; \
	done

$(IOS_UNIVERSAL_ROOTHIDE)/%: $(IOS_ROOTHIDE)/arm64/% $(IOS_ROOTHIDE)/arm64e/%
	mkdir -p $(@D)
	lipo -create $^ -output $@

# The hooking engine names no jailbreak path: both packages carry the same.
$(IOS_UNIVERSAL_ROOTHIDE)/CydiaSubstrate: $(IOS_UNIVERSAL)/CydiaSubstrate
	mkdir -p $(@D)
	cp $< $@

# Both packages: iphoneos-arm64 for rootless jailbreaks and iphoneos-arm64e
# for RootHide.
burrow-package: $(addprefix $(IOS_UNIVERSAL)/,$(UNIVERSAL) CydiaSubstrate) \
		$(addprefix $(IOS_UNIVERSAL_ROOTHIDE)/,$(UNIVERSAL) CydiaSubstrate)
	scripts/package-burrow.sh $(IOS_UNIVERSAL) $(PACKAGE_VERSION) $(BUILD)/packages rootless
	scripts/package-burrow.sh $(IOS_UNIVERSAL_ROOTHIDE) $(PACKAGE_VERSION) $(BUILD)/packages roothide

# The sample tweak, built with Theos (needs THEOS and GNU Make 4).
$(IOS_BUILD)/BurrowSampleTweak.dylib: tests/tweak/Tweak.x tests/tweak/Makefile
	mkdir -p $(@D)
	$(GNUMAKE) -C tests/tweak FINALPACKAGE=1
	cp tests/tweak/.theos/obj/BurrowSampleTweak.dylib $@

ios-tests: $(foreach arch,$(IOS_ARCHS),$(addprefix $(IOS_BUILD)/$(arch)/,$(IOS_PROGRAMS))) \
	$(IOS_BUILD)/BurrowSampleTweak.dylib $(addprefix $(IOS_UNIVERSAL)/,$(PROBE)) $(IOS_UNIVERSAL)/scenarios/burrow-scenarios

# The same test programs in both packages: rootless and RootHide.
ios-tests-package: ios-tests
	scripts/package-tests.sh $(IOS_BUILD) $(PACKAGE_VERSION) $(BUILD)/packages $(IOS_UNIVERSAL) rootless
	scripts/package-tests.sh $(IOS_BUILD) $(PACKAGE_VERSION) $(BUILD)/packages $(IOS_UNIVERSAL) roothide

clean:
	rm -rf $(BUILD)
