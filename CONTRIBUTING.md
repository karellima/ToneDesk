# Contributing to ToneDesk

Thank you for your interest in contributing to ToneDesk!

## Building from Source

1. Clone the repository:
   ```bash
   git clone https://github.com/karellima/ToneDesk.git
   cd ToneDesk
   ```

2. Open in Xcode:
   ```bash
   open FineTune.xcodeproj
   ```

3. Set your development team in Xcode:
   - Select the `FineTune` target (note: the target and scheme keep the `FineTune` name for upstream compatibility, while building `ToneDesk.app`)
   - Go to Signing & Capabilities
   - Select your team from the dropdown

4. Build and run (Cmd+R)

## Submitting Issues

- Check existing issues before creating a new one
- Include macOS version and steps to reproduce
- For audio issues, include which apps were playing audio

## Pull Requests

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/my-feature`)
3. Make your changes
4. Test with multiple audio sources and output devices
5. Commit your changes
6. Push to your fork and open a pull request

## Versioning

ToneDesk follows [Semantic Versioning](https://semver.org/). Add every user-facing change to the `[Unreleased]` section of [CHANGELOG.md](CHANGELOG.md). The bump rules and the release steps (version in `project.pbxproj`, `chore(release)` commit, annotated tag) are in [AGENTS.md](AGENTS.md#versionamento-semver).

## Code Style

- Follow existing patterns in the codebase
- Use `@Observable` and `@MainActor` for state management
- Audio callback code must be real-time safe (no allocations, locks, or ObjC)
- Views: props first, callbacks for mutations, `@State` only for local UI state

## Audio Callback Guidelines

Code running in `processAudio()` must be real-time safe:

- No memory allocations (`malloc`, `new`, `Array.append`)
- No locks (`NSLock`, `DispatchSemaphore`, `os_unfair_lock`)
- No Objective-C messaging
- No file I/O or logging
- No Swift `print()` statements

## Testing

Run the automated test suite:

```bash
xcodebuild test -project FineTune.xcodeproj -scheme FineTune \
  -destination 'platform=macOS' -only-testing:FineTuneTests
```

Before submitting:
- Test with 2+ output devices
- Test device hot-plug (disconnect during playback)
- Test with 5+ apps playing audio simultaneously
