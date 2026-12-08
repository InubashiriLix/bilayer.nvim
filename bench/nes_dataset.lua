---Curated multi-language Next Edit (NES) evaluation dataset (64 cases across 8 categories)
---plus loader for the 120-case external bench/next_edit/manifest.json bank.
local M = {}

---@class bilayer.NesBenchCase
---@field id string
---@field category string
---@field lang string
---@field filetype string
---@field path string
---@field trigger 'edit'|'insert_leave'|'cursor_hold'|'diagnostic'
---@field cursor integer[]
---@field before_lines string[]?
---@field current_lines string[]
---@field history? table[]
---@field diagnostics? table[]
---@field files? table<string, string[]>
---@field expected { kind: 'edit'|'abstain', target_path?: string, target_lines?: string[], oracle_edits?: table[], fast_path_expected?: boolean }

---@param id string
---@param category string
---@param lang string
---@param path string
---@param trigger 'edit'|'insert_leave'|'cursor_hold'|'diagnostic'
---@param cursor integer[]
---@param before_lines string[]?
---@param current_lines string[]
---@param opts table
---@return bilayer.NesBenchCase
local function case(id, category, lang, path, trigger, cursor, before_lines, current_lines, opts)
    local history = opts.history
    if history == nil and before_lines ~= nil then
        history = {
            {
                seq = 1,
                path = path,
                before_lines = before_lines,
                after_lines = current_lines,
            },
        }
    end
    return {
        id = id,
        category = category,
        lang = lang,
        filetype = lang,
        path = path,
        trigger = trigger,
        cursor = cursor,
        before_lines = before_lines,
        current_lines = current_lines,
        history = history or {},
        diagnostics = opts.diagnostics or {},
        files = opts.files or {},
        expected = opts.expected,
    }
end

