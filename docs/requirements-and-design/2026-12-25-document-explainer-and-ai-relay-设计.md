# Bilayer — Document Explainer 与统一 AI 路由设计

> 版本：v0.1（需求与技术方案草案）　　日期：2026-12-25　　关联模块：`virtualtext`、LSP hover、provider backends、`interweave`、`next_edit`、`cli_runner`
>
> **【已定】确认决策（2026-12-25）**：
> > - **产品目标**：不做普通逐句翻译，而是把难懂的代码文档解释成帮助用户正确使用 API 的中文 Markdown 学习卡片。
> > - **主交互**：代码窗口第一次按 `K` 显示原始 LSP 文档；第二次按 `K` 临时进入文档浮窗并切到 AI 解释页；浮窗内的 `K` 在原文页与解释页之间切换。
> > - **首次请求策略**：默认第一次 `K` 显示原文并后台准备解释；Lua 配置允许改成只在第二次 `K` 时请求。
> > - **文档范围**：覆盖 LSP hover、signature 相关文档以及诊断信息的解释场景；第一阶段仍以可稳定获取的 hover 为主。
> > - **解释内容**：原文逐段理解后的中文讲解，必须包含概念、用法、正确的最小调用，并覆盖参数/返回值、边界条件和常见错误。
> > - **推断规则**：允许补充通用知识和场景判断，但不是原文事实的内容必须明确标为“推断”。
> > - **Reference**：第一次解释不自动扫描项目调用点。用户觉得文档仍然难懂时，在解释浮窗中按 `r`，再附加当前符号、附近代码片段、LSP 原文和当前解释作为 reference。
> > - **追问**：浮窗内通过可配置的输入键（默认 `i`）发起追问；默认追加“追问”区块，只有用户明确要求重写时才替换整页。
> > - **追问控制**：支持取消本次生成、重试以及清空追问历史；流式失败时保留已经收到的内容并提示重试。
> > - **提示词**：Lua 配置提供 `style_prompt` 与 `task_prompt`。临时追问只覆盖当前请求，不修改长期配置；基础 Markdown、准确性和推断标记约束不能被移除。
> > - **统一 AI 路由**：补全、Document Explainer、`interweave`、`next_edit` 等大模型能力都可以选择 Codex CLI、DeepSeek 官方 API 或 OpenAI-compatible 中转站；路由按工作负载配置，不能静默切换供应商。
> > - **独立模型控制**：统一的只是路由解析接口；补全、文档解释、追问、诊断、Interweave 和 Next Edit 可以分别配置 `provider`、`model` 与 `effort`，不能被一个全局模型设置绑在一起。

## 1. 需求概述

### 1.1 要解决的问题

当前传统文档翻译通常只是把句子从英文替换成中文。它经常保留原文的长句、隐含前提和 API 术语，却没有回答用户真正需要的问题：

- 这个 API 解决什么问题？
- 什么时候应该使用它？
- 最小的正确调用是什么？
- 它与相近 API 有什么区别？
- 参数、返回值和边界条件是什么？
- 当前诊断信息应该如何修复？

因此本需求不把结果称为“翻译”，而把它定义为 **Document Explainer**：一个临时的、可切换、可追问的 API 学习卡片。

### 1.2 交付内容

1. 在代码窗口通过 `K` 打开可控的 LSP 文档浮窗。
2. 在原始文档和 AI 解释页之间切换，不修改源文件。
3. 生成结构稳定的 Markdown 解释页。
4. 支持流式输出、取消、重试、缓存和过期判断。
5. 支持用户在解释浮窗中追加 reference 和继续提问。
6. 为解释器和现有 AI 功能增加统一的 provider profile / relay 配置。
7. 支持三类路由：Codex CLI、DeepSeek 官方 API、OpenAI-compatible 中转站。
8. 保持现有补全、Interweave 和 Next Edit 的行为兼容。
9. 通过离线单元测试、mock provider 测试、PTY 测试和性能基准验收。

### 1.3 用户体验目标

用户应该能够在不离开代码、不复制粘贴文档、不打开外部浏览器的情况下完成以下流程：

```text
光标停在 API 符号上
  └─ K：看到原始文档
       └─ K：进入浮窗并看到中文解释页
            ├─ K：在原文和解释之间切换
            ├─ i：输入“为什么这里不用另一个 API？”
            ├─ r：附加当前代码作为 reference 后重新解释
            ├─ Esc：回到代码窗口但保留浮窗
            └─ q：关闭浮窗
```

## 2. 用户角色与场景

### 2.1 主要用户

单用户、个人 Neovim 开发环境中的程序员。用户已经在使用 Bilayer 的 AI 补全，愿意通过 Lua 配置选择模型和 API 路由，但不希望每次查看文档都手动复制内容到聊天窗口。

### 2.2 典型场景

#### 场景 A：第一次查看文档

- 用户把光标放在函数、类型、变量或方法名上。
- 按 `K`。
- 如果有 LSP hover 内容，浮窗显示原始文档。
- 默认后台准备解释请求；如果配置为 `original_only`，此时不请求。

#### 场景 B：切换到可理解版本

- 原文浮窗仍存在，代码窗口仍是当前编辑上下文。
- 用户再次按 `K`。
- 浮窗获得焦点并显示解释页。
- 若解释已经准备好，立即显示；若仍在生成，显示 Loading 和已经收到的内容。

#### 场景 C：文档不够清楚

- 用户在解释浮窗中按 `r`。
- 插件读取代码窗口中的当前符号、附近代码、原始 LSP 文档和当前解释。
- AI 只在这次请求中得到 reference，不改变默认配置，也不扫描整个项目。

#### 场景 D：继续学习

- 用户在浮窗中按 `i`。
- 浮窗底部出现临时输入区。
- 用户输入问题，例如“请用初学者能理解的方式解释第二段，并给一个反例”。
- 输出默认追加到 `## 追问`，保留原解释。

#### 场景 E：诊断解释

- 光标附近有 LSP diagnostic，用户打开文档解释。
- AI 输入包含 diagnostic 的 severity、source、message、range 和附近代码。
- 解释页增加诊断修复方向和示例，但不能宣称已经验证代码一定能编译。

#### 场景 F：选择不同 AI 路由

- 补全使用 DeepSeek FIM。
- Document Explainer 使用更适合长上下文的中转站模型。
- `interweave` 使用 Codex CLI。
- 用户在 Lua 中按 workload 指定路由 profile，不需要修改每个模块的内部实现。

## 3. 现状分析（带代码证据）

### 3.1 关键调用链：现有补全请求

```text
vim.lsp / cmp / blink 入口
  └─ bilayer.lsp.complete()                              // lua/bilayer/lsp.lua:193
       ├─ make editor context asynchronously              // lua/bilayer/lsp.lua:244
       └─ require('bilayer.backends.' .. config.provider)
                                                          // lua/bilayer/lsp.lua:258
            └─ backend.complete(context, callback)
                 └─ openai_base.complete_openai_base()    // lua/bilayer/backends/openai_base.lua:70
                      ├─ build_chat_request()             // :34
                      ├─ common.start_job(curl, args, ...) // :113
                      └─ common.cancel_jobs()              // :210
```

现有 chat 请求会将 `context.request` 的单次请求体合并到 provider 选项中，见 `lua/bilayer/backends/openai_base.lua:48-67`。这给 Document Explainer 复用一次性 `stream`、`body` 和取消机制提供了基础，但现有 callback 结果格式是 completion item，不直接适合 Markdown 文档。

### 3.2 关键调用链：现有虚拟文本生命周期

```text
TextChangedI / manual trigger
  └─ request_candidates()                             // lua/bilayer/virtualtext.lua:1756
       └─ backend.complete()                           // :1744 / :1951
            └─ callback(data, meta)
                 └─ update_preview(ctx)                // virtualtext lifecycle
                      └─ insert_text() / action.accept()
```

`virtualtext` 已经有 request scope、取消和 stale-result 防护。`insert_text` 在 `lua/bilayer/virtualtext.lua:2130`，`action.accept` 在 `:2341`，`action.dismiss` 在 `:2436`。这些状态不应该与文档浮窗共享同一份 completion context；Document Explainer 应使用独立的 buffer/window/session 状态。

### 3.3 关键调用链：现有 LSP 文本获取

Bilayer 的 LSP context provider 已经直接请求 `textDocument/hover`：

- `lua/bilayer/context/lsp.lua:1260`：从 hover 结果抽取签名。
- `lua/bilayer/context/lsp.lua:1291`：对目标 buffer 再次请求 hover。
- `lua/bilayer/context/lsp.lua:1365`：读取当前符号的 hover 文本。
- `lua/bilayer/context/lsp.lua:337-407`：把 MarkedString、MarkupContent、数组内容压平成文本，并优先选择代码块签名。

