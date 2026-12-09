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

log "Patch zero-common for FPS stability and battery life"
python3 - <<'PY' || exit 1
from pathlib import Path

def patch(path, replacements):
    p = Path(path)
    text = p.read_text()
    for old, new in replacements:
        assert old in text, f"Missing expected pattern in {path}: {old!r}"
        text = text.replace(old, new, 1)
    p.write_text(text)
    print(f"patched {path}")

# 1. Set SurfaceFlinger VSync phase offsets (keep WITH_DEXPREOPT=false: Oreo host dex2oat SIGABRTs on modern runner kernels)
patch("device/samsung/zero-common/BoardConfigCommon.mk", [
    (
        "NUM_FRAMEBUFFER_SURFACE_BUFFERS := 3",
        "NUM_FRAMEBUFFER_SURFACE_BUFFERS := 3\n"
        "VSYNC_EVENT_PHASE_OFFSET_NS := 2000000\n"
        "SF_VSYNC_EVENT_PHASE_OFFSET_NS := 6000000",
    ),
])

# 2. Disable 24/7 logcatd disk logging and use speed-profile dex2oat
patch("device/samsung/zero-common/zero-common.prop", [
    ("dalvik.vm.dex2oat-filter=speed", "dalvik.vm.dex2oat-filter=speed-profile"),
    ("logd.logpersistd=logcatd", "#logd.logpersistd=logcatd"),
    ("logd.logpersistd.enable=true", "logd.logpersistd.enable=false"),
])

# 3. Restrict background cpusets to LITTLE (A53) cores to prevent battery drain & thermal throttling
patch("device/samsung/zero-common/ramdisk/init.power.rc", [
    (
        '    write /dev/cpuset/foreground/cpus          "0-7"\n'
        '    write /dev/cpuset/foreground/boost/cpus    "0-7"\n'
        '    write /dev/cpuset/background/cpus          "0-7"\n'
        '    write /dev/cpuset/system-background/cpus   "0-7"\n'
        '    write /dev/cpuset/top-app/cpus             "0-7"',
        '    write /dev/cpuset/foreground/cpus          "0-7"\n'
        '    write /dev/cpuset/foreground/boost/cpus    "4-7"\n'
        '    write /dev/cpuset/background/cpus          "0-1"\n'
        '    write /dev/cpuset/system-background/cpus   "0-3"\n'
        '    write /dev/cpuset/top-app/cpus             "0-7"',
    ),
])

# 4. Disable kgdb / fiq_debugger on boot (interferes with deep sleep)
patch("device/samsung/zero-common/ramdisk/init.samsungexynos7420.rc", [
    (
        "    write /sys/module/kgdboc/parameters/kgdboc ttyFIQ1\n"
        "    write /sys/module/fiq_debugger/parameters/kgdb_enable 1",
        "    # disabled for battery life (deep sleep)\n"
        "    #write /sys/module/kgdboc/parameters/kgdboc ttyFIQ1\n"
        "    #write /sys/module/fiq_debugger/parameters/kgdb_enable 1",
    ),
])

