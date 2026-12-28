# Changelog

## Unreleased

- `build` signs RPM files with the DNF repository's `signing_key` when
  `NATIVE_PACKAGES_GPG_KEY` holds it, and checks each signature. The reusable
  `package.yml` workflow passes the key it already has, so a file downloaded
  from the release is signed as well. `gpgcheck=1` follows by itself once
  every RPM a repository offers is signed. A configuration with its own
  `rpm.signature` is left alone, and without the key nothing changes.

- Publishing an RPM again that differs only in its signature keeps the
  published file. It was refused as different contents.

## 0.17.0

- A prerelease builds from the same configuration as stable releases. It
  builds the formats prereleases are built as (DEB, RPM, AppImage, DMG, Inno
  Setup and MSI, and Arch packages with `pacman.beta: true`), leaves a
  target's other formats and every recipe in `templates` to stable
  releases, and says what it left out. Before, `build` refused a prerelease
  from a configuration with other formats or recipes, so an app needed a
  second configuration file for it.

- `aggregate --finalize-recipes` finalizes a deferred prerelease build,
  writing its release metadata and no recipe, so it can be published. It
  was refused before.

- `verify` and `publish` refuse a prerelease build that holds a recipe or a
  format prereleases are not built as.

## 0.16.1

- 0.16.0 again, published to RubyGems: a test of the DNF beta channel
  counted the source RPMs that createrepo_c names in its metadata, failed,
  and stopped the 0.16.0 gem from publishing. No code changed.

## 0.16.0

- `flatpak.startup_wm_class` sets the desktop entry's `StartupWMClass` in
  the Flatpak, for apps whose window reports a different class inside the
  sandbox, such as the app ID, so docks match the window to the app.

- APT, DNF and pacman repositories can offer a beta channel: set `beta: true`
  on `apt`, `dnf` or `pacman`. A prerelease publishes to the beta channel
  alone, and a stable release to stable and then beta, so beta always offers
  the newest release and stable the newest stable one. The beta channel is a
  repository of its own in the `beta/` folder of the stable one, with its own
  lock in a bucket, signed with the same key and named `NAME-beta`, and
  `publish` prints its setup lines. Without `beta: true`, prereleases still
  never reach a hosted repository, and the stable channel refuses a
  prerelease package whoever publishes it.

- Prereleases may build Arch packages when `pacman.beta` is `true`. Their
  pkgver keeps the prerelease, as `1.2.3beta.1`, which pacman sorts before
  `1.2.3`; nFPM dropped it, writing `1.2.3`.

- The reusable `package.yml` workflow publishes a prerelease to the hosted
  repositories with `beta: true`, into their beta channels.

- A DNF repository's metadata lists only the packages in `packages/`.
  Earlier versions index every RPM under the directory, so in a repository
  several apps share, every app must use 0.16.0 or later before one
  publishes a beta.

## 0.15.0

- A Flatpak repository can live in an S3-compatible bucket, as APT, DNF and
  pacman repositories can: set `flatpak.repository.bucket`. Several apps
  publish into one shared OSTree repository, each from its own release,
  under the bucket's lock. A release downloads only the repository's
  metadata, imports its bundles, signs the commits and summary, and uploads
  the new objects and deltas before the refs and summary that point at
  them, so publishing one app never drops another's refs or objects.
  Objects are never deleted from the bucket; static deltas to replaced
  commits are deleted a release later. The summary, refs, `config`,
  `.flatpakrepo` and `.flatpakref` are served with `max-age=60`, objects,
  deltas and summaries as immutable.

- `flatpak.repository.name` names the repository: its `.flatpakrepo` file
  and the remote name in each app's `.flatpakref`, so apps sharing a
  repository share one `.flatpakrepo`. It defaults to the package name, as
  before. `publish --to flatpak` now prints the `flatpak remote-add` and
  `flatpak install` lines.

- The reusable `package.yml` workflow publishes a Flatpak repository with a
  `bucket` together with the APT, DNF and pacman ones, and installs
  `flatpak` and `ostree` for it.

## 0.14.3 (2026-12-06)

- A pacman database lists only the newest version of each package. It listed
  every version `keep` holds, and pacman reads the first entry it finds, so
  it offered the older version and warned "database is inconsistent: version
  mismatch". The older package files stay in the repository for downgrades.

## 0.14.2 (2026-12-06)

