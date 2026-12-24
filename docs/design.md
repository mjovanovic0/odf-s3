# ODF S3, an S3 browser for macOS: design

Dec 24, 2026 · @Milan Jovanovic

ODF S3 is a native Mac app that browses any S3 server and sets up its own connections to OpenShift Data Foundation (ODF) from a kubeconfig. It works the same way for every user: Kubernetes and S3 permissions decide what each person can do, and the app explains anything they can’t.

## Scope

Version 1 takes a user from a kubeconfig to working with any ODF bucket they have access to, without copying a key by hand. It works equally well with S3 servers that have nothing to do with OpenShift.

**In version 1**

- Manual connections to any S3 server: endpoint, region, keys, path-style or virtual-hosted addressing
- Several OpenShift clusters at once from kubeconfig files, with discovery on each of Multicloud Object Gateway (MCG) and Ceph RGW accounts and object bucket claims (OBCs)
- Browse, filter by prefix, inspect metadata and download
- Preview files with the space bar, as in Finder
- Show the saved buckets in Finder, under Locations
- Upload, delete and edit tags
- Open a bucket by name when the key may not list buckets
- Designed error, empty and loading states on every screen
- Warnings for self-signed, expired and mismatched certificates, with the option to accept them
- A request log of every S3 call

**Not in version 1**

- Changing anything on a cluster, including creating bucket claims
- Sharing connections as files
- Bucket policy and lifecycle views, and bucket comparison
- Importing a certificate authority inside the app; one added to the macOS Keychain works
- Windows and Linux

## Architecture

Every connection is an endpoint, keys and settings, saved in the macOS Keychain. It works the same way whether it was typed in or found on a cluster. OpenShift is contacted only to find connections and refresh their keys, and the app never changes anything there.

```
OpenShift clusters (one or more)
        ^  Kubernetes API: Routes, claims, ConfigMaps, Secrets
        |
OpenShift discovery      Manual entry
        |                     |
        v                     v
   Saved S3 connections (endpoint, keys, settings in the Keychain)
        |                     |
        v                     v
   App window           Finder extension
        |                     |
        v                     v
      S3 servers: MCG and RGW on ODF, AWS, MinIO, others
```

It is written in Swift with SwiftUI and the AWS SDK for Swift. It calls the Kubernetes API directly, so it doesn’t depend on `oc` being installed.

It is built with the macOS 27 SDK and needs macOS 27, so it runs on Apple silicon Macs only. There is no support for older versions.

## OpenShift connection

The OpenShift integration finds the S3 buckets configured on ODF and fetches their connection details. After that, each one is an ordinary S3 connection and works without the cluster login. The user provides a kubeconfig, picks one or more contexts and chooses what to add.

### Several clusters

- The user can add any number of clusters, from one kubeconfig with several contexts or from several files. All of them can be open at once.
- Clusters are independent. Expired credentials or an unreachable API affect only discovery and refresh on that cluster. Buckets already added keep working.
- The user can rename a cluster, discover again or remove it. Removing it changes neither the kubeconfig nor the cluster, and the app asks whether to keep the connections it found.
- The window always shows which cluster a bucket belongs to, because the same names often exist on test and production.
- Two contexts for the same API URL and user become one cluster.

### Adding a cluster

1. **Choose a kubeconfig.** The app suggests `~/.kube/config` and accepts any other file. It shows each context with its API URL and user.
   The user can also point to a folder. The app then looks through it and its subfolders and recognizes kubeconfigs by their contents, whatever their names: first whether a file is text, then whether it is YAML, then whether it is a kubeconfig. It shows which file each context is in. If several files hold the same login, only the newest is shown.
2. **Connect.** The app uses the context’s token, client certificate or credential command, and the certificate authority the file names. It asks before running a credential command for the first time.
3. **Check for ODF.** Look for the NooBaa resource in `openshift-storage`.
4. **Discover.** Read each source in the table below. If the user can’t list claims across the cluster, look in the projects they can open. A source they can’t read stays in the list with the missing permission.
5. **Choose.** Show what was found and let the user pick what to add.
6. **Save.** Each chosen connection is saved with its endpoint and keys. If the keys change later, **Refresh from cluster** fetches the new ones.

The app remembers where the kubeconfig is, not what is in it. It never edits the file, and reads it again when it changes. After an expired token, running `oc login` in a terminal is enough to discover or refresh again, provided it updates the same file.

| Source | Where the credentials are | What it opens |
| --- | --- | --- |
| MCG account | Secret `noobaa-admin` | All MCG buckets |
| MCG claim | Secret named after the claim | One bucket |
| RGW claim | Secret named after the claim | One bucket |
| RGW user | Secret of a `CephObjectStoreUser` | That user’s buckets |