# 5. Tune Power HAL profiles: enable screen_off cpusets & power-efficient workqueues,
#    restore screen-on cpusets, and use tuned interactive governor on balanced profile
patch("device/samsung/zero-common/hardware/power/profiles.xml", [
    (
        "\t\t<cpusets>\n\t\t\t<enabled>false</enabled>",
        "\t\t<cpusets>\n\t\t\t<enabled>true</enabled>",
    ),
    (
        "\t\t<kernel>\n\t\t\t<enabled>false</enabled>\n\t\t\t<pewq>true</pewq>",
        "\t\t<kernel>\n\t\t\t<enabled>true</enabled>\n\t\t\t<pewq>true</pewq>",
    ),
    (
        '\t<power_save extends="screen_off">\n\t\t<enabled>true</enabled>',
        '\t<power_save extends="screen_off">\n\t\t<enabled>true</enabled>\n'
        '\t\t<cpusets>\n'
        '\t\t\t<enabled>true</enabled>\n'
        '\t\t\t<default>0-7</default>\n'
        '\t\t\t<foreground>0-7</foreground>\n'
        '\t\t\t<foreground_boost>4-7</foreground_boost>\n'
        '\t\t\t<background>0-1</background>\n'
        '\t\t\t<system_background>0-3</system_background>\n'
        '\t\t\t<top_app>0-7</top_app>\n'
        '\t\t</cpusets>',
    ),
    (
        '\t<balanced extends="bias_power_save">\n'
        '\t\t<enabled>true</enabled>\n'
        '\t\t<cpu>\n'
        '\t\t\t<enabled>true</enabled>\n'
        '\t\t\t<apollo>\n'
        '\t\t\t\t<freq_boost>1500000</freq_boost>\n'
        '\t\t\t</apollo>\n'
        '\t\t\t<atlas>\n'
        '\t\t\t\t<freq_boost>0</freq_boost>\n'
        '\t\t\t</atlas>\n'
        '\t\t</cpu>\n'
        '\t\t<hmp>\n'
        '\t\t\t<semiboost>true</semiboost>\n'
        '\t\t</hmp>\n'
        '\t\t<gpu>\n'
        '\t\t\t<highspeed>\n'
        '\t\t\t\t<freq>700</freq>\n'
        '\t\t\t</highspeed>\n'
        '\t\t</gpu>\n'
        '\t</balanced>',
        '\t<balanced extends="bias_power_save">\n'
        '\t\t<enabled>true</enabled>\n'
        '\t\t<cpu>\n'
        '\t\t\t<enabled>true</enabled>\n'
        '\t\t\t<apollo>\n'
        '\t\t\t\t<governor>interactive</governor>\n'
        '\t\t\t\t<freq_min>400000</freq_min>\n'
        '\t\t\t\t<freq_hispeed>900000</freq_hispeed>\n'
        '\t\t\t\t<freq_boost>0</freq_boost>\n'
        '\t\t\t\t<governor_data>\n'
        '\t\t\t\t\t<param_index>0</param_index>\n'
        '\t\t\t\t\t<above_hispeed_delay>19000</above_hispeed_delay>\n'
        '\t\t\t\t\t<boost>0</boost>\n'
        '\t\t\t\t\t<boostpulse_duration>40000</boostpulse_duration>\n'
        '\t\t\t\t\t<enforced_mode>0</enforced_mode>\n'
        '\t\t\t\t\t<go_hispeed_load>85</go_hispeed_load>\n'
        '\t\t\t\t\t<io_is_busy>0</io_is_busy>\n'
        '\t\t\t\t\t<min_sample_time>40000</min_sample_time>\n'
        '\t\t\t\t\t<mode>0</mode>\n'
        '\t\t\t\t\t<target_loads>75</target_loads>\n'
        '\t\t\t\t\t<timer_rate>20000</timer_rate>\n'
        '\t\t\t\t\t<timer_slack>20000</timer_slack>\n'
        '\t\t\t\t\t<single_cluster0_min_freq>0</single_cluster0_min_freq>\n'
        '\t\t\t\t\t<single_enter_load>200</single_enter_load>\n'
        '\t\t\t\t\t<single_enter_time>160000</single_enter_time>\n'
        '\t\t\t\t\t<single_exit_load>90</single_exit_load>\n'
        '\t\t\t\t\t<single_exit_time>80000</single_exit_time>\n'
        '\t\t\t\t\t<multi_cluster0_min_freq>0</multi_cluster0_min_freq>\n'
        '\t\t\t\t\t<multi_enter_load>800</multi_enter_load>\n'
        '\t\t\t\t\t<multi_enter_time>80000</multi_enter_time>\n'
        '\t\t\t\t\t<multi_exit_load>360</multi_exit_load>\n'
        '\t\t\t\t\t<multi_exit_time>320000</multi_exit_time>\n'
        '\t\t\t\t</governor_data>\n'
        '\t\t\t</apollo>\n'
        '\t\t\t<atlas>\n'
        '\t\t\t\t<governor>interactive</governor>\n'
        '\t\t\t\t<freq_min>400000</freq_min>\n'
        '\t\t\t\t<freq_hispeed>1000000</freq_hispeed>\n'
        '\t\t\t\t<freq_boost>0</freq_boost>\n'
        '\t\t\t\t<governor_data>\n'
        '\t\t\t\t\t<param_index>0</param_index>\n'
        '\t\t\t\t\t<above_hispeed_delay>59000 1300000:39000 1700000:19000</above_hispeed_delay>\n'
        '\t\t\t\t\t<boost>0</boost>\n'
        '\t\t\t\t\t<boostpulse_duration>40000</boostpulse_duration>\n'
        '\t\t\t\t\t<enforced_mode>0</enforced_mode>\n'
        '\t\t\t\t\t<go_hispeed_load>89</go_hispeed_load>\n'
        '\t\t\t\t\t<io_is_busy>0</io_is_busy>\n'
        '\t\t\t\t\t<min_sample_time>40000</min_sample_time>\n'
        '\t\t\t\t\t<mode>0</mode>\n'
        '\t\t\t\t\t<target_loads>65 1500000:75</target_loads>\n'
        '\t\t\t\t\t<timer_rate>20000</timer_rate>\n'
        '\t\t\t\t\t<timer_slack>20000</timer_slack>\n'
        '\t\t\t\t\t<single_cluster0_min_freq>800000</single_cluster0_min_freq>\n'
        '\t\t\t\t\t<single_enter_load>95</single_enter_load>\n'
        '\t\t\t\t\t<single_enter_time>199000</single_enter_time>\n'
        '\t\t\t\t\t<single_exit_load>60</single_exit_load>\n'
        '\t\t\t\t\t<single_exit_time>99000</single_exit_time>\n'
        '\t\t\t\t\t<multi_cluster0_min_freq>1200000</multi_cluster0_min_freq>\n'
        '\t\t\t\t\t<multi_enter_load>360</multi_enter_load>\n'
        '\t\t\t\t\t<multi_enter_time>79000</multi_enter_time>\n'
        '\t\t\t\t\t<multi_exit_load>240</multi_exit_load>\n'
        '\t\t\t\t\t<multi_exit_time>299000</multi_exit_time>\n'
        '\t\t\t\t</governor_data>\n'
        '\t\t\t</atlas>\n'
        '\t\t</cpu>\n'
        '\t\t<hmp>\n'
        '\t\t\t<semiboost>false</semiboost>\n'
        '\t\t</hmp>\n'
        '\t\t<gpu>\n'
        '\t\t\t<highspeed>\n'
        '\t\t\t\t<freq>600</freq>\n'
        '\t\t\t\t<load>85</load>\n'
        '\t\t\t</highspeed>\n'
        '\t\t</gpu>\n'
        '\t</balanced>',
    ),
])
PY
end

