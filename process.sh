#!/usr/bin/env bash
# 通用 Linux 前台进程管理工具；传入原生程序或脚本文件路径，不依赖本脚本的安装目录。
# 支持原生可执行文件和常见脚本文件。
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

resolve_target() {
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
    echo "$source 中的目标文件不存在或无法对应实际文件: $candidate" >&2
    return 1
  fi
  candidate=$(readlink -f -- "$candidate") || {
    echo "$source 中的目标文件无法解析为实际文件: $candidate" >&2
    return 1
  }
  if [[ ! -f "$candidate" ]]; then
    echo "$source 中的目标文件不存在或无法对应实际文件: $candidate" >&2
    return 1
  fi
  target=$candidate
}

resolve_launcher() {
  local candidate resolved name
  for name in "$@"; do
    [[ -n "$name" ]] || continue
    if [[ "$name" == */* ]]; then
      [[ -f "$name" && -x "$name" ]] || continue
      resolved=$(readlink -f -- "$name") || continue
    else
      resolved=$(type -P -- "$name" 2>/dev/null || true)
      [[ -n "$resolved" && -f "$resolved" && -x "$resolved" ]] || continue
    fi
    printf '%s' "$resolved"
    return 0
  done
  echo "未找到可用的启动程序: $*" >&2
  return 1
}

shell_quote() {
  local value=$1
  if [[ "$value" =~ ^[a-zA-Z0-9_./:=+@%-]+$ ]]; then
    printf '%s' "$value"
  else
    value=${value//\'/\'\\\'\'}
    printf "'%s'" "$value"
  fi
}

format_command_line() {
  local part command_line='' quoted
  for part in "$@"; do
    quoted=$(shell_quote "$part")
    if [[ -n "$command_line" ]]; then command_line+=" "; fi
    command_line+="$quoted"
  done
  printf '%s' "$command_line"
}

find_venv_root_from() {
  local current=$1 candidate parent
  while [[ -n "$current" ]]; do
    candidate="$current/.venv"
    if [[ -d "$candidate" ]]; then
      printf '%s' "$current"
      return 0
    fi
    parent=$(dirname -- "$current")
    [[ "$parent" == "$current" ]] && break
    current=$parent
  done
  return 1
}

find_venv_root() {
  local target_dir current_dir
  target_dir=$(dirname -- "$target")
  if find_venv_root_from "$target_dir"; then return 0; fi
  current_dir=$(pwd -P)
  if [[ "$current_dir" != "$target_dir" ]] && find_venv_root_from "$current_dir"; then return 0; fi
  return 1
}

python_module_name() {
  local project_root=$1 relative part
  case "$target" in
    "$project_root"/*) relative=${target#"$project_root"/} ;;
    *) echo "Python 文件不在虚拟环境项目目录内，无法转换为模块名: $target" >&2; return 1 ;;
  esac
  case "$relative" in
    *.py) relative=${relative%.py} ;;
    *.pyw) relative=${relative%.pyw} ;;
    *) echo "Python 模块模式只支持 .py 或 .pyw 文件: $target" >&2; return 1 ;;
  esac
  relative=${relative//\//.}
  IFS='.' read -r -a module_parts <<< "$relative"
  for part in "${module_parts[@]}"; do
    if [[ ! "$part" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
      echo "Python 文件路径包含非法模块名 '$part'，无法使用 -m: $target" >&2
      return 1
    fi
  done
  local module_name
  (IFS=.; printf '%s' "${module_parts[*]}")
}

resolve_python_launch_plan() {
  local venv_root python_path module_name
  launch_workdir=''
  if venv_root=$(find_venv_root); then
    python_path="$venv_root/.venv/bin/python"
    if [[ ! -x "$python_path" ]]; then
      echo "检测到虚拟环境目录，但缺少 Linux Python 解释器: $python_path" >&2
      return 1
    fi
    module_name=$(python_module_name "$venv_root") || return 1
    launch_executable=$python_path
    launch_args=(-m "$module_name" "${user_args[@]}")
    launch_workdir=$venv_root
    return 0
  fi
  launch_executable=$(resolve_launcher python3 python) || {
    echo "未找到 Python 解释器，请安装 python3 或配置 PATH" >&2
    return 1
  }
  launch_args=("$target" "${user_args[@]}")
}

resolve_shebang() {
  local first_line body interpreter interpreter_name
  local -a parts shebang_args
  IFS= read -r first_line < "$target" || true
  first_line=${first_line%$'\r'}
  [[ "$first_line" == '#!'* ]] || return 1
  body=${first_line#\#!}
  read -r -a parts <<< "$body"
  [[ ${#parts[@]} -gt 0 ]] || return 1
  interpreter=${parts[0]}
  shebang_args=()
  if [[ "${interpreter##*/}" == env ]]; then
    local index=1
    if [[ "${parts[1]:-}" == -S ]]; then index=2; fi
    [[ ${#parts[@]} -gt $index ]] || return 1
    interpreter=${parts[$index]}
    if [[ ${#parts[@]} -gt $((index + 1)) ]]; then
      shebang_args=("${parts[@]:$((index + 1))}")
    fi
  elif [[ ${#parts[@]} -gt 1 ]]; then
    shebang_args=("${parts[@]:1}")
  fi
  interpreter_name=${interpreter##*/}
  launch_executable=$(resolve_launcher "$interpreter" "$interpreter_name") || {
    echo "脚本的 shebang 指定了 '$interpreter'，但未找到对应的解释器" >&2
    return 1
  }
  launch_args=("${shebang_args[@]}" "$target" "${user_args[@]}")
  return 0
}

resolve_launch_plan() {
  local extension="${target##*.}" lower_extension
  lower_extension=${extension,,}
  launch_args=()
  launch_workdir=''
  case "$lower_extension" in
    py|pyw)
      resolve_python_launch_plan || return 1
      ;;
    js|mjs|cjs)
      launch_executable=$(resolve_launcher node) || {
        echo "未找到 Node.js 解释器，请安装 node 或配置 PATH" >&2
        return 1
      }
      launch_args=("$target" "${user_args[@]}")
      ;;
    ts)
      launch_executable=$(resolve_launcher tsx ts-node) || {
        echo "未找到 TypeScript 运行器，请安装 tsx 或 ts-node" >&2
        return 1
      }
      launch_args=("$target" "${user_args[@]}")
      ;;
    sh)
      launch_executable=$(resolve_launcher bash sh) || {
        echo "未找到 Shell 解释器，请安装 bash 或 sh" >&2
        return 1
      }
      launch_args=("$target" "${user_args[@]}")
      ;;
    bash) launch_executable=$(resolve_launcher bash); launch_args=("$target" "${user_args[@]}" ) ;;
    zsh) launch_executable=$(resolve_launcher zsh); launch_args=("$target" "${user_args[@]}" ) ;;
    fish) launch_executable=$(resolve_launcher fish); launch_args=("$target" "${user_args[@]}" ) ;;
    rb) launch_executable=$(resolve_launcher ruby); launch_args=("$target" "${user_args[@]}" ) ;;
    pl) launch_executable=$(resolve_launcher perl); launch_args=("$target" "${user_args[@]}" ) ;;
    php) launch_executable=$(resolve_launcher php); launch_args=("$target" "${user_args[@]}" ) ;;
    lua) launch_executable=$(resolve_launcher lua); launch_args=("$target" "${user_args[@]}" ) ;;
    r) launch_executable=$(resolve_launcher Rscript); launch_args=("$target" "${user_args[@]}" ) ;;
    jar)
      launch_executable=$(resolve_launcher java) || return 1
      launch_args=(-jar "$target" "${user_args[@]}")
      ;;
    go)
      launch_executable=$(resolve_launcher go) || return 1
      launch_args=(run "$target" "${user_args[@]}")
      ;;
    *)
      local first_line=''
      IFS= read -r first_line < "$target" || true
      if [[ "$first_line" == '#!'* ]]; then
        resolve_shebang || return 1
        return 0
      fi
      if [[ -x "$target" ]]; then
        launch_executable=$target
        launch_args=("${user_args[@]}")
      else
        echo "无法识别目标文件类型，且文件没有执行权限: $target" >&2
        return 1
      fi
      ;;
  esac
}