这部分可以复用“解析多种 LSP 文档形态”的经验，但 Document Explainer 必须保留完整 Markdown，而不能只保留 `hover_text()` 选择出的签名。

### 3.4 关键调用链：现有 OpenAI-compatible provider

- provider 默认配置位于 `lua/bilayer/config.lua:579-669`。
- `openai_compatible` 的 endpoint、model、api key、stream 和 optional body 在 `:625-639`。
- provider 可用性检查位于 `lua/bilayer/backends/openai_compatible.lua:10-23`。
- provider 请求复用 `openai_base.complete_openai_base()`，见 `lua/bilayer/backends/openai_compatible.lua:35-39`。
- 当前请求 header 使用 `Authorization: Bearer ...`，见 `lua/bilayer/backends/openai_base.lua:63-67`。

这说明中转站可以优先实现为 OpenAI-compatible profile，而不必再写一套 HTTP 客户端。

### 3.5 关键调用链：现有 Codex CLI

`lua/bilayer/cli_runner.lua` 已有异步 CLI runner：

- `:4-29` 已定义 `gemini`、`opencode`、`codex` preset。
- Codex 命令为 `codex exec --skip-git-repo-check -`，输入从 stdin 传入，见 `:21-27`。
- `:73-130` 负责异步启动、超时、stdout/stderr 处理和取消。
- `interweave` 已通过 `lua/bilayer/interweave/backends/cli.lua:1-35` 使用它。
- `interweave` 的 CLI 配置位于 `lua/bilayer/interweave/config.lua:371-382`。

因此 Codex 不是完全新能力，但当前是 Interweave 专用配置，尚未成为所有 workload 都能选择的统一路由。

### 3.6 当前用户配置证据

当前 Neovim 使用的 Bilayer spec 位于 `/home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua`：

- `:11` 指向已验证部署副本 `/home/inubashiri/proj/neovim-plugin/bilayer.nvim-followup-action-filter`。
- `:33` 当前补全 provider 为 `openai_fim_compatible`。
- `:121-131` 当前配置 DeepSeek beta FIM endpoint、model 和环境变量名。
- `:133` 之后有 Interweave 配置，可以单独指定 provider。

活动 checkout `/home/inubashiri/proj/neovim-plugin/bilayer.nvim` 是 dirty checkout，不能在没有新 worktree、备份和 targeted merge 计划的情况下整树覆盖。

### 3.7 现有逻辑清单与可复用样板

| 逻辑块 | 入口/位置 | 当前行为 | 对本需求影响 |
|---|---|---|---|
| Chat 请求构造 | `lua/bilayer/backends/openai_base.lua:34-68`（`build_chat_request`） | 把 system、few shots、chat context 和单次 `request.body` 合并为 OpenAI 风格请求 | ✅ 可复用为 Document Explainer 的 HTTP 基础；需要独立 Markdown callback |
| 异步 HTTP job | `lua/bilayer/backends/common.lua:105-155`（`start_job`） | 通过 `vim.system` 启动 curl，支持 stdout callback 和退出回调 | ✅ 可复用；必须把取消和 stale guard 放在 document session 层 |
| 任务取消 | `lua/bilayer/backends/common.lua:61-72`（`cancel_jobs`） | 标记并终止当前请求的子进程，抑制后续结果 | ✅ 可复用；用户主动取消不能触发 fallback 重试 |
| Hover 内容归一化 | `lua/bilayer/context/lsp.lua:337-407`（hover 内容处理） | 支持 MarkedString、MarkupContent、数组并压平成文本 | ✅ 可参照；Document Explainer 还要保留完整 Markdown 与语言标记 |
| CLI provider | `lua/bilayer/cli_runner.lua:73-130`（`run`） | stdin 输入、异步 stdout、timeout、stderr 和 kill | ✅ 可复用 Codex route；当前不承诺 token streaming |
| 浮窗实现 | `lua/bilayer/preview_float.lua:333`、`lua/bilayer/candidates.lua:518` | 已有 scratch buffer/float 创建样板 | ✅ 可参照几何与生命周期；不能共享 completion session 状态 |
| 现有 provider 配置 | `lua/bilayer/config.lua:579-669`（`provider_options`） | provider、endpoint、model、API key 环境变量和 optional body 分散配置 | ⚠️ 需加兼容 adapter，不直接替换旧字段 |

可参照样板的结论：优先复用 `openai_base` 的请求、`common.start_job` 的进程生命周期和 `cli_runner` 的 Codex 执行，不复制 `virtualtext` 的候选管理状态。这样可以把新功能的 stale-result 风险限制在独立 session 内。

## 4. 差异点对比表

| 编号 | 差异点 | 当前状态 | 本需求要求 |
|---|---|---|---|
| D1 | 文档入口 | 没有 Bilayer 自己的 Document Explainer 入口 | 提供 buffer-local `K` 状态机，兼容原有 fallback |
| D2 | LSP 文档 | 只在 context provider 中抽取签名/文本 | 保存完整 hover Markdown，并可在自有浮窗中切页 |
| D3 | 浮窗状态 | `virtualtext`、candidate、interweave 各自管理浮窗 | 新增独立 document session，支持 original/explanation 页 |
| D4 | 解释格式 | 没有固定解释输出契约 | 固定 Markdown 结构，强调可正确使用 API |
| D5 | 流式输出 | 现有 provider 有 completion 流式解析 | Document Explainer 需要按 Markdown chunk 更新并保留 partial output |
| D6 | 追问 | 没有文档窗口内的输入区和会话历史 | `i` 输入追问，默认追加 `## 追问`，明确重写才替换 |
| D7 | Reference | 没有手动补充当前代码的文档动作 | `r` 附加符号、附近代码、原文和当前解释 |
| D8 | 缓存 | 现有 completion 有生命周期状态，但无文档解释缓存 | 按文档版本、位置、语言、route、prompt、reference 生成 cache key |
| D9 | provider 配置 | completion、interweave、next_edit 配置分散 | 用统一 profile 选择 Codex、DeepSeek、中转站 |
| D10 | 中转站 | 只有 `openai_compatible` 单个选项 | 支持多套命名 profile、环境变量 key、headers、timeout、fallback |
| D11 | 可观测性 | 现有 trace/stats 记录 completion 事件 | 记录 workload、route、首 token、总延迟、取消、错误、token usage |
| D12 | 兼容性 | 当前代码已有大量 dirty work | 先在隔离 worktree 实现，禁止覆盖无关本地改动 |
| D13 | 模型控制粒度 | 现有 completion、Interweave、Next Edit 各自持有 model 字段，Document Explainer 尚无独立配置 | 每个 workload 独立选择 `provider`、`model` 和 `effort`，不要求全局共用一套配置 |

## 5. 功能需求

### 5.1 Document Explainer 状态机

每一个文档 session 至少包含：

```lua
---@class bilayer.DocumentSession
---@field bufnr integer
---@field source_winid integer
---@field float_winid integer?
---@field float_bufnr integer?
---@field origin_row integer
---@field origin_col integer
---@field changedtick integer
---@field symbol string?
---@field language string
---@field original_markdown string
---@field original_lines string[]
---@field explanation_markdown string
---@field explanation_lines string[]
---@field page 'original'|'explanation'
---@field status 'idle'|'preparing'|'ready'|'streaming'|'input'|'error'|'closed'
---@field reference_context string?
---@field followups table[]
---@field cancel fun()?
```

状态转换：

```text
idle
  └─ K + hover result
       └─ original / preparing
            ├─ K → explanation / streaming
            ├─ K in float → page toggle
            ├─ r → preparing with reference
            ├─ i → input
            ├─ Esc → code focus, float retained
            └─ q → closed

preparing/streaming
  ├─ chunk → explanation buffer updated
  ├─ success → ready
  ├─ error → error, partial output retained
  ├─ Esc → request cancelled, partial output retained
  └─ K → page switch without cancelling by default
```

### 5.2 `K` 行为

默认配置：

```lua
document_explainer = {
    enabled = true,
    language = 'zh', -- 'zh' | 'auto'
    first_k = 'prepare', -- 'prepare' | 'original_only'
    followup_key = 'i',
    reference_key = 'r',
    retry_key = 'r',
    clear_history_key = 'c',
}
```

行为要求：

1. 只在当前 buffer 有可用 LSP client 且光标位于可查询代码文档时接管 `K`。
2. 没有 LSP client、没有 hover 内容或当前文件类型被禁用时，调用原有 `K` 行为，不吞掉用户原来的映射。
3. 第一次 `K` 获取原始 hover，并打开非聚焦文档浮窗。
4. `first_k = 'prepare'` 时第一次 `K` 同时启动后台解释请求；`original_only` 时不启动。
5. 第二次 `K` 把焦点临时移入文档浮窗，并显示解释页；请求未完成时显示 Loading 和 partial output。
6. 浮窗内 `K` 在原文页与解释页之间切换，不默认重新产生请求。
7. 光标移动到另一个符号、buffer changedtick 变化、buffer unload 或窗口关闭时，旧 session 失效；旧请求结果不得写入新浮窗。

