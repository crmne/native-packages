---
title: Prereleases
description: Build and publish alpha, beta, and release candidate packages with explicit version rules.
nav_order: 11
---

# Prereleases

Use a prerelease to let people test an upcoming version before the stable
release. native-packages supports alpha, beta, and release candidate packages
for **DEB, RPM, AppImage, DMG, Inno Setup, and MSI**, and Arch packages for
apps whose pacman repository has a beta channel.

## Enable preview versions

Add this to your release settings:

```yaml
release:
  repository: your-name/hello
  prereleases: true
```

Then build with a version such as:

```sh
native-packages build --version 1.2.3-alpha.1
```

Accepted suffixes are `-alpha.N`, `-beta.N`, and `-rc.N`, where `N` is a positive
integer. Build metadata suffixes such as `+build.5` are not accepted.
Stable versions such as `1.2.3` continue to work.

DEB and RPM use the packaging helper's version conversion; for example,
`1.2.3-alpha.1` becomes `1.2.3~alpha.1`. Keep the normal SemVer conversion
enabled and do not override the prerelease field. Arch packages are written
`1.2.3alpha.1`, which pacman sorts before `1.2.3`.

## One configuration for stable releases and prereleases

A prerelease builds from the same `native-packages.yaml` as your stable
releases:

```sh
native-packages build --version 1.2.3-beta.1
```

It builds the formats above and leaves the rest to stable releases: the
other formats a target lists (such as Alpine, Flatpak or Snap, and Arch
without a beta channel) and every downstream recipe in `templates`, so no
AUR package or Homebrew formula ever names a prerelease. The build says what
it left out:

```text
Prerelease 1.2.3-beta.1: no apk packages or downstream recipes, which stable releases build
```

A target with none of the prerelease formats is left out of the build. A
selection with none at all, such as `--format apk`, is an error.

A native build made with `--defer-recipes` is finalized as for a stable
release, with `aggregate --finalize-recipes`; for a prerelease that writes
the release metadata and no recipe.

Earlier versions refused a prerelease from a configuration with other
formats or recipes, and needed a second configuration file for it. If you
have one, such as `native-packages.preview.yaml`, delete it and point its
callers at `native-packages.yaml`.

## Publish to a GitHub prerelease

Create the matching GitHub release, such as `v1.2.3-alpha.1`, and mark it as a
prerelease. Then publish a complete, non-deferred build:

```sh
native-packages publish --from dist/packages/1.2.3-alpha.1 --to github
```

The command checks that the existing release is marked as a prerelease. It
does not create the release or change its status. Downstream recipe publication
is reserved for stable versions.

## Publish to a beta channel

APT, DNF and pacman repositories with `beta: true` take prereleases into a
beta channel beside the stable one, which stable releases also update:

```sh
native-packages publish --from dist/packages/1.2.3-alpha.1 --to apt,dnf,pacman
```

See [Beta channel](hosted-repositories.md#beta-channel). Without `beta: true`,
a prerelease is refused there.

## Native installer versions

Your DMG or Inno script receives the app version, including the suffix.
If the installer needs numeric version fields, define that mapping in your
app's script. Test that alpha 2 upgrades alpha 1 and that the stable version
upgrades the previews. The packaging tool does not choose that ordering policy
for your application.
