import Foundation
import Combine

// MARK: - 多服务器统一运维（Phase 8B）
//
// 每个目标服务器独立：身份、连接、执行、审批、结果验证。
// 服务器 A 的授权不会传递到服务器 B；批量执行逐台进行并分别记录。
// 单台失败不会中断其他服务器。

@MainActor
final class MultiServerService: ObservableObject {

    @Published private(set) var sshConfigs: [(id: UUID, name: String, host: String, group: String)] = []
    @Published private(set) var lastInspection: [OpsHealthReport] = []
    @Published private(set) var inspectionErrors: [UUID: String] = [:]
    @Published private(set) var inspecting = false
    @Published private(set) var activeBatch: OpsBatchRun?
    @Published private(set) var batchHistory: [OpsBatchRun] = []

    private let runtime: OpsRuntimeService
    private let health: OpsHealthService
    private let alerts: AlertEngine?
    private let reports: ReportKnowledgeService?
    private let repository: OpsRepository?

    var loadSSHConfigs: (() -> [(id: UUID, name: String, host: String, group: String)])?
    var configName: ((UUID) -> String?)?

    init(runtime: OpsRuntimeService,
         health: OpsHealthService,
         alerts: AlertEngine?,
         reports: ReportKnowledgeService?,
         repository: OpsRepository?) {
        self.runtime = runtime
        self.health = health
        self.alerts = alerts
        self.reports = reports
        self.repository = repository
    }

    func refreshConfigs() {
        sshConfigs = loadSSHConfigs?() ?? []
    }

    // MARK: - 只读巡检

    /// 逐台巡检：优先使用 5 分钟内的真实样本；否则建立一次性只读 SSH 采集。
    func inspect(configIDs: [UUID]) async {
        guard !inspecting, !configIDs.isEmpty else { return }
        inspecting = true
        lastInspection = []
        inspectionErrors = [:]
        defer { inspecting = false }

        for configID in configIDs {
            let name = configName?(configID) ?? configID.uuidString
            if let sample = health.currentSample(configID: configID),
               Date().timeIntervalSince(sample.collectedAt) < 300 {
                let report = await health.generate(configID: configID,
                                                   targetName: name, persist: true)
                lastInspection.append(report)
                continue
            }
            let probe = await runProbe(configID: configID, name: name)
            if let sample = probe.sample {
                try? repository?.insertSample(sample, tier: "raw")
                alerts?.ingest(sample: sample, configName: name,
                               history: health.history(configID: configID))
                let report = await health.generate(configID: configID,
                                                   targetName: name, persist: true)
                lastInspection.append(report)
            } else {
                inspectionErrors[configID] = probe.error
                let report = OpsHealthAnalyzer.analyze(OpsHealthContext(
                    configID: configID, targetName: name, sample: nil, history: []
                ))
                lastInspection.append(report)
            }
        }
        if !lastInspection.isEmpty {
            _ = reports?.inspectionReport(lastInspection)
        }
    }

    private func runProbe(configID: UUID, name: String) async -> (sample: OpsMetricSample?, error: String) {
        let command = """
        echo "== LOAD =="; cat /proc/loadavg
        echo "== MEM =="; cat /proc/meminfo
        echo "== DISK =="; df -kP
        echo "== HOST =="; hostname
        echo "== OS =="; cat /etc/os-release 2>/dev/null
        echo "== CPUCOUNT =="; nproc
        echo "== TOP =="; ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -n 8
        """
        let result = await runtime.run(
            runID: UUID(), configID: configID,
            toolName: "multiserver_inspect", title: "只读巡检采集",
            command: command, purpose: "采集 \(name) 的健康指标",
            impact: "只读", declaredOperation: .readOnly("多服务器只读巡检"),
            mode: .readOnly, timeout: 60
        )
        guard result.isSuccess else {
            return (nil, result.errorText.isEmpty ? "只读巡检失败（退出码 \(result.exitCode ?? -1)）" : result.errorText)
        }
        guard let sample = HealthProbeParser.parse(output: result.stdout,
                                                   configID: configID,
                                                   collectedAt: Date()) else {
            return (nil, "巡检输出无法解析为指标")
        }
        return (sample, "")
    }