### 5.3 原始 LSP 文档

原始页必须尽量保持 LSP 的 Markdown 语义：

- 代码块保持 fenced language；
- 标题、列表、链接和段落不被强行转成纯文本；
- 多个 LSP client 的结果按 client 名称或稳定顺序合并；
- 空结果不创建解释请求；
- 解析失败时保留原始 `vim.inspect` 或纯文本，不伪造内容。

首选实现是直接发送 `textDocument/hover` 请求并自己保存完整结果，再用 Neovim markdown window 打开。若 LSP handler 兼容性出现问题，降级路径是包装现有 `vim.lsp.buf.hover`，先保证默认原文行为不变，再在下一阶段接管渲染。

### 5.4 解释页 Markdown 契约

模型输出必须满足以下结构。字段可以在无内容时省略，但不能改成自由散文：

```markdown
# `symbol_name`

> 一句话说明它解决什么问题。

## 先理解

用目标语言解释核心概念，并说明与相近 API 的区别。

## 什么时候用

适用场景和不适用场景。

## 怎么用

调用顺序、关键参数和返回值。

## 最小示例

```language
// 与当前 API 签名和语言匹配的最小例子
```

## 参数与返回值

- `parameter`: ...
- 返回值：...

## 边界条件与常见错误

- ...

## 诊断修复

只有存在 diagnostic 时显示。说明问题、修复方向和示例。

## 推断

只放原文没有明确写出、但基于 API、语言和 reference 推断的内容，并明确写“这是推断”。

## 依据

列出使用过的原始文档和代码上下文。
```

生成约束：

- API 名称、参数名、类型名和代码不能被翻译成中文标识符。
- 示例必须使用当前 filetype 对应的 fenced language。
- 如果无法从原文或签名确认某个行为，写明“文档未说明”或放到“推断”。
- 不承诺示例已编译；除非后续增加显式的安全验证器并成功运行。
- 不输出秘密、完整环境变量值或与当前符号无关的整个仓库内容。

### 5.5 Reference 操作

按 `r` 时，读取以下字段：

| 字段 | 来源 | 默认上限 |
|---|---|---:|
| 当前符号 | 光标和 LSP position | 256 字符 |
| 附近代码 | 当前行上下文，按 filetype 截取 | 6,000 字符 |
| 原始文档 | 当前 session 的 original Markdown | 12,000 字符 |
| 当前解释 | 当前 explanation Markdown | 12,000 字符 |
| 诊断 | 当前 range 附近 diagnostics | 2,000 字符 |

第一次解释不主动检索全项目调用点。以后可以增加独立的“查真实引用”动作，但不作为本 MVP 的隐式行为。

### 5.6 追问与更新

- 默认 `i` 进入浮窗底部临时输入区。
- 输入区支持 Enter 提交、Esc 取消；多行输入若当前 UI 不稳定，先降级到 `vim.ui.input`。
- 追问请求看到原始文档、当前解释、当前 reference 和最近会话历史。
- 普通问题追加到：

```markdown
## 追问

### {用户问题}

{回答}
```

- 检测到明确的“重写”“重新整理”“replace”“rewrite”意图时，才允许替换解释页。
- 追问中的风格要求只影响当前请求，不改变 Lua 配置。
- `c` 清空追问历史但不删除原始文档和当前解释基线。
- `r` 既用于手动 reference，也用于失败后的 retry 时存在键位冲突；实现上应优先按状态判断：输入/错误状态中的 `r` 是 retry，ready 状态中的 `r` 是 reference。若用户配置了不同 retry key，则使用独立配置。

### 5.7 诊断解释

诊断输入必须包括：

- `severity`；
- `source`；
- `code`（如果存在）；
- `message`；
- `range`；
- 当前行及有限的上下文；
- 相关 LSP hover/signature（如果存在）。

模型输出应说明：

1. 错误实际指出了什么；
2. 最小修复方向；
3. 修复前后示例；
4. 仍需用户确认的假设。

不自动修改源文件，不自动执行模型生成的修复代码。

## 6. 统一 AI 路由与中转站设置

### 6.1 目标

目前不同功能的 provider 配置分散。新设计增加统一的 named profile 层，让每个 workload 选择同一个抽象路由，而不是直接依赖某个模块的 provider 名称。

这里的“统一”只统一解析接口，不统一实际供应商或模型。补全、Document Explainer、追问、诊断解释、Interweave 和 Next Edit 都可以使用完全不同的 `provider`、`model` 和 `effort`。不得因为它们都走 `ai_routes` 就把它们强行合并成同一个模型。

支持的 transport：

1. `openai_compatible`：DeepSeek 官方 chat/FIM endpoint 或中转站。
2. `codex_cli`：调用本机 `codex exec`，复用现有 `cli_runner`。
3. `anthropic` / 原有 provider：保持兼容，是否用于 Document Explainer 由 capability 决定。
4. 未来可以新增其它 CLI 或 HTTP provider，不改 Document Explainer 的状态机。

### 6.2 建议配置形态

```lua
ai_routes = {
    profiles = {
        deepseek = {
            transport = 'openai_compatible',
            name = 'DeepSeek official',
            endpoint = 'https://api.deepseek.com/chat/completions',
            api_key = 'DEEPSEEK_API_KEY',
            model = 'deepseek-chat',
            stream = true,
            timeout_ms = 20000,
            capabilities = { chat = true, fim = false, streaming = true },
            optional = { temperature = 0.2, max_tokens = 4096 },
        },
        deepseek_reasoner = {
            transport = 'openai_compatible',
            name = 'DeepSeek reasoning profile',
            endpoint = 'https://api.deepseek.com/chat/completions',
            api_key = 'DEEPSEEK_API_KEY',
            model = 'deepseek-reasoner',
            stream = true,
            timeout_ms = 30000,
            capabilities = {
                chat = true,
                fim = false,
                streaming = true,
                effort = { 'low', 'medium', 'high' },
            },
            optional = { max_tokens = 4096 },
        },
        deepseek_fim = {
            transport = 'openai_compatible',
            name = 'DeepSeek FIM',
            endpoint = 'https://api.deepseek.com/beta/completions',
            api_key = 'DEEPSEEK_API_KEY',
            model = 'deepseek-v4-flash',
            stream = true,
            timeout_ms = 20000,
            capabilities = { chat = false, fim = true, streaming = true },
            optional = { max_tokens = nil },
        },
        codex = {
            transport = 'codex_cli',
            preset = 'codex',
            model = nil,
            timeout_ms = 30000,
            extra_args = {},
            capabilities = { chat = true, fim = false, streaming = false },
        },
        relay = {
            transport = 'openai_compatible',
            name = 'My relay',
            endpoint = 'https://relay.example.com/v1/chat/completions',
            api_key = 'MY_RELAY_API_KEY',
            model = 'deepseek-chat',
            stream = true,
            timeout_ms = 20000,
            headers = {},
            capabilities = { chat = true, fim = false, streaming = true, effort = { 'low', 'medium', 'high' } },
            optional = { temperature = 0.2, max_tokens = 4096 },
        },
    },
    workloads = {
        -- Each workload owns its route. These values are not global defaults.
        completion = {
            provider = 'deepseek_fim',
            model = 'deepseek-v4-flash',
            effort = nil, -- FIM profile has no declared effort capability.
        },
        document_explainer = {
            provider = 'relay',
            model = 'deepseek-reasoner',
            effort = 'high',
        },
        document_explainer_followup = {
            provider = 'codex',
            model = nil,
            effort = nil, -- Codex effort is unset until CLI capability is probed.
        },
        document_diagnostic = {
            provider = 'relay',
            model = 'deepseek-reasoner',
            effort = 'high',
        },
        interweave = {
            provider = 'codex',
            model = nil,
            effort = nil, -- Codex effort is unset until CLI capability is probed.
        },
        next_edit = {
            provider = 'deepseek',
            model = 'deepseek-chat',
            effort = nil, -- This profile does not declare an effort capability.
        },
        lsp = {
            provider = 'deepseek',
            model = 'deepseek-chat',
            effort = nil, -- This profile does not declare an effort capability.
        },
    },
    fallback = {
        -- Explicit only. Each entry may be a profile name or a full route override.
        document_explainer = {
            { provider = 'relay', model = 'deepseek-reasoner', effort = 'high' },
            { provider = 'deepseek_reasoner', model = 'deepseek-reasoner', effort = 'high' },
        },
    },
}
```

### 6.3 路由语义

