# ResuCloud

ResuCloud 是云计算与虚拟化技术课程设计第 1 题「在云中托管简历」的校内实现。助教已确认可以在校内展示。项目用 Docker Compose 编排 SeaweedFS 对象存储和 Nginx 缓存代理，演示电脑通过 SSH 转发访问集群上的简历。

2026 年 12 月 12 日，`deep3` 的首轮部署、自动验收和浏览器访问通过。已验证 S3 对象内容一致、未签名请求被拒绝、Nginx 缓存 `MISS` 后 `HIT`、CSS 和 404。当前实例在 `127.0.0.1:18081`。课堂条件复测、独立复现、数据恢复和完整清理待验。组内截止为 **2026 年 12 月 13 日 12:00（北京时间）**。

## 在 deep3 上部署

当前 `deep3` 已经导入所需镜像，从第 3 步开始即可。换机器复现时从第 1 步开始。

1. 确认集群 Docker 架构，并检查已经缓存的镜像。

   ```bash
   docker version --format '{{.Server.Os}}/{{.Server.Arch}}'
   docker image ls
   ```

2. 若当前 Docker 上下文缺少镜像，按[部署手册](docs/deployment-guide.md#2-缺少镜像时在-deep3-导入)用 `crane` 下载并导入。这条路径已在 `deep3` 上实测。

3. 在集群上进入已同步的仓库目录。首次部署自动生成权限为 `0600` 的 `.env`，保存本地 S3 凭据。项目名默认带当前用户的 UID。

   ```bash
   export RESUCLOUD_HTTP_PORT=18081
   bash scripts/resucloud.sh deploy
   bash scripts/resucloud.sh verify
   bash scripts/resucloud.sh status
   ```

   `deploy` 输出两个边缘地址。边缘 A 使用 `RESUCLOUD_HTTP_PORT`，边缘 B 默认使用下一个端口。两个 Nginx 各自缓存，并回源到同一个 SeaweedFS。`verify` 检查认证下载、未签名请求被拒绝、两个边缘各自从 `MISS` 到 `HIT`、边缘 B 不会复用边缘 A 的缓存、CSS 和 404。`status` 列出当前项目的容器、网络和卷。

   示例沿用 `deep3` 实测的 `18081`，此时边缘 B 是 `18082`。另选端口时，使用 `deploy` 输出的两个端口做 SSH 转发。

   如果集群访问不到 Git 仓库，可以从已提交的本地版本用 `git archive --format=zip -o resucloud-source.zip HEAD` 导出源码，再上传解压。

4. 演示时在电脑上用现有 SSH 连接转发两个边缘端口，再从浏览器打开 [边缘 A](https://127.0.0.1:18081/) 和 [边缘 B](https://127.0.0.1:18082/)。示例使用 `18081` 和 `18082`，若你部署时用了别的端口，以 `deploy` 的输出为准。证书是部署时在本机生成的自签证书，浏览器会提示不受信任，继续访问即可。下面的 `你的集群登录目标` 替换成你平时使用的 SSH 目标，跳板参数沿用现有配置。保持终端窗口中的转发连接。

   ```bash
   ssh -N -o ExitOnForwardFailure=yes \
     -L 127.0.0.1:18081:127.0.0.1:18081 \
     -L 127.0.0.1:18082:127.0.0.1:18082 你的集群登录目标
   ```

## 更新与清理

- 更新 `src/` 后重跑 `bash scripts/resucloud.sh deploy`。脚本先上传资源，再更新首页，最后重建两个边缘网关以清除旧缓存。
- `bash scripts/resucloud.sh cleanup` 停止服务并移除项目网络，数据卷保留。测试项目的完整释放用 `bash scripts/resucloud.sh cleanup --volumes`，该命令会删除该项目的对象数据。
- 独立复现时配置自己的项目名和端口，避免影响课堂演示实例。具体命令见[独立复现、一键清理和留证](docs/deployment-guide.md#6-独立复现一键清理和留证)。

## 仓库目录

- `src/` 存放静态简历页面、样式和图片。
- `infra/` 存放 Compose 和 Nginx 配置。
- [scripts/resucloud.sh](scripts/resucloud.sh) 提供镜像清单、部署与更新、验收、状态和清理命令。
- `docs/` 存放项目记录，后续汇总架构图、测试证据、论文和汇报材料。

## 项目资料

- [校内部署手册](docs/deployment-guide.md)
- [组员交接与验收清单](docs/team-handoff.md)
- [项目记录与推进计划](docs/project-notes.md)
- [校内技术方案与验证步骤](docs/campus-architecture.md)
- [课程设计要求](26-27秋季学期_云计算与虚拟化技术课程设计Project_1109.pdf)
