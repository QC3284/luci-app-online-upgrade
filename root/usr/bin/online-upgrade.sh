#!/bin/sh
# online-upgrade: check/download/flash firmware from a per-device OTA manifest.
# The manifest is published by openwrt-actions at the fixed ota-channel release.
set -u

TMP_DIR=${ONLINE_UPGRADE_TMP:-/tmp}
STATUS="$TMP_DIR/online-upgrade-status"
LOG="$TMP_DIR/online-upgrade.log"
TMP_FW="$TMP_DIR/firmware.bin"
PART="$TMP_FW.part"
LOCK="$TMP_DIR/online-upgrade.download.lock"
BUILD_INFO=${ONLINE_UPGRADE_BUILD_INFO:-/etc/firmware-build-info}
REPO=${ONLINE_UPGRADE_REPO:-}
DEVICE=${ONLINE_UPGRADE_DEVICE:-}
CURL=${ONLINE_UPGRADE_CURL:-curl}
SYSUPGRADE=${ONLINE_UPGRADE_SYSUPGRADE:-/sbin/sysupgrade}
JSONFILTER=${ONLINE_UPGRADE_JSONFILTER:-jsonfilter}
MANIFEST=${ONLINE_UPGRADE_MANIFEST:-}
FLASH_DELAY=${ONLINE_UPGRADE_FLASH_DELAY:-2}
SELF=$0

manifest=
m_tag=
m_run=
m_ts=
m_image=
m_url=
m_sha=
m_size=
err_code=1
err_msg='检查更新失败'

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null || true
}

write_status() {
  printf 'state=%s\npercent=%s\nmessage=%s\n' "$1" "$2" "$3" > "$STATUS.tmp" 2>/dev/null || return 0
  mv "$STATUS.tmp" "$STATUS" 2>/dev/null || true
}

progress_json() {
  p_state=idle
  p_percent=0
  p_message=''
  if [ -r "$STATUS" ]; then
    while IFS='=' read -r key value; do
      case "$key" in
        state) p_state=$value ;;
        percent) p_percent=$value ;;
        message) p_message=$value ;;
      esac
    done < "$STATUS"
  fi
  case "$p_percent" in ''|*[!0-9]*) p_percent=0 ;; esac
  printf '{"ok":true,"state":"%s","percent":%s,"message":"%s"}\n' "$p_state" "$p_percent" "$p_message"
}

error_json() {
  printf '{"ok":false,"code":%s,"update":false,"message":"%s","latest":{}}\n' "$1" "$2"
}

is_digits() {
  case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

detect_device() {
  d=''
  if [ -r /etc/board.json ]; then
    d=$("$JSONFILTER" -e '@.model.id' < /etc/board.json 2>/dev/null | tr ' ,/' '___' | tr 'A-Z' 'a-z')
  fi
  if [ -z "$d" ] && [ -r /proc/device-tree/compatible ]; then
    d=$(tr '\0' '\n' < /proc/device-tree/compatible 2>/dev/null | head -1 | tr ' ,/' '___' | tr 'A-Z' 'a-z')
  fi
  printf '%s' "$d"
}

init_settings() {
  if [ -z "$REPO" ] && command -v uci >/dev/null 2>&1; then
    REPO=$(uci -q get online-upgrade.settings.repo 2>/dev/null)
  fi
  [ -n "$REPO" ] || REPO='QC3284/immortalwrt-actions'
  # 仓库已从 openwrt-actions 改名为 immortalwrt-actions；旧 UCI 配置继续可用。
  [ "$REPO" = 'QC3284/openwrt-actions' ] && REPO='QC3284/immortalwrt-actions'
  if [ -z "$DEVICE" ] && command -v uci >/dev/null 2>&1; then
    DEVICE=$(uci -q get online-upgrade.settings.device 2>/dev/null)
  fi
  [ -n "$DEVICE" ] || DEVICE=$(detect_device)
  case "$DEVICE" in ''|*[!a-z0-9_-]*)
    echo '无法识别设备型号' >&2
    return 1
  esac
}

json_field() {
  "$JSONFILTER" -i "$1" -e "@.$2" 2>/dev/null
}