- workload 只声明意图：`completion`、`document_explainer`、`document_explainer_followup`、`document_diagnostic`、`interweave`、`next_edit`、`lsp`。
- workload route 独立声明 `provider`、可选 `model` 和可选 `effort`。没有任何全局“当前模型”会覆盖这些显式 workload 配置。
- `provider` 是 `profiles` 中的命名 profile，不是供应商硬编码字符串；profile 再声明 transport、endpoint、默认 model、secret 环境变量和能力。
- workload 的 `model` 覆盖 profile 默认 model，但只对当前 workload 请求生效；不修改 profile，也不影响其它 workload。
- workload 的 `effort` 是语义级推理强度（推荐值：`'low'`、`'medium'`、`'high'`）。adapter 根据 provider/model capability 映射为实际请求字段，例如 `reasoning_effort`、`thinking` 或 CLI 参数；文档不能假设所有 provider 使用同一个原始字段。
- `effort = nil` 表示使用 provider/model 默认行为；显式设置的 effort 如果目标不支持，route preflight 必须报“该 provider/model 不支持 effort”，不能静默忽略或改用别的强度。
- 同一 profile 可以被多个 workload 复用，但每个 workload 仍可指定不同 model/effort；这不是“all in one”配置。
- route resolver 检查 profile 是否存在、API key 是否可读、CLI 是否在 PATH、是否支持 stream/chat。
- route resolver 返回不可变的 **effective route**：`workload`、`provider`、`transport`、`model`、`effort`、capabilities 和 timeout；请求构造只读取这份快照，防止并发请求被配置热修改影响。
- fallback 只能按配置顺序尝试，并在 UI、trace 和 stats 中记录实际使用的 effective route。
- fallback entry 可以是 profile 名称的简写，也可以显式写 `{ provider, model, effort }`；不允许把原 workload 的 `model` 或 `effort` 静默带入另一个 provider，除非该 entry 明确要求继承。
- 不能因为某个 profile 失败就静默换到另一个供应商。
- 现有 `provider` 和 `provider_options` 继续工作；迁移期如果没有 `ai_routes`，使用旧配置。
- FIM 补全不能直接把 chat-only profile 当成 FIM provider。需要 capability 检查，缺失时在配置错误中说明“该 profile 只支持 chat”。
- Codex CLI 没有可靠的 token streaming 时，先按完整 stdout 返回；UI 显示“CLI response received”，不能假装逐 token 流式。

### 6.4 每个 workload 的控制边界

| workload | `provider` | `model` | `effort` | 设计意图 |
|---|---|---|---|---|
| `completion` | 独立 | 独立 | 通常 `low` | 高频、低延迟、短输出；不应因为文档解释选择了强推理模型而变慢 |
| `document_explainer` | 独立 | 独立 | 通常 `high` | 长上下文、概念解释、API 对比和最小示例 |
| `document_explainer_followup` | 可独立或继承后覆盖 | 独立 | 通常 `medium`/`high` | 追问可以换更适合交互的模型，不改变基础解释的 provider |
| `document_diagnostic` | 独立 | 独立 | 通常 `high` | 诊断解释和修复方向需要更强的上下文推理 |
| `interweave` | 独立 | 独立 | 由编辑修复质量决定 | 允许使用 Codex CLI 或另一个 chat profile |
| `next_edit` | 独立 | 独立 | 通常 `low` | 受延迟、输出上限和既有请求契约约束 |

`document_explainer_followup`、`document_diagnostic` 如果未配置，才允许显式继承 `document_explainer` 的 profile；继承后仍可以单独覆盖 `model` 或 `effort`。继承必须出现在配置中并在 effective route 中记录，不能通过隐式全局状态实现。

推荐的解析优先级如下：

```text
workload explicit { provider, model, effort }
  → workload inherit (only if explicitly configured)
    → profile defaults
      → provider defaults
```

旧配置迁移时，`config.provider` 只作为 `completion` 的 legacy fallback；它不能自动成为 Document Explainer、诊断解释或追问的 provider。这样可以保证用户新增文档 AI 配置时，不会意外改变正在工作的补全。

### 6.5 effort 能力与协议映射

`effort` 不是所有 provider 都有相同的协议。profile 需要声明或通过 probe 得到能力：

```lua
capabilities = {
    chat = true,
    fim = false,
    streaming = true,
    effort = { 'low', 'medium', 'high' },
}
```

- OpenAI-compatible profile：由 adapter 根据 endpoint/model capability 把 `effort` 映射到配置的请求字段；不能假定 relay 一定支持某个字段。
- DeepSeek profile：是否支持 reasoning/thinking 以及字段名称由该 profile 的 adapter 声明，未探测到时显式报错。
- Codex CLI：当前 `lua/bilayer/cli_runner.lua:21-27` 只构造 preset、model 和 `extra_args`，没有统一 effort 参数；第一版可以通过显式 `extra_args` 传递，但只有 CLI 版本探测确认后才能把它标成受支持的 `effort`。
- `effort` 不得写入只支持 FIM 的 completion body，除非该 endpoint 的 capability 明确声明支持。
- 当用户只配置 provider 和 model，没有配置 effort 时，保持 provider/model 默认行为，避免为旧 provider 伪造 reasoning 控制。

### 6.6 中转站安全要求

- 配置只保存环境变量名，不保存真实 API key。
- 请求日志不得打印 Authorization header、完整 endpoint query 或 prompt 全文。
- headers 允许自定义，但敏感值必须支持环境变量引用。
- relay endpoint 必须显式配置，不能自动从未知来源发现。
- relay 失败信息应保留 HTTP 状态和脱敏后的 message。
- 文档和 reference 发送前应受长度上限控制，并允许 workload 禁止发送 repo context。

### 6.7 路由实现方案

优先新增一个轻量路由层，而不是立即重写所有 backend：

```text
workload request
  └─ bilayer.ai_routes.resolve(workload, request_override)
       ├─ legacy provider adapter
       ├─ openai-compatible adapter
       └─ cli adapter → bilayer.cli_runner
```

Document Explainer 先直接使用路由层。现有 completion / interweave / next_edit 逐个迁移到路由层，每个迁移都必须单独有回归测试。若统一重构破坏现有 FIM 或 Claude body 形状，保留 feature-specific adapter，不为了“统一”强行合并协议。

## 7. 技术方案

### 7.1 新增模块建议

| 文件 | 职责 |
|---|---|
| `lua/bilayer/document_explainer/init.lua` | 对外 setup、K 入口、状态机调度 |
| `lua/bilayer/document_explainer/session.lua` | session 生命周期、stale guard、取消和关闭 |
| `lua/bilayer/document_explainer/source.lua` | textDocument/hover、signature、diagnostic 输入收集 |
| `lua/bilayer/document_explainer/prompt.lua` | Markdown 契约、style/task prompt、reference/followup prompt |
| `lua/bilayer/document_explainer/renderer.lua` | 原文/解释页面、markdown buffer、float geometry、focus |
| `lua/bilayer/document_explainer/input.lua` | `i` 输入区、Enter/Esc、retry/clear actions |
| `lua/bilayer/document_explainer/cache.lua` | cache key、内存缓存、失效和容量控制 |
| `lua/bilayer/ai_routes.lua` | named profile、workload resolver、capability checks、显式 fallback |
| `lua/bilayer/backends/document.lua` | 将 route request 转成统一 Markdown stream callback |

这些是设计边界，不表示必须一次性创建全部文件。若实现中发现 `session.lua` 和 `renderer.lua` 过度拆分，应保持 AGENTS.md 要求的清晰控制流，避免为一两行代码创建 helper。

### 7.2 LSP 获取与浮窗渲染

推荐路径：

1. 在当前 window 读取 `bufnr`, cursor position, changedtick 和 attached clients。
2. 使用 `vim.lsp.buf_request` 发送 `textDocument/hover`。
3. 合并响应中的 `MarkupContent`、`MarkedString` 和数组。
4. 使用 `vim.lsp.util.convert_input_to_markdown_lines` 或等价逻辑保留 Markdown。
5. 创建 scratch buffer：`buftype=nofile`、`bufhidden=wipe`、`modifiable=false`、`filetype=markdown`。
6. 用一个 float window 承载 original/explanation 两个页面，切换时只更新 buffer lines。
7. 第一次 K `focus=false`，第二次 K 或浮窗操作时 `focus=true`。
8. 用 `nvim_win_set_config` 重新计算位置，避让 completion/documentation/signature floats。

备选路径：若直接 request 与某些 LSP 的 hover handler 差异导致回归，先包装 `vim.lsp.buf.hover`，保存结果并调用现有 renderer。最终仍应迁移到自有 renderer，以便实现 tab/page 和追问输入区。

### 7.3 流式生成

统一 callback 契约：

```lua
---@param chunk string
---@param meta { done?: boolean, error?: string, usage?: table }
callback(chunk, meta)
```

