# 构建产物流水线

把 nginx、valkey 等 C 服务从官方源码编译成可在 el7–el10、amd64/aarch64 上直接运行的 tar.gz 产物，并发布到阿里云 OSS。

## Language

**目标 (Target)**:
一个「发行版档位 + CPU 架构」组合，例如 el8/amd64。
_Avoid_: 平台、环境

**档位 (Tier)**:
按系统年代划分的依赖选择类别：el7、el8、el9/el10（现代档）。
_Avoid_: 版本组

**产物 (Artifact)**:
一次成功构建输出的 tar.gz 及其 sha256 校验文件。
_Avoid_: 安装包（易被误读为 rpm）

**libc 标签**:
产物文件名中的 `glibcX.Y` 段，取自构建环境实际的 glibc 版本，决定产物可运行的最低发行版。
_Avoid_: 系统标签、OS 版本

**静态植入**:
把 openssl、pcre2、zlib、libxcrypt 编进二进制，产物不依赖目标机上的这些动态库。
_Avoid_: 静态链接（会与「整个二进制全静态」混淆）

**构建镜像**:
每个档位对应的容器基础镜像，编译发生在其中；镜像架构由 runner 决定。
_Avoid_: 编译机

**OSS 前缀**:
产物在 bucket 内的目录前缀，默认 `linux`，可配置。
_Avoid_: 路径

**开关**:
`config.yaml` 中每个软件的 `enabled` 字段，决定该软件是否进入构建矩阵。
_Avoid_: 启用状态

**通道 (Channel)**:
按产物来源划分的一条发布流程：`packages`（自编译）、`upstream`（Percona 原件），
以及 `monitoring` / `middleware` / `jdk` 三条上游发布件镜像通道。同一通道内规则一致。
_Avoid_: 流水线、pipeline

**镜像段 (Mirror section)**:
`config.yaml` 中对应一条镜像通道的顶层段（`monitoring` / `middleware` / `jdk`），
由 `scripts/mirror.sh --section` 驱动，段名同时决定 `_mirror.yml` 的并发组。
_Avoid_: 分类、模块

**catalog**:
组件的上游元数据来源类型：`adoptium`（官方 API）、`grafana`（版本 API）、
`sonatype`（CDN 直链 + 裸哈希边车）、`direct`（固定 URL 直链）、`mysql`（下载页表格）；
缺省走 GitHub release 资产表。拼错会被白名单拦下。
_Avoid_: 类型、driver

**维护主线 (Maintenance line)**:
同一上游项目并行维护的多个大版本序列（如 rabbitmq 4.4 / 4.2 / 3.13、nacos 3.2 / 2.5），
每条是独立组件条目、版本钉死，互不跟随升级。
_Avoid_: 分支
