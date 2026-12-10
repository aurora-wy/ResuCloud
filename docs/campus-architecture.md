# 校内技术方案与验证步骤

## 请求与发布链路

校内交付采用两项常驻服务。SeaweedFS 在 `deep3` 的一个容器内运行 S3 兼容接口和 Filer，Nginx 在另一个容器运行 HTTP 代理与缓存。Docker Compose 管理两项服务、网络和存储卷。

```text
发布  src/ → 临时 AWS CLI 容器 → SeaweedFS S3 接口 → resucloud-site 桶
访问  演示电脑 → SSH 端口转发 → Nginx → SeaweedFS Filer → 同一批对象
```

- **存储**　SeaweedFS 的 `weed mini` 单节点模式自动初始化 `resucloud-site` 桶，数据写入项目的 Compose 命名卷。S3 和 Filer 端点留在项目网络里。临时 AWS CLI 容器通过 `http://storage:8333` 访问 S3 接口，使用项目自己的本地凭据和 [path-style 寻址配置](../infra/aws-cli.conf)。 [SeaweedFS 单节点用法](https://github.com/seaweedfs/seaweedfs/wiki/Quick-Start-with-weed-mini) · [AWS CLI 的 S3 配置](https://docs.aws.amazon.com/cli/latest/topic/s3-config.html)
- **回源与缓存**　Nginx 将 `/` 映射到 `index.html`，其余静态请求读 `http://storage:8888/buckets/resucloud-site/` 下的文件。网关只允许 GET 和 HEAD，HTTP 200 响应缓存 30 秒，通过 `X-Cache-Status` 显示结果。发布时重建网关并清除旧缓存，存储卷继续保留。 [SeaweedFS 的桶路径](https://github.com/seaweedfs/seaweedfs/wiki/Amazon-S3-API#how-it-works) · [Nginx 代理缓存](https://nginx.org/en/docs/http/ngx_http_proxy_module.html)
- **选型依据**　SeaweedFS 有上游发布的单节点容器，保留 MinIO 作为已有镜像且实测成功时的备选。改用 MinIO 时，需要重新配置并验证 Nginx 的只读回源路径。MinIO 社区仓库已归档，其当前社区版发布说明要求从源码构建容器。 [SeaweedFS 官方镜像说明](https://github.com/seaweedfs/seaweedfs/blob/master/docker/README.md) · [MinIO 发布记录](https://github.com/minio/minio/releases)

## 镜像获取和传输

当前配置使用 `chrislusf/seaweedfs:4.57`、`amazon/aws-cli:2.42.5` 和 `deep3` 已实测的 `nginx:latest`。所有镜像均配置 `pull_policy: never`。先按照 [README](../README.md#在-deep3-上部署) 在联网电脑下载并导出缺少的镜像，再传到集群导入。`bash scripts/resucloud.sh images` 会列出当前配置需要的镜像。记录导入后的实际镜像 ID，作为复现依据。 [SeaweedFS 4.57 发布页](https://github.com/seaweedfs/seaweedfs/releases/tag/4.57) · [Docker 导出](https://docs.docker.com/reference/cli/docker/image/save/) · [Docker 导入](https://docs.docker.com/reference/cli/docker/image/load/)

联网电脑也可以从上游的 `ghcr.io/chrislusf/seaweedfs:4.57` 或 `public.ecr.aws/aws-cli/aws-cli:2.42.5` 拉取对应镜像。导出前用 `docker tag` 添加配置所用的镜像名，或在 `.env` 设置 `RESUCLOUD_STORAGE_IMAGE` 与 `RESUCLOUD_CLI_IMAGE`，再用 `images` 确认配置。若在其他机器复现，镜像归档应包含 Nginx。 [SeaweedFS 官方镜像](https://github.com/seaweedfs/seaweedfs/blob/master/docker/README.md) · [AWS CLI 镜像](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-docker.html)

## 演示入口

网关默认监听 `deep3` 的 `127.0.0.1:18080`。从演示电脑沿用能登录的 SSH 连接转发端口，再在浏览器访问本机同一端口。如果 SSH 策略限制转发，改在已获准访问的校内演示主机部署并提前实测。 [Docker 端口绑定](https://docs.docker.com/engine/network/port-publishing/) · [OpenSSH 本地转发](https://man.openbsd.org/ssh#L)

可在演示电脑上通过 `curl --noproxy '*' --resolve resume.test:18080:127.0.0.1 http://resume.test:18080/` 展示自定义主机名访问。Windows PowerShell 可把 `curl` 换成 `curl.exe`。这个映射只对该条请求生效。如果助教要求展示 DNS 查询，再加实验用 CoreDNS 并留存查询结果。 [测试保留域名](https://www.rfc-editor.org/rfc/rfc2606.html) · [CoreDNS hosts 插件](https://coredns.io/plugins/hosts/)

## 验收与清理

代码见 [Compose 配置](../infra/compose.yaml)、[Nginx 配置](../infra/nginx.conf) 和 [操作脚本](../scripts/resucloud.sh)。脚本需在 Linux 的 Bash 环境运行，所需工具为 Docker Engine、Compose v2、`curl`、`flock` 和系统常用工具。容器只读取项目自己的静态文件，AWS CLI 指向校内 Compose 网络的 S3 端点。

独立组员在另一终端用测试名与端口部署。`cleanup` 后再 `deploy` 验证数据卷仍在。若需要证明原对象在未重新上传时仍可读取，先用 `cleanup` 停止服务，再用同一项目及 `.env` 执行 `docker compose up` 直接启动 storage 和 gateway，跳过发布步骤。然后运行 `verify` 检查对象和网页。

```bash
export RESUCLOUD_PROJECT_NAME="resucloud-rehearsal-$(id -u)"
export RESUCLOUD_HTTP_PORT=18081
bash scripts/resucloud.sh deploy
bash scripts/resucloud.sh verify
bash scripts/resucloud.sh status
bash scripts/resucloud.sh cleanup
bash scripts/resucloud.sh status

docker compose --project-name "$RESUCLOUD_PROJECT_NAME" --env-file .env -f infra/compose.yaml up -d storage gateway
bash scripts/resucloud.sh verify
bash scripts/resucloud.sh cleanup --volumes
bash scripts/resucloud.sh status
curl --noproxy '*' --max-time 3 -I http://127.0.0.1:18081/
```

`cleanup --volumes` 后测试项目容器、网络和卷应为空，最后一个 `curl` 应连接失败。留存清理前后输出与截图，并用一次实际浏览器访问作为演示入口证据。第一次部署和两次恢复测试都要使用同一份站点文件。

**验证记录**　组员已在 `deep3` 实测 Compose 与 Nginx 的 HTTP 访问。第一版通过 Compose 配置、Bash 语法和 HTML 引用检查。脚本使用模拟 Docker 与 HTTP 响应验证过部署、缓存验收的成功及失败分支、清理流程。当前工作会话无法解析 `deep3`，本机 Docker Desktop 引擎也未启动成功。SeaweedFS 导入、带凭据 S3 上传下载、实际缓存 `MISS/HIT` 和演示电脑转发待在集群验证。