target=''
user_args=("$@")
resolve_target
if [[ "$action" == restart && ${#user_args[@]} -eq 0 && -f "$args_file" ]]; then
  user_args=()
  while IFS= read -r -d '' saved_arg; do
    user_args+=("$saved_arg")
  done < "$args_file"
fi
if [[ "$action" == start || "$action" == restart ]]; then
  resolve_launch_plan
fi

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
  local managed_pid started_at working_directory command_line
  if managed_pid=$(running_pid); then
    echo "程序已在运行，PID: $managed_pid"
    return 0
  fi
  mkdir -p "$state_dir"
  rm -f "$pid_file"
  : > "$args_file"
  if [[ ${#user_args[@]} -gt 0 ]]; then printf '%s\0' "${user_args[@]}" > "$args_file"; fi
  working_directory=${launch_workdir:-$PWD}
  printf '%s\n' "$working_directory" > "$workdir_file"
  # 模块模式在项目根目录启动；其他程序从调用目录启动，供程序读取配置和相对路径数据。
  command_line=$(format_command_line "$launch_executable" "${launch_args[@]}")
  printf '启动命令为: "%s"\n' "$command_line" >> "$log_file"
  printf '启动命令为: "%s"\n' "$command_line"
  (
    cd -- "$working_directory"
    exec nohup "$launch_executable" "${launch_args[@]}"
  ) >> "$log_file" 2>&1 < /dev/null &
  managed_pid=$!
  started_at=$(process_start_time "$managed_pid") || started_at=''
  printf '%s %s\n' "$managed_pid" "$started_at" > "$pid_file"
  sleep 1
  if [[ -n "$(running_pid || true)" ]]; then
    printf '%s\n' "$target" > "$executable_file"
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
  start) start ;;
  stop) stop ;;
  status) status ;;
  restart)
    if [[ -f "$workdir_file" ]]; then cd "$(<"$workdir_file")"; fi
    stop
    start
    ;;
esac
