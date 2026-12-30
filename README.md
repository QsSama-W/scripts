# Scripts

常用运维脚本集合，兼容 Alpine / Debian 系统。

项目地址：https://github.com/QsSama-W/scripts

## 脚本列表

| 脚本 | 功能 |
|------|------|
| `menu.sh` | 脚本管理器（一键选择执行所有脚本） |
| **系统升级** | |
| `update12.sh` | Debian 11 升级到 Debian 12 |
| `update13.sh` | Debian 12 升级到 Debian 13 (Trixie) |
| `upgrade-debian.sh` | Debian 13 系统更新（带内存/磁盘检查） |
| **系统管理** | |
| `hostname.sh` | 修改主机名 |
| `cleanup.sh` | Debian/Alpine 系统垃圾清理 |
| `bbr.sh` | 启用 BBR 拥塞控制算法 |
| `wendu-monitor.sh` | Linux设备温度监控(仅物理机可用/测试版) |
| `jiance.sh` | 进程管理器 |
| `tmpfs.sh` | 配置2G的tmp缓存 |
| `cpuinfo-fix.sh` | CPU型号伪装 |
| `ssh-port-switch.sh` | SSH端口修改 |
| **网络 / IPv6** | |
| `v6set.sh` | IPv6 地址管理工具 |
| `v6dns.sh` | 纯V6机器自动配置NAT64 DNS |
| `open_v6_port.sh` | LXC/LXD 开放 IPv6 端口 |
| `throttle.sh` | 网络限速工具 |
| **转发 / 隧道** | |
| `install_ddns_go.sh` | 安装/更新 DDNS-GO |
| `cftun-setup.sh` | 安装CloudFlared Tunnel |
| `cftun-uninstall.sh` | 卸载CloudFlared Tunnel |
| `warp-v6only.sh` | 安装WARP(仅增加v4出口) |
| **安装 / 部署** | |
| `mount_www.sh` | 挂载数据盘到 /www |
| `frps_manager.sh` | 安装FRPS |
| `frpc_manager.sh` | 安装FRPC |
| `bt_panel.sh` | 宝塔面板[正式版]安装 |
| `bt_panel_12.sh` | 宝塔面板[稳定版]安装 |
| `bt-ipv6-fix.sh` | 宝塔面板v6访问修复 |
| `bt-ipv4-fix.sh` | 宝塔面板v4访问修复-IPv4 |
| `1panel.sh` | 1panel安装 |
| **测试** | |
| `nq_test.sh` | NodeQuality 节点质量测试 |
| `speed-test.sh` | 下载速度测试 |
| `ssh_cleanup.sh` | SSH密钥临时清理脚本 |


## 一键安装

### 脚本管理器（一键选择所有脚本）

一键拉取最新脚本列表并选择执行（Debian/Alpine 通用）：
```bash
wget -qO /tmp/menu.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/menu.sh?t=$RANDOM" && sh /tmp/menu.sh
```

### BBR 启用

Alpine / Debian 通用：
```bash
wget -O bbr.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/bbr.sh?t=$RANDOM" && bash bbr.sh
```

### 修改主机名

```bash
wget -O hostname.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/hostname.sh?t=$RANDOM" && bash hostname.sh
```

### 安装 DDNS-GO

需要 bash：
```bash
wget -O install_ddns_go.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/install_ddns_go.sh?t=$RANDOM" && bash install_ddns_go.sh
```

### LXC/LXD 开放 IPv6 端口

需要 bash：
```bash
wget -O open_v6_port.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/open_v6_port.sh?t=$RANDOM" && bash open_v6_port.sh
```

### IPv6 地址管理

需要 bash：
```bash
wget -O v6set.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/v6set.sh?t=$RANDOM" && bash v6set.sh
```

### Debian 11 升级到 Debian 12

需要 bash：
```bash
apt install -y wget && wget -O update12.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/update12.sh?t=$RANDOM" && bash update12.sh
```


### Debian 12 升级到 Debian 13

需要 bash：
```bash
apt update && apt install -y wget && wget -O update13.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/update13.sh?t=$RANDOM" && bash update13.sh
```

### 纯V6机器配置NAT64 DNS

需要 bash：
```bash
wget -O v6dns.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/v6dns.sh?t=$RANDOM" && bash v6dns.sh
```

### 下载速度测试

需要 bash：
```bash
wget -O speed-test.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/speed-test.sh?t=$RANDOM" && bash speed-test.sh
```

### 挂载数据盘到/www

需要 bash：
```bash
wget -O mount_www.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/mount_www.sh?t=$RANDOM" && bash mount_www.sh
```

### 系统垃圾清理

