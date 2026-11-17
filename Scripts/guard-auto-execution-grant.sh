#!/bin/bash
# TermFlow 自动执行凭证 —— **安全守卫**
#
# 目的：保证 `AutoExecutionGrant`（自动执行凭证）在**整个仓库**内始终保持
#       「不可构造、不可序列化、无人产出」的安全性质。
#
# 检查项：
#   G1 凭证保持为 **无 case 的空枚举**（uninhabited）
#   G2 凭证**未**声明 Codable / Decodable
#   G3 执行策略 `CommandExecutionPolicy` **未**声明 Codable / Decodable
#   G4 Phase A Adapter **不产出**自动执行授权（不出现 .autoExecuteAllowed( / AutoExecutionGrant( )
#   G5 **不存在**未经批准的构造工厂或其他授权入口（init / static let / static func / unsafeBitCast / case）
#   G6 编译期负向验证（调用 verify-auto-execution-grant-negative.sh）
#
# 用法：
#   Scripts/guard-auto-execution-grant.sh
#
# 退出码：
#   0 = 全部检查通过
#   1 = 至少一项检查失败（**安全失败**，禁止进入 Phase A）
#   2 = 环境缺失
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

FIXTURE_DIR="$ROOT/Scripts/guard-fixtures/auto-execution-grant"
GRANT="$FIXTURE_DIR/AutoExecutionGrant.swift"
POLICY="$FIXTURE_DIR/CommandExecutionPolicy.swift"
NEGATIVE="$ROOT/Scripts/verify-auto-execution-grant-negative.sh"
SRC="$ROOT/Sources/TermFlow"

FAILED=0
CHECKED=0

# 剥离注释，只保留真正的代码行 —— 文档注释里提及 Codable/Decodable
# 是**说明性文字**，不是协议声明；守卫必须只针对代码判定。
strip_comments() {
    sed -e 's://.*::' "$1" | grep -vE '^[[:space:]]*//' | grep -vE '^[[:space:]]*\*' | grep -vE '^[[:space:]]*/\*' || true
}

fail() {
    echo "[失败] $1"
    if [ -n "${2:-}" ]; then
        shift
        printf '         %s\n' "$@"
    fi
    FAILED=$((FAILED + 1))
}

pass() {
    echo "[通过] $1"
    CHECKED=$((CHECKED + 1))
}

echo "=== 自动执行凭证 · 安全守卫 ==="
echo

# ── 环境前置 ────────────────────────────────────────────────────────────────
if [ ! -f "$GRANT" ] || [ ! -f "$POLICY" ]; then
    echo "[环境缺失] 凭证定义文件缺失：$GRANT / $POLICY" >&2
    exit 2
fi

# ══ G1 凭证必须是无 case 的空枚举 ══════════════════════════════════════════
# 判定：**所有**声明了 AutoExecutionGrant 的文件，其声明体均不含任何 case。
# 取声明体的办法：截取 enum 声明之后、闭合花括号之前的全部内容。
grant_bodies_of() {
    awk '
        /^[[:space:]]*(public[[:space:]]+|internal[[:space:]]+|fileprivate[[:space:]]+)?enum[[:space:]]+AutoExecutionGrant/ { inEnum = 1 }
        inEnum {
            print
            depth += gsub(/\{/, "{")
            depth -= gsub(/\}/, "}")
            if (started && depth <= 0) exit
            if (index($0, "{")) started = 1
        }
    ' "$1"
}

# 收集全部凭证声明文件：fixture + 生产代码（Phase A 落地后为 Sources/.../AutoExecutionGrant.swift）
GRANT_FILES="$GRANT"
while IFS= read -r f; do
    [ -n "$f" ] && GRANT_FILES="$GRANT_FILES $f"
done < <(grep -rl --include='*.swift' -E '^[[:space:]]*(public[[:space:]]+|internal[[:space:]]+|fileprivate[[:space:]]+)?enum[[:space:]]+AutoExecutionGrant' \
             "$SRC" 2>/dev/null || true)

g1_failed=0
for gf in $GRANT_FILES; do
    grant_body="$(grant_bodies_of "$gf")"
    if ! printf '%s' "$grant_body" | grep -qE '^[[:space:]]*(public[[:space:]]+|internal[[:space:]]+|fileprivate[[:space:]]+)?enum[[:space:]]+AutoExecutionGrant'; then
        fail "G1 凭证必须声明为 enum" \
             "文件 $gf 中未找到 enum AutoExecutionGrant 声明" \
             "凭证必须是 uninhabited（无 case）枚举，不得改回 struct。"
        g1_failed=1
        continue
    fi
    # 声明体中的 case（排除注释行）
    cases="$(printf '%s\n' "$grant_body" \
             | grep -vE '^[[:space:]]*//' \
             | grep -E '^[[:space:]]*case[[:space:]]' || true)"
    if [ -n "$cases" ]; then
        fail "G1 凭证必须保持为**无 case**的空枚举" \
             "文件 $gf 检测到 case 声明：" \
             "$cases" \
             "新增 case 即等于开放了自动执行授权入口，须单独立项并重新评估 ADR-008。"
        g1_failed=1
    fi
done
if [ "$g1_failed" -eq 0 ]; then
    pass "G1 凭证保持为无 case 的空枚举（检查 $(echo $GRANT_FILES | wc -w | tr -d ' ') 个声明文件）"
fi

# ══ G2 凭证不得声明 Codable / Decodable ════════════════════════════════════
codable_hits=""
for gf in $GRANT_FILES; do
    hits="$(strip_comments "$gf" | grep -nE 'Decodable|Codable' || true)"
    [ -n "$hits" ] && codable_hits="$codable_hits
