# Contributing to TermFlow

> Contribution terms are **not yet final**. The contributor rights policy below is
> a draft pending legal review. Until a CLA is published, please open an issue to
> discuss before sending substantial code changes.

## Before you contribute

1. **Open an issue first** for non-trivial changes, so scope and approach can be agreed.
2. **Read the license.** TermFlow is source-available under the TermFlow Source
   Available License (TSAL). It is not an OSI open-source project. Contributions must
   be compatible with the project's licensing model.
3. **Contributor rights.** Submitting a contribution does **not** by itself grant the
   project owner any unrestricted right to relicense your work, including for
   commercial licensing. Before any contribution is merged you will be asked to sign
   a separate Contributor License Agreement (CLA), which defines the exact rights
   granted. You retain copyright in your contribution and must have the right to
   submit it. See `docs/licensing/` for details.

4. **Sign-off.** Commits should include a `Signed-off-by:` line (DCO-style)
   certifying you have the right to submit the code.

## 分支与合并流程

`main` 为受保护分支，所有改动必须通过 Pull Request 合入：

1. 从最新 `main` 切出功能分支，命名如 `feat/<主题>`、`fix/<主题>`、`chore/<主题>`。
2. 提交并推送到远端，创建 PR，按 PR 模板填写变更与验证。
3. 等待 CI（`.github/workflows/ci.yml`：敏感数据检查 + Debug 构建 + Release 构建门禁）通过。
4. 使用 Squash merge 合并，合并后删除功能分支。

提交前建议本地运行 `Scripts/check-sensitive-data.sh`（依赖 `brew install gitleaks`），
确保不包含密钥、令牌、个人家目录路径等敏感信息。

禁止直接向 `main` 推送、强推或删除 `main`。

## Coding expectations

- macOS 15+, Swift 6.2+, SwiftPM, and Xcode (the `metal` compiler is required for
  the tab-bar shader). Build the Rust RDP core first with
  `Scripts/build-ironrdp.sh release` (Rust MSRV 1.94), then run
  `Scripts/bootstrap-deps.sh` and `swift build`.
- Do **not** modify the protected files listed below without explicit approval from
  the project owner.
- Keep changes focused; avoid unrelated refactors in the same pull request.
- Add or update tests for behavioral changes where practical.
- Follow the existing code style and Chinese UI copy conventions.

## Scripts

The `Scripts/` directory holds the build/packaging helpers and the quality and
security gates. Run them from the repository root.

Build and packaging:

- `bootstrap-deps.sh` — resolve SwiftPM dependencies (set `TERMFLOW_GIT_MIRROR`
  only if your network needs a mirror).
- `build-ironrdp.sh` — build the Rust IronRDP protocol core. Its artifacts are a
  hard dependency of `Package.swift`, so run this before building a clean checkout.
  Pass `debug` for a debug build; `release` is the default.
- `package-app.sh` — build, assemble the `.app`, ad-hoc sign it, and produce the
  drag-to-Applications DMG under `build/`. Takes `release` (default) or `debug`.

Quality and security gates:

- `guard-release-build.sh` — force a Release `swift build` so Debug-only failures
  cannot slip through to a release.
- `guard-auto-execution-grant.sh` — verify that the auto-execution credential
  (`AutoExecutionGrant`) remains uninhabited, non-serializable, and has no
  construction or authorization entry points.
- `verify-auto-execution-grant-negative.sh` — compile-time negative checks proving
  the credential cannot be constructed; invoked by the guard above.
- `verify-finder-dragout.sh` — compare a Finder drag-out destination against its
  source (paths, directories, sizes, SHA-256) and report missing, extra, or
  mismatched items.

## Third-party code and dependencies

- Do **not** paste code from other projects without recording its origin, license,
  and any modifications. Update `THIRD_PARTY_NOTICES.md` in the same change.
- Do **not** add a dependency whose license is incompatible with the project's
  source-available model without prior approval. In particular, avoid introducing
  new GPL/AGPL components into code that is distributed with the application.
- Vendored code must retain its original copyright and license notices.
- Do not relicense third-party code under the TSAL.

## Protected files

The following files are protected and must not be modified, renamed, deleted, or
reformatted without explicit owner approval:

- `Sources/TermFlow/App/TermFlowApp.swift`
- `Sources/TermFlow/Features/CommandSuggestion/CommandCompletionManagerContent.swift`
- `Sources/TermFlow/Features/Settings/CommandCompletionSettingsPane.swift`
- `Tests/TermFlowTests/SnapshotRenderTests.swift`

## Security

Please report security issues privately as described in the README's
"Security" section. Do not open a public issue for undisclosed vulnerabilities.

## License of contributions

Contributions are accepted only under a signed CLA. Absent a signed CLA, no
contribution is merged and no license is granted. For contributions accepted under
a CLA, the project may distribute them under the TSAL or under a separate
commercial license, as set out in that CLA.
