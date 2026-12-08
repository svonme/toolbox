#!/usr/bin/env bash
# 通用 Linux 前台进程管理工具；传入任意可执行文件路径，不依赖本脚本的安装目录。
# 只管理经本脚本启动并记录了 PID 的进程，适合不自行守护化的程序。
set -euo pipefail
umask 077

usage() {
  echo "用法: $0 {start|stop|status|restart} /path/to/executable [程序参数...]" >&2
  exit 2
}

[[ $# -ge 2 ]] || usage
action=$1
shift
case "$action" in start|stop|status|restart) ;; *) usage ;; esac
executable=$1
shift
if [[ "$action" == stop || "$action" == status ]] && [[ $# -ne 0 ]]; then usage; fi
[[ -f "$executable" ]] || { echo "可执行文件不存在: $executable" >&2; exit 1; }
executable=$(readlink -f "$executable")
[[ -x "$executable" ]] || { echo "文件没有执行权限: $executable" >&2; exit 1; }

# 状态目录位于当前用户目录，并按可执行文件的绝对路径隔离；无需写入程序安装目录。
state_root=${XDG_STATE_HOME:-"$HOME/.local/state"}/executable-manager
key=$(printf '%s' "$executable" | sha256sum | cut -c1-32)
state_dir="$state_root/$key"
pid_file="$state_dir/pid"
args_file="$state_dir/args"
workdir_file="$state_dir/workdir"
log_file="$state_dir/output.log"

if [[ "$action" != status ]]; then
  command -v flock > /dev/null || { echo "缺少 flock，无法安全管理并发启动" >&2; exit 1; }
  mkdir -p "$state_dir"
  # 文件锁覆盖完整的启停操作，避免两个终端同时 start 产生重复进程。
  exec 9> "$state_dir/control.lock"
  flock -x 9
fi

process_start_time() {
  local dispatch_pid=$1 stat_data
  [[ -r "/proc/$dispatch_pid/stat" ]] || return 1
  stat_data=$(<"/proc/$dispatch_pid/stat")
  # /proc/stat 的进程名可能包含空格；先去掉括号内的名称再取启动时钟值。
  local -a fields
  read -r -a fields <<< "${stat_data##*) }"
  [[ ${#fields[@]} -ge 20 ]] || return 1
  printf '%s' "${fields[19]}"
}

running_pid() {
  [[ -f "$pid_file" ]] || return 1
  local saved_pid saved_start current_start state
  read -r saved_pid saved_start < "$pid_file" || return 1
  [[ "$saved_pid" =~ ^[1-9][0-9]*$ && "$saved_start" =~ ^[0-9]+$ ]] || return 1
  current_start=$(process_start_time "$saved_pid") || return 1
  [[ "$current_start" == "$saved_start" ]] || return 1
  state=$(ps -o stat= -p "$saved_pid" 2>/dev/null) || return 1
  [[ "$state" != Z* ]] || return 1
  printf '%s' "$saved_pid"
}

start() {
  local managed_pid started_at
  if managed_pid=$(running_pid); then
    echo "程序已在运行，PID: $managed_pid"
    return 0
  fi
  mkdir -p "$state_dir"
  rm -f "$pid_file"
  : > "$args_file"
  if [[ $# -gt 0 ]]; then printf '%s\0' "$@" > "$args_file"; fi
  printf '%s\n' "$PWD" > "$workdir_file"
  # 从调用目录启动，供程序读取该目录中的配置和相对路径数据。
  nohup "$executable" "$@" >> "$log_file" 2>&1 < /dev/null &
  managed_pid=$!
  started_at=$(process_start_time "$managed_pid") || started_at=''
  printf '%s %s\n' "$managed_pid" "$started_at" > "$pid_file"
  sleep 1
  if [[ -n "$(running_pid || true)" ]]; then
    echo "程序已启动，PID: $managed_pid；日志: $log_file"
  else
    rm -f "$pid_file"
    echo "程序启动失败，最近日志:" >&2
    tail -n 30 "$log_file" >&2 || true
    return 1
  fi
}

stop() {
  local managed_pid i
  if ! managed_pid=$(running_pid); then
    rm -f "$pid_file"
    echo "程序未运行"
    return 0
  fi
  kill -TERM "$managed_pid"
  # 优先等待程序处理 SIGTERM；超时后只结束同一次启动的进程。
  for ((i = 0; i < 40; i++)); do
    if ! running_pid > /dev/null; then
      rm -f "$pid_file"
      echo "程序已停止"
      return 0
    fi
    sleep 0.5
  done
  echo "程序未在 20 秒内退出，正在强制结束" >&2
  if running_pid > /dev/null; then kill -KILL "$managed_pid"; fi
  rm -f "$pid_file"
  echo "程序已停止"
}

status() {
  local managed_pid
  if ! managed_pid=$(running_pid); then
    echo "程序未运行"
    return 1
  fi
  echo "程序正在运行，PID: $managed_pid"
  if [[ -f "$log_file" ]]; then
    echo "正在查看日志；按 Ctrl+C 退出日志查看"
    tail -n 50 -F "$log_file"
  else
    echo "日志文件尚未生成: $log_file"
  fi
}

case "$action" in
  start) start "$@" ;;
  stop) stop ;;
  status) status ;;
  restart)
    # 未传新参数时沿用上次启动参数和工作目录。
    if [[ $# -eq 0 && -f "$args_file" ]]; then mapfile -d '' -t saved_args < "$args_file"; set -- "${saved_args[@]}"; fi
    if [[ -f "$workdir_file" ]]; then cd "$(<"$workdir_file")"; fi
    stop
    start "$@"
    ;;
esac
