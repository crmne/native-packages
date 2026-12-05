---
title: Hosted package repositories
description: Publish signed APT, DNF, pacman and Flatpak repositories that users add once and update with their package manager.
nav_order: 13
---

# Hosted package repositories

A package attached to a GitHub release is installed once and then forgotten.
Users who add your repository instead get every update through their own
package manager. native-packages writes these repositories as static files
into a directory you choose, such as a checkout of a GitHub Pages site, and
signs them with your OpenPGP key. It only writes files: your release job
commits and pushes the directory afterwards, as it would any website change.

## 1. Make a signing key

Use a key for this repository alone, without an expiry date you might miss,
and keep its secret half out of every repository:

```sh
gpg --quick-gen-key 'Hello packages <packages@example.org>' ed25519 sign never
gpg --list-keys --with-colons packages@example.org | awk -F: '/^fpr/ { print $10; exit }'
```

The second command prints the key's full fingerprint, which goes into the
configuration. Locally, native-packages signs with the key your GnuPG agent
already holds. In CI, export the secret key and store it as a secret:

```sh
gpg --armor --export-secret-keys FINGERPRINT
```

Pass it to the publish step as `NATIVE_PACKAGES_GPG_KEY`, and the key's
passphrase, if it has one, as `NATIVE_PACKAGES_GPG_PASSPHRASE`.
native-packages removes both from its environment before running any other
program, imports the key into a temporary keyring that it deletes
afterwards, and checks every signature against the configured fingerprint
before writing it.

## 2. Configure the repositories

```yaml
apt:
  directory: ../hello-site/apt
  url: https://example.org/apt
  signing_key: 0123456789ABCDEF0123456789ABCDEF01234567
  keep: 3
dnf:
  directory: ../hello-site/rpm
  url: https://example.org/rpm
  signing_key: 0123456789ABCDEF0123456789ABCDEF01234567
pacman:
  directory: ../hello-site/arch
  url: https://example.org/arch
  signing_key: 0123456789ABCDEF0123456789ABCDEF01234567
flatpak:
  # The app's id, runtime, command and permissions, as for any Flatpak.
  repository:
    directory: ../hello-site/flatpak
    url: https://example.org/flatpak
    title: Hello
    signing_key: 0123456789ABCDEF0123456789ABCDEF01234567
```

