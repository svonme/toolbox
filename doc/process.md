# process.sh / process.ps1 使用说明

这组脚本用于管理以前台方式运行的原生程序和常见脚本。Linux 使用 `process.sh`，Windows 在 PowerShell 中直接使用 `process.ps1`。脚本所在位置不限制目标文件的位置。

启动时会先根据扩展名推理启动方式：已知脚本类型使用对应解释器，未知类型再尝试直接启动；没有扩展名时还会尝试读取 Unix shebang（`#!`）。例如 `.js` 会转换为 `node script.js`，`.sh` 会转换为 `bash script.sh`。解释器需要已安装并位于 `PATH` 中。

对于 `.py` 和 `.pyw`，脚本会从目标文件目录及其父目录查找 `.venv`，也会检查当前工作目录及其父目录。如果找到虚拟环境，则使用该环境的 Python，并将文件路径转换为 Python 模块名：

```text
Windows: .venv\Scripts\python.exe -m src.app
Linux:   .venv/bin/python -m src.app
```

例如从项目根目录启动 `src/app.py` 时，实际使用 `-m src.app`。没有 `.venv` 时，仍使用系统 `python`、`python3` 或 `py` 直接执行文件。由于 `-m` 要求合法的模块名，目录名和文件名应使用字母、数字和下划线，不能使用连字符等特殊字符。

内置映射包括：

| 扩展名 | 启动器 |
| --- | --- |
| `.py`、`.pyw` | Python / `python3` |
| `.js`、`.mjs`、`.cjs` | Node.js / `node` |
| `.sh`、`.bash`、`.zsh`、`.fish` | 对应 Shell |
| `.ps1`、`.bat`、`.cmd` | PowerShell / `cmd.exe` |
| `.rb`、`.pl`、`.php`、`.lua`、`.r` | Ruby、Perl、PHP、Lua、Rscript |
| `.jar`、`.go` | `java -jar`、`go run` |

## 前置条件

- Linux：Bash、`flock`、`tail` 和 `/proc` 文件系统。首次使用时执行 `chmod +x process.sh`；原生目标程序须有执行权限，解释器启动的脚本不要求脚本本身有执行权限。
- Windows：Windows PowerShell 5.1 或 PowerShell 7；在 PowerShell 中运行 `process.ps1`。脚本使用带 BOM 的 UTF-8 编码，兼容 Windows PowerShell 5.1。`.py`、`.js`、`.sh` 等脚本需要相应的 `python`、`node`、`bash` 等解释器。
- 目标程序应保持前台运行，不应启动子进程后立即退出。请使用同一账号和同一脚本管理该程序；脚本依据自身记录的 PID 判断状态，不会接管从其它方式启动的进程。

## 基本用法

```text
process.sh  <start|stop|status|restart> [可执行文件路径] [程序参数...]
process.ps1 <start|stop|status|restart> [可执行文件路径] [程序参数...]
```

| 命令 | 说明 |
| --- | --- |
| `start` | 必须指定可执行文件路径；若脚本已管理的进程正在运行，仅显示 PID，否则从当前目录启动目标程序，并记录可执行文件路径。 |
| `stop` | 可省略目标文件路径，脚本会从 `tmp/executable.txt` 读取；若进程正在运行则停止，未运行时给出提示。 |
| `status` | 可省略目标文件路径，脚本会从 `tmp/executable.txt` 读取；运行中持续显示最新日志，按 Ctrl+C 退出查看。 |
| `restart` | 可省略目标文件路径，脚本会从 `tmp/executable.txt` 读取；省略程序参数时沿用上次的参数和工作目录。 |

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

启动成功后，Linux 和 Windows 都可以省略可执行文件路径：

```text
process.sh  status
process.sh  restart
process.sh  stop
process.ps1 status
process.ps1 restart
process.ps1 stop
```

在 Windows 的 PowerShell 中，从包含程序配置的目录执行：

```powershell
Set-Location C:\apps\my-service
& C:\toolbox\process.ps1 start .\my-service.exe --port 8080
& C:\toolbox\process.ps1 status
& C:\toolbox\process.ps1 restart
& C:\toolbox\process.ps1 stop
```

脚本文件可以直接作为目标：

```powershell
& C:\toolbox\process.ps1 start .\app.py --port 8080
& C:\toolbox\process.ps1 start .\app.js --port 8080
```

Linux 示例：

```bash
/opt/toolbox/process.sh start ./app.py --port 8080
/opt/toolbox/process.sh start ./app.js --port 8080
/opt/toolbox/process.sh start ./app.sh --port 8080
```

如果脚本没有已知扩展名，可以在第一行使用 shebang，例如 `#!/usr/bin/env python3`；否则 Linux 下需要给目标文件执行权限，脚本才会按原生可执行文件尝试启动。

`start` 使用调用时的当前目录作为目标程序工作目录。`restart` 会读取上次保存的工作目录和参数；传入新参数时则替换上次参数。

每次实际启动前，脚本都会在终端输出 `启动命令为: "..."`，便于运维确认解释器、模块名和参数。例如 Python 虚拟环境项目会输出类似 `启动命令为: "...\\.venv\\Scripts\\python.exe -m src.app"` 或 `启动命令为: ".../.venv/bin/python -m src.app"`。

## 状态与日志

Windows 的 `process.ps1` 会把参数和目标文件路径保存在 `tmp/` 中，以便下次 `restart` 沿用；不要通过命令行传入不宜持久化的密码。

| 系统 | 状态及日志位置 |
| --- | --- |
| Linux | `process.sh` 所在目录的 `tmp/`；目标文件路径记录在 `executable.txt`，最终启动命令和合并输出记录在 `output.log`。 |
| Windows | `process.ps1` 所在目录的 `tmp/`；目标文件路径记录在 `executable.txt`，最终启动命令记录在 `command.log`，标准输出和错误日志分别为 `stdout.log`、`stderr.log`。 |

两套脚本都会直接在 `tmp/` 中创建状态文件，不再按目标程序创建子目录；同一脚本目录下同时只适合管理一个目标程序。

Windows 日志编码在 `process.ps1` 顶部的 `$LogEncodingName` 中直接配置，默认是 UTF-8。旧的中文 Windows 程序若以 GB18030 或系统 OEM 编码输出，将其改为 `gb18030` 或 `oem`，然后重新执行 `status` 查看日志。

Linux 的 `stop` 先发送 SIGTERM，等待最多 20 秒后强制结束。Windows 的 `stop` 使用 `Stop-Process`，会直接终止进程。PowerShell 中查看日志时按 Ctrl+C 即可退出查看。
