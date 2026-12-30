# Sourced by build-macos.sh. Upstream v1.9.5, pinned to the commit behind the tag.
WHISPER_REVISION=d1be6fde11ac6e0407606b4e42fe72d34add8037

whisper_cache_key() {
  {
    printf '%s\n' "$WHISPER_REVISION" "$MIN_MACOS" "$(uname -m)"
    xcodebuild -version
    xcrun --sdk macosx --show-sdk-build-version
    xcrun clang --version
    cmake --version
    shasum -a 256 < "$ROOT/scripts/whisper-build.sh"
  } | shasum -a 256 | awk '{print $1}'
}

whisper_manifest() (
  cd "$1" || exit 1
  [[ -x build/bin/whisper-cli ]] || exit 1
  LC_ALL=C shasum -a 256 source/LICENSE build/bin/whisper-cli build/bin/*.dylib
)

prepare_whisper() {
  local id cache
  id="$(whisper_cache_key)"
  cache="$ROOT/.build/whisper-$id"
  WHISPER_SRC="$cache/source"
  WHISPER_BUILD="$cache/build"
  if [[ -e "$cache" ]]; then
    if [[ -f "$cache/checksums" ]] && whisper_manifest "$cache" | cmp -s "$cache/checksums" -; then return 0; fi
    echo "error: incomplete or modified whisper cache. Move it aside and rebuild: $cache" >&2
    return 1
  fi
  mkdir "$cache"
  git init -q "$WHISPER_SRC"
  git -C "$WHISPER_SRC" fetch --quiet --depth 1 https://github.com/ggml-org/whisper.cpp "$WHISPER_REVISION"
  git -C "$WHISPER_SRC" checkout -q --detach FETCH_HEAD
  [[ "$(git -C "$WHISPER_SRC" rev-parse HEAD)" == "$WHISPER_REVISION" ]] || {
    echo "error: whisper revision mismatch" >&2
    return 1
  }
  cmake -S "$WHISPER_SRC" -B "$WHISPER_BUILD" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
    -DWHISPER_COREML=1 -DWHISPER_COREML_ALLOW_FALLBACK=1 -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS" \
    -DCMAKE_OSX_ARCHITECTURES="$(uname -m)" -DWHISPER_SDL2=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF >/dev/null
  cmake --build "$WHISPER_BUILD" --config Release --target whisper-cli -j "$(sysctl -n hw.ncpu)"
  whisper_manifest "$cache" > "$cache/checksums.tmp"
  mv "$cache/checksums.tmp" "$cache/checksums"
}