    // MARK: - 批量执行

    /// 批量预览：展示每台服务器将要执行的具体命令（执行前必须由 UI 让用户确认）。
    func previewBatch(preset: OpsTaskPreset, configIDs: [UUID]) -> [(configID: UUID, name: String, command: String)] {
        configIDs.compactMap { configID in
            let name = configName?(configID) ?? configID.uuidString
            let host = sshConfigs.first { $0.id == configID }?.host ?? ""
            guard let command = OpsBatchCommandBuilder.command(preset: preset, host: host,
                                                               port: 443,
                                                               path: "") else { return nil }
            return (configID, name, command)
        }
    }

    /// 逐台执行。每台独立网关、独立审批、独立结果；单台失败不影响其他服务器。
    func runBatch(preset: OpsTaskPreset,
                  configIDs: [UUID],
                  mode: AIApprovalMode) async {
        guard !configIDs.isEmpty else { return }
        var batch = OpsBatchRun(id: UUID(), operation: preset.label, mode: mode,
                                requestedConfigIDs: configIDs, results: [],
                                startedAt: Date(), finishedAt: nil)
        activeBatch = batch
        for configID in configIDs {
            let name = configName?(configID) ?? configID.uuidString
            var target = OpsBatchTargetResult(
                configID: configID, configName: name, state: .running,
                commandText: "", output: "", errorText: "",
                startedAt: Date(), finishedAt: nil, connectionInstanceID: nil
            )
            batch.results.append(target)
            activeBatch = batch

            let host = sshConfigs.first { $0.id == configID }?.host ?? ""
            guard let command = OpsBatchCommandBuilder.command(preset: preset, host: host,
                                                               port: 443, path: "") else {
                target.state = .failed
                target.errorText = "该操作缺少必要参数"
                target.finishedAt = Date()
                replace(target, in: &batch)
                activeBatch = batch
                continue
            }
            target.commandText = AICommandSecretMasker.masked(command)
            target.executionCommand = command
            let result = await runtime.run(
                runID: UUID(), configID: configID,
                toolName: "batch_\(preset.rawValue)", title: "批量：\(preset.label)",
                command: command, purpose: "多服务器批量运维",
                impact: preset.isMutating ? "修改服务器" : "只读",
                declaredOperation: preset.isMutating
                    ? AICommandAnalyzer.analyze(command, isScript: true)
                    : .readOnly("批量只读检查"),
                mode: mode, timeout: 180
            )
            target.output = String(result.combinedOutput.prefix(8_000))
            target.errorText = result.errorText
            target.finishedAt = Date()
            if result.remoteState == .unknown {
                target.state = .failed
                target.errorText = "远端状态未知：\(result.errorText)"
            } else if result.executed && result.exitCode == 0 && !result.truncated {
                target.state = .completed
            } else {
                target.state = .failed
            }
            replace(target, in: &batch)
            activeBatch = batch
        }
        batch.finishedAt = Date()
        activeBatch = batch
        batchHistory.insert(batch, at: 0)
        if batchHistory.count > 30 { batchHistory.removeLast(batchHistory.count - 30) }

        _ = reports?.saveReport(
            kind: .comparison,
            configID: nil,
            configName: "多服务器",
            title: "批量操作：\(preset.label)（\(batch.state.label)）",
            body: batchBody(batch),
            facts: []
        )
    }

    /// 仅重试失败目标（成功目标不会重复执行）。
    func retryFailedTargets(batchID: UUID, mode: AIApprovalMode) async {
        guard let batch = batchHistory.first(where: { $0.id == batchID }) else { return }
        let failed = batch.results.filter { $0.state == .failed }.map(\.configID)
        guard !failed.isEmpty else { return }
        // 重新构建一个只包含失败目标的新批次
        let operation = batch.operation
        if let preset = OpsTaskPreset.allCases.first(where: { $0.label == operation }) {
            await runBatch(preset: preset, configIDs: failed, mode: mode)
        } else if let firstCommand = batch.results.first(where: { $0.state == .failed && !$0.executionCommand.isEmpty })?.executionCommand {
            await runCustomBatch(command: firstCommand, configIDs: failed,
                                 operation: operation, mode: mode)
        }
    }

