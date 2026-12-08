# bilayer.nvim — 开发与评测交接手册

> 生成时间：2026-12-08  
> 适用范围：下一会话无缝接手 `bilayer.nvim` 的 Next Edit (NES) 引擎升级、大规模多维评测与 PR 交付。

---

## 1. 仓库与环境基线

- **插件仓库**：`/home/inubashiri/proj/neovim-plugin/bilayer.nvim`（GitHub：`InubashiriLix/bilayer.nvim`）
- **当前分支**：`feat/rust-core`（基于 `origin/main` `9e5daa3`，工作区改动**尚未提交**）
- **用户本机 Neovim 配置**：`/home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua`（LazyVim + `blink.cmp` `super-tab` + Avante/Sidekick 占 `<leader>a*` + Kitty 占 `<A-*>`）
- **已编译 Rust Core 二进制**：`core/target/release/bilayer-core`（5.3 MB，LTO stripped，`cargo test --offline` 5/5 通过）
- **工具路径**：
  - `stylua`：`/home/inubashiri/.local/share/nvim/mason/bin/stylua`
  - Rust：`rustc 1.99.1` / `cargo 1.99.1`
  - API Key：环境变量 `$DEEPSEEK_API_KEY` 已就绪（DeepSeek 官方 `deepseek-chat`）
- **GitHub CLI 注意**：本机 `gh` 默认登录 `seer-0721`；给 `bilayer.nvim` 推分支/提 PR 时先切 `InubashiriLix`，完成后切回 `seer-0721`。
- **绝对不要 `git add` 的历史遗留未跟踪文件**：`bench/build_next_edit.py`、`bench/next_edit/`、`bench/next_edit.lua`、`docs/`，以及 `tests/next_edit_*`（除了我们维护的 `tests/next_edit_ux_spec.lua`、`tests/rust_core_spec.lua`、`bench/nes_benchmark.lua`、`bench/nes_dataset.lua`、`bench/nes_suite/`）。

---

## 2. 当前已完成且验证通过的工作（`feat/rust-core` 工作区）

### 2.1 Rust Core 引擎
- `core/`（`Cargo.toml`, `src/{main,protocol,diff,index,http,cli}.rs`）：tokio stdio NDJSON-RPC、reqwest HTTP/2 + rustls SSE 流式请求、ripgrep `ignore` 工作区检索、`similar` UTF-8 行内 diff、异步 CLI runner。
- `lua/bilayer/core_client.lua` + `tests/rust_core_spec.lua`（3/3 通过）。
- 实测 RPC 延迟：`diff/inline` P50 ≈ **0.07 ms**，`workspace/search` ≈ **6.6 ms**。

