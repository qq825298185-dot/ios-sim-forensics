#!/usr/bin/env bash
# 兼容 macOS 自带 bash 3.2（runner 预装）；不使用 bash 4+ 专属数组展开语法。
# iOS Simulator 取证探针（GitHub Actions macOS runner / 本地 macOS 通用）
# 仅依赖 Apple 原生工具链：xcrun simctl + python3（runner 预装）。
# 主路径：起 Simulator -> Safari 打开目标 URL -> 静置 -> 截图 + 一段录屏 -> 产出 manifest.json。
# 限制：simctl 无手势/键盘唤起/旋转命令；这些走可选 Appium/WDA 层（见 workflow 注释与 tool-fallback 6.6）。
set -euo pipefail

TARGET_URL="${TARGET_URL:?TARGET_URL is required, e.g. https://landonorris.com/}"
SIM_NAME="${SIM_NAME:-ForensicsiPhone}"
DEVICE_TYPE_NAME="${DEVICE_TYPE_NAME:-iPhone 16}"
RUNTIME_NAME="${RUNTIME_NAME:-iOS 18}"      # 前缀匹配：iOS 18（Xcode 配套稳定版；避开后装的 26.x 数据迁移卡顿）
RECORD_SECONDS="${RECORD_SECONDS:-20}"
WAIT_AFTER_LOAD="${WAIT_AFTER_LOAD:-4}"
ROUTES="${ROUTES:-/}"                         # 空格分隔："/ /on-track /calendar"
OUT_DIR="${OUT_DIR:-artifacts/ios_sim}"
SHUTDOWN_AFTER="${SHUTDOWN_AFTER:-1}"
VIDEO_CODEC="${VIDEO_CODEC:-h264}"

mkdir -p "$OUT_DIR"
VIDEO_PATH="$OUT_DIR/ios_sim_tour.mp4"
declare -a SHOTS=()

log() { echo "[ios_sim_probe] $*"; }
fail() { echo "[ios_sim_probe][ERROR] $*" >&2; exit 1; }

# ---------- 1. 解析可用 iOS runtime / device type，复用或创建设备，回显 UDID ----------
# 选型逻辑放临时 py 文件，避免在命令替换里内嵌 heredoc（macOS 自带 bash 3.2 解析脆弱）。
SELECTOR_PY="$(mktemp -t simselect).py"
cat > "$SELECTOR_PY" <<'PY'
import json, subprocess, sys

sim_name, runtime_pref, dt_pref = sys.argv[1], sys.argv[2], sys.argv[3]

def list_json(sub):
    return json.loads(subprocess.check_output(["xcrun", "simctl", "list", sub, "-j"]))

# runtime
runtimes = [r for r in list_json("runtimes")["runtimes"] if r.get("isAvailable", True)]
pref = [r for r in runtimes if r["name"].startswith(runtime_pref)] or \
       [r for r in runtimes if "iOS" in r["name"]]
if not pref:
    sys.exit("No available iOS simulator runtime")
pref.sort(key=lambda r: [int(x) for x in r["version"].split(".")], reverse=True)
runtime_id = pref[0]["identifier"]

# device type
dts = list_json("devicetypes")["devicetypes"]
dt = [d for d in dts if dt_pref.lower() in d["name"].lower()] or \
     [d for d in dts if "iPhone" in d["name"]]
if not dt:
    sys.exit("No available iPhone device type")
dt_id = dt[0]["identifier"]

# 复用同名设备，否则创建
devs = list_json("devices")["devices"]
existing = None
for _os, items in devs.items():
    for d in items:
        if d.get("name") == sim_name and d.get("isAvailable", True):
            existing = d
            break
    if existing:
        break
if existing:
    udid = existing["udid"]
else:
    udid = subprocess.check_output(
        ["xcrun", "simctl", "create", sim_name, dt_id, runtime_id], text=True
    ).strip()

print(runtime_id, dt_id, udid)
PY

if ! SELECTOR_OUT="$(python3 "$SELECTOR_PY" "$SIM_NAME" "$RUNTIME_NAME" "$DEVICE_TYPE_NAME")"; then
  rm -f "$SELECTOR_PY"
  echo "[ios_sim_probe][diag] available runtimes:" >&2
  xcrun simctl list runtimes available >&2 || true
  echo "[ios_sim_probe][diag] available devices:" >&2
  xcrun simctl list devices available >&2 || true
  fail "设备/runtime 解析或创建失败"
fi
rm -f "$SELECTOR_PY"
read -r RUNTIME_ID DT_ID UDID <<<"$SELECTOR_OUT"

log "Runtime=$RUNTIME_ID DeviceType=$DT_ID UDID=$UDID"