- OpenAI-compatible chat：复用 `common.start_job` 的 stdout callback 和 SSE 解码逻辑。
- DeepSeek：使用 chat endpoint，Document Explainer 不复用 FIM completion parser。
- Codex CLI：如果只能获得完整 stdout，回调一次 `chunk`，`meta.done=true`；页面仍保留 Loading 状态直到进程完成。
- 用户取消时调用 transport 返回的 cancel function，并抑制所有迟到 callback。
- session id、generation、buffer changedtick 和 window validity 必须同时通过，才允许写入 renderer。

### 7.4 Prompt 构造

Prompt 分三层：

1. **不可删除的系统契约**：输出 Markdown 结构、API 名称保持原样、不能伪造事实、推断要标记、不能输出秘密。
2. **用户长期配置**：`style_prompt`、`task_prompt`、language、filetype example rules。
3. **本次请求上下文**：原文、符号、代码 reference、diagnostic、当前解释、追问历史和临时指令。

合并顺序：

```text
安全系统契约
  → 长期 task_prompt
  → 长期 style_prompt
  → 本次上下文
  → 本次临时指令
```

若临时指令试图删除安全契约，按安全契约执行，并在解释页不暴露内部 prompt。

### 7.5 缓存

建议使用内存 LRU，默认只在当前 Neovim 进程存活期间有效，不写磁盘。

cache key 至少包括：

```text
sha256(
  bufnr-independent symbol identity
  + original markdown
  + filetype
  + language
  + style_prompt
  + task_prompt
  + provider profile name/model
  + reference markdown/code
  + diagnostic fingerprint
)
```

不要把绝对 buffer number 作为唯一身份，否则重开 buffer 后无法复用。缓存容量按总字符数限制，默认 2 MiB 或 16 条 session，先到者淘汰。

文档 changedtick、hover 内容、配置 prompt、language、profile、reference 或 diagnostic 变化时必须失效。追问结果不能覆盖基础解释 cache；它作为 session-local history 保留。

### 7.6 与现有 Bilayer 初始化连接

在 `lua/bilayer/init.lua:3-53` 的 `M.setup(config)` 中增加 Document Explainer setup 和 route setup，但必须：

- 在配置缺失时保持 disabled；
- 不在没有 LSP client 的 buffer 上创建全局 `K`；
- 不改变现有 `interweave.setup()`、`next_edit.setup()`、`virtualtext.setup()` 顺序的可观察行为；
- 旧配置仍能启动；
- setup 失败只禁用 Document Explainer，不禁用 completion。

### 7.7 Dirty checkout 部署策略

当前 active plugin checkout 有大量 unrelated dirty files。实现必须遵守：

1. 从已验证的共同 HEAD 创建新的开发 worktree 或独立分支。
2. 只在新 worktree 修改 Document Explainer 与 route 相关文件。
3. 每阶段运行测试后生成 manifest/hash。
4. 通过验收后，创建新的持久部署目录，更新 Neovim lazy spec 的 `dir`。
5. 不对 `/home/inubashiri/proj/neovim-plugin/bilayer.nvim` 执行 reset、clean、全文件覆盖或隐式 commit。
6. 若用户要求回滚，只把 lazy spec 指向原目录或上一个已验证部署目录。

### 7.8 数据来源口径

Document Explainer 的上下文必须逐字段注明来源，不能用“当前上下文”这类不可审计的总称：

| 字段 | 来源 | 默认限制/处理 | 口径与歧义 |
|---|---|---|---|
| `original_markdown` | 当前 buffer 当前 position 的 `textDocument/hover` 响应 `result.contents` | 12,000 字符；保留 fenced code、标题和列表 | 多个 client 按稳定 client id 顺序合并；空响应不进入模型 |
| `symbol` | LSP position 对应的 hover 签名/代码块；必要时从当前 token 取得显示名 | 256 字符 | **【待定】** 是否引入 `textDocument/documentSymbol` 做更准确的 canonical id；倾向先使用 hover 签名，避免额外请求 |
| `filetype` | `vim.bo[bufnr].filetype` | 只允许映射到已知语言名，否则使用 `text` | 决定示例 fenced language，不决定模型 provider |
| `code_reference` | 当前 buffer 光标行上下有限窗口，由 `nvim_buf_get_lines` 读取 | 默认最多 6,000 字符 | 第一次解释不采集；只在用户按 `r` 或配置显式开启时发送 |
| `cursor` | 当前 `bufnr`、window、0-based row/column 和 changedtick | 不发送绝对路径作为解释内容 | 用于 stale guard 和审计，不作为 cache 唯一身份 |
| `diagnostics` | 当前 buffer 光标附近的 `vim.diagnostic` 条目 | 最多 2,000 字符；包含 severity/source/code/message/range | **【待定】** 附近范围取当前行 ±3 行还是 LSP range；倾向当前行 ±3 行并保留原 range |
| `language` | `document_explainer.language` | `zh` 或 `auto` | `zh` 是默认输出语言；用户临时追问可覆盖一次 |
| `style_prompt` / `task_prompt` | Lua 配置 `document_explainer.prompt` | 计入 cache key；不记录全文到 trace | 只能追加到基础契约后，不能删除 Markdown、准确性和推断标记约束 |
| `route` | `ai_routes.workloads.document_explainer` 解析出的 effective route | 记录 workload、profile、transport、model、effort，不记录 key | fallback 只有显式配置才允许；用户取消不触发 fallback |
| `api_key` | profile 指定的环境变量名或函数返回值 | 只在请求 header 中使用 | 日志、trace、错误和文档均不得输出实际值 |
| `changedtick` | `nvim_buf_get_changedtick(bufnr)` | 作为写回前 guard | 光标移动但内容未变时可继续同一请求；内容变更必须丢弃迟到结果 |

缓存 key 使用 `symbol`、`original_markdown`、`filetype`、`language`、两个 prompt、profile/model/effort、reference 和 diagnostic fingerprint；不使用绝对 `bufnr` 或 API key。若同一文档在两个窗口打开，只要上述内容一致即可命中基础解释缓存。`effort` 变化必须使对应 workload 的解释缓存失效，但不能清除 completion cache。

## 8. 失败路径与降级策略

| 失败点 | 用户可见行为 | 技术应对 | 不允许做的事 |
|---|---|---|---|
| 无 LSP client | 原来的 `K` 行为继续 | 只在 capability 检查通过时接管 buffer-local K | 不要吞掉原键位 |
| hover 无内容 | 显示短提示或保持原行为 | 不创建解释请求 | 不生成空泛 API 解释 |
| hover 解析异常 | 显示原始纯文本 | 保留 raw payload，renderer 降级 | 不声称已保留完整 Markdown |
| provider key 缺失 | 原文页可继续使用，解释页显示配置错误 | route preflight + 可重试 | 不静默切换到其它账户 |
| 中转站 4xx/5xx | 保留 partial output，显示脱敏错误 | 记录 status、取消本次 stream | 不暴露 key 或完整响应 |
| 网络超时 | 保留 partial output，显示 Retry | timeout + cancel job | 不阻塞代码编辑 |
| Codex CLI 不存在 | 原文页可用，解释页提示 CLI 未安装 | `vim.system` spawn error | 不自动下载 CLI |
| Codex 不能流式 | 以完整响应更新一次 | 标注 pseudo-stream，保留可取消进程 | 不伪装 token streaming |
| 模型输出非法 Markdown | 先显示 raw text，添加 warning | 最小 sanitizer，不替模型编造标题 | 不删除用户可读内容 |
| 示例可能错误 | 明确“未编译验证” | prompt 约束 + fixture 检查 + 可选后续验证器 | 不自动执行不可信代码 |
| 浮窗空间不足 | 重新定位、缩小、退回默认 hover | 复用 obstacle bounds 或 fallback renderer | 不覆盖当前编辑区域到不可用 |
| 临时焦点失败 | 页面仍能显示，回到代码窗口 | 全局映射 fallback + notify | 不让用户失去代码输入焦点 |
| 用户光标移动 | 旧结果丢弃 | session generation + origin guard | 不把旧解释写到新符号 |
| 用户按 Esc | 生成中取消；否则返回代码并保留浮窗 | 状态机区分 cancel/return | 不无提示关闭全部内容 |
| reload 配置 | 旧 session 安全结束 | config generation 失效旧 callback | 不让旧 route 继续写页面 |
| 统一路由迁移失败 | 旧 provider 路径继续使用 | adapter + feature-by-feature migration | 不一次性重写所有 backend |

### 8.1 如果首选 LSP 方案失败

按顺序降级：

1. 自有 `textDocument/hover` + 自有 renderer；
2. 包装 Neovim 默认 `vim.lsp.buf.hover`，只新增解释页和状态记录；
3. 保留默认 K，增加显式 `:BilayerDocumentExplain` 命令作为 MVP；
4. 暂不实现浮窗焦点接管，但保留解释请求、缓存和追问 API。

### 8.2 如果统一 provider 方案失败

不要阻塞 Document Explainer：

