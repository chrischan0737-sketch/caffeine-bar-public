# 咖啡因 · Caffeine Bar

macOS 菜单栏工具，将定时保持唤醒与轻量系统监控放在一个咖啡杯图标里。

## 安装

需要 **Apple 芯片 Mac 和 macOS 26 或更新版本**。从 [Releases](../../releases) 下载 `CaffeineBar-1.2-macOS-arm64.zip`，解压后将「咖啡因.app」拖到「应用程序」，双击打开。运行时无需 Xcode、管理员服务或安装依赖。

当前安装包使用临时签名，尚未做 Apple 公证。首次打开可能被 Gatekeeper 拦截。确认软件来源可信后，可以按 [Apple 的说明](https://support.apple.com/zh-cn/102445) 在「隐私与安全性」中处理该 App 的首次打开。

## 使用

- 左键点击咖啡杯启停。内建 6／8 小时定时，只防止系统空闲睡眠，屏幕仍可熄灭和锁定。
- 右键或 Control＋单击打开面板。系统概览显示 CPU、内存、磁盘和近一分钟的网速。应用排行仅统计图形应用主进程的内存。
- 面板关闭时停止监控采样。监控数据仅在本机读取和展示。

## 从源码构建

安装 Xcode Command Line Tools 后，在仓库目录运行 `./build.sh`。生成的 App 位于 `build/咖啡因.app`。
