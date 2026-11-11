# 进度总览（中文）

这份文档用中文记录这个分支做了什么、实测结果如何、现在卡在哪。
仓库里其他文档都是英文的（`README.md`、`CHANGELOG.md`、`bench/README.md`），
这份是唯一的中文说明。

## 一句话现状

在 `feat/lsp-context` 分支上做了 79 个本地提交，做的是三件事：LSP 上下文感知的
补全、诊断感知的修复模式，以及补全的客户端行为（不该显示的建议不显示、结果按发出
请求时的光标位置核对、接受和丢弃的键写出来、把其余答案列在光标处）。插件现在叫
Bilayer。现有补全样本没有给出可信的上下文收益证据（功能默认关闭、不作质量承诺）；
修复样本中 DeepSeek-V3.2 加诊断后多通过 9/30 例，gpt-5.6-sol 两臂全过，题库已饱和。
这些结果只描述已有样本，不是「模型越强，诊断越没用」的通用结论。本机 codex shim
还带有 agent 工具和系统提示，不能和裸 API 当成同一种条件比较。
已提交版本在 `InubashiriLix/bilayer.nvim`；本轮阶段 0 修改仍在工作区，尚未提交或推送。

## 代码在哪

- 仓库根：`/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim`（目录名还没改）
- 远端：`origin` 是 `https://github.com/InubashiriLix/bilayer.nvim`，本地的
  `feat/lsp-context` 推成它的 `main`
- 上游是 `milanglacier/minuet-ai.nvim`（GPL-3.0），本仓库从它的 `50bf63b` 往后改
- 原来那个 fork `InubashiriLix/minuet-ai.nvim` 不再用于发布

## 改名成 Bilayer

模块路径从 `lua/minuet` 改成 `lua/bilayer`，命令是 `:Bilayer`，高亮组是
`BilayerVirtualText` / `BilayerVirtualTextHint`（候选列表和修复预览也各有自己的
`BilayerCandidates*`、`BilayerDuet*` 组），buffer 变量是
`bilayer_virtual_text_auto_trigger`。本地 checkout 目录还没改名，所以下面所有路径仍然写着
`minuet-ai.nvim`；安装说明指的已经是 `InubashiriLix/bilayer.nvim`，许可证保持上游的
GPL-3.0。

## 做了什么

### 1. 采集编辑器的 LSP 上下文

新增 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/lua/bilayer/context/lsp.lua`，
在请求前收集当前文件周围的信息：光标所在函数、被调用函数的签名（先问
`textDocument/definition`，取不到再退回 hover）、`///` 文档注释、诊断信息、
可选的工作区符号。缓存按光标位置区分，异步部分有超时兜底。

### 2. 配置项

`/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/lua/bilayer/config.lua` 里新增
`context_providers.lsp`，默认 `enable = false`。默认关闭是有意的：实测没有收益，
不应该替用户改变行为。

### 3. 把上下文注入两种请求

