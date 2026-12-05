---
layout: home
title: native-packages
markdown_styles: false
hero:
  logo:
    src: /assets/images/logo.svg
    alt: ""
    width: 80
    height: 80
    size: 80
  name: "native-packages:"
  text: one config, every package.
  tagline: You built the app. Describe it once in YAML, and get DEB, RPM, AppImage, Flatpak, DMG and MSI packages, attached to your GitHub release.
  install:
    command: gem install native-packages
    label: Copy the install command
seo:
  title: "native-packages: cross-platform installers from one YAML"
  full_title: true
  share_title: "native-packages: one config, every package."
  share_description: Describe your app once. Build DEB, RPM, AppImage, Flatpak, DMG and MSI, attach them to the release, and host signed repositories.
  image:
    path: /assets/images/social-card.png
    alt: "native-packages: One config. Every package."
    width: 1200
    height: 630
  software:
    type: SoftwareApplication
    category: DeveloperApplication
    operating_system: Linux, macOS, Windows
    repository: https://github.com/crmne/native-packages
    language: Ruby
    license: https://opensource.org/licenses/MIT
    keywords: [deb, rpm, appimage, flatpak, dmg, msi, packaging, installer]
description: Turn your built app into DEB, RPM, AppImage, Flatpak, DMG and MSI packages from one YAML file. Publish to GitHub releases and signed repositories.
permalink: /
---

{::nomarkdown}
{% include native_packages/home.html %}
{:/nomarkdown}