1. 先以 `document_explainer.provider` 复用一个现有 chat backend；
2. 再增加一个 `openai_compatible` relay profile；
3. 通过 route adapter 接入 Codex CLI；
4. 最后才迁移 completion、interweave、next_edit。

### 8.3 如果流式输出不稳定

MVP 允许按“完成后一次写入”交付，但必须保留：取消、超时、partial/error 状态模型和重试入口。不能把没有真实 chunk 的 CLI 输出称为流式。

## 9. 非功能性需求

### 9.1 性能目标

以下是目标值，不是对外承诺；真实值要在目标机器和真实 provider 上测量：

| 指标 | 目标 |
|---|---:|
| 有缓存的原文/解释页切换 | p95 ≤ 50 ms |
| 打开已收到 hover 的原文页 | p95 ≤ 150 ms，不含 LSP 服务端响应 |
| 第二次 K 的状态切换 | p95 ≤ 100 ms |
| 缓存命中解释渲染 | p95 ≤ 100 ms |
| 取消 HTTP/CLI 请求后 UI 状态收敛 | ≤ 150 ms 本地部分 |
| 输入上下文构造 | ≤ 30 ms，12k 字符上限内 |
| Document Explainer disabled 时补全额外开销 | p95 ≤ 5 ms |
| provider 首 token | 记录 p50/p95，不硬编码；目标是配置 provider 上 ≤ 5 s |
| 总解释请求超时 | 默认 20 s，可配置 |
| 内存缓存上限 | 默认 2 MiB 或 16 条，先到者淘汰 |

### 9.2 可靠性

- 所有异步 callback 必须通过 session/generation guard。
- 任何 provider 错误不得破坏当前 buffer、completion 或其它浮窗。
- `K` fallback 必须可恢复。
- 失败后必须可以 retry，而不是只能重启 Neovim。
- 关闭浮窗必须释放 timer、job、input window 和临时 buffer。

### 9.3 兼容性

- Neovim 版本遵循 Bilayer 当前支持范围。
- LSP MarkedString、MarkupContent、Markdown code fence 和多 client 响应都要处理。
- `cmp`、`blink.cmp`、Bilayer virtualtext、Interweave 和 Next Edit 同时启用时不能互相关闭。
- 不要求用户安装额外的 Markdown 渲染插件；使用 Neovim 原有 syntax/treesitter 能力，缺失时纯文本显示。

### 9.4 安全与隐私

- 发送内容只包含当前文档、有限代码附近片段、diagnostic 和用户明确按 `r` 附加的 reference。
- 默认不发送完整仓库。
- provider key 使用环境变量名或函数引用，不在配置仓库写明文。
- trace/stats 记录摘要和长度，不记录完整 prompt、代码或模型输出。
- Codex CLI 的 cwd 和 extra args 需要显式配置，不自动把当前仓库全部内容交给 CLI。

## 10. 可观测性与数据指标

新增事件建议：

| 事件 | 字段 |
|---|---|
| `BilayerDocumentOpened` | bufnr-independent symbol hash、filetype、client count |
| `BilayerDocumentPrepareStarted` | workload、route、profile、model、effort、prompt chars |
| `BilayerDocumentFirstChunk` | elapsed_ms、route |
| `BilayerDocumentFinished` | status、elapsed_ms、output chars、usage、cache_hit、effective model/effort |
| `BilayerDocumentCancelled` | phase、elapsed_ms、reason |
| `BilayerDocumentFollowup` | append/rewrite、reference_used、history_count |
| `BilayerDocumentRouteFallback` | workload、requested effective route、selected effective route、reason |

默认只显示短状态，不显示 prompt 全文。已有 `BilayerRequestStarted*` 和 `BilayerRequestFinished` 事件可以复用字段习惯；provider 名称必须是真实使用的 profile/transport，不能把 relay 伪装成 DeepSeek 官方。

## 11. 验收标准

### 11.1 功能验收

- [ ] **A1**：有 LSP hover 的代码 buffer 第一次按 `K` 能显示原始文档。
- [ ] **A2**：第一次 `K` 不会破坏当前代码窗口光标和插入状态。
- [ ] **A3**：`first_k='prepare'` 时第一次 `K` 启动后台解释；`original_only` 时不启动。
- [ ] **A4**：第二次 `K` 临时聚焦文档浮窗并切换解释页。
- [ ] **A5**：解释页是 Markdown，并至少包含概念、用法、最小示例、参数/返回值和常见错误。
- [ ] **A6**：代码标识符和示例语言不被翻译成不可用的中文标识符。
- [ ] **A7**：模型不确定的补充出现在“推断”区，并明确标注。
- [ ] **A8**：浮窗内 `K` 在原文与解释页之间切换。
- [ ] **A9**：浮窗内 `i` 打开底部输入区，Enter 提交，Esc 取消。
- [ ] **A10**：普通追问默认追加 `## 追问`，明确重写意图才替换解释页。
- [ ] **A11**：`r` 会附加当前符号、附近代码、原文和当前解释，而不是自动发送整个仓库。
- [ ] **A12**：流式中途切回原文不会丢失请求；完成后解释页可以更新。
- [ ] **A13**：流式失败保留已收到的内容，并提供 retry。
- [ ] **A14**：`c` 清除追问历史但保留原文和基础解释。
- [ ] **A15**：光标移动或 changedtick 变化后，旧结果不会写到新符号。
- [ ] **A16**：无 LSP/no hover 时保留原有 `K` fallback。
- [ ] **A17**：diagnostic 场景包含诊断说明和修复示例，不自动改文件。

### 11.2 路由验收

- [ ] **R1**：补全、Document Explainer、Interweave、Next Edit 可以分别选择 profile。
- [ ] **R2**：DeepSeek 官方 chat/FIM profile 可通过环境变量 key 使用。
- [ ] **R3**：Codex CLI profile 使用现有 `cli_runner`，缺少可执行文件时给出明确错误。
- [ ] **R4**：OpenAI-compatible relay profile 支持 endpoint、model、api key env、headers、stream 和 timeout。
- [ ] **R5**：配置了 fallback 时按顺序尝试并记录实际 effective route；没有 fallback 时不静默切换。
- [ ] **R6**：chat-only profile 不能被误用于 FIM completion。
- [ ] **R7**：旧 `provider`/`provider_options` 配置不改变现有补全行为。
- [ ] **R8**：日志、trace 和错误信息不泄露 API key、完整 prompt 或完整代码上下文。
- [ ] **R9**：completion 与 Document Explainer 可以使用不同的 `provider`，且一个 workload 的选择不会覆盖另一个。
- [ ] **R10**：同一 profile 被多个 workload 复用时，各 workload 仍可独立覆盖 `model` 和 `effort`。
- [ ] **R11**：显式配置的 `effort` 在 provider/model 不支持时被拒绝并提示原因，不静默降级到另一档强度。
- [ ] **R12**：Document Explainer 的 profile、model 或 effort 变化只使对应解释缓存失效，不改变 completion 的 route 或缓存。

### 11.3 回归验收

- [ ] **G1**：`candidates_honesty_spec`、`trace_admission_spec`、`virtualtext_stream_spec`、`blink_avoidance_spec` 全部通过。
- [ ] **G2**：protected Insert PTY gate before/after 均通过，manifest entry 数一致。
- [ ] **G3**：Document Explainer disabled 时原有 completion 基准无明显回归，额外 p95 开销 ≤ 5ms。
- [ ] **G4**：关闭、重载配置、buffer unload、窗口关闭后没有悬挂 job/timer/float。
- [ ] **G5**：Lua syntax、`git diff --check`、无调试 `print`/`DBG` 残留。

### 11.4 Given/When/Then 场景

