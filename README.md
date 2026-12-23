# docker-build-action

从官方源码编译 nginx / OpenResty / valkey / redis / PostgreSQL / pgBackRest / HAProxy / Orchestrator / Erlang / Python，
产出 el7–el10 × amd64/arm64 的 tar.gz；
同时把 Percona、监控类（Alertmanager、Grafana、Alloy、VictoriaMetrics / VictoriaLogs 等）、中间件类
（SILO / mcli、RustFS / RustFS CLI、RabbitMQ、Nacos）与 JDK 类（Adoptium Temurin 8 / 17 / 21 / 25）的上游发布件镜像到同一个 OSS。

## 工作方式

1. 在 Actions 页手动触发对应软件的 workflow（仅 `workflow_dispatch`，不再随 push 自动跑）。
2. 矩阵 job 用 `scripts/gen_matrix.py` 读配置，生成「档位 × 架构」组合。
3. 每个组合在目标发行版容器里编译（amd64 跑 `ubuntu-24.04`，arm64 跑 `ubuntu-24.04-arm`）。
4. 产物回收到宿主机，由宿主机上的 ossutil 上传。

产物命名：`{pkg}-{version}-linux-glibc{X.Y}-{arch}.tar.gz` + 同名 `.sha256`。
OSS 路径：`oss://{bucket}/{prefix}/{filename}`，默认前缀 `linux`。

tar 内不带 `data/` 这层（条目为 `<pkg>/...`），解压到 `/data`（`tar -xzf <file> -C /data`）即落到 `/data/<pkg>`。包内属主统一为 `root:root`。

## 一次性配置

1. 仓库 Secrets 加 `OSS_BUCKET`、`OSS_ENDPOINT`、`OSS_ACCESS_KEY_ID`、`OSS_ACCESS_KEY_SECRET`。
   `OSS_ENDPOINT` 必须是公网 endpoint（GitHub runner 在境外，内网 endpoint 不可达）。
   可选 `OSS_REGION`（如 `cn-hangzhou`）；不配则从 endpoint 推导，`oss-cn-hangzhou.aliyuncs.com` → `cn-hangzhou`。
2. 推送到 `master` 后手动跑一次 `build nginx` 验证全链路。

OSS 前缀不走 Secrets，仍在 `config.yaml` 的 `oss.prefix`。

## 开关与版本

- 软件开关：`packages.<pkg>.enabled`。`false` 时矩阵为空，workflow 直接绿过。
- 软件版本：`packages.<pkg>.version`；按档位覆盖用 `packages.<pkg>.versions.<os>`。
- 目标范围：`os` / `arches` 列表可收窄；个别包可用 `arches_by_os.<os>` 按档位再收窄架构。
- 手动指定版本：`workflow_dispatch` 的 `version` 输入覆盖配置值。
- 覆盖 OSS 已有产物：手动触发时勾选 `force`；默认跳过已存在文件。

当前状态：10 个包（nginx / openresty / valkey / redis / postgresql / pgbackrest / haproxy / orchestrator / erlang / python）
全部开启（`enabled: true`）；不需要的包把它的 `enabled` 改为 `false`。python 当前版本 `3.13.18`，
覆盖 el7–el10；全档位自带 runtime 依赖（见「已知限制」）。

pgbackrest 当前版本 `2.60.2`。2.54 起上游改用 Meson + Ninja 构建，脚本下载 meson / ninja 源码自行运行；
全档位把运行时依赖（openssl / zlib / bzip2 / lz4 / zstd / libxml2 / libssh2 / libpq）从源码编成共享库
装进 `/data/pgbackrest/lib` 并由 rpath 指回，目标机除 glibc 外无需预装对应库（见「已知限制」）。

erlang 当前版本 `27.3.4.21`。如需一次构建多个版本，可用 `version_matrix` 列出，矩阵会展开成「版本 × 档位 × 架构」。全档位静态植入 `vendor.openssl`（el8 用 3.0.22、el9/el10 用 3.5.9、el7 用 1.1.1w）编进 `crypto.so`（`--disable-dynamic-ssl-lib`），并静态植入 `vendor.ncurses` 的 `libtinfo.a` 保留 termcap；el8+ 另静态链接 `libstdc++`/`libgcc_s`（`libstdc++-static`），zlib 用 OTP 内置源码（`--enable-builtin-zlib`）。构建产物除 glibc 系外不再依赖目标机系统库。

