# cdn-test

A small Cloudflare Worker for testing `da-sc` caching without Cloud Manager or a customer environment. It checks a test password **before** looking in Cloudflare's Cache API. On a miss, it calls the dedicated `da-sc-cdn-test` Worker through a service binding. No custom domain or Cloudflare Access is required.

```text
curl → cdn-test (Basic auth → cache lookup) → da-sc-cdn-test → public EDS fixture
```

Use only public synthetic fixtures. The password protects this test endpoint, not the public EDS origin or any public upstream Worker URL. This project does not send an EDS site token or enable push invalidation.

## Requirements

- Node.js 22+ and npm.
- A Cloudflare account with Workers enabled. The Free plan is enough for the smoke test.
- A `da-sc-cdn-test` Worker running the EDS cache code you want to test, deployed in the same Cloudflare account as the front Worker. Deploy it from the `da-sc` checkout with `npm run deploy:cdn-test`.
- Two URLs on an approved public EDS site: a published Structured Content fixture and a path that does not exist. Use `/live/<org>/<site>/<path>.json` for both.

## Install and configure

```sh
npm ci
npm test
npm run check  # bundles and validates Wrangler config without deploying
```

Set these under **Settings → Variables and Secrets** on the deployed Worker:

| Setting | Value |
| --- | --- |
| `FIXTURE_PATH` | Full Worker pathname of the published fixture. |
| `MISSING_PATH` | Full Worker pathname that EDS returns as `404`. |
| `TEST_PASSWORD` | Random ASCII password. Set it as a Worker secret, not in `wrangler.toml`. The username is `tester`. |

Use text variables for the paths and a **Secret** for `TEST_PASSWORD`. `wrangler.toml` keeps dashboard variables across deployments and declares the `DA_SC` service binding, so redeploys keep using `da-sc-cdn-test`.

If the upstream is in a different Cloudflare account, remove the `[[services]]` entry from the config you deploy and set `DA_SC_ORIGIN` to the upstream HTTPS origin, with no path or query. The Worker uses that URL only when `DA_SC` is absent. If the binding fails, it returns an error rather than falling back to the public URL.

For `npm run dev`, put the paths and test password in an untracked `.dev.vars` file. Run the upstream Worker locally too, or use a local config without the service binding and set `DA_SC_ORIGIN` to an HTTPS test deployment. Local development and unit tests do not prove caching at a deployed Cloudflare edge.

## Deploy from GitHub