补全的 FIM 请求和 chat 请求的模板里都加了 `{{{lsp_context}}}` 占位符，
注入代码在 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/lua/bilayer/backends/openai_base.lua`
（FIM 分支把上下文放在 prompt 前面）。

### 4. 诊断感知的修复模式

`lua/bilayer/duet/` 下新增 `{{{diagnostics}}}` 占位符和 `:Bilayer duet repair` 命令：
光标处有编译错误时，把错误和附近代码一起发给模型，让它直接改文件。
状态栏有提示，配置在 `duet.repair`。

### 5. 对照评测台

`/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/bench/` 下：

- `run.lua` — 补全评测，同一批用例跑「开上下文」和「关上下文」两遍
- `repair.lua` — 修复评测，先真的把 Rust 代码改坏，再让模型修，最后看
  `cargo check` 能不能过；两臂只差诊断块本身
- `results/` — 每次运行的 JSON

评测台会把项目复制到临时目录再编译，不动原项目。

另外有一个只量采集、不打模型的 `collect_offline.lua`：它在 `unshare -Urn` 的网络命名空间里
建一个四文件 Rust 题面，用装好的 rust-analyzer 采「开上下文」和「关上下文」两臂，全程不载入
provider、不读 API key、不发模型请求。最近一次有界运行退出码 0，采满 10 冷 + 10 热 + 10 关
共 30 个样本，`model_requests` 和 `credentials_read` 都是 0：

- 冷样本（10 个）：中位 0.81 ms，p90 1.21 ms，最大 30.9 ms
- 热样本（10 个）：中位 0.06 ms，p90 0.12 ms，最大 0.35 ms，其中 9 次命中缓存
- 关臂（10 个）：中位 0.005 ms

这些数字的边界要说清楚：120 ms 是同一个事件循环里的协作预算，不是墙钟硬上限；冷样本只表示
「这个缓冲区的第一次采集」，不代表冷服务器上的 LSP 往返耗时，也没有 p95 或「多久内完成」的
承诺；题面是合成负载，和用户项目延迟、模型延迟、补全准确率都无关。拉取诊断（pull）在协议上
无法证明报告描述的就是编辑后的内容，所以每次采集都记 `content_tie = request_tick_unproven`，
这是记录下来的缺口，不是已经证明的事。

### 5.5 冻结题库（阶段 1）

`bench/bank_build.lua` 从真实源码切出用例，一例一个 JSON，配 `manifest.json`（只有 dev）、
`heldout.manifest.json` 和 `FROZEN.json`；`bench/bank_check.lua` 逐例重读源文件、按记录偏移
重建 prefix+suffix+rest 并与原文件逐字节比对，再核对各类哈希和 split 隔离。现在 60 例，每组
dev 6 + heldout 6：C1 单行表达式、C2 跨文件签名、C3 定义处文档、C4 诊断依赖、C5 本文件符号面。

C4 的每一条都由装好的 rust-analyzer 在挖掉答案的缓冲区上真实报告过诊断（当前是构造器漏字段
`E0063`），案例里记着实测的 range、message、code 和字段名 token；`--server` 能重开服务器逐例
复证。它证明「服务器确实这么说过」，不证明模型写不出来、答案唯一或代码能编译。

修复组 R1–R5 现在是 0 例：固定那个真实项目的 `Cargo.lock` 里 410 个 crate 有 214 个在本机
没有缓存归档，`cargo check --offline --locked` 直接失败。`FROZEN.json` 逐组记了 `unavailable`
和原因，没有伪造样本；只有无依赖夹具上跑通了 8 个，用来证明机制本身可用。

跑评测时用 `BENCH_BANK=<题库目录>` 走冻结题库，默认行为不变；`BENCH_SPLIT=heldout` 必须显式
设置才加载留出题，dev 路径根本不读留出清单。修复段为空时 `bench/repair.lua` 在复制项目、读
API key 之前就明确失败，不会静默跑 0 例。

### 6. 测试和文档

单测在 `tests/run.lua`（自带跑法，不依赖 plenary），`make test` 先做类型检查再跑
单测，全部通过。文档更新在 `README.md` 和 `bench/README.md`。

## 实测结果

全部数字都是 `temperature = 0`。

### 补全：旧样本没有证明上下文收益

下表保留旧报告的分数，便于追溯；其中 `args` 使用旧的宽松口径，不能当成当前要求
右括号的精确分数。旧运行没有完整的内容和运行环境身份，差值不是通过当前配对验收的结果。
750 份保存回答的新口径结果另见 [`bench/rescores/20261109-args/SUMMARY.md`](bench/rescores/20261109-args/SUMMARY.md)：
四次运行的精确命中数分别从 28→26、26→24、27→25、26→23，其余不变，没有重新调用模型。

| 实验 | 项目 | 用例 | 关上下文 | 开上下文 | 差值 |
| --- | --- | --- | --- | --- | --- |
| `line` | codex-auth-switcher | 200 | 118 (59.0%) | 117 (58.5%) | −0.5 点 |
| `line` | babel | 200 | 133 (66.5%) | 130 (65.0%) | −1.5 点 |
| `args`（hover 签名） | codex-auth-switcher | 50 | 25 (50.0%) | 24 (48.0%) | −2.0 点 |
| `args`（hover 签名，chat） | codex-auth-switcher | 50 | 28 (56.0%) | 26 (52.0%) | −4.0 点 |
| `args`（定义处签名） | codex-auth-switcher | 50 | 24 (48.0%) | 25 (50.0%) | +2.0 点 |
| `args`（定义处签名，chat） | codex-auth-switcher | 50 | 27 (54.0%) | 26 (52.0%) | −2.0 点 |
| `block` | codex-auth-switcher | 60 | 9 (15.0%) | 8 (13.3%) | −1.7 点 |

这些小幅差值不足以证明收益，也不足以证明功能没有作用。不能拿单臂准确率的粗略区间
当成配对差值的区间；新实验需要逐例配对结果、有效身份记录和配对检验。

上下文可能与模型已经看到的文件内容重复，但目前没有隔离实验来确认原因，不能据此认定
所有额外上下文都只会增加 token 和延迟。所以功能保留但默认关闭，不宣传补全质量会变好。

### 修复：现有样本中诊断有帮助，强模型题库已饱和

| 模型 | 用例 | 修复臂 | 对照臂 | 差值 | 60% 门禁 |
| --- | --- | --- | --- | --- | --- |
| Qwen3-Coder-30B | 24 | 11 (45.8%) | 1 (4.2%) | +41.7 点 | 未过 |
| Qwen3-Coder-30B | 30 | 13 (43.3%) | 2 (6.7%) | +36.7 点 | 未过 |
| DeepSeek-V3.2 | 30 | 26 (86.7%) | 17 (56.7%) | +30.0 点 | 过了 |
| gpt-5.6-sol | 30 | 30 (100%) | 30 (100%) | +0.0 点 | 过了 |

本机订阅的 `gpt-6.1-sol` 经 codex shim 运行，另列如下。它是带工具和系统提示的 agent 条件，
不是上表的裸模型 API 条件。

| 条件 | 用例 | 修复臂 | 对照臂 | 差值 |
| --- | --- | --- | --- | --- |
| gpt-6.1-sol + codex shim | 30 | 30 (100%) | 30 (100%) | +0.0 点 |

修复评测的对照臂只删掉诊断块，其他请求内容不变。小模型在这些样本中的对照通过率低
（4.2% 和 6.7%），支持「诊断对这些任务有帮助」，不能推断修复能力几乎全部来自诊断。
这里的诊断来自 cargo JSON 注入，不是 LSP 拉取，也不能直接外推到补全。

换成 DeepSeek-V3.2 之后修复臂 86.7%，过了 60% 门禁，但对照臂也涨到 56.7%：
强模型不给诊断也能自己修好大部分，诊断块多带来的反而只有 30 点，比小模型的
37 到 42 点少。

再换到 gpt-5.6-sol，**两臂都是 30 个用例全过**，差值 0。用本机 ChatGPT 订阅跑的
gpt-6.1-sol 也一样，两臂 30/30，差值 0。这时候门禁已经失去意义了：
任务对这个模型太简单，有没有诊断块都能修好，诊断块的价值被压到零。

这只能说明当前题库对这两种强模型条件已经饱和，无法测出诊断的增量，不能据此说诊断
对强模型没用。需要更难、经过参考检查且事先冻结的用例，才能继续比较。
DeepSeek-V3.2 的已有逐例结果是 9 例改善、0 例退步；这个观察保留，不等于新题库的保证。

## 用哪条通道跑

本节和后面的付费运行命令是历史记录，不是阶段 0 的执行步骤。阶段 0 不读凭据、不发余额
探针、不调用模型；旧的通道可用性也不代表当前价格、额度或模型列表仍然相同。

此前两把 key 都充值过，SiliconFlow 和 aihubmix 的正常请求曾验证可用：

- SiliconFlow（`/home/inubashiri/.config/sm-ds/siliconflow.key`）：`deepseek-ai/DeepSeek-V4-Pro`
  和 `DeepSeek-V3.2` 都能用，评测台默认端点就是它
- aihubmix（`/home/inubashiri/.config/sm-ds/aihubmix.key`）：
  `gpt-5.6-sol` 的 30 例修复评测就是从这里跑的

中途余额归零过一次：SiliconFlow 返回 `http 402 code:30001 账户余额不足`，
aihubmix 返回 `http 403 insufficient_user_quota`。一次 30 例修复评测大约要
23 万 prompt token，余额见底时会跑到一半断掉，而且不会写结果文件。
跑之前最好先发一条 `max_tokens=4096` 的探针确认余额，别用很小的探针——
`max_tokens` 只有几十的请求在余额快空时仍然能过，会骗人。

关于 codex 系列：

- `gpt-5.3-codex` 在 aihubmix 上**只能走 `/v1/responses`**，走
  `/v1/chat/completions` 无论怎么改组请求体都是
  `http 400 The requested operation is unsupported`，所以按 chat 接口写的评测台用不了它
- `gpt-5.6-sol` 用评测台现成的请求体就能通（`stream:false`、`temperature:0`、
  `max_tokens:4096` 都不用改），已经跑出完整 30 例结果

## 本机 codex 账户能不能用

能，但接法要改。本机装了 `codex-cli 0.165.0`（`/usr/sbin/codex`），
`/home/inubashiri/.codex/auth.json` 已登录（`codex login status` 显示
`Logged in using ChatGPT`），用量算在 ChatGPT 订阅里，不吃 API 余额。

两条路都不通「直接把评测台指过去」：

- `/home/inubashiri/proj/codex-auth-switcher` 确实是个真中继，但它说的是 Codex
  **Responses** API，路径是 `127.0.0.1:8765/backend-api/codex/responses`，
  不提供 `/v1/chat/completions`；而且配置里 `[proxy] enabled = false`，
  启动还得先在 TUI 里手动把账号加进代理池，没法无人值守
- `codex exec` 可以非交互一次性运行，`-m` 能指定模型，`-o FILE` 能把最终消息写文件，
  `--ephemeral -s read-only --skip-git-repo-check` 适合评测场景。但它是个 agent，
  带工具和系统提示，输出是 agent 口吻而不是裸代码片段

想把本机订阅接进评测台，需要写一个小的回环 shim：实现
`POST /v1/chat/completions`，把 messages 拼成 prompt 交给 `codex exec`，
再把 `-o` 文件里的内容包成 `{"choices":[{"message":{"content":"..."}}]}` 返回。
绑 `127.0.0.1:8766`（避开 8765），然后
`BENCH_END_POINT=http://127.0.0.1:8766/v1/chat/completions`，
`BENCH_KEY_PATH` 指向一个装着任意非空字符串的文件（评测台只检查文件非空）。
这件事**已经做了**：`/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/bench/codex_openai_shim.py`，
只用 Python 标准库，监听 `127.0.0.1:8766`，把 `/v1/chat/completions` 的请求转成
`codex exec`，再把 `-o` 文件的内容包成 chat-completions 的响应返回。
说明在 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/bench/CODEX_SHIM.md`。

启动和用法：

```sh
cd /home/inubashiri/proj/neovim-plugin/minuet-ai.nvim
python3 bench/codex_openai_shim.py        # 监听 127.0.0.1:8766