load_manifest() {
  err_code=1
  err_msg='检查更新失败'
  if [ -n "$MANIFEST" ]; then
    if [ ! -r "$MANIFEST" ]; then
      err_msg='无法读取更新清单'
      return 1
    fi
    manifest=$MANIFEST
  else
    manifest="$TMP_DIR/manifest-$DEVICE.json"
    url="https://github.com/$REPO/releases/download/ota-channel/manifest-$DEVICE.json"
    log "GET $url"
    if ! "$CURL" -fsSL --connect-timeout 8 --max-time 15 -o "$manifest" "$url" >> "$LOG" 2>&1; then
      err_msg='无法获取更新清单'
      return 1
    fi
  fi
  schema=$(json_field "$manifest" schema)
  m_device=$(json_field "$manifest" device)
  m_tag=$(json_field "$manifest" tag)
  m_run=$(json_field "$manifest" run_id)
  m_ts=$(json_field "$manifest" build_ts)
  m_image=$(json_field "$manifest" image)
  m_url=$(json_field "$manifest" url)
  m_sha=$(json_field "$manifest" sha256)
  m_size=$(json_field "$manifest" size)
  err_code=2
  err_msg='更新清单无效'
  [ "$schema" = '1' ] || return 2
  [ "$m_device" = "$DEVICE" ] || return 2
  case "$m_tag" in ''|*[!a-z0-9._-]*) return 2 ;; esac
  is_digits "$m_run" || return 2
  case "$m_ts" in ''|*[!0-9]*) return 2 ;; esac
  [ "${#m_ts}" -ge 12 ] || return 2
  case "$m_image" in ''|*[!A-Za-z0-9._+-]*) return 2 ;; esac
  case "$m_url" in *[!A-Za-z0-9._:/+-]*) return 2 ;; esac
  case "$m_url" in "https://github.com/$REPO/releases/download/$m_tag/$m_image") ;; *) return 2 ;; esac
  case "$m_sha" in ''|*[!a-f0-9]*) return 2 ;; esac
  [ "${#m_sha}" -eq 64 ] || return 2
  is_digits "$m_size" || return 2
  [ "$m_size" -gt 0 ] 2>/dev/null || return 2
  case "$m_tag" in "$DEVICE"-*) ;; *) return 2 ;; esac
  case "$m_tag" in *-"$m_run") ;; *) return 2 ;; esac
  case "$m_tag" in *-"$m_ts"-*) ;; *) return 2 ;; esac
  return 0
}

do_check() {
  init_settings || { error_json 3 '无法识别设备型号'; return 0; }
  if [ ! -r "$BUILD_INFO" ]; then
    error_json 3 '无法读取当前固件构建信息'
    return 0
  fi
  cur_device=$(awk 'NR==1 {print $1; exit}' "$BUILD_INFO" 2>/dev/null)
  # build-info 的时间戳是 14 位（含秒），manifest 的 build_ts 是 12 位（到分钟）；
  # 比较前统一截到 12 位，否则没有 run_id 的旧固件会永远比较失败。
  cur_ts=$(awk 'NR==1 {print substr($2, 1, 12); exit}' "$BUILD_INFO" 2>/dev/null)
  cur_run=$(awk 'NR==1 {print $3; exit}' "$BUILD_INFO" 2>/dev/null)
  case "$cur_run" in ''|*[!A-Za-z0-9._-]*) cur_run='' ;; esac
  if [ -n "$cur_device" ] && [ "$cur_device" != "$DEVICE" ]; then
    error_json 3 '当前固件设备与配置不匹配'
    return 0
  fi
  is_digits "$cur_ts" && [ "${#cur_ts}" -eq 12 ] || { error_json 3 '当前固件构建信息不完整'; return 0; }
  if ! load_manifest; then
    error_json "$err_code" "$err_msg"
    return 0
  fi
  update=0
  if is_digits "$cur_run"; then
    if [ "$m_run" -gt "$cur_run" ]; then update=1; fi
  elif [ "$m_ts" -gt "$cur_ts" ]; then
    update=1
  fi
  if [ "$update" -eq 1 ]; then message='发现新固件'; else message='已是最新版本'; fi
  latest=$(printf '{"tag":"%s","run_id":%s,"build_ts":"%s","image":"%s","url":"%s","sha256":"%s","size":%s}' "$m_tag" "$m_run" "$m_ts" "$m_image" "$m_url" "$m_sha" "$m_size")
  current=$(printf '{"device":"%s","build_ts":"%s","run_id":"%s"}' "$DEVICE" "$cur_ts" "$cur_run")
  printf '{"ok":true,"code":0,"update":%s,"message":"%s","current":%s,"latest":%s}\n' \
    "$([ "$update" -eq 1 ] && echo true || echo false)" "$message" "$current" "$latest"
}

fail_download() {
  rm -f "$PART"
  write_status failed 0 "$2"
  error_json "$1" "$2"
  exit 1
}

cleanup_lock() {
  rm -rf "$LOCK" 2>/dev/null || true
}