| 场景 | Given | When | Then |
|---|---|---|---|
| DE-01 首次查看 | 当前 buffer 有可用 hover，`first_k='prepare'` | 用户按一次 `K` | 原文浮窗立即出现；后台最多有一个解释 job；代码窗口光标不移动 |
| DE-02 仅看原文 | 当前 buffer 有 hover，`first_k='original_only'` | 用户按一次 `K` | 原文浮窗出现且没有 provider 请求；第二次 `K` 才创建解释 job |
| DE-03 切到解释 | DE-01 的原文浮窗仍有效，解释已缓存或正在生成 | 用户再次按 `K` | 浮窗获得焦点并显示解释页；正在生成时显示 partial output，完成后自动更新 |
| DE-04 追问追加 | 解释页 ready，输入区未打开 | 用户按 `i`，输入问题并提交 | 输入区关闭；请求包含原文、解释和历史；回答追加到唯一的 `## 追问` 区块 |
| DE-05 明确重写 | 解释页 ready | 用户追问中明确写“重写整页” | 解释页被新结构替换；原文仍可通过 `K` 查看；历史仍可按策略保留 |
| DE-06 Reference | 解释页 ready，当前 buffer 有附近代码 | 用户按 `r` | 新请求包含当前符号、限定代码片段、原文和当前解释；不包含整个仓库 |
| DE-07 取消 | provider 已开始流式输出 | 用户按 `Esc` | job 被取消；partial output 保留；浮窗回到代码焦点；不会触发 fallback 重试 |
| DE-08 迟到结果 | 请求 A 已发出，用户修改 buffer 产生新 changedtick 并打开请求 B | 请求 A 的 chunk 之后返回 | A 的内容不写入当前页面；B 仍可正常更新自己的 session |
| DE-09 provider 故障 | relay 返回 429，fallback 未配置 | 请求解释 | 原文页可继续使用；解释页显示脱敏错误和 Retry；不发送第二个 provider 请求 |
| DE-10 显式 fallback | relay 返回 5xx，配置 fallback 为 `deepseek` | 请求解释 | 按顺序尝试 DeepSeek；trace 记录 requested/selected effective route、失败原因和实际 `model`/`effort` |
| DE-11 无 LSP | 当前 buffer 没有可用 LSP client | 用户按 `K` | Document Explainer 不接管；原有 `K` mapping 收到按键 |
| DE-12 chat/FIM 能力不匹配 | completion workload 指向 chat-only relay profile | 触发 FIM completion | 请求在发送前被拒绝并提示能力不匹配；不把 chat body 发到 FIM endpoint |
| DE-13 密钥保护 | profile API key 来自环境变量 | 请求失败或写 trace | UI 和日志只出现 profile/HTTP 状态；不出现真实 key、Authorization header 或完整 prompt |
| DE-14 关闭资源 | 浮窗存在，job/timer/input 均可能活动 | 用户按 `q` 或 buffer unload | window、scratch buffer、job、timer 和输入区都释放；迟到 callback 被忽略 |

## 12. 性能测试计划

### 12.1 测试环境

记录以下字段：Neovim 版本、OS、CPU、内存、网络延迟、workload、provider profile、model、effort、是否命中 cache、文件类型、hover 字符数、reference 字符数。

### 12.2 Mock provider 基准

Mock provider 不出网、固定 chunk 时间和错误注入，用于测 UI 和状态机：

1. 0.5KB、4KB、12KB original Markdown。
2. 0、3KB、6KB reference。
3. 0、3、10 次 followup history。
4. cache miss/hit。
5. first K prepare/original_only。
6. cancel at before-first-chunk、mid-stream、after-complete。
7. cursor moved、buffer changedtick、float closed 的 stale callback。

输出 p50/p95/p99：原文打开、第二次 K、首 chunk、完整完成、取消收敛、缓存命中。

### 12.3 真实 provider 基准

至少各跑 10 次，分别测试：

- DeepSeek 官方 chat；
- 一个 OpenAI-compatible relay；
- Codex CLI（若本机安装）。

记录请求次数和费用估计，但不要把网络波动当作插件 CPU 性能。真实 provider 基准只用于延迟、成功率、输出大小和错误分类。

### 12.4 回归与容量测试

- 连续打开 100 个不同符号，确认 LRU 不超过配置容量。
- 连续追问 20 次，确认 history 上限和页面渲染仍可用。
- 快速按 `K` 20 次，确认不会创建重复 job 或重复 float。
- 10 个并发/交错请求的 stale callback，不得污染页面。
- 关闭和重开 50 次，确认无 extmark、window、timer 和 process 泄漏。

## 13. 测试设计

### 13.1 单元测试

建议新增：

- `tests/document_source_spec.lua`：MarkupContent/MarkedString/多 client 合并。
- `tests/document_prompt_spec.lua`：结构契约、prompt merge、推断标记、语言与 filetype。
- `tests/document_session_spec.lua`：状态转换、stale guard、取消和重试。
- `tests/document_cache_spec.lua`：key 组成、失效、LRU 容量。
- `tests/ai_routes_spec.lua`：profile 校验、capability、显式 fallback、旧配置兼容。
- `tests/document_renderer_spec.lua`：原文/解释 page 切换、空内容和长行处理。

### 13.2 PTY / 集成测试

- 真实 Insert mode 中按 `K`、二次 `K`、`Esc`、`q`。
- 浮窗焦点临时进入和返回代码窗口。
- mock HTTP stream 中途失败、取消和重试。
- Codex CLI mock executable，验证 stdin、timeout 和 cancellation。
- relay 返回 401/429/500，检查脱敏提示和 fallback 记录。
- 和 blink.cmp documentation/signature float 同时打开，检查避让。

### 13.3 人工效果评审

用至少 10 个真实 API 文档样本，覆盖 Rust、Lua、Python、TypeScript 或项目内常见语言。每个样本由用户判断：

1. 是否看懂它解决什么问题；
2. 是否能写出正确的最小调用；
3. 示例是否与当前 API 签名一致；
4. 推断是否被正确标注；
5. 追问是否比再次查网页更省事；
6. 原文与解释切换是否自然；
7. 是否出现“中文更多但仍然不懂”的情况。

最低标准：10 个样本中至少 8 个能在不查看外部网页的情况下写出正确的最小调用；剩余样本必须能明确指出是模型不确定还是原文缺失信息。

## 14. 实施计划

### 阶段 0：隔离开发与基线

- [ ] T0.1 从共同 HEAD 创建新的 worktree/分支，禁止碰 dirty root。
- [ ] T0.2 冻结现有回归测试、PTY gate、`virtualtext.lua` hash 和 Neovim config path。
- [ ] T0.3 建立 mock provider 和测试 fixture，不先调用真实 API。
- [ ] T0.4 记录 baseline benchmark：Document Explainer disabled 时 completion 延迟和成功率。

**里程碑**：新 worktree 可重复通过旧测试，且现有 Neovim 部署可回滚。

### 阶段 1：统一 LSP 原文来源与 renderer

- [ ] T1.1 实现 hover payload flatten/Markdown 保留。
- [ ] T1.2 实现 scratch markdown buffer 和非聚焦 float。
- [ ] T1.3 实现 float geometry、关闭、buffer unload 和 window validity。
- [ ] T1.4 实现无 LSP/no hover fallback。
- [ ] T1.5 只实现 `K` 打开原文，不接 AI。

**里程碑**：原文行为稳定，旧 `K` fallback 不回归。

### 阶段 2：解释状态机与 prompt

- [ ] T2.1 增加 session 状态和 stale callback guard。
- [ ] T2.2 增加 `first_k`、language、followup/reference key 配置。
- [ ] T2.3 实现固定 Markdown explanation contract。
- [ ] T2.4 实现原文/解释 page toggle。
- [ ] T2.5 接入一个现有 chat provider，以 mock stream 完成页面更新。

**里程碑**：mock provider 下完成 K→原文→解释→K 切换。

### 阶段 3：流式、取消、缓存

- [ ] T3.1 将 chat stream 转换成 document chunk callback。
- [ ] T3.2 实现 partial output、timeout、cancel、retry。
- [ ] T3.3 实现 LRU cache 和版本失效。
- [ ] T3.4 加入 trace/stats 事件。
- [ ] T3.5 完成性能基准脚本。

**里程碑**：网络失败不会破坏原文页，缓存命中可快速切页。

### 阶段 4：reference 与追问

- [ ] T4.1 实现 `r` 的当前符号、附近代码和 LSP 原文收集。
- [ ] T4.2 实现浮窗底部临时输入区。
- [ ] T4.3 实现 `i` 追问、追加区块和明确重写检测。
- [ ] T4.4 实现 `c` 清除历史和 retry 状态。
- [ ] T4.5 对输入焦点失败提供 `vim.ui.input` 降级。

**里程碑**：用户无需复制代码即可 reference、追问和继续学习。

### 阶段 5：统一 AI routes 与中转站

- [ ] T5.1 定义 named profile schema 和 capability 检查。
- [ ] T5.1a 定义 workload 级 `provider`、`model`、`effort`、显式继承与 immutable effective route。
- [ ] T5.2 适配 DeepSeek chat/FIM 官方 endpoint。
- [ ] T5.3 适配 OpenAI-compatible relay，支持环境变量 key、headers、timeout。
- [ ] T5.4 把现有 `cli_runner` 暴露为通用 Codex route。
- [ ] T5.5 Document Explainer 使用 route resolver。
- [ ] T5.6 逐个迁移 completion、interweave、next_edit，并保留旧配置兼容。
- [ ] T5.7 加入显式 fallback 和 route trace。

**里程碑**：不同 workload 可以在 Lua 中独立选 Codex、DeepSeek 或 relay，且现有补全回归测试通过。

### 阶段 6：效果、回归与部署