# 另一个终端
printf 'dummy-token' > /tmp/codex-shim.key
BENCH_PROJECT=/home/inubashiri/proj/codex-auth-switcher \
BENCH_SCRATCH=/tmp/repair-codex \
BENCH_CASES=30 \
BENCH_MODEL=gpt-6.1-sol \
BENCH_END_POINT=http://127.0.0.1:8766/v1/chat/completions \
BENCH_KEY_PATH=/tmp/codex-shim.key \
nvim --headless --clean -u NONE -c "luafile bench/repair.lua" -c "qa!"
```

实测每例约 12 秒一个请求、25 秒一个用例（含两次 `cargo check`），30 例跑了 12.8 分钟。
60 次请求零失败、零解析错误，`codex exec` 完全按 `<editable_region>` 格式作答，
「agent 口吻会破坏解析」这个担心在实测里没有发生。代价是比 API 慢，而且占的是
ChatGPT 订阅的额度。

## 怎么跑修复评测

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

## 补全模型还能换成谁

结论是：**手上这两把密钥换不了**。

补全必须走一个能吃 `prompt` 和 `suffix` 的接口。逐个探过之后：

- SiliconFlow 只有 `Qwen/Qwen3-Coder-30B-A3B-Instruct` 支持。其余 10 个模型
  （Kimi-K2.7-Code、GLM-4.5-Air、GLM-5.3-Flash、Step-3.5-Flash、Ling-flash-2.0、
  Ling-mini-2.0、Seed-OSS-36B-Instruct、Hunyuan-A13B-Instruct、Qwen3.5-35B-A3B、
  Qwen3.6-35B-A3B、DeepSeek-V4-Flash）一律回
  `{"code":20031,"message":"FIM is not supported for this model."}`。它列了 99 个模型，
  能用 FIM 的就这一个。
- aihubmix 完全没有：`/v1/fim/completions` 是 404，`/v1/completions` 把它自己列表里的
  代码模型全拒了。`codestral-latest` 和 `aihubmix-Codestral-2501` 回
  `no_available_channel`，Qwen2.5 那几个回 `Model not exist` 或 403，
  `qwen3-coder-flash` 说请求格式不对，`gpt-5.1-codex-mini` 回
  "The requested operation is unsupported"。**它的模型列表是目录，不是库存。**

想换模型只有三条路：拿 Mistral（Codestral）或 DeepSeek 的 key，或者在本机起
llama.cpp / Ollama。这三条都还没有做。

## suffix 到底值多少

补全请求里光标之后的文本（suffix）一直占请求体的大头：`line` 实验里
prompt 868 字符、suffix 15450 字符，估算 4687 token 里有约 4400 是 suffix。
四十个 `line` 用例各跑一遍：

| suffix | 命中 |
| --- | --- |
| 带上 | 29/40（72.5%）、30/40（75.0%） |
| 去掉（`BENCH_NO_SUFFIX=1`）| 20/40（50.0%）、20/40、20/40 |

所以服务端是读 suffix 的，去掉要掉约 23 个百分点。四十例的 95% 区间还有 ±14 点，
量级别太当真，方向是清楚的。

早先我用两条手写探针测过「改 suffix 输出一字不差」，据此以为 suffix 被忽略 ——
那是探针写坏了：两处提示都停在只有一个显然续写的位置，模型根本不需要看后面。
这个教训记在 `bench/README.md` 里。

## 修复要多快才算快

成功率那张表会奖励慢模型，所以另外按「六秒内修好」重算了一遍：

| 模型 | 用例 | 修好 | 六秒内修好 | 中位耗时 |
| --- | --- | --- | --- | --- |
| Qwen3-Coder-30B | 30 | 13（43.3%）| 2 | 7.5 s |
| DeepSeek-V3.2 | 30 | 26（86.7%）| 0 | 13.5 s |
| `gpt-5.6-sol` | 30 | 30（100%）| 30 | 3.4 s |
| `gpt-6.1-sol`（本机登录）| 30 | 30（100%）| 0 | 11.5 s |

只有 `gpt-5.6-sol` 既修得对又修得快。本机 codex 那个虽然也是 100%，但要三倍时间。

## 补全的体验改造

模型那条线已经测到头了，剩下让人难受的都是客户端行为。按六步推进，每步一个本地提交：

| 步骤 | 内容 | 状态 |
| --- | --- | --- |
| 1 | 不该显示的建议不显示（空白、重复光标后文本、重复刚输入的内容）；超长建议按行截断 | ✅ 已完成 |
| 2 | 停顿触发、位置缓存、「打字前进」不重发请求 | ✅ 已完成 |
| 3 | 按 Esc 后原位不再弹出；按词接受 | ✅ 已完成 |
| 4 | 建议下方用一个小框写出接受和丢弃的键 | ✅ 已完成 |
| 5 | 修复诊断时有进度提示，重复触发被忽略 | ✅ 已完成 |
| 6 | 标识符中间不触发、单飞请求、切换 buffer 取消在途、特殊 buffer 跳过 | ✅ 已完成 |

第 1 步新增了三个判断，都在 `lua/bilayer/virtualtext.lua` 的 `should_display` 里：

- 空白建议不显示。
- 建议和光标后已有的文本逐行一致（忽略行尾空白）时不显示，这样「在两个双引号中间补全」不会再看到多出来的引号。
- 建议和「建议出现后你打的字」一致时不显示。

另外 `virtualtext.trigger.max_lines`（默认 10）会把过长的建议截到这么多行，保证看到的就是按下接受键会插入的内容。

顺带确认了一件事：`update_suggestion_on_typing` 本来就在做「你打的是建议的前缀就保留并缩短、不发新请求」，所以第 2 步的「打字前进」不用重写，只需要补停顿触发和位置缓存。

第 2 步修掉了一个更要紧的 bug：补全请求的回调**不记得请求是从哪个光标位置发出的**，结果在一两秒后到达时直接贴在当前光标处显示。也就是说你打字过程中返回的补全，是按旧位置生成的文本贴在新位置上——这是「有时候出的不对」的主要来源。现在：

- 结果到达时如果光标换了行、或者退回去了，直接丢掉。
- 光标在同一行往前走了，就在结果里比对「这期间你打的字」：是补全的前缀就砍掉这段再显示（零请求），对不上就丢掉。
- 换了 buffer 的结果直接丢掉，不会跑到别的文件里去。
- 停顿多久才发请求独立成 `virtualtext.trigger.debounce_ms`（默认 120ms，原来是全局的 `debounce = 400`）。
- 同一个位置、同一个版本号（`changedtick`）不会重复发请求。

第 3 到 6 步：

- **按 Esc 之后原位不再弹出**：记住被拒绝的那条建议和当时的 `(buffer, 光标, changedtick)`，只要这三样没变，同一句话不会再冒出来。
- **按词接受**（`action.accept_word`，默认不绑键）：插到第一个词的词尾；前导空白和标点跟着词一起走，所以 `"hello world"` 按一次拿走 `"hello`，按第二次拿走 ` world`。
- **按键提示**：建议下方用一个小框写出 `virtualtext.keymap` 里配好的接受、按词接受、按行接受和丢弃键（见下文「建议下方的小框」）。
- **修复诊断有反馈**：按修复键（`duet.repair.keymap`）立刻在命令行显示「Bilayer: repairing diagnostics…」，结束时清掉；修错/超时由原有路径报错；修复在途时再按一次会被忽略并提示。
- **光标在单词中间不发请求**：`trigger.skip_in_identifier`（默认开）。词尾（右边不是单词字符）照常触发。
- **没有任何文件的 buffer 不自动补全**：`buftype` 非空（help、quickfix、terminal、nofile）、以及 `gitcommit`、`gitrebase` 不再注册自动触发。只管自动；手动按键仍然可用。

在途请求现在会真的被掐断：关掉建议、退出插入模式、离开 buffer、光标换到别的行或 buffer 时，插件的 curl 进程会被杀掉；迟到的结果即使回来了也不会再用。

## 多个候选：把别的答案列在光标处

模型一次能给好几个答案，以前只留第一个，其余丢掉了。现在其余答案会攒起来，在光标下方列成一个小面板，按 `<C-]>`（`virtualtext.keymap.next`）换下一个。

- 第一个答案照旧流式显示，不等它跑完。
- 第一次按「换答案」时才多用**一次**非流式请求，把 `n = 3` 一起要回来；不是发三次请求。这条实测过：SiliconFlow 的 `/v1/completions` 对 `n: 3` 会返回三条真不一样的补全。
- 只回一条答案的后端（`claude`、`gemini`）不会被要求批量：按下换答案只提示一句「this provider returns one answer at a time」，不发请求。
- 之后换答案就是本地切换，不再发请求。最多留 `virtualtext.candidates.max = 4` 条。
- 在最后一条上再按「换答案」不是绕回第一条，而是**再要一批**：见过的答案都记着，新一批里重复的会被丢掉，所以同一个答案不会出现两次；列表换成新的一批，一批里没有新的就保持原样，并提示一句「no other answer at this position」，不报错。
- 一批请求无论成功、失败还是被下一次补全顶掉，都会结束，不会让列表一直停在「正在取」。
- 面板在 `lua/bilayer/candidates.lua`：无边框、`winblend = 20` 让底下的代码透出来、最宽 `candidates.max_width = 80` 格，并且跟着窗口宽度收（上限是列数减 4）。最后一行是「第几条/共几条」加按键提示。
- 摆放会让开已经打开的补全菜单：先量出光标线以下被菜单占了几行（内建补全菜单和 blink 这类浮在光标处的菜单都算），从菜单下面开始列；窗口下方放不下就翻到光标上方。
- 面板开着时额外挂 `<C-n>` / `<C-p>`。这两个是**缓冲区局部映射**，列表一关就删掉，blink 的全局 `<C-n>` / `<C-p>` 原样还在，所以不抢键。
- 接受一个答案后，剩下的候选留在列表里，可以接着换。

每条候选只显示第一行，这是定的：多行展开会让面板变高，而选错的代价只是再按一下换（本地循环，不发请求）。

## 建议下方的小框：写着按哪个键

