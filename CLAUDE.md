# ODF S3

A native macOS app that browses any S3 server, finds S3 buckets on OpenShift Data Foundation (ODF) from a kubeconfig, and shows the saved buckets in Finder.

- `docs/design.md` is the specification. Read all of it before writing code.
- `docs/screens/*.png` show the layout, numbered in reading order. `docs/screens/source/` holds the HTML they came from.
- If code and design disagree, say so and ask. Don't change the design silently.

## Decided, don't reopen

These were considered and rejected. Don't add them back, even as options:

- Port-forwarding to a cluster
- An OAuth or browser login to OpenShift. The user provides a kubeconfig.
- Creating bucket claims, or any other write to a cluster
- A read-only mode or lock for connections, or an "Allow changes" switch for Finder
- Sharing connections as files
- A background service. The app and the Finder extension each talk to S3 directly.
- Support for anything older than macOS 27

## Technical choices

- Swift, SwiftUI, macOS 27 SDK, deployment target macOS 27.
- The object list is an AppKit `NSTableView`, loaded page by page as it scrolls.
- S3 through the AWS SDK for Swift, with `endpoint` and `forcePathStyle` set per connection. For any server other than AWS, set `requestChecksumCalculation` to send checksums only when required.
- The SDK's own HTTP client can't accept a certificate at runtime. Write one HTTP client on `URLSession` that conforms to the SDK's `HTTPClient` protocol, checks accepted SHA-256 fingerprints, and also serves the Kubernetes calls.
- Kubernetes: plain REST calls. No dependency on `oc` or `kubectl`.
- Keys live in a Keychain access group shared by the app and the Finder extension.
- The Finder extension uses `NSFileProviderReplicatedExtension` and runs in the App Sandbox. The main app is not sandboxed, because kubeconfig credential commands must be able to run.
- Distribution is outside the App Store: Developer ID, hardened runtime, notarized.

Suggested structure:

| Part | Holds |
| --- | --- |
| `S3Core` (Swift package) | Connections, Keychain, HTTP client, certificates, S3 calls, request log |
| `KubeCore` (Swift package) | Kubeconfig parsing, Kubernetes calls, ODF discovery, Route mapping |
| `PreviewCore` (Swift package) | File type detection, formatting, colours, folding, CSV, archives. Knows nothing about S3. |
| `FinderCore` (Swift package) | What Finder knows: a small database, finding changes, carrying out edits. Knows nothing about File Provider. |
| `ODF S3` (app) | Windows, sheets, Settings, previews |
| `ODF S3 Lab` (app, `Lab/`) | An experiment, see "ODF S3 Lab" below |
| `S3Finder` (extension) | File Provider extension, using `S3Core` and `FinderCore` only |
| `S3FinderUI` (extension) | Opens the app when the user clicks the button of an error in Finder |

The four cores are modules of one package, `Core`, so the AWS SDK is built once.

| Command | Does |
| --- | --- |
| `Scripts/build.sh` | Generates the Xcode project and builds the app |
| `Scripts/build.sh lab` | Builds ODF S3 Lab, the experiment with another look |
| `Scripts/demo.sh` | Runs the app against a stand-in S3 server and OpenShift API with made-up data, without the Keychain |
| `Scripts/check-copy.py` | Checks the text in the app against the rules below |
| `Scripts/check-finder.sh` | Checks a location in Finder with the real system and a stand-in server. Uses the Keychain, and removes what it adds. Build first. |
| `cd Core && swift test` | Unit tests |
| `Core/Scripts/check-browse.sh`, `check-discovery.sh`, `check-local.sh` | Checks against local servers. Run `swift build` in `Core` first. |
| `Core/.build/debug/Checks discover KUBECONFIG CONTEXT` | Discovery on a real cluster, reading only the agreed Secret |
| `Core/.build/debug/Checks s3 KUBECONFIG CONTEXT` | Checks against the agreed test bucket |

## Text in the app

This applies to every text a user can see: labels, messages, errors, help tags, accessibility labels, dialogs and drawn screens. It also applies to user documentation.

