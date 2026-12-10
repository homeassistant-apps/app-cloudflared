# Contributing

When contributing to this repository, please first discuss the change you wish
to make via issue, email, or any other method with the owners of this repository
before making a change.

Please note we have a [code of conduct][coc], please follow it in all your interactions
with the project.

## Issues and feature requests

You've found a bug in the source code, a mistake in the documentation or maybe
you'd like a new feature? You can help us by submitting an issue to our
[GitHub Repository][github]. Before you create an issue, make sure you search
the archive, maybe your question was already answered.

Even better: You could submit a pull request with a fix / new feature!

## Running the shell tests

Run the configuration suite from the repository root with Bash 5, `jq`, and
Mike Farah's `yq` v4 on your path. The default Bash 3.2 on macOS cannot run
these tests.

```shell
bash ./cloudflared/tests/test_config_and_set_vars.sh
```

The suite uses local fixtures; it does not need a running Home Assistant instance.

## Pull request process

1. Search our repository for open or closed [pull requests][prs] that relates
   to your submission. You don't want to duplicate effort.

1. You may merge the pull request in once you have the sign-off of one other
   developer, or if you do not have permission to do that, you may request
   the reviewer to merge it for you.

[coc]: /.github/CODE_OF_CONDUCT.md
[github]: https://github.com/homeassistant-apps/app-cloudflared/issues
[prs]: https://github.com/homeassistant-apps/app-cloudflared/pulls
