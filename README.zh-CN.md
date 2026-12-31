<h1 align="center">modaPaste</h1>

<p align="center">
  <strong>Mac 原生剪贴板管理工具</strong><br>
  从不同应用收集素材，整组拖走，或按顺序逐项粘贴。
</p>

<p align="center">
  <a href="https://modainnovation.com/downloads/modapaste/zh"><strong>下载 Mac 版</strong></a> ·
  <a href="https://modainnovation.com/modapaste/zh">官网</a> ·
  <a href="README.md" lang="en">English</a>
</p>

modaPaste 是免费开源的 **Paste 平替**，可以看看[两者的对比](https://modainnovation.com/compare/paste-alternative/zh)。它属于 Moda 系列，一套免费开源的 [Setapp 平替](https://github.com/ModaInnovation)。

modaPaste 是一款本地优先的剪贴板管理工具，适用于搭载 Apple 芯片、运行 macOS 15 或更高版本的 Mac。它常驻菜单栏，按 **⌥⌘V** 打开。

## 功能

- 在本机记录文字、链接、图片、文件和颜色，按内容或来源应用搜索。
- 在屏幕底部以卡片横排显示历史，也可以在设置里换成列表，并选择居中、跟随光标或锚定菜单栏。
- 打开即选中第一张卡片，用方向键切换，按空格大图预览。直接键入即可搜索，输入时用 **⌘Y** 预览。
- 固定常用内容，让它们保持在列表顶部。
- 复制敏感内容前可以暂停记录。
- 自定义历史记录数量，以及是否跨次启动保存。
- 跟随系统语言使用简体中文或 English。

## 从不同应用收集素材

1. 按 **⌥⌘V**，输入「预览」，找到从「预览」复制的照片。按住 **⌘** 点选多张卡片，或按住 **⇧** 点选一段。勾选标记会显示哪些内容将一起拖走。
2. 拖动照片时，摇动鼠标或移到屏幕边缘，松手放入暂存架。再从访达拖入一个文件。想让暂存架一拖就出现在指针旁，可在「设置 → 剪贴板 → 暂存架」里选「拖动即显示」。选「仅手动」时，从菜单栏打开。
3. 把「拖出全部」拖进邮件草稿，一次添加整组附件。也可只拖一项或选中几项。拖出成功后，对应内容从架上移除。锁定暂存架即可重复取用。

## 按顺序填写拍摄单

把地点、集合时间、道具分批拖到暂存架。点一下暂存架标题栏，按回车整组加入粘贴栈。架上有选区时，只加入所选项。同批文件即使先后准备好，默认也按拖入顺序出栈。

也可以按 **⌥⇧⌘C** 开栈，连续复制多项。浮窗标出下一项、剩余数量和可用快捷键，默认在右下角，可在「设置 → 剪贴板」里选四个位置之一。

- 在「设置 → 剪贴板 → 自动粘贴到原应用」授权辅助功能后，历史面板按回车即可直接粘贴。关闭历史面板，切到目标应用，栈内有内容时，每移到一个输入框就按一次 **⌘V**。
- 若浮窗显示 **⌥⇧⌘V**，用它取出下一项。未授权自动粘贴时，取出后再按 **⌘V** 手动粘贴。
- 粘完自动退出，也可在历史面板外按 **⌥⇧⌘C** 取消。锁屏或休眠会清空暂存架和粘贴栈。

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
