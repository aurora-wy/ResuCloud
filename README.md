# ResuCloud

ResuCloud 是云计算与虚拟化技术课程设计第 1 题「在云中托管简历」的校内实现。助教已确认可以在校内展示。项目用 Docker Compose 编排 SeaweedFS 对象存储和 Nginx 缓存代理，演示电脑通过 SSH 转发访问集群上的简历。

组员已在 `deep3` 验证 Compose v2.27.0、Nginx 1.31.8 和 HTTP 200。第一版代码包含简历、部署、发布、验收和清理，完整链路待在 `deep3` 实测。组内截止为 **2026 年 12 月 13 日 12:00（北京时间）**。

## 在 deep3 上部署

1. 确认集群 Docker 架构，并检查已经缓存的镜像。

   ```bash
   docker version --format '{{.Server.Os}}/{{.Server.Arch}}'
   docker image ls
   ```

2. 在能联网、Docker 可用的组员电脑上准备镜像。以下示例基于 `linux/amd64`，以集群上一步的输出为准。`nginx:latest` 已在 `deep3` 实测，可直接复用。

   ```bash
   docker pull --platform linux/amd64 chrislusf/seaweedfs:4.57
   docker pull --platform linux/amd64 amazon/aws-cli:2.42.5
   docker save -o resucloud-images.tar chrislusf/seaweedfs:4.57 amazon/aws-cli:2.42.5
   ```

   将 `resucloud-images.tar` 上传至 `deep3` 并导入。Docker Hub 访问不稳定时见[镜像获取和传输](docs/campus-architecture.md#镜像获取和传输)。

   ```bash
   docker load -i resucloud-images.tar
   ```

3. 在集群上进入已同步的仓库目录。首次部署自动生成权限为 `0600` 的 `.env`，保存本地 S3 凭据。项目名默认带当前用户的 UID。

   ```bash
   bash scripts/resucloud.sh deploy
   bash scripts/resucloud.sh verify
   bash scripts/resucloud.sh status
   ```

   `deploy` 输出实际网页地址。`verify` 检查认证下载、未签名请求被拒绝、页面与 S3 内容一致、缓存从 `MISS` 到 `HIT`、CSS 和 404。`status` 列出当前项目的容器、网络和卷。

   若旧测试占用了 `18080`，可在部署前运行 `export RESUCLOUD_HTTP_PORT=18081`，并使用 `deploy` 输出的端口做 SSH 转发。

   如果集群访问不到 Git 仓库，可以从已提交的本地版本用 `git archive --format=zip -o resucloud-source.zip HEAD` 导出源码，再上传解压。

4. 演示时在自己的电脑用现有 SSH 连接转发端口，再从浏览器打开 [本机演示页](http://127.0.0.1:18080/)。下面的 `你的集群登录目标` 替换成你平时使用的 SSH 目标，跳板参数沿用现有配置。同一终端窗口保持连接。

   ```bash
   ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18080:127.0.0.1:18080 你的集群登录目标
   ```

## 更新与清理

- 更新 `src/` 后重跑 `bash scripts/resucloud.sh deploy`。脚本先上传资源，再更新首页，最后重建网关以清除旧缓存。
- `bash scripts/resucloud.sh cleanup` 停止服务并移除项目网络，数据卷保留。测试项目的完整释放用 `bash scripts/resucloud.sh cleanup --volumes`，该命令会删除该项目的对象数据。
- 独立复现时配置自己的项目名和端口，避免影响课堂演示实例。具体命令见[验收与清理](docs/campus-architecture.md#验收与清理)。

## 仓库目录

- `src/` 存放静态简历页面、样式和图片。
- `infra/` 存放 Compose 和 Nginx 配置。
- [scripts/resucloud.sh](scripts/resucloud.sh) 提供镜像清单、部署与更新、验收、状态和清理命令。
- `docs/` 存放项目记录，后续汇总架构图、测试证据、论文和汇报材料。

## 项目资料

- [项目记录与推进计划](docs/project-notes.md)
- [校内技术方案与验证步骤](docs/campus-architecture.md)
- [课程设计要求](26-27秋季学期_云计算与虚拟化技术课程设计Project_1109.pdf)
