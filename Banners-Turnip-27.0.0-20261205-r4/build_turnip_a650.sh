#!/bin/bash -e
#
# build_turnip_a650.sh - Turnip build tuned for ONE device: Adreno 650 (Snapdragon 870, Black Shark 4S).
#
# Based on build_turnip_perf.sh. Differences:
#   1. Mesa is pinned to the commit in mesa_hash.txt (r4 = aef7195d4f...), not main HEAD.
#   2. CPU tuning for the Kryo 585 cores of the SD870 (Cortex-A77 / A55 family): -mcpu=cortex-a77.
#   3. Compiler flags go into the meson CROSS FILE (host machine), not only into env CFLAGS. Meson can
#      ignore env CFLAGS for the Android target when cross compiling, so this makes sure they land.
#   4. ThinLTO via meson (b_lto / b_lto_mode=thin), switchable with A650_LTO=0.
#
# What this does NOT do: it does not remove A7xx/A8xx code paths or change how the GPU is driven.
# The GPU-side code path for A650 is the same a6xx code every Turnip build uses. Gains come from the
# pinned Mesa commit plus CPU-side codegen; measure it, do not assume it.
#
# Env knobs:  MESA_COMMIT (default: mesa_hash.txt)   A650_LTO=1|0 (default 1)   A650_CPU (default cortex-a77)

green='\033[0;32m'
red='\033[0;31m'
nocolor='\033[0m'
deps="git meson ninja patchelf unzip curl pip flex bison zip glslang glslangValidator"
repo="$(cd "$(dirname "$0")" && pwd)"
workdir="$repo/turnip_workdir"
ndkver="android-ndk-r29"
ndk="$workdir/$ndkver/toolchains/llvm/prebuilt/linux-x86_64/bin"
sdkver="34"
mesasrc="https://gitlab.freedesktop.org/mesa/mesa"
srcfolder="mesa"

MESA_COMMIT="${MESA_COMMIT:-$(tr -d '[:space:]' < "$repo/mesa_hash.txt")}"
A650_LTO="${A650_LTO:-1}"
A650_CPU="${A650_CPU:-cortex-a77}"
BUILD_VERSION="${BUILD_VERSION:-27.0.0}"

run_all(){
	echo -e "${green}====== Turnip A650 build, Mesa ${MESA_COMMIT} (LTO=${A650_LTO}, cpu=${A650_CPU}) ======${nocolor}"
	check_deps
	prepare_workdir
	build_lib_for_android
}

check_deps(){
	for d in $deps; do
		if command -v "$d" >/dev/null 2>&1; then
			echo -e "$green - $d found $nocolor"
		else
			echo -e "$red - $d not found $nocolor"; deps_missing=1
		fi
	done
	[ "$deps_missing" == "1" ] && { echo "Install the missing dependencies first." ; exit 1; }
	pip install mako &> /dev/null || pip install --break-system-packages mako &> /dev/null || true
}

prepare_workdir(){
	mkdir -p "$workdir" && cd "$workdir"

	if [ "${SKIP_SOURCE_DOWNLOAD}" = "1" ] && [ -d "$srcfolder/.git" ]; then
		echo "Reusing existing NDK + Mesa source, resetting tree..."
		git -C "$srcfolder" checkout .
		return
	fi

	echo "Downloading android-ndk..."
	curl -sL "https://dl.google.com/android/repository/${ndkver}-linux.zip" --output "${ndkver}-linux.zip"
	unzip -q "${ndkver}-linux.zip"

	echo "Fetching Mesa ${MESA_COMMIT}..."
	rm -rf "$srcfolder"
	git init -q "$srcfolder"
	git -C "$srcfolder" remote add origin "$mesasrc"
	git -C "$srcfolder" fetch --depth=1 origin "$MESA_COMMIT"
	git -C "$srcfolder" checkout -q FETCH_HEAD
	[ "$(git -C "$srcfolder" rev-parse HEAD)" = "$MESA_COMMIT" ] \
		|| { echo -e "${red}Checked-out commit does not match ${MESA_COMMIT}${nocolor}"; exit 1; }
}

