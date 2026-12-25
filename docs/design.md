# ODF S3, an S3 browser for macOS: design

Dec 24, 2026 · Milan Jovanovic

ODF S3 is a native Mac app that browses any S3 server. With a kubeconfig, it also sets up its own connections to OpenShift Data Foundation (ODF). It works the same way for every user. Kubernetes and S3 permissions decide what each person can do, and the app explains what they cannot do.

## Scope

With version 1, a user only needs a kubeconfig. They can then use each ODF bucket that they have access to. They do not copy a key by hand. The app works equally well with S3 servers outside OpenShift.

**In version 1**

- Manual connections to any S3 server: endpoint, region, keys, path-style or virtual-hosted addressing
- Several OpenShift clusters at once, from kubeconfig files
- Discovery on each cluster: Multicloud Object Gateway (MCG), Ceph RGW and object bucket claims (OBCs)
- Browse, filter by prefix, inspect metadata and download
- Preview files with the space bar, as in Finder
- Show the saved buckets in Finder, under Locations
- Upload, delete and edit tags
- See the size and age of a bucket, search in objects, compare folders, see old versions and follow a folder
- Let AI assistants on this Mac read the buckets that the user selects
- Open a bucket by name when the key cannot list buckets
- Designed error, empty and loading states on every screen
- Warnings for self-signed, expired and mismatched certificates, with the option to accept them
- A request log of every S3 call

**Not in version 1**

- Changing anything on a cluster, including creating bucket claims
- Sharing connections as files
- Bucket policy and lifecycle views
- A list of the workloads that use a bucket, and queries on data files
- Importing a certificate authority inside the app; one added to the macOS Keychain works
- Windows and Linux

## Architecture

Every connection is an endpoint, keys and settings, saved in the macOS Keychain. It works the same way if the user typed it or if the app found it on a cluster. The app uses OpenShift only to find connections and refresh their keys. It never changes anything there.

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

It is written in Swift with SwiftUI and the AWS SDK for Swift. It calls the Kubernetes API directly, so the user does not need `oc`.

It is built with the macOS 27 SDK and needs macOS 27, so it runs on Apple silicon Macs only. There is no support for older versions.

## OpenShift connection

The OpenShift integration finds the S3 buckets configured on ODF and fetches their connection details. After that, each one is an ordinary S3 connection and works without the cluster login. The user gives the app a kubeconfig, picks one or more contexts and chooses what to add.

### Several clusters

- The user can add any number of clusters, from one kubeconfig with several contexts or from several files. All of them can be open at once.
- Clusters are independent. Expired credentials or an unreachable API affect only discovery and refresh on that cluster. Buckets already added keep working.
- The user can rename a cluster, discover again or remove it. This changes neither the kubeconfig nor the cluster. The app asks if it must keep the connections that it found.
- The window always shows which cluster a bucket belongs to, because the same names often exist on test and production.
- Two contexts for the same API URL and user become one cluster.

### Adding a cluster

1. **Choose a kubeconfig.** The app suggests `~/.kube/config` and accepts any other file. It shows each context with its API URL and user.
   
   The user can also choose a folder. The app then looks in it and its subfolders. It knows a kubeconfig by its contents, so the name of the file is not important. It checks if a file is text, then if it is YAML, then if it is a kubeconfig.

   It shows which file each context is in. If several files hold the same login, it shows only the newest.
2. **Connect.** The app uses the context’s token, client certificate or credential command, and the certificate authority the file names. It asks before running a credential command for the first time.
3. **Check for ODF.** Look for the NooBaa resource in `openshift-storage`.
4. **Discover.** Read each source in the table below. If the user cannot list claims across the cluster, look in the projects they can open. A source that they cannot read stays in the list with the missing permission.
5. **Choose.** Show the results and let the user pick what to add.
6. **Save.** Each chosen connection is saved with its endpoint and keys. If the keys change later, **Refresh from cluster** fetches the new ones.

The app remembers where the kubeconfig is, not what is in it. It never edits the file, and reads it again when it changes. If a token expired, the user runs `oc login` in a terminal. If this updates the same file, the app can discover and refresh again.

| Source | Where the credentials are | What it opens |
| --- | --- | --- |
| MCG account | Secret `noobaa-admin` | All MCG buckets |
| MCG claim | Secret named after the claim | One bucket |
| RGW claim | Secret named after the claim | One bucket |
| RGW user | Secret of a `CephObjectStoreUser` | That user’s buckets |