## 上游原件镜像（Percona）

Percona 官网下载慢，`scripts/upstream-percona.sh` 把 Percona Server / XtraBackup / Toolkit 的
二进制 tarball 原样搬到 OSS，目标机改从 OSS 取。与上面的编译流程无关，不打包、不改名、不分档位；
唯一例外是 XtraBackup arm64：Percona 不发布 aarch64 tarball，只发 aarch64 RPM，脚本下载官方 RPM
后用 `scripts/transforms/xtrabackup_tarball.py` 重打包成与 x86_64 minimal tarball 同目录形态的
`percona-xtrabackup-{version}-Linux-aarch64.glibc{tier}-minimal.tar.gz`（派生包，非上游原件）。

- 配置：`config.yaml` 的 `upstream` 段；每个组件写**完整版本串**（含构建号，`9.7.2-2` 这种，无法从大版本推断）。
- 当前镜像：percona-server 8.4.10-10 / 9.7.2-3，percona-xtrabackup 8.4.0-7 / 9.7.2-2（glibc 2.28 / 2.34，
  另有 2.39），percona-xtrabackup-8.0 8.0.35-31（独立维护线，glibc 2.17 / 2.28 / 2.34 覆盖 el7–el9；
  8.0.35 的 tarball 只发到构建号 -31），percona-toolkit 3.7.0；以上均 x86_64 minimal。
- XtraBackup arm64：由官方 aarch64 RPM 重打包为 x86_64 同形态 tarball（顶层 `<name>/bin`、`lib/private`、
  `lib/plugin`、`include`、`man`；剔除 RPM 里的 `xtrabackup-debug`，保留 LICENSE，9.7 起带 `sbom/`）。
  8.4 / 9.7 映射 glibc 2.28→el8、2.34→el9、2.39→el10；8.0 仅 el8 / el9（无 el7 / el10 arm64）。
  注意产物不含 RPM 的测试套件（`percona-xtrabackup-*-test`），且运行时依赖 RPM 声明、但未打进
  `lib/private` 的发行版共享库（如 openssl3/libstdc++/libaio/libgcrypt/libprocps/libev/libcurl）。
- 触发：仅手动 `workflow_dispatch`；单组件入口（percona-server / percona-xtrabackup / percona-toolkit）
  可指定 `version` / `force`。XtraBackup 一个入口覆盖 9.7/8.4 与 8.0 两条主线：`version` 填完整串
  （如 `8.0.36-30`）时按 major.minor 收窄到命中的主线，留空同步两条主线的全部配置版本；
  不属于任何配置主线的版本回退到基础组件 `percona-xtrabackup` 临时镜像（不跟踪）。
  全量入口 `upstream-percona.yml` 只支持 `force`。
- OSS 路径：`oss://{bucket}/linux/{原始文件名}`；arm64 XtraBackup 为 `percona-xtrabackup-{version}-Linux-aarch64.glibc{tier}-minimal.tar.gz`；均带同名 `.sha256`。
- 校验：Percona 不提供校验文件，`.sha256` 由脚本首次下载后自算（非官方值），重跑时与远端比对、不一致则告警。
  x86_64 下载后做 `gzip -t` 完整性自检；arm64 源 RPM 先按 RPM magic/结构校验再解包重打包；均拒绝 HTML 错误页；
  续传前按文件头丢弃错格式残片。
- 本地跑：`OSS_BUCKET=... OSS_ENDPOINT=... scripts/upstream-percona.sh --dry-run`（预演），
  去掉 `--dry-run` 前需 `ossutil` 可用且凭证就绪（环境变量或 `~/.ossutilconfig`）。

决策与取舍见 `docs/adr/0003-upstream-binary-mirror.md`。