| Field | Purpose |
| --- | --- |
| `directory` | Required, unless `bucket` is set. Where the repository is written, relative to the configuration file. With `bucket`, a working copy of the bucket, kept between publications to save downloads; a temporary directory if omitted. |
| `url` | Required. The `https://` URL at which that directory is served. |
| `signing_key` | Required. The signing key's full fingerprint. |
| `keep` | APT, DNF and pacman only. How many versions of each package and architecture to keep. Defaults to `3`. |
| `suite`, `component` | APT only. Default to `stable` and `main`. |
| `name` | APT, DNF and pacman only. The repository's name: it names the key and source files users download, APT's `Origin` and `Label`, and the section in `.repo` files and `pacman.conf`. Defaults to the package name; set it when several apps share the repository. |
| `bucket` | APT, DNF and pacman only. Publish into an S3-compatible bucket; see [Publish to a bucket](#publish-to-a-bucket). |
| `title`, `homepage` | Flatpak only. The repository's name in software centers (defaults to the package name) and an `https://` homepage. |

## 3. Publish

Build as usual, then publish the build to the repositories:

```sh
native-packages build --version 1.2.3
native-packages publish --from dist/packages/1.2.3 --to github,apt,dnf,pacman,flatpak
```

Each publication adds the build's packages to what the directory already
holds, removes versions beyond `keep`, and rewrites and signs the indexes. A
file that is already published can only be published again unchanged. Then
commit and push the directory.

### One repository for several apps

Several apps can publish into the same directories. The APT, DNF and pacman
indexes are rebuilt from every package in the directory, whichever app
published it, and `keep` counts versions of each package separately, so
publishing one app leaves the others' packages listed. For this to hold, the
directory must contain everything already published before you publish into
it, and one release must publish at a time. A [bucket](#publish-to-a-bucket)
takes care of both. Use the same signing key for every app, and give each
repository the same `name` in every app's configuration, such as the name of
your site, rather than an app's: users then add one `example.sources`,
`example.repo` or `[example]` section and get every app from it.

### Publish to a bucket

Each repository can live in an S3-compatible bucket, such as Cloudflare R2
or Amazon S3, served from the bucket's public URL or a domain in front of it.
Every app's release then publishes straight into it:

```yaml
apt:
  url: https://packages.example.org/apt
  name: example
  signing_key: 0123456789ABCDEF0123456789ABCDEF01234567
  bucket:
    endpoint: https://ACCOUNT_ID.r2.cloudflarestorage.com
    name: packages
    prefix: apt
pacman:
  url: https://packages.example.org/arch
  name: example
  signing_key: 0123456789ABCDEF0123456789ABCDEF01234567
  bucket:
    endpoint: https://ACCOUNT_ID.r2.cloudflarestorage.com
    name: packages
    prefix: arch
```

| Field | Purpose |
| --- | --- |
| `endpoint` | Required. The bucket service's `https://` URL, without a path. |
| `name` | Required. The bucket's name. |
| `prefix` | Required. The folder in the bucket that holds this repository and nothing else, such as `apt`. Repositories cannot share or nest folders. |
| `region` | The bucket's region. Defaults to `auto`, which R2 expects; S3 needs the real one. |
| `lock_timeout` | How many seconds to wait for another publication to finish. Defaults to `900`. |

The credentials come from `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`
(and `AWS_SESSION_TOKEN` if you use one), which native-packages removes from
its environment before running any other program. On R2, make an API token
with Object Read & Write permission for this bucket alone. Then
`publish --to apt,pacman`:

1. Takes the lock: it creates `PREFIX/.lock`, recording who publishes and
   since when, only if no such object exists. If another publication holds
   it, it waits, up to `lock_timeout`. A lock older than 30 minutes belongs
   to a publication that died; it is broken with a warning.
2. Copies the repository from the bucket into `directory`, downloading only
   the files it lacks or holds in another version. Rebuilding the indexes
   reads every package, so the working copy holds them all; keep
   `directory` between runs (in a CI cache, for example) to download only
   what changed. R2 does not charge for these downloads.
3. Publishes there, as without a bucket.
4. Uploads what changed: first the packages and their signatures, with
   `Cache-Control: public, max-age=31536000, immutable`, then the indexes,
   with `public, max-age=60`, and last the files that point at them
   (`InRelease`, `repomd.xml`, the pacman databases). Each file gets its
   content type.
5. Deletes what pruning removed, once the indexes no longer list it, and
   releases the lock, also when publishing fails.

A package already in the bucket can only be published again unchanged.
`PREFIX/.published` records every package file ever uploaded with its
SHA-256, so one deleted from the bucket and published again with other
contents is refused too: caches may hold the old one for a year. Give a
rebuilt package a new version or release number instead.

A release workflow passes the secrets to the publish step:

```yaml
- run: native-packages publish --from dist/native-packages --to github,apt,dnf,pacman
  env:
    GH_TOKEN: ${{ github.token }}
    NATIVE_PACKAGES_GPG_KEY: ${{ secrets.NATIVE_PACKAGES_GPG_KEY }}
    AWS_ACCESS_KEY_ID: ${{ secrets.AWS_ACCESS_KEY_ID }}
    AWS_SECRET_ACCESS_KEY: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
```

Publishing DNF repositories still needs `createrepo_c` on the runner.

## APT

`publish --to apt` copies each `.deb` into `pool/main/h/hello/` and writes
`dists/stable/` with `Packages` and `Packages.gz` for every architecture,
`Release`, a clearsigned `InRelease` and a detached `Release.gpg`. These are
written by native-packages itself, so no Debian tools are needed. Beside them
go the public key as `hello.gpg` and a `hello.sources` file. Users install
with:

```sh
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSLo /etc/apt/keyrings/hello.gpg https://example.org/apt/hello.gpg
sudo curl -fsSLo /etc/apt/sources.list.d/hello.sources https://example.org/apt/hello.sources
sudo apt update && sudo apt install hello
```

The `.sources` file trusts this key for this repository alone. Use it on
apt 1.1 and later (Debian 9, Ubuntu 16.04 and newer).

## DNF

`publish --to dnf` copies each `.rpm` into `packages/`, runs `createrepo_c`
to write `repodata/`, and signs `repodata/repomd.xml` as
`repodata/repomd.xml.asc`. Beside them go the public key as `hello.asc` and
a `hello.repo` file. Users install with:

```sh
sudo curl -fsSLo /etc/yum.repos.d/hello.repo https://example.org/rpm/hello.repo
sudo dnf install hello
```

dnf asks once whether to trust the key, then checks the metadata's signature
on every update (`repo_gpgcheck=1`). The packages themselves are signed only
if you sign them, with nFPM's `rpm.signature`; `hello.repo` turns on
`gpgcheck` when every published RPM carries a signature. The same file works
for Zypper (`zypper addrepo https://example.org/rpm/hello.repo`). Install
`createrepo_c` (in the `createrepo-c` package on Debian and Ubuntu) on the
machine that publishes.

## pacman

`publish --to pacman` copies each Arch package into a directory per
architecture, such as `x86_64/` and `aarch64/` (a package built for `any`
goes into each), and signs it beside itself as `.sig`. It then writes the
databases pacman reads, `hello.db` and `hello.files`, the way `repo-add`
does, without pacman's own tools, and signs them. Static hosts serve no
symbolic links, so `hello.db.tar.gz` and `hello.files.tar.gz` are copies of
the same files rather than links. Beside the architectures goes the public key
as `hello.asc`. Users install with:

```sh
curl -fsSL https://example.org/arch/hello.asc | sudo pacman-key --add -
sudo pacman-key --lsign-key 0123456789ABCDEF0123456789ABCDEF01234567
printf '\n[hello]\nSigLevel = Required\nServer = https://example.org/arch/$arch\n' | sudo tee -a /etc/pacman.conf
sudo pacman -Syu hello
```

`SigLevel = Required` makes pacman check the signatures of both the
databases and the packages. Signatures are binary, as pacman requires, and
are served beside the packages rather than embedded in the database, as
`repo-add` does by default. Publishing needs `bsdtar` (libarchive), which
builds of Arch packages already use.

## Flatpak

`publish --to flatpak` imports each Flatpak bundle into an OSTree
repository in the directory, signing its commits, then updates the
repository's summary and static deltas with `flatpak build-update-repo`.
Each bundle's commit stands alone, without the previous version as its
parent, so the repository serves each app's newest commit and prunes the
rest; users cannot roll back to an older version through it. Beside it go
`hello.flatpakrepo`, for adding the repository, and `ID.flatpakref`, for
installing the app, both carrying the public key. Users install with:

```sh
flatpak install --user https://example.org/flatpak/org.example.Hello.flatpakref
```

and get updates from `flatpak update`. If `flatpak.runtime_repo` is set, a
missing runtime comes from there. Publishing needs `flatpak` and `ostree`.

This is your own repository, not Flathub. native-packages does not write or
submit Flathub manifests, because Flathub does not accept AI-assisted
manifests or submissions.

## GitHub Pages

Serve the site from a branch or folder, and add an empty `.nojekyll` file
at its root so GitHub publishes the repository's files as they are. A
release job can check out the site beside the app:

```yaml
- uses: actions/checkout@v7
  with:
    repository: example/hello-site
    path: hello-site
    token: ${{ secrets.SITE_TOKEN }}
- run: native-packages publish --from dist/native-packages --to apt,dnf,pacman,flatpak
  env:
    NATIVE_PACKAGES_GPG_KEY: ${{ secrets.PACKAGES_GPG_KEY }}
- run: |
    cd hello-site
    git add -A
    git commit -m "Publish hello $VERSION"
    git push
```

With directories such as `hello-site/apt` in the configuration, the
repositories land in that checkout. GitHub Pages serves sites of up to 1 GB, so keep `keep` low
for large packages.
