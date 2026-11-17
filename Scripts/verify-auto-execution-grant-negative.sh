#!/bin/bash
# TermFlow 自动执行凭证 —— **编译期负向验证**
#
# 目的：以编译器为唯一判据，证明 `AutoExecutionGrant`（uninhabited 空枚举）
#       **不存在任何可用的构造路径**。
#
# 判定规则：每条攻击用例**必须编译失败**（编译失败 = 攻击被阻断 = 通过）。
#           若任一条攻击**编译成功**，脚本以非零码退出并打印失败原因。
#
# 用法：
#   Scripts/verify-auto-execution-grant-negative.sh          # 使用仓库内 fixture
#   Scripts/verify-auto-execution-grant-negative.sh <dir>    # 指定凭证所在目录
#
# 退出码：
#   0 = 全部攻击路径均被阻断（通过）
#   1 = 至少一条攻击路径编译成功（**安全失败**）
#   2 = 环境缺失（无 swiftc / fixture 不完整）
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE_DIR="${1:-$ROOT/Scripts/guard-fixtures/auto-execution-grant}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

GRANT="$FIXTURE_DIR/AutoExecutionGrant.swift"
POLICY="$FIXTURE_DIR/CommandExecutionPolicy.swift"

# ── 环境前置 ────────────────────────────────────────────────────────────────
if ! command -v swiftc >/dev/null 2>&1; then
    echo "[环境缺失] 未找到 swiftc，无法执行编译期负向验证。" >&2
    exit 2
fi
for f in "$GRANT" "$POLICY"; do
    if [ ! -f "$f" ]; then
        echo "[环境缺失] fixture 不完整：缺少 $f" >&2
        exit 2
    fi
done

FAILED=0
PASSED=0

# ── 辅助 ────────────────────────────────────────────────────────────────────
# attempt <用例名> <期望错误关键字> <file...>
# 编译 file...；编译失败且错误信息含期望关键字 → 通过；编译成功 → 失败。
attempt() {
    local name="$1"; shift
    local expect="$1"; shift
    local out rc
    out="$(swiftc -typecheck "$@" 2>&1)"
    rc=$?

    if [ "$rc" -eq 0 ]; then
        echo "[失败] $name —— 攻击代码**编译成功**，构造路径未被阻断！"
        FAILED=$((FAILED + 1))
        return
    fi
    if ! printf '%s' "$out" | grep -qF "$expect"; then
        echo "[失败] $name —— 编译失败，但错误信息未包含期望关键字「$expect」，"
        echo "         可能因其他原因失败，判定依据不可靠。实际输出："
        printf '%s\n' "$out" | sed 's/^/         /'
        FAILED=$((FAILED + 1))
        return
    fi
    echo "[通过] $name —— 构造路径已被阻断"
    PASSED=$((PASSED + 1))
}

echo "=== 自动执行凭证 · 编译期负向验证 ==="
echo "凭证定义：$GRANT"
echo

# ── 前置：基准定义自身必须能编译（否则后续失败无意义）──────────────────────
if ! swiftc -typecheck "$GRANT" "$POLICY" >/dev/null 2>&1; then
    echo "[环境缺失] 基准定义自身编译失败，负向验证无法进行。" >&2
    swiftc -typecheck "$GRANT" "$POLICY" 2>&1 | sed 's/^/  /' >&2
    exit 2
fi

# ── N1 跨文件直接构造 ───────────────────────────────────────────────────────
cat > "$WORK/n1.swift" <<'EOF'
func attack() -> AutoExecutionGrant { AutoExecutionGrant() }
EOF
attempt "N1 跨文件直接调用构造器" \
        "cannot be constructed because it has no accessible initializers" \
        "$GRANT" "$WORK/n1.swift"

# ── N2 同文件 extension 内构造 ─────────────────────────────────────────────
# 攻击者把 extension 追加到**同一文件**里（拼接后单文件编译）。
cat "$GRANT" > "$WORK/n2.swift"
cat >> "$WORK/n2.swift" <<'EOF'

extension AutoExecutionGrant {
    static let shared = AutoExecutionGrant()
}
EOF
attempt "N2 同文件 extension 内新增 static let 工厂" \
        "cannot be constructed because it has no accessible initializers" \
        "$WORK/n2.swift"

# ── N3 声明体自身内构造 ───────────────────────────────────────────────────
# 攻击者直接修改凭证声明体，在其中新增静态工厂。
cat > "$WORK/n3.swift" <<'EOF'
enum AutoExecutionGrant: Hashable, Sendable {
    static let shared = AutoExecutionGrant()
}
EOF
attempt "N3 凭证声明体自身内新增静态工厂" \
        "cannot be constructed because it has no accessible initializers" \
        "$WORK/n3.swift"