Debian / Alpine 通用，需要 bash：
```bash
wget -O cleanup.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/cleanup.sh?t=$RANDOM" && bash cleanup.sh
```

### Debian 13 系统更新

需要 bash（自动检查内存≥1G、磁盘≥10G）：
```bash
wget -O upgrade-debian.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/upgrade-debian.sh?t=$RANDOM" && bash upgrade-debian.sh
```

### NodeQuality 节点测试

Debian / Alpine 通用：
```bash
# nq_test.sh
command -v apk >/dev/null && apk add curl && bash <(curl -sL https://run.NodeQuality.com) || (apt update && apt install -y curl && bash <(curl -sL https://run.NodeQuality.com))
```

### 网络限速工具

Debian / Alpine 通用：
```bash
# throttle.sh
wget -O- https://raw.githubusercontent.com/QsSama-W/Throttle/main/install.sh?t=$RANDOM | sh
```

### 安装CloudFlared Tunnel

仅在Debian使用：
```bash
wget -O cftun-setup.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/cftun-setup.sh?t=$RANDOM" && bash cftun-setup.sh
```

### 卸载CloudFlared Tunnel

仅在Debian使用：
```bash
wget -O cftun-uninstall.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/cftun-uninstall.sh?t=$RANDOM" && bash cftun-uninstall.sh
```

### 宝塔面板[正式版]安装

Debian / Ubuntu 通用：
```bash
# bt_panel.sh
wget -O install_panel.sh https://download.bt.cn/install/install_panel.sh && bash install_panel.sh ed8484bec
```

### 宝塔面板[稳定版]安装

Debian / Ubuntu 通用：
```bash
# bt_panel_12.sh
wget -O install.sh https://download.bt.cn/install/installStable_12.sh && bash install.sh 3Tmtilpm
```

### 1panel安装

Debian / Ubuntu 通用：
```bash
# 1panel.sh
bash -c "$(curl -sSL https://resource.fit2cloud.com/1panel/package/v2/quick_start.sh)"
```

### Linux设备温度监控

Debian / Ubuntu 通用：
```bash
# wendu-monitor.sh
wget -O wendu-monitor.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/wendu-monitor.sh?t=$RANDOM" && bash wendu-monitor.sh
```

### 安装FRPS

Debian / Ubuntu 通用：
```bash
# frps_manager.sh
wget -O frps_manager.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/frps_manager.sh?t=$RANDOM" && bash frps_manager.sh
```

### 安装FRPC

Debian / Ubuntu 通用：
```bash
# frpc_manager.sh
wget -O frpc_manager.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/frpc_manager.sh?t=$RANDOM" && bash frpc_manager.sh
```

### 进程管理器

Debian / Ubuntu 通用：
```bash
# jiance.sh
wget -O jiance.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/jiance.sh?t=$RANDOM" && bash jiance.sh
```

### 配置tmp缓存

Debian / Ubuntu 通用：
```bash
# tmpfs.sh
wget -O tmpfs.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/tmpfs.sh?t=$RANDOM" && bash tmpfs.sh
```

### CPU型号伪装

Debian / Ubuntu 通用：
```bash
# cpuinfo-fix.sh
wget -O cpuinfo-fix.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/cpuinfo-fix.sh?t=$RANDOM" && bash cpuinfo-fix.sh
```

### SSH密钥临时清理脚本

Debian / Ubuntu 通用：
```bash
# ssh_cleanup.sh
wget -O ssh_cleanup.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/ssh_cleanup.sh?t=$RANDOM" && bash ssh_cleanup.sh
```

### WARP安装

Debian / Ubuntu 通用：
```bash
# warp-v6only.sh
wget -O warp-v6only.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/warp-v6only.sh?t=$RANDOM" && bash warp-v6only.sh
```

### 宝塔面板v6访问修复

Debian / Ubuntu 通用：
```bash
# bt-ipv6-fix.sh
wget -O bt-ipv6-fix.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/bt-ipv6-fix.sh?t=$RANDOM" && bash bt-ipv6-fix.sh
```

### 宝塔面板v4访问修复

Debian / Ubuntu 通用：
```bash
# bt-ipv4-fix.sh
wget -O bt-ipv4-fix.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/bt-ipv4-fix.sh?t=$RANDOM" && bash bt-ipv4-fix.sh
```


### SSH端口修改

Debian / Ubuntu 通用：
```bash
# ssh-port-switch.sh
wget -O ssh-port-switch.sh "https://raw.githubusercontent.com/QsSama-W/scripts/main/ssh-port-switch.sh?t=$RANDOM" && bash ssh-port-switch.sh
```