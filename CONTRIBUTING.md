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

## Coding expectations

- macOS 15+, Swift 6.2, SwiftPM. Build with `Scripts/bootstrap-deps.sh` then
  `swift build`.
- Do **not** modify the protected files listed below without explicit approval from
  the project owner.
- Keep changes focused; avoid unrelated refactors in the same pull request.
- Add or update tests for behavioral changes where practical.
- Follow the existing code style and Chinese UI copy conventions.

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