# ---------- 2. 启动设备并等待系统真正就绪 ----------
# macOS 自带无 timeout 命令；用 python3 子进程包一层超时，避免单条 simctl 在未就绪设备上永久挂起。
run_timed() {
  local seconds="$1"; shift
  python3 - "$seconds" "$@" <<'PY'
import subprocess, sys
secs = int(sys.argv[1]); args = sys.argv[2:]
p = subprocess.Popen(args)
try:
    p.wait(timeout=secs)
    sys.exit(p.returncode)
except subprocess.TimeoutExpired:
    p.kill(); sys.exit(124)
PY
}

log "Booting simulator..."
xcrun simctl boot "$UDID" 2>/dev/null || true
export UDID

# iOS 26.x 新模拟器首 boot 会跑数据迁移（可达数分钟）；simctl state=Booted 不等于用户态服务就绪。
# bootstatus 阻塞到启动进入终端状态；迁移失败(非零退出)也不阻断：SpringBoard 通常仍可截图。
log "Waiting bootstatus (system services ready)..."
if ! run_timed 300 xcrun simctl bootstatus "$UDID"; then
  log "[diag] bootstatus 非零退出（可能是数据迁移告警/超时），继续尝试采集"
fi

# 预热 Safari 到前台：headless runner 上 Safari 未在前台时 openurl 易返回 code 60、截图阻塞
log "Pre-warming Safari..."
run_timed 20 xcrun simctl launch "$UDID" com.apple.mobilesafari || log "[diag] Safari 预热启动失败，继续"
sleep 3

# 录屏后台任务（trap 保证正常停止，避免 mp4 损坏）
RECORD_PID=""
cleanup() {
    if [ -n "$RECORD_PID" ]; then
        kill -INT "$RECORD_PID" 2>/dev/null || true
        sleep 1
        kill -9 "$RECORD_PID" 2>/dev/null || true
        wait "$RECORD_PID" 2>/dev/null || true
    fi
    if [ "$SHUTDOWN_AFTER" = "1" ]; then
        xcrun simctl shutdown "$UDID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ---------- 3. 启动录屏 ----------
log "Starting recordVideo ($RECORD_SECONDS s, codec=$VIDEO_CODEC)..."
xcrun simctl io "$UDID" recordVideo --codec "$VIDEO_CODEC" "$VIDEO_PATH" &
RECORD_PID=$!

# ---------- 4. 逐路由打开 + 截图 ----------
slug() { echo "$1" | sed -e 's#^/##' -e 's#/#__#g' -e 's#^$#index#'; }

for route in $ROUTES; do
    url="${TARGET_URL%/}${route}"
    log "openurl $url"
    run_timed 45 xcrun simctl openurl "$UDID" "$url" || log "[diag] openurl 超时或失败: $url"
    sleep "$WAIT_AFTER_LOAD"
    shot="$OUT_DIR/$(slug "$route").png"
    ok=0
    for n in 1 2 3; do
        if run_timed 30 xcrun simctl io "$UDID" screenshot "$shot"; then ok=1; break; fi
        log "[diag] screenshot 第 $n 次失败: $shot"
        sleep 2
    done
    if [ "$ok" = "1" ]; then
        SHOTS+=("$shot")
        log "captured $shot"
    else
        log "[diag] screenshot 重试均失败: $shot"
    fi
done

# 录屏跑满设定时长后正常停止
log "Waiting record duration..."
sleep "$RECORD_SECONDS"
kill -INT "$RECORD_PID" 2>/dev/null || true
sleep 3
kill -9 "$RECORD_PID" 2>/dev/null || true
wait "$RECORD_PID" 2>/dev/null || true
RECORD_PID=""

# ---------- 5. 产出 manifest.json ----------
python3 - "$OUT_DIR" "$UDID" "$RUNTIME_ID" "$TARGET_URL" "$ROUTES" "${SHOTS[@]}" <<'PY'
import json, os, sys, datetime

out_dir, udid, runtime_id, target_url, routes = sys.argv[1:6]
shots = sys.argv[6:]

manifest = {
    "captured_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
    "channel": "github-actions-macos-runner / iOS Simulator (Apple native simctl)",
    "device": {"udid": udid, "runtime": runtime_id, "kind": "simulator"},
    "input": "touch",
    "target_url": target_url,
    "routes": routes.split(),
    "screenshots": [os.path.relpath(s, out_dir) for s in shots],
    "video": os.path.relpath(os.path.join(out_dir, "ios_sim_tour.mp4"), out_dir),
    "limitations": [
        "Simulator 非真机：CPU/内存、触控精度、传感器与真机独有怪癖不测。",
        "simctl 无手势命令：tap/swipe/缩捏/边缘返回需 Appium/WDA 或 idb 注入。",
        "simctl 不能唤起系统键盘：输入框聚焦与系统键盘需 Appium/WDA 操作。",
        "simctl 无旋转命令：横屏方向需 WDA setOrientation 或 Simulator GUI。",
        "Runner 网络仅可达公网；本机 localhost 原型需推送到仓库 artifact 或公网隧道。",
    ],
}
with open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, ensure_ascii=False, indent=2)
print("manifest.json written")
PY

log "Done. Artifacts in $OUT_DIR"