建议出现时，光标下面多一个小框，写着 `virtualtext.keymap` 里真正配好的键：接受（`accept`）、按词接受（`accept_word`）、按行接受（`accept_line`）和丢弃（`dismiss`）。一个键都没配就不画。框无边框、半透明（`BilayerVirtualTextHint`，透明度和候选列表一样取 `candidates.blend`），也不抢输入焦点。

- 它和候选列表用同一套摆放规则：在建议下面，让开打开的补全菜单；菜单在窗口底部、框只能翻到光标上方时，如果此时有菜单开着就干脆不画，免得盖住菜单。
- 候选列表开着时不画：列表最后一行已经写着同一批键。
- 修复预览开着时不画：预览有自己的框，一次只让一个框说按键。
- `virtualtext.accept_hint.enable = false` 可以整个关掉。

## 让开 gitsigns 的行内 blame

gitsigns 的行内 blame 画在行尾，和补全建议、修复预览写的位置撞在一起，两条会连成一串。现在只要 Bilayer 要画那一行，就先让 gitsigns 把当前行的 blame 关掉，画完再打开：

- 补全建议出现时，如果 blame 正好画在光标行，就关掉；建议不再显示时打开。
- 修复预览在屏幕上期间关掉；预览清掉时打开，离开或 wipe 掉那个 buffer 时也会还回去。
- gitsigns 只提供全局开关，所以隐藏按「谁要这行」计数：建议和预览同时要，得等两边都放开才真的打开。
- 没装 gitsigns，或者它的行内 blame 本来就没开，这些调用全是空操作。

## 修复的入口挪到看得见错误的地方

修复键（`duet.repair.keymap`）默认不绑；配好之后，人在插入模式里打字、看见红波浪线，不用先 Esc 就能修：

- 以控制键或 Alt 键开头（`<C-r>`、`<A-r>`）的键，普通模式和插入模式都绑。
- 以会打出来的字符开头（`<leader>xx`、`<Space>xx`、单个字母）的键只绑普通模式：插入模式里绑着它，每次敲那个字符都要停下来等 `timeoutlen`，看后面是不是跟完剩下的部分。空格当 leader 的人最明显，每个空格都慢半拍。
- 光标所在行有 error/warning 时，补全后面会跟一句极淡的「修错键 to fix」，和接受键小框同一个颜色；只绑了普通模式的键写成「Esc 修错键 to fix」。`duet.repair.key_hint = false` 可以关掉。
- 修复回来的结果还是 diff 预览；预览期间的按键见下一节。
- 修复请求发出去以后按键不再一直失效：后端一直不回，`unanswered_timeout_ms`（默认 20 秒）到点就清掉命令行那行字、放开修复键并提示。

## 修复预览的按键和它的框

修复（和普通预测）的结果是 diff 预览，预览下面有一个无边框的半透明小框，写着怎么落地：

- 框里写 `apply` / `dismiss` 的真实键：`duet.preview.keymap.apply` / `.dismiss` 配了就用配的，没配就沿用 `virtualtext.keymap.accept` / `.dismiss`；两个都没有就写命令 `:Bilayer duet apply` / `:Bilayer duet dismiss`。
- 预览在屏幕上时，补全的接受键直接落地这次修复，补全的丢弃键把预览扔掉。这两个键只在预览期间、只对当前 buffer 绑定（普通模式和插入模式都绑），预览一关就删掉，所以不和补全自己的映射打架。
- `duet.preview.keymap` 里配的键优先；设成 `false` 就不绑那个键，框里保留命令。

## `after_cursor_filter_length` 该取多少

这个数字决定「补全尾巴和光标后已有文本重复多少字符才裁掉」。我按 `args` 50 例扫了 `0 / 1 / 3 / 15` 四档，结论是**这个基准量不出它**，原因有两层：

- **评测台原先根本没走过滤器。** 它自己 POST curl、直接拿原始响应打分，`utils.filter_text` 只在 `lua/bilayer/backends/` 里被调用。所以四档从一开始就必然一样。现在评测台在打分前会套用插件自己的 `common.filter_context_sequences_in_items`，`BENCH_AFTER_FILTER` 默认 `0`（不过滤），这样历史结果仍可比。
- **就算过滤了，`args` 的打分也看不见。** `score()` 取 `argument_text(output)`，遇到第一个不配对的 `)` 就停；被裁掉的尾巴本来就在打分范围之外。所以 9–11 例的输出确实变了、共裁掉 267–282 字符，但**没有一例翻转判定**，四档全是 24/50。

四档（50 例，ctx-off，Qwen3-Coder-30B，带 suffix）：

| `after_cursor_filter_length` | 命中 | 中位 | p90 | 输出被改 | 裁掉字符 |
| --- | --- | --- | --- | --- | --- |
| 0 | 24/50（48.0%）| 1082 ms | 1982 ms | 0 | 0 |
| 1 | 24/50（48.0%）| 1194 ms | 2582 ms | 11 | 278 |
| 3 | 24/50（48.0%）| 1152 ms | 2626 ms | 11 | 282 |
| 15 | 24/50（48.0%）| 1342 ms | 3395 ms | 9 | 267 |

延迟这几列**不可比**：0 那一档没撞限流，1/3/15 分别撞了 21/26/25 次 `http 429 TPM limit` 重试（每次等 15 秒）。过滤器本身是拿到响应之后在本地跑的，跟延迟无关。

**最后按机制定成 1，不按准确率定。** 理由很直接：这个数字是「最少重复多少字符才裁」，而用户报的 bug 是**一个右引号**——1 个字符。取 3 或 15 都够不着这种短重复，等于没修。1 是能覆盖单字符重复的最小值。另外 `lua/bilayer/config.lua` 里 codestral / openai_fim_compatible 的内建默认是 `0/0`（完全不过滤），用户配置里显式设成 1 是有意为止。

## 引号被顶走的真正修法：在显示和插入时再过滤一次

`after_cursor_filter_length = 1` 配上过滤器，按代码本该裁掉那个重复的引号，但用户实测还是多一个。我把这条链路逐段验了一遍：

- `filter_text` 本身没问题。直接拿 `'0"'` + 光标后 `'"'` 喂进去，出来就是 `'0'`；`'"Hello World!"'` 配 `'"'` 出来是 `'"Hello World!'`（只裁尾巴那一个）。
- 配置值确实是 `1`，而且在顶层（不是 `provider_options` 里面），`get_or_eval_value` 也确实读到了。
- 过滤器确实在 FIM 路径上：`openai_fim_compatible.complete` → `base.complete_openai_fim_base` → 回调里的 `prepare_fim_items` → `common.filter_context_sequences_in_items`。我一度误判成 FIM 不经过滤，看完 `prepare_fim_items` 才确认经过。

那就只剩一个解释：**请求发出去的那一刻，光标右边还没有那个引号。** 补全是异步的，`lines_after` 是发请求时拍的快照；用户在两秒后才敲右半边引号，快照里就没有它，过滤器自然裁不掉。Virtual text 把这条旧建议原样贴到今天的位置上，于是多出一个引号。

所以改成**在显示和插入时按缓冲区当前的真实文本再过滤一次**，落在 `virtualtext.lua` 的 `M.filter_at_cursor`，被 `get_current_suggestion` 调用：

- 它只取光标所在行和前后各若干行（取多少行跟着建议的行数走），不走 LSP、不读全文件，所以每次输入刷新 virtual text 都能承担。
- 用的是同一个 `utils.filter_text`，读同一对 `before_cursor_filter_length` / `after_cursor_filter_length`。两个都是 `0` 时直接原样返回，对禁用过滤的用户行为不变。
- 过滤后剩空白就整条丢掉；这样「建议和缓冲区里已有的东西完全一样」也不需要另一条判断。
- 显示和接受走的是同一个 `get_current_suggestion`，所以看到的就是按下的。

这个修法与成因无关：不管引号是请求时就有的、还是请求后才敲的，插入那一刻它都在缓冲区里。如果用户之后再撞到「模型把整行改写掉」这类问题（截图里 `print "Hello World!"` 是 Python 2 语法，模型可能在往 Python 3 改写），这条也拦不住，那时候再上语法闸。

### 为什么不像 Supermaven 那样「替换到行尾」

Supermaven 的接受不是插入，是**范围替换**：`supermaven-nvim` 的 `completion_preview.lua` 里把范围起点定在「光标 − `prior_delete`」（这个数字由它的服务端给）、终点定在**行尾**（`vim.fn.col("$")`），然后用 `vim.lsp.util.apply_text_edits` 一次性换掉。所以已有的右引号是被「吃掉」的，不是被顶走的——这也是它基本不出这类问题的原因之一。

