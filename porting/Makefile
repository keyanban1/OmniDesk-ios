DEVICE_ONLY ?= 0

ifeq ($(DEVICE_ONLY),1)
IOS_CMAKE_TARGETS = iphoneos/arm64:OS64
OPENSSL_TARGETS = ios-cross-arm64
else
IOS_CMAKE_TARGETS = iphoneos/arm64:OS64 iphonesimulator/arm64:SIMULATORARM64 iphonesimulator/x86_64:SIMULATOR64
OPENSSL_TARGETS = ios-sim-cross-x86_64 ios-sim-cross-arm64 ios-cross-arm64
endif

.PHONY: all scrcpy-config mkdir-output adb-mobile libsdl ffmpeg vncclient freerdp openssl scrcpy scrcpy-server tsnet-forwarder server-diff

all: adb-mobile openssl libsdl ffmpeg vncclient freerdp scrcpy tsnet-forwarder

scrcpy-config:
	cd ../scrcpy && PKG_CONFIG_PATH=$$PWD/../porting/libs/lib/pkgconfig:$$PKG_CONFIG_PATH \
		meson setup x --reconfigure --buildtype=release --strip -Db_lto=true -Dusb=false -Dcompile_server=false || \
	(cd ../scrcpy && PKG_CONFIG_PATH=$$PWD/../porting/libs/lib/pkgconfig:$$PKG_CONFIG_PATH \
		meson setup x --buildtype=release --strip -Db_lto=true -Dusb=false -Dcompile_server=false)

mkdir-output:
	mkdir -pv libs/iphoneos/arm64 libs/iphonesimulator/arm64 libs/iphonesimulator/x86_64 libs/include

adb-mobile: mkdir-output
	make -C ../external/adb-mobile
	cp -av ../external/adb-mobile/output/iphoneos/arm64/libadb-full.a ./libs/iphoneos/arm64
ifneq ($(DEVICE_ONLY),1)
	cp -av ../external/adb-mobile/output/iphonesimulator/arm64/libadb-full.a ./libs/iphonesimulator/arm64
	cp -av ../external/adb-mobile/output/iphonesimulator/x86_64/libadb-full.a ./libs/iphonesimulator/x86_64
endif
	cp -av ../external/adb-mobile/output/include/adb_public.h ./libs/include

libsdl: mkdir-output
	DEVICE_ONLY=$(DEVICE_ONLY) OUTPUT=libs bash ./scripts/make-libsdl.sh

ffmpeg: mkdir-output
	DEVICE_ONLY=$(DEVICE_ONLY) OUTPUT=libs bash ./scripts/make-ffmpeg.sh

vncclient: mkdir-output
	for target in $(IOS_CMAKE_TARGETS); do \
		target=$$target output_dir=./libs bash scripts/make-vncclient.sh; \
	done

freerdp: mkdir-output
	for target in $(IOS_CMAKE_TARGETS); do \
		target=$$target output_dir=./libs bash scripts/make-freerdp.sh; \
	done

openssl: mkdir-output
	cd ../external/OpenSSL-for-iPhone && \
		./build-libssl.sh --disable-bitcode --targets="$(OPENSSL_TARGETS)" && \
		cp -av ./bin/iPhoneOS*-arm64.sdk/lib/*.a ../../porting/libs/iphoneos/arm64; \
	if [ "$(DEVICE_ONLY)" != "1" ]; then \
		cd ../external/OpenSSL-for-iPhone && \
		cp -av ./bin/iPhoneSimulator*-x86_64.sdk/lib/*.a ../../porting/libs/iphonesimulator/x86_64 && \
		cp -av ./bin/iPhoneSimulator*-arm64.sdk/lib/*.a ../../porting/libs/iphonesimulator/arm64; \
	fi
	cp -av ../external/OpenSSL-for-iPhone/include/openssl ./libs/include

scrcpy: scrcpy-config mkdir-output
	for target in $(IOS_CMAKE_TARGETS); do \
		target=$$target output_dir=./libs bash scripts/make-scrcpy.sh; \
	done
	cp -v include/*.h ./libs/include

scrcpy-server:
	set -x && \
	export SCRCPY_VERSION=4.0 && \
	export ANDROID_SDK_ROOT=~/Library/Android/sdk && \
	export JAVA_HOME="/opt/homebrew/opt/openjdk@17" && \
	export PATH="$$JAVA_HOME/bin:$$PATH" && \
	cd server && rm -rf scrcpy-* && \
	curl -o scrcpy.zip -L https://github.com/Genymobile/scrcpy/archive/refs/tags/v$$SCRCPY_VERSION.zip && \
	unzip scrcpy.zip && find src -name "*.java" -exec cp -v {} scrcpy-$$SCRCPY_VERSION/server/{} \; && \
	cd scrcpy-$$SCRCPY_VERSION && \
	meson setup x --buildtype=release --strip -Db_lto=true -Dcompile_app=false -Dcompile_server=true && \
	sed -ibak 's/exit/echo/g' server/scripts/build-wrapper.sh && \
	ninja -Cx -v && \
	find . -type f -name "scrcpy-server" -exec cp -v {} ../../../scrcpy-app/ADBClient/scrcpy-server \;

tsnet-forwarder: mkdir-output
	cd libtsnet && \
		make build-iphoneos-arm64 && \
		if [ "$(DEVICE_ONLY)" != "1" ]; then \
			make build-iphonesimulator-arm64 && \
			make build-iphonesimulator-x86_64; \
		fi && \
		echo "✅ Build libtsnet-forwarder finished!"
	cd libtsnet/build && \
		find . -name "*.a" -exec cp -v {} ../../libs/{} \; && \
		find include -name "*.h" -exec cp -v {} ../../libs/{} \;

server-diff:
	bash ./scripts/server-diff.sh
