# ODF S3

A native macOS app for S3. It works with any S3 server and shows your buckets in Finder. It can also find the buckets on OpenShift Data Foundation (ODF) for you.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/main-dark.png">
  <img alt="The main window of ODF S3, with connections, objects, details and the request log" src="docs/images/main-light.png">
</picture>

## What it does

- **Any S3 server.** It works with ODF, MinIO, AWS and other S3 servers. You enter an endpoint and keys.
- **OpenShift.** Give the app a kubeconfig, or a folder that contains some. The app finds the buckets on each cluster and gets their keys. You do not copy keys by hand.
- **Finder.** Your buckets are in the Finder sidebar, under Locations. Each cluster is a folder with its buckets in it. This also works when the app is closed.
- **Preview.** Press Space to see an object. The app formats JSON, YAML, XML, TOML, Markdown and CSV. It also shows logs, images, PDF files and the contents of archives.
- **Changes.** Upload, download, delete and edit tags. The app asks before it deletes or replaces an object.
- **Overview.** See the size of a bucket, and a map of the folders that use the space.
- **Search.** Find a text in all files of a folder, also in `.gz` logs.
- **Compare.** See the differences between two folders, also on two servers. Copy the objects that are missing.
- **Versions.** See a folder as it was at an earlier time, and restore old versions.
- **Follow.** Get a notification when a folder has new objects.
- **AI assistants.** Claude Code and other assistants can read the buckets that you select. This is off until you turn it on.
- **Request log.** See each S3 request, and copy it as an AWS CLI command without the keys.

![The preview window with a formatted YAML file](docs/images/preview.png)

![The overview of a bucket, with its size and a map of its folders](docs/images/overview.png)

## Safety

- The app only reads from a cluster. It never creates, changes or deletes anything there.
- S3 keys are in the macOS Keychain. Cluster logins stay in your kubeconfig.
- If a certificate is not trusted, the app sends nothing until you decide.
- AI assistants can only read, and they do not get your keys. Most of them send what they read to their AI provider.
- Changes in Finder also change S3. S3 has no Trash, so Finder asks before a delete.

## Status

Version 0.1. There is no download yet, so you must build the app.

These parts have no test on a real server yet: Ceph RGW, AWS, and cluster accounts with few permissions.

## Requirements

- A Mac with Apple silicon and macOS 27
- Xcode with the macOS 27 SDK
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- An Apple Developer account. The app and its Finder extension share a Keychain group. For this, macOS needs a signed app.

## Build

1. Clone the repository.

   ```sh
   git clone https://github.com/mjovanovic0/odf-s3.git
   cd odf-s3
   ```

2. Use your own team and identifiers. Replace `YOURTEAMID` and `com.example` in these commands.

   ```sh
   sed -i '' 's/YL894YQUZQ/YOURTEAMID/' project.yml
   git grep -lz 'net\.jovanovich' | xargs -0 sed -i '' 's/net\.jovanovich/com.example/g'
   ```

3. Build and open the app.

   ```sh
   Scripts/build.sh
   open "build/DerivedData/Build/Products/Debug/ODF S3.app"
   ```

To look at the app without a server, run `Scripts/demo.sh`. It uses made-up data and does not touch your Keychain.

## Start

1. Click **+** at the bottom of the sidebar.
2. Select **Add OpenShift cluster** or **New S3 connection**.
3. For a cluster, choose a kubeconfig and its contexts. Then choose the buckets to add.

To hide the buckets in Finder, open Settings and select **Finder**.

## Use an AI assistant

1. Open Settings and select **Assistants**.
2. Turn on the switch, and select the buckets.
3. Click **Copy command for Claude Code** and paste it in Terminal. For other apps, click **Copy settings for other apps**.

Each program on your Mac can read the selected buckets in this way. Select only the buckets that you need.

## Documentation

- [Design](docs/design.md): what the app does and why
- [Contributing](CONTRIBUTING.md): structure, tests and rules
- [Changelog](CHANGELOG.md)
- [Security](SECURITY.md): how to report a problem

## License

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for the parts that other people made.

This project is not a product of Red Hat, and Red Hat does not support it. Red Hat, OpenShift and Ceph are trademarks of Red Hat, Inc. macOS and Finder are trademarks of Apple Inc.
