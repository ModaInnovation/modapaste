<h1 align="center">modaPaste</h1>

<p align="center">
  <strong>Mac 原生剪贴板历史</strong><br>
  搜索刚刚复制的内容，固定常用片段，按一个快捷键再次粘贴。
</p>

<p align="center">
  <a href="https://modainnovation.com/downloads/modapaste/zh"><strong>下载 Mac 版</strong></a> ·
  <a href="https://modainnovation.com/modapaste/zh">官网</a> ·
  <a href="README.md" lang="en">English</a>
</p>

modaPaste 是免费开源的 **Paste 平替**，可以看看[两者的对比](https://modainnovation.com/compare/paste-alternative/zh)。它属于 Moda 系列，一套免费开源的 [Setapp 平替](https://github.com/ModaInnovation)。

modaPaste 是一款本地优先的剪贴板管理工具，适用于搭载 Apple 芯片、运行 macOS 15 或更高版本的 Mac。它常驻菜单栏，按 **⌥⌘V** 打开。

## 功能

- 自动记录文字、链接和图片，并支持搜索。
- 在屏幕底部以卡片横排显示历史，也可以在设置里换成列表，并选择居中、跟随光标或锚定菜单栏。
- 打开即选中第一条，用方向键切换，按回车粘贴回刚才使用的 App，按空格预览大图，直接输入文字即可搜索。
- 在「设置 → 剪贴板 → 暂存架」中选择「拖动即显示」，拖起内容时暂存架就会出现在指针旁。也可保留默认的「摇动或靠边」，或选「仅手动」从菜单栏打开。
- 按 **⌥⇧⌘C** 开启粘贴栈，连续复制多项。授权自动粘贴后，切到目标应用按 **⌘V** 逐项粘贴。粘完自动退出，也可再按 **⌥⇧⌘C** 取消。浮窗会显示当前可用的快捷键。
- 固定常用内容，让它们保持在列表顶部。
- 复制敏感内容前可以暂停记录。
- 自定义历史记录数量，以及是否跨次启动保存。
- 跟随系统语言使用简体中文或 English。

## 本机构建

modaPaste 使用 Swift、AppKit、SwiftUI 和 Sparkle 2.11.0。需要搭载 Apple 芯片、安装 Xcode 26.3 或更新版本并带有 macOS 15 SDK 的 Mac。

    bash Tests/run.sh
    ./setup-signing.sh
    ./build.sh

首次构建会创建本机签名身份，后续构建复用该身份。签名材料默认保存在 `~/agent-output/secrets/modaPaste/build`，App 包和 DMG 位于 `~/agent-output/apps/modaPaste`。可以通过 `MODAPASTE_SIGNING_DIR` 和 `MODAPASTE_OUTPUT_DIR` 覆盖路径。

[macOS 工作流](.github/workflows/macos.yml) 在分支推送和 PR 上并行测试、编译，并验证签名、打包和版本递增。发布前先确认对应提交通过了 `main` 检查，再推送递增的 `v主版本.次版本.修订号` 标签。

仓库变量 `MODAPASTE_LOCAL_SIGNING=true` 时，在同一提交上用本机密钥签名并发布。设置 `MODAPASTE_OUTPUT_DIR` 为产物目录，调用 [`ModaInnovation/.github`](https://github.com/ModaInnovation/.github) 中的 `scripts/macos/local-release.sh`（传入版本标签与上一版 `appcast.xml` 路径，首发时传入 `--first`）。发布后，工作流会验证公开下载文件。

使用 GitHub 托管签名时，移除上述变量并在 `macos-release` 环境配置 `MODAPASTE_KEYCHAIN_BASE64`、`MODAPASTE_KEYCHAIN_PASSWORD`、`MODAPASTE_SIGNING_CERT_SHA256` 和 `SPARKLE_PRIVATE_KEY`。推送标签会触发自动发布。

应用需要搭载 Apple 芯片、运行 macOS 15 或更高版本的 Mac。向其他 App 粘贴时使用 macOS 辅助功能输入事件。

## 许可证

Apache License 2.0

文中提到的其他产品名称是各自所有者的商标，与 Moda Innovation 没有关联。