    /// 自定义命令批量执行：每台服务器独立审批、独立执行、独立记录。
    func runCustomBatch(command: String,
                        configIDs: [UUID],
                        operation: String = "自定义批量命令",
                        mode: AIApprovalMode) async {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !configIDs.isEmpty else { return }
        var batch = OpsBatchRun(id: UUID(), operation: operation, mode: mode,
                                requestedConfigIDs: configIDs, results: [],
                                startedAt: Date(), finishedAt: nil)
        activeBatch = batch
        for configID in configIDs {
            let name = configName?(configID) ?? configID.uuidString
            var target = OpsBatchTargetResult(
                configID: configID, configName: name, state: .running,
                commandText: AICommandSecretMasker.masked(command), output: "", errorText: "",
                startedAt: Date(), finishedAt: nil, connectionInstanceID: nil
            )
            target.executionCommand = command
            batch.results.append(target)
            activeBatch = batch
            let result = await runtime.run(
                runID: UUID(), configID: configID,
                toolName: "batch_custom", title: "批量：\(operation)",
                command: command, purpose: "多服务器自定义批量运维",
                impact: "由命令分析决定",
                declaredOperation: AICommandAnalyzer.analyze(command, isScript: true),
                mode: mode, timeout: 180
            )
            target.output = String(result.combinedOutput.prefix(8_000))
            target.errorText = result.errorText
            target.finishedAt = Date()
            if result.remoteState == .unknown {
                target.state = .failed
                target.errorText = "远端状态未知：\(result.errorText)"
            } else if result.executed && result.exitCode == 0 && !result.truncated {
                target.state = .completed
            } else {
                target.state = .failed
            }
            replace(target, in: &batch)
            activeBatch = batch
        }
        batch.finishedAt = Date()
        activeBatch = batch
        batchHistory.insert(batch, at: 0)
        if batchHistory.count > 30 { batchHistory.removeLast(batchHistory.count - 30) }
        _ = reports?.saveReport(
            kind: .comparison, configID: nil, configName: "多服务器",
            title: "批量操作：\(operation)（\(batch.state.label)）",
            body: batchBody(batch), facts: []
        )
    }

    private func replace(_ target: OpsBatchTargetResult, in batch: inout OpsBatchRun) {
        if let index = batch.results.firstIndex(where: { $0.configID == target.configID }) {
            batch.results[index] = target
        }
    }

