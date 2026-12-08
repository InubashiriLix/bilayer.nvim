# bilayer.nvim — 开发与评测交接手册

> 生成时间：2026-12-08（阶段 1 落地后更新）
> 适用范围：下一会话无缝接手 `bilayer.nvim` 的 Next Edit (NES) 引擎升级、大规模多维评测与 PR 交付。

---

## 1. 仓库与环境基线

- **插件仓库**：`/home/inubashiri/proj/neovim-plugin/bilayer.nvim`（GitHub：`InubashiriLix/bilayer.nvim`）
- **当前分支**：`feat/rust-core`（基于 `origin/main` `9e5daa3`）
  - `d1b97fb`：阶段 0 检查点（Rust Core + 纯 Ctrl 键位 + 预览净化 + Fast-Path v1 + 88 条 A/B 基线）
  - 阶段 1（v2 引擎突破 + 6 层护盾 + 真实 spec runner）：**已提交、未推送**（`git log --oneline -2` 查看）
- **用户本机 Neovim 配置**：`/home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua`（LazyVim + `blink.cmp` `super-tab` + Avante/Sidekick 占 `<leader>a*` + Kitty 占 `<A-*>`）
- **已编译 Rust Core 二进制**：`core/target/release/bilayer-core`（5.3 MB，LTO stripped，`cargo test --offline` 5/5 通过）
- **工具路径**：
  - `stylua`：`/home/inubashiri/.local/share/nvim/mason/bin/stylua`
  - Rust：`rustc 1.99.1` / `cargo 1.99.1`；Neovim：`0.12.6`
  - API Key：环境变量 `$DEEPSEEK_API_KEY` 已就绪（DeepSeek 官方 `deepseek-chat`）
- **GitHub CLI 注意**：本机 `gh` 默认登录 `seer-0721`；给 `bilayer.nvim` 推分支/提 PR 时先切 `InubashiriLix`，完成后切回 `seer-0721`。
- **绝对不要 `git add` 的历史遗留未跟踪文件**：`bench/build_next_edit.py`、`bench/next_edit/`、`bench/next_edit.lua`、`docs/`，以及 `tests/next_edit_*`（除了我们维护的 `tests/next_edit_ux_spec.lua`、`tests/next_edit_protocol_spec.lua`、`tests/next_edit_guard_spec.lua`、`tests/rust_core_spec.lua`、`tests/spec_runner.lua`、`bench/nes_benchmark.lua`、`bench/nes_dataset.lua`、`bench/nes_suite/`）。

---

## 2. 当前已完成且验证通过的工作

### 2.1 Rust Core 引擎
- `core/`（`Cargo.toml`, `src/{main,protocol,diff,index,http,cli}.rs`）：tokio stdio NDJSON-RPC、reqwest HTTP/2 + rustls SSE 流式请求、ripgrep `ignore` 工作区检索、`similar` UTF-8 行内 diff、异步 CLI runner。
- `lua/bilayer/core_client.lua` + `tests/rust_core_spec.lua`（3/3 通过）。
- 实测 RPC 延迟：`diff/inline` P50 ≈ **0.07 ms**，`workspace/search` ≈ **6.6 ms**。

