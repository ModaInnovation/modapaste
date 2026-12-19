<h1 align="center">modaPaste</h1>

<p align="center">
  <strong>Mac 原生剪贴板历史</strong><br>
  搜索刚刚复制的内容，固定常用片段，按一个快捷键再次粘贴。
</p>

modaPaste 是一款本地优先的剪贴板管理工具，适用于搭载 Apple 芯片、运行 macOS 15 或更高版本的 Mac。它常驻菜单栏，按 **⌥⌘V** 打开。

## 功能

- 自动记录文字、链接和图片，并支持搜索。
- 按回车将第一条匹配结果粘贴回刚才使用的 App。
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

[macOS 工作流](.github/workflows/macos.yml) 会在分支推送和 PR 上并行运行测试与编译，并校验临时 App 签名、DMG、Sparkle 更新签名、首发版本、版本递增和下载完整性。在通过 `main` 检查的对应提交上推送递增的 `v主版本.次版本.修订号` 标签，工作流会创建 GitHub Release。

`macos-release` 环境使用 `MODAPASTE_KEYCHAIN_BASE64`、`MODAPASTE_KEYCHAIN_PASSWORD`、`MODAPASTE_SIGNING_CERT_SHA256` 和 `SPARKLE_PRIVATE_KEY`。

应用需要搭载 Apple 芯片、运行 macOS 15 或更高版本的 Mac。向其他 App 粘贴时使用 macOS 辅助功能输入事件。

## 许可证

Apache License 2.0