### Choosing the endpoint

The app saves the external Route as the endpoint, over HTTPS.

- A claim’s ConfigMap names an in-cluster host such as `s3.openshift-storage.svc`, which a Mac can’t reach. The app replaces it with the matching Route.
- The `S3-ENDPOINTS` column of `oc get noobaa` shows a node IP and port. The app ignores it.
- ODF 4.20 and later [can disable external MCG routes](https://docs.redhat.com/fr/documentation/red_hat_openshift_data_foundation/4.20/html/4.20_release_notes/enhancements). The app then lists the buckets, says that the cluster doesn’t expose S3 externally, and lets the user enter another endpoint.

### Reference cluster

A read-only check of a real cluster with ODF 4.22 supports this design.

- The MCG and RGW Routes answered from a Mac with valid TLS.
- The cluster uses built-in OAuth, so kubeconfig tokens from `oc login` expire and need renewing.
- All claims use MCG and name the in-cluster host.
- Most claims are in `openshift-storage`, where ordinary developers normally can’t read secrets.

## Main window

The window opens with only two parts: the sidebar and the object list. The inspector and request log are hidden until the user opens them, and all configuration is in Settings.

- **Sidebar.** Connections grouped by cluster, with manual ones under Other. A **+** button at the bottom adds an OpenShift cluster or an S3 connection.
- **Top of the page.** The path, then the name of the open bucket or folder with its server, and beside it View, Download and Upload.
- **Toolbar.** Filter, and buttons for the inspector and request log.
- **View.** Icons, List, Columns and Gallery, as in Finder, from the top of the page, the View menu or Cmd+1 to Cmd+4. The app remembers the choice. Columns opens each folder beside the one before it and shows the details of a selected object last. Gallery shows a large preview above a strip of objects. Icons show the file type, not the contents, because a thumbnail would mean downloading every object in view.
- **Right-click menu.** Preview, Download, Copy key, Copy S3 URI, Edit tags and Delete.
- **Object list.** Folders come from key prefixes. Pages load as the user scrolls, so a bucket with millions of keys opens as fast as a small one.
- **Inspector.** Metadata, size, ETag, storage class and a small preview.
- **Request log.** Operation, status, duration and error for each call, with a **Copy as AWS CLI** action that leaves the keys out.

Adding a connection opens as a sheet over the main window: a form for manual ones, or the kubeconfig context picker and then the list of buckets found.

These screens and the main error, empty and loading states are drawn in `docs/screens/`, with sample data.

### File preview

Pressing Space on a selected object opens a preview, as in Finder. Space or Escape closes it, and the arrow keys move to the next object while it stays open.

| Format | Preview |
| --- | --- |
| JSON, YAML, XML, TOML | Formatted, coloured and foldable, with a switch to the raw text |
| Markdown | Rendered, with a switch to the source |
| CSV, TSV | Table |
| Logs, source code, other text | Text with line numbers and search |
| Gzip-compressed text | Unpacked, then shown as its inner format |
| Images, PDF, Office files, audio, video | The macOS Quick Look viewer |
| ZIP and TAR archives | List of files inside |
| Anything else | Type, size and the first bytes in hex |

- **Type detection.** The app uses the file extension first, then the content type, then the first bytes. The user can choose another format.
- **Large files.** Text previews read only the first 1 MB and say so. Formats that need the whole file ask before downloading more than 20 MB.
- **Broken files.** Invalid JSON or YAML opens as raw text, with the line of the first error.
- **Safety.** Previews never run scripts or load remote images. Temporary copies are deleted when the preview closes.

## Finder integration

All saved buckets appear in Finder, in one location named ODF S3, and open in any Mac app. One switch in Settings hides the location.

- **Layout.** The first level lists the clusters, and each cluster lists its buckets as folders. So two buckets with the same name stay apart. Connections added by hand are in a folder named "Other". A connection that opens several buckets is a folder that holds them. Files can go only into a bucket.
- **On demand.** Files show a cloud icon and download when opened. Pressing Space uses the normal Finder preview. macOS removes old copies when the disk fills up.
- **Changes.** Finder can change what the keys can change, as the app can. Finder asks before a delete, because S3 has no Trash. It does not ask before a move or a new name.
- **Right-click menu.** Show in app, Copy S3 URI and Refresh.
- **Fresh listings.** S3 sends the app no change notices. Open folders are checked regularly, and Refresh checks at once.
- **Renaming.** S3 has no rename, so renaming a folder copies and deletes every object in it. The app refuses this above 1,000 objects. The same limit applies to deleting a folder in Finder.
- **Conflicts.** Finder never replaces or deletes a version that the user did not see. If an object changed on the server meanwhile, both versions stay, and the user’s file gets "(conflict)" in its name.
- **Errors.** Rejected keys and missing permissions show in Finder with a button that opens the app at the matching error screen. macOS shows this button for all of ODF S3 and names it "Sign In…". The other buckets keep working.

### How it is built

macOS provides this through a [File Provider extension](https://developer.apple.com/documentation/fileprovider/replicated-file-provider-extension.md), a separate process that works when the app window is closed. It reads the saved connections from a Keychain group shared with the app and talks to the S3 server directly. It never uses the kubeconfig.

Files opened through Finder stay on the Mac as local copies until macOS or the user removes them. The switch in Settings removes them.

The app and its extension are signed with Milan’s own Apple Developer account. The shared Keychain group is tied to that account, so moving to another account later would mean adding the connections again.

### Reference app

S3 Files (`S3.app` 2026.48) works this way on macOS 15.2 and later. It ships a File Provider extension, a second extension for its Finder menu actions, a share extension, a widget and a background login item. It offers actions such as Browse, Copy Link and Request Upload. This app adds OpenShift discovery, several clusters and a request log.

This app is meant to replace S3 Files. It is called ODF S3, so that both can be installed and appear separately in Finder.

## Settings

Settings opens with Cmd+, and holds everything the user sets once. Adding a connection is part of everyday work, so it starts in the main window. The **+** buttons in Settings open the same sheets.

| Tab | What it holds |
| --- | --- |
| General | Which panels open by default, preview download limit |
| Connections | Name, endpoint, keys, region, addressing, accepted certificate, test and remove |
| Clusters | Kubeconfig file, context, finding more buckets, remove |
| Finder | Whether the buckets appear in Finder. Replaces the table in screen 09 |

## Error, empty and loading states

Every screen has a designed state for loading, nothing to show and failure. Each error says what happened, why, and what the user can do next.

### Errors

| Situation | What the user sees | Action offered |
| --- | --- | --- |
| Kubernetes refuses a secret | You cannot read secrets in *project*, with the exact permission missing | Copy request for an administrator, Try again |
| Kubernetes refuses to list claims | You cannot list claims in *project* | Choose another project |
| Kubeconfig credentials expired | Your login for *cluster* expired | Copy the login command, Reload kubeconfig |
| ODF not found | *Cluster* has no OpenShift Data Foundation | Add a manual connection |
| No Route to the S3 service | *Cluster* does not make S3 available outside the cluster | Enter another endpoint |
| Server unreachable | Cannot reach *host*, with the cause: DNS, refused or timed out | Try again, Edit connection |
| Certificate not trusted, expired or changed | This Mac does not trust the certificate for *host*, with the reason | Accept or cancel, as described under Certificates |
| S3 rejects the keys | The server did not accept these keys | Refresh from cluster, or Edit keys |
| Clock differs too much | This Mac’s clock does not match the server’s | Open Date & Time settings |
| S3 denies one action | These keys cannot *action* in *bucket* | Open bucket by name, for listing |
| Upload or delete partly fails | *n* of *total* failed, listed by key | Retry failed items |
| Kubeconfig missing or unreadable | The file path, and whether it is missing, blocked or invalid at a given line | Choose another file |

- **Partial results stay visible.** One failed source or page never blanks the rest of the screen.
- **Errors appear where they happened.** A failed preview shows in the inspector. Dialogs are kept for decisions.
- **Details are one click away.** S3 error code, HTTP status and request ID can be copied, never with keys or tokens.
- **Retries are quiet and limited.** Throttling and dropped connections are retried automatically. Permission errors are not.

### Empty

Each empty screen says which kind of empty it is and offers the next step.

- **No connections:** Add OpenShift cluster, or New S3 connection
- **No claims found:** Choose another cluster, or New S3 connection
- **Empty bucket:** Upload files
- **No match for the prefix:** Clear prefix
- **Nothing selected:** a short hint in the inspector

An empty bucket and a denied listing never look alike.

### Loading

- Under 0.3 seconds, nothing changes, so fast calls don’t flicker.
- After that, placeholder rows keep the layout still.
- After 5 seconds, the screen names what it is waiting for and offers Cancel.
- Discovery fills in source by source. Transfers show bytes done and time left.

## Security and safety

The app has no roles of its own. It tries what the user asks, and the cluster or S3 server decides. Because some connections reach production data, it asks before anything is lost.

- **Overwrites.** Uploading over an existing object asks first and names the object. Uploads of new objects start at once. If you quit the app, it stops the transfers and removes the parts of unfinished uploads from the server.
- **Deletes.** A confirmation names the bucket and object count, and says whether versioning allows recovery. To delete a folder, the user types its name. To delete more than 100 selected objects, or several folders, the user types the bucket’s name. The app deletes only the objects it counted for the question.
- **Stored secrets.** All S3 keys go in the macOS Keychain, whether typed in or found on a cluster. Only the app and its Finder extension can read them. OpenShift credentials stay in the user’s kubeconfig and are never copied.
- **Clear labels.** Each connection shows whether it opens one bucket or all buckets.
- **Internal accounts hidden.** Discovery leaves out system RGW users such as `noobaa-ceph-objectstore-user`. It appears to own MCG’s backing storage, where a change could corrupt MCG buckets.
- **TLS.** Certificates that macOS or the kubeconfig trusts connect silently. Any other certificate stops the connection until the user decides, as described under Certificates.
- **Logs.** Keys, tokens and signatures never appear in the request log.

### Certificates

Self-signed and expired certificates are common in labs, so the user can accept one after seeing what is wrong. The same rules cover S3 endpoints and OpenShift API servers.

| Problem | Warning | Choices |
| --- | --- | --- |
| Self-signed or unknown issuer | This Mac doesn’t trust the certificate, with its issuer, dates and fingerprint | Cancel, Connect once, Always trust this certificate |
| Expired or not yet valid | The certificate expired on *date* | Cancel, Connect anyway |
| Issued for another host | The certificate is for *name*, not *host* | Cancel, Connect anyway |
| Changed since it was accepted | The certificate is not the one accepted earlier, with both fingerprints | Cancel, Review new certificate |

- No request, and so no key or token, is sent until the user decides.
- Acceptance covers one certificate on one host, identified by its SHA-256 fingerprint. It never turns verification off for the whole connection.
- **Connect once** and **Connect anyway** last until the app quits.
- A connection using an accepted certificate shows a warning mark. The user can withdraw acceptance in its settings.
- If a kubeconfig sets `insecure-skip-tls-verify`, the app still shows the warning the first time.

## S3 compatibility

Servers differ enough that each connection keeps its own compatibility settings, with defaults that suit ODF.

| Difference | Handling |
| --- | --- |
| Bucket in the path or in the hostname | Path-style by default for custom endpoints, virtual-hosted for AWS |
| Key may not list buckets | Offer “Open bucket by name” and remember it |
| Upload checksums | Add them only when required, for servers that reject them |
| Unsupported features | Hide the panel and say the server doesn’t support it |

Checksums need testing before uploads ship. The AWS SDK for Swift [adds a CRC32 to uploads by default](https://docs.aws.amazon.com/zh_cn/sdk-for-swift/latest/developer-guide/s3-checksums.html), and the same default in boto3 [broke uploads to Ceph RGW](https://bugzilla.redhat.com/show_bug.cgi?id=2394196).

## Build order

All four steps are version 1. Each leaves an app that can be used while the next is built.

1. **Browse.** Manual connections, object list, preview, download and request log, with the shared error, empty and loading components.
2. **Connect to OpenShift.** Kubeconfig contexts, several clusters, MCG and RGW discovery, Route mapping and permission errors.
3. **Change data.** Upload, delete and tags, with confirmation before a delete or overwrite.
4. **Join Finder.** Reading first, then writing. It uses the same S3 code and saved connections as the app.

## Before coding

The design holds up in Swift. Documentation, the AWS SDK source code and a comparable open project answer the main technical questions, and three short checks on a Mac remain.

| Question | Answer | Decision |
| --- | --- | --- |
| Can the AWS SDK for Swift use MCG and other servers? | Yes. Endpoint and path-style addressing are client settings. | Use the SDK |
| Will upload checksums break RGW? | They can, but `requestChecksumCalculation` turns the default off. | Send checksums only when required, except on AWS |
| Can the user accept one untrusted certificate? | Not with the SDK’s own HTTP client, which accepts only a certificate file shipped inside the app. The SDK does allow a different HTTP client. | Write one small HTTP client that checks fingerprints, and use it for S3 and Kubernetes |
| Can a Finder extension share keys with the app and call the server itself? | Yes. [OneLake Explorer](https://ofem.debruyn.dev/file-provider/) works this way, with a shared Keychain group. | Build it the same way |
| Can it be shipped outside the App Store? | Yes, signed with a Developer ID and notarized. The shared Keychain group [needs a provisioning profile](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac). | Ship outside the App Store |
| Will very large buckets scroll smoothly? | S3 returns at most 1,000 keys a page, so the list has to load as it scrolls. | Use the native AppKit table, not a SwiftUI list |

### Checks left for the first days of building

- [ ] List, upload and delete in a test bucket on MCG and on RGW
- [x] Read a kubeconfig that uses a client certificate, which is harder in Swift than a token
- [x] Show one bucket in Finder with the app closed
