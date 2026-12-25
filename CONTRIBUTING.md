# Contributing

Thank you for your help. Open an issue before you start a large change, so that we can agree on it first.

## Structure

| Part | Contents |
| --- | --- |
| `App` | The app: windows, sheets, settings and previews. `App/Look` has the colours, fonts and panels. |
| `Finder` | The Finder extension |
| `FinderUI` | A small extension that opens the app from an error in Finder |
| `Core` | A Swift package with the parts that have no windows: `S3Core`, `KubeCore`, `PreviewCore`, `FinderCore`, `InsightCore` and `AssistantCore` |
| `Scripts` | Build, demo and checks |
| `docs` | The design and the drawn screens |

XcodeGen makes the Xcode project from `project.yml`. Do not commit the project or changes to the team and identifiers.

## Before you send a change

Run these checks. They need no real server.

| Command | What it checks |
| --- | --- |
| `cd Core && swift test` | Unit tests |
| `Core/Scripts/check-browse.sh`, `check-discovery.sh`, `check-local.sh` | S3, discovery and certificates, against local servers. Run `swift build` in `Core` first. |
| `Scripts/check-copy.py` | The text in the app and in these documents |
| `python3 -I Scripts/check-assistant.py` | The app as a server for AI assistants, with made-up data. Build the app first. |
| `Scripts/check-finder.sh` | The Finder location. It uses your Keychain, and removes what it adds. Build the app first. |

## Rules

- Never write to a cluster. The app only reads.
- Never print keys, tokens or other secrets. Do not commit kubeconfigs or signing files.
- Test uploads and deletes only in a bucket that you made for tests.
- Write all text in Simplified Technical English (ASD-STE100): short sentences, simple tenses and no contractions.
- Use [Conventional Commits](https://www.conventionalcommits.org) for commit messages, for example `fix: keep the selection after a reload`.

[CLAUDE.md](CLAUDE.md) has the full list of rules and decisions.

## License

If you send a change, you agree that it has the [Apache License 2.0](LICENSE).