### 2.2 零 `Alt` · 零 `<leader>` 纯 `Ctrl` 键位与 Insert 焦点切换
已同步插件代码（`config.lua`, `virtualtext.lua`, `next_edit/config.lua`, `next_edit/init.lua`, `lualine.lua`）与用户本地 [bilayer.lua](file:///home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua)：
- **Insert (`i`)**：`<C-y>` 统一接受（FIM 优先，FIM 隐藏时转 Next Edit）、`<C-u>` 接受一词、`<C-t>` 统一取消（FIM > Next Edit）、`<C-;>` 切换 `<C-n>/<C-p>` 焦点（`blink` ⇄ `FIM`，`InsertLeave` 自动复位，Lualine 显示 `⇄FIM`）、`<C-.>` 手动预测 Next Edit、`<C-'>` 诊断修复 `interweave.repair`。
- **Normal (`n`)**：`<C-y>` 跳转/应用 hunk、`<C-t>` 跳过 hunk、`<C-n>`/`<C-p>` 仅多 hunk 队列（>1）时切 hunk、`<C-g>` 一键 `apply_all`、`<C-.>` 手动预测、`<C-'>` 诊断修复。
- **禁区（绝不触碰）**：`<A-*>`（Kitty）、`<C-h/j/k/l>` `<C-s>` `<C-/>`（LazyVim）、`<C-b/f/e/k/Space>`（`blink.cmp`）、`<leader>a*`（Avante/Sidekick）。

### 2.3 NES 预览净化、触发收敛与 Fast-Path 加固
- `lua/bilayer/interweave/preview.lua`：Next Edit 模式下彻底禁止 `render_cursor_on_unchanged_line()`（修复未改动行被复制到行尾的 bug），跳过多行 hunk 内 `buffer_line == proposed_line` 的相同行。
- `lua/bilayer/next_edit/protocol.lua`：`M.sanitize_prediction()` 与 `M.has_meaningful_history()`。
- `lua/bilayer/next_edit/init.lua` + `config.lua`：`triggers.on_insert_edit`（用户配置设为 `false`，打字交给 FIM，聚焦 `InsertLeave` 60ms / `after_fim_accept` / Normal `TextChanged` / 诊断）和 `smart_abstain.require_signal_on_idle = true`；空行 `<CR><Esc>` 与无历史无报错的 `CursorHold` 自动静默。
- `lua/bilayer/next_edit/request.lua`：收紧 `proactive_v1` 提示词并附加光标上下 20 行带行号 `focus_excerpt`（default 和 `grounded_v1` 保持原样，勿动）。
- `lua/bilayer/next_edit/fast_path.lua`：0ms 局部确定性重命名传播（仅声明位点 + 封闭函数作用域 + 跳过字符串/注释（保留 TS `${...}`）+ 校验新标识符非已有变量 + 自动补 1 行上下文防子串冲突）。

### 2.4 Lualine 动态 HUD 与在线指标
- `lua/bilayer/lualine.lua`：等宽动画预设（`knight` / `equalizer` / `shimmer` 等）、`NE scan` / `NE think` / `FIX` / `FIX ready` / `⇄FIM` 状态显示、动态 `state_color()`。
- `lua/bilayer/next_edit/init.lua`：`M.metrics()`（`accept_rate`, `survival_rate`, `stale_rate`, `avg_latency_ms`, `fast_path_hits`）与 `:Bilayer status` 面板。

### 2.5 已落地的 88 条真机 A/B 评测基线（`deepseek-chat`）
- 数据集：`bench/nes_dataset.lua`（64 条 6 语言 × 8 场景）+ `bench/next_edit/manifest.json` 外部 120 条真实提交（合计 **184 条离线**，真机 A/B 抽 24 条外部库 = **88 条/组**）。
- 报告文件：
  - `bench/results/nes_eval_baseline_raw_20261207T152914Z.json`
  - `bench/results/nes_eval_proactive_v1_20261207T152939Z.json`

| 指标（88 条真机 A/B） | `baseline_raw`（改造前） | `proactive_v1`（改造后） | 变化 |
|---|---:|---:|---:|
| **展示时有效率（`P@Shown`）** | 56.6% (`43/76`) | **79.7%** (`51/64`) | **+23.1 pp** |
| **空行/空白/回滚垃圾展示** | 16 条 | **0 条** | **清零** |
| **正向 Exact Match（n=70）** | 52.9% (`37/70`) | **62.9%** (`44/70`) | **+10.0 pp** |
| **Mean Diff F1** | 0.612 | **0.695** | **+0.083** |
| **负向正确拒答（n=18）** | 50.0% (`9/18`) | **77.8%** (`14/18`) | **+27.8 pp** |
| **Fast-Path 0ms 命中** | 0 | **11** | **+11** |
| **延迟 P50** | 923 ms | **758 ms** | **-165 ms** |

### 2.6 阶段 1 已落地的 v2 升级（未提交，全绿）
1. **`protocol.lua`**
   - 可选 `line` 行号消歧：`replace` / `delete` / `insert` 接受正整数 `line`；`unique_match` 在重复命中时取**离提示行最近**且距离 ≤ 6 的唯一命中，否则仍返回 `ambiguous_match`。
   - 跨文件自动抢救：`target_rel == nil` 且当前文件 `missing_match` 时，若恰好在唯一一个 `snapshot.evidence` 文件里唯一命中，自动路由为 `cross_file = true`（多个文件命中 → `ambiguous_match`）。
   - 6 层反无效修改护盾（`M.sanitize_prediction(prediction, snapshot)`）：
     A. 剥离模型从 `focus_excerpt` 泄漏的 `^N| ` 行号前缀；
     B. 空行/行尾空白漂移修复 + `trivial_edit`；
     C. 懒惰占位符（`// ... existing code ...` / `-- ...` / `<...>`）→ `placeholder_corruption`；
     D. 重复 `import`/`use`/`require`/`#include` 与相邻重复行 → `duplicate_insertion`；
     E. Tree-sitter `ERROR`/`MISSING` 数对比，无 parser 时退化为忽略字符串/注释的括号平衡 → `syntax_regression` / `unbalanced_delimiters`；
     F. 离最近编辑/诊断/光标 >12 行且与信号上下文共享 0 个有效标识符 → `ungrounded_edit`。
     （E/F 对 `cross_file == true` 的预测跳过，避免拿当前文件的语法去校验别的文件。）
   - `reverts_recent_history` v2：`full` 历史先用 `vim.diff` 拆成真正改动过的 hunk，并额外记录**逐行** before/after 对；`prediction.first_row` 挂着活跃诊断且改动是单行小改（前后缀覆盖 ≥ `min(len)-4`）时放行拼写/报错修复。
2. **`request.lua`（仅 `proactive_v1`）**：提示词加入可选 `"line"` 用法、跨文件只改证据文件且绝不回滚 `current_file`、禁止占位符；`focus_excerpt` 合并光标 ±20 与诊断行 ±5（不连续处空行分隔）；大文件启用 `context_window` 时生成 `prompt.distant_occurrences`（最近编辑里、窗口外不可见、但文件别处存在的 ≤4 个标识符，各 ≤3 段 ±3 行带行号切片）。
3. **`fast_path.lua`**：`classify_declaration_site` 支持 Kotlin（`val`/`var`/`fun`/`override`/`private`/`suspend`...）与 C/C++（`auto`/`int`/`void`/`std::...`/`static`/`constexpr`...）声明前缀；`return`/`if`/`new` 等语句关键字不会被误判为声明位点。
4. **`init.lua`**：9 处 `protocol.sanitize_prediction(...)` 调用全部传入 `snapshot`（跨文件场景传 `live_snap`）。
5. **`tests/spec_runner.lua`**：真正执行 spec 内断言的 runner（见 §3）。
6. **`tests/next_edit_guard_spec.lua`**：11 条用例覆盖上述全部新行为。

### 2.7 阶段 1 后的真机复测（`deepseek-chat`，n=88，2026-12-08）
报告：`bench/results/nes_eval_proactive_v1_20261208T042420Z.json`（终稿）。

| 指标（88 条真机） | §2.5 旧 `proactive_v1` | 阶段 1 后 |
|---|---:|---:|
| **展示时有效率（`P@Shown`）** | 79.7% (`51/64`) | **89.7%** (`52/58`) |
| **正向 Exact Match（n=70）** | 62.9% (`44/70`) | **62.9%** (`44/70`) |
| **Mean Diff F1** | 0.695 | **0.708** |
| **负向正确拒答（n=18）** | 77.8% (`14/18`) | **100%** (`18/18`) |
| **垃圾/回滚展示** | 0 条 | **0 条** |
| **Fast-Path 0ms 命中** | 11 | 11 |
| **延迟 P50** | 758 ms | **724 ms** |

逐条变化（对比 20261207 报告）：
- **新救活**：`xfile-05` / `xfile-07`（跨文件抢救）、`xfile-06`（逐行回滚记录）、`xfile-03`（容忍 edit 内嵌 `path`）、`bank:pattern_migration-002`。
- **新增弃答**（原本展示但确实是错建议）：`bank:borrowing`、`bank:error_propagation-b01`、`bank:test_sync-001`、`bank:no_followup-001/002`、`trap-03/04`。
- **仍非精确**：`xfile-01`（已能展示，内容差一处）、`sig-01`（模型自己回 `{"edits":[]}`，安全弃答）。
- **结论**：精度、拒答、F1、延迟全面提升，Exact 与旧基线持平。

#### 2.7.1 已修的 JSON 容错（消掉全部 `invalid_schema`）
真机 dump（`BENCH_DUMP_RAW=<dir>`）显示 4 条失败只有两种形状，均已在 `M.parse` 容忍，且不放松安全性：
- `{"edits":[]}` / `{"targets":[]}` → 视为 `{none:true}`（模型表示"没有待办的修改"），不再报 `invalid_schema`。
- `{"edits":[{"op":…,"old":…,"new":…,"path":"src/main.rs"}]}` → edit 内嵌 `path`；若所有 edit 的 `path` 一致，提升为顶层 `path` 再走正常的证据校验（不在 evidence 里仍是 `ungrounded_path`；与顶层 `path` 冲突或各 edit 不一致仍是 `invalid_schema`）。
- 另在 `proactive_v1` 提示词里补一句"`path` 要放在对象顶层，不要塞进单个 edit"。
- 终稿报告里 `invalid_schema` 计数为 **0**。

---

## 3. 验收门禁命令（唯一回归标准）

> **重要**：`nvim -l tests/foo_spec.lua` 只会**加载** spec、把 case 表返回，**不会执行断言**。
> 必须经由 `tests/spec_runner.lua` 运行，否则门禁永远是"绿"的假象。

```bash
cd /home/inubashiri/proj/neovim-plugin/bilayer.nvim
export XDG_STATE_HOME=/tmp/bilayer-nvim-state && mkdir -p "$XDG_STATE_HOME"
STYLUA=/home/inubashiri/.local/share/nvim/mason/bin/stylua

# 1. Lua 格式检查
$STYLUA --check \
  lua/bilayer/config.lua lua/bilayer/virtualtext.lua lua/bilayer/lualine.lua \
  lua/bilayer/interweave/init.lua lua/bilayer/interweave/preview.lua \
  lua/bilayer/next_edit/config.lua lua/bilayer/next_edit/init.lua \
  lua/bilayer/next_edit/protocol.lua lua/bilayer/next_edit/request.lua \
  lua/bilayer/next_edit/fast_path.lua lua/bilayer/core_client.lua \
  bench/nes_dataset.lua bench/nes_benchmark.lua \
  tests/next_edit_ux_spec.lua tests/next_edit_guard_spec.lua tests/spec_runner.lua

# 2. 10 个自包含单元测试集（真实执行断言，全部必须 rc=0）
for spec in \
  tests/next_edit_ux_spec.lua tests/interweave_preview_spec.lua \
  tests/next_edit_protocol_spec.lua tests/rust_core_spec.lua \
  tests/lualine_stats_spec.lua tests/fallback_preview_spec.lua \
  tests/blink_avoidance_spec.lua tests/virtualtext_spec.lua \
  tests/lsp_resilience_spec.lua tests/next_edit_guard_spec.lua; do
  nvim --headless -u NONE --cmd "set rtp+=." -l tests/spec_runner.lua -- "$spec" || exit 1
done

# 3. Rust Core 测试
(cd core && cargo test --offline)

# 4. 184 条离线基准（0 API 消耗）
nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa

# 5. 真机 A/B 基准（需要网络和 $DEEPSEEK_API_KEY）
#    本会话的 key 只有 systemd 用户环境里有，且 eval 出来必须再 export 才进得了 nvim：
eval "$(systemctl --user show-environment | grep '^DEEPSEEK_API_KEY=')" && export DEEPSEEK_API_KEY
BENCH_LIVE=1 BENCH_ARM=proactive_v1 BENCH_BANK_CASES=24 BENCH_CONCURRENCY=8 \
  nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa

# 5b. 想抓模型原始 JSON 排查解析失败时，加 BENCH_DUMP_RAW=<目录>
BENCH_LIVE=1 BENCH_ARM=proactive_v1 BENCH_BANK_CASES=24 BENCH_CONCURRENCY=8 \
  BENCH_DUMP_RAW=/tmp/bilayer-nes-raw \
  nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa
```

基线（阶段 1 之后实测）：10 个 spec 全绿（合计 140+ 用例），cargo 5/5，真机见 §2.7。

---

## 4. 中断现场（重要！下个会话先看这里）

1. **阶段 1 的 v2 升级已提交并通过全部门禁**（`git log --oneline -2` 查看），**尚未 push 或提 PR**。
2. **`bench/nes_suite/` 仍有 3 个半成品文件**（**不要直接 load**）：
   - `bench/nes_suite/cat_01_rename.lua`：语法完整，但第 262 行自检断言报错 `hunk mismatch for cat01-02: expected 2 got 3`（改 1 处数字即可通过）。
   - `bench/nes_suite/cat_05_diagnostics.lua`：写到第 400 行被中断（`<eof>` 未闭合）。
   - `bench/nes_suite/cat_09_guard_flow.lua`：写到第 593 行被中断（`<eof>` 未闭合）。
   - 其余 `cat_02..04`、`cat_06..08`、`cat_10..12` 与 `init.lua` 尚未创建。
3. **未做的验证**：阶段 1 的改动目前只过了离线门禁，**还没有跑真机 A/B（88 条）** 来量化 `line` 消歧 / 跨文件抢救 / 护盾的收益。

---

## 5. 下个会话推荐执行顺序

### 阶段 1.5（建议先做，成本最低）：真机复测 + 推送
1. 跑 §3 第 5 步真机 A/B，对比 §2.5 基线表，把 `P@Shown` / 正向 Exact Match / 负向拒答 / 延迟的新数字记回本文件。
2. 复测通过后 `git push origin feat/rust-core`，切 `gh auth switch --user InubashiriLix` 提 PR，完成后切回 `seer-0721`。

### 阶段 2：补齐 `bench/nes_suite/`（8 语言 × 4 难度 Tier × 12 场景）+ 6 维雷达评分器
- 8 种核心语言：`lua`, `rust`, `typescript`, `python`, `go`, `kotlin` (含 Compose), `cpp`, `typst`。
- 4 个难度 Tier：`T1_micro` (15–45 行)、`T2_meso` (80–200 行高同名变量干扰)、`T3_macro` (320–650 行百行跨度)、`T4_multifile_chain` (多文件与多步编辑链)。
- 12 类场景：
  `cat_01_rename`、`cat_02_signature`、`cat_03_struct_schema`、`cat_04_enum_union`、`cat_05_diagnostics`、`cat_06_api_migration`、`cat_07_symmetric_ui`、`cat_08_test_sync`、`cat_09_guard_flow`、`cat_10_cross_file`、`cat_11_chain_multi`、`cat_12_invalid_traps`（含 40 条负向/对抗用例 + 30 条合成恶意 AI 输出 fuzz 用例）。
- **省 Token 建议**：每个 `cat_*.lua` 用结构化模板/生成器函数构造 T2/T3 大文件背景与 15~30 条场景，避免手写上万行重复字面量；先修复现有 3 个文件，再分批补完剩余 9 个文件和 `bench/nes_suite/init.lua`。
- 升级 `bench/nes_benchmark.lua` 输出 **6 维雷达报表**（`P@Shown`、`Invalid Modification Leak` 分项、`Specificity`、`Location Hit@Line` / `Structural Multi-Oracle Match` / `Exact Match` / `Multi-Hunk F1`、`Chain Completion`、`Latency & Fast-Path`，按 Tier × Cardinality × Category × Language 交叉汇总），先跑全量离线（0 API 费用），再跑分层真机 A/B（如 `BENCH_SAMPLE_PER_CAT=10`）。

---

## 6. 已知坑清单（避雷）

1. **`tests/next_edit_protocol_spec.lua:215`**：未开启 `ui.hunk_queue` 时强制 `max_edits <= 3`；保持该分支不动。
2. **`tests/next_edit_grounded_prompt_spec.lua`**：锁死了 default 和 `grounded_v1` 的精确 prompt 字段与 SHA-256，所有新 prompt 实验只改 `proactive_v1`。注意该文件 `require 'identity'`，仓里没有这个模块，**跑不起来**——它是历史遗留文件，不在门禁里。
3. **`tests/interweave_preview_spec.lua`**：纯 Interweave 模式（`state.next_edit_snapshot == nil`）依赖 `render_cursor_on_unchanged_line()`，不要破坏该分支。
4. **headless 里改 `vim.o.lines` 不会重排窗口**：没有 UI 就没有 resize 事件，窗口高度保持旧值。写依赖窗口高度的测试要同时 `nvim_win_set_height(0, ...)`（见 `tests/fallback_preview_spec.lua` 的 float 降级用例）。
5. **`tests/next_edit_ux_spec.lua` 的 `with_workspace`**：配置要用 `next_edit = {...}` / `root_config = {...}` / `config = {...}`，**不是** `config.next_edit` 以外再包一层；早期 4 个用例写成 `config = {...}` 被静默忽略，导致键位断言假失败（已修）。
6. **沙盒限制**：`bilayer.nvim` 和 `~/.config/nvim` 都在当前默认 workspace 外；`stylua` 和离线 `nvim` 测试可沙盒内跑（需指定 `XDG_STATE_HOME` 到可写目录），`git` 写操作和真机 API 请求需要 `BypassSandbox: true`。
7. **代码风格**：遵守 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/AGENTS.md`（清晰内联控制流、公共 API 带类型注解、简洁的当前行为 docstring、英文平实 commit message）。