- RPMs depend on the shared libraries a binary links by their soname
  capability, such as `libgcc_s.so.1()(64bit)`, as rpm's own dependency
  generator does, instead of Fedora's package names. Fedora and openSUSE both
  provide these, so an RPM that needed `libgcc` now installs on openSUSE,
  where that package is called `libgcc_s1`. DEB dependencies are unchanged.

## 0.14.1 (2026-12-05)

- Publish a package's first version into an empty repository, such as the AUR
  repository of a package that was never published: native-packages starts
  the configured branch with the package's files as its first commit, where
  cloning used to fail with "Remote branch master not found". `status`
  reports such a destination as "not published yet".

- The reusable `package.yml` workflow no longer runs the AUR and Homebrew
  steps for a prerelease, which `publish` refuses: a prerelease only gets its
  release assets. Before, a prerelease built with a configuration that has no
  AUR repository failed with "unknown target: aur".

- The reusable `package.yml` workflow publishes hosted APT, DNF and pacman
  repositories that have a `bucket`, right after attaching the release assets,
  when the repository variable `PUBLISH_HOSTED` is `true` and the version is
  not a prerelease. It takes `NATIVE_PACKAGES_GPG_KEY`,
  `NATIVE_PACKAGES_GPG_PASSPHRASE`, `AWS_ACCESS_KEY_ID` and
  `AWS_SECRET_ACCESS_KEY` as optional secrets, installs `createrepo_c` for
  DNF, and caches each repository's working `directory`.

## 0.14.0 (2026-12-05)

- Publish hosted APT, DNF and pacman repositories straight into an
  S3-compatible bucket, such as Cloudflare R2 or Amazon S3, with a `bucket`
  section (endpoint, name, prefix, region, lock_timeout) and the credentials
  in `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`. `publish` takes a lock
  in the bucket, so several apps can release into one repository at once,
  copies the repository into a working directory, publishes there, uploads
  packages before the indexes that list them, with long-lived cache headers
  for packages and short ones for indexes, and deletes pruned files last. A
  package already uploaded, even one deleted since, can only be published
  again unchanged. Requests are signed with AWS Signature Version 4 by
  native-packages itself, without new dependencies.

- The install instructions printed after publishing name the packages just
  published.

## 0.13.0 (2026-12-05)

- Publish a signed pacman repository for Arch Linux with
  `publish --to pacman`. A `pacman` section takes the same fields as `apt`,
  plus the repository's `name` in `pacman.conf`. The build's Arch packages go
  into a directory per architecture, each signed beside itself, and
  native-packages writes and signs the `.db` and `.files` databases itself,
  as `repo-add` would, with real files instead of links so static hosts can
  serve them.

- Document that several apps can share one hosted repository: the APT, DNF
  and pacman indexes list every package in the directory, whichever app
  published it.

- Name a hosted APT or DNF repository with `name`, as for pacman, so that
  apps sharing one repository write one `NAME.sources`, `NAME.repo` and public
  key rather than one each. It defaults to the package name, as before, and
  also sets APT's `Origin` and `Label`.

## 0.12.0 (2026-11-04)

- Add the `flatpak` format for Linux binary targets. A top-level `flatpak`
  section (app ID, runtime, command, `finish_args`, optional metainfo) turns
  the package's contents into a single-file `.flatpak` bundle with
  `flatpak build-finish`, `build-export` and `build-bundle`, without
  flatpak-builder, an SDK or the network. The desktop entry and icon are
  renamed after the app ID, and `build.json` records the OSTree commit, which
  the same inputs reproduce. native-packages does not write or submit
  Flathub manifests.

- Add the `snap` format for Linux binary targets. A top-level `snap`
  section (base, confinement, grade, apps with their plugs and desktop
  entries, icon) turns the package's contents into a `.snap` with a
  generated `meta/snap.yaml`, packed with mksquashfs as `snap pack` does,
  without snapcraft, LXD or the network. `publish --to snapcraft` uploads
  the build's snaps with `snapcraft upload --release` to
  `snap.store.channels`, using `SNAPCRAFT_STORE_CREDENTIALS`.

