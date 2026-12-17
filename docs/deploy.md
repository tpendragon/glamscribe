# Deploying

The coordinator ships as one Docker image (`Dockerfile`): a Phoenix release
and the volunteer browser worker. It needs Postgres and nothing else:
volunteers do all the OCR, and fetch every model (page models and OCR
models) from Hugging Face.

CI builds the image on every pull request and pushes it to
`ghcr.io/tpendragon/glam_scribe` on `main`
(`.github/workflows/build-docker-image.yml`).

## Environment

| Variable | Required | Notes |
| --- | --- | --- |
| `DATABASE_URL` | yes | `ecto://user:pass@host:5432/glam_scribe` |
| `SECRET_KEY_BASE` | yes | `mix phx.gen.secret` |
| `PHX_HOST` | yes | public hostname, used for generated URLs |
| `PORT` | no | HTTP port inside the container, default `8080` |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | yes | admin sign-in |
| `ADMIN_EMAILS` | yes | comma-separated admin accounts |
| `POOL_SIZE` | no | database connections |
| `ECTO_IPV6` | no | `true` to reach Postgres over IPv6 (fly) |
| `IMAGE_CACHE_DIR` | no | IIIF image cache, default `/tmp/glam_scribe/images` |
| `BUCKET_NAME`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINT_URL_S3`, `AWS_REGION` | no | S3-compatible bucket (Tigris on fly, set by `fly storage create`) for the bulk downloads (`.jsonl.gz` then redirects to short-lived presigned URLs); all or none (some but not all stops the app at boot) |
| `COLLECTION_EXPORTS_DIR` | no | where bulk downloads are written before upload, or kept without a bucket; default `/tmp/glam_scribe/exports` |
| `CLIENT_IP_HEADER` | no | header with the real client IP behind the proxy (per-client download limits), default `fly-client-ip`; set it empty when not behind a proxy that always sets it |
| `OCR_VOLUNTEER_REGISTRATION` | no | anyone may register at `/contribute`; `closed` turns that off |
| `OCR_VOLUNTEER_GOLD_RATE` | no | share of leases that are hidden gold pages (default `0.1`); they catch bad readers |

The image is distroless: no shell, no package manager, no release scripts.
Its entrypoint is the release's `erlexec`, and what follows the image name
are boot arguments. With none it serves the site. Deploy tasks run on a
clean boot with `--eval`:

```sh
glamscribe -boot /app/releases/current/start_clean -extra --eval "GlamScribe.Release.setup()"
```

`GlamScribe.Release.setup/0` runs the migrations, then imports the hidden
gold pages volunteers are tested on and the published eval results
(`evals/published/`, see docs/EVALS.md; both idempotent). `GET /health`
answers 200 when the database does.

## fly.io

`fly.toml` describes the app (one always-on 2 GB machine, health check on
`/health`, migrations as the release command). Nothing is deployed from CI.

```sh
fly launch --no-deploy --copy-config --name glamscribe   # keeps fly.toml
fly postgres create --name glamscribe-db
fly postgres attach glamscribe-db                        # sets DATABASE_URL
fly secrets set SECRET_KEY_BASE=$(mix phx.gen.secret) \
  GOOGLE_CLIENT_ID=... GOOGLE_CLIENT_SECRET=... ADMIN_EMAILS=you@example.org
fly deploy
```

`PHX_HOST` in `fly.toml` is the site's domain (glamscribe.com). Point it at
the app with a certificate per name, then the DNS records `fly certs add`
prints (an A and AAAA record for the apex, a CNAME for www):

```sh
fly certs add glamscribe.com
fly certs add www.glamscribe.com
fly certs check glamscribe.com
```

LiveView accepts sockets from the domain, its `www.` name and
`<app>.fly.dev` (`check_origin` in `config/runtime.exs`). The Google OAuth
client's redirect URI is `https://<PHX_HOST>/auth/google/callback`. If you
pick another app name or domain, change `app` and `PHX_HOST` in `fly.toml`.

Several machines (`fly scale count 2`) work together:
`GlamScribe.Distribution` makes each one an Erlang node (without epmd, on
port 4370: `ERL_AFLAGS` in `fly.toml`) and DNSCluster joins them, so live updates
reach every visitor; bulk downloads live in a bucket every machine reads;
manifest fetches stay at one a second per host across all of them
(`GlamScribe.HostThrottle`, in Postgres). Per-machine limits (API rate
limits, concurrent downloads) apply per machine, so their totals scale with
the count. Size the database for `count x (POOL_SIZE + 2)` connections.

For an IEx console on a running machine (there's no shell to open), attach
a hidden node with the arguments the app wrote at boot:

```sh
fly ssh console --pty -C "/app/erts/bin/erlexec -noshell +fnu -user elixir \
  -boot /app/releases/current/start_clean -boot_var RELEASE_LIB /app/lib \
  -args_file /tmp/remsh.args"
```

The IIIF image cache lives in `/tmp` by default and is rebuilt on demand. To
keep it across deploys, create a volume (`fly volumes create ocr_cache
--size 5`), uncomment the `[[mounts]]` block in `fly.toml` and
`fly secrets set IMAGE_CACHE_DIR=/data/images`.

Bulk downloads (`/collections/<slug>/pages.jsonl`,
`/institutions/<domain>/pages.jsonl`) are gzipped files written by the
`:exports` Oban queue and uploaded to a Tigris bucket (`fly storage create`
sets `BUCKET_NAME` and the `AWS_*` secrets); what the current file is lives
on the collection's or institution's row. `.jsonl.gz` downloads redirect to
presigned bucket URLs valid for ten minutes. `.jsonl` downloads are fetched
from the bucket by the app and sent gzip-encoded, or decompressed for a
client that doesn't accept gzip (the bucket can't be relied on to apply
`response-content-encoding`). They
survive deploys; until a first one exists clients get a `202` with
`Retry-After`. Without the bucket variables they are files in
`COLLECTION_EXPORTS_DIR` on one machine's disk, sent from there.

## Any container host

```sh
docker build -t glamscribe .
docker run --rm \
  -e DATABASE_URL=ecto://postgres:postgres@db.example:5432/glam_scribe \
  -e SECRET_KEY_BASE=... -e PHX_HOST=ocr.example.org \
  -e GOOGLE_CLIENT_ID=... -e GOOGLE_CLIENT_SECRET=... -e ADMIN_EMAILS=... \
  glamscribe -boot /app/releases/current/start_clean -extra --eval "GlamScribe.Release.setup()"
docker run -d -p 8080:8080 --env-file glamscribe.env glamscribe
```

Put TLS in front (the app redirects plain HTTP to HTTPS except for
`/health` and localhost, and trusts `X-Forwarded-Proto`).
