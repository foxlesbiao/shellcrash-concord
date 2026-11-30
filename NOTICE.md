# 来源与许可（NOTICE）

本仓库分发的内容来自三个上游项目，均保留其原始许可：

| 部分 | 上游 | 许可 | 对应源码 |
|---|---|---|---|
| 管理脚本（`ShellCrash/`，含本仓库补丁） | [juewuy/ShellCrash](https://github.com/juewuy/ShellCrash) | GPL-3.0 | 同仓库；本仓库的改动见 `patches/shellcrash-concord.patch` |
| 内核二进制 `concord-*.gz` | [chen08209/concord](https://github.com/chen08209/concord) | GPL-3.0-or-later | 上游仓库 |
| 内核二进制构建与低内存补丁 | [user-7392/nikki-concord](https://github.com/user-7392/nikki-concord) | GPL-3.0-or-later | 同仓库（本仓库的二进制即从其 release 的 ipk 中提取，未改动） |

GPL 要求分发二进制时提供对应源码。本仓库通过以下方式履行：

- 二进制原样取自 `nikki-concord` 的 release，未做任何修改；每个 release 页面标注了
  提取时的上游 tag，可据此取得完全对应的源码。
- 本仓库自己的安装/测试脚本以 MIT 发布（见 `LICENSE`），不改变被分发二进制与
  ShellCrash 脚本的 GPL 许可。

如需书面源码要约，请在本仓库开 issue。
