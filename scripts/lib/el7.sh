#!/usr/bin/env bash
# el7 专用工具链引导（SCLo devtoolset）。由 scripts/common.sh source；
# 调用方须先执行 configure_repos，vault 基址与 CentOS-7 主 key 才已就绪。

# el7_enable_devtoolset：安装 devtoolset-10 并切换当前 shell 的编译环境。
# el7 的 gcc 4.8.5 只有部分 C11（缺 stdatomic 等），Python 3.13 / redis 8 /
# valkey 9 都编不过；aarch64 的 SCLo 最高只有 devtoolset-10，两架构统一用 10。
#
# SCLo 在 vault 的 base/updates/extras 之外，签名用 SIG key（centos-release-scl
# 自带，yum 安装它时已按 CentOS-7 主 key 校验）。包自带的 repo 文件指向已下线的
# mirrorlist，删掉后用同一 vault base 重写。
el7_enable_devtoolset() {
  local sclo_key vault sclo_base
  install_packages centos-release-scl centos-release-scl-rh
  sclo_key=/etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-SIG-SCLo
  [ -s "$sclo_key" ] || die "缺少 SCLo SIG key: ${sclo_key}"
  vault="${EL7_VAULT_BASE:-https://vault.centos.org}"
  if [ "$(uname -m)" = "aarch64" ]; then
    sclo_base="${vault}/altarch/7.9.2009/sclo/aarch64"
  else
    sclo_base="${vault}/centos/7.9.2009/sclo/x86_64"
  fi
  rm -f /etc/yum.repos.d/CentOS-SCLo-*.repo
  cat > /etc/yum.repos.d/CentOS-SCLo-Vault.repo <<REPO
[centos-sclo-rh]
name=CentOS-7 Vault - SCLo rh
baseurl=${sclo_base}/rh/
gpgcheck=1
gpgkey=file://${sclo_key}
enabled=1

[centos-sclo-sclo]
name=CentOS-7 Vault - SCLo sclo
baseurl=${sclo_base}/sclo/
gpgcheck=1
gpgkey=file://${sclo_key}
enabled=1
REPO
  install_packages devtoolset-10-gcc
  # enable 脚本对 MANPATH 没做空值保护，set -u 下直接 source 会报 unbound variable
  set +u
  . /opt/rh/devtoolset-10/enable
  set -u
  gcc --version | awk 'NR==1' >&2
}