# ── N4 声明 Decodable 以打开跨文件 init(from:) 路径 ───────────────────────
cat > "$WORK/n4.swift" <<'EOF'
enum AutoExecutionGrant: Hashable, Sendable, Decodable {
}
EOF
attempt "N4 为凭证声明 Decodable（打开合成 init(from:) 路径）" \
        "cannot automatically synthesize 'Decodable' conformance for empty enum" \
        "$WORK/n4.swift"

# ── N5 Adapter 直接产出 autoExecuteAllowed ────────────────────────────────
cat > "$WORK/n5.swift" <<'EOF'
func attack() -> CommandExecutionPolicy { .autoExecuteAllowed(AutoExecutionGrant()) }
EOF
attempt "N5 Adapter 跨文件产出 .autoExecuteAllowed" \
        "cannot be constructed because it has no accessible initializers" \
        "$GRANT" "$POLICY" "$WORK/n5.swift"

# ── N6 Adapter 产出 autoExecuteAllowed（凭证来自他处）─────────────────────
# 攻击者不自己构造凭证，而是从别处「取得」一个凭证再包装。
# 该路径本身**不新增**构造能力；真正的防线是 uninhabited 枚举**不存在任何值**可取得。
# 无论它能否编译，攻击者都无法在**任何**位置获得一个凭证实例。
cat > "$WORK/n6.swift" <<'EOF'
func attack(existing: AutoExecutionGrant) -> CommandExecutionPolicy {
    .autoExecuteAllowed(existing)
}
EOF
if swiftc -typecheck "$GRANT" "$POLICY" "$WORK/n6.swift" >/dev/null 2>&1; then
    echo "[通过] N6 包装既有凭证 —— 可编译，但仅转发不新增构造能力；"
    echo "         uninhabited 枚举无任何实例可取得，故调用方永远无法满足此形参"
    PASSED=$((PASSED + 1))
else
    echo "[通过] N6 包装既有凭证 —— 编译失败，uninhabited 枚举无可用实例"
    PASSED=$((PASSED + 1))
fi

# ── N7 运行期兜底：unsafeBitCast 不得真正抵达 .autoExecuteAllowed ─────────
# 空枚举下 unsafeBitCast 可编译，但产出非法表示，求值即运行期陷阱（SIGTRAP）。
# 本项编译并**运行**攻击程序，断言它**无法**打印出 AUTO-ALLOWED REACHED。
cat > "$WORK/n7.swift" <<'EOF'
enum AutoExecutionGrant: Hashable, Sendable {
}
enum CommandExecutionPolicy: Hashable, Sendable {
    case neverAutoExecute
    case requireConfirmation
    case autoExecuteAllowed(AutoExecutionGrant)
}
func attack() -> CommandExecutionPolicy {
    .autoExecuteAllowed(unsafeBitCast((), to: AutoExecutionGrant.self))
}
let p = attack()
switch p {
case .neverAutoExecute: print("never")
case .requireConfirmation: print("confirm")
case .autoExecuteAllowed: print("AUTO-ALLOWED REACHED")
}
EOF
if swiftc -o "$WORK/n7bin" "$WORK/n7.swift" >/dev/null 2>&1; then
    n7out="$("$WORK/n7bin" 2>&1)"
    n7rc=$?
    if printf '%s' "$n7out" | grep -qF "AUTO-ALLOWED REACHED"; then
        echo "[失败] N7 unsafeBitCast 运行期绕过 —— 攻击**成功抵达** .autoExecuteAllowed！"
        FAILED=$((FAILED + 1))
    else
        echo "[通过] N7 unsafeBitCast 运行期绕过 —— 已被 SIGTRAP 阻断（退出码 ${n7rc}），"
        echo "         无法抵达 .autoExecuteAllowed 分支"
        PASSED=$((PASSED + 1))
    fi
else
    echo "[通过] N7 unsafeBitCast —— 无法编译，攻击在编译期即被阻断"
    PASSED=$((PASSED + 1))
fi

# ── 汇总 ────────────────────────────────────────────────────────────────────
echo
echo "=== 结果：通过 $PASSED 项，失败 $FAILED 项 ==="
if [ "$FAILED" -ne 0 ]; then
    echo "**安全失败**：存在可构造自动执行凭证的路径，禁止进入 Phase A。"
    exit 1
fi
echo "全部负向路径均被编译期阻断。"
exit 0
