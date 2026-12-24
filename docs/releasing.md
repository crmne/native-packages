# Releasing the native-packages gem

This repository follows RubyLLM's publishing convention: publishing a GitHub release starts gem publication. Branch and tag pushes run checks without publishing a gem.

## Authentication

The release workflow uses [trusted publishing](https://guides.rubygems.org/trusted-publishing/): it proves to RubyGems that it is `release.yml` in this repository and gets a short-lived token back. There is no RubyGems secret to configure. The trusted publisher is registered in the gem's settings on RubyGems, so renaming the workflow or the repository means updating it there. GitHub Packages uses the workflow's built-in GitHub token.

## Release procedure

Update the gemspec, `NativePackages::VERSION`, example/version references and changelog, then update the development lockfile. Run tests and the isolated gem-install check. Commit and push the reviewed change to `main` and prepare release notes in a file.

Create a GitHub release for that commit:

```sh
gh release create v0.12.0 --target main --title 'native-packages 0.12.0' --notes-file release-notes.md
```

Adding `--draft` permits review before publication and does not trigger the publisher. The tag must match the exact gem version and point to a commit on `main`. Set `--prerelease` only for a prerelease gem version.

The release workflow verifies the tag, tested commit and prerelease setting, then runs the test workflow, including native package acceptance. It downloads the tested gem from the Ruby 4.0 job, publishes it to RubyGems and GitHub Packages, and attaches it to the GitHub release. It does not rebuild a different artifact after the tests.

If RubyGems refuses the workflow, check the trusted publisher in the gem's settings. Failed release jobs can be rerun after that; already-published gem versions are not overwritten. Never move an existing release tag to retry publication.

If the workflow itself needs a correction, fix it on `main` and dispatch the
corrected release workflow against the existing published tag:

```sh
gh workflow run release.yml --ref main -f tag=v0.12.0
```

Validation resolves the original tag to an exact commit, requires it to be on
`main`, and checks the existing release's version and prerelease state. Every
test and publication checkout uses that commit, not the newer workflow commit.
The gem is taken from that retry's tested Ruby 4.0 artifact. This permits a
workflow repair without moving a tag or publishing untested source.