- Publish a signed APT repository with `publish --to apt`. An `apt` section
  names the directory to write (such as a GitHub Pages checkout), the URL it
  is served at, the signing key's fingerprint and how many versions to keep.
  The build's DEB packages go into `pool/`, and native-packages writes
  `dists/` (`Packages`, `Release`, `InRelease`, `Release.gpg`) itself,
  with the public key and a deb822 `.sources` file for users. The key comes
  from `NATIVE_PACKAGES_GPG_KEY` or the user's GnuPG, and every signature is
  checked against the configured fingerprint.

- Publish a signed DNF repository with `publish --to dnf`. A `dnf` section
  takes the same fields as `apt`. The build's RPM packages go into
  `packages/`, `createrepo_c` writes `repodata/`, and `repomd.xml` is signed
  beside it, with the public key and a `.repo` file for users.

- Publish a signed, self-hosted Flatpak repository with
  `publish --to flatpak`. `flatpak.repository` takes a directory, URL and
  signing key as `apt` does, plus a title and homepage. The build's bundles are
  imported into an OSTree repository with signed commits, its summary and
  static deltas are updated, replaced commits are pruned, and `.flatpakrepo` and
  `.flatpakref` files are written for users. This is not Flathub.

## 0.11.0 (2026-10-26)

- Sign Windows code with Azure Artifact Signing. A `windows.signing` section
  (`provider: azure-artifact-signing`) and the account's
  `AZURE_SIGNING_ENDPOINT`, `AZURE_SIGNING_ACCOUNT` and `AZURE_SIGNING_PROFILE`
  make MSI and Inno builds sign the input's unsigned executables and
  libraries before the installer recipe runs, then the installer, before its
  hash is recorded. The new `sign-windows FILE...` signs files built outside
  native-packages. Signatures use SHA-256 and Microsoft's RFC 3161 timestamp
  and are checked afterwards, including an optional expected `publisher`.
  Authentication comes only from the Azure CLI (`az login`, or `azure/login`
  with OIDC in GitHub Actions), and SignTool and the Artifact Signing client
  are downloaded from nuget.org at pinned versions and SHA-256 hashes.

- Add `omarchy-recipe`, which writes a first Omarchy package
  (`pkgbuilds/NAME-bin/` in an omacom/omarchy-pkgs checkout) from the app's
  AUR `-bin` templates for a published release. Its `.omarchy/package.json`
  declares an `upstream.watch` on the GitHub releases, so Omarchy's bot opens
  and merges every later update. Source URLs are rewritten
  to follow `pkgver`, and the command checks that they do.

## 0.10.0 (2026-10-18)

- Embed AppImage update information. A target's
  `appimage.update_information` (`gh-releases-zsync|...` or `zsync|https://...`)
  goes into the runtime's `.upd_info` section, and the build writes the
  matching `.zsync` file beside the AppImage with `zsyncmake`, records it in
  `build.json`, and attaches it on `publish --to github`. Validation checks a
  GitHub string against `release.repository` and its pattern against the
  target's `.zsync` file name; the build reads the string back and checks the
  `.zsync` file against the AppImage.

## 0.9.0 (2026-10-12)

- Add the `msi` format for Windows targets. Like `inno`, it runs the app's own
  recipe, such as a WiX project, and checks that the output is a Windows
  Installer database named `.msi`. Prereleases may use it.

## 0.8.1 (2026-09-30)

- Fix AppImage builds for contents with a glob source or a destination ending
  in a slash: the destination is a directory that takes each match's name, as
  under nFPM, instead of becoming the file itself.

## 0.8.0 (2026-09-30)

- Add the `appimage` format for Linux binary targets. It lays out the same
  `contents` the DEB and RPM use in an AppDir, takes the desktop entry and its
  icon from `/usr/share/applications` and the icon directories, packs them
  with `mksquashfs`, and appends a pinned, checksum-verified AppImage runtime
  (type2-runtime 20251108). Builds need no nFPM and no `appimagetool`, are
  reproducible, and work for `amd64`, `arm64`, `386` and `arm7` from any
  host. Libraries are not bundled: the AppImage uses the host's, like the DEB
  and RPM, so the glibc floor of the binary still applies. Prereleases may
  use it.
- Publish Homebrew recipes with a deploy key (`HOMEBREW_TAP_SSH_KEY`) that can
  write to the tap alone, as an alternative to a token. The tap is cloned and
  pushed over SSH, checked against GitHub's published host keys.

## 0.7.0 (2026-09-21)

