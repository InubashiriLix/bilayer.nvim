# 进度总览（中文）

这份文档用中文记录这个分支做了什么、实测结果如何、现在卡在哪。
仓库里其他文档都是英文的（`README.md`、`CHANGELOG.md`、`bench/README.md`），
这份是唯一的中文说明。

## 一句话现状

在 `feat/lsp-context` 分支上做了 79 个本地提交，做的是三件事：LSP 上下文感知的
补全、诊断感知的修复模式，以及补全的客户端行为（不该显示的建议不显示、结果按发出
请求时的光标位置核对、接受和丢弃的键写出来、把其余答案列在光标处）。插件现在叫
Bilayer。对照评测台量下来，补全注入上下文没量出收益（功能默认关闭、不作质量承诺）；
修复那边诊断块确实有用，但模型越强增量越小：小模型多修 37 到 42 点，DeepSeek-V3.2
多修 30 点，到 gpt-5.6-sol 两臂全过、增量归零。提交现在都放在 `InubashiriLix/bilayer.nvim` 上。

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
| gpt-5.6-sol | 30 | 30 (100%) | 30 (100%) | +0.0 点 | 过了 |
| gpt-6.1-sol（本机订阅，走 shim） | 30 | 30 (100%) | 30 (100%) | +0.0 点 | 过了 |

对照臂就是把诊断块删掉、其他完全一样的请求。小模型上删掉诊断块之后文件基本修不好
（4.2% 和 6.7%），说明修复能力几乎全部来自诊断信息，而不是提示词本身。

换成 DeepSeek-V3.2 之后修复臂 86.7%，过了 60% 门禁，但对照臂也涨到 56.7%：
强模型不给诊断也能自己修好大部分，诊断块多带来的反而只有 30 点，比小模型的
37 到 42 点少。

再换到 gpt-5.6-sol，**两臂都是 30 个用例全过**，差值 0。用本机 ChatGPT 订阅跑的
gpt-6.1-sol 也一样，两臂 30/30，差值 0。这时候门禁已经失去意义了：
任务对这个模型太简单，有没有诊断块都能修好，诊断块的价值被压到零。

所以规律很清楚：模型越强，诊断块带来的增量越小，强到一定程度就没用了。
这些数据没有任何一行说明诊断块会让强模型变差，它只是变得多余。

## 用哪条通道跑

两把 key 都充值过了，现在 SiliconFlow 和 aihubmix 的正常请求都能过：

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
2. 签名缓存只按函数名做键，跨文件同名会串号；查不到还会永久记住「没有」。现在按「buffer + 名字 + 行」缓存，只缓存查到的结果。
3. 一行里有多个调用时，原来取第一个。现在取光标所在的那个；光标还没敲出右括号时，取最近打开的那个调用。
4. 文本太长时原来从头硬截，诊断整块可能被切掉。现在按块从最不重要的丢起，诊断最后丢，也不会出现半行。

判分端有三处会让数字失真（`bench/run.lua`、`bench/repair.lua`、`bench/report.lua`）：

1. `args` 实验切前缀时把参数和右括号一起切掉，判分时又把候选里的右括号剥掉，所以「调用没闭合」也能算对。现在参考解包含右括号，判分分两个口径报：完全一致要求写出右括号，「调用闭合」容忍漏掉它；两个数字分开列，差值就是模型写得出参数、收不住调用的次数。
2. 修复判分只看「有没有解析到带位置的错误」，不看 cargo 的退出码。现在要求退出码为 0，并把每例的退出码写进结果。
3. 报告里的对照组只按实验名、provider、项目、用例数配对，可能拿别的模型来比。现在每次运行写一个 `pair_id`（用例清单 + 影响结果的设置 + 插件版本），配对必须唯一，找不到或找到多个都直接说出来。

**验收**：新增单测全绿（`make test`）；用修好的判分器重跑现有那批评测，新旧数字并排放进 `bench/README.md`。旧结论里那些一两个用例的差别如果修正后消失，就以新数字为准，并在文档里写明旧数字为什么不可信。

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

**验收**：开发集上「有上下文」和「无上下文」各跑一遍。同一个模型两次差 ≥10 个百分点，说明这批用例确实吃上下文；不到就重写这一组用例，而不是去改模型。

### 阶段 2：三个模型各筛一遍（第一轮最多 50 元）

按「每答对一题花多少钱」排，不按单价排：先 Qwen3-Coder-30B（本机 SiliconFlow，已经配好），再 DeepSeek-V3.2，最后 gpt-5.6-sol。

分批花：2 元（10 例试跑，确认脚本通）→ 10 元（开发集全量）→ 15 元（留出集全量）→ 18 元（复跑最不确定的那一组）→ 留 5 元余量。

停止条件：花满 50 元、请求数到上限、或者某个模型连续两批都没有收益。不自动加预算，不自动换模型。

### 阶段 3：最多两轮改进（只在开发集上调）

每轮只改一处，必须对应开发集里一个具体的失败模式，提交信息里写清是哪个用例、为什么这么改。改完只在开发集上量。

**验收**：开发集准确率提升 ≥5 个百分点，并且回退的用例不超过 2 个。达不到就撤掉这轮改动，不进下一轮。最多两轮。

### 阶段 4：冻结留出集，一次性对比

留出集只在最后跑一次。跑完不允许再按它的结果调参。

报告四项：准确率；及时准确率（补全在 800 毫秒内到达并被接受的比例）；延迟（首次出代码的中位数和 p90）；每答对一题的成本。

对外说「准确率提升了」的门槛：点估计 ≥10 个百分点，并且配对检验显著。达不到就只报数字，不说提升。

延迟目标（不改模型的前提下量）：补全首次出代码中位数 ≤800 毫秒、p90 ≤1.5 秒；上下文采集 p95 ≤80 毫秒（硬上限 120 毫秒）；修复预览中位数 ≤5 秒、p90 ≤12 秒。插件常驻内存 ≤50 MiB，不引入本地向量模型或 GPU。

## 还没做的

- `bench/report.lua` 的结果结构里少一个 `got` 字段，现在是在 `bench/run.lua` 里绕过去的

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