    private func batchBody(_ batch: OpsBatchRun) -> String {
        var lines = ["# 多服务器批量操作", "",
                     "- 操作：\(batch.operation)",
                     "- 权限：\(batch.mode.label)",
                     "- 结果：\(batch.state.label)", ""]
        for result in batch.results {
            lines.append("## \(result.configName)（\(result.state.label)）")
            lines.append("```sh\n\(result.commandText)\n```")
            if !result.output.isEmpty {
                lines.append("```\n\(String(result.output.prefix(2_000)))\n```")
            }
            if !result.errorText.isEmpty {
                lines.append("错误：\(result.errorText)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

enum OpsBatchCommandBuilder {
    static func command(preset: OpsTaskPreset, host: String, port: Int, path: String) -> String? {
        switch preset {
        case .healthCheck:
            return """
            echo "== LOAD =="; cat /proc/loadavg
            echo "== MEM =="; cat /proc/meminfo
            echo "== DISK =="; df -kP
            echo "== HOST =="; hostname
            echo "== OS =="; cat /etc/os-release 2>/dev/null
            echo "== CPUCOUNT =="; nproc
            echo "== TOP =="; ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -n 8
            """
        case .diskCheck:
            return "echo \"== DISK ==\"; df -kP; echo \"== INODES ==\"; df -iP"
        case .serviceCheck, .processCheck, .certificateCheck, .logCleanup, .backup:
            return nil
        }
    }
}

// MARK: - 只读巡检输出解析

enum HealthProbeParser {

    static func parse(output: String, configID: UUID, collectedAt: Date) -> OpsMetricSample? {
        let sections = sections(output)
        var sample = OpsMetricSample(configID: configID, collectedAt: collectedAt)

        if let load = sections["LOAD"]?.split(separator: " ").first, let value = Double(load) {
            sample.load1 = value
        }
        if let loadLine = sections["LOAD"]?.split(separator: " "), loadLine.count >= 3 {
            sample.load5 = Double(loadLine[1])
            sample.load15 = Double(loadLine[2])
        }
        if let mem = sections["MEM"] {
            let values = parseMeminfo(mem)
            sample.memTotalBytes = values.total
            if let total = values.total, let available = values.available {
                sample.memUsedBytes = total > available ? total - available : 0
                sample.memUsedPercent = Double(total - available) / Double(total) * 100
            }
            sample.swapTotalBytes = values.swapTotal
            sample.swapUsedBytes = values.swapUsed
        }
        if let disk = sections["DISK"] {
            sample.disks = parseDisks(disk)
            sample.diskUsedPercent = sample.disks.first?.percent
        }
        if let host = sections["HOST"] {
            sample.hostname = host.split(separator: "\n").first.map(String.init)?
                .trimmingCharacters(in: .whitespaces)
        }
        if let os = sections["OS"], let nameLine = os.split(separator: "\n")
            .first(where: { $0.hasPrefix("PRETTY_NAME=") }) {
            sample.osName = nameLine.replacingOccurrences(of: "PRETTY_NAME=", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        if let cores = sections["CPUCOUNT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let value = Int(cores) {
            sample.cpuCount = value
        }
        if let top = sections["TOP"] {
            sample.topByCPU = parseProcesses(top)
        }
        return sample.hasCoreMetrics ? sample : nil
    }

    private static func sections(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        var current: String?
        var buffer: [String] = []
        func flush() {
            if let current { result[current] = buffer.joined(separator: "\n") }
            buffer.removeAll()
        }
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            if text.hasPrefix("== ") && text.hasSuffix(" ==") {
                flush()
                current = String(text.dropFirst(3).dropLast(3))
            } else {
                buffer.append(text)
            }
        }
        flush()
        return result
    }

    private static func parseMeminfo(_ text: String) -> (total: UInt64?, available: UInt64?,
                                                         swapTotal: UInt64?, swapUsed: UInt64?) {
        var total: UInt64?
        var available: UInt64?
        var swapTotal: UInt64?
        var swapFree: UInt64?
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2 else { continue }
            let value = UInt64(parts[1].split(separator: " ").first ?? "0") ?? 0
            switch parts[0] {
            case "MemTotal": total = value * 1_024
            case "MemAvailable": available = value * 1_024
            case "SwapTotal": swapTotal = value * 1_024
            case "SwapFree": swapFree = value * 1_024
            default: break
            }
        }
        let used = (swapTotal ?? 0) >= (swapFree ?? 0) ? (swapTotal ?? 0) - (swapFree ?? 0) : 0
        return (total, available, swapTotal, used)
    }

    private static func parseDisks(_ text: String) -> [OpsDiskPoint] {
        var points: [OpsDiskPoint] = []
        for line in text.split(separator: "\n").dropFirst() {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 6 else { continue }
            let mount = String(parts[5])
            guard let totalKB = UInt64(parts[1]), let usedKB = UInt64(parts[2]) else { continue }
            if parts[0].hasPrefix("tmpfs") || parts[0].hasPrefix("devtmpfs") { continue }
            let percent = totalKB > 0 ? Double(usedKB) / Double(totalKB) * 100 : 0
            points.append(OpsDiskPoint(mount: mount,
                                       usedBytes: usedKB * 1_024,
                                       totalBytes: totalKB * 1_024,
                                       percent: percent))
        }
        return Array(points.prefix(8))
    }

    private static func parseProcesses(_ text: String) -> [OpsProcessPoint] {
        var points: [OpsProcessPoint] = []
        for line in text.split(separator: "\n").dropFirst() {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 4, let pid = Int(parts[0]),
                  let cpu = Double(parts[1]), let mem = Double(parts[2]) else { continue }
            let command = parts[3...].joined(separator: " ")
            points.append(OpsProcessPoint(pid: pid, cpu: cpu, mem: mem, command: command))
        }
        return Array(points.prefix(8))
    }
}