但这套做法有个前提：模型返回的文本里得包含光标右边那部分，否则替换到行尾就等于删代码。Supermaven 用自己的模型满足了这个前提；我们的 FIM 模型不一定。我把 bench 里四个接了过滤器的 `args` run 翻出来量了一下（50 例一档）：只有 **11 例**发生了裁剪，其中 **10 例裁的是行尾空白**（补全结尾的换行或缩进撞上了光标后的空白），真正重复了正文内容的**只有 1 例**（case 33，模型把光标右边 177 个字符原样又写了一遍，从 `error) = persist_index(...` 开始）。也就是说我们的模型是「只补插入部分」，**49/50 都不包含光标右边的内容**——照搬「替换到行尾」会在这 49 例里把后面那截真代码删掉。

所以取的是同一机制的有界版本：替换范围只覆盖**补全实际重复的那几个字符**。引号那例（`celsius = ""`、光标在中间、补全回 `0"`）裁掉一个字符后插入 `0`，落点和 Supermaven 的替换完全一样；case 33 那种长重复裁完剩 `error) `，接受后正好和光标右边原有的 `= persist_index(...)` 接上。

## 接下来怎么量：分阶段的测试计划

在加用例之前，先把「量出来的数字能不能信」这件事做完。这一步不花 API 钱。

### 阶段 0：把测量本身修对（不花钱）

采集端（`lua/bilayer/context/lsp.lua`）原来有四处会悄悄丢信息，已经改了：

1. 快照缓存只看 buffer 文本和光标位置。诊断后到、语言服务器刚接上，缓存照样命中。现在缓存键里带上诊断、已连接的服务器和配置，并且最多复用一秒。
2. 签名缓存只按函数名做键，跨文件同名会串号；查不到还会永久记住「没有」。现在移除独立的签名缓存，只复用带诊断、服务器和配置状态的整份快照，避免同一行里不同接收者的同名方法串号。
3. 一行里有多个调用时，原来取第一个。现在取光标所在的那个；光标还没敲出右括号时，取最近打开的那个调用。
4. 文本太长时原来从头硬截，诊断整块可能被切掉。现在按块从最不重要的丢起，诊断最后丢，也不会出现半行。极小的 `max_chars` 连外层标签都放不下时不返回文本；定义处文档太长时先保留裸签名。

所有 LSP 请求现在共用从采集入口开始计算的一份剩余时间，默认预算改为 120 毫秒，不再每个请求各等一轮。同步语法解析、文件加载和本地格式化无法抢占，因此还不能声称墙钟硬上限已经达标。`collect()` 的第二个返回值给出 `elapsed_ms`、`cache_hit`、`timed_out` 和各来源的输出/裁掉字符数；来源字符数不含外层标签和来源之间的分隔换行，裁掉量只计最终字符预算裁剪，不计 hover 等来源自身的预截断。

判分端有三处会让数字失真（`bench/run.lua`、`bench/repair.lua`、`bench/report.lua`）：

1. `args` 实验切前缀时把参数和右括号一起切掉，判分时又把候选里的右括号剥掉，所以「调用没闭合」也能算对。现在参考解包含右括号，判分分两个口径报：完全一致要求写出右括号，`arguments_match`（参数相符）容忍漏掉它，不代表调用闭合或编译成功；两个数字分开列，差值就是模型写得出参数、收不住调用的次数。
2. 修复判分只看「有没有解析到带位置的错误」，不看 cargo 的退出码。现在要求退出码为 0，并把每例的退出码写进结果。
3. 报告里的对照组只按实验名、provider、项目、用例数配对，可能拿别的模型来比。现在用 `pair_id` 核对用例、设置和四份实际内容身份：项目及 Cargo 解析出的依赖源码、有效上下文与请求配置、当前插件与评测源码（包含未提交的改动）、实际运行的工具链和解析器。请求前后复核身份，Cargo 依赖解析只允许 `--offline --locked`，不下载依赖。候选对照必须带有完整题面清单，重新计算题面、设置和配对哈希，不能只信它保存的 `pair_id`。哈希缺失、输入中途变动、双方运行状态不符或对照不唯一时，都不自动算差值。源码树的符号链接、敏感文件名、读文件失败或超出快照预算都会让证据失效，不会跳过后继续宣称可比。自定义回调读取的外部状态仍需冻结；身份相同也不意味着模型输出确定。

**验收**：新增离线单测全绿（`make test`），用假的传输核对评测与插件生成的最终请求。先对已有输出重新判分，不为这个步骤调用 API。需要生成新输出时，只有确认单价、token 上限和请求数上限后才计入 50 元预算执行；SiliconFlow 是远程服务，不能当成免费本地模型。新旧分数分开列；请求内容或题面变了，就不能声称只是重新判分。旧结论里那些一两个用例的差别如果修正后消失，就以新数字为准，并在文档里说明原因。

2026-11-09 本轮 `make test` 通过 255 项测试，Lua 静态检查通过，`git diff --check` 通过。离线验证还包含一个真实 Cargo 小项目：不调用模型，使用已安装工具链执行离线依赖解析；默认 FIM/chat 配置都能生成有效配置身份，同一内容重复采集保持一致，修改源文件后输入身份变化。传输回归验证了请求前后各采集一次，并且三种身份中的任意一种中途变化都会清空对应证据。期间没有调用付费 API。

阶段 0 尚未宣布完成，下一轮仍只做离线工作：

1. 已完成保存的 15 次 `args` 运行的离线重新判分，每次 50 例，共 750 份已有输出，不生成新回答、不重新过滤、不覆盖原始响应。独立结果在 `bench/rescores/20261109-args/`，其中 `SUMMARY.md` 逐次列出旧分数、要求右括号的新精确分数及参数相符分数；每份 JSON 记录输入文件和判分源码哈希。`053023` 的旧 28 例变为精确 26 例，`053247` 的 26 例变为 24 例，`054842` 的 27 例变为 25 例，`055102` 的 26 例变为 23 例，其余运行不变。独立重放核对了全部 15 份结果与当前判分函数逐字段相等，原输入和判分源码哈希一致，且没有新增 `pair_id`。这里只是判分口径修正，不是模型重测或上下文收益比较；旧文件仍缺少身份信息，不自动配对。
2. 已补齐运行环境身份：记录真实 Neovim 可执行文件及 Lua 运行库、实际 cargo/rustc/rust-analyzer、编译器驱动、已安装标准库源码、被固定加载并完成试解析的 Rust 解析器及其 ABI/语法版本。rustup shim 通过项目目录下的离线解析找到真实二进制，不把 shim 自身或版本号当成工具内容。两臂记录相同安装清单，LSP 初始化、连接数和真实服务器信息另记；关闭臂不得启动 LSP 或调用采集器。完整测试增至 305 项，静态和格式检查通过。独立网络隔离冒烟验证了两次运行环境快照相同，关闭臂没有活动 LSP；这是身份验证，不是采集延迟测量。支持范围为 Linux ELF 和列明的工具/源码，不含所有系统动态库、target rlib、缓存或 CPU 调度，也不是整个宿主环境已冻结。
3. 每例统计已接通：`utils.get_context()` 保留采集器的第二返回值，评测把它原样写入 `cases[].collection_stats`，包括没有返回上下文文本但已有耗时/超时信息的情况。关闭采集或没有测量时字段缺省，不填虚假的零耗时。离线回归覆盖请求传递、JSON 持久化和空文本情况；接通统计时全套 259 项测试及静态检查通过，后续运行环境和隔离负载回归已将总数增至 323。真实开启臂尚未进入采样，因此采集 p95、超时和缓存命中仍未验收；同步解析和文件加载仍可能让实际耗时超过 120 毫秒。

进入付费模型实验前，还需要完成阶段 1 的开发/留出题库及参考检查，冻结清单，核实单价与每批请求/token 费用上界。以上未完成项不能用现有单测通过来代替。

### 阶段 1：题库，60 例开发 + 60 例留出（不花钱）

补全五组，每组 12 例（开发 6 + 留出 6）：

- C1 单行表达式：同一行里的局部变量、字段、方法调用。这是对照组，量的是基线。
- C2 跨文件签名：要补的调用定义在另一个文件，答案取决于那个文件的参数顺序或参数名。
- C3 定义处文档：答案取决于定义上方的 `///` 注释，比如参数含义决定该填哪个常量。
- C4 诊断约束：光标处已经有错误诊断，正确答案必须让这条错误消掉，比如类型转换或借用方式。
- C5 本文件符号面：答案取决于本文件里另一个结构体或枚举的字段名，而且符号表长到超过一轮上下文预算，考验截断有没有保住有用的那部分。

