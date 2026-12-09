# 监控组件上游发布件镜像

Alertmanager、Grafana、Alloy、VictoriaMetrics / VictoriaLogs（含工具集与 Grafana 数据源插件）都只从 GitHub Releases 或 grafana.com 分发，目标机在境外链路上下载不稳、速度慢。本仓库为它们增加第三条通道：把上游发布件**下载、按官方校验文件验证后原样**放到 OSS。

三条通道的分工：

| | `packages` | `upstream` (Percona) | `monitoring` |
|---|---|---|---|
| 内容 | 我们编译的产物 | 上游原件，字节不变 | 上游发布件，字节不变 |
| 命名 | `{pkg}-{ver}-linux-glibc{X.Y}-{arch}.tar.gz` | 上游原始文件名 | 上游原始文件名 |
| 维度 | 档位 × 架构 | 上游 glibc 档 | 架构（Go 静态二进制，不分档位） |
| 校验 | 源码仅压缩包完整性自检（不校验哈希） | 上游无校验文件，自算 | 官方 `SHA256SUMS` / grafana.com API 给出的 sha256 |

## 决定

- **分架构，不分档位**。这些产物是 Go 编译的静态二进制（grafana 是前端 + 少量 C 库，官方 tar.gz 同样跨发行版可用），一套 Linux 文件覆盖 el7–el10 与 Ubuntu。`monitoring.architectures` 默认 `[amd64, arm64]`；Grafana 数据源插件只有一份 zip，用 `single: true` 标注。
- **一组件一 workflow**。脚本入口为 `scripts/monitoring.sh <name>`（原每组件薄 shim 已删除，见 2026-12 更新）；共用逻辑在 `scripts/mirror.sh`，配置解析在 `scripts/mirror_resolve.py`，后者顺带查上游资产列表，每个 repo+tag 只查一次；请求带 `GITHUB_TOKEN`，否则匿名配额（60 次/小时）不够用。
- **官方校验必过**。每个组件声明 `checksums.url`，下载原件后按上游记录的 sha256 校验，不过就失败；`--skip-checksums` 只用于上游临时缺校验文件的排查。Grafana 走 grafana.com 的版本 API：同一份 API 响应同时给出包地址与 sha256，下载后按它校验。上游发布件若被重新打包，校验会失败，此时需要人工确认后升级版本。
- **原样搬运，不解压不改名**。OSS 上的 key 默认就是上游资产名（`vmutils-linux-amd64-v1.156.0.tar.gz`、`victoriametrics-logs-datasource-v0.34.0.zip`，adapter 的资产本来没有扩展名就保持没有）。与参考目录 `ansible-deploy/files/linux` 的组织方式一致，目标机按需自行选择解压方式；zip 不必再转 tar.gz，也不需要 binutils。例外见下文 2026-11 更新：opentelemetry-javaagent 与 alloy 的上游资产名不带版本号，落 OSS 时补上（alloy 按 grafana 风格 `alloy-<version>.linux-<arch>.zip`），用 `source_assets` 保留上游原名供下载与校验匹配。
- **扁平放在 `linux/` 根下**（延伸 ADR 0002 / 0003）。文件名自带组件名与版本，可与自编译产物、Percona 原件共存，靠前缀区分。
- **Grafana 的包清单只用来确认版本/架构存在，不直接采用其 URL**。13.x 起 grafana.com API 返回的文件名带构建号并改用下划线（`grafana_13.3.1_<build>_linux_amd64.tar.gz`），会随每次构建变化；实际下载走稳定规范地址 `https://dl.grafana.com/oss/release/grafana-<version>.linux-<arch>.tar.gz`，OSS key 保持规范名。两个地址指向同一份上游产物。
- **OSS 已存在即跳过**。产物名带版本，同一版本不重传；需要重传时手动触发并勾选 `force`。哈希与 OSS 记录不一致时告警，便于发现上游重打包。
- **版本只允许一个**。公用的扫描目录按组件名前缀与版本过滤，多版本会让「已存在即跳过」失去意义；要保留多个版本时，把旧产物改名归档后再升级配置。
- **仓库归属的两个坑**：原 `catatnight/alertmanager-webhook-adapter` 已不存在，改用 `bougou/alertmanager-webhook-adapter`；Grafana 插件在 `VictoriaMetrics/victorialogs-datasource` 与 `VictoriaMetrics/victoriametrics-datasource`（metrics 插件自 v0.12 起换了插件 ID，仓库名未变）。
- **tag 与版本号不同名时用 `tag` 显式声明**。prometheus 系（alertmanager）release tag 带 `v` 前缀而资产名不带，`version` 必须保持无 `v` 才能拼出正确资产名，tag 查询走单独的 `tag` 字段；缺省回落到 `version`。

## 触发

- 全部入口仅支持手动 `workflow_dispatch`，不再随 push 自动跑。
- 单组件 workflow 只跑该组件，可勾选 `force`；`monitoring.yml` 跑全量（`scripts/monitoring.sh --all`）。

