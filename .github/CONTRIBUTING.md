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

Run the shell suites from the repository root with Bash 5, `jq`, and
Mike Farah's `yq` v4 on your path. The default Bash 3.2 on macOS cannot run
these tests.

```shell
bash ./cloudflared/tests/test_config_and_set_vars.sh
bash ./cloudflared/tests/test_run_parameters.sh
bash ./cloudflared/tests/test_healthcheck.sh
```

The suites use local fixtures and mocks; they do not need a running Home Assistant
instance.

Startup logging integration tests run in a fresh app container with its real
Bashio library. They replace network calls with synthetic responses and check
both tunnel modes and configuration-read failures at info, debug, and trace.
They also check launch arguments and validate generated ingress with Cloudflared.
For example, on an arm64 host:

```shell
docker build --platform linux/arm64 --build-arg BUILD_ARCH=aarch64 \
  --load -t local/cloudflared:test cloudflared
docker run --rm --entrypoint bash -v "$PWD:/work:ro" -w /work \
  local/cloudflared:test ./cloudflared/tests/test_startup_logging.sh
```

On amd64, use `--platform linux/amd64 --build-arg BUILD_ARCH=amd64`.
The built-in proxy test, `./cloudflared/tests/test_caddy_proxy.sh`, runs the same
way, in its own fresh container.
CI runs the integration tests in both architecture images.

## Writing shell tests

Add cases to the suite that covers the script you change. Each suite sources
`cloudflared/tests/test-helpers.sh`, which provides:

- `run_test name command...` runs one case in a subshell with `errexit` on, so
  mocks, globals and traps defined by a case end with it.
- `assert_eq expected actual description` compares two strings. Compare arrays
  with `"${array[*]@Q}"`.
- `fail message` stops the current case.
- `make_case_dir` creates `CASE_DIR`, a temporary directory removed after the
  case.
- `finish_tests` prints the result and fails the suite if any case failed.

The unit suites replace Bashio with `cloudflared/tests/bashio-mocks.sh` and
mock commands such as `cloudflared` or `getent` as shell functions inside a case.

## Running ShellCheck

Run from the repository root using the same per-file checks as CI. The `-x`
option follows the shared sourced helpers.

```shell
git ls-files -z '*.sh' | xargs -0 -n 1 shellcheck -s bash -x
shellcheck -s bash -x cloudflared/rootfs/usr/bin/healthcheck
```

## Pull request process

1. Search our repository for open or closed [pull requests][prs] that relates
   to your submission. You don't want to duplicate effort.

1. You may merge the pull request in once you have the sign-off of one other
   developer, or if you do not have permission to do that, you may request
   the reviewer to merge it for you.

[coc]: /.github/CODE_OF_CONDUCT.md
[github]: https://github.com/homeassistant-apps/app-cloudflared/issues
[prs]: https://github.com/homeassistant-apps/app-cloudflared/pulls
