<p align="center"><a href="README.md">English</a> · <b>简体中文</b></p>

<p align="center">
  <img src="assets/icon/imux-icon-1024.png" width="128" alt="iMux 图标">
</p>

<h1 align="center">iMux</h1>

<p align="center">
  <b>不用学 tmux 的 tmux。</b><br>
  会话跑在 tmux 里的原生 macOS 终端：关掉、崩溃、升级 App，所有 shell 都还在跑。
</p>

<p align="center">
  <a href="https://github.com/InventoWise/imux-releases/releases/latest">下载</a> ·
  <a href="https://imux.iboto.org">官网</a>
</p>

---

<!-- 截图：把 2 倍图放到 docs/images/screenshot.png 后取消注释。
<p align="center"><img src="docs/images/screenshot.png" width="900" alt="iMux 窗口"></p>
-->

## 为什么做 iMux

大多数终端的 shell 归窗口所有：窗口一关，活就没了。tmux 能解决这个问题，但要先学前缀键和 `attach` / `detach`。

iMux 是 tmux 的图形前端，通过 tmux **控制模式**（`tmux -CC`）连接。session、window、pane 的唯一状态源是 tmux，iMux 自己不存导航状态。所以：

- **App 没了，东西不丢。** 退出、重开、装更新之后，session、pane 和里面跑着的程序都还在。
- **就是你在用的那个 tmux。** 在 iMux 里建的 session，在别的终端里 `tmux ls` 也看得见，反过来也一样。
- **不需要会 tmux。** 新建、改名、分屏、关闭都用鼠标和常见的快捷键。

## 功能

- **会话侧栏**：按项目目录分组，可就地搜索（session、window、目录名）。
- **原生终端渲染**（[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)）：⌘ 点击开链接、⌘F 搜索、右键菜单、按会话的命令历史。
- **Shell 集成**（zsh / bash，需手动接入）：每条命令的退出码和耗时，失败的命令在侧栏标出来。
- **端口视图**（⇧⌘P）：本机全部 TCP 监听、各归哪个 pane，端口被占时一键停止 / 重启。
- **运行手册**（⇧⌘R）：iMux 见你跑过的命令按项目归好，一键重跑；重启电脑后恢复上次的会话。
- **快速启动**（⇧⌘K），以及 Finder 右键「在 iMux 中打开」。
- **应用内更新**（[Sparkle](https://sparkle-project.org)）：退出时安装，不打断正在跑的会话。
- 界面支持简体中文和英文，浅色 / 深色外观。

## 系统要求

- macOS 14 Sonoma 或更高（Apple 芯片与 Intel 都支持）
- tmux 3.3 或更高。iMux 不自带 tmux，用的是你机器上那一份：`brew install tmux`。没装或版本太低时，iMux 会给出对应的安装 / 升级命令。

## 安装

从 [最新版本](https://github.com/InventoWise/imux-releases/releases/latest) 下载 `iMux-<版本>.dmg`，打开后把 iMux 拖进「应用程序」。安装包使用 Developer ID 签名，并经过 Apple 公证。

## 从源码构建

开发和测试用的是 Xcode 26.3（Swift 6.2）；更早的 Swift 6 工具链可能也能编译，但没有测过。

```bash
git clone https://github.com/InventoWise/imux.git
cd imux
swift build
./scripts/run-app.sh            # 打包 .build/iMux.app 并启动
```

`run-app.sh` 连的是你真实的 default tmux server。想在不碰它的情况下试，用隔离的 socket：

```bash
MUX_SOCKET=imux-dev .build/iMux.app/Contents/MacOS/iMux
```

从 `.build/` 运行的版本不检查更新。

## 测试

```bash
scripts/gate.sh                 # 按改动自动定档：只改文档跳过；界面 / 逻辑跑单元测试；核心跑全部
swift test --filter 'TmuxCoreTests.TmuxEscapingTests'
```

端到端测试起的是名为 `imux-*` 的私有 socket 上的真实 tmux，从不碰你的 default server。详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 架构

```
TmuxCore      控制模式协议：分帧、解析、命令队列、事件分发（无依赖）
TmuxRender    tmux 输出 → SwiftTerm
PortForensics lsof / ps / docker → 端口归哪个 pane（只依赖 Foundation）
CommandBook   进程观察 → 运行手册条目（只依赖 Foundation，规则全是纯函数）
IMuxUI        SwiftUI 界面：连接、侧栏、pane、设置（做成 library，便于无界面测试）
IMuxUpdater   Sparkle 集成
IMuxApp       只有 main.swift
```

设计文档：[docs/mux-design.md](docs/mux-design.md) · Shell 钩子：[docs/shell-integration.md](docs/shell-integration.md) · 版本说明：[docs/release-notes](docs/release-notes)

## 参与贡献

欢迎提 Issue 和 PR，动手前请先读 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题见 [SECURITY.md](SECURITY.md)。

## 许可证

iMux 采用 [Apache License 2.0](LICENSE)。「iMux」名称与图标是 InventoWise LLC 的商标，不在许可范围内：fork 后发布须换名字和图标。第三方声明见 [NOTICE](NOTICE)。
