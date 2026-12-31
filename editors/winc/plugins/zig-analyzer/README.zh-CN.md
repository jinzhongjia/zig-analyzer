# zig-analyzer

[English](README.md) · 简体中文

为 Zig 和 ZON 文件启动 [zig-analyzer](https://github.com/jinzhongjia/zig-analyzer) 语言服务器，提供
补全、编译器诊断、跳转到定义、查找引用、重命名、悬停提示、签名帮助、内联提示、代码操作、语义高亮和
格式化。官方 Zig 插件（`winc.zig`）提供构建、运行和测试命令，可以与本插件同时使用。

## 需要

- Winc 0.4.0 或更高版本，并打开“语言服务器”模块。
- `PATH` 中的 `zig-analyzer`。本插件只启动这一个程序。
  - macOS 和 Linux：`brew install jinzhongjia/tap/zig-analyzer`
  - Windows：`scoop bucket add jin https://github.com/jinzhongjia/scoop-bucket`，然后
    `scoop install jin/zig-analyzer`
  - Arch Linux：AUR 中的 `zig-analyzer-bin`
  - 或从 [GitHub](https://github.com/jinzhongjia/zig-analyzer/releases) 下载发布包
- `PATH` 中的 Zig 0.17.0 或 0.17.1。其他版本不会加载带 `build.zig` 的项目；项目之外的文件仍按单文件
  分析。

找不到服务器时，状态栏会显示未找到，插件页会列出它并给出安装说明的链接。在 macOS 和 Linux 上，
插件页还会提供“安装”，在终端中运行 `brew install jinzhongjia/tap/zig-analyzer`（需要你同意），结束后 Winc 会重新查找服务器。没有 Homebrew 时，请用其他方式安装。

## 使用

打开含有 `build.zig` 的文件夹，再打开其中的 Zig 文件。项目根目录是文件上层最近的含 `build.zig` 的文件夹，
因此位于子文件夹的项目（例如仓库中的 `app/build.zig`）无需单独打开那个子文件夹。没有 `build.zig`
时，以打开的文件夹为根。

在 `build.zig` 中 `@import` 尚未拉取的依赖时，服务器会提供快速修复（代码操作菜单），运行 `zig build --fetch`
并重启项目。在 `build.zig.zon` 里有 URL 但缺少哈希的依赖条目上，提供运行 `zig fetch` 并把哈希写进清单的
快速修复；只有 `path` 的依赖没有哈希修复。这些服务器命令由 Winc 自己执行，插件无需额外代码。

## 设置

设置写在 Winc 的 `config.json` 中 `lsp.servers` 下的 `zig-analyzer` 一项。结构与
[`zig-analyzer.default.zon`](https://github.com/jinzhongjia/zig-analyzer/blob/main/zig-analyzer.default.zon)
相同，改写成 JSON：`.build = .{ .args = .{"-Dfoo"} }` 写作 `{ "build": { "args": ["-Dfoo"] } }`。

```json
{
  "lsp": {
    "servers": {
      "zig-analyzer": {
        "settings": {
          "zig-analyzer": {
            "build": { "args": ["-Dtarget=aarch64-linux"] }
          }
        }
      }
    }
  }
}
```

`settings` 修改后会发给正在运行的服务器。`zig.path` 只在服务器启动时生效，可以写在
`initializationOptions` 中（不加 `zig-analyzer` 这一层），修改后服务器会重新启动。项目的
`.winc/config.json` 也接受同样的 `settings` 和 `initializationOptions`，Winc 会在用它们启动服务器
前询问。要随仓库共享设置，可以在项目根目录放 `zig-analyzer.zon`，它优先于编辑器的设置。

## 已知限制

- 无法使用服务器自带的视图（状态、文件状态、语法树、模块图）：插件不能发送自定义请求。
- 插件只能用 Homebrew 安装服务器。在 Windows 上或没有 Homebrew 时，请用上面的其他方式安装。

## 源码

本插件在 zig-analyzer 仓库的
[`editors/winc`](https://github.com/jinzhongjia/zig-analyzer/tree/main/editors/winc) 中开发，问题请
在那里报告。
