# ResuCloud 校内部署手册

当前演示实例运行在 `deep3`，项目名为 `resucloud-1025`，边缘 A 的端口是 `18081`。边缘 B 使用下一个端口。首轮部署、自动验收和浏览器访问均已通过。独立复现使用单独的项目，边缘 A 用 `18082`，边缘 B 用 `18083`。

## 1. 在集群准备代码和运行环境

以下终端命令在 `deep3` 上执行。有仓库的组员进入已有代码目录，首次部署从 Git 仓库克隆。把示例中的 GitHub 地址替换成小组仓库实际地址。

```bash
cd "$HOME"
git clone '小组仓库的 GitHub 克隆地址' ResuCloud
cd "$HOME/ResuCloud"
git rev-parse --short HEAD
test -f scripts/resucloud.sh
```

在已有工作目录同步时，可用 `git pull --ff-only` 拉取已推送版本。记录本次验证的 Git 提交。部署脚本需要 Linux、Bash、Docker Engine、Docker Compose v2、`curl` 和 `flock`。目前 `deep3` 使用账号自己的 `rootless` Docker 上下文，镜像导入和后续部署要在同一上下文执行。

```bash
docker context show
docker version --format '{{.Server.Os}}/{{.Server.Arch}}'
docker compose version
bash scripts/resucloud.sh images
docker image ls
```

默认镜像为 `chrislusf/seaweedfs:4.57`、`nginx:latest` 和 `amazon/aws-cli:2.42.5`。当前集群已实测可用的 `nginx:latest` 运行版本是 1.31.8。所需镜像标签都在当前上下文可见时，从第 3 步开始。

## 2. 缺少镜像时在 deep3 导入

