#!/bin/bash
# 百度网盘上传值守 · RanchoNICEGUY/baidu-upload-watch
# 兼容 macOS 自带的 Bash 3.2。默认仅观察，离线分支不接触界面。
set -u
set -o pipefail

readonly INTERVAL=8 REQUIRED=3 LOSS_LIMIT=3 RETRY_LIMIT=3
offline=0
retry=0
once=0
debug=0
events=()

help_text() {
  printf '%s\n' \
    '百度网盘上传值守 · 只在终端显示状态' \
    '  ./baidu_upload_watch.sh --demo                  离线演示' \
    '  ./baidu_upload_watch.sh [--retry] --simulate 状态…   离线回放' \
    '  ./baidu_upload_watch.sh --once                  只观察一轮' \
    '  ./baidu_upload_watch.sh                         持续观察，按 Ctrl+C 停止' \
    '  ./baidu_upload_watch.sh --retry                 持续观察，最多尝试重试 3 次' \
    '离线状态见 README。--debug 等同于持续观察。旧参数 --yes 和 --dump 已停用。'
}

invalid() {
  printf '%s\n' '参数组合或回放状态无效。请使用 --help 查看用法。' >&2
  exit 2
}

while (( $# )); do
  case "$1" in
    -h|--help) (( $# == 1 && retry + once + debug == 0 )) || invalid
                help_text; exit 0 ;;
    --retry) (( retry + once + debug == 0 )) || invalid; retry=1 ;;
    --once) (( retry + once + debug == 0 )) || invalid; once=1 ;;
    --debug) (( retry + once + debug == 0 )) || invalid; debug=1 ;;
    --demo) (( $# == 1 && retry + once + debug == 0 )) || invalid
            offline=1
            events=(active paused active complete complete complete)
            break ;;
    --simulate)
      (( $# > 1 && once + debug == 0 )) || invalid
      offline=1
      shift
      for state in "$@"; do
        case "$state" in
          active|complete|paused|failed|retryable|lost|window|denied|partial|unknown|ambiguous|error)
            events+=("$state") ;;
          *) invalid ;;
        esac
      done
      break ;;
    *) invalid ;;
  esac
  shift
done

if (( offline )); then
  printf '%s\n' '离线回放 · 只处理合成信号，不接触应用。'
else
  if [[ ${OSTYPE:-} != darwin* || ! -x /usr/bin/osascript ]]; then
    printf '%s\n' '实时观察需要 macOS。可使用 --demo 离线演示。' >&2
    exit 3
  fi
  case "$0" in
    */*) root=${0%/*} ;;
    *) root=. ;;
  esac
  reader="$root/lib/upload.applescript"
  if [[ ! -f $reader || -L $reader ]]; then
    printf '%s\n' '缺少可信的界面读取脚本。请检查项目目录。' >&2
    exit 3
  fi
  if (( retry )); then
    printf '%s\n' '已选择有限重试。仅处理前台窗口中明确的单项上传失败。'
  else
    printf '%s\n' '只读观察 · 不会点击按钮。'
  fi
fi

trap 'exit 130' INT
trap 'exit 143' TERM

# UI 读取器只返回枚举值。丢弃 AppleScript 的原始错误与意外文本。
sample() {
  (( offline == 0 )) || return 1
  /usr/bin/osascript "$reader" "$1" 2>/dev/null
}

round=0
seen=0
confirm=0
missing=0
repeated=0
attempts=0

say() { printf '[%02d] %s\n' "$round" "$1"; }

# 计数以尝试为准。回执不明确立即停止，禁止用第二种点击方式补试。
request_retry() {
  local result
  if (( attempts >= RETRY_LIMIT )); then
    say '已到重试上限，请手动检查上传失败项。'
    exit 4
  fi
  attempts=$((attempts + 1))
  repeated=0
  if (( offline )); then
    say "模拟重试 $attempts/$RETRY_LIMIT"
    return 0
  fi
  if result=$(sample retry) && [[ $result == requested ]]; then
    say "已请求重试 $attempts/${RETRY_LIMIT}，等待新的上传活动。"
  else
    say '窗口、按钮或响应无法再次确认，请手动检查。停止重试。'
    exit 5
  fi
}

unavailable() {
  seen=0
  confirm=0
  repeated=0
  missing=$((missing + 1))
  say "无法确认 · $1（$missing/${LOSS_LIMIT}）"
  if (( once || missing >= LOSS_LIMIT )); then
    say '请检查网盘与传输窗口，未确认上传结果。'
    exit 3
  fi
}

observe() {
  local event=$1
  [[ $event == complete ]] || confirm=0
  [[ $event == retryable ]] || repeated=0
  case "$event" in
    active)
      missing=0
      seen=1
      say '观察到上传活动。' ;;
    complete)
      missing=0
      if (( seen == 0 )); then
        say '窗口显示全部完成，但本轮尚未见到上传活动。'
        return 0
      fi
      confirm=$((confirm + 1))
      say "窗口显示全部完成 $confirm/$REQUIRED"
      if (( confirm >= REQUIRED )); then
        say '连续观察到队列完成提示。请在网盘中核对结果。'
        exit 0
      fi ;;
    paused)
      missing=0
      seen=0
      say '上传已暂停，等待手动继续。' ;;
    failed)
      missing=0
      seen=0
      say '发现失败或冲突信号，请手动检查。' ;;
    retryable)
      missing=0
      seen=0
      if (( retry == 0 )); then
        say '存在可重试的失败项，只读模式未操作。'
      elif (( attempts >= RETRY_LIMIT )); then
        say '已到重试上限，请手动检查上传失败项。'
        exit 4
      else
        repeated=$((repeated + 1))
        if (( repeated == 2 )); then
          request_retry
        else
          say '发现单项上传失败，等待下一轮复核。'
        fi
      fi ;;
    lost)      unavailable '网盘未运行或失联' ;;
    window)    unavailable '未找到可用的传输窗口' ;;
    denied)    unavailable '未获界面读取权限' ;;
    partial)   unavailable '元素数量超限或读取不完整' ;;
    ambiguous) unavailable '存在多个候选进程或窗口' ;;
    error)     unavailable '扫描发生异常' ;;
    *)         unavailable '没有可信的上传状态' ;;
  esac
}

while :; do
  if (( offline )); then
    if (( round >= ${#events[@]} )); then
      printf '%s\n' '回放结束，尚未确认队列完成。'
      exit 1
    fi
    event=${events[$round]}
  else
    event=$(sample read) || event=error
  fi
  round=$((round + 1))
  observe "$event"
  if (( once )); then
    exit 1
  fi
  if (( !offline )); then
    /bin/sleep "$INTERVAL" || exit 3
  fi
done
