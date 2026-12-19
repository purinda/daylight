#!/bin/sh
# Build native dependencies for the current Mac. See Scripts/dependencies.md.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
./Scripts/prepare-host.sh
deps=$root/.build/daylight-deps
mkdir -p "$deps/downloads"

arch=$(uname -m)
case "$arch" in
    arm64|x86_64) ;;
    *) echo "Unsupported macOS architecture: $arch" >&2; exit 1 ;;
esac
stamp=$(shasum -a 256 Scripts/prepare-dependencies.sh | cut -d' ' -f1)-$arch
ready() {
    [ -f "$deps/ready" ] && [ "$(cat "$deps/ready")" = "$stamp" ] &&
        [ -f "$deps/libDaylightCore.a" ] && [ -f "$deps/include/Limelight.h" ] &&
        [ -f "$deps/include/nanors/rs.h" ] && [ -f "$deps/include/nanors/oblas_common.h" ] &&
        [ -f "$deps/include/opus_multistream.h" ] && [ -f "$deps/licenses/moonlight-common-c.txt" ]
}
if ready; then exit 0; fi

# Multiple SwiftPM scratch directories share these immutable build products.
exec 3>&2
attempts=0
until mkdir "$deps/preparing" 2>/dev/null; do
    if ready; then exit 0; fi
    attempts=$((attempts+1))
    if [ "$attempts" -gt 600 ]; then echo "Timed out waiting for $deps/preparing" >&2; exit 1; fi
    sleep 1
done
finish() {
    status=$?
    rmdir "$deps/preparing"
    if [ "$status" != 0 ]; then tail -30 "$deps/build.log" >&3; fi
}
trap finish EXIT
if ready; then exit 0; fi
rm -f "$deps/ready"
echo "Preparing static streaming dependencies for $arch (log at $deps/build.log)"
exec > "$deps/build.log" 2>&1

fetch() {
    repository=$1 revision=$2 checksum=$3 destination=$4
    archive=$deps/downloads/$revision.tar.gz
    if [ ! -f "$archive" ]; then
        curl --fail --location --silent --show-error --retry 3 --proto '=https' --connect-timeout 20 \
            "https://codeload.github.com/$repository/tar.gz/$revision" -o "$archive.part"
        mv "$archive.part" "$archive"
    fi
    if [ "$(shasum -a 256 < "$archive" | cut -d' ' -f1)" != "$checksum" ]; then
        echo "Checksum mismatch for $archive" >&2
        rm -f "$archive"
        exit 1
    fi
    mkdir -p "$destination"
    tar -xzf "$archive" --strip-components 1 -C "$destination"
}

work=$deps/work
rm -rf "$work"
mkdir -p "$work" "$deps/include" "$deps/licenses"
cd "$work"
fetch moonlight-stream/moonlight-common-c bf0fe07b3df9b1250c9627bbebe18c30c7b5118b \
    1a306aa099a5bca740cb5425f86a13295a5b942f83689e8f4d6b086e8b1db17a core
fetch cgutman/enet dc2b340ad5014bdda041b331a118410569475e04 \
    17b1fef4fd1f0d391fc44a4b88bedcf029fb0278e0f98cb8223d13f5b6f31a85 core/enet
fetch sleepybishop/nanors 5438d0e7a3740edd3986b3d844a0988113bfa228 \
    401a2d9b4547608cf4bf627077ee954d05cc1dade593c1b673845413309e4a00 core/nanors
fetch libexpat/libexpat R_2_11_0 \
    4b85df712560046e50a272887c0d558ad0c58528dd49fd40cae3630993d4e813 libexpat
opus_version=1.6.1
fetch xiph/opus "v$opus_version" \
    bf0b97ec7a65890b8db90ef94c4d6c18de12584c3085031953a10986f5917745 opus

fetch openssl/openssl openssl-4.1.1 \
    70c2ff20924032ca78f1fb312dcc80f85e7c20c9c8f034a1b1be1a0fa65fb723 openssl

export MACOSX_DEPLOYMENT_TARGET=14.0
# An installed libcrypto may require a newer macOS than Daylight supports.
# Build only the static crypto archive. No modules, system config or installation.
(
    cd openssl
    # OpenSSL embeds CFLAGS in the library, including any source path maps.
    unset CFLAGS
    perl Configure "darwin64-$arch-cc" no-shared no-tests no-module no-dso \
        no-autoload-config no-filenames -O3 -mmacosx-version-min=14.0
    make -j"${CMAKE_BUILD_PARALLEL_LEVEL:-8}" build_generated
    make -j"${CMAKE_BUILD_PARALLEL_LEVEL:-8}" libcrypto.a
)

build() {
    src=$1 out=$2
    shift 2
    cmake -S "$src" -B "$out" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
        "-DCMAKE_C_FLAGS=-ffile-prefix-map=\"$work\"=." \
        -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_INSTALL_PREFIX="$work/prefix" "$@"
    cmake --build "$out" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-6}"
}

build libexpat/expat expat-build -DEXPAT_BUILD_TESTS=OFF -DEXPAT_BUILD_TOOLS=OFF \
    -DEXPAT_BUILD_DOCS=OFF -DEXPAT_BUILD_EXAMPLES=OFF
cmake --install expat-build
build core core-build -DOPENSSL_INCLUDE_DIR="$work/openssl/include" -DOPENSSL_CRYPTO_LIBRARY="$work/openssl/libcrypto.a" \
    -DEXPAT_INCLUDE_DIR="$work/prefix/include" -DEXPAT_LIBRARY="$work/prefix/lib/libexpat.a"
build opus opus-build -DOPUS_PACKAGE_VERSION="$opus_version"

cp core/src/Limelight.h "$deps/include/"
mkdir -p "$deps/include/enet" "$deps/include/nanors"
cp core/nanors/rs.h core/nanors/deps/obl/oblas_common.h "$deps/include/nanors/"
cp core/enet/include/enet/*.h "$deps/include/enet/"
cp opus/include/*.h "$deps/include/"
cp core/LICENSE.txt "$deps/licenses/moonlight-common-c.txt"
cp core/enet/LICENSE "$deps/licenses/enet.txt"
cp core/nanors/LICENSE "$deps/licenses/nanors.txt"
cp opus/COPYING "$deps/licenses/opus.txt"
cp opus/LICENSE_PLEASE_READ.txt "$deps/licenses/opus-patents.txt"
cp libexpat/expat/COPYING "$deps/licenses/expat.txt"
cp openssl/LICENSE.txt "$deps/licenses/openssl.txt"
xcrun libtool -static -no_warning_for_no_symbols -o libDaylightCore.a core-build/libmoonlight-common-c.a \
    core-build/enet/libenet.a prefix/lib/libexpat.a opus-build/libopus.a openssl/libcrypto.a
mv libDaylightCore.a "$deps/"
cd "$deps"
rm -rf "$work"
echo "$stamp" > "$deps/ready"
