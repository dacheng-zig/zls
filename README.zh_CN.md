<div align="center">

# zls

**小而美、零外部依赖的 Zig 0.17 原生语言服务器（LSP）。**

[![Zig 0.17.1+](https://img.shields.io/badge/zig-0.17.1%2B-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Dependencies: Zero](https://img.shields.io/badge/dependencies-zero-brightgreen.svg)](#为什么做这个项目)

[English](README.md) | **简体中文**

</div>

---

`zls` 是一个面向 **Zig 0.17+** 从零构建的独立语言服务器（并非 [`zigtools/zls`](https://github.com/zigtools/zls) 的分支）。它围绕三条硬约束设计：**深模块架构**（严格无环的 5 个核心模块）、**面向数据设计（DOD）**，以及**直连 Zig 0.17 原生构建系统协议（`zig build --listen=-`）**。

## 为什么做这个项目

- **纯 Zig 0.17 原生，零外部依赖** — 端到端复用标准库（`std.zig`、`std.Build.Configuration`、`std.Io`），`ReleaseFast` 编译产出单一 **~2.0 MB** 静态二进制。
- **原生二进制 BSP，告别 `build_runner.zig` 注入** — 维护 4 槽 LRU 多子项目常驻 `zig build --listen=-` 会话池（支持 Monorepo 最近 `build.zig` 发现），冷启动零构建提取 `b.addOptions()`，无 `check` 步骤时智能回退至 `.compile` 步骤（跳过 `install` 复制），跨步骤诊断自动去重，按模块与 `build.zig` 严格隔离依赖边，并原生支持 `watch` 与 `test`。
- **三阶段推/拉一体诊断** — 编辑时实时给出语法错误（`zls.ast`）与进程内 ZIR 降级错误（`zls.zir`，未使用符号自动标注 `DiagnosticTag.unnecessary`），保存时经由常驻 `zig.bsp` 返回编译器真值；同时支持推送与 LSP 3.17 拉取诊断。
- **亚毫秒级交互手感** — 基于内容哈希的增量文档、扁平 DOD 作用域/声明表、零堆分配泛型实参环境（`TypeEnv`，支持 `std.MultiArrayList(T)` 与 `std.mem.zeroInit`）、主机 ABI 内存布局计算，以及 `O(viewport)` 视口级语义高亮。

## 开箱即用的核心能力

| 能力域 | 主要特性 |
| :--- | :--- |
| **导航与代码理解** | 富悬停（预览容器字段/变体、`size`/`align`/`padding` 内存布局与 `comptime` 编译期值）、定义 / 声明 / 类型定义跳转（含 `error.<Name>` 与 `.zon` 字段）、跨文件引用、调用层次（Call Hierarchy）、`.zig`/`.zon` 文档与工作区符号、`@import` / `@embedFile` 直达链接 |
| **补全与编辑辅助** | 智能排序补全（成员链、结构体 `.field = ` 含 `foo(.{ .| })` 与 `zeroInit(T, .{ .| })`、`return error.|` 与剪枝后的 `switch` 枚举/错误集标签、Zig 0.17 `@builtin`、`@import` 路径、Snippet 与 9 种后缀模板）、懒加载 `completionItem/resolve`、签名提示、可点击跳转且自动截断的内联提示（跳过 `// zig fmt: off` 区域；类型/参数/捕获变量）、智能选区、代码折叠、进程内 `zig fmt` |
| **重构与代码动作** | 安全的跨文件重命名（含 `prepareRename`）、同符号高亮、缺失符号自动导入、生成缺失方法/函数桩、限定标识符提取别名、一键补齐缺失 `switch` 分支（枚举/联合/错误集）与结构体必填字段、作用域限定且去重的 `source.organizeImports`、`source.fixAll`（未使用变量丢弃、`var → const`、多余丢弃清理） |
| **高亮、测试与 CLI** | 点链语义高亮（精准区分 `method` / `function` / `namespace` / `property` / `struct` / `enum`）+ 4 种标准修饰符（全量与视口范围）、基于 BSP 的可点击 `test` CodeLens、独立 CLI（`--check` / `--test` / `--watch` / `--bench`） |

完整 39 项协议方法与边界说明见 [LSP 能力参考](docs/lsp-capabilities.md)。

## 安装与快速上手

**前置条件**：Zig `0.17.1` 及以上版本。

```bash
git clone https://github.com/dacheng-zig/zls.git
cd zls

# 构建并安装到 ~/.local/bin/zls
zig build -Doptimize=ReleaseFast --prefix ~/.local
```

验证安装并体验内置 CLI 工具：

```bash
zls --version
zls --check .               # 检查 BSP 构建图、-D 选项并运行 check 诊断
zls --test .                # 通过 Zig 0.17 BSP 运行项目单元测试
zls --watch .               # 启用 BSP watch 模式流式监听增量构建
zls --bench src/Workspace.zig
```

## 编辑器接入

请确保 `zls` 已在 `PATH` 中（或在编辑器配置中填写 `/absolute/path/to/zls`）。

<details>
<summary><b>Neovim</b>（0.11+ 原生 <code>vim.lsp.config</code>）</summary>

```lua
vim.lsp.config("zls", {
  cmd = { "zls" },
  filetypes = { "zig", "zon" },
  root_markers = { "build.zig", "build.zig.zon", ".git" },
})
vim.lsp.enable("zls")
```

</details>

<details>
<summary><b>Zed</b>（<code>settings.json</code>）</summary>

```json
{
  "lsp": {
    "zls": {
      "binary": {
        "path": "zls"
      }
    }
  }
}
```

</details>

<details>
<summary><b>Helix</b>（<code>~/.config/helix/languages.toml</code>）</summary>

```toml
[language-server.zls]
command = "zls"

[[language]]
name = "zig"
language-servers = ["zls"]
auto-format = true
```

</details>

<details>
<summary><b>VS Code</b>（配合 <code>ziglang.vscode-zig</code>，在 <code>settings.json</code> 中配置）</summary>

```json
{
  "zig.zls.path": "/absolute/path/to/zls",
  "zig.zls.enabled": "on"
}
```

</details>

<details>
<summary><b>可选配置</b>（默认零配置即用；通过 <code>initializationOptions</code> 或 <code>didChangeConfiguration</code> 支持 8 项开关）</summary>

```json
{
  "zig_exe_path": null,
  "enable_bsp_on_save": true,
  "build_on_save_step": "check",
  "build_on_save_args": [],
  "enable_snippets": true,
  "inlay_hints_show_variable_type_hints": true,
  "inlay_hints_show_parameter_name": true,
  "inlay_hints_show_capture_types": true
}
```

</details>

在 `build.zig` 中配置快速 `check` 步骤及常见问题排查，请参阅 [使用指南](docs/user-guide.md)。

## 架构一览

代码库由 **5 个深模块** 组成严格无环依赖图（外加薄 CLI 入口）：

```mermaid
flowchart LR
    Main["main.zig"] --> Server["Server.zig"]
    Server --> Transport["Transport.zig"]
    Server --> Features["Features.zig"]
    Server --> BuildHost["BuildHost.zig"]
    Server --> Workspace["Workspace.zig"]
    Features --> Workspace
    Features --> BuildHost
```

| 模块 | 隐藏的内部复杂度 |
| :--- | :--- |
| `src/Transport.zig` | `Content-Length` 帧解析、可复用写出缓冲、JSON-RPC 2.0 / LSP 协议编解码、URI↔路径转换 |
| `src/BuildHost.zig` | 常驻 Zig 0.17 BSP（`--listen=-`）、二进制 `std.Build.Configuration` 解码、冷启动 `Step.Options`、`ErrorBundle` 范围与注释 |
| `src/Workspace.zig` | 内容哈希增量文本与 UTF-16 `LineIndex`、扁平 DOD `Scope`/`Decl` 索引、惰性 `AstGen` ZIR、泛型 `TypeEnv` 与有界 `comptime` 引擎 |
| `src/Features.zig` | 纯 LSP 特性查询，所有响应载荷统一分配于请求级 `ArenaAllocator` |
| `src/Server.zig` | 与 stdio 解耦的 LSP 会话状态机、请求取消、配置管理与诊断协同 |

详细设计见 [架构与深模块设计](docs/architecture.md)。

## 实测性能

测试环境：Apple M3（`arm64`，macOS `27.0`），Zig `0.17.1`，`ReleaseFast`（`2.0 MB` 二进制 / `2,149,392` 字节）：

| 样本文件 | 体积 | 冷管线（AST + 索引 + ZIR） | 热 `hover` | 热 `definition` | 热 `completion` | `semanticTokens/range`（100 行） | 热 `resolve+type` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `std/Build/Configuration.zig` | 117 KB | 2.05 ms | 0.4 µs | 0.2 µs | 7.4 µs | 46.6 µs（较全量 `45.7x`） | 0.45 µs/query |
| `src/Workspace.zig` | 403 KB | 9.98 ms | 0.3 µs | 0.1 µs | 21.2 µs | 48.4 µs（较全量 `189.2x`） | 0.61 µs/query |
| `std/zig/AstGen.zig` | 568 KB | 11.99 ms | 0.4 µs | 0.2 µs | 21.9 µs | 65.3 µs（较全量 `215.9x`） | 0.82 µs/query |

Zig 0.17 BSP 实测：
- `zls --check .`：`69.7 ms`（6 个步骤，2 个模块，1 个冷启动 `Step.Options`，0 诊断）
- `zls --test .`：`70.3 ms`（6 个步骤全部通过，退出码 `0`）
- `zls --watch .`：`69.0 ms` 增量重建
- 20 模块多包工作区（62 条隔离导入边、4 个冷启动 `Step.Options` 模块、5 个 `-D` 选项）：`223.4 ms`

本地复现：`zls --bench <file.zig>`。完整指标口径与全量数据见 [性能与基准测试](docs/performance.md)。

## 适用边界与非目标

- **专注 Zig 0.17+** — 仅面向 Zig `0.17.1+`，不维护跨旧版兼容层或已移除的 `@cImport` 旁路。
- **编译器 `Sema` 是最终真值** — 复杂图灵完备 `comptime` 元编程（如循环生成 `@Struct` 布局）与无调用点的孤立 `anytype` 函数体属于 Zig 编译器语义分析职责；本项目用“有界快速推导 + `zig.bsp` 真值诊断”的组合替代重写 10 万行编译器后端。
- **克制的配置面** — 坚持零配置优先，只保留 8 个高价值开关，避免配置泥潭。

## 文档导航

- [使用指南](docs/user-guide.md) — 安装、编辑器配置、`build.zig` `check` 步骤、CLI 工作流与排障
- [LSP 能力参考](docs/lsp-capabilities.md) — 完整协议方法矩阵、诊断来源、语义覆盖与已知边界
- [架构与深模块设计](docs/architecture.md) — 模块边界、DOD 内存布局、Zig 0.17 BSP 实现与取舍
- [性能与基准测试](docs/performance.md) — 优化策略、可复现命令与完整基准报告

## 本地开发

```bash
zig build fmt                 # 格式化源码
zig build test --summary all  # 运行全部单元与端到端 LSP 测试（零泄漏校验）
zig build check               # 快速类型检查（不输出二进制）
```

## 许可证

[MIT](LICENSE) © 2026 Dacheng Gao