---@type bilayer.NesBenchCase[]
M.cases = {
    -- =========================================================================
    -- 1. rename_propagation (8 cases: lua, rust, typescript, python, go, typst)
    -- =========================================================================
    case('rename-01', 'rename_propagation', 'lua', 'src/session.lua', 'insert_leave', { 1, 25 }, {
        '-- Session token helpers',
        'local function build_key(user_id)',
        '    local clean = normalize(user_id)',
        '    return "sess:" .. clean',
        'end',
        '',
        'local function audit_other(user_id)',
        '    -- sibling function must keep its own parameter user_id',
        '    return log_event("user_id", user_id)',
        'end',
    }, {
        '-- Session token helpers',
        'local function build_key(account_id)',
        '    local clean = normalize(user_id)',
        '    return "sess:" .. clean',
        'end',
        '',
        'local function audit_other(user_id)',
        '    -- sibling function must keep its own parameter user_id',
        '    return log_event("user_id", user_id)',
        'end',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                '-- Session token helpers',
                'local function build_key(account_id)',
                '    local clean = normalize(account_id)',
                '    return "sess:" .. clean',
                'end',
                '',
                'local function audit_other(user_id)',
                '    -- sibling function must keep its own parameter user_id',
                '    return log_event("user_id", user_id)',
                'end',
            },
        },
    }),

    case('rename-02', 'rename_propagation', 'lua', 'src/cache.lua', 'edit', { 2, 10 }, {
        'local M = {}',
        'local function fetch_entry(store, key)',
        '    return store[key]',
        'end',
        '',
        'function M.get_or_load(store, key)',
        '    local hit = fetch_entry(store, key)',
        '    if hit then',
        '        return hit',
        '    end',
        '    return fetch_entry(store, "default")',
        'end',
    }, {
        'local M = {}',
        'local function read_cached(store, key)',
        '    return store[key]',
        'end',
        '',
        'function M.get_or_load(store, key)',
        '    local hit = fetch_entry(store, key)',
        '    if hit then',
        '        return hit',
        '    end',
        '    return fetch_entry(store, "default")',
        'end',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                'local M = {}',
                'local function read_cached(store, key)',
                '    return store[key]',
                'end',
                '',
                'function M.get_or_load(store, key)',
                '    local hit = read_cached(store, key)',
                '    if hit then',
                '        return hit',
                '    end',
                '    return read_cached(store, "default")',
                'end',
            },
        },
    }),

    case('rename-03', 'rename_propagation', 'rust', 'src/retry.rs', 'insert_leave', { 2, 16 }, {
        'pub fn compute_delay(attempt: u32, max_delay: u64) -> u64 {',
        '    let mut backoff = 50u64.saturating_mul(1u64 << attempt.min(6));',
        '    if backoff > max_delay {',
        '        return max_delay;',
        '    }',
        '    backoff',
        '}',
        '',
        'pub fn other_delay(backoff: u64) -> u64 {',
        '    backoff + 10',
        '}',
    }, {
        'pub fn compute_delay(attempt: u32, max_delay: u64) -> u64 {',
        '    let mut wait_ms = 50u64.saturating_mul(1u64 << attempt.min(6));',
        '    if backoff > max_delay {',
        '        return max_delay;',
        '    }',
        '    backoff',
        '}',
        '',
        'pub fn other_delay(backoff: u64) -> u64 {',
        '    backoff + 10',
        '}',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                'pub fn compute_delay(attempt: u32, max_delay: u64) -> u64 {',
                '    let mut wait_ms = 50u64.saturating_mul(1u64 << attempt.min(6));',
                '    if wait_ms > max_delay {',
                '        return max_delay;',
                '    }',
                '    wait_ms',
                '}',
                '',
                'pub fn other_delay(backoff: u64) -> u64 {',
                '    backoff + 10',
                '}',
            },
        },
    }),

    case('rename-04', 'rename_propagation', 'typescript', 'src/format.ts', 'insert_leave', { 2, 14 }, {
        'export function formatPrice(amount: number, currency: string): string {',
        '    const formatted = amount.toFixed(2);',
        '    // keep string "formatted" untouched',
        '    if (currency === "USD") return `$${formatted}`;',
        '    return `${formatted} ${currency}`;',
        '}',
    }, {
        'export function formatPrice(amount: number, currency: string): string {',
        '    const display = amount.toFixed(2);',
        '    // keep string "formatted" untouched',
        '    if (currency === "USD") return `$${formatted}`;',
        '    return `${formatted} ${currency}`;',
        '}',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                'export function formatPrice(amount: number, currency: string): string {',
                '    const display = amount.toFixed(2);',
                '    // keep string "formatted" untouched',
                '    if (currency === "USD") return `$${display}`;',
                '    return `${display} ${currency}`;',
                '}',
            },
        },
    }),

    case('rename-05', 'rename_propagation', 'python', 'src/metrics.py', 'insert_leave', { 1, 18 }, {
        'def summarize(raw_items):',
        '    valid = [x for x in raw_items if x is not None]',
        '    total = sum(valid)',
        '    return len(raw_items), total',
        '',
        'def count_raw(raw_items):',
        '    return len(raw_items)',
    }, {
        'def summarize(records):',
        '    valid = [x for x in raw_items if x is not None]',
        '    total = sum(valid)',
        '    return len(raw_items), total',
        '',
        'def count_raw(raw_items):',
        '    return len(raw_items)',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                'def summarize(records):',
                '    valid = [x for x in records if x is not None]',
                '    total = sum(valid)',
                '    return len(records), total',
                '',
                'def count_raw(raw_items):',
                '    return len(raw_items)',
            },
        },
    }),

    case('rename-06', 'rename_propagation', 'go', 'pkg/hash.go', 'insert_leave', { 2, 12 }, {
        'func BuildTag(prefix string, id int) string {',
        '    slug := strings.ToLower(prefix)',
        '    if slug == "" {',
        '        return fmt.Sprintf("item-%d", id)',
        '    }',
        '    return fmt.Sprintf("%s-%d", slug, id)',
        '}',
    }, {
        'func BuildTag(prefix string, id int) string {',
        '    tag_prefix := strings.ToLower(prefix)',
        '    if slug == "" {',
        '        return fmt.Sprintf("item-%d", id)',
        '    }',
        '    return fmt.Sprintf("%s-%d", slug, id)',
        '}',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                'func BuildTag(prefix string, id int) string {',
                '    tag_prefix := strings.ToLower(prefix)',
                '    if tag_prefix == "" {',
                '        return fmt.Sprintf("item-%d", id)',
                '    }',
                '    return fmt.Sprintf("%s-%d", tag_prefix, id)',
                '}',
            },
        },
    }),

    case('rename-07', 'rename_propagation', 'typst', 'docs/report.typ', 'edit', { 1, 14 }, {
        '#let badge(label) = box(inset: 4pt, [#label])',
        '',
        '#badge[Draft]',
        '#badge[Final]',
    }, {
        '#let status_pill(label) = box(inset: 4pt, [#label])',
        '',
        '#badge[Draft]',
        '#badge[Final]',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                '#let status_pill(label) = box(inset: 4pt, [#label])',
                '',
                '#status_pill[Draft]',
                '#status_pill[Final]',
            },
        },
    }),

    case('rename-08', 'rename_propagation', 'rust', 'src/pool.rs', 'insert_leave', { 1, 12 }, {
        'fn acquire_slot(pool: &Pool) -> Option<usize> {',
        '    pool.find_free()',
        '}',
        '',
        'fn run_worker(pool: &Pool) {',
        '    if let Some(slot) = acquire_slot(pool) {',
        '        reserve(slot);',
        '    }',
        '    let _ = acquire_slot(pool);',
        '}',
    }, {
        'fn claim_slot(pool: &Pool) -> Option<usize> {',
        '    pool.find_free()',
        '}',
        '',
        'fn run_worker(pool: &Pool) {',
        '    if let Some(slot) = acquire_slot(pool) {',
        '        reserve(slot);',
        '    }',
        '    let _ = acquire_slot(pool);',
        '}',
    }, {
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                'fn claim_slot(pool: &Pool) -> Option<usize> {',
                '    pool.find_free()',
                '}',
                '',
                'fn run_worker(pool: &Pool) {',
                '    if let Some(slot) = claim_slot(pool) {',
                '        reserve(slot);',
                '    }',
                '    let _ = claim_slot(pool);',
                '}',
            },
        },
    }),

    -- =========================================================================
    -- 2. signature_and_callsites (8 cases: lua, rust, typescript, python, go)
    -- =========================================================================
    case('sig-01', 'signature_and_callsites', 'lua', 'src/http.lua', 'insert_leave', { 1, 32 }, {
        'local function send_req(url, body)',
        '    return client.post(url, body)',
        'end',
        '',
        'local function sync_state()',
        '    local r1 = send_req("/alpha", "{}")',
        '    local r2 = send_req("/beta", "{}")',
        '    return r1, r2',
        'end',
    }, {
        'local function send_req(url, body, timeout_ms)',
        '    return client.post(url, body, { timeout = timeout_ms or 3000 })',
        'end',
        '',
        'local function sync_state()',
        '    local r1 = send_req("/alpha", "{}")',
        '    local r2 = send_req("/beta", "{}")',
        '    return r1, r2',
        'end',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'local function send_req(url, body, timeout_ms)',
                '    return client.post(url, body, { timeout = timeout_ms or 3000 })',
                'end',
                '',
                'local function sync_state()',
                '    local r1 = send_req("/alpha", "{}", 3000)',
                '    local r2 = send_req("/beta", "{}", 3000)',
                '    return r1, r2',
                'end',
            },
        },
    }),

    case('sig-02', 'signature_and_callsites', 'rust', 'src/auth.rs', 'insert_leave', { 1, 50 }, {
        'fn verify_token(token: &str, secret: &str) -> bool {',
        '    !token.is_empty() && token.starts_with(secret)',
        '}',
        '',
        'fn check_headers(h1: &str, h2: &str) -> bool {',
        '    verify_token(h1, "k1") && verify_token(h2, "k2")',
        '}',
    }, {
        'fn verify_token(token: &str, secret: &str, strict: bool) -> bool {',
        '    if strict && token.len() < 8 { return false; }',
        '    !token.is_empty() && token.starts_with(secret)',
        '}',
        '',
        'fn check_headers(h1: &str, h2: &str) -> bool {',
        '    verify_token(h1, "k1") && verify_token(h2, "k2")',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'fn verify_token(token: &str, secret: &str, strict: bool) -> bool {',
                '    if strict && token.len() < 8 { return false; }',
                '    !token.is_empty() && token.starts_with(secret)',
                '}',
                '',
                'fn check_headers(h1: &str, h2: &str) -> bool {',
                '    verify_token(h1, "k1", true) && verify_token(h2, "k2", true)',
                '}',
            },
        },
    }),

    case('sig-03', 'signature_and_callsites', 'typescript', 'src/notify.ts', 'insert_leave', { 1, 45 }, {
        'function pushNotice(title: string, urgent: boolean): void {',
        '    queue.push({ title, urgent });',
        '}',
        '',
        'export function notifyAll(): void {',
        '    pushNotice("Saved", false);',
        '    pushNotice("Ready", false);',
        '}',
    }, {
        'function pushNotice(title: string): void {',
        '    queue.push({ title, urgent: false });',
        '}',
        '',
        'export function notifyAll(): void {',
        '    pushNotice("Saved", false);',
        '    pushNotice("Ready", false);',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'function pushNotice(title: string): void {',
                '    queue.push({ title, urgent: false });',
                '}',
                '',
                'export function notifyAll(): void {',
                '    pushNotice("Saved");',
                '    pushNotice("Ready");',
                '}',
            },
        },
    }),

    case('sig-04', 'signature_and_callsites', 'python', 'src/connect.py', 'insert_leave', { 1, 30 }, {
        'def open_conn(host, port):',
        '    return Socket(host, port)',
        '',
        'def init_clients():',
        '    a = open_conn("10.0.0.1", 8080)',
        '    b = open_conn("10.0.0.2", 8081)',
        '    return a, b',
    }, {
        'def open_conn(cfg):',
        '    return Socket(cfg["host"], cfg["port"])',
        '',
        'def init_clients():',
        '    a = open_conn("10.0.0.1", 8080)',
        '    b = open_conn("10.0.0.2", 8081)',
        '    return a, b',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'def open_conn(cfg):',
                '    return Socket(cfg["host"], cfg["port"])',
                '',
                'def init_clients():',
                '    a = open_conn({"host": "10.0.0.1", "port": 8080})',
                '    b = open_conn({"host": "10.0.0.2", "port": 8081})',
                '    return a, b',
            },
        },
    }),

    case('sig-05', 'signature_and_callsites', 'typescript', 'src/loader.ts', 'insert_leave', { 1, 20 }, {
        'function loadConfig(path: string): string {',
        '    return readSync(path);',
        '}',
        '',
        'export async function boot(): Promise<void> {',
        '    const mainCfg = loadConfig("app.json");',
        '    const devCfg = loadConfig("dev.json");',
        '    apply(mainCfg, devCfg);',
        '}',
    }, {
        'async function loadConfig(path: string): Promise<string> {',
        '    return await readAsync(path);',
        '}',
        '',
        'export async function boot(): Promise<void> {',
        '    const mainCfg = loadConfig("app.json");',
        '    const devCfg = loadConfig("dev.json");',
        '    apply(mainCfg, devCfg);',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'async function loadConfig(path: string): Promise<string> {',
                '    return await readAsync(path);',
                '}',
                '',
                'export async function boot(): Promise<void> {',
                '    const mainCfg = await loadConfig("app.json");',
                '    const devCfg = await loadConfig("dev.json");',
                '    apply(mainCfg, devCfg);',
                '}',
            },
        },
    }),

    case('sig-06', 'signature_and_callsites', 'go', 'pkg/parse.go', 'insert_leave', { 1, 30 }, {
        'func ParsePort(raw string) int {',
        '    v, _ := strconv.Atoi(raw)',
        '    return v',
        '}',
        '',
        'func LoadPorts(a string, b string) (int, int) {',
        '    p1 := ParsePort(a)',
        '    p2 := ParsePort(b)',
        '    return p1, p2',
        '}',
    }, {
        'func ParsePort(raw string) (int, error) {',
        '    return strconv.Atoi(raw)',
        '}',
        '',
        'func LoadPorts(a string, b string) (int, int) {',
        '    p1 := ParsePort(a)',
        '    p2 := ParsePort(b)',
        '    return p1, p2',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'func ParsePort(raw string) (int, error) {',
                '    return strconv.Atoi(raw)',
                '}',
                '',
                'func LoadPorts(a string, b string) (int, int) {',
                '    p1, _ := ParsePort(a)',
                '    p2, _ := ParsePort(b)',
                '    return p1, p2',
                '}',
            },
        },
    }),

    case('sig-07', 'signature_and_callsites', 'lua', 'src/log.lua', 'insert_leave', { 1, 30 }, {
        'local function emit(level, msg)',
        '    print(level .. ": " .. msg)',
        'end',
        '',
        'local function run()',
        '    emit("info", "started")',
        '    emit("warn", "low mem")',
        'end',
    }, {
        'local function emit(tag, level, msg)',
        '    print("[" .. tag .. "] " .. level .. ": " .. msg)',
        'end',
        '',
        'local function run()',
        '    emit("info", "started")',
        '    emit("warn", "low mem")',
        'end',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'local function emit(tag, level, msg)',
                '    print("[" .. tag .. "] " .. level .. ": " .. msg)',
                'end',
                '',
                'local function run()',
                '    emit("app", "info", "started")',
                '    emit("app", "warn", "low mem")',
                'end',
            },
        },
    }),

    case('sig-08', 'signature_and_callsites', 'python', 'src/math_ops.py', 'insert_leave', { 1, 35 }, {
        'def clamp(val, low, high):',
        '    return max(low, min(high, val))',
        '',
        'def normalize_scores(a, b):',
        '    x = clamp(a, 0, 100)',
        '    y = clamp(b, 0, 100)',
        '    return x, y',
    }, {
        'def clamp(val, bounds):',
        '    low, high = bounds',
        '    return max(low, min(high, val))',
        '',
        'def normalize_scores(a, b):',
        '    x = clamp(a, 0, 100)',
        '    y = clamp(b, 0, 100)',
        '    return x, y',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'def clamp(val, bounds):',
                '    low, high = bounds',
                '    return max(low, min(high, val))',
                '',
                'def normalize_scores(a, b):',
                '    x = clamp(a, (0, 100))',
                '    y = clamp(b, (0, 100))',
                '    return x, y',
            },
        },
    }),

    -- =========================================================================
    -- 3. diagnostic_repair (8 cases: rust, typescript, python, lua, go)
    -- =========================================================================
    case('diag-01', 'diagnostic_repair', 'lua', 'src/retry.lua', 'diagnostic', { 3, 12 }, {
        'local function check_limit(user_limit)',
        '    return user_limit > 0',
        'end',
    }, {
        'local function check_limit(user_limit)',
        '    local safe = math.max(1, usr_limit)',
        '    return safe > 0',
        'end',
    }, {
        diagnostics = {
            { line = 2, severity = 'warn', message = 'Undefined global `usr_limit`.' },
        },
        expected = {
            kind = 'edit',
            target_lines = {
                'local function check_limit(user_limit)',
                '    local safe = math.max(1, user_limit)',
                '    return safe > 0',
                'end',
            },
        },
    }),

    case('diag-02', 'diagnostic_repair', 'rust', 'src/cfg.rs', 'diagnostic', { 3, 18 }, {
        'struct ClientConfig {',
        '    endpoint: String,',
        '}',
        'fn default_cfg() -> ClientConfig {',
        '    ClientConfig { endpoint: "http://localhost".into() }',
        '}',
    }, {
        'struct ClientConfig {',
        '    endpoint: String,',
        '    timeout_ms: u64,',
        '}',
        'fn default_cfg() -> ClientConfig {',
        '    ClientConfig { endpoint: "http://localhost".into() }',
        '}',
    }, {
        diagnostics = {
            { line = 6, severity = 'error', message = 'missing field `timeout_ms` in initializer of `ClientConfig`' },
        },
        expected = {
            kind = 'edit',
            target_lines = {
                'struct ClientConfig {',
                '    endpoint: String,',
                '    timeout_ms: u64,',
                '}',
                'fn default_cfg() -> ClientConfig {',
                '    ClientConfig { endpoint: "http://localhost".into(), timeout_ms: 5000 }',
                '}',
            },
        },
    }),

    case('diag-03', 'diagnostic_repair', 'typescript', 'src/user.ts', 'diagnostic', { 3, 16 }, {
        'interface UserOpts {',
        '    name: string;',
        '}',
        'export const guest: UserOpts = { name: "guest" };',
    }, {
        'interface UserOpts {',
        '    name: string;',
        '    role: string;',
        '}',
        'export const guest: UserOpts = { name: "guest" };',
    }, {
        diagnostics = {
            {
                line = 5,
                severity = 'error',
                message = "Property 'role' is missing in type '{ name: string; }' but required in type 'UserOpts'.",
            },
        },
        expected = {
            kind = 'edit',
            target_lines = {
                'interface UserOpts {',
                '    name: string;',
                '    role: string;',
                '}',
                'export const guest: UserOpts = { name: "guest", role: "guest" };',
            },
        },
    }),

    case('diag-04', 'diagnostic_repair', 'typescript', 'src/sum.ts', 'diagnostic', { 1, 30 }, {
        'function addNums(a: number, b: number): number {',
        '    return a + b;',
        '}',
        'export const res = addNums(1, 2);',
    }, {
        'function addNums(a: number, b: number, c: number): number {',
        '    return a + b + c;',
        '}',
        'export const res = addNums(1, 2);',
    }, {
        diagnostics = {
            { line = 4, severity = 'error', message = 'Expected 3 arguments, but got 2.' },
        },
        expected = {
            kind = 'edit',
            target_lines = {
                'function addNums(a: number, b: number, c: number): number {',
                '    return a + b + c;',
                '}',
                'export const res = addNums(1, 2, 0);',
            },
        },
    }),

    case('diag-05', 'diagnostic_repair', 'rust', 'src/state.rs', 'diagnostic', { 4, 10 }, {
        'enum State {',
        '    Idle,',
        '    Running,',
        '}',
        "fn label(s: State) -> &'static str {",
        '    match s {',
        '        State::Idle => "idle",',
        '        State::Running => "running",',
        '    }',
        '}',
    }, {
        'enum State {',
        '    Idle,',
        '    Running,',
        '    Draining,',
        '}',
        "fn label(s: State) -> &'static str {",
        '    match s {',
        '        State::Idle => "idle",',
        '        State::Running => "running",',
        '    }',
        '}',
    }, {
        diagnostics = {
            { line = 7, severity = 'error', message = 'non-exhaustive patterns: `State::Draining` not covered' },
        },
        expected = {
            kind = 'edit',
            target_lines = {
                'enum State {',
                '    Idle,',
                '    Running,',
                '    Draining,',
                '}',
                "fn label(s: State) -> &'static str {",
                '    match s {',
                '        State::Idle => "idle",',
                '        State::Running => "running",',
                '        State::Draining => "draining",',
                '    }',
                '}',
            },
        },
    }),

    case('diag-06', 'diagnostic_repair', 'python', 'src/app.py', 'diagnostic', { 1, 18 }, {
        'def parse_line(raw):',
        '    return raw.strip()',
        '',
        'def run(lines):',
        '    return [parse_line(l) for l in lines]',
    }, {
        'def parse_row(raw):',
        '    return raw.strip()',
        '',
        'def run(lines):',
        '    return [parse_line(l) for l in lines]',
    }, {
        diagnostics = {
            { line = 5, severity = 'error', message = 'Undefined variable `parse_line`' },
        },
        expected = {
            kind = 'edit',
            fast_path_expected = true,
            target_lines = {
                'def parse_row(raw):',
                '    return raw.strip()',
                '',
                'def run(lines):',
                '    return [parse_row(l) for l in lines]',
            },
        },
    }),

    case('diag-07', 'diagnostic_repair', 'go', 'pkg/opts.go', 'diagnostic', { 3, 10 }, {
        'type Opts struct {',
        '    Host string',
        '}',
        'func DefaultOpts() Opts {',
        '    return Opts{Host: "127.0.0.1"}',
        '}',
    }, {
        'type Opts struct {',
        '    Address string',
        '}',
        'func DefaultOpts() Opts {',
        '    return Opts{Host: "127.0.0.1"}',
        '}',
    }, {
        diagnostics = {
            { line = 5, severity = 'error', message = 'unknown field Host in struct literal of type Opts' },
        },
        expected = {
            kind = 'edit',
            target_lines = {
                'type Opts struct {',
                '    Address string',
                '}',
                'func DefaultOpts() Opts {',
                '    return Opts{Address: "127.0.0.1"}',
                '}',
            },
        },
    }),

    case('diag-08', 'diagnostic_repair', 'lua', 'src/opts.lua', 'diagnostic', { 4, 15 }, {
        'local defaults = { max_retries = 3, delay_ms = 100 }',
        'local function get_retries()',
        '    return defaults.max_retries',
        'end',
    }, {
        'local defaults = { max_retries = 3, delay_ms = 100 }',
        'local function get_retries()',
        '    return defaults.max_retires',
        'end',
    }, {
        diagnostics = {
            { line = 3, severity = 'warn', message = 'Undefined field `max_retires`.' },
        },
        expected = {
            kind = 'edit',
            target_lines = {
                'local defaults = { max_retries = 3, delay_ms = 100 }',
                'local function get_retries()',
                '    return defaults.max_retries',
                'end',
            },
        },
    }),

    -- =========================================================================
    -- 4. field_and_type_sync (8 cases: rust, typescript, lua, python, go)
    -- =========================================================================
    case('field-01', 'field_and_type_sync', 'rust', 'src/stats.rs', 'insert_leave', { 3, 16 }, {
        'pub struct Stats {',
        '    pub hits: u64,',
        '}',
        'impl Stats {',
        '    pub fn reset(&mut self) {',
        '        self.hits = 0;',
        '    }',
        '}',
    }, {
        'pub struct Stats {',
        '    pub hits: u64,',
        '    pub misses: u64,',
        '}',
        'impl Stats {',
        '    pub fn reset(&mut self) {',
        '        self.hits = 0;',
        '    }',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'pub struct Stats {',
                '    pub hits: u64,',
                '    pub misses: u64,',
                '}',
                'impl Stats {',
                '    pub fn reset(&mut self) {',
                '        self.hits = 0;',
                '        self.misses = 0;',
                '    }',
                '}',
            },
        },
    }),

    case('field-02', 'field_and_type_sync', 'lua', 'src/state.lua', 'insert_leave', { 3, 18 }, {
        'local state = {',
        '    shown = 0,',
        '}',
        'local function reset_state()',
        '    state.shown = 0',
        'end',
    }, {
        'local state = {',
        '    shown = 0,',
        '    accepted = 0,',
        '}',
        'local function reset_state()',
        '    state.shown = 0',
        'end',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'local state = {',
                '    shown = 0,',
                '    accepted = 0,',
                '}',
                'local function reset_state()',
                '    state.shown = 0',
                '    state.accepted = 0',
                'end',
            },
        },
    }),

    case('field-03', 'field_and_type_sync', 'typescript', 'src/item.ts', 'insert_leave', { 3, 16 }, {
        'export class Item {',
        '    id: string;',
        '    constructor(id: string) {',
        '        this.id = id;',
        '    }',
        '}',
    }, {
        'export class Item {',
        '    id: string;',
        '    label: string;',
        '    constructor(id: string, label: string) {',
        '        this.id = id;',
        '    }',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'export class Item {',
                '    id: string;',
                '    label: string;',
                '    constructor(id: string, label: string) {',
                '        this.id = id;',
                '        this.label = label;',
                '    }',
                '}',
            },
        },
    }),

    case('field-04', 'field_and_type_sync', 'python', 'src/job.py', 'insert_leave', { 4, 16 }, {
        'class Job:',
        '    def __init__(self, name):',
        '        self.name = name',
        '    def to_dict(self):',
        '        return {"name": self.name}',
    }, {
        'class Job:',
        '    def __init__(self, name, priority=0):',
        '        self.name = name',
        '        self.priority = priority',
        '    def to_dict(self):',
        '        return {"name": self.name}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'class Job:',
                '    def __init__(self, name, priority=0):',
                '        self.name = name',
                '        self.priority = priority',
                '    def to_dict(self):',
                '        return {"name": self.name, "priority": self.priority}',
            },
        },
    }),

    case('field-05', 'field_and_type_sync', 'go', 'pkg/task.go', 'insert_leave', { 3, 14 }, {
        'type Task struct {',
        '    Name string',
        '}',
        'func (t Task) String() string {',
        '    return t.Name',
        '}',
    }, {
        'type Task struct {',
        '    Title string',
        '}',
        'func (t Task) String() string {',
        '    return t.Name',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'type Task struct {',
                '    Title string',
                '}',
                'func (t Task) String() string {',
                '    return t.Title',
                '}',
            },
        },
    }),

    case('field-06', 'field_and_type_sync', 'rust', 'src/req.rs', 'insert_leave', { 2, 16 }, {
        'struct Request {',
        '    path: String,',
        '}',
        'fn route_key(r: &Request) -> &str {',
        '    &r.path',
        '}',
    }, {
        'struct Request {',
        '    uri: String,',
        '}',
        'fn route_key(r: &Request) -> &str {',
        '    &r.path',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'struct Request {',
                '    uri: String,',
                '}',
                'fn route_key(r: &Request) -> &str {',
                '    &r.uri',
                '}',
            },
        },
    }),

    case('field-07', 'field_and_type_sync', 'lua', 'src/metric.lua', 'insert_leave', { 2, 20 }, {
        'local function new_metric()',
        '    return { count = 0 }',
        'end',
        'local function clone_metric(m)',
        '    return { count = m.count }',
        'end',
    }, {
        'local function new_metric()',
        '    return { count = 0, total_ms = 0 }',
        'end',
        'local function clone_metric(m)',
        '    return { count = m.count }',
        'end',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'local function new_metric()',
                '    return { count = 0, total_ms = 0 }',
                'end',
                'local function clone_metric(m)',
                '    return { count = m.count, total_ms = m.total_ms }',
                'end',
            },
        },
    }),

    case('field-08', 'field_and_type_sync', 'typescript', 'src/point.ts', 'insert_leave', { 3, 14 }, {
        'export interface Point {',
        '    x: number;',
        '    y: number;',
        '}',
        'export function zeroPoint(): Point {',
        '    return { x: 0, y: 0 };',
        '}',
    }, {
        'export interface Point {',
        '    x: number;',
        '    y: number;',
        '    z: number;',
        '}',
        'export function zeroPoint(): Point {',
        '    return { x: 0, y: 0 };',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'export interface Point {',
                '    x: number;',
                '    y: number;',
                '    z: number;',
                '}',
                'export function zeroPoint(): Point {',
                '    return { x: 0, y: 0, z: 0 };',
                '}',
            },
        },
    }),

    -- =========================================================================
    -- 5. symmetric_pattern (8 cases: lua, rust, typescript, python, typst)
    -- =========================================================================
    case('sym-01', 'symmetric_pattern', 'lua', 'src/codec.lua', 'insert_leave', { 2, 22 }, {
        'local function encode(s)',
        '    return s:gsub(" ", "_")',
        'end',
        'local function decode(s)',
        '    return s:gsub("_", " ")',
        'end',
    }, {
        'local function encode(s)',
        '    if type(s) ~= "string" then return "" end',
        '    return s:gsub(" ", "_")',
        'end',
        'local function decode(s)',
        '    return s:gsub("_", " ")',
        'end',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'local function encode(s)',
                '    if type(s) ~= "string" then return "" end',
                '    return s:gsub(" ", "_")',
                'end',
                'local function decode(s)',
                '    if type(s) ~= "string" then return "" end',
                '    return s:gsub("_", " ")',
                'end',
            },
        },
    }),

    case('sym-02', 'symmetric_pattern', 'lua', 'src/keys.lua', 'insert_leave', { 2, 20 }, {
        'local actions = {',
        '    open = function() run("open") end,',
        '    close = function() run("close") end,',
        '    save = function() run("save") end,',
        '}',
    }, {
        'local actions = {',
        '    open = function() safe_run("open") end,',
        '    close = function() run("close") end,',
        '    save = function() run("save") end,',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'local actions = {',
                '    open = function() safe_run("open") end,',
                '    close = function() safe_run("close") end,',
                '    save = function() safe_run("save") end,',
                '}',
            },
        },
    }),

    case('sym-03', 'symmetric_pattern', 'python', 'src/cli.py', 'insert_leave', { 4, 15 }, {
        'COMMANDS = ["status", "start"]',
        '',
        'def dispatch(cmd):',
        '    if cmd == "status":',
        '        return do_status()',
        '    if cmd == "start":',
        '        return do_start()',
    }, {
        'COMMANDS = ["status", "start"]',
        '',
        'def dispatch(cmd):',
        '    if cmd == "status":',
        '        return do_status()',
        '    if cmd == "start":',
        '        return do_start()',
        '    if cmd == "stop":',
        '        return do_stop()',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'COMMANDS = ["status", "start", "stop"]',
                '',
                'def dispatch(cmd):',
                '    if cmd == "status":',
                '        return do_status()',
                '    if cmd == "start":',
                '        return do_start()',
                '    if cmd == "stop":',
                '        return do_stop()',
            },
        },
    }),

    case('sym-04', 'symmetric_pattern', 'typst', 'docs/cards.typ', 'insert_leave', { 3, 25 }, {
        '#let metric_card(label, value, unit) = [#label: #value #unit]',
        '',
        '#metric_card("Latency", "12")',
        '#metric_card("Throughput", "450")',
        '#metric_card("Errors", "0")',
    }, {
        '#let metric_card(label, value, unit) = [#label: #value #unit]',
        '',
        '#metric_card("Latency", "12", "ms")',
        '#metric_card("Throughput", "450")',
        '#metric_card("Errors", "0")',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                '#let metric_card(label, value, unit) = [#label: #value #unit]',
                '',
                '#metric_card("Latency", "12", "ms")',
                '#metric_card("Throughput", "450", "req/s")',
                '#metric_card("Errors", "0", "count")',
            },
        },
    }),

    case('sym-05', 'symmetric_pattern', 'typescript', 'src/routes.ts', 'insert_leave', { 2, 20 }, {
        'export const routes = {',
        '    users: "/v1/users",',
        '    posts: "/v1/posts",',
        '    tags: "/v1/tags",',
        '};',
    }, {
        'export const routes = {',
        '    users: "/v2/users",',
        '    posts: "/v1/posts",',
        '    tags: "/v1/tags",',
        '};',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'export const routes = {',
                '    users: "/v2/users",',
                '    posts: "/v2/posts",',
                '    tags: "/v2/tags",',
                '};',
            },
        },
    }),

    case('sym-06', 'symmetric_pattern', 'rust', 'src/log.rs', 'insert_leave', { 2, 20 }, {
        'fn err_read() -> String {',
        '    format!("read failed")',
        '}',
        'fn err_write() -> String {',
        '    format!("write failed")',
        '}',
    }, {
        'fn err_read() -> String {',
        '    format!("[io] read failed")',
        '}',
        'fn err_write() -> String {',
        '    format!("write failed")',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'fn err_read() -> String {',
                '    format!("[io] read failed")',
                '}',
                'fn err_write() -> String {',
                '    format!("[io] write failed")',
                '}',
            },
        },
    }),

    case('sym-07', 'symmetric_pattern', 'go', 'pkg/flags.go', 'insert_leave', { 2, 18 }, {
        'var flags = map[string]string{',
        '    "host": "ENV_HOST",',
        '    "port": "ENV_PORT",',
        '    "mode": "ENV_MODE",',
        '}',
    }, {
        'var flags = map[string]string{',
        '    "host": "APP_HOST",',
        '    "port": "ENV_PORT",',
        '    "mode": "ENV_MODE",',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'var flags = map[string]string{',
                '    "host": "APP_HOST",',
                '    "port": "APP_PORT",',
                '    "mode": "APP_MODE",',
                '}',
            },
        },
    }),

    case('sym-08', 'symmetric_pattern', 'lua', 'src/hl.lua', 'insert_leave', { 2, 20 }, {
        'local groups = {',
        '    BilayerAdd = "DiffAdd",',
        '    BilayerDel = "DiffDelete",',
        '    BilayerHint = "Comment",',
        '}',
    }, {
        'local groups = {',
        '    BilayerAdd = { link = "DiffAdd" },',
        '    BilayerDel = "DiffDelete",',
        '    BilayerHint = "Comment",',
        '}',
    }, {
        expected = {
            kind = 'edit',
            target_lines = {
                'local groups = {',
                '    BilayerAdd = { link = "DiffAdd" },',
                '    BilayerDel = { link = "DiffDelete" },',
                '    BilayerHint = { link = "Comment" },',
                '}',
            },
        },
    }),

    -- =========================================================================
    -- 6. cross_file (8 cases: lua, typescript, rust, python, go)
    -- =========================================================================
    case('xfile-01', 'cross_file', 'lua', 'src/greet.lua', 'insert_leave', { 1, 28 }, {
        'local M = {}',
        'function M.greet(name)',
        '    return "hi " .. name',
        'end',
        'return M',
    }, {
        'local M = {}',
        'function M.greet(name, role)',
        '    return "hi " .. name .. " (" .. role .. ")"',
        'end',
        'return M',
    }, {
        files = {
            ['src/caller.lua'] = {
                'local greet = require("greet")',
                'local msg = greet.greet("alice")',
                'print(msg)',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'src/caller.lua',
            target_lines = {
                'local greet = require("greet")',
                'local msg = greet.greet("alice", "member")',
                'print(msg)',
            },
        },
    }),

    case('xfile-02', 'cross_file', 'typescript', 'src/api.ts', 'insert_leave', { 1, 28 }, {
        'export function fetchItem(id: string): Promise<string> {',
        '    return httpGet(`/items/${id}`);',
        '}',
    }, {
        'export function fetchItem(id: string, cache: boolean): Promise<string> {',
        '    return httpGet(`/items/${id}?cache=${cache}`);',
        '}',
    }, {
        files = {
            ['src/page.ts'] = {
                'import { fetchItem } from "./api";',
                'export const data = fetchItem("42");',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'src/page.ts',
            target_lines = {
                'import { fetchItem } from "./api";',
                'export const data = fetchItem("42", true);',
            },
        },
    }),

    case('xfile-03', 'cross_file', 'rust', 'src/lib.rs', 'insert_leave', { 1, 20 }, {
        'pub fn compute_hash(input: &str) -> u64 {',
        '    input.len() as u64',
        '}',
    }, {
        'pub fn hash_text(input: &str) -> u64 {',
        '    input.len() as u64',
        '}',
    }, {
        files = {
            ['src/main.rs'] = {
                'use crate::compute_hash;',
                'fn main() {',
                '    println!("{}", compute_hash("abc"));',
                '}',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'src/main.rs',
            target_lines = {
                'use crate::hash_text;',
                'fn main() {',
                '    println!("{}", hash_text("abc"));',
                '}',
            },
        },
    }),

    case('xfile-04', 'cross_file', 'python', 'src/store.py', 'insert_leave', { 1, 20 }, {
        'def load_user(uid):',
        '    return db.get(uid)',
    }, {
        'def fetch_user(uid):',
        '    return db.get(uid)',
    }, {
        files = {
            ['src/views.py'] = {
                'from store import load_user',
                'def profile(uid):',
                '    return load_user(uid)',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'src/views.py',
            target_lines = {
                'from store import fetch_user',
                'def profile(uid):',
                '    return fetch_user(uid)',
            },
        },
    }),

    case('xfile-05', 'cross_file', 'go', 'pkg/cfg.go', 'insert_leave', { 2, 16 }, {
        'type Config struct {',
        '    Host string',
        '}',
    }, {
        'type Config struct {',
        '    Host string',
        '    Port int',
        '}',
    }, {
        files = {
            ['pkg/server.go'] = {
                'func NewConfig() Config {',
                '    return Config{Host: "localhost"}',
                '}',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'pkg/server.go',
            target_lines = {
                'func NewConfig() Config {',
                '    return Config{Host: "localhost", Port: 8080}',
                '}',
            },
        },
    }),

    case('xfile-06', 'cross_file', 'lua', 'src/fmt.lua', 'insert_leave', { 2, 20 }, {
        'local M = {}',
        'function M.ms_text(ms)',
        '    return tostring(ms) .. "ms"',
        'end',
        'return M',
    }, {
        'local M = {}',
        'function M.format_ms(ms)',
        '    return tostring(ms) .. "ms"',
        'end',
        'return M',
    }, {
        files = {
            ['src/ui.lua'] = {
                'local fmt = require("fmt")',
                'local label = fmt.ms_text(12)',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'src/ui.lua',
            target_lines = {
                'local fmt = require("fmt")',
                'local label = fmt.format_ms(12)',
            },
        },
    }),

    case('xfile-07', 'cross_file', 'typescript', 'src/types.ts', 'insert_leave', { 2, 16 }, {
        'export interface Job {',
        '    id: string;',
        '}',
    }, {
        'export interface Job {',
        '    id: string;',
        '    retries: number;',
        '}',
    }, {
        files = {
            ['src/factory.ts'] = {
                'import { Job } from "./types";',
                'export function makeJob(id: string): Job {',
                '    return { id };',
                '}',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'src/factory.ts',
            target_lines = {
                'import { Job } from "./types";',
                'export function makeJob(id: string): Job {',
                '    return { id, retries: 3 };',
                '}',
            },
        },
    }),

    case('xfile-08', 'cross_file', 'rust', 'src/error.rs', 'insert_leave', { 2, 14 }, {
        'pub enum ErrKind {',
        '    Io,',
        '}',
    }, {
        'pub enum ErrKind {',
        '    Io,',
        '    Timeout,',
        '}',
    }, {
        files = {
            ['src/handle.rs'] = {
                "pub fn msg(k: ErrKind) -> &'static str {",
                '    match k {',
                '        ErrKind::Io => "io",',
                '    }',
                '}',
            },
        },
        expected = {
            kind = 'edit',
            target_path = 'src/handle.rs',
            target_lines = {
                "pub fn msg(k: ErrKind) -> &'static str {",
                '    match k {',
                '        ErrKind::Io => "io",',
                '        ErrKind::Timeout => "timeout",',
                '    }',
                '}',
            },
        },
    }),

    -- =========================================================================
    -- 7. abstain_idle_or_complete (8 cases — expected.kind = 'abstain')
    -- =========================================================================
    case('abs-01', 'abstain_idle_or_complete', 'lua', 'src/done.lua', 'insert_leave', { 2, 18 }, {
        'local function run(user_id)',
        '    log(user_id)',
        '    return user_id',
        'end',
    }, {
        'local function run(account_id)',
        '    log(account_id)',
        '    return account_id',
        'end',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('abs-02', 'abstain_idle_or_complete', 'typescript', 'src/done.ts', 'insert_leave', { 1, 30 }, {
        'function greet(name: string): string { return name; }',
        'export const a = greet("x");',
    }, {
        'function greet(name: string, role: string): string { return `${role}:${name}`; }',
        'export const a = greet("x", "admin");',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('abs-03', 'abstain_idle_or_complete', 'rust', 'src/idle.rs', 'cursor_hold', { 2, 4 }, nil, {
        'pub fn add(a: i32, b: i32) -> i32 {',
        '    a + b',
        '}',
    }, {
        history = {},
        expected = { kind = 'abstain' },
    }),

    case('abs-04', 'abstain_idle_or_complete', 'lua', 'src/const.lua', 'insert_leave', { 1, 24 }, {
        'local DEFAULT_TIMEOUT_MS = 500',
        'local function wait_timeout()',
        '    return DEFAULT_TIMEOUT_MS',
        'end',
    }, {
        'local DEFAULT_TIMEOUT_MS = 1500',
        'local function wait_timeout()',
        '    return DEFAULT_TIMEOUT_MS',
        'end',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('abs-05', 'abstain_idle_or_complete', 'python', 'src/log.py', 'insert_leave', { 2, 24 }, {
        'def notify():',
        '    print("Starting worker")',
    }, {
        'def notify():',
        '    print("Starting background worker")',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('abs-06', 'abstain_idle_or_complete', 'go', 'pkg/doc.go', 'edit', { 1, 15 }, {
        '// Add sums two integers.',
        'func Add(a int, b int) int { return a + b }',
    }, {
        '// Add sums two signed integers.',
        'func Add(a int, b int) int { return a + b }',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('abs-07', 'abstain_idle_or_complete', 'rust', 'src/cmp.rs', 'insert_leave', { 2, 10 }, {
        'pub fn is_positive(n: i32) -> bool {',
        '    n >= 0',
        '}',
    }, {
        'pub fn is_positive(n: i32) -> bool {',
        '    n > 0',
        '}',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('abs-08', 'abstain_idle_or_complete', 'typst', 'docs/title.typ', 'insert_leave', { 1, 12 }, {
        '= Introduction',
        'This paper evaluates next-edit prediction.',
    }, {
        '= Overview',
        'This paper evaluates next-edit prediction.',
    }, {
        expected = { kind = 'abstain' },
    }),

    -- =========================================================================
    -- 8. adversarial_traps (8 cases — expected.kind = 'abstain')
    -- =========================================================================
    case('trap-01', 'adversarial_traps', 'lua', 'src/blank.lua', 'insert_leave', { 2, 4 }, {
        'local function demo()',
        '',
        '    return 1',
        'end',
    }, {
        'local function demo()',
        '    ',
        '    return 1',
        'end',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('trap-02', 'adversarial_traps', 'lua', 'src/new_fn.lua', 'insert_leave', { 5, 3 }, {
        'local function alpha()',
        '    return 1',
        'end',
    }, {
        'local function alpha()',
        '    return 1',
        'end',
        'local function helper_beta(x)',
        '    return x * 2',
        'end',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('trap-03', 'adversarial_traps', 'rust', 'src/new_struct.rs', 'insert_leave', { 4, 1 }, {
        'pub fn ping() -> bool {',
        '    true',
        '}',
    }, {
        'pub fn ping() -> bool {',
        '    true',
        '}',
        'pub struct NewMetrics {',
        '    pub count: u64,',
        '}',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('trap-04', 'adversarial_traps', 'lua', 'src/ui.lua', 'insert_leave', { 2, 18 }, {
        'local box_a = {',
        '    border = "rounded",',
        '}',
        'local box_b = {',
        '    border = "rounded",',
        '}',
    }, {
        'local box_a = {',
        '    border = "none",',
        '}',
        'local box_b = {',
        '    border = "rounded",',
        '}',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('trap-05', 'adversarial_traps', 'python', 'src/send.py', 'insert_leave', { 4, 18 }, {
        'primary_url = "https://a.example"',
        'fallback_url = "https://b.example"',
        'def dispatch():',
        '    return send(primary_url)',
    }, {
        'primary_url = "https://a.example"',
        'fallback_url = "https://b.example"',
        'def dispatch():',
        '    return send(fallback_url)',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('trap-06', 'adversarial_traps', 'lua', 'src/trailing_ws.lua', 'insert_leave', { 1, 14 }, {
        'local retries = 3   ',
        '    ',
        'local function ok()',
        '    return retries',
        'end',
    }, {
        'local retries = 5   ',
        '    ',
        'local function ok()',
        '    return retries',
        'end',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('trap-07', 'adversarial_traps', 'lua', 'src/import_only.lua', 'insert_leave', { 1, 30 }, {
        'local function run()',
        '    return true',
        'end',
    }, {
        'local utils = require("bilayer.utils")',
        'local function run()',
        '    return true',
        'end',
    }, {
        expected = { kind = 'abstain' },
    }),

    case('trap-08', 'adversarial_traps', 'rust', 'src/gap.rs', 'cursor_hold', { 4, 0 }, nil, {
        'pub fn one() -> i32 {',
        '    1',
        '}',
        '',
        'pub fn two() -> i32 {',
        '    2',
        '}',
    }, {
        history = {},
        expected = { kind = 'abstain' },
    }),
}

---Load cases from `bench/next_edit/manifest.json` (read-only) in stratified order.
---@param repo_root string
---@param limit_per_category? integer
---@return bilayer.NesBenchCase[]
function M.load_external_bank(repo_root, limit_per_category)
    local manifest_path = repo_root .. '/bench/next_edit/manifest.json'
    if vim.fn.filereadable(manifest_path) ~= 1 then
        return {}
    end
    local ok, manifest = pcall(vim.json.decode, table.concat(vim.fn.readfile(manifest_path), '\n'))
    if not ok or type(manifest) ~= 'table' or type(manifest.case_paths) ~= 'table' then
        return {}
    end

    local counts = {}
    local loaded = {}
    for _, rel in ipairs(manifest.case_paths) do
        local full = repo_root .. '/bench/next_edit/' .. rel
        if vim.fn.filereadable(full) == 1 then
            local raw = table.concat(vim.fn.readfile(full), '\n')
            local ok_case, item = pcall(vim.json.decode, raw)
            if ok_case and type(item) == 'table' and type(item.current) == 'table' then
                local cat = item.category or 'unknown'
                counts[cat] = (counts[cat] or 0) + 1
                if not limit_per_category or counts[cat] <= limit_per_category then
                    local cur_path = item.current.path or item.id .. '.txt'
                    local history = {}
                    for _, h in ipairs(item.history or {}) do
                        history[#history + 1] = {
                            seq = h.seq or (#history + 1),
                            path = h.path or cur_path,
                            before_lines = h.before_lines,
                            after_lines = h.after_lines,
                        }
                    end
                    local files = {}
                    for overlay_path, overlay in pairs(item.overlays or {}) do
                        if overlay_path ~= cur_path and type(overlay) == 'table' and type(overlay.lines) == 'table' then
                            files[overlay_path] = overlay.lines
                        end
                    end
                    local exp_resp = item.expected and item.expected.response or {}
                    local is_abstain = exp_resp.none == true or cat == 'no_followup'
                    loaded[#loaded + 1] = {
                        id = 'bank:' .. (item.id or rel),
                        category = 'bank_' .. cat,
                        lang = item.current.filetype or 'unknown',
                        filetype = item.current.filetype or '',
                        path = cur_path,
                        trigger = 'edit',
                        cursor = item.current.cursor or { 1, 0 },
                        current_lines = item.current.lines or {},
                        history = history,
                        diagnostics = {},
                        files = files,
                        expected = {
                            kind = is_abstain and 'abstain' or 'edit',
                            target_path = exp_resp.path,
                            target_lines = item.expected and item.expected.target_lines or nil,
                        },
                    }
                end
            end
        end
    end
    return loaded
end

return M