## 监控组件镜像

Alertmanager、alertmanager-webhook-adapter、Alloy、Grafana、VictoriaMetrics / VictoriaLogs 及其工具集（vmutils / vlutils）、
两个 Grafana 数据源插件，以及 sql-exporter、nginx-prometheus-exporter、dameng-exporter、jmx-prometheus-standalone、
opentelemetry-javaagent、aliyun-ossutil、apache-maven 同样只从 GitHub / 官方 CDN 分发。这些组件走第二条镜像通道：
下载上游发布件 → 按官方校验文件验证 → 原样上传 OSS（保持上游文件名与压缩类型，不解压、不剥离、不改名）。

- 配置：`config.yaml` 的 `monitoring` 段，每个组件在 `components` 下一条；脚本入口为 `scripts/monitoring.sh <name>`。
- 两种取件方式：GitHub release 组件给 `repo`/`tag`，resolver 查资产表；`catalog: "direct"` 组件给固定 URL
  模板 `urls`（aliyun-ossutil / apache-maven / opentelemetry-javaagent / alloy），不查任何 API，`assets` 与 `urls`
  允许不同名，`source_assets` 可声明上游原名供下载与校验匹配。otel 与 alloy 上游资产不带版本号，
  落 OSS 时补上（alloy 对齐 grafana 风格 `alloy-<version>.linux-<arch>.zip`）。
- 触发：全部仅手动 `workflow_dispatch`；单组件 workflow 只跑该组件，`monitoring.yml` 全量重跑，均可勾选
  `force`；单组件入口可填 `version` 覆盖版本（tag 按 `v{version}` 模板推导）。dameng-exporter 例外：
  上游资产名带构建日期，无法从版本推导，升级仍须改 config.yaml。
- OSS 路径：`oss://{bucket}/{prefix}/{filename}` + 同名 `.sha256`；默认前缀 `linux`，与自编译产物、Percona 原件同层。
- 校验：下载原件后按上游 `SHA256SUMS`（或 grafana.com API 给出的 sha256）校验，不通过即失败；apache-maven 官方只给
  裸 sha512 边车（`checksums.bare`），驱动按 sha512 强校验；dameng-exporter、opentelemetry-javaagent、aliyun-ossutil
  上游无哈希文件，告警后自算 sha256（同 middleware 的 rabbitmq）。
- 完整性兜底：没有官方哈希可用的组件，上传前按扩展名做归档完整性自检（`gzip -t` / `xz -t` / `unzip -t`），
  拦截 HTTP 200 的 HTML 错误页；断点续传前先按文件头魔数丢弃错格式残片。中间件与 JDK 通道共用同一实现
  （`scripts/lib/archive.sh`）。
- 本地验证：`scripts/monitoring.sh <name> --local <dir>` 从目录读取上游资产，结果写到 `out/monitoring/packages/`，不联网、不上传。

决策与取舍见 `docs/adr/0004-monitoring-upstream-mirror.md`。

## 中间件镜像

SILO / mcli（pgsty 的 MinIO 发行线）、RustFS 服务端 / RustFS CLI、RabbitMQ、Nacos、RocketMQ、MySQL、Nexus 同样只从上游站点分发。
这些组件走第四个通道（继 packages / upstream / monitoring 之后），机制与监控组件共用同一套驱动
（按 config.yaml 的段区分）：下载上游发布件 → 按官方哈希校验 → 上传 OSS。
GitHub 系组件保持上游文件名与压缩类型原样搬运；MySQL 是例外，产物统一为自制/官方 minimal 包。