- [ ] T6.1 完成全部 unit/mock/PTY tests。
- [ ] T6.2 完成真实 provider 延迟和成功率样本。
- [ ] T6.3 用至少 10 个 API 文档做人工效果评审。
- [ ] T6.4 检查 prompt、API key、代码上下文日志脱敏。
- [ ] T6.5 生成最终 manifest/hash 和部署说明。
- [ ] T6.6 复制到新的持久部署目录，更新 Neovim lazy `dir`。
- [ ] T6.7 通过 smoke test 后再结束 session。

**里程碑**：可回滚部署、证据完整、dirty checkout 未被覆盖。

## 15. 影响面与风险

| 风险 | 说明 | 应对 |
|---|---|---|
| K 键冲突 | LazyVim、LSP、用户配置或插件可能已有 K | 只做 buffer-local capability-aware mapping，并保存原 mapping fallback |
| 浮窗焦点复杂 | Neovim 临时 float 与代码窗口切换容易出现状态错乱 | session 记录 source winid/float winid，所有动作先校验 validity |
| stale response | 用户移动光标时旧请求仍在返回 | generation + origin + changedtick 三重 guard |
| 文档过长 | Markdown 和 reference 可能超出模型上下文 | 分段/字符上限、摘要和明确截断标记 |
| 示例幻觉 | AI 可能生成看起来正确但 API 不支持的例子 | 固定 prompt、签名输入、推断标记、人工 fixture；不宣称编译验证 |
| 传统翻译退化 | 只做翻译无法解决用户真正痛点 | 以“正确最小调用”作为首要验收，不以字面翻译相似度验收 |
| API 费用 | first K 默认后台请求，用户只看原文也可能产生费用 | 提供 `original_only`；显示 route/model；允许关闭 prepare |
| relay 不兼容 | 中转站可能不完全支持 OpenAI SSE/body | capability probe、transform、失败保留原文；不静默切换 |
| Codex CLI 不同版本 | CLI 参数或输出形状可能变化 | preset 可配置、mock executable、版本诊断、完整 stdout 降级 |
| provider 重构回归 | completion/next_edit 依赖旧字段和 FIM 形状 | adapter、逐模块迁移、旧测试门禁 |
| dirty checkout | 误覆盖用户本地改动 | 新 worktree、新部署目录、hash 和回滚路径 |
| 隐私泄露 | reference 可能包含敏感代码 | 默认有限片段、env key、脱敏日志、明确用户按 r 才扩充 |
| 追问页面变长 | 连续追加会让浮窗难读 | history 上限、c 清空、未来可折叠 sections |

## 16. 待确认问题清单

以下问题不阻塞文档归档，落地前按推荐值执行；用户不需要现在回答。

1. **【待定，推荐：只在有 LSP client 的 buffer-local 场景接管 K】**：是否要在没有 LSP 的文件中也提供 Document Explainer？
2. **【待定，推荐：原文和解释使用同一个 scratch float】**：是否需要真正的多窗口 tab，而不是单 buffer page render？
3. **【待定，推荐：输入区先用临时 bottom float，失败时降级 vim.ui.input】**：底部输入区在所有 UI 插件中是否必须保持同样的高度和样式？
4. **【待定，推荐：Esc 生成中取消，非生成中返回代码】**：Esc 在不同状态下的双重语义是否需要在浮窗底部显示提示？
5. **【待定，推荐：Codex CLI 先支持完整响应，后续再做真实 stream】**：是否需要把 Codex 的 stdout 解析成增量 chunk？
6. **【待定，推荐：fallback 仅对同一 workload 显式开启】**：relay 失败时是否允许自动回 DeepSeek？默认关闭更容易控制费用和数据流向。
7. **【待定，推荐：缓存仅内存】**：是否需要跨 Neovim 重启保存解释结果？默认不保存，避免旧 API 文档和代码上下文混用。
8. **【待定，推荐：不自动执行示例】**：是否需要未来增加用户显式触发的编译/运行验证？这将引入沙箱和项目命令安全边界。

## 17. 范围外

第一阶段不做：

- 自动修改源文件或自动应用诊断修复；
- 自动扫描整个仓库或自动搜集真实调用点；
- 把解释结果写回 Markdown 源文档；
- 自动下载 Codex、模型、CLI 或 API key；
- 运行不可信模型代码；
- 取代现有 completion、Interweave、Next Edit 的全部 provider 实现；
- 对所有任意 Neovim 浮窗做通用翻译；
- 断言任何 AI 示例一定可编译，除非另有显式验证流程。

## 18. 落地方案概览

```text
K in code buffer
  └─ document_explainer.open_or_toggle()
       ├─ source.collect_hover/signature/diagnostics()
       ├─ renderer.show_original()
       ├─ prompt.build_explanation()
       ├─ ai_routes.resolve('document_explainer')
       │    ├─ openai-compatible (DeepSeek / relay)
       │    └─ codex_cli → cli_runner
       ├─ session.accept_chunk() → renderer.show_explanation()
       ├─ input.followup() → prompt.build_followup()
       └─ cache.get/put()
```

新增/改造文件清单：

- `lua/bilayer/document_explainer/init.lua`：入口和 K 行为。
- `lua/bilayer/document_explainer/session.lua`：生命周期和 stale guard。
- `lua/bilayer/document_explainer/source.lua`：LSP、diagnostic、代码 reference。
- `lua/bilayer/document_explainer/prompt.lua`：输出契约和 prompt merge。
- `lua/bilayer/document_explainer/renderer.lua`：Markdown scratch float 和页切换。
- `lua/bilayer/document_explainer/input.lua`：追问输入和控制键。
- `lua/bilayer/document_explainer/cache.lua`：内存 LRU。
- `lua/bilayer/ai_routes.lua`：统一 profile 与 workload 路由。
- `lua/bilayer/backends/document.lua`：统一 Markdown stream adapter。
- `lua/bilayer/config.lua`：默认 Document Explainer 和 route schema。
- `lua/bilayer/init.lua`：初始化模块，但保持旧能力兼容。
- `tests/document_*_spec.lua`：单元和状态机测试。
- `tests/ai_routes_spec.lua`：route/profile/fallback 测试。
- `tests/run_document_explainer_pty.sh`：真实按键和浮窗 PTY gate。
- `README.md`：用户配置、快捷键、provider profile 和隐私说明。

## 附录 A：关键文件与行号速查

| 内容 | 位置 |
|---|---|
| Bilayer setup 入口 | `lua/bilayer/init.lua:3-53`（`M.setup`） |
| 现有 provider 选择 | `lua/bilayer/lsp.lua:193-259`（`complete`） |
| OpenAI-compatible 配置 | `lua/bilayer/config.lua:625-639` |
| provider 可用性检查 | `lua/bilayer/backends/openai_compatible.lua:10-23` |
| OpenAI chat request 构造 | `lua/bilayer/backends/openai_base.lua:34-68` |
| HTTP job 启动与 callback | `lua/bilayer/backends/openai_base.lua:70-210` |
| 通用 job 取消 | `lua/bilayer/backends/common.lua:61-72`、`:105-155` |
| 现有 CLI preset | `lua/bilayer/cli_runner.lua:4-29` |
| CLI 异步执行/取消 | `lua/bilayer/cli_runner.lua:73-130` |
| Interweave CLI 使用样板 | `lua/bilayer/interweave/backends/cli.lua:1-35` |
| Interweave CLI 配置 | `lua/bilayer/interweave/config.lua:371-382` |
| Hover 内容解析样板 | `lua/bilayer/context/lsp.lua:337-407` |
| Hover 请求位置 | `lua/bilayer/context/lsp.lua:1260`、`:1291`、`:1365` |
| 现有 virtualtext 插入 | `lua/bilayer/virtualtext.lua:2130-2174` |
| 现有 accept action | `lua/bilayer/virtualtext.lua:2341-2382` |
| 现有 dismiss action | `lua/bilayer/virtualtext.lua:2436-2448` |
| 用户当前 Bilayer lazy dir | `/home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua:11` |
| 用户当前补全 provider | `/home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua:33` |
| 用户当前 DeepSeek FIM endpoint | `/home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua:121-131` |
| 当前 dirty checkout | `/home/inubashiri/proj/neovim-plugin/bilayer.nvim` |
| 当前已验证部署副本 | `/home/inubashiri/proj/neovim-plugin/bilayer.nvim-followup-action-filter` |

## 附录 B：首个实现切片的验收范围

首个可交付切片只承诺：

1. buffer-local `K` 打开完整原始 hover；
2. 第二次 `K` 进入同一个 float 并显示 mock/真实 provider 解释；
3. 浮窗内 `K` 切页；
4. `Esc` 返回代码、`q` 关闭；
5. 解释输出使用固定 Markdown 结构；
6. 一个 chat provider 可流式或完整返回；
7. stale callback、取消和无 LSP fallback 有测试；
8. 不先迁移所有 completion provider。

这样可以先验证“解释页是否真的比普通翻译更容易懂”，再决定是否扩大 provider 和功能迁移范围。