修复五组，每组 12 例（开发 6 + 留出 6）：

- R1 单文件编译错误：借用、可变性这类。
- R2 改签名后的调用点：定义所在的文件改了，调用方没跟上。
- R3 测试失败：编译通过，逻辑错。
- R4 trait / impl 不匹配：缺方法，或类型不满足约束。
- R5 要读另一个文件的常量或文档才能改对。

每个用例要有四样东西：一份参考解；一个能抓住错误的检查（修复集用 `cargo check` / `cargo test`，补全集用「参考解前缀 + 期望后缀」）；一句信息依赖说明（不提供哪段上下文时模型做不对，提供后能做对）；以及固定的种子和文件哈希。

**验收**：参考解通过、错误解被检查抓住；改变跨文件定义或文档中的依赖信息时，参考答案必须随之改变。题库是否合格靠这些可复现检查证明，不以某个模型能否涨分为门槛，也不能为凑出涨分反复换题。开发集用于定位失败；留出集在运行前固定清单和哈希，最后才打开。

### 阶段 2：三个模型各筛一遍（第一轮最多 50 元）

按「每答对一题花多少钱」排，不按单价排：先 Qwen3-Coder-30B（SiliconFlow 远程 API，本机配有客户端），再 DeepSeek-V3.2，最后 gpt-5.6-sol。

预算分五份：2 元（10 例试跑，确认脚本通）、10 元（开发集初测）、18 元（开发集复测与最多两轮改进）、15 元（全部调参结束后才跑的冻结留出对比）、5 元余量。留出集不能用于模型筛选或中途复测。每批先记录单价、最大输入/输出 token 和明确请求数上限；无法给出费用上界的渠道不启动。

停止条件：花满 50 元、请求数到上限、或者某个模型连续两批都没有收益。不自动加预算，不自动换模型。

### 阶段 3：最多两轮改进（只在开发集上调）

每轮只改一处，必须对应开发集里一个具体的失败模式，提交信息里写清是哪个用例、为什么这么改。改完只在开发集上量。

**验收**：开发集准确率提升 ≥5 个百分点，并且回退的用例不超过 2 个。达不到就撤掉这轮改动，不进下一轮。最多两轮。

### 阶段 4：冻结留出集，一次性对比

留出集只在最后跑一次。跑完不允许再按它的结果调参。

报告四项：准确率；及时正确率（参考检查通过且在 800 毫秒内首次出代码的例数 / 全部用例数）；延迟（首次出代码的中位数和 p90）；每答对一题的成本。自动评测不能推断用户是否接受建议；实际接受率要另做交互测试。非流式请求的完整响应耗时不能冒充首次出代码耗时。

对外说「准确率提升了」的门槛：点估计 ≥10 个百分点，并且配对检验显著。达不到就只报数字，不说提升。

延迟目标（不改模型的前提下量）：补全首次出代码中位数 ≤800 毫秒、p90 ≤1.5 秒；上下文采集 p95 ≤80 毫秒（硬上限 120 毫秒）；修复预览中位数 ≤5 秒、p90 ≤12 秒。插件常驻内存 ≤50 MiB，不引入本地向量模型或 GPU。

## 依赖消融：可见文本里到底有没有唯一来源

2026-11-10 在冻结题库上做的机械核对，离线、不调模型、不联网：按生产采集路径（pinned rust-analyzer、pinned 解析器、`utils.get_context`）把每个用例的「挖掉答案的缓冲区 + 实际采集到的上下文」拼成模型可见文本，再问一句：这条依赖的信息，是不是只能在声明的那个位置看到？

106 例里 82 例标了依赖，24 例没有。两个判据各跑一遍，互不覆盖：

| 判据 | absent | unverified | unchecked |
|---|---|---|---|
| `token_unique`（token 在可见文本里只出现 1 次） | 0 | 5 | 77 |
| `source_content_unique`（声明本身携带的信息只出现在声明处） | 5 | 1 | 76 |

按类型（`source_content_unique`）：doc 3 唯一 / 9 未检查，sibling_symbol 1 / 1 / 10，diagnostic 1 / 11，definition 0 / 36，constant 0 / 10。

**结论：这批用例的依赖前提没有站住。** 未检查的绝大多数不是测量噪声，是结构性的：

- 36 例 definition：10 例的声明被 16k 上下文窗口截掉；14 例是修复用例，按设计根本不给编辑器上下文；12 例 R4 的修复改动落在声明行上，记录的 span 位置对不上。
- 10 例 constant（R5）与全部 R2 都是修复用例，依赖在另一个文件，上下文里没有。
- 10 例 sibling_symbol、9 例 doc 同样被窗口截断。

`token_unique` 这个口径还额外偏窄：题库挑的 token 是 `account`（可见文本里 49 次）、`codex_home`（8 次）这类短标识符，要求「全文只出现一次」几乎恒假，所以那一栏不能当消融结论用，只能说明口径本身写错了。

**这组数证明什么**：在冻结题库上，按插件真实的采集路径，「声明位置是依赖信息的唯一可见来源」这种情况基本不存在 —— 不是唯一，而是常常根本没有。
**这组数不证明什么**：模型会不会用这条信息、模型能不能做对、答案是否唯一。它不是模型实验。

### 更正：上面那张表有一部分量的是采集预算，不是采集能力

上面那张 106 例的表已经被下面的重测取代，原因有两个，都是量出来的，不是推测。

**一、采集器的 120 毫秒预算是硬上限，连续换用例时会把整块内容丢掉。**

同一批用例、同一份代码、同样的顺序，只改 `timeout_ms`：

| 用例 | 预算 120 毫秒（生产默认） | 预算 5000 毫秒 |
|---|---|---|
| C2-001 | 121 毫秒耗尽预算，`timed_out`，**没有 call_signature 块** | 36 毫秒拿到，块里就是 `pub fn snapshot_path(config: &Config, id: Uuid)` |
| C3-005 | 121 毫秒耗尽预算，**没有 call_signature 块** | 4 毫秒拿到，块里就是那段 `///` 文档 |

不是因为服务器慢：在充裕预算下这两个用例 4–36 毫秒就答完了。是短预算会让采集器放弃请求，而放弃的请求仍在服务器队列里，于是后面的用例更容易再超时 —— 退化是累积的。补一道 `textDocument/documentSymbol` 同步屏障（让服务器先处理完变更通知）**没有**解决问题，可见瓶颈就是预算本身。

所以：`timeout_ms = 120` 下的这批数，量的是「服务器能不能在 120 毫秒内答复」，不是「采集器能不能把声明注入进来」。要回答后者，必须用充裕预算，并明确标注。

**二、同一条诊断会被推送两次，两次的措辞不一样。**

C4 的 fixture 第一轮推 `missing field \`count\` in initializer of \`CountCard\``，随后又推一份 `missing structure fields:`（把具体字段名挪进子消息）。采集器看到的是**最后一份**，于是 C4-001 拿到三条（含具体那句），C4-002 及之后只拿到两条，「missing field …」那句消失。题库记录的 probe 是前者，检查自然判为「不在 diagnostics 块里」。

这不是探针写错，也不是采集器漏采 —— 是**同一用例的可见文本随时间变化**。这样的用例本身不合格：模型在真实编辑时看到的也是最后一份。修法是让题库只记录「稳定那份」里的文本，或者把推送时序固定下来再记 probe。

**用充裕预算重跑整库（`BENCH_BANK_CONTEXT_TIMEOUT=5000`，103 例，deadline hits 0）**：

| 判据 | absent | unverified | unchecked | 定位到 | 未定位 |
|---|---|---|---|---|---|
| `token_unique` | 48 | 20 | 11 | 68 | 11 |
| `source_content_unique` | 59 | 8 | 12 | 67 | 12 |

按类型：definition 12 例（1 absent / 11 unverified，全部落在 call_signature 块上）、diagnostic 58 例（47 absent / 11 unchecked）、doc 9 例（全 unverified）。

真正值得读的一行是 **47**：58 个修复类依赖里，有 47 个的声明文本在 diagnostics 块里只出现一次 —— 修复提示词确实能唯一地给出那条错误。definition 与 doc 两组则全部是「能看见但不止一处」，也就是说它们的信息在可见文本里存在，只是不唯一。

这些仍然只是可见文本的机械核对：它不说模型会不会用，不说答案对不对。