- 配置：`config.yaml` 的 `middleware` 段，每个组件在 `components` 下一条；脚本入口为 `scripts/middleware.sh <name>`。
- 当前镜像：silo / mcli `20261207070000.0.0`，rustfs `1.0.7`（gnu zip），rustfs-cli `0.1.37`（gnu tar.gz），
  rabbitmq-server 三条维护主线 `4.4.1` / `4.2.9`（组件 rabbitmq-server-4.2）/ `3.13.7`（组件 rabbitmq-server-3.13，
  均 generic-unix 单包，一组件一版本），nacos 三条维护主线 `3.3.1` / `3.2.4`（nacos-server-3.2）/
  `2.5.5`（nacos-server-2.5，均单包），rocketmq `5.5.1`（archive.apache.org 直链，bin-release zip 单包），
  mysql `8.0.46 / 8.4.13 / 9.7.4`（均 glibc2.28，3 版本 × 2 架构共 6 个 minimal 包），
  nexus `3.99.2-01`（Sonatype NXRM，3.98 起分 `linux-x86_64` / `linux-aarch_64` 双架构包）。
- MySQL 特殊处理：MD5 内嵌在 dev.mysql.com 下载页（无独立校验文件），resolver 抓页面解析；
  x86_64 的 8.4/9.7 直接用上游官方 minimal，其余 4 个 full 包由 `scripts/transforms/make_mysql_minimal.sh`
  自制（删 `mysqld-debug` 与 debug 插件，保留空目录，并对 ELF `--strip-unneeded`，arm64 用交叉 strip）。
- 校验：silo / mcli / rustfs / rustfs-cli 按上游 sha256 校验文件强校验；nacos 上游只发 BSD 格式 md5，
  驱动按 `algorithm: md5` 走 md5sum 强校验；MySQL 按下载页 MD5 校验源包；nexus 分架构包的 Sonatype
  CDN 同名 `.sha256` 边车只有裸哈希，resolver 取出后按 expected_hash 强校验；rocketmq 的 Apache sha512
  边车是 `gpg --print-md` 分组格式（大写、空格/换行分组、带文件名前缀），resolver 的 parse_bare_hash
  归一化后按 expected_hash 强校验（Maven 的单行裸 sha512 走同一通道）；rabbitmq 的 GitHub release
  只有 GPG 签名、无哈希文件，告警后自算 sha256。自制 minimal 产物统一只附自算 sha256 侧车。
- 触发：全部仅手动 `workflow_dispatch`；单组件 workflow 只跑该组件，`middleware.yml` 全量重跑，均可勾选 `force`。
  多主线软件各只有一个入口：rabbitmq-server（4.4/4.2/3.13）与 nacos-server（3.3/3.2/2.5）的 `version`
  输入填版本号（如 `4.2.10` / `3.2.5`）按 major.minor 收窄到命中的主线，留空则全部主线都跑；
  不属于任何已配置主线的版本（如 rabbitmq `4.1.8`）回退到基础组件（`rabbitmq-server` / `nacos-server`）
  临时镜像——不进 config 台账、全量重跑不会带上它，长期使用请新增组件。其余单组件入口
  （rustfs / rustfs-cli / rocketmq / nexus）可直接填 `version` 覆盖。MySQL（显式 files 清单）、
  silo / mcli（固定 RELEASE tag）无法从版本推导，不提供版本覆盖。
- OSS 路径：`oss://{bucket}/{prefix}/{filename}` + 同名 `.sha256`；默认前缀 `linux`，与其他通道同层。
- 本地验证：`scripts/middleware.sh <name> --local <dir>` 从目录读取上游资产与同名官方校验文件，
  结果写到 `out/middleware/packages/`，不联网、不上传。

决策与取舍见 `docs/adr/0005-middleware-upstream-mirror.md`。

## JDK 镜像

Adoptium Temurin 的 JDK tarball 从官方站点 <https://adoptium.net/temurin/releases> 分发；脚本走其
`api.adoptium.net` 元数据接口，不依赖 GitHub release 资产名。Temurin 8 / 17 / 21 / 25 走第五个通道，
与监控、中间件共用同一套驱动：按官方元数据下载 → 用 API 给出的 sha256 校验 → 原样上传 OSS。

- 配置：`config.yaml` 的 `jdk` 段，每组件 `catalog: adoptium` + 完整版本（如 `21.0.13.1+2`）；
  8 的 release 标识不通用，额外写 `release_name: jdk8u512-b09`。
