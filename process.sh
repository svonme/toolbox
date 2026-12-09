#!/usr/bin/env bash
# 通用 Linux 前台进程管理工具；传入任意可执行文件路径，不依赖本脚本的安装目录。
# 只管理经本脚本启动并记录了 PID 的进程，适合不自行守护化的程序。
set -euo pipefail
umask 077

usage() {
  echo "用法: $0 {start|stop|status|restart} [/path/to/executable] [程序参数...]" >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
action=$1
shift
case "$action" in start|stop|status|restart) ;; *) usage ;; esac
executable=''
if [[ "$action" == start ]]; then
  [[ $# -ge 1 ]] || { echo "start 必须指定可执行文件路径" >&2; exit 2; }
  executable=$1
  shift
elif [[ $# -gt 0 ]]; then
  executable=$1
  shift
fi
if [[ "$action" == stop || "$action" == status ]] && [[ $# -ne 0 ]]; then usage; fi

# 状态文件直接位于脚本目录的临时文件夹。
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
state_dir="$script_dir/tmp"
executable_file="$state_dir/executable.txt"
pid_file="$state_dir/pid"
args_file="$state_dir/args"
workdir_file="$state_dir/workdir"
log_file="$state_dir/output.log"

resolve_executable() {
  local candidate="$executable" source='命令行参数'
  if [[ -z "$candidate" ]]; then
    source="记录文件 $executable_file"
    if [[ ! -f "$executable_file" ]]; then
      echo "无法获取可执行文件名称，请先执行 start <可执行文件路径>" >&2
      return 1
    fi
    candidate=$(<"$executable_file")
    candidate=${candidate%$'\r'}
    if [[ -z "$candidate" ]]; then
      echo "无法从记录文件获取可执行文件名称: $executable_file" >&2
      return 1
    fi
  fi
  if [[ ! -f "$candidate" ]]; then
    echo "$source 中的可执行文件不存在或无法对应实际文件: $candidate" >&2
    return 1
  fi
  candidate=$(readlink -f -- "$candidate") || {
    echo "$source 中的可执行文件无法解析为实际文件: $candidate" >&2
    return 1
  }
  if [[ ! -f "$candidate" ]]; then
    echo "$source 中的可执行文件不存在或无法对应实际文件: $candidate" >&2
    return 1
  fi
  if [[ ! -x "$candidate" ]]; then
    echo "文件没有执行权限: $candidate" >&2
    return 1
  fi
  executable=$candidate
}

resolve_executable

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
    printf '%s\n' "$executable" > "$executable_file"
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
    if [[ $# -eq 0 && -f "$args_file" ]]; then
      saved_args=()
      while IFS= read -r -d '' saved_arg; do
        saved_args+=("$saved_arg")
      done < "$args_file"
      set -- "${saved_args[@]}"
    fi
    if [[ -f "$workdir_file" ]]; then cd "$(<"$workdir_file")"; fi
    stop
    start "$@"
    ;;
esac
