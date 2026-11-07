# 进度总览（中文）

这份文档用中文记录这个分支做了什么、实测结果如何、现在卡在哪。
仓库里其他文档都是英文的（`README.md`、`CHANGELOG.md`、`bench/README.md`），
这份是唯一的中文说明。

## 一句话现状

在 `feat/lsp-context` 分支上做了 38 个本地提交，实现「LSP 上下文感知的补全」和
「诊断感知的修复模式」，并搭了对照评测台量它们到底有没有用。补全那边没量出收益
（功能默认关闭、不作质量承诺），修复那边诊断块确实有用，强模型上过了 60% 门禁。
所有提交都在本地，没有推送。

## 代码在哪

- 仓库根：`/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim`
- 分支：`feat/lsp-context`，比 `origin/main`（`50bf63b`）多 38 个提交
- 工作区干净，远端未推送

## 做了什么

### 1. 采集编辑器的 LSP 上下文

新增 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/lua/minuet/context/lsp.lua`，
在请求前收集当前文件周围的信息：光标所在函数、被调用函数的签名（先问
`textDocument/definition`，取不到再退回 hover）、`///` 文档注释、诊断信息、
可选的工作区符号。缓存按光标位置区分，异步部分有超时兜底。

### 2. 配置项

`/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/lua/minuet/config.lua` 里新增
`context_providers.lsp`，默认 `enable = false`。默认关闭是有意的：实测没有收益，
不应该替用户改变行为。

### 3. 把上下文注入两种请求

补全的 FIM 请求和 chat 请求的模板里都加了 `{{{lsp_context}}}` 占位符，
注入代码在 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/lua/minuet/backends/openai_base.lua`
（FIM 分支把上下文放在 prompt 前面）。

### 4. 诊断感知的修复模式

`lua/minuet/duet/` 下新增 `{{{diagnostics}}}` 占位符和 `:Minuet duet repair` 命令：
光标处有编译错误时，把错误和附近代码一起发给模型，让它直接改文件。
状态栏有提示，配置在 `duet.repair`。

### 5. 对照评测台

`/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/bench/` 下：

- `run.lua` — 补全评测，同一批用例跑「开上下文」和「关上下文」两遍
- `repair.lua` — 修复评测，先真的把 Rust 代码改坏，再让模型修，最后看
  `cargo check` 能不能过；两臂只差诊断块本身
- `results/` — 每次运行的 JSON

评测台会把项目复制到临时目录再编译，不动原项目。

### 6. 测试和文档

单测在 `tests/run.lua`（自带跑法，不依赖 plenary），`make test` 先做类型检查再跑
单测，全部通过。文档更新在 `README.md` 和 `bench/README.md`。

## 实测结果

全部数字都是 `temperature = 0`。

### 补全：注入上下文没有收益

| 实验 | 项目 | 用例 | 关上下文 | 开上下文 | 差值 |
| --- | --- | --- | --- | --- | --- |
| `line` | codex-auth-switcher | 200 | 118 (59.0%) | 117 (58.5%) | −0.5 点 |
| `line` | babel | 200 | 133 (66.5%) | 130 (65.0%) | −1.5 点 |
| `args`（hover 签名） | codex-auth-switcher | 50 | 25 (50.0%) | 24 (48.0%) | −2.0 点 |
| `args`（hover 签名，chat） | codex-auth-switcher | 50 | 28 (56.0%) | 26 (52.0%) | −4.0 点 |
| `args`（定义处签名） | codex-auth-switcher | 50 | 24 (48.0%) | 25 (50.0%) | +2.0 点 |
| `args`（定义处签名，chat） | codex-auth-switcher | 50 | 27 (54.0%) | 26 (52.0%) | −2.0 点 |
| `block` | codex-auth-switcher | 60 | 9 (15.0%) | 8 (13.3%) | −1.7 点 |

200 个用例的 95% 区间约 ±7 点，50 个用例约 ±14 点，60 个用例约 ±9 点。
**所有差值都在噪音里**，正负都有，没有一个能站住的收益。

原因大概是：补全本来就是对着文件本身的填充请求，光标周围的代码模型已经看到了，
再塞一份同一文件的摘要，只多花 token 和延迟。

所以这个功能留着但默认关闭，也不对外宣传补全质量会变好。

### 修复：诊断块是价值来源，但强模型的增量会变小

| 模型 | 用例 | 修复臂 | 对照臂 | 差值 | 60% 门禁 |
| --- | --- | --- | --- | --- | --- |
| Qwen3-Coder-30B | 24 | 11 (45.8%) | 1 (4.2%) | +41.7 点 | 未过 |
| Qwen3-Coder-30B | 30 | 13 (43.3%) | 2 (6.7%) | +36.7 点 | 未过 |
| DeepSeek-V3.2 | 30 | 26 (86.7%) | 17 (56.7%) | +30.0 点 | 过了 |

对照臂就是把诊断块删掉、其他完全一样的请求。小模型上删掉诊断块之后文件基本修不好
（4.2% 和 6.7%），说明修复能力几乎全部来自诊断信息，而不是提示词本身。

换成 DeepSeek-V3.2 之后修复臂 86.7%，过了 60% 门禁，但对照臂也涨到 56.7%：
强模型不给诊断也能自己修好大部分，诊断块多带来的反而只有 30 点，比小模型的
37 到 42 点少。

## 现在卡在哪

两把 key 都没钱了，新实验跑不了：

- SiliconFlow（`/home/inubashiri/.config/sm-ds/siliconflow.key`）：任何真实请求都返回
  `http 402 code:30001 账户余额不足`，只有极小的探针请求能过
- aihubmix（`/home/inubashiri/.config/sm-ds/aihubmix.key`）：30 个用例跑到第 10 个就
  开始 `http 403 insufficient_user_quota`，一次运行大约要 48 万 prompt token，
  现在撑不住

关于「换更强的模型，比如 codex」这个问题，探针已经问清楚了：

- `gpt-5.3-codex` 在 aihubmix 上**只能走 `/v1/responses`**，走
  `/v1/chat/completions` 无论怎么改组请求体都是
  `http 400 The requested operation is unsupported`，所以评测台（按 chat 接口写的）
  用不了它
- `gpt-5.6-sol` 用评测台现成的请求体就能通（`stream:false`、`temperature:0`、
  `max_tokens:4096` 都不用改），2 个用例的冒烟两臂都过，格式解析 4/4 正确
- 所以真要拿强模型出数，只差给 key 充值，然后按下面的命令重跑

## 充值后怎么跑修复评测

需要 Neovim 0.12、`cargo`、`curl`，以及一个已经编译过一次的 Rust 项目。

```sh
cd /home/inubashiri/proj/neovim-plugin/minuet-ai.nvim

BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_SCRATCH=/tmp/repair-bench \
BENCH_CASES=30 \
BENCH_MODEL=gpt-5.6-sol \
BENCH_END_POINT=https://aihubmix.com/v1/chat/completions \
BENCH_KEY_PATH=/home/inubashiri/.config/sm-ds/aihubmix.key \
BENCH_TPM=100000 \
nvim --headless --clean -u NONE -c "luafile bench/repair.lua" -c "qa!"
```

跑完会在 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/bench/results/` 下写一个
JSON，然后把这一行加进 `bench/README.md` 的修复表。注意强模型的对照臂会很高，
修复臂可能过门禁但差值变窄，这是正常的，不是评测台出错。

预计要留点耐心：每个用例两次请求加两次 `cargo check`，30 个用例大约几分钟到十几分钟。

## 改代码后的门禁

```sh
cd /home/inubashiri/proj/neovim-plugin/minuet-ai.nvim
export PATH="$HOME/.local/share/nvim/mason/bin:$PATH"   # stylua 和 lua-language-server 在这
make test                                              # 先类型检查再跑单测
stylua --check lua/ tests/
```

两个都要绿。

## 还没做的

- `bench/report.lua` 的结果结构里少一个 `got` 字段，现在是在 `bench/run.lua` 里绕过去的
- 想用 Codex 系列模型的话，评测台得改成走 `/v1/responses`，那是另一件事
- 分支还没推送，等这些都定下来再说

## 文件地图

| 文件 | 作用 |
| --- | --- |
| `lua/minuet/context/lsp.lua` | 采集编辑器上下文 |
| `lua/minuet/config.lua` | `context_providers.lsp` 和 `duet.repair` 的默认值 |
| `lua/minuet/backends/openai_base.lua` | 把上下文注入 FIM 请求 |
| `lua/minuet/duet/` | 修复模式的模板、配置和入口 |
| `bench/run.lua` | 补全评测 |
| `bench/repair.lua` | 修复评测 |
| `bench/README.md` | 评测台英文说明和全部结果表 |
| `tests/run.lua` | 单测入口 |

以上路径都相对于仓库根 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim`。