- 当前镜像：temurin8 `8.0.512+9`（`8u512b09`）、temurin17 `17.0.21.1+2`、temurin21 `21.0.13.1+2`、
  temurin25 `25.0.5.1+2`，各 x64 / aarch64。
  Adoptium 的补丁版可能只发 x64，配置取两架构共有的版本，避免同一机群混用不同构建。
- 文件名由 API 决定（`OpenJDK<major>U-jdk_<x64|aarch64>_linux_hotspot_<ver>.tar.gz`）；
  checksum 取自 API 的 `package.checksum`，OSS 侧仍附同名 `.sha256`。
- 触发：`temurin.yml` 一个入口覆盖 8/17/21/25（`version` 留空全跑，填如 `21.0.14.1+2`
  按 major.minor 收窄），可勾选 `force`；temurin8 的 release 标识无法从版本推导，升级 8 仍须改
  config.yaml 的 `version` 与 `release_name`。
- OSS 路径：`oss://{bucket}/{prefix}/{filename}` + 同名 `.sha256`；默认前缀 `linux`。
- 本地验证：`scripts/jdk.sh temurin21 --local /home/bulain/ansible-deploy/files/linux`，
  不联网，结果写到 `out/jdk/packages/`。

决策与取舍见 `docs/adr/0006-jdk-upstream-mirror.md`。

## 目录

```
config.yaml                    唯一配置源
scripts/common.sh              源配置、下载校验、静态植入校验、打包
scripts/lib/archive.sh         归档完整性检查（gz / xz / zip）与下载残片判定
scripts/lib/el7.sh             el7 的 SCLo devtoolset 工具链引导（python / redis / valkey / haproxy 共用）
scripts/lib/oss.sh             OSS region 推导、凭据初始化、侧车读取与低速下载
scripts/lib/vendor.sh          nginx / OpenResty / HAProxy 的静态 vendor，以及 python / pgbackrest 自带依赖的构建
scripts/nginx.sh               nginx 构建（自带 openssl/pcre2/zlib/libxcrypt）
scripts/openresty.sh           OpenResty 构建（同样静态植入）
scripts/valkey.sh              valkey 构建
scripts/redis.sh               redis 构建
scripts/erlang.sh              Erlang/OTP 构建
scripts/python.sh              CPython 构建（PGO；全档位自带依赖，el7 用 devtoolset-10）
scripts/postgresql.sh          PostgreSQL 构建（含 contrib）
scripts/pgbackrest.sh          pgBackRest 构建（Meson/Ninja；全档位自带运行时依赖）
scripts/haproxy.sh             HAProxy 构建（同样静态植入四库）
scripts/orchestrator.sh        Orchestrator 构建（Go + cgo/vendored sqlite）
scripts/upstream-percona.sh    Percona 原件镜像同步（下载 -> 校验 -> OSS）
scripts/upstream_resolve.py    upstream 段 -> 待镜像文件清单
scripts/mirror.sh              上游发布件镜像通用驱动（下载 -> 校验 -> 上传，--section 选段）
scripts/mirror_resolve.py      monitoring/middleware/jdk 段 -> 待镜像清单（含上游资产查询）
scripts/monitoring.sh          监控段 shim 入口（-> mirror.sh --section monitoring；
                               组件名作参数）
scripts/middleware.sh          中间件段 shim 入口（-> mirror.sh --section middleware；
                               组件名作参数）
scripts/jdk.sh                 JDK 段 shim 入口（-> mirror.sh --section jdk；
                               temurin8/17/21/25 作参数）
scripts/transforms/            下载后转换脚本（make_mysql_minimal.sh：full -> minimal + strip）
scripts/gen_matrix.py          config.yaml -> Actions matrix
.github/workflows/_build.yml   可复用工作流（矩阵 -> 容器编译 -> OSS）
.github/workflows/nginx.yml    nginx 手动入口
.github/workflows/openresty.yml OpenResty 手动入口
.github/workflows/valkey.yml   valkey 手动入口
.github/workflows/redis.yml    redis 手动入口
.github/workflows/erlang.yml   erlang 手动入口
.github/workflows/python.yml   python 手动入口
.github/workflows/postgresql.yml PostgreSQL 手动入口
.github/workflows/pgbackrest.yml pgBackRest 手动入口
.github/workflows/haproxy.yml  HAProxy 手动入口
.github/workflows/orchestrator.yml Orchestrator 手动入口
.github/workflows/_upstream-percona.yml Percona 原件镜像可复用工作流
.github/workflows/percona-{server,xtrabackup,toolkit}.yml Percona 单组件镜像入口
.github/workflows/upstream-percona.yml Percona 全量镜像入口
.github/workflows/_mirror.yml          上游镜像可复用工作流（section 输入区分
                                       monitoring / middleware / jdk 三段）
.github/actions/prepare-pyyaml/        composite action：venv + PyYAML
.github/actions/install-ossutil/       composite action：ossutil v2（版本号唯一出处）
.github/workflows/<component>.yml      监控组件镜像入口（16 个）
.github/workflows/monitoring.yml       监控组件全量镜像入口
.github/workflows/<component>.yml      中间件镜像入口（silo / mcli / rustfs /
                                       rustfs-cli / rabbitmq-server / nacos-server / mysql / nexus）
.github/workflows/middleware.yml       中间件全量镜像入口（含 MySQL 交叉 strip 工具链）
.github/workflows/temurin.yml          JDK 镜像入口（8/17/21/25 一个入口，version 选版本）
.github/workflows/lint.yml             push / PR 触发的 actionlint + shellcheck + pytest
tests/                         pytest 离线测试（矩阵 / 解析器 / dry-run）与 requirements.txt
GLOSSARY.md                    术语
docs/adr/                      关键决策记录
```