- Generate deterministic release checksums, sign their exact bytes with an
  application-owned Ed25519 key, and verify signatures and artifact hashes.
  Missing or invalid credentials fail closed; signing never writes a private
  key file or invokes package build hooks.
- Add opt-in signing and provenance-attestation composite actions. Attestations
  run in the application's build job; protected environments, approval policy,
  secrets, trusted public keys and release publication remain application-owned.

## 0.6.0 (2026-09-14)

- Use one configuration for Linux and native Mac/Windows targets. The reusable
  Linux packaging workflow accepts explicit target IDs and forwards the same
  selection to build and publication.
- Add `publish --target ID`. Publication requires every configured format for
  exactly those targets; the default still requires the whole configuration.
  Configuration identity, recipe completion and package hashes remain checked.
- Allow opted-in native prerelease builds to defer shared stable recipes.
  Deferred output cannot be published or finalize prerelease AUR/Homebrew recipes.

## 0.5.1 (2026-09-13)

- Make imported Apple signing identities usable on clean macOS CI runners by
  registering the temporary keychain in the user search list. Keep existing
  entries and the default keychain; remove only the owned keychain afterward.
  Coordinate parallel signing calls with a shared per-user lock.
- Give each configuration its own reusable-workflow concurrency group so stable,
  alpha and macOS validation calls cannot cancel each other while queued.

## 0.5.0 (2026-09-13)

- Automatically sign and notarize native macOS DMG targets when all six Apple
  environment variables are present. Sign nested code inside out on an owned
  copy, preserve entitlements, validate Apple acceptance and stapled tickets,
  and hash the final package. Incomplete credentials fail before packaging.
- Add `notarize-macos INPUT --output OUTPUT` for signed portable directory
  copies, using a temporary ZIP submission before application-owned archiving.
- Isolate imported certificates and notary credentials in a disposable keychain,
  redact private values from command failures, and retain existing local, Linux
  and Windows packaging behavior when Apple signing is not enabled.

## 0.4.0 (2026-09-13)

- Add opt-in `build --defer-recipes` and `aggregate --finalize-recipes` so native
  targets can build without global recipe assets or AUR tools. Generate stable
  downstream recipes once from the completed packages and locally staged assets.
- Reject publication of unfinished recipes and retain complete target, metadata
  and checksum verification across the deferred build and finalization phases.

## 0.3.1 (2026-09-13)

- Keep checkout-local `ROOT` tokens out of shared release metadata so packages
  built in different directories or operating systems can be aggregated.
- Add a regression that builds two targets in separate checkouts and verifies
  their complete combined manifest.

## 0.3.0 (2026-09-13)

- Add opt-in alpha, beta and release-candidate package versions for DEB/RPM and
  native DMG/Inno targets. Keep legacy/default versions stable-only, and require
  an existing GitHub prerelease before attaching preview packages.
- Coordinate application-owned DMG and Inno Setup commands on their native hosts,
  with copied inputs, architecture checks, output/container validation, signing
  hooks and complete-build manifests, aggregation and checksums.
- Preserve internal bundle symlinks while rejecting escaping or dangling links;
  verify copied payloads and reject native recipes that modify them.
- Handle native command output independently of an SSH session's text locale.
- Add native install, upgrade, rollback and removal fixtures. Fixture results do
  not certify a packaged application or replace its platform acceptance tests.

## 0.2.0

- Add an installable CLI with `init`, `doctor`, `build`, `aggregate` and configuration migration.
- Read one `native-packages.yaml` file without an application Gemfile, lockfile or wrapper.
- Build all seven nFPM formats from explicit local or verified release inputs, including Arch, APK, IPK, MSIX and SRPM.
- Check ELF/PE architecture, Linux libc and linked libraries; retain native nFPM configuration and filenames.
- Verify build manifests and complete target sets before release uploads or downstream publication.
- Add isolated gem installation checks, native Linux package acceptance and Windows MSIX acceptance workflows.
- Follow RubyLLM’s RubyGems token and GitHub release publishing convention and preserve the existing v0.1 commands and workflow path.

## 0.1.0

- Extract shared packaging and downstream repository handling from the application repositories.
- Verify published release assets and produce Debian and RPM packages through nFPM.
- Generate native recipe files from application-owned templates and prepare independent downstream Git checkouts.
- Provide a reusable GitHub Actions workflow and a Ruby command-line interface without runtime gem dependencies.
