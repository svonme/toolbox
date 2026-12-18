# compose.sh 使用说明

`compose.sh` 是一个 Docker Compose 服务管理辅助脚本，用于统一封装项目服务的启动、停止和重启操作，也支持在目标容器中执行 Nginx 命令。

## 前置条件

- 已安装 Docker。
- 已安装并可用的 Docker Compose，支持以下任一命令：
  - `docker compose`
  - `docker-compose`
- 项目根目录下存在 `compose.yml` 或 `docker-compose.yml`；脚本会优先使用 `compose.yml`。
- 在项目根目录执行脚本，或通过脚本路径执行。

首次使用时可以为脚本添加可执行权限：

```bash
chmod +x compose.sh
```

## 基本用法

```bash
./compose.sh <命令>
```

支持的命令如下：

| 命令 | 说明 |
| --- | --- |
| `start` | 使用 Docker Compose 在后台启动服务。 |
| `stop` | 停止并删除 Compose 创建的服务容器。 |
| `restart` | 根据当前容器状态重启服务。 |
| `nginx [参数...]` | 在运行中的目标容器内执行 Nginx 命令。 |
| `help`、`-h`、`--help` | 显示帮助信息。 |

## 使用示例

启动服务：

```bash
./compose.sh start
```

停止服务：

```bash
./compose.sh stop
```

重启服务：

```bash
./compose.sh restart
```

检查 Nginx 配置：

```bash
./compose.sh nginx -t
```

查看完整的 Nginx 配置：

```bash
./compose.sh nginx -T
```

重新加载 Nginx 配置：

```bash
./compose.sh nginx -s reload
```

## 行为说明

- 脚本会优先使用 `docker compose`，不可用时再尝试 `docker-compose`。
- Compose 文件会按 `compose.yml`、`docker-compose.yml` 的顺序查找，两个文件同时存在时使用 `compose.yml`。
- `restart` 会根据 Compose 文件中的第一个 `container_name` 判断目标容器状态。
- 如果 Compose 文件中定义了多个 `container_name`，执行 `nginx` 命令时会提示选择目标容器。
- 执行 `nginx` 命令前，脚本会检查目标容器是否存在且正在运行。
- 未传入有效命令或依赖条件不满足时，脚本会输出错误信息并退出。