**三、定义片段的 400 字符上限会切掉签名。**

采集器把「文档 + 签名 + 函数体」拼成一个片段，再整体截到 400 字符。文档很长时（例如连续
30 行 `///`，约 600 字符），截断落在文档中间，签名整条被丢掉 —— 而签名正是这个块存在的
理由。现在先放签名（不会被截），再从文档顶部往下放放得下的整行，剩下的长度给函数体；被
丢掉的文档字符计入 `dropped_chars`，不再显示为 0。单测覆盖了文档一行都放不下和只放得下
一部分两种情形。

### 冻结题库（92 例）上的可见性重测

2026-11-11 用 `BENCH_BANK_CONTEXT=1` 在现题库上重跑了这个 pass，采集器用生产默认的
400 毫秒预算，`FROZEN.json` 因此多了一节 `dependency_context`。92 例里 68 例有依赖
（24 例没有依赖），全部被定位到：

| 判据 | 唯一（absent） | 重复（unverified） | 没找到（unchecked） |
|---|---|---|---|
| `token_unique` | 48 | 20 | 0 |
| `source_content_unique` | 55 | 1 | 12 |

按类型：diagnostic 47 例全部唯一；definition 12 例里 1 例唯一、11 例重复；doc 9 例全部
重复。也就是说修复类依赖的信息在可见文本里是唯一的一份，而跨文件签名和文档在文本里出现
不止一次。

**时限这一项要单独说，而且我先前的解释是错的。** 整库那次运行里 18–19 例耗尽了 400 毫秒
预算，正好是 C2 的十例和 C3 的全部九例 —— 唯一需要跨文件取定义的两组；C1、C4、C5 和四个
修复组一次都没超时。我一开始把这写成「共用的 400 毫秒预算不够，跨文件内容取不到」。

随后我单独重跑了三条（C2-001、C2-004、C3-001）：同一个 400 毫秒预算，它们分别用 84、
11、3 毫秒就采完了，`call_signature` 块都在，`timed_out` 都是 false。把用例之间的等待
从 120 毫秒加到 1 秒再重跑整库，超时数仍旧是 18。所以这是「92 例连续压在同一台服务器上」
的批量环境造成的，和单次编辑的采集耗时不是一回事，具体机制还没查清。在上面那两行里，
`source_content_unique` 的 11 个 unchecked（C2 九个、C3 两个）描述的是批量环境，不能读成
「插件默认设成这样就会丢签名」。目前没有证据支持调大默认预算，我也没有改它。

## 阶段 2 第一批：开发集 30 例的实测

2026-11-10 用冻结题库的开发集跑了一轮，模型是 `Qwen/Qwen3-Coder-30B-A3B-Instruct`（SiliconFlow），温度 0，`max_tokens` 为 args 40、line 24，并发 1，四臂串行，每臂各跑一次。

| 实验 | 用例 | 关上下文 | 开上下文 |
|---|---|---|---|
| args | 18 | 15/18（83.3%） | 第一次 14/18，第二次 15/18 |
| line | 12 | 2/12（16.7%） | 2/12（两次都是） |

按 `case_id` 逐例配对（两次运行的用例与文件哈希一致）：

- args 第一次：两臂都对 13 例，只有关上下文对 2 例（C2-003、C3-006），只有开上下文对 1 例（C2-004），两臂都错 2 例。
- args 第二次（修完 `bench/run.lua` 的诊断投递 bug 后）：两臂都对 14 例，各有 1 例只有自己对。净差 0。
- line：两臂对的都是那 2 例，两次运行都没有任何一例翻转。

**同一臂两次运行就翻了：** C2-003 在两次开上下文运行里，提示词与注入上下文完全一致（18 例的 `context_chars` 一个都没变），模型一次输出 `canonical`、一次输出 `current`，后者才是答案。温度 0 不等于确定性，服务端仍有波动。这一条直接说明：18 例里一例之差不能当结论，前后两次「context 有害」「context 无差别」的说法都不成立。

**修完诊断 bug 没有改变注入内容：** line 组六个 C4 用例的 `context_chars` 修复前后完全相同（75、75、75、75、75、74），说明那次修复走的是等待与版本记录路径，实际注入的诊断文本没有增加。C4 真正的问题是另一件事：离线 rust-analyzer 推给插件的是 `missing structure fields:` 这种措辞，而题库记录的依赖文本是 rustc 的 `missing field ...`，两者对不上。

**开关上下文为什么动不了结果，日志里有直接证据**：开上下文时实际注入的上下文长度是 args 60–509 字符（中位 303），line 0–247 字符（中位 75）。而一次请求的提示词本身就有几千个 token（line 第一例是 735 + 15414 字符，约 4638 token）。也就是说「开上下文」在开发集上只多给了一两百个字符，而且给的通常不是答案依赖的那段 —— 与依赖检查的结论一致：跨文件定义没有被采集进来，远处的声明也被上下文窗口截掉了。

**花费**：结果文件不记录 token 用量，SiliconFlow 的余额接口已经下线（`/v1/user/info` 返回 HTTP 410），账单数字读不到。按日志里的字符数估算，两臂合计约 45 万输入 token、不到 2 千输出 token，按该模型挂牌价粗估几毛钱，50 元上限没有动。准确金额只能去服务商控制台看，不能从运行记录里推。

**没算成的东西**：这四次运行没有记录输入身份哈希，自动配对因此拒绝计算差值（打印 `input_manifest_hash: unavailable`），上面的配对比较是按 `case_id` 逐例手动做的，不是自动配对的结果。

**这批数不证明的东西**：18 例和 12 例都太小，一例之差是噪声；温度 0 不等于确定性；line 两臂都是 2/12，说明这个模型逐字还原整行很难，不能读成「上下文有害」。

## 还没做的

- 阶段 0 的真实采集脚本和新增回归已完成，父会话最后独立运行 `make test`：323 项测试、LuaLS、`git diff --check` 通过，原始 `bench/results` 未修改。完整输出在 `/tmp/bilayer-stage0-parent-final-tests.log`。之后只做离线证据保留补丁：在就绪检查可能失败前保存实际初始化状态、固定命令和 `server_info`，未初始化客户端不伪造信息。新增失败路径回归后全套 324 项测试和 LuaLS、格式检查通过，日志在 `/tmp/bilayer-stage0-workload-evidence-followup-tests.log`；没有重新运行真实服务器或负载，也没有向历史结果回填元数据。
- 真实采集验收仍未通过，没有冷/缓存命中样本的性能结论。第一次实际调用在预检阶段退出：新 user namespace 中无法读取 `/proc/1/ns/net`，未启动工具、服务器或采样。失败证据保留在 `/tmp/bilayer-stage0-collector.json` 和 `.log`。
- 经架构审查，第二次独立调用改由可信外层命令在隔离前记录原网络 namespace；协调器与两臂核对严格格式的不同 namespace、仅 `lo` 接口及一致的继承证据，仍不放开网络。新证据是 `/tmp/bilayer-stage0-collector-netns-v2.json` 和 `.log`，原失败证据前后 SHA256 一致。此次退出码仍为 2：关闭臂完成 10 例且采集器调用为 0；开启臂的真实服务器已初始化、文档符号返回 2 项、固定解析器试解析成功，但原生诊断拉取返回空列表，未满足“初始诊断非空”的门禁，未开始冷/缓存命中采样。60 次有界就绪探测约 6.13 秒后退出，总墙钟约 12.08 秒；这些都不是采集器耗时。两臂的运行环境、配置和题面哈希一致。没有进行第三次调用或挑选快样本。
- 当前只准备一个可离线检查的候选题面：用顶层 `#[path = "bilayer_native_diagnostic_missing.rs"] mod bilayer_native_diagnostic;` 替代 `missing_name`，保留两个 Rust 源文件和十个调用。已安装标准库有同样的 `#[path]` 模块写法，但这只能支持语法和路径解释，不能证明当前 rust-analyzer 在禁用 cargo check 时会产生诊断，也不能解释上次空诊断的原因。本轮不进行第三次真实调用；后续真实验证需要另行明确执行范围。
- 候选题面已写入并完成离线参考检查：固定路径加载已安装的真实 Rust 解析器，两份源码均无语法错误；磁盘内容与哈希一致，缺失模块明确返回 `ENOENT`，原有十个参数用例及切口不变。新增反例覆盖题面被改、源码清单不符、目标实际存在/为符号链接以及其他文件错误。父会话运行 `make test`：326 项测试和 LuaLS 通过，定向 StyLua、`git diff --check` 及四份原始证据的 SHA256 检查通过。默认 `make test` 只核对题面文本、哈希、缺失路径和十个用例，不需要本机安装 Rust 解析器或标准库源码；`BENCH_FIXTURE_REFERENCE=1 make test` 才会加载已装解析器试解析两份源码，并检查本机 `#[path]` 示例，缺解析器或源码时直接失败而不跳过。日志在 `/tmp/bilayer-stage0-portable-full-tests.log`、`/tmp/bilayer-stage0-local-reference-optin.log`。本轮没有运行真实服务器或负载，也没有调用模型；这些检查不证明 rust-analyzer 实际发出诊断。
- 系统已清理 `/tmp` 下的原始失败证据、日志和校验清单副本（2026-11-09 晚间），所以上面提到的 `/tmp` 路径现在都不存在，也无法再对这四份文件做 SHA256 复核。两次调用的结论和逐项验收仍保存在 `~/.dsh/nest/projects/bilayer-stage0/tasks/S0-workload/RESULT.json`，离线题面任务保存在同目录的 `S0-diagnostic-reference/RESULT.json`。以后要复核只能重新生成证据，不能凭记忆补写旧数据。
- 采集证据已改成分协议记录：原生拉取不再把请求时的 buffer 版本号当作诊断版本，改记 `request_tick`、`kind`、`result_id`、`items_present`、`count`，并显式写 `content_tie = request_tick_unproven`；推送只在服务器给出数字版本时记 `version_source = server_publish`。编辑后是否就绪改由纯函数 `settled()` 判定，`settle` 记录 `expected_tick` 和 `content_tie`。这只让证据不再误导，不修复也不解释上次空诊断。全套测试增至 328 项并通过，LuaLS、定向 StyLua、`git diff --check` 均通过；本轮没有启动服务器或负载。
- 真实诊断、编辑后就绪、冷采集延迟和缓存命中仍未验收。原生拉取报告与编辑内容的对应关系无法由协议证明，现在只如实记为未证明，而不是当作版本同步证据。同步解析/文件加载的实际超预算情况也未获得；阶段 0 不据此宣布全部完成，更不启动付费模型实验。这个安全合成负载即使成功，也不代表用户项目或模型请求延迟。
- 后续开发/留出题库、成本上界与模型筛选尚未开始，不能拿本轮单测数量代替模型效果验收。