log "Default window/transition animation scales to 0.5x (snappier, less visible jank)"
python3 - <<'PY' || exit 1
from pathlib import Path
# 8.1 DatabaseHelper.loadDefaultAnimationSettings() reads these on a fresh data wipe; stock = 100%.
# shortcut: animator_duration_scale untouched (8.1 has no XML default for it; needs a Java patch)
p = Path("device/samsung/zero-common/overlay/frameworks/base/packages/SettingsProvider/res/values/defaults.xml")
t = p.read_text()
assert "</resources>" in t and "def_window_animation_scale" not in t
t = t.replace("</resources>",
    '    <fraction name="def_window_animation_scale">50%</fraction>\n'
    '    <fraction name="def_window_transition_scale">50%</fraction>\n'
    "</resources>", 1)
p.write_text(t)
print("patched", p)
PY
end

export USE_CCACHE=1 CCACHE_DIR=/work/ccache CCACHE_EXEC=/usr/bin/ccache
# compilers are re-downloaded every run (new mtime), so the default mtime check made every lookup a miss
export CCACHE_COMPILERCHECK=content
# compressed cache: less /work disk, and the saved tarball stays under the 10 GB GitHub cache limit
export CCACHE_COMPRESS=1
# host-side debug ART (libartd/dex2oatd for linux x86/x86_64) is only for ART developers and eats many GB of debug info
export ART_BUILD_HOST_DEBUG=false
ccache -M 7G >/dev/null; ccache -c >/dev/null; ccache -s | head -5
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
    if [ "$avail" -lt 3 ]; then  # leaves room for final OTA zip packaging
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
if [ "$rc" != 0 ]; then grep -n -B 2 -A 25 "FAILED:" /work/build.log | tail -n 100; grep -n -i -E "error|failed" /work/build-tail.log | tail -40; tail -5 /work/build-tail.log; df -h /work; exit "$rc"; fi

# TeamNexus builds libexynosscaler.so from an old libscaler.cpp that lacks exynos_sc_set_csc_property,
# which zero-common's libcsc.so blob needs -> camera HAL dlopen fails -> every camera app crashes.
# Swap the proven-working blob (extracted from BiggdaddyQC7EdgeRomV1.1.zip, md5 97275fb162383f0e92fbc9954fa7de32
# for lib/) into the staged system tree and re-package. Staging-file overwrite + otapackage re-run keeps the
# normal module install path untouched; make sees the newer mtime and does not re-copy the stub.
# shortcut: Nougat blob instead of Samsung's Oreo drop (not publicly available); upgrade = re-extract via
# device/samsung/zeroltespr/extract-files.sh on a stock device.
log "Swap camera scaler blob + re-package"
ST=out/target/product/zeroltespr/system
if [ -f "$ST/lib/libexynosscaler.so" ]; then
  cp /repo/camera-blobs/lib/libexynosscaler.so "$ST/lib/libexynosscaler.so"
  if [ -f "$ST/lib64/libexynosscaler.so" ]; then
    cp /repo/camera-blobs/lib64/libexynosscaler.so "$ST/lib64/libexynosscaler.so"
  fi
  ls -la "$ST/lib/libexynosscaler.so" "$ST/lib64/libexynosscaler.so" 2>/dev/null
  timeout "${BUILD_MINUTES}m" make otapackage -j"$(nproc)" 2>&1 | TZ=UTC-7 ts "%H:%M:%S" > /work/repackage.log
  rc2=${PIPESTATUS[0]}
  tail -n 30 /work/repackage.log
  if [ "$rc2" != 0 ]; then echo "::error::otapackage re-run failed (rc=$rc2)"; exit "$rc2"; fi
else
  echo "::warning:: $ST/lib/libexynosscaler.so not found - camera blob swap skipped"
fi

mkdir -p /repo/out && cp out/target/product/zeroltespr/*.zip* /repo/out/ && ls -la /repo/out
