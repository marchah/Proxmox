#!/usr/bin/env bash
# Build the llama.cpp that nemochonk-llama.service runs: a llama.cpp commit plus the open pull
# request that adds `-sm tensor` for NemoChonk (ggml-org/llama.cpp#35165). Runs INSIDE CT 125 as
# `agent`, needs no GPU, and starts or stops nothing. It refuses to overwrite an installed build.
#
#   ./build-nemochonk-llama.sh
#
# The merge exists in no public repository. Its author, dates and message are fixed here, so the
# same two commits give the same merge commit (7be0fafc2), which names the installed folder. For
# another version, set BASE_COMMIT, PR_COMMIT and MERGE_DATE, and leave EXPECT_COMMIT empty.
set -Eeuo pipefail

BASE_COMMIT="${BASE_COMMIT:-868803eb50d0c014f8c68a6ab94a877e90920416}"   # llama.cpp master, 2026-12-23
PR_COMMIT="${PR_COMMIT:-43f8f2373dbcd1e88c16b4e306927987cb1f3420}"       # pull request 35165
MERGE_DATE="${MERGE_DATE:-2026-12-23T10:40:08-05:00}"
EXPECT_COMMIT="${EXPECT_COMMIT-7be0fafc26aba07d27abca7115f6de4c9939b9f7}"
REPO="${REPO:-https://github.com/ggml-org/llama.cpp}"
WORK="${WORK:-$HOME/nemochonk-llama-build}"
PREFIX="${PREFIX:-/opt}"
ROCM="${ROCM:-/opt/rocm/core-10.2}"
JOBS="${JOBS:-24}"

die() { echo "error: $*" >&2; exit 1; }
[ -x "$ROCM/lib/llvm/bin/clang++" ] || die "no ROCm at $ROCM"
[ -e "$ROCM/lib/librccl.so.1" ] || die "no RCCL in $ROCM: the build exchanges data between the cards through it"
bitcode=""
for d in "$ROCM/lib/llvm/amdgcn/bitcode" "$ROCM/amdgcn/bitcode"; do
  if [ -d "$d" ]; then bitcode="$d"; break; fi
done
[ -n "$bitcode" ] || die "no device bitcode in $ROCM"

mkdir -p "$WORK"
src="$WORK/src"
[ -d "$src/.git" ] || git init -q "$src"
cd "$src"
git fetch -q --depth 200 "$REPO" "$BASE_COMMIT"
git fetch -q --depth 200 "$REPO" "$PR_COMMIT"
git merge-base "$BASE_COMMIT" "$PR_COMMIT" >/dev/null || die "the two commits share no history at this depth"
git checkout -q --detach "$BASE_COMMIT"
GIT_AUTHOR_DATE="$MERGE_DATE" GIT_COMMITTER_DATE="$MERGE_DATE" \
  git -c user.name=nc-trial -c user.email=nc-trial@localhost -c commit.gpgsign=false \
  merge -q --no-ff -m "Merge branch 'pr35165' into nc2" "$PR_COMMIT"
commit="$(git rev-parse HEAD)"
[ -z "$EXPECT_COMMIT" ] || [ "$commit" = "$EXPECT_COMMIT" ] || die "merged to $commit, expected $EXPECT_COMMIT"
dest="$PREFIX/llamacpp-nc-${commit:0:9}"
[ ! -e "$dest" ] || die "$dest exists already"

build="$WORK/build-${commit:0:9}"
export ROCM_PATH="$ROCM" HIP_PATH="$ROCM" HIP_PLATFORM=amd
# BUILD_RPATH_USE_ORIGIN: the programs find their own libraries beside them, wherever they are copied.
cmake -S . -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DGGML_HIP=ON -DGPU_TARGETS=gfx1030 \
  -DGGML_HIP_RCCL=ON -DLLAMA_CURL=OFF -DCMAKE_BUILD_RPATH_USE_ORIGIN=ON \
  -DCMAKE_HIP_COMPILER="$ROCM/lib/llvm/bin/clang++" -DCMAKE_PREFIX_PATH="$ROCM" \
  -DCMAKE_HIP_FLAGS="--rocm-path=$ROCM --rocm-device-lib-path=$bitcode" \
  -DCMAKE_EXE_LINKER_FLAGS="-Wl,-rpath,$ROCM/lib -Wl,--disable-new-dtags"
nice -n 19 cmake --build "$build" -j "$JOBS" --target llama-server llama-bench

# Check a copy before it gets its final name.
stage="$WORK/stage-${commit:0:9}"
rm -rf "$stage"
mkdir "$stage"
cp -a "$build"/bin/llama-server "$build"/bin/llama-bench "$build"/bin/*.so* "$stage/"
libs="$(ldd "$stage/llama-server")"
if grep -q 'not found' <<<"$libs"; then die "a library is missing: $(grep 'not found' <<<"$libs")"; fi
if grep -F "$build" <<<"$libs"; then die "a library still resolves to the build folder"; fi
grep -q 'librccl' <<<"$libs" || die "llama-server does not load RCCL"
(
  cd "$stage"
  echo "llama.cpp for NemoChonk, built $(date '+%F %T %Z') by build-nemochonk-llama.sh"
  echo "source: $commit = $BASE_COMMIT + pull request 35165 at $PR_COMMIT"
  echo "build: HIP gfx1030, ROCm $ROCM, GGML_HIP_RCCL=ON, LLAMA_CURL=OFF, Release"
  find . -maxdepth 1 -type f ! -name SOURCE.txt -printf '%f\n' | sort | xargs sha256sum
) >"$WORK/SOURCE.txt"
mv "$WORK/SOURCE.txt" "$stage/SOURCE.txt"
if [ -w "$PREFIX" ]; then cp -a "$stage" "$dest"; else sudo cp -a "$stage" "$dest" && sudo chown -R root:root "$dest"; fi
"$dest/llama-server" --version 2>&1 | tail -2
echo "installed: $dest"