与 ADR 0003 一样不做定时任务：没有「探测最新版本」的输入，定时跑只会空转。

## 本地验证

`scripts/monitoring.sh <name> --local <dir>` 不联网：从目录读取上游资产，做官方校验（此处没有校验文件则跳过），原样写到 `out/monitoring/packages/`。写出的文件应当与输入逐字节相同，可用于在上传前确认资产名是否仍然匹配。

> 更新（ADR 0005）：本通道的驱动与解析器已泛化为 `scripts/mirror.sh` 与 `scripts/mirror_resolve.py`，
> 用 `--section monitoring` 选段；`scripts/monitoring.sh` 保留为 shim，行为与本 ADR 描述一致。

> 更新（2026-11）：新增 sql-exporter、nginx-prometheus-exporter、dameng-exporter、
> jmx-prometheus-standalone、opentelemetry-javaagent、aliyun-ossutil、apache-maven 七个组件，
> 并引入 `catalog: "direct"`：非 GitHub release 的固定 URL 直链（官方 CDN / dlcdn，
> 以及放弃资产表查询的 GitHub release），用 `urls` 给下载地址、`assets` 给 OSS 产物名，
> 两者允许不同名；`source_assets` 可选，声明上游原名供下载与官方校验文件匹配。
> 需要改名的是 opentelemetry-javaagent 与 alloy——上游资产名不带版本号，不补版本会让
> 「已存在即跳过」永久失效；alloy 的 OSS 名对齐 grafana 风格 `alloy-<version>.linux-<arch>.zip`。
> 校验方面的两个例外：dameng-exporter、opentelemetry-javaagent、aliyun-ossutil 上游不提供
> 哈希文件（只有 GPG 签名或什么都没有），走「告警 + 自算 sha256」路径，同 rabbitmq；
> apache-maven 只给裸 sha512 边车（`checksums.bare: true`），resolver 取裸哈希走
> expected_hash 通道，驱动相应支持 sha512sum。

> 更新（2026-11，resolver 健壮性）：上游请求对网络错误 / 429 / 5xx 做指数退避重试
> （共 3 次尝试，优先遵循 `Retry-After`，封顶 30s），GitHub 403 直接给出
> `GITHUB_TOKEN` 配额提示；`catalog` 取值加白名单，拼错立即失败而不是回落到
> GitHub release 查找；`--local` 下裸哈希边车按校验文件 URL 的基名从本地目录读取，
> 与在线路径一致地走 expected_hash 校验。

> 更新（2026-11，完整性兜底）：没有官方哈希可用的组件与 Percona 通道，下载后、上传前按扩展名
> 做归档完整性自检（`gzip -t` / `xz -t` / `unzip -t`）；`--continue-at -` 续传前先按文件头魔数
> 丢弃 HTML 错误页等错格式残片，避免在错误页上续传出结构错误的包。实现集中在
> `scripts/lib/archive.sh`，由 `common.sh` / `mirror.sh` / `upstream-percona.sh` 共用。

> 更新（2026-12，版本覆盖）：单组件入口统一加 `version` 输入（留空用 config.yaml，规则见
> ADR 0005 的版本覆盖条目）——alertmanager、alertmanager-webhook-adapter、alloy、grafana、
> victoria-metrics、victoria-logs、vmutils、vlutils、两个 Grafana 数据源插件、sql-exporter、
> nginx-prometheus-exporter、jmx-prometheus-standalone、opentelemetry-javaagent、aliyun-ossutil、
> apache-maven。可推导的固定 tag（alertmanager / alloy / nginx-prometheus-exporter /
> opentelemetry-javaagent）改为 `v{version}` 模板，覆盖版本时 release tag 跟着推导。
> dameng-exporter 例外：上游资产名带构建日期，无法从版本推导，不提供版本入口，升级仍改
> config.yaml（固定 tag 保持不变）。

> 更新（2026-12，组件 shim 删除）：`scripts/<name>.sh` 等 34 个薄 shim 全部删除——workflow
> 直接调 `mirror.sh`，`--all` 也不经过 shim；组件级调用统一为 `scripts/<section>.sh <component>`，
> `mirror.sh --all` 的真实运行路径同步改为单次驱动调用（原先按组件逐个起 shim 进程）。

## 相关

- `config.yaml` 的 `monitoring` 段
- `scripts/mirror_resolve.py`（配置 → 文件清单，查询上游资产；泛化前名 `monitoring_resolve.py`）
- `scripts/mirror.sh`（下载、校验、上传；泛化前名 `monitoring.sh`）
- `scripts/monitoring.sh`（monitoring 段 shim 入口）
- `scripts/monitoring.sh`（段入口，组件名作参数）
- `.github/workflows/_mirror.yml`（`section: monitoring`）、`.github/workflows/monitoring.yml`
- ADR 0005（同一套机制泛化到中间件组件）