实际遇到的故障是 rootless Docker 拉镜像时解析仓库域名失败，而 `deep3` 的普通终端能够解析。实测成功的方法是在 `deep3` 的普通终端用 `crane` 下载镜像归档，再导入 rootless Docker。下面是 `linux/amd64` 的命令。组员已拥有相同架构的镜像归档时，可以直接执行对应的 `docker load` 和 `docker tag`。每个 rootless 上下文按自己的 `docker image ls` 核对。 [crane 发布包](https://github.com/google/go-containerregistry/releases/expanded_assets/v0.22.0) · [Docker 镜像导入](https://docs.docker.com/reference/cli/docker/image/load/)

`$HOME/resucloud-images/crane` 已存在时，跳过工具下载。

```bash
mkdir -p "$HOME/resucloud-images" &&
cd "$HOME/resucloud-images" &&
curl -fL --connect-timeout 8 --max-time 120 -o crane.tgz \
  https://github.com/google/go-containerregistry/releases/download/v0.22.0/go-containerregistry_Linux_x86_64.tar.gz &&
printf '%s  %s\n' edb74d53fad9a596860f59d1c5d04a43dfb5f441dc71f57060dd0bf39483c833 crane.tgz | sha256sum -c - &&
tar -xzf crane.tgz crane
```

按实际缺失情况执行下面两组命令。

```bash
cd "$HOME/resucloud-images"
./crane pull --platform linux/amd64 ghcr.io/chrislusf/seaweedfs:4.57 seaweedfs.tar &&
docker --context rootless load -i seaweedfs.tar &&
docker --context rootless tag ghcr.io/chrislusf/seaweedfs:4.57 chrislusf/seaweedfs:4.57
```

```bash
cd "$HOME/resucloud-images"
./crane pull --platform linux/amd64 docker.m.daocloud.io/amazon/aws-cli:2.42.5 aws-cli.tar &&
docker --context rootless load -i aws-cli.tar &&
docker --context rootless tag docker.m.daocloud.io/amazon/aws-cli:2.42.5 amazon/aws-cli:2.42.5
```

如果另一组员的上下文还缺 Nginx，可由已有实测镜像的组员用 `docker --context rootless save -o nginx-tested.tar nginx:latest` 导出归档。接收者在归档所在目录执行 `docker --context rootless load -i nginx-tested.tar`。导入后核对镜像 ID，以便用同一版 Nginx 复现。

## 3. 一键启动和自动验收

镜像和代码准备好后，在 ResuCloud 仓库根目录执行。演示实例使用 `18081`。参与独立复现的组员直接用第 6 步的测试项目名和端口。已经能访问的演示实例可直接进入第 4 步。

```bash
export RESUCLOUD_HTTP_PORT=18081
bash scripts/resucloud.sh deploy &&
bash scripts/resucloud.sh verify
```

`deploy` 自动生成本地 S3 凭据、检查镜像、启动对象存储并等待桶就绪、验证 Nginx 配置、上传 `src/` 的静态文件、启动网关并等到 HTTP 可访问。`.env` 保存在当前仓库目录，首次生成时权限为 `0600`，由 Git 忽略。S3 接口留在 Compose 网络内。

成功时，`deploy` 打印边缘 A `https://127.0.0.1:18081/` 和边缘 B `https://127.0.0.1:18082/`，`verify` 输出五行 `PASS`。五项分别验证首页下载和源文件一致、未签名请求被拒绝、边缘 A 的 `MISS` 后 `HIT`、边缘 B 使用独立缓存再次 `MISS` 后 `HIT`、两个边缘的 CSS 和缺失对象 404。边缘使用部署时生成的自签证书。`&&` 表示部署成功后才运行验收。

## 4. 在演示电脑打开网页

先在 `deep3` 确认两个边缘都返回 HTTP 200。

```bash
curl --noproxy '*' --cacert infra/certs/ca.crt -fsSI https://127.0.0.1:18081/
curl --noproxy '*' --cacert infra/certs/ca.crt -fsSI https://127.0.0.1:18082/
```

在演示电脑另开一个终端，用现有 SSH 地址和必要的跳板参数连接 `deep3`。把命令里的登录目标改成平时使用的地址。

```bash
ssh -N -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:18081:127.0.0.1:18081 \
  -L 127.0.0.1:18082:127.0.0.1:18082 你的SSH登录目标
```

保持转发窗口开启，再用浏览器打开演示电脑的 `https://127.0.0.1:18081/` 和 `https://127.0.0.1:18082/`。自签证书会让浏览器提示不受信任，继续访问即可。在校外时，校园 VPN 提供连入集群的网络路径，SSH 再把浏览器的本地端口接到 `deep3`。如果演示电脑的端口已占用，把 `-L` 最前面的本地端口改成空闲端口，浏览器访问改后的端口，集群侧仍用 `deploy` 输出的端口。

## 5. 更新网页

修改 `src/` 后，在有对应项目名和端口配置的终端重新运行 `deploy` 和 `verify`。脚本先发布资源，再更新首页，最后重建 Nginx，清除它原有的缓存。先用测试实例改一条可见文字，记录更新前后的浏览器画面或 HTTP 响应。正式演示实例在内容确认后再更新。

## 6. 独立复现、一键清理和留证

下面的操作用于**测试实例**。在单独的 ResuCloud 检出目录和终端执行，保留 `18081` 上的演示服务与配置。先确认测试端口可用，然后部署并记录初始资源。

```bash
export RESUCLOUD_PROJECT_NAME="resucloud-rehearsal-$(id -u)"
export RESUCLOUD_HTTP_PORT=18082
export RESUCLOUD_EDGE_B_PORT=18083
bash scripts/resucloud.sh deploy &&
bash scripts/resucloud.sh verify &&
bash scripts/resucloud.sh status
```

普通 `cleanup` 移除该项目的容器和网络，保留数据卷。先用 `status` 确认卷仍在，再用 Compose 直接启动原服务。网页重新返回 HTTP 200 后执行 `verify`，使用旧对象验证持久化。保持同一工作目录、项目名、端口和 `.env`。

```bash
bash scripts/resucloud.sh cleanup &&
bash scripts/resucloud.sh status &&
docker compose --project-name "$RESUCLOUD_PROJECT_NAME" --env-file .env -f infra/compose.yaml up -d storage gateway edge-b
```

```bash
curl --noproxy '*' --cacert infra/certs/ca.crt -fsSI https://127.0.0.1:18082/ &&
curl --noproxy '*' --cacert infra/certs/ca.crt -fsSI https://127.0.0.1:18083/ &&
bash scripts/resucloud.sh verify
```

完整释放用 `cleanup --volumes`，它会删除所选项目的数据卷。以下命令明确指定演练项目。验收目标是该项目的容器、网络和卷均已移除，最后一个 `curl` 显示连接失败。镜像缓存和本地配置可用于下一次部署。

```bash
RESUCLOUD_PROJECT_NAME="resucloud-rehearsal-$(id -u)" RESUCLOUD_HTTP_PORT=18082 RESUCLOUD_EDGE_B_PORT=18083 \
  bash scripts/resucloud.sh cleanup --volumes &&
RESUCLOUD_PROJECT_NAME="resucloud-rehearsal-$(id -u)" RESUCLOUD_HTTP_PORT=18082 RESUCLOUD_EDGE_B_PORT=18083 \
  bash scripts/resucloud.sh status

curl --noproxy '*' --cacert infra/certs/ca.crt --max-time 3 -I https://127.0.0.1:18082/
curl --noproxy '*' --cacert infra/certs/ca.crt --max-time 3 -I https://127.0.0.1:18083/
```

留证时保存 Git 提交、环境版本、镜像标签和 ID、四行 `PASS`、浏览器页面、普通清理后的卷、恢复后的验收，以及完整释放前后 `status` 和端口结果。资源清单记录项目名、容器、网络、卷和端口。证据截图只保留测试所需信息。

## 常见故障

- **`scripts/resucloud.sh: No such file or directory`**　进入 ResuCloud 仓库根目录。`resucloud-images` 目录只保存镜像归档和工具。
- **拉镜像时 `lookup ... server misbehaving`**　用本手册第 2 步实测通过的终端下载和导入方式。镜像依赖在 `deploy` 前准备。
- **`port is already allocated`**　给当前项目选择一个空闲端口并重试。在不同项目间使用独立端口，避免误停其他实例。
- **浏览器显示连接被拒绝**　先在 `deep3` 用 `curl` 测网关，再核对演示电脑的 SSH 转发和浏览器端口。
- **Nginx 入口日志提示配置只读**　该提示来自镜像入口脚本尝试修改挂载文件。用后续 `nginx ... test is successful` 和服务的 HTTP 结果判断部署是否过关。
