# Project notes

## Versioning
Set `MARKETING_VERSION` in `Reader.xcodeproj/project.pbxproj` (app and test target) and add a `CHANGELOG.md` entry with every update, sized by how big the update is:
- Small fix or tweak: bump the patch digit (0.1.5 → 0.1.6).
- A notable feature or group of features: bump the minor digit (0.1.x → 0.2.0).
- A major milestone or breaking change: bump the major digit.
Current version: 0.11.1.

## Workflow
- Only push (which starts the CI build) when the user says "run".
- When a build on `claude/great-planck-l5plwu` is green, fast-forward `main` to that exact commit.
- When the user says "run testflight": do everything "run" does (push, wait for green, fast-forward `main`), then start the TestFlight upload with `gh api -X POST repos/rainmaker07/reader/actions/workflows/testflight.yml/dispatches -f ref=claude/great-planck-l5plwu` and report the result. Only then, never on a plain "run".