### Choosing the endpoint

The app saves the external Route as the endpoint, over HTTPS.

- A claim’s ConfigMap names a host in the cluster, for example `s3.openshift-storage.svc`. A Mac cannot reach it. The app replaces it with the matching Route.
- The `S3-ENDPOINTS` column of `oc get noobaa` shows a node IP and port. The app ignores it.
- ODF 4.20 and later [can disable external MCG routes](https://docs.redhat.com/en/documentation/red_hat_openshift_data_foundation/4.20/html/4.20_release_notes/enhancements). The app then lists the buckets and says that S3 is not available outside the cluster. The user can enter another endpoint.

### Reference cluster

A read-only check of a real cluster with ODF 4.22 supports this design.

- The MCG and RGW Routes answered from a Mac with valid TLS.
- The cluster uses built-in OAuth, so tokens from `oc login` expire and the user must log in again.
- All claims use MCG and name the in-cluster host.
- Most claims are in `openshift-storage`, where ordinary developers usually cannot read secrets.

## Main window

The window opens with only two parts: the sidebar and the object list. The inspector and request log are hidden until the user opens them, and all configuration is in Settings.

- **Sidebar.** Connections grouped by cluster, with manual ones under Other. In each cluster, a connection that opens all buckets is first. A **+** button at the bottom adds an OpenShift cluster or an S3 connection.
- **Top of the page.** The path, and below it the name of the open bucket or folder with its server. View, Download and Upload are beside the name. Below it, a bucket has the tabs Objects, Overview and Versions.
- **Toolbar.** Filter, and buttons for the inspector and request log.
- **View.** Icons, List, Columns and Gallery, as in Finder. The user changes it at the top of the page or in the View menu. Cmd+1 to Cmd+4 do the same. The app remembers the choice.
- **Columns, Gallery and Icons.** Columns opens each folder beside the one before it and shows the details of a selected object last. Gallery shows a large preview above a strip of objects. Icons show the file type, not the contents. For a thumbnail, the app must download each object in view.
- **Right-click menu.** Preview, Download, Copy key, Copy S3 URI, Edit tags and Delete. A folder also has Search, Compare and Follow. Two selected objects have Compare.
- **Object list.** Folders come from key prefixes. Pages load as the user scrolls, so a bucket with millions of keys opens as fast as a small one.
- **Inspector.** Metadata, size, ETag, storage class and a small preview.
- **Request log.** Operation, status, duration and error for each call, with a **Copy as AWS CLI** action that leaves the keys out. It also shows if the app or an assistant sent the request.

A new connection opens as a sheet over the main window. For a manual one, this is a form. For a cluster, the user picks contexts and then buckets.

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

### Overview, search, compare, versions and follow

These parts show more than one folder at a time. They are drawn in `docs/screens/24-insights.html`. Nothing here runs until the user asks for it.

- **Overview.** The app lists the full bucket. Then it shows the size, the number of objects, the newest object and the unfinished uploads. A map shows which folders use the space. If a bucket got new objects each day and then none, the app says so. The app keeps the result until the user quits.
- **Search in objects.** Cmd+Shift+F looks for a text in all text files of a folder, also in gzip files. The app asks before it reads more than 1 GB. It stops after 1,000 matches. A click opens the preview at that line.
- **Compare.** The app compares two folders, also on two servers. It uses the size and then the ETag, and says “Not sure” if they do not show the result. For two text files, it shows the lines that differ.
- **Copy missing objects.** This is part of Compare. The data goes through this Mac. The app asks first and never replaces an object. It does not copy tags.
- **Versions.** For a bucket that keeps old versions, a slider shows the folder at an earlier time. The user can download or restore an old version. A restore stores it again as the newest one. If versioning is suspended, a restore can lose data, so the app does not offer it.
- **Follow.** The app looks at a folder each 30 seconds while it is open. It marks new objects and shows a macOS notification. It follows folders with at most 10,000 objects. After the user quits, it follows nothing.

## Finder integration

Finder shows all saved buckets in one location named ODF S3. The files open in any Mac app. One switch in Settings hides the location.

- **Layout.** The first level lists the clusters, and each cluster lists its buckets as folders. So two buckets with the same name stay apart. Connections added by hand are in a folder named "Other". A connection that opens several buckets is a folder that holds them. Files can go only into a bucket.
- **On demand.** Files show a cloud icon and download when the user opens them. Pressing Space uses the normal Finder preview. macOS removes old copies when the disk fills up.
- **Changes.** Finder can change what the keys can change, as the app can. Finder asks before a delete, because S3 has no Trash. It does not ask before a move or a new name.
- **Right-click menu.** Show in app, Copy S3 URI and Refresh.
- **Fresh listings.** S3 sends the app no change notices. Open folders are checked regularly, and Refresh checks at once.
- **Renaming.** S3 has no rename, so renaming a folder copies and deletes every object in it. The app refuses this above 1,000 objects. The same limit applies to deleting a folder in Finder.
- **Conflicts.** Finder never replaces or deletes a version that the user did not see. If an object changed on the server at the same time, both versions stay. The user’s file gets "(conflict)" in its name.
- **Errors.** Finder shows rejected keys and missing permissions, with a button. The button opens the app at the correct error screen. In Finder, macOS shows this button for all of ODF S3 and names it "Sign In…". The other buckets keep working.

### How it is built

For this, macOS has the [File Provider extension](https://developer.apple.com/documentation/fileprovider/replicated-file-provider-extension.md), a separate process that works when the app window is closed. It reads the saved connections from a Keychain group that it shares with the app. It speaks to the S3 server directly. It never uses the kubeconfig.

Files opened through Finder stay on the Mac as local copies until macOS or the user removes them. The switch in Settings removes them.

The app and its extensions are signed with one Apple Developer account. The shared Keychain group belongs to that account. So after a move to another account the user must add the connections again.

## Assistants

An AI assistant on this Mac can list and read objects. For this, the app is also a server for the [Model Context Protocol](https://modelcontextprotocol.io) (MCP). The screens are in `docs/screens/23-assistants.html`.

- **Off at first.** The user turns it on in Settings and selects each bucket. A new bucket is never selected automatically. A change works immediately, also for an assistant that is already open.
- **Only reading.** There are four tools: list buckets, list objects, object details and read object. No tool changes anything, and no tool uses a cluster.
- **Limits.** A listing gives 200 rows for each call. A read gives 256 KB of text for each call. The app unpacks gzip text, but only the first 64 MB. The assistant cannot read objects that are not text.
- **No keys.** The app signs each request itself. The assistant gets only the answer.
- **Certificates.** As in Finder, the app cannot ask the user. So the certificate must be one that macOS trusts or that the user marked "Always trust".
- **Request log.** The app keeps the last 1,000 requests of assistants in a file on this Mac. It deletes the file when the user turns off the switch.

The assistant starts the app with the option `--mcp`. Then the app has no windows and speaks only through standard input and output. It opens no port, and it ends with the assistant.

There are two risks, and Settings shows both:

- Most assistants send what they read to their AI provider.
- Each program that the user runs can start the app in this way. It can then read the selected buckets.

The list of selected buckets is in the Keychain. Other programs can write in the shared folder of the app, so a list there is not safe.

## Settings

Settings opens with Cmd+, and holds everything the user sets once. Adding a connection is part of everyday work, so it starts in the main window. The **+** buttons in Settings open the same sheets.

| Tab | What it holds |
| --- | --- |
| General | Which panels open by default, preview download limit |
| Connections | Name, endpoint, keys, region, addressing, accepted certificate, test and remove |
| Clusters | Kubeconfig file, context, finding more buckets, remove |
| Finder | A switch that shows the buckets in Finder. Replaces the table in screen 09 |
| Assistants | A switch for AI assistants, the buckets that they can read, and the text to set them up |

## Error, empty and loading states

Every screen has a designed state for loading, nothing to show and failure. Each error says what is wrong, why, and what the user can do next.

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
| Kubeconfig missing or unreadable | The file path, and the problem: missing, blocked or not valid at a line | Choose another file |

- **Partial results stay visible.** One failed source or page never blanks the rest of the screen.
- **Each error shows at its own place.** A failed preview shows in the inspector. Dialogs are only for decisions.
- **Details are one click away.** The user can copy the S3 error code, HTTP status and request ID. Keys and tokens are never in the copy.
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

- Under 0.3 seconds, nothing changes, so fast calls do not flicker.
- After that, placeholder rows keep the layout still.
- After 5 seconds, the screen names the server that did not answer yet, and offers Cancel.
- Discovery fills in source by source. Transfers show bytes done and time left.

## Security and safety

The app has no roles of its own. It tries what the user asks, and the cluster or S3 server decides. Because some connections reach production data, it asks before anything is lost.

- **Overwrites.** Uploading over an existing object asks first and names the object. Uploads of new objects start at once. If you quit the app, it stops the transfers and removes the parts of unfinished uploads from the server.
- **Deletes.** A question names the bucket and the number of objects. It also says if the bucket keeps old versions. To delete a folder, the user types its name. To delete more than 100 selected objects, or several folders, the user types the bucket’s name. The app deletes only the objects it counted for the question.
- **Stored secrets.** All S3 keys go in the macOS Keychain, from the user or from a cluster. Only the app and its Finder extension can read them. OpenShift credentials stay in the user’s kubeconfig and are never copied.
- **Clear labels.** Each connection shows if it opens one bucket or all buckets.
- **Internal accounts hidden.** Discovery leaves out system RGW users, for example `noobaa-ceph-objectstore-user`. This one seems to own the storage behind MCG, and a change there can damage MCG buckets.
- **TLS.** Certificates that macOS or the kubeconfig trusts connect silently. Any other certificate stops the connection until the user decides, as described under Certificates.
- **Logs.** Keys, tokens and signatures are never in the request log.

### Certificates

Self-signed and expired certificates are common in labs, so the user can accept one after seeing what is wrong. The same rules cover S3 endpoints and OpenShift API servers.

| Problem | Warning | Choices |
| --- | --- | --- |
| Self-signed or unknown issuer | This Mac does not trust the certificate, with its issuer, dates and fingerprint | Cancel, Connect once, Always trust this certificate |
| Expired or not yet valid | The certificate expired on *date* | Cancel, Connect anyway |
| Issued for another host | The certificate is for *name*, not *host* | Cancel, Connect anyway |
| Not the certificate that the user accepted | The certificate is not the one accepted earlier, with both fingerprints | Cancel, Review new certificate |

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
| Key cannot list buckets | Offer “Open bucket by name” and remember it |
| Upload checksums | Add them only when necessary, because some servers reject them |
| Unsupported features | Hide the panel and say that the server does not support it |

Checksums need testing before uploads ship. The AWS SDK for Swift [adds a CRC32 to uploads by default](https://docs.aws.amazon.com/sdk-for-swift/latest/developer-guide/s3-checksums.html). The same default in boto3 [broke uploads to Ceph RGW](https://bugzilla.redhat.com/show_bug.cgi?id=2394196).

## Build order

All four steps are version 1. After each step, the app is ready to use.

1. **Browse.** Manual connections, object list, preview, download and request log, with the shared error, empty and loading components.
2. **Connect to OpenShift.** Kubeconfig contexts, several clusters, MCG and RGW discovery, Route mapping and permission errors.
3. **Change data.** Upload, delete and tags, with confirmation before a delete or overwrite.
4. **Join Finder.** Reading first, then writing. It uses the same S3 code and saved connections as the app.

## Before coding

The design holds up in Swift. The documentation, the source of the AWS SDK and a similar open project answer the main technical questions. Three short checks on a Mac remain.

| Question | Answer | Decision |
| --- | --- | --- |
| Can the AWS SDK for Swift use MCG and other servers? | Yes. Endpoint and path-style addressing are client settings. | Use the SDK |
| Will upload checksums break RGW? | They can, but `requestChecksumCalculation` turns the default off. | Send checksums only when necessary, except on AWS |
| Can the user accept one untrusted certificate? | Not with the SDK’s own HTTP client, which accepts only a certificate file inside the app. But the app can give the SDK a different HTTP client. | Write one small HTTP client that checks fingerprints, and use it for S3 and Kubernetes |
| Can a Finder extension share keys with the app and call the server itself? | Yes. [OneLake Explorer](https://ofem.debruyn.dev/file-provider/) works this way, with a shared Keychain group. | Build it the same way |
| Can we ship it outside the App Store? | Yes, signed with a Developer ID and notarized. The shared Keychain group [needs a provisioning profile](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac). | Ship outside the App Store |
| Will very large buckets scroll smoothly? | S3 returns at most 1,000 keys a page, so the list has to load as it scrolls. | Use the native AppKit table, not a SwiftUI list |

### Checks left for the first days of building

- [ ] List, upload and delete in a test bucket on MCG and on RGW
- [x] Read a kubeconfig that uses a client certificate, which is harder in Swift than a token
- [x] Show one bucket in Finder with the app closed
