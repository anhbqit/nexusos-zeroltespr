#!/bin/bash
# Runs inside an ubuntu:18.04 container (Oreo's toolchain expects an old host). /work is the big disk.
set -o pipefail  # no -u: build/envsetup.sh uses unset variables
TARGET="${TARGET:-lineage_zeroltespr-userdebug}"
BUILD_MINUTES="${BUILD_MINUTES:-270}"
export DEBIAN_FRONTEND=noninteractive LC_ALL=C USER=root
log() { echo "::group::[$(TZ=UTC-7 date +%H:%M)] $*"; }
end() { echo "::endgroup::"; }

log "Install host packages"
for i in 1 2 3 4 5; do apt-get update -qq && break; echo "apt update failed (try $i), retrying"; rm -rf /var/lib/apt/lists/*; sleep 20; done
mkdir -p /work/apt-cache/partial
# apt cache on the big disk: the runner root disk is sometimes nearly full
apt-get install -y -qq -o dir::cache::archives=/work/apt-cache bc bison build-essential ccache curl flex g++-multilib gcc-multilib git gnupg gperf \
  imagemagick lib32ncurses5-dev lib32readline-dev lib32z1-dev liblz4-tool libncurses5 libncurses5-dev \
  libsdl1.2-dev libssl-dev libxml2 libxml2-utils lzop pngcrush rsync schedtool squashfs-tools xsltproc \
  zip zlib1g-dev openjdk-8-jdk python python3 unzip git-lfs moreutils >/dev/null || exit 1
git lfs install --system >/dev/null 2>&1 || true  # chromium-webview prebuilts are stored in Git LFS
# Jack (Oreo's Java compiler server) talks TLSv1, which newer OpenJDK 8 updates disable
sed -i -e 's/TLSv1\.1, //g' -e 's/TLSv1, //g' /etc/java-8-openjdk/security/java.security
grep -n -A1 '^jdk.tls.disabledAlgorithms' /etc/java-8-openjdk/security/java.security
export JACK_SERVER_VM_ARGUMENTS="-Dfile.encoding=UTF-8 -XX:+TieredCompilation -Xmx6g"
# Run #23 died with "No Jack server running" at 82% (the server process vanished mid-build).
# Without the server every Jack call is its own JVM: slower, but nothing long-lived can die.
export JACK_SERVER=false JACK_REPOSITORY=/work/src/prebuilts/sdk/tools/jacks \
  JACK_MAIN_COMMAND="java -Djava.io.tmpdir=/tmp -Dfile.encoding=UTF-8 -XX:+TieredCompilation -Xmx4g"
touch "$HOME/.jack-settings"  # the jack client aborts if this file is missing, even without a server
curl -sSL https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo && chmod +x /usr/local/bin/repo
git config --global user.name builder; git config --global user.email builder@localhost
git config --global color.ui false
end

mkdir -p /work/src && cd /work/src
log "Sync NexusOS 8.1 (TeamNexus/android nx-8.1) + zeroltespr repos"
repo init -q -u https://github.com/TeamNexus/android.git -b nx-8.1 --depth=1 --no-clone-bundle --git-lfs -g default,-infra,-darwin,-mips || exit 1
mkdir -p .repo/local_manifests && cp /repo/local_manifests/*.xml .repo/local_manifests/
repo sync -c -j8 --no-tags --no-clone-bundle --optimized-fetch --force-sync -q || { echo "::error::repo sync failed"; exit 1; }
end

log "Pin LineageOS repos to 2018-08-22 (TeamNexus' last LineageOS merge)"
# Later LineageOS 15.1 security merges break against TeamNexus' frozen forks.
# --first-parent keeps the LineageOS mainline (GitHub's commit list also walks merged AOSP side branches).
repo forall -j8 -c '
  case "$REPO_PROJECT" in LineageOS/*) ;; *) exit 0;; esac
  case "$REPO_PROJECT" in *chromium-webview*) exit 0;; esac
  git fetch -q --shallow-since=2017-10-01 "$REPO_REMOTE" "$REPO_RREV" 2>/dev/null || { echo "PIN-FETCH-FAIL $REPO_PATH"; exit 0; }
  c=$(git rev-list --first-parent -1 --before=2018-08-23 FETCH_HEAD)
  # a mainline walk can still land in a merged upstream tree (e.g. openssh V_8_0_P1) with no Android build files
  if [ -n "$c" ] && { git cat-file -e HEAD:Android.mk 2>/dev/null || git cat-file -e HEAD:Android.bp 2>/dev/null; } \
     && ! { git cat-file -e "$c:Android.mk" 2>/dev/null || git cat-file -e "$c:Android.bp" 2>/dev/null; }; then
    echo "PIN-SKIP-NOT-ANDROID $REPO_PATH"; exit 0
  fi
  if [ -n "$c" ]; then git checkout -q "$c" && echo "pinned $REPO_PATH $(git log -1 --format=%cd --date=short)"; else echo "PIN-NONE $REPO_PATH"; fi
' | sort > /work/pins.log
grep -c '^pinned' /work/pins.log; grep -v '^pinned' /work/pins.log
grep -E ' (system/bt|system/sepolicy|device/lineage/sepolicy) ' /work/pins.log
df -h /work | tail -1
# The 99 GB volume cannot hold sources + git objects + out/ (~50 GB). The build only needs the checked-out files,
# so drop the git object stores (~20 GB). Re-runs re-sync from scratch anyway.
rm -rf .repo/projects .repo/project-objects
find . -path ./out -prune -o -name .git -prune -exec rm -rf {} + 2>/dev/null
# emulator-only prebuilts, never used for a device build
rm -rf prebuilts/android-emulator prebuilts/qemu-kernel prebuilts/clang/host/darwin-x86 prebuilts/gcc/darwin-x86
# V8 debug info makes libpac.so.debug so big that objcopy gets OOM-killed and the disk fills ~20 GB in minutes
echo 'LOCAL_CFLAGS += -g0  # appended by build.sh' >> external/v8/Android.v8common.mk
df -h /work | tail -1
end

export USE_CCACHE=1 CCACHE_DIR=/work/ccache CCACHE_EXEC=/usr/bin/ccache
# compilers are re-downloaded every run (new mtime), so the default mtime check made every lookup a miss
export CCACHE_COMPILERCHECK=content
# compressed cache: less /work disk, and the saved tarball stays under the 10 GB GitHub cache limit
export CCACHE_COMPRESS=1
# host-side debug ART (libartd/dex2oatd for linux x86/x86_64) is only for ART developers and eats many GB of debug info
export ART_BUILD_HOST_DEBUG=false
ccache -M 12G >/dev/null; ccache -s | head -5
log "Build $TARGET"
source build/envsetup.sh
lunch "$TARGET" || exit 1
# shortcut: cap the build so the job can save ccache before GitHub's 6 h limit; re-run to continue.
# mka is a shell function; timeout needs a real binary, so call make directly
# Disk guard: log progress every 5 min; below 12 GB free, show the biggest dirs and stop the build cleanly
# (a full disk kills the log and ccache save, so a run would leave nothing behind).
(
  while sleep 60; do  # 1 min: #21/#25 died within one 5-min gap
    avail=$(df --output=avail -BG /work | tail -1 | tr -dc 0-9)
    echo "[disk $(TZ=UTC-7 date +%H:%M)] ${avail}G free, mem $(free -g | awk '/Mem/{m=$3"/"$2"G"} /Swap/{w=$3"/"$2"G"} END{print m" swap "w}') | $(tail -c 2000 /work/build.log 2>/dev/null | grep -a -E '^[0-9:]+ \[ *[0-9]+% ' | tail -1 | cut -c1-180)"
    [ "$(free -g | awk '/Mem/{print $3}')" -ge 10 ] && ps -eo rss=,args= --sort=-rss | head -4 | cut -c1-160
    if [ "$avail" -lt 6 ]; then  # #30: guard at 12 GB fired at 99% with 8 GB left; final packaging needs ~3-4 GB
      echo "::warning::Disk guard: ${avail}G free, stopping build"
      du -xh --max-depth=2 /work /tmp /root 2>/dev/null | sort -h | tail -25
      du -xh --max-depth=5 /work/src/out 2>/dev/null | sort -h | tail -40
      touch /work/disk-guard; pkill -TERM -f soong_ui; pkill -TERM ninja; break
    fi
  done
) &
guard=$!
rm -f /work/disk-guard
# timestamp every build line in Vietnam time (POSIX TZ "UTC-7" = UTC+7, works without tzdata)
timeout "${BUILD_MINUTES}m" make bacon -j"$(nproc)" 2>&1 | TZ=UTC-7 ts "%H:%M:%S" > /work/build.log
rc=${PIPESTATUS[0]}
kill "$guard" 2>/dev/null
tail -n 400 /work/build.log > /work/build-tail.log
end
ccache -s | head -8
cp /work/build-tail.log /repo/ 2>/dev/null
if [ -e /work/disk-guard ]; then echo "::error::Stopped by disk guard (see du output above)"; tail -5 /work/build-tail.log; exit 1; fi
if [ "$rc" = 124 ]; then echo "::warning::Time cap hit - ccache saved, run the workflow again to continue"; exit 0; fi
if [ "$rc" != 0 ]; then grep -n -i -E "error|failed" /work/build-tail.log | tail -40; tail -5 /work/build-tail.log; df -h /work; exit "$rc"; fi
mkdir -p /repo/out && cp out/target/product/zeroltespr/*.zip* /repo/out/ && ls -la /repo/out
