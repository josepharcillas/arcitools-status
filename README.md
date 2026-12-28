# arcitools-status

A GitHub Actions workflow that checks the arcitools sites every 10 minutes. When a site is down, the run
fails, and GitHub emails about the failed run. There is no server and no third-party action: just
`check.sh` (bash and curl).

- `check.sh` asks each target once, in parallel. A request gets 15 seconds. Any target that fails is
  asked again after 30 seconds, so a single Cloudflare blip doesn't send an email. If any target is
  still down, the script exits 1. It writes a table to the job summary.
- `.github/workflows/check.yml` runs it every 10 minutes and whenever you click "Run workflow". It also
  holds the monthly keepalive (below).
- `.github/workflows/test.yml` runs `check.test.sh` on every push. That script tests `check.sh` against a
  local HTTP server. Run it yourself with `bash check.test.sh`.

GitHub runs scheduled workflows on a best-effort basis: under load a run can start late or be skipped.

## The targets are a secret

This repo is public, so the list of URLs is not in it. The list lives in the repository secret
`CHECK_TARGETS`, one target per line:

```
short-name url expected-codes
```

`expected-codes` is comma-separated, for example `200` or `301,302`. Redirects are not followed, so a
redirect counts by its own code. For an example, see `targets.example`.

The log and the job summary name each site by its short name only. The workflow passes every URL and
host to `::add-mask::`, and GitHub masks the secret itself too. A failure shows only the short name, the
status code (`000` when there was no answer, plus why: timed out, connection refused and so on) and the
time.

To set or change the list, put it in a local file outside the repo (`targets.txt` is git-ignored), then
run:

```
gh secret set CHECK_TARGETS --repo josepharcillas/arcitools-status < targets.txt
```

## Setup order

1. Create the repo **public** and empty. It must be public: `check.yml` fetches the code with a plain
   `git fetch` and no token, which fails on a private repo ("could not read Username").
2. Set the `CHECK_TARGETS` secret (above).
3. Push. Setting the secret first matters: a scheduled run with no secret exits 2, and that is a failed
   run that sends an email.
4. Run the workflow once by hand (Actions › check › Run workflow, or `gh workflow run check.yml`) and
   check its summary.

## Adding a site

1. Pick a cheap URL that needs no sign-in and gives a stable answer: `/healthz` if the site has one,
   otherwise `/`. Find its code with `curl -s -o /dev/null -w '%{http_code}\n' https://site.example/healthz`.
2. Add a line to your local `targets.txt`, then run `bash check.sh targets.txt` to see it pass.
3. Set the secret again with the `gh secret set` command above. The next run picks it up.

## Where the emails go

GitHub sends notifications for scheduled workflows to the user who last changed the cron line in the
workflow file ([docs](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)).
To get an email only when a run fails, open GitHub › Settings › Notifications › System › Actions, choose
Email, and tick "Only notify for failed workflows".

A long outage sends one email per failed run, about 6 an hour. To silence it, disable the workflow in
the Actions tab (check › ⋯ › Disable workflow) and enable it again once the site is back.

## The 60-day keepalive

"In a public repository, scheduled workflows are automatically disabled when no repository activity has
occurred in 60 days."
([docs](https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-workflow-runs/disabling-and-enabling-a-workflow))

A status repo rarely gets commits, so `check.yml` also runs on the 1st of each month. On that run it
skips the site check and calls the
[Enable a workflow](https://docs.github.com/en/rest/actions/workflows#enable-a-workflow) endpoint
(`PUT /repos/{owner}/{repo}/actions/workflows/check.yml/enable`) with the job's own `GITHUB_TOKEN`. That
job alone is granted `actions: write`, so no personal token is needed. The keepalive lives in the same
workflow, so it keeps itself on as well, and it fires at most about 31 days apart, well inside the 60.

A caveat: GitHub documents the 60-day rule and the endpoint, but no GitHub page says that enabling an
already-enabled workflow resets the 60-day timer. This repo assumes it does. If GitHub ever disables the
workflow anyway, the Actions tab shows a banner. Re-enable it there, or push any commit, which counts as
repository activity.
