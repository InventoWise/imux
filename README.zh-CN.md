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

<p align="center">
  <img src="docs/images/zh/window.png" width="900" alt="iMux 窗口：左侧按项目分组的会话，右侧是正在运行的开发服务器"><br>
  <sub>示意图，照真实界面绘制，项目名为虚构。</sub>
</p>

## 为什么做 iMux

大多数终端的 shell 归窗口所有：窗口一关，活就没了。tmux 能解决这个问题，但要先学前缀键和 `attach` / `detach`。

iMux 是 tmux 的图形前端，通过 tmux **控制模式**（`tmux -CC`）连接。session、window、pane 的唯一状态源是 tmux，iMux 自己不存导航状态。所以：

- **App 没了，东西不丢。** 退出、重开、装更新之后，session、pane 和里面跑着的程序都还在。
- **就是你在用的那个 tmux。** 在 iMux 里建的 session，在别的终端里 `tmux ls` 也看得见，反过来也一样。
- **不需要会 tmux。** 新建、改名、分屏、关闭都用鼠标和常见的快捷键。

## 功能

<table>
<tr>
<td width="50%" valign="top">
<img src="docs/images/zh/status.png" alt="一眼看出哪个终端出了问题">
<h4>一眼看出哪个终端出了问题</h4>
侧栏会标出失败的命令、自己退出的程序、还在跑但输出了报错的服务，以及每个会话的内存占用（超过 100MB 显示，超过 1GB 变红）。
</td>
<td width="50%" valign="top">
<img src="docs/images/zh/ports.png" alt="端口被谁占了，一查就知道">
<h4>端口被谁占了，一查就知道</h4>
端口被占时，iMux 会找出占用它的程序、目录和所在终端，可以跳过去、停止或重启。查看全部端口：<kbd>⇧⌘P</kbd>。
</td>
</tr>
<tr>
<td width="50%" valign="top">
<img src="docs/images/zh/scripts.png" alt="在菜单里跑 package.json 脚本">
<h4>在菜单里跑 package.json 脚本</h4>
右键终端、会话或目录就能列出脚本，自动识别 pnpm、yarn、bun、npm。有程序在跑时会先问你要不要停。
</td>
<td width="50%" valign="top">
<img src="docs/images/zh/runbook.png" alt="电脑重启后，全部恢复回来">
<h4>电脑重启后，全部恢复回来</h4>
运行手册（<kbd>⇧⌘R</kbd>）会记下你跑过的服务、隧道、监听命令和各自的目录，重启后可以重建会话、重新启动这些命令。
</td>
</tr>
<tr>
<td width="50%" valign="top">
<img src="docs/images/zh/files.png" alt="不用敲 cd、ls，也能翻目录">
<h4>不用敲 cd、ls，也能翻目录</h4>
点一下终端上方的路径就展开文件列表：搜索、排序、显示隐藏文件，一键让终端 cd 过去，右键文件可以查看、跟随或编辑。
</td>
<td width="50%" valign="top">
<img src="docs/images/zh/mouse.png" alt="鼠标用起来和别的 Mac 应用一样">
<h4>鼠标用起来和别的 Mac 应用一样</h4>
选中文字就已经复制；⌘ 点击打开链接；<kbd>⌘F</kbd> 查找时所有匹配一起高亮；点一下正在输入的命令，光标就移过去（需开启可选的 shell 钩子）。
</td>
</tr>
</table>

### 把终端交给你的编程 agent

右键会话，点「拷贝 tmux api ($8)」，粘贴给 Codex、Claude Code 或任何能执行 shell 命令的 agent。它用普通的 tmux 命令直接在这个终端里操作，每一行你都看得到，随时可以接手。会话改名后 ID 也不变。

<p align="center"><img src="docs/images/zh/agent.png" width="900" alt="把终端交给你的编程 agent"></p>

### 还有这些