In **Workers & Pages**, select **Create application → Import a repository** and connect this repository. Name the Worker `cdn-test`, use `main` as the production branch, and leave the root directory at the repository root. Set the build command to `npm test` and the deploy command to `npm run deploy`. If `cdn-test` already exists, connect the repository under **Settings → Builds** instead. See [Cloudflare Workers Builds](https://developers.cloudflare.com/workers/ci-cd/builds/#connect-a-new-worker).

After the first deployment, set the runtime variables and secret described above on the Worker itself, not in **Build variables**. The test route won't serve content until configured. Pushes to `main` will redeploy it after the tests pass.

## Deploy from your terminal (alternative)

```sh
npx wrangler login
npm run deploy
npx wrangler secret put TEST_PASSWORD
```

Set the two fixture paths in the dashboard after deploying.

## Run the smoke test

The scripts share the front Worker URL and both fixture paths in [`scripts/config.sh`](scripts/config.sh). These defaults match the current test deployment. To test a different deployment, override `FRONT_URL`, `FIXTURE_PATH`, or `MISSING_PATH` in the environment. The paths must match what is configured on the front Worker.

Run the manual smoke test from the repository root. `curl -u tester` prompts for the password without putting it in your shell history.

```sh
./scripts/smoke.sh
```

All the commands below also work from inside `scripts/`, without the `scripts/` prefix.

Start with cold URLs. If a previous run warmed them, wait for the CDN TTL to expire before expecting `MISS`. Don't add a query parameter: the harness deliberately rejects queries and all other paths. Test the deployed URL, not the dashboard editor preview.

### Automated smoke test

```bash
./scripts/smoke-test.sh
```

The scripts prompt for the test password without echoing it. For non-interactive use, provide `PASSWORD` through the environment, for example from a CI secret.

The script checks both status codes, cache headers, matching JSON bodies on the hit, and the front Worker's `401` challenge after each warm hit. It exits nonzero on any failure. A first `HIT` fails by default because it doesn't exercise the upstream binding. For a repeat check on already-warm entries, set `ALLOW_WARM_CACHE=1`; that run verifies reuse and access control, not a fresh upstream call.

### End-to-end suite

Set `DA_SC_ORIGIN` to the dedicated upstream Worker's public HTTPS URL (no path). Use a public fixture whose content will not change during the run. The suite runs the front Worker smoke checks, then requests `da-sc` directly without the front Worker's password. The direct requests are needed because the front Worker intentionally strips CDN policy and purge tags from client responses.

```bash
DA_SC_ORIGIN='https://da-sc-cdn-test.<your-subdomain>.workers.dev' ./scripts/e2e-test.sh
```

- **Front Worker:** cache hits for both `200` and `404`, client `no-store`, CDN-only headers hidden, and unauthenticated requests denied after warm-up.
- **Direct `da-sc`:** browser and Cloudflare cache policies and a surviving purge-tag header on `200` and `404`; weak ETag calculated from the exact JSON; matching and nonmatching conditional requests; bodyless `304`; `404` still returned with `If-None-Match: *`; noncacheable `405`; and CORS preflight for `If-None-Match`.
- **Optional redirect:** set `REDIRECT_PATH` to an EDS fixture that returns a `301` and `REDIRECT_LOCATION` to the exact expected mapped URL. Include a query in the input path to check query preservation. Otherwise the suite reports this check as skipped.

`EXPECTED_CDN_TTL` defaults to `300` seconds; change it only if the fixture is supposed to use a different TTL. The test verifies that purge tags *arrive*, not that a publish invalidates them. Real publish-driven purging, token-authenticated EDS, and Cisco's Fastly/OIDC behavior need separate tests.

### Resetting the test cache

To reset the two fixture entries on the configured front Worker, run:

```sh
./scripts/purge-cache.sh
```

The script uses the same password prompt or `PASSWORD` environment variable as the tests. It calls `POST /__cdn-test/purge` and deletes only `FIXTURE_PATH` and `MISSING_PATH`. You don't need to pass either path to this script. The response lists both paths: `deleted: false` means there was no entry at that location. Set `RESET_CACHE=1` when running either test script to reset the entries before its cache checks. Leave `ALLOW_WARM_CACHE` off if you want to require a `MISS` after the reset.

The reset applies **only to the Cloudflare data center handling the request**. Run the reset and tests from the same client and hostname. It does not purge `da-sc`, EDS, or other Cloudflare data centers. Do not use it to test whether an EDS publish triggered a purge.

On `workers.dev`, there is no zone in your account to select in the purge dashboard, and redeploying is not a cache reset. If this Worker is on a custom hostname in a **disposable zone you own**, **Caching → Configuration → Purge Everything** clears the whole zone, not just this Worker. See [Cloudflare's Cache API purge documentation](https://developers.cloudflare.com/workers/reference/how-the-cache-works/#purge-assets-stored-with-the-cache-api).

### Troubleshooting

- **`BYPASS`:** Check the upstream Worker's deployment and logs. If it has a public URL, inspect the response with `curl -si -H 'X-BYO-CDN-Type: cloudflare' -H 'X-Forwarded-Host: <front-hostname>' "<upstream-origin>$FIXTURE_PATH"`. The harness requires a positive `max-age` in `CDN-Cache-Control`; it will not override a private or non-cacheable response. A Worker-generated `502` can also mean the upstream was unreachable or redirected.
- **`STORE-ERROR` or repeated `MISS`:** Check the Worker logs and make sure you're testing the same URL from the same Cloudflare location. The Cache API is local to a data center. Disable Cloudflare Access on this test Worker if it was enabled: Cloudflare documents that Access-fronted Workers cannot use the classic Cache API.
- **Unexpected `503`:** Check the ASCII password secret and the `DA_SC` binding or HTTPS origin setting. Never put credentials in the upstream URL.

## What this does not prove

This verifies the harness's login-before-cache behavior, including cached `404`s, and exercises the real Cloudflare cache headers returned through `da-sc`. It does not verify Cisco's login setup, EDS token-authenticated caching, or a real EDS-driven purge. For the latter, attach a hostname in a disposable Cloudflare zone and use an EDS test site you can publish to and configure. See [EDS push invalidation for Cloudflare](https://www.aem.live/docs/setup-byo-cdn-push-invalidation-for-cloudflare). EDS documents full-zone purges on non-Enterprise plans, so don't register a shared zone for this test.
