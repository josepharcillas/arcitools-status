# arcitools-status

A GitHub Actions workflow that checks the arcitools sites every 10 minutes. When a site is down, or a
nightly job on the server hasn't succeeded for too long (see [Heartbeats](#heartbeats)), the run fails,
and GitHub emails about the failed run. There is no server and no third-party action: just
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
short-name url expected-codes [max-age]
```

`expected-codes` is comma-separated, for example `200` or `301,302`. Redirects are not followed, so a
redirect counts by its own code. `max-age` is optional and turns the line into a heartbeat check (below).
For an example, see `targets.example`.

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

## Heartbeats

Some failures don't take a site down: a nightly backup can stop working while every page still answers.
For those, a job on the server publishes when it last succeeded, and a target with a `max-age` column
(a number then `s`, `m`, `h` or `d`) checks it:

```
sulit-offsite https://arcitools.com/status/sulit-offsite 200 26h
```

The body must start with a Unix time in seconds. The target is down when the code is wrong, the body
holds no time, the time is more than 5 minutes ahead, or it is older than `max-age`. The log shows the
age only (`200 (stale: 27h05m old)`), never the body. check.sh adds a `_=<now>` query string to these
URLs so a Cloudflare cache can't answer in the server's place.

`server/publish-heartbeat.sh <ok-file> <published-file>` is the server side. Run from cron, it writes the
modification time of the file a job touches on success into a file a web server serves. check.sh judges
the age, so this covers a job that stops succeeding, a cron that stops running, and a server that is
down. If the ok file is missing, empty or unreadable, the script deletes the published file, so the check
gets a 404 and is down on its next run.

### Sulit's off-site backup

`/srv/arcitools/src/sulit/ops/sulit-backup-offsite.sh` runs from root's crontab at 03:05 on
officedesktop (WSL distro `arcitools`) and writes `/var/lib/sulit-backup/offsite-last-ok` when an upload
succeeds. It is published at `https://arcitools.com/status/sulit-offsite` by the `site` container, and a
26-hour `max-age` gives a missed night a couple of hours' grace before it emails. Setup, as root in that
distro:

1. Copy the script: `install -m 755 server/publish-heartbeat.sh /srv/arcitools/ops/publish-heartbeat.sh`.
2. Make the folder and publish once:
   `install -d -m 755 /srv/arcitools/status-public && bash /srv/arcitools/ops/publish-heartbeat.sh
   /var/lib/sulit-backup/offsite-last-ok /srv/arcitools/status-public/sulit-offsite`.
3. Add to root's crontab:
   `*/10 * * * * /usr/bin/bash /srv/arcitools/ops/publish-heartbeat.sh /var/lib/sulit-backup/offsite-last-ok /srv/arcitools/status-public/sulit-offsite`
4. In `/srv/arcitools/docker-compose.yml`, give the `site` service
   `volumes: ["./status-public:/usr/share/nginx/html/status:ro"]`, then `docker compose up -d site`.
   Check: `curl -s https://arcitools.com/status/sulit-offsite` prints a Unix time.
5. Add the target line above to `targets.txt`, run `bash check.sh targets.txt`, then set the secret again.

Do step 5 last: until the file is served, the check is down.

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
