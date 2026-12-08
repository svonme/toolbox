# process.sh / process.ps1 使用说明

这组脚本用于管理任意以前台方式运行的可执行文件。Linux 使用 `process.sh`，Windows 在 PowerShell 中直接使用 `process.ps1`。脚本所在位置不限制可执行文件的位置。

## 前置条件

- Linux：Bash、`flock`、`sha256sum`、`tail` 和 `/proc` 文件系统。首次使用时执行 `chmod +x process.sh`，目标程序也须有执行权限。
- Windows：Windows PowerShell 5.1 或 PowerShell 7；在 PowerShell 中运行 `process.ps1`。脚本使用带 BOM 的 UTF-8 编码，兼容 Windows PowerShell 5.1。
- 目标程序应保持前台运行，不应启动子进程后立即退出。请使用同一账号和同一脚本管理该程序；脚本依据自身记录的 PID 判断状态，不会接管从其它方式启动的进程。

## 基本用法

```text
process.sh  <start|stop|status|restart> <可执行文件路径> [程序参数...]
process.ps1 <start|stop|status|restart> <可执行文件路径> [程序参数...]
```

| 命令 | 说明 |
| --- | --- |
| `start` | 若脚本已管理的进程正在运行，仅显示 PID；否则从当前目录启动目标程序。路径后可传程序参数。 |
| `stop` | 若进程正在运行则停止；未运行时给出提示。 |
| `status` | 显示运行状态；运行中持续显示最新日志，按 Ctrl+C 退出查看，不影响目标程序。 |
| `restart` | 停止后启动；省略程序参数时沿用上次的参数和工作目录。 |

路径包含空格时，请用双引号包围可执行文件路径。

## 使用示例

在 Linux 上，从包含程序配置的目录执行：

```bash
cd /opt/my-service
/opt/toolbox/process.sh start ./my-service --port 8080
/opt/toolbox/process.sh status ./my-service
/opt/toolbox/process.sh restart ./my-service
/opt/toolbox/process.sh stop ./my-service
```

在 Windows 的 PowerShell 中，从包含程序配置的目录执行：

```powershell
Set-Location C:\apps\my-service
& C:\toolbox\process.ps1 start .\my-service.exe --port 8080
& C:\toolbox\process.ps1 status .\my-service.exe
& C:\toolbox\process.ps1 restart .\my-service.exe
& C:\toolbox\process.ps1 stop .\my-service.exe
```

`start` 使用调用时的当前目录作为目标程序工作目录。`restart` 会读取上次保存的工作目录和参数；传入新参数时则替换上次参数。

## 状态与日志

脚本以可执行文件的绝对路径计算目录名，不同路径的程序分别保存进程状态和日志。参数也保存在状态目录中，以便下次 `restart` 沿用；不要通过命令行传入不宜持久化的密码。

| 系统 | 状态及日志位置 |
| --- | --- |
| Linux | `${XDG_STATE_HOME:-$HOME/.local/state}/executable-manager/<路径哈希>/`；合并日志为 `output.log`。 |
| Windows | `%LOCALAPPDATA%\ExecutableManager\<路径哈希>\`；标准输出和错误日志分别为 `stdout.log`、`stderr.log`。 |

Windows 日志默认按 UTF-8 显示。旧程序若以系统 OEM 编码输出，可在 PowerShell 中先执行 `$env:MANAGE_LOG_ENCODING = 'oem'`，再执行 `process.ps1 status ...`。

Linux 的 `stop` 先发送 SIGTERM，等待最多 20 秒后强制结束。Windows 的 `stop` 使用 `Stop-Process`，会直接终止进程。PowerShell 中查看日志时按 Ctrl+C 即可退出查看。
