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

    swift test
    swift build -c release
    ./build.sh

`./build.sh` 会生成经过本机临时签名的 App 包和可拖入“应用程序”的 DMG，产物位于 `~/agent-output/apps/modaPaste/`。

需要搭载 Apple 芯片、运行 macOS 15 或更高版本的 Mac。向其他 App 粘贴时使用 macOS 辅助功能输入事件。

## 许可证

Apache License 2.0