## 校验步骤（容器内）

- 下载校验：源码包、Go SDK 与 vendor（openssl / pcre2 / zlib / libxcrypt）**不做哈希校验**，
  只做压缩包完整性自检（`gzip -t` / `xz -t`），用于拦截 HTTP 200 的 HTML 错误页；
  供应链完整性依赖 HTTPS 与上游站点信任。
- 静态植入：`readelf -d` 的 NEEDED 中不得出现 libssl/libcrypto/libpcre2/libz/libcrypt。
- 冒烟：`nginx -V` / `valkey-server --version`。
- 打包可复现：统一属主后 tar 固定 `--owner/--group/--numeric-owner` 与 `--mtime`
  （取 `SOURCE_DATE_EPOCH`，默认 0），tar ≥ 1.28 时再加 `--sort=name`；同一构建环境
  重跑得到逐字节相同的 tar.gz（el7 的 tar 1.26 无 `--sort=name`，只保证时间戳与属主一致）。
- 打包后生成 sha256，随产物一起上传。

## 静态检查与测试

push 到 `master` 与 PR 触发 `.github/workflows/lint.yml`：actionlint 校验全部 workflow，
shellcheck（`-S warning -x`）检查 `scripts/` 下的 bash，`py_compile` + pytest 跑离线用例
（`tests/`：矩阵生成、镜像清单解析、归档完整性兜底、全量 dry-run 冒烟）。本地同样可跑：

```bash
python3 -m venv .venv
.venv/bin/pip install -r tests/requirements.txt
.venv/bin/python -m pytest -q tests
```

## 已知限制

- el7 源已下线，构建时重写为 vault；`centos:7` 为官方多架构镜像（amd64 + arm64/v8）。若 runner 访问 vault 受限，改 `targets.el7.vault_base` 为镜像站。
  aarch64 的包由 AltArch SIG 的 AArch64 key（305d49d6）签名，`configure_repos` 会连同主 key（f4a80eb5）一起校验导入。
- `--with-http_v3_module` 需要具备 QUIC API 的 OpenSSL，故只在 el9/el10（openssl 3.5.9）启用；el7/el8 的 openssl 版本不满足。
- valkey / redis 的 el7 档位与 python 一样切到 SCLo devtoolset-10（gcc 10.2）编译：
  系统 gcc 4.8.5 缺少 8+/9+ 需要的 C11 atomics。malloc 统一用系统 libc
  （自带 jemalloc 在 el7 构建失败）。
