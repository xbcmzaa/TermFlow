/// 自动执行凭证 —— **uninhabited（无 case）枚举**。
///
/// ## 为什么是「无 case 枚举」而不是「struct + private init()」
///
/// `struct` + `private init()` 只封死了「**直接调用构造器**」这一条路径。
/// Swift 的 `private` 对**成员**而言，其可见范围是
/// **「所属声明本身 + 该声明在同文件的扩展」**，
/// 因此仍存在三条可获得实例的路径（均经 `swiftc -typecheck` 实测确认）：
///
/// 1. **同文件 `extension`** 内新增 `static let` / 静态工厂；
/// 2. **声明体自身**内的 `static let` / 静态工厂；
/// 3. **`Decodable` 合成 `init(from:)`** —— 其访问级别跟随类型而非 `private init()`，
///    一旦凭证被标注 `Decodable`，**跨文件**即可构造。
///
/// 改为**无 case 枚举**后：
/// - 无 case ⇒ 无实例 ⇒ **不存在任何构造路径**（含同文件扩展与声明体内部）；
/// - **无法**为无 case 枚举合成 `Decodable`（编译器直接拒绝），
///   因此第 3 条路径在**类型层面**被根除，而非靠约定；
/// - `unsafeBitCast` 虽可编译，但产出的是**非法表示**，
///   一旦求值即**运行期陷阱（SIGTRAP）**，无法真正抵达 `.autoExecuteAllowed` 分支。
///
/// ## 约束
///
/// - 本类型**不得**声明 `Codable` / `Decodable`（uninhabited 枚举本就无法自动合成，
///   手动实现则必然退化为「永远抛错的 `init(from:)`」，无安全收益）；
/// - 本类型**不得**添加任何 `case`、`init`、`static let`、`static func`；
/// - `.autoExecuteAllowed(AutoExecutionGrant)` 作为**策略表达能力**保留，
///   但 Phase A 的任何 Adapter **均不得**产出该凭证；
/// - 未来若要真正开放「程序自主发起执行」，**必须单独立项**：
///   为本枚举**新增 case**（而非开放构造器），并重新评估 ADR-008。
///
/// 守卫：`scripts/guard-auto-execution-grant.sh`
/// 负向验证：`scripts/verify-auto-execution-grant-negative.sh`
enum AutoExecutionGrant: Hashable, Sendable {
    // Intentionally no cases.
}