- **侧栏搜索**：按会话、window、目录名查找；**快速启动**（<kbd>⇧⌘K</kbd>）：用键盘启动任何一条保存过的命令。
- **每个会话单独的命令历史**，以及每条命令的退出码和耗时（需开启可选的 zsh / bash 钩子）。
- **从 Finder 打开**：右键文件夹，选「在 iMux 中打开」。
- **自动切到英文输入**：开着中文输入法进入终端时，自动切成英文。
- **关之前先问你**：终止会话前列出会被停掉的程序，默认按钮是「取消」。
- **运行手册不存密钥**：命令参数里的 token、密码会先去掉再保存。
- **解释 `^[[A`**：程序没有在读键盘时，告诉你是哪个程序，以及怎么结束它。
- **应用内更新**（[Sparkle](https://sparkle-project.org)）：退出时安装，不打断正在跑的会话。
- 原生渲染（[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)）；简体中文与英文；浅色 / 深色外观。

## 和其他终端比一比

现在用的终端已经够用，就不用换。下面是它们不一样的地方。

| | iMux | iTerm2 | Warp | Wave | macOS 终端 |
|---|---|---|---|---|---|
| **退出 app 之后** | 程序继续运行 | 按 ⌘Q 默认会停掉程序；崩溃、升级后，或用 `tmux -CC` 启动时会保留 | 恢复窗口、标签页和最近的输出，运行中的程序不保留 | 本地程序只在 Wave 打开时运行；持久会话仅支持 SSH | 程序会被停掉 |
| **电脑重启之后** | 重建会话和目录，确认后重新启动命令 | 恢复窗口和里面的内容 | 恢复窗口、标签页和最近的输出；保存的标签页配置可以运行命令 | 恢复已保存工作区的标签页、布局和历史 | macOS 可以重新打开窗口 |
| **tmux** | 直接建立在 tmux 上，不用学命令 | 输入 `tmux -CC` 后变成原生窗口 | 当作普通程序运行 | 当作普通程序运行 | 当作普通程序运行 |
| **端口被占用** | 告诉你是哪个程序、目录和终端，可直接停止或重启 | — | — | 有进程列表，可发送信号，不显示端口 | — |
| **package.json 脚本** | 在右键菜单里直接列出 | — | — | — | — |
| **内置 AI** | 没有；可以把终端交给你自己的 agent | 有 AI 对话，用自己的 key | 有，内置 agent | 有，用自己的 key | — |
| **支持的系统** | macOS 14 及以上 | macOS | macOS、Windows、Linux | macOS、Windows、Linux | macOS |
| **账号与源码** | 不用账号，开源 | 不用账号，开源 | 账号可选，客户端开源 | 不用账号，开源 | 系统自带 |

**这些情况更适合用别的**

- 想要终端里自带 AI：选 **Warp** 或 **Wave**
- 要在 Windows 或 Linux 上用：选 **Warp** 或 **Wave**（[iMux 的 Windows 版](docs/windows.md)在计划中，现在还不能用）
- 熟悉 tmux，而且想什么都能自己调：选 **iTerm2**

<sub>依据各产品官方文档，核对于 2026 年 12 月 22 日。「—」表示这些文档里没有提到该功能。来源：<a href="https://iterm2.com/documentation-restoration.html">iTerm2 会话恢复</a>、<a href="https://iterm2.com/documentation-tmux-integration.html">iTerm2 tmux</a>、<a href="https://docs.warp.dev/terminal/sessions/session-restoration/">Warp 会话恢复</a>、<a href="https://docs.warp.dev/terminal/windows/tab-configs/">Warp 标签页配置</a>、<a href="https://docs.waveterm.dev/durable-sessions">Wave 持久会话</a>、<a href="https://docs.waveterm.dev/widgets">Wave 组件</a>、<a href="https://support.apple.com/guide/terminal/change-profiles-shell-settings-trmlshll/mac">Apple 终端</a>。发现过时的内容，欢迎<a href="https://github.com/InventoWise/imux/issues">告诉我们</a>。</sub>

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

## Windows 版：欢迎一起做

iMux 目前只支持 macOS。我们计划做一个 Windows 版，连接 WSL 里的 tmux：原型已经做完并测过，正式的产品还没有开始写。[计划和当前进度](docs/windows.md)（英文）写明了做完了什么、下一步是什么、哪些事你现在就能接手。

不写代码也能帮忙。我们最缺的一个结果是：在 **WSL2** 上关掉所有窗口之后，tmux 还在不在。有一台 Windows 电脑、跑几条命令就能测。会 Rust、Tauri 或 xterm.js 的朋友也同样欢迎。Issue 和 PR 用中文写就可以。

## 参与贡献

欢迎提 Issue 和 PR，动手前请先读 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题见 [SECURITY.md](SECURITY.md)。

## 许可证

iMux 采用 [Apache License 2.0](LICENSE)。「iMux」名称与图标是 InventoWise LLC 的商标，不在许可范围内：fork 后发布须换名字和图标。第三方声明见 [NOTICE](NOTICE)。