## 文件地图

| 文件 | 作用 |
| --- | --- |
| `lua/bilayer/context/lsp.lua` | 采集编辑器上下文 |
| `lua/bilayer/config.lua` | 补全侧默认值（`context_providers.lsp`、`virtualtext.accept_hint`、`virtualtext.candidates`） |
| `lua/bilayer/virtualtext.lua` | 补全的显示、触发、接受和过滤 |
| `lua/bilayer/backends/openai_base.lua` | 把上下文注入 FIM 请求 |
| `lua/bilayer/candidates.lua` | 光标处的候选列表，以及两个小框的摆放 |
| `lua/bilayer/duet/config.lua` | duet 的模板，以及 `repair` 和 `preview` 的默认值 |
| `lua/bilayer/duet/preview.lua` | diff 预览、按键框和预览期间的按键绑定 |
| `lua/bilayer/duet/init.lua` | `:Bilayer duet` 命令、自动触发和 buffer 事件 |
| `bench/run.lua` | 补全评测 |
| `bench/repair.lua` | 修复评测 |
| `bench/codex_openai_shim.py` | 把本机 codex 登录转成 chat-completions 的 shim |
| `bench/README.md` | 评测台英文说明和全部结果表 |
| `tests/run.lua` | 单测入口 |

以上路径都相对于仓库根 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim`。

## 编辑历史那一档的数字作废（2026-11-11 夜间修正）

先说结论：此前所有「带上编辑历史就大幅提升」的数字都不能用了，因为评测台在造那条假编辑时，把**答案本身**塞进了上下文。

`bench/run.lua` 为每个用例补的那条 recent edit 用的是 `lines_for(file)[case.row + 1]`，也就是被挖掉的那一行（`or case.expected` 这句兜底把意图说明白了）。于是「上下文 + 编辑历史」这一档实际上是把期望输出原样递给模型，`line` 分项因此稳定 7/7、「args」分项 5-6/17。这不是功能收益，是泄题。现在默认种子换成挖空处**下面那一行**（`case.row + 2`，它的文本本来就在 suffix 里），既能挂在同一文件同一位置，又不会带上答案；要指定记录仍然用 `BENCH_SEED_EDITS`。`BENCH_CONTEXT_EDITS` 那一档从下一轮起重新测。

## 注入位置改成在提示词最前面（同一批 30 次配对测量）

两棵树、六个档、各三次重复、串行单并发，全部 exit 0、`request_failures` 为 0：

| 分项 | 旧树（顶部注入）off / on | 新树（光标前注入）off / on |
|---|---|---|
| args（17 例） | 13/17 · 14/17 | 13-14/17 · **3/17** |
| line（7 例） | 3-4/7 · 3/7 | 3-4/7 · **2/7** |

顶部注入的 on 档三次重复完全稳定：args 14/14/14，逐例比较是 C2-004 与 C5-002 由错变对、C2-003 由对变错，净 +1 例。C2-004 恰好是「答案里的 `config` 在可见文本里根本不出现、只存在于别的文件的定义里」那一例，也就是上下文真正补上了缺失信息的那一例。光标前注入则是灾难：模型直接开始续写 `</editor_context>`，或者把 suffix 重抄一遍，17 例里掉 10 例。

所以注入位置回退到最前面（`ad3b4c1`），同时加了 `lsp_placement` 开关（`top` / `top_comment` / `before_cursor` / `before_cursor_comment`），让同一棵冻结树能一次批量比较四种位置；两个 `comment` 档会把上下文的每一行加上当前 buffer 的注释符，让它读起来像一条注释而不是一段标记。

## 这套题本身的天花板

离线复核 47 个 dev 用例的可见文本后发现：只有 10 例存在「答案里的标识符在可见文本中完全不出现」的情况（args 2 例、line 4 例、repair 4 例）。其余 37 例模型不靠上下文也能答对，因此这些例子只会稀释测量，不会贡献收益。args 分项的实际上限接近 14/17——也就是现在顶部注入已经拿到的数字。

下一轮要回答的是两个具体问题：注释包裹（`top_comment`）能不能把 line 分项掉的那 0.7 例找回来，以及把上下文预算压到 240 字符后还能不能保住 C2-004 与 C5-002 这两例的收益（少一点噪声、同样的信息）。

## 冻结树上的第二轮：三种注入形态都在噪声里

同一棵树（`ad3b4c1`）、串行单并发、每档三次重复：

| 档 | args（17 例） | line（7 例） |
|---|---|---|
| 顶部裸注入（`top`） | 14 / 14 / 14 | 3 / 3 / 3 |
| 顶部注释包裹（`top_comment`） | 15 / 15 / —（一次跑在用例开始前就因 `RUNTIME_TIMEOUT` 退出） | 3 / 3 / 3 |
| 顶部 + 240 字符预算（`top_comment` 之外的 `small`） | — / 15 / 13（13 那次有两个请求 http 500 记成错，不算） | 3 / 3 / 3 |
| 顶部 + 修正后的编辑历史 | — | 4 / 3 / 3 |

`suffix` 先摆一个事实：`top_comment` 比 `top` 多出的那 1 例就是 C2-003，也就是此前记录过的那一例温度 0 下仍在 `canonical` 与 `current` 之间翻面的用例；`line` 三档逐例完全相同。**注释包裹、压缩预算都没有把 C2-003 之外的任何一例改变**。修正后的编辑历史档只多中 C1-003 一次（三次里的第一次），均值 3.33 对 3.00，属于单例翻转，不能算收益。

所以到这一轮为止的诚实话：在这套 dev 题上，上下文正收益只有一个到两个用例的量级（C2-004、C5-002），而且被 C2-003、C1-003 这类翻面用例抵消，任何注入形态都分不开。dev 分项已经被这套测量用到饱和。

一个测量卫生问题：`settings_hash` 在同一档的不同重复之间并不相同。原因是 `bench/run.lua` 把自适应的 `tpm_limit` 也算进了身份，而每次遇到 429 这个值会乘 0.7 下调，于是 429 次数不同的两次相同配置会得到不同的设置哈希。这不影响命中数，但会让「同一档」看起来像两种配置，下一轮应该改成对配置上限取哈希，而不是对运行期被下调后的值取哈希。