$gf: $hits"
done
if [ -n "$codable_hits" ]; then
    fail "G2 凭证不得声明 Codable / Decodable" \
         "检测到序列化协议引用：" \
         "$codable_hits" \
         "序列化会打开凭证构造路径，uninhabited 枚举本就无法自动合成 Decodable。"
else
    pass "G2 凭证未声明 Codable / Decodable（检查 $(echo $GRANT_FILES | wc -w | tr -d ' ') 个声明文件）"
fi

# ══ G3 执行策略不得声明 Codable / Decodable ════════════════════════════════
policy_codable="$(strip_comments "$POLICY" \
                  | grep -E 'enum[[:space:]]+CommandExecutionPolicy' -A 1 \
                  | grep -E 'Decodable|Codable' || true)"
if [ -n "$policy_codable" ]; then
    fail "G3 执行策略不得声明 Codable / Decodable" \
         "检测到序列化协议引用：" \
         "$policy_codable" \
         "该策略由 risk 计算派生、从不持久化；序列化能力只会凭空多出构造入口。"
else
    pass "G3 执行策略未声明 Codable / Decodable"
fi

# ══ G4 Phase A Adapter 不得产出自动执行授权 ═══════════════════════════════
# 允许：策略定义处出现 .autoExecuteAllowed(AutoExecutionGrant)（形参声明）
# 禁止：任何 Adapter / 业务代码中出现 .autoExecuteAllowed( 的**实参调用**或凭证构造
adapter_hits=""
while IFS= read -r f; do
    [ -n "$f" ] || continue
    hits="$(strip_comments "$f" \
            | grep -nE 'AutoExecutionGrant[[:space:]]*\(|\.autoExecuteAllowed[[:space:]]*\([^)]' || true)"
    [ -n "$hits" ] && adapter_hits="$adapter_hits
$f: $hits"
done < <(find "$SRC" -name '*.swift' -type f 2>/dev/null)
if [ -n "$adapter_hits" ]; then
    fail "G4 Phase A Adapter 不得产出自动执行授权" \
         "检测到凭证构造或 .autoExecuteAllowed 实参调用：" \
         "$adapter_hits" \
         "Phase A 的任何 Adapter 均不得产出该凭证；策略表达能力保留不等于可产出。"
else
    pass "G4 Phase A Adapter 未产出自动执行授权"
fi

# ══ G5 不存在未经批准的构造工厂或其他授权入口 ═════════════════════════════
# 检查对象：**所有**凭证声明文件 + 全仓库对凭证的扩展/工厂/逃逸用法。
# 判定前剥离注释 —— 说明性文字提及 init / static / unsafeBitCast 不等于真的在用。
factory_hits=""
for gf in $GRANT_FILES; do
    hits="$(strip_comments "$gf" \
            | grep -nE '^[[:space:]]*(init|static[[:space:]]+let|static[[:space:]]+func|mutating[[:space:]]+func)|unsafeBitCast' || true)"
    [ -n "$hits" ] && factory_hits="$factory_hits
$gf: $hits"
done

ext_hits=""
while IFS= read -r f; do
    [ -n "$f" ] || continue
    hits="$(strip_comments "$f" \
            | grep -nE 'extension[[:space:]]+AutoExecutionGrant|unsafeBitCast[^)]*AutoExecutionGrant' || true)"
    [ -n "$hits" ] && ext_hits="$ext_hits
$f: $hits"
done < <(find "$SRC" "$FIXTURE_DIR" -name '*.swift' -type f 2>/dev/null)

if [ -n "$factory_hits" ]; then
    fail "G5 凭证定义内不得存在构造工厂" \
         "检测到 init / static 成员 / unsafeBitCast：" \
         "$factory_hits" \
         "uninhabited 枚举不得新增任何产生实例的手段。"
else
    pass "G5a 凭证定义内无构造工厂"
fi

if [ -n "$ext_hits" ]; then
    fail "G5 不得存在未经批准的凭证扩展或逃逸用法" \
         "检测到 extension / unsafeBitCast：" \
         "$ext_hits" \
         "同文件 extension 曾是 struct + private init() 方案的真实缺口；" \
         "uninhabited 枚举下该路径已不可构造，仍不得再引入。"
else
    pass "G5b 全仓库无凭证扩展或 unsafeBitCast 逃逸"
fi

# ══ G6 编译期负向验证 ══════════════════════════════════════════════════════
if [ ! -x "$NEGATIVE" ]; then
    fail "G6 编译期负向验证脚本不可执行" \
         "缺少或不可执行：$NEGATIVE"
else
    neg_out="$("$NEGATIVE" 2>&1)"
    neg_rc=$?
    if [ "$neg_rc" -eq 0 ]; then
        pass "G6 编译期负向验证全部阻断（$(printf '%s' "$neg_out" | grep -c '^\[通过\]') 项通过）"
    else
        fail "G6 编译期负向验证未通过（退出码 $neg_rc）" \
             "以下攻击路径未被阻断：" \
             "$(printf '%s\n' "$neg_out" | grep '^\[失败\]' || echo '（无失败行，脚本异常退出）')"
    fi
fi

# ── 汇总 ────────────────────────────────────────────────────────────────────
echo
echo "=== 结果：通过 $CHECKED 项，失败 $FAILED 项 ==="
if [ "$FAILED" -ne 0 ]; then
    echo "**安全失败**：自动执行凭证的安全性质已被破坏，禁止进入 Phase A。"
    exit 1
fi
echo "自动执行凭证的安全性质完好。"
exit 0