### 2.2 零 `Alt` · 零 `<leader>` 纯 `Ctrl` 键位与 Insert 焦点切换
已同步插件代码（`config.lua`, `virtualtext.lua`, `next_edit/config.lua`, `next_edit/init.lua`, `lualine.lua`）与用户本地 [bilayer.lua](file:///home/inubashiri/.config/nvim/lua/plugins/ai/bilayer.lua)：
- **Insert (`i`)**：`<C-y>` 统一接受（FIM 优先，FIM 隐藏时转 Next Edit）、`<C-u>` 接受一词、`<C-t>` 统一取消（FIM > Next Edit）、`<C-;>` 切换 `<C-n>/<C-p>` 焦点（`blink` ⇄ `FIM`，`InsertLeave` 自动复位，Lualine 显示 `⇄FIM`）、`<C-.>` 手动预测 Next Edit、`<C-'>` 诊断修复 `duet.repair`。
- **Normal (`n`)**：`<C-y>` 跳转/应用 hunk、`<C-t>` 跳过 hunk、`<C-n>`/`<C-p>` 仅多 hunk 队列（>1）时切 hunk、`<C-g>` 一键 `apply_all`、`<C-.>` 手动预测、`<C-'>` 诊断修复。
- **禁区（绝不触碰）**：`<A-*>`（Kitty）、`<C-h/j/k/l>` `<C-s>` `<C-/>`（LazyVim）、`<C-b/f/e/k/Space>`（`blink.cmp`）、`<leader>a*`（Avante/Sidekick）。

### 2.3 NES 预览净化、触发收敛与 Fast-Path 加固
- `lua/bilayer/duet/preview.lua`：Next Edit 模式下彻底禁止 `render_cursor_on_unchanged_line()`（修复未改动行被复制到行尾的 bug），跳过多行 hunk 内 `buffer_line == proposed_line` 的相同行。
- `lua/bilayer/next_edit/protocol.lua`：新增 `M.sanitize_prediction()`（修复行尾空白/空行缩进漂移，拦截空行替换空行与纯空白改动）和 `M.has_meaningful_history()`。
- `lua/bilayer/next_edit/init.lua` + `config.lua`：新增 `triggers.on_insert_edit`（用户配置设为 `false`，打字交给 FIM，聚焦 `InsertLeave` 60ms / `after_fim_accept` / Normal `TextChanged` / 诊断）和 `smart_abstain.require_signal_on_idle = true`；空行 `<CR><Esc>` 与无历史无报错的 `CursorHold` 自动静默。
- `lua/bilayer/next_edit/request.lua`：收紧 `proactive_v1` 提示词并附加光标上下 20 行带行号 `focus_excerpt`（保持 default 和 `grounded_v1` 原样不破坏 hash 测试）。
- `lua/bilayer/next_edit/fast_path.lua`：0ms 局部确定性重命名传播，已加固为**仅声明位点 + 封闭函数作用域 + 跳过字符串/注释（保留 TS `${...}`）+ 校验新标识符非已有变量 + 自动补 1 行上下文防子串冲突**。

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

---

## 3. 验收门禁命令（唯一回归标准）

```bash
# 1. Lua 格式检查
/home/inubashiri/.local/share/nvim/mason/bin/stylua --check \
  lua/bilayer/config.lua lua/bilayer/virtualtext.lua lua/bilayer/lualine.lua \
  lua/bilayer/duet/init.lua lua/bilayer/duet/preview.lua \
  lua/bilayer/next_edit/config.lua lua/bilayer/next_edit/init.lua \
  lua/bilayer/next_edit/protocol.lua lua/bilayer/next_edit/request.lua \
  lua/bilayer/next_edit/fast_path.lua lua/bilayer/core_client.lua \
  bench/nes_dataset.lua bench/nes_benchmark.lua tests/next_edit_ux_spec.lua

# 2. 9 个自包含单元测试集（全部必须 rc=0）
export XDG_STATE_HOME=/tmp/bilayer-nvim-state
for spec in \
  tests/next_edit_ux_spec.lua tests/duet_preview_spec.lua \
  tests/next_edit_protocol_spec.lua tests/rust_core_spec.lua \
  tests/lualine_stats_spec.lua tests/fallback_preview_spec.lua \
  tests/blink_avoidance_spec.lua tests/virtualtext_spec.lua \
  tests/lsp_resilience_spec.lua; do
  nvim --headless -u NONE --cmd "set rtp+=." -l "$spec" || exit 1
done

# 3. Rust Core 测试
(cd core && cargo test --offline)

# 4. 184 条离线基准（0 API 消耗）
nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa

# 5. 真机 A/B 基准（需要网络和 $DEEPSEEK_API_KEY）
BENCH_LIVE=1 BENCH_ARM=proactive_v1 BENCH_BANK_CASES=24 BENCH_CONCURRENCY=8 \
  nvim --headless -u NONE -c "lua dofile('bench/nes_benchmark.lua')" -c qa
```

---

## 4. 中断现场（重要！下个会话先看这里）

本轮正在推进 **NES-Bench v2（360+120=480 条大规模多维数据集）+ 5 项引擎突破 + 反无效修改护盾（Anti-Invalid-Modification Shield）**，因服务重启中断，当前磁盘状态如下：

1. **引擎升级尚未落盘**：`protocol.lua`、`request.lua`、`fast_path.lua`、`next_edit/init.lua` 仍处于上一阶段**完全绿色通过**的状态，尚未合入以下 v2 升级。
2. **`bench/nes_suite/` 有 3 个被中断的半成品文件**（**不要直接 load，需要修复或重写**）：
   - `bench/nes_suite/cat_01_rename.lua`：语法完整，但第 262 行自检断言报错 `hunk mismatch for cat01-02: expected 2 got 3`（改 1 处数字即可通过）。
   - `bench/nes_suite/cat_05_diagnostics.lua`：写到第 400 行被中断（`<eof>` 未闭合）。
   - `bench/nes_suite/cat_09_guard_flow.lua`：写到第 593 行被中断（`<eof>` 未闭合）。
   - 其余 `cat_02..04`、`cat_06..08`、`cat_10..12` 与 `init.lua` 尚未创建。

---

## 5. 下个会话推荐执行顺序（省 Token、高产出）

### 阶段 0（强烈建议先做）：把当前全绿的 `feat/rust-core` 打成干净 Commit
先把已经全部验证通过的改动（Rust Core + 纯 Ctrl 键位 + 预览净化 + Fast-Path v1 + 88 条 A/B 基线）单独提交为一个干净的检查点（注意**先移出或勿暂存** `bench/nes_suite/` 半成品和历史未跟踪文件）。

### 阶段 1：直接落地 5 项引擎突破 + 反“AI 无效修改”护盾（性价比最高！）
根据 88 条真机失败样本的逐条拆解，最影响真实体验的 5 项改动都集中在 4 个文件里，改动小、收益极大：

1. **`lua/bilayer/next_edit/protocol.lua`**：
   - **可选 `line` 行号消歧提示**：`replace`/`delete`/`insert` 允许可选正整数 `line`，在 `unique_match` 遇到大文件重复行（如 15 个 `return nil`）时，用 `line ± 6` 范围内唯一命中消歧。
   - **跨文件自动抢救路由**：`target_rel == nil` 且当前文件 `missing_match` 时，若恰好在唯一一个 `snapshot.evidence` 伴随文件中精确唯一命中，自动路由为 `cross_file = true`（直接救活 `xfile-05`、`xfile-07`）。
   - **反 AI 无效修改 6 层护盾（`M.sanitize_prediction(prediction, snapshot)`）**：
     - Shield A：自动剥离模型从 `focus_excerpt` 泄漏的 `^%d+| ` 行号前缀；
     - Shield B：已有空行/行尾空白漂移修复 + `trivial_edit` 拦截；
     - Shield C：拦截 `// ... existing code ...` / `-- ...` 等懒惰占位符截断（`placeholder_corruption`）；
     - Shield D：拦截重复 `import`/`use`/`require`/`#include` 或相邻重复行插入（`duplicate_insertion`）；
     - Shield E：**Tree-sitter 语法回归 + 括号平衡守卫**（`M.validate_syntax`）：用 `vim.treesitter.get_string_parser` 对比改动前后 `ERROR`/`MISSING` 行数（无 parser 时降级为忽略字符串/注释的 `()[]{}` 平衡度检查），严禁 AI 推破坏语法的修改（`syntax_regression` / `unbalanced_delimiters`）；
     - Shield F：**无信号顺手瞎改守卫**（`M.is_grounded_in_signal`）：文件 >15 行且存在 `history` 或 `diagnostics` 时，若修改 hunk 离最近编辑/诊断/光标 >12 行且共享 0 个有效标识符，拦截为 `ungrounded_edit`。
   - **诊断感知细粒度防回滚（`M.reverts_recent_history` v2）**：
     - `full` 历史先做 `vim.diff` 只记录真正改动过的 hunk（修复 `bank:api_migration-b01`、`bank:rename-002` 误杀）；
     - 若 `prediction.first_row` 挂着活跃 LSP `error`/`warn` 且操作是 `replace`，放行拼写/报错修复（修复 `diag-08` `max_retires -> max_retries` 误杀）。
2. **`lua/bilayer/next_edit/request.lua`**（仅改 `proactive_v1`，**勿动** default 和 `grounded_v1`）：
   - 提示词加入可选 `"line"` 用法、明确跨文件更新伴随文件而**绝不回滚 `current_file`** 的示例与禁令；
   - 大文件启用 `context_window` 时自动生成 `prompt.distant_occurrences`（扫描窗口外与最近编辑标识符匹配的远端引用切片 ±3 行，解决 300~1000 行大文件远距离失明）；
   - `focus_excerpt` 补充窗口外诊断行 ±5 行带行号视图。
3. **`lua/bilayer/next_edit/fast_path.lua`**：
   - 扩展 `classify_declaration_site` 支持 **Kotlin**（`val`/`var`/`fun`/`override`/`private`）和 **C/C++**（`auto`/`int`/`void`/`std::...` 等类型声明）。
4. **`lua/bilayer/next_edit/init.lua`**：
   - 所有 `protocol.sanitize_prediction(pred, snapshot)` 调用传入 `snapshot`（含 `filetype`、`history_events`、`diagnostics`）。

### 阶段 2：补齐 `bench/nes_suite/`（8 语言 × 4 难度 Tier × 12 场景）+ 6 维雷达评分器
- 8 种核心语言：`lua`, `rust`, `typescript`, `python`, `go`, `kotlin` (含 Compose), `cpp`, `typst`。
- 4 个难度 Tier：`T1_micro` (15–45 行)、`T2_meso` (80–200 行高同名变量干扰)、`T3_macro` (320–650 行百行跨度)、`T4_multifile_chain` (多文件与多步编辑链)。
- 12 类场景：
  `cat_01_rename`、`cat_02_signature`、`cat_03_struct_schema`、`cat_04_enum_union`、`cat_05_diagnostics`、`cat_06_api_migration`、`cat_07_symmetric_ui`、`cat_08_test_sync`、`cat_09_guard_flow`、`cat_10_cross_file`、`cat_11_chain_multi`、`cat_12_invalid_traps`（含 40 条负向/对抗用例 + 30 条合成恶意 AI 输出 fuzz 用例）。
- **省 Token 建议**：每个 `cat_*.lua` 可用结构化模板/生成器函数构造 T2/T3 大文件背景与 15~30 条场景，避免手写上万行重复字面量；先修复现有 3 个文件，再分批补完剩余 9 个文件和 `bench/nes_suite/init.lua`。
- 升级 `bench/nes_benchmark.lua` 输出 **6 维雷达报表**（`P@Shown`、`Invalid Modification Leak` 分项、`Specificity`、`Location Hit@Line` / `Structural Multi-Oracle Match` / `Exact Match` / `Multi-Hunk F1`、`Chain Completion`、`Latency & Fast-Path`，按 Tier × Cardinality × Category × Language 交叉汇总），先跑全量离线（0 API 费用），再跑分层真机 A/B（如 `BENCH_SAMPLE_PER_CAT=10`）。

---

## 6. 已知坑清单（避雷）

1. **`tests/next_edit_protocol_spec.lua:215`**：未开启 `ui.hunk_queue` 时强制 `max_edits <= 3`；保持该分支不动。
2. **`tests/next_edit_grounded_prompt_spec.lua`**：锁死了 default 和 `grounded_v1` 的精确 prompt 字段与 SHA-256，所有新 prompt 实验只改 `proactive_v1`。
3. **`tests/duet_preview_spec.lua`**：纯 Duet 模式（`state.next_edit_snapshot == nil`）依赖 `render_cursor_on_unchanged_line()`，不要破坏该分支。
4. **沙盒限制**：`bilayer.nvim` 和 `~/.config/nvim` 都在当前默认 workspace 外；`stylua` 和离线 `nvim` 测试可沙盒内跑（需指定 `XDG_STATE_HOME` 到可写目录），`git` 写操作和真机 API 请求需要 `BypassSandbox: true`。
5. **代码风格**：遵守 `/home/inubashiri/proj/neovim-plugin/minuet-ai.nvim/AGENTS.md`（清晰内联控制流、公共 API 带类型注解、简洁的当前行为 docstring、英文平实 commit message）。