build_lib_for_android(){
	cd "$workdir/$srcfolder"

	# Same common step every leg of the repo runs (for A6xx/A7xx it applies no patches, only asserts).
	bash "$repo/patches/common/apply_common.sh" . || { echo -e "${red}patches/common did not apply, aborting!${nocolor}"; exit 1; }

	# NDK r29 compatibility fixes (same as the repo's other build scripts).
	sed -i 's/typedef const native_handle_t\* buffer_handle_t;/typedef void\* buffer_handle_t;/g' include/android_stub/cutils/native_handle.h || true
	sed -i 's/, hnd->handle/, (void \*)hnd->handle/g' src/util/u_gralloc/u_gralloc_fallback.c || true
	sed -i -E 's/([a-z_]+)->handle->/((const native_handle_t *)\1->handle)->/g' src/vulkan/runtime/vk_android.c || true

	mkdir -p "$workdir/bin"
	ln -sf "$ndk/clang" "$workdir/bin/cc"
	ln -sf "$ndk/clang++" "$workdir/bin/c++"
	export PATH="$workdir/bin:$ndk:$PATH"
	export CC=clang CXX=clang++ AR=llvm-ar RANLIB=llvm-ranlib STRIP=llvm-strip OBJDUMP=llvm-objdump OBJCOPY=llvm-objcopy

	GITHASH=$(git rev-parse --short HEAD)

	_warn="'-Wno-error','-Wno-deprecated-declarations','-Wno-incompatible-pointer-types-discards-qualifiers','-Wno-incompatible-pointer-types'"
	_tune="'-D__ANDROID__','-O3','-fno-plt','-mcpu=${A650_CPU}'"

	cat <<EOF >"android-aarch64.txt"
[binaries]
ar = '$ndk/llvm-ar'
c = ['ccache', '$ndk/aarch64-linux-android$sdkver-clang']
cpp = ['ccache', '$ndk/aarch64-linux-android$sdkver-clang++', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '$ndk/ld.lld'
cpp_ld = '$ndk/ld.lld'
strip = '$ndk/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$ndk/pkg-config', '/usr/bin/pkg-config']

[built-in options]
c_args = [${_tune},${_warn}]
cpp_args = [${_tune},${_warn}]
c_link_args = ['-fuse-ld=lld']
cpp_link_args = ['-fuse-ld=lld']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

	cat <<EOF >"native.txt"
[build_machine]
c = ['ccache', 'clang']
cpp = ['ccache', 'clang++']
ar = 'llvm-ar'
strip = 'llvm-strip'
c_ld = 'ld.lld'
cpp_ld = 'ld.lld'
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF

	_lto=()
	[ "$A650_LTO" = "1" ] && _lto=(-Db_lto=true -Db_lto_mode=thin)

	meson setup build-android-aarch64 \
		--cross-file "android-aarch64.txt" \
		--native-file "native.txt" \
		--prefix /tmp/turnip-a650 \
		-Dbuildtype=release \
		-Db_ndebug=true \
		-Dstrip=true \
		"${_lto[@]}" \
		-Dplatforms=android \
		-Dvideo-codecs= \
		-Dandroid-stub=true \
		-Dgallium-drivers= \
		-Dvulkan-drivers=freedreno \
		-Dvulkan-beta=true \
		-Dfreedreno-kmds=kgsl \
		-Degl=disabled \
		-Dplatform-sdk-version=36 \
		-Dandroid-libbacktrace=disabled \
		--reconfigure

	ninja -C build-android-aarch64 install

	[ -f /tmp/turnip-a650/lib/libvulkan_freedreno.so ] || { echo -e "${red}Build failed!${nocolor}"; exit 1; }

	_vk_patch=$(grep '^#define VK_HEADER_VERSION ' include/vulkan/vulkan_core.h | awk '{print $3}')
	_vk_minor=$(grep 'define TU_API_VERSION' src/freedreno/vulkan/tu_device.cc | grep -oP 'VK_MAKE_VERSION\(\s*[0-9]+,\s*\K[0-9]+')
	_zip_name="Dreedxxz-Turbo-v2-r4-A650-${GITHASH}.zip"

	cd /tmp/turnip-a650/lib
	cat <<EOF >"meta.json"
{
  "schemaVersion": 1,
  "name": "Dreedxxz Turbo v2",
  "description": "Dreedxxz Turbo v2 - Mesa ${GITHASH} (v${BUILD_VERSION} r4) built for Adreno 650 / SD870: -O3, ${A650_CPU}, LTO=${A650_LTO}. KGSL.",
  "author": "custom build from The412Banner scripts",
  "packageVersion": "2",
  "vendor": "Mesa",
  "driverVersion": "Vulkan 1.${_vk_minor}.${_vk_patch}",
  "minApi": 28,
  "libraryName": "libvulkan_freedreno.so"
}
EOF
	zip -q "/tmp/${_zip_name}" libvulkan_freedreno.so meta.json
	cp "/tmp/${_zip_name}" "$workdir/"
	echo -e "${green}Done -> $workdir/${_zip_name}${nocolor}"
}

run_all
