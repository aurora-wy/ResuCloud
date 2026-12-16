# 校内技术方案与验证步骤

## 请求与发布链路

校内交付采用两项常驻服务。SeaweedFS 在 `deep3` 的一个容器内运行 S3 兼容接口和 Filer，两个 Nginx 边缘对外提供 HTTPS 并缓存。Docker Compose 管理这些服务、网络和存储卷。对象存储只在项目网络内使用 HTTP。

```text
发布  src/ → 临时 AWS CLI 容器 → SeaweedFS S3 接口 → resucloud-site 桶
访问  演示电脑 → SSH 端口转发 → 边缘 A 或边缘 B（HTTPS，各自的 Nginx 缓存）→ SeaweedFS Filer → 同一批对象
```

- **存储**　SeaweedFS 的 `weed mini` 单节点模式自动初始化 `resucloud-site` 桶，数据写入项目的 Compose 命名卷。S3 和 Filer 端点留在项目网络里。临时 AWS CLI 容器通过 `http://storage:8333` 访问 S3 接口，使用项目自己的本地凭据和 [path-style 寻址配置](../infra/aws-cli.conf)。 [SeaweedFS 单节点用法](https://github.com/seaweedfs/seaweedfs/wiki/Quick-Start-with-weed-mini) · [AWS CLI 的 S3 配置](https://docs.aws.amazon.com/cli/latest/topic/s3-config.html)
- **回源与缓存**　两个 Nginx 边缘加载同一份配置，缓存目录互不共享。`/` 映射到 `index.html`，其余静态请求读 `http://storage:8888/buckets/resucloud-site/` 下的文件。边缘只允许 GET 和 HEAD。首页的 HTTP 200 缓存 30 秒，样式和图片缓存 10 分钟，并通过 `X-Cache-Status` 显示结果。发布时重建两个边缘并清除旧缓存，存储卷继续保留。这是同一台机器上的两个边缘缓存，用来说明回源和分缓存，不是地理上分布的 CDN 节点。 [SeaweedFS 的桶路径](https://github.com/seaweedfs/seaweedfs/wiki/Amazon-S3-API#how-it-works) · [Nginx 代理缓存](https://nginx.org/en/docs/http/ngx_http_proxy_module.html)
- **选型依据**　SeaweedFS 有上游发布的单节点容器，保留 MinIO 作为已有镜像且实测成功时的备选。改用 MinIO 时，需要重新配置并验证 Nginx 的只读回源路径。MinIO 社区仓库已归档，其当前社区版发布说明要求从源码构建容器。 [SeaweedFS 官方镜像说明](https://github.com/seaweedfs/seaweedfs/blob/master/docker/README.md) · [MinIO 发布记录](https://github.com/minio/minio/releases)

## 镜像获取和传输

当前配置使用 `chrislusf/seaweedfs:4.57`、`amazon/aws-cli:2.42.5` 和 `deep3` 已实测的 `nginx:latest`。所有镜像均配置 `pull_policy: never`，部署始终从当前 Docker 上下文的镜像缓存启动。`bash scripts/resucloud.sh images` 会列出当前配置需要的镜像，资源清单应记录实际镜像 ID。 [SeaweedFS 4.57 发布页](https://github.com/seaweedfs/seaweedfs/releases/tag/4.57) · [Docker 镜像导出](https://docs.docker.com/reference/cli/docker/image/save/) · [Docker 镜像导入](https://docs.docker.com/reference/cli/docker/image/load/)

联网电脑也可以从上游的 `ghcr.io/chrislusf/seaweedfs:4.57` 或 `public.ecr.aws/aws-cli/aws-cli:2.42.5` 拉取对应镜像。导出前用 `docker tag` 添加配置所用的镜像名，或在 `.env` 设置 `RESUCLOUD_STORAGE_IMAGE` 与 `RESUCLOUD_CLI_IMAGE`，再用 `images` 确认配置。若在其他机器复现，镜像归档应包含 Nginx。 [SeaweedFS 官方镜像](https://github.com/seaweedfs/seaweedfs/blob/master/docker/README.md) · [AWS CLI 镜像](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-docker.html)

`deep3` 的普通终端可解析仓库域名，rootless Docker 拉取时遇到 DNS 故障。实际使用 `crane` 生成镜像归档，再用 Docker 导入并打标签。工具下载、校验和实际导入命令见[部署手册](deployment-guide.md#2-缺少镜像时在-deep3-导入)。

## 演示入口

`deep3` 当前实例使用 `RESUCLOUD_HTTP_PORT=18081`。边缘 A 是 `127.0.0.1:18081`，边缘 B 是下一个端口 `127.0.0.1:18082`。从演示电脑沿用能登录的 SSH 连接转发这两个端口，再在浏览器分别访问。如果 SSH 策略限制转发，改在已获准访问的校内演示主机部署并提前实测。 [Docker 端口绑定](https://docs.docker.com/engine/network/port-publishing/) · [OpenSSH 本地转发](https://man.openbsd.org/ssh#L)

可在演示电脑上通过 `curl --noproxy '*' --resolve resume.test:18081:127.0.0.1 http://resume.test:18081/` 展示自定义主机名访问。Windows PowerShell 可把 `curl` 换成 `curl.exe`。这个映射只对该条请求生效。如果助教要求展示 DNS 查询，再加实验用 CoreDNS 并留存查询结果。 [测试保留域名](https://www.rfc-editor.org/rfc/rfc2606.html) · [CoreDNS hosts 插件](https://coredns.io/plugins/hosts/)

## 验收与清理

代码见 [Compose 配置](../infra/compose.yaml)、[Nginx 配置](../infra/nginx.conf) 和 [操作脚本](../scripts/resucloud.sh)。脚本需在 Linux 的 Bash 环境运行，所需工具为 Docker Engine、Compose v2、`curl`、`flock` 和系统常用工具。容器只读取项目自己的静态文件，AWS CLI 指向校内 Compose 网络的 S3 端点。

独立组员使用测试项目名和 `18082` 端口，按部署手册验证普通清理保留数据卷、直接恢复后可读原对象，以及完整清理后的资源和端口状态。 [独立复现、一键清理和留证](deployment-guide.md#6-独立复现一键清理和留证)

**验证记录**　12 月 12 日在 `deep3` 实测部署与验收通过，组员也已从浏览器打开网页。部署地址是 `http://127.0.0.1:18081/`。四项实际结果为 S3 内容比对通过、未签名请求被拒绝、网关同一 URL 的缓存状态为 `MISS` 后 `HIT`、样式表与 404 通过。课堂条件复测、重建后的持久化和测试项目释放仍待实测。 [组员交接与验收清单](team-handoff.md)