- PostgreSQL 链接系统动态库（openssl / readline / zlib / libicu / systemd），不做静态植入；
  目标机需已安装对应 runtime 库。el7 的 gcc 4.8.5 可以编译 17.x。
- pgBackRest 使用 Meson + Ninja：构建脚本从 GitHub 下载 meson 与 ninja 源码在容器内运行/自举；
  el7/el8 的 python3 是 3.6，选 meson 0.55.3（也是 pgBackRest 要求的最低版本），el9/el10 用 1.5.2。
  el7 档位切 SCLo devtoolset-10（含 g++）。全档位自带运行时依赖：openssl / zlib / bzip2 / lz4 /
  zstd / libxml2 / libssh2 / libpq 全部从源码编成共享库装进 `/data/pgbackrest/lib` 并由 rpath 指回
  （libssh2、libzstd 强制启用，libsystemd 关闭）；目标机除 glibc 系列外无需预装对应库。
  libxml2 用 autotools 构建（2.15.4 的 meson 要求 >= 0.61，el7/el8 的 meson 0.55.3 不满足）。
- Python 3.13 全档位自带 runtime 依赖：openssl / zlib / bzip2 / xz(liblzma) / readline /
  ncurses 编译成共享库装进 `/data/python/lib`（rpath 指回），SQLite 3.54.1 与 libffi 3.5.2 编译成
  静态库分别链接进 `_sqlite3` 与 `_ctypes`；目标机除 glibc 系列（libc/libm/libpthread/libdl）外无需预装对应库。
  libffi 静态链入是因为它的 soname 随发行版变（libffi.so.6 / .so.7 / .so.8），动态链接的包
  在 soname 不同的目标机上 ctypes 会加载失败（如 BCLinux-21 只有 libffi.so.7）。
  `_uuid` 仍链接系统 libuuid。pip 由源码自带 wheel 安装，不联网。构建启用 PGO
  （`--enable-optimizations`，耗时约 2–3 倍）。
- Python 的 el7 档位：系统 gcc 4.8.5（C11 不完整）切到 SCLo devtoolset-10（gcc 10.2）编译，
  OpenSSL 用 `vendor.openssl` 的 1.1.1w（1.1.1 已 EOL，但 el7 档位维持不升）；devtoolset 来自
  centos-sclo-rh 仓库（同一 vault base，签名走 SCLo SIG key）。该档位另带共享 libxcrypt
  （`lib/libcrypt.so.1`）：el7 的系统 libcrypt 来自 glibc 2.17，不支持 bcrypt，
  ansible 的 `password_hash('bcrypt')` 会失败；python 二进制自带指向前缀 lib 的 rpath，
  ansible 进程 `dlopen("libcrypt.so.1")` 即命中前缀内那份，目标机无需环境变量。
- HAProxy 在 el8 及以上启用 QUIC（`USE_QUIC_OPENSSL_COMPAT`）；el7 的 OpenSSL 1.1.1w 不满足，关闭。
  el7 还需显式 `USE_KTLS=`：`TARGET=linux-glibc` 默认开 KTLS，而 3.10 内核头文件没有 `linux/tls.h`。
- HAProxy 的 el7 档位（含 arm64）用 SCLo devtoolset-10 编译：系统 gcc 4.8.5 在 aarch64 上
  编译原子操作会 ICE；vendored 四库同用新工具链。
- Orchestrator 用 `packages.<pkg>.go` 指定 Go SDK（按架构取官方 tarball，不校验哈希），
  源码包自带 vendor，构建不联网；cgo 依赖 gcc，产物动态依赖 glibc。
- ossutil 固定 v2（版本号只在 `.github/actions/install-ossutil/action.yml` 维护），
  双架构、静态链接，可在宿主机直接运行。
- 源码包、Go SDK 与 vendor 包不校验上游哈希（仅压缩包完整性自检）；上游被篡改或
  重打包时本仓库无法发现，供应链完整性依赖 HTTPS 与上游站点信任。

## License

MIT，见 [LICENSE](LICENSE)。