do_download() {
  init_settings || { error_json 3 '无法识别设备型号'; exit 1; }
  if ! mkdir "$LOCK" 2>/dev/null; then
    error_json 4 '已有下载任务正在进行'
    exit 1
  fi
  trap cleanup_lock EXIT INT TERM HUP
  if ! load_manifest; then
    write_status failed 0 "$err_msg"
    error_json "$err_code" "$err_msg"
    exit 1
  fi
  if [ -s "$TMP_FW" ]; then
    rm -f "$TMP_FW"
  fi
  rm -f "$PART" "$TMP_DIR/curl.done"
  write_status downloading 0 '正在下载固件'
  (
    while [ ! -f "$TMP_DIR/curl.done" ]; do
      if [ -f "$PART" ]; then
        got=$(wc -c < "$PART" 2>/dev/null || echo 0)
        pct=$((got * 100 / m_size))
        [ "$pct" -ge 100 ] && pct=99
        write_status downloading "$pct" '正在下载固件'
      fi
      sleep 1
    done
  ) &
  watch_pid=$!
  "$CURL" -fL --connect-timeout 10 --max-time 1800 --retry 2 -o "$PART" "$m_url" >> "$LOG" 2>&1
  rc=$?
  touch "$TMP_DIR/curl.done" 2>/dev/null || true
  wait "$watch_pid" 2>/dev/null || true
  rm -f "$TMP_DIR/curl.done"
  if [ "$rc" -ne 0 ] || [ ! -s "$PART" ]; then
    fail_download 1 '固件下载失败'
  fi
  got_size=$(wc -c < "$PART" 2>/dev/null || echo 0)
  if [ "$got_size" != "$m_size" ]; then
    fail_download 2 '固件大小校验失败'
  fi
  got_sha=$(sha256sum "$PART" 2>/dev/null | awk '{print $1}')
  if [ "$got_sha" != "$m_sha" ]; then
    fail_download 2 '固件校验失败'
  fi
  if ! "$SYSUPGRADE" -T "$PART" >> "$LOG" 2>&1; then
    fail_download 2 '固件格式校验失败'
  fi
  mv "$PART" "$TMP_FW" || fail_download 1 '保存固件失败'
  write_status 'done' 100 '固件已下载并校验'
  progress_json
}

do_flash() {
  keep=1
  case "${1:-}" in
    --keep) keep=1 ;;
    --no-keep) keep=0 ;;
    '') keep=1 ;;
    *) error_json 2 '未知参数'; exit 1 ;;
  esac
  init_settings || { error_json 3 '无法识别设备型号'; exit 1; }
  if [ ! -s "$TMP_FW" ]; then
    error_json 3 '固件文件不存在，请先下载'
    exit 1
  fi
  if ! "$SYSUPGRADE" -T "$TMP_FW" >> "$LOG" 2>&1; then
    error_json 2 '固件格式校验失败'
    exit 1
  fi
  write_status rebooting 100 '正在重启并刷写固件'
  if [ "$keep" -eq 1 ]; then
    if command -v setsid >/dev/null 2>&1; then
      setsid sh -c 'sleep "$1"; shift; exec "$@"' sh "$FLASH_DELAY" "$SYSUPGRADE" "$TMP_FW" >> "$LOG" 2>&1 &
    else
      sh -c 'sleep "$1"; shift; exec "$@"' sh "$FLASH_DELAY" "$SYSUPGRADE" "$TMP_FW" >> "$LOG" 2>&1 &
    fi
  else
    if command -v setsid >/dev/null 2>&1; then
      setsid sh -c 'sleep "$1"; shift; exec "$@"' sh "$FLASH_DELAY" "$SYSUPGRADE" -n "$TMP_FW" >> "$LOG" 2>&1 &
    else
      sh -c 'sleep "$1"; shift; exec "$@"' sh "$FLASH_DELAY" "$SYSUPGRADE" -n "$TMP_FW" >> "$LOG" 2>&1 &
    fi
  fi
  printf '{"ok":true,"state":"rebooting"}\n'
}

do_background() {
  cmd=${1:-}
  [ "$cmd" = 'download' ] || { error_json 2 '不支持的后台任务'; exit 1; }
  shift
  mkdir -p "$TMP_DIR" 2>/dev/null || true
  # 在返回给 UI 之前先落一个 downloading 状态，避免轮询读到上一次的 done
  # 而把旧固件当作本次下载结果直接刷写。
  if [ -d "$LOCK" ]; then
    error_json 4 '已有下载任务正在进行'
    exit 1
  fi
  write_status downloading 0 '正在启动下载'
  : >> "$LOG" 2>/dev/null || true
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$SELF" "$cmd" "$@" >> "$LOG" 2>&1 &
  else
    sh "$SELF" "$cmd" "$@" >> "$LOG" 2>&1 &
  fi
  printf '{"ok":true}\n'
}

case "${1:-}" in
  check) do_check ;;
  download) do_download ;;
  progress) progress_json ;;
  flash) shift; do_flash "${1:-}" ;;
  background) shift; do_background "$@" ;;
  *)
    echo '用法: online-upgrade.sh {check|download|progress|flash [--keep|--no-keep]|background download}' >&2
    exit 1
    ;;
esac