- Write in ASD-STE100 Simplified Technical English. Use short sentences (at most 20 words), the active voice, and one word for one meaning.
- Use only the simple present, the simple past, the simple future and the imperative. Write "Your login expired", not "has expired".
- Do not use contractions. Write "cannot" and "did not".
- Do not use "may", "might", "could", "should" or "please". Write "can", "must" or "It is possible that".
- Use technical names as they are: bucket, kubeconfig, Route, claim, certificate.
- Exception: a label for work in progress can use the -ing form, as macOS does. Example: "Uploading 12 files".
- Readability of all texts together: Flesch reading ease at least 60, Flesch–Kincaid grade at most 8. One text of ten or more words: grade at most 10, with technical names not counted as difficult.
- Run `Scripts/check-copy.py` after each change to a text. It must pass before a commit. It does not contain the STE dictionary, so also read the text yourself.

The wording in `docs/screens/source/` is older than this rule. Where they differ, this rule wins.

## Look and feel

The screens define layout, content and wording, not styling. Use native macOS controls, SF Symbols, system fonts and the user's accent color. Support light and dark mode, the keyboard and VoiceOver.

Upload, overwrite, delete, tags, progress and folder download are drawn in `docs/screens/22-change-data.html`. Show a proposal before you build a screen that is not drawn.

## ODF S3 Lab

An experiment that the user asked for on 24 December 2026: the main window in the style of the OpenShift console (PatternFly), mixed with native macOS. In the end, one of the two apps stays.

- `Lab/` holds its own copies of the views that differ. All other files come from `App/`, so a change there changes both apps. Do not change `App/` for the Lab. Copy the file into `Lab/` and exclude the original in `project.yml`.
- `Lab/Theme.swift` holds the colours, fonts and buttons. The rule about system fonts and native styling does not apply in `Lab/`. The other rules do.
- Bundle ID: `net.jovanovich.odf-s3-lab`. It uses the same connections in the Keychain as the app, and has its own settings.
- It never touches the Finder location.
- No Red Hat or OpenShift logos. They are trademarks.

## Safety rules for development

- **Clusters are read-only.** Only `get`, `list` and `auth can-i`. Never create, change or delete anything on a cluster.
- **Never print secret values**, tokens or keys, in output, logs, tests or commits. Show key names only.
- **Upload and delete only in a test bucket the user has named.** If no test bucket has been named, ask.
- **Don't touch the installed `/Applications/S3.app`.** It is a different app, S3 Files (`dk.andersborum.s3`).
- Don't commit kubeconfigs, signing files or provisioning profiles.

## Milestones

Stop after each one, show what works, and wait for the user before starting the next.

0. **Three checks.** Small and throwaway if needed, to prove the risky parts:
   1. List, upload and delete in a test bucket on MCG, and on RGW if a test bucket exists there.
   2. Read a kubeconfig and call the API with a token, a client certificate and a credential command.
   3. Show one bucket in Finder, read-only, with the app closed.
1. **Browse.** Manual connections, object list, preview, download, request log, certificate warnings, and the error, empty and loading states.
2. **Connect to OpenShift.** Kubeconfig contexts, several clusters, MCG and RGW discovery, Route mapping, permission errors.
3. **Change data.** Upload, delete and tags, asking before a delete or an overwrite.
4. **Join Finder.** Read-only first, then writing.

Write unit tests for kubeconfig parsing, Route mapping, certificate decisions and file type detection. They need no cluster.

## Agreed with the user

- App name: **ODF S3**. There is no separate development build.
- Bundle IDs: `net.jovanovich.odf-s3`, and `net.jovanovich.odf-s3.finder` for the Finder extension. The error button in Finder needs a third, `net.jovanovich.odf-s3.finder-ui`. Lowercase kebab-case.
- Apple Developer team: `YL894YQUZQ`.
- Downloads save the bytes exactly as S3 stores them, also for objects with `Content-Encoding: gzip`. `URLSession` always unpacks those, so `RawTransport` reads them with the same certificate rules. Only previews unpack.
- Finder has one location, "ODF S3": cluster, then bucket, then folders. All saved buckets are in it, and changes are on. Connections added by hand are in "Other".
- Finder asks before a delete. The delete warning of macOS stays on too.
- Finder accepts only certificates that the user marked "Always trust", because nobody can be asked there.
- A connection that opens several buckets shows them as the first level of the object list.
- Git: local only, commits on `master`. There is no remote yet.
