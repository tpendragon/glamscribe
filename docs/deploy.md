# Deploying

The coordinator ships as one Docker image (`Dockerfile`): a Phoenix release
and the volunteer browser worker. It needs Postgres and nothing else:
volunteers do all the OCR, and fetch every model (page models and OCR
models) from Hugging Face.

CI builds the image on every pull request and pushes it to
`ghcr.io/tpendragon/ocr_runner` on `main`
(`.github/workflows/build-docker-image.yml`).

## Environment

| Variable | Required | Notes |
| --- | --- | --- |
| `DATABASE_URL` | yes | `ecto://user:pass@host:5432/ocr_runner` |
| `SECRET_KEY_BASE` | yes | `mix phx.gen.secret` |
| `PHX_HOST` | yes | public hostname, used for generated URLs |
| `PORT` | no | HTTP port inside the container, default `8080` |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | yes | admin sign-in |
| `ADMIN_EMAILS` | yes | comma-separated admin accounts |
| `POOL_SIZE` | no | database connections |
| `ECTO_IPV6` | no | `true` to reach Postgres over IPv6 (fly) |
| `IMAGE_CACHE_DIR` | no | IIIF image cache, default `/tmp/ocr_runner/images` |
| `COLLECTION_EXPORTS_DIR` | no | pre-generated collection downloads, default `/tmp/ocr_runner/exports` |
| `CLIENT_IP_HEADER` | no | header with the real client IP behind the proxy (per-client download limits), default `fly-client-ip`; set it empty when not behind a proxy that always sets it |
| `OCR_VOLUNTEER_REGISTRATION` | no | anyone may register at `/contribute`; `closed` turns that off |
| `OCR_VOLUNTEER_GOLD_RATE` | no | share of leases that are hidden gold pages (default `0.1`); they catch bad readers |

Migrations run with `/app/bin/migrate`, which also imports the hidden gold
pages volunteers are tested on (idempotent); the server starts with
`/app/bin/server` (the image's default command). `GET /health` answers 200
when the database does.

## fly.io

`fly.toml` describes the app (one always-on 2 GB machine, health check on
`/health`, migrations as the release command). Nothing is deployed from CI.

```sh
fly launch --no-deploy --copy-config --name ocr-runner   # keeps fly.toml
fly postgres create --name ocr-runner-db
fly postgres attach ocr-runner-db                        # sets DATABASE_URL
fly secrets set SECRET_KEY_BASE=$(mix phx.gen.secret) \
  GOOGLE_CLIENT_ID=... GOOGLE_CLIENT_SECRET=... ADMIN_EMAILS=you@example.org
fly deploy
```

If you pick another app name, change `app` and `PHX_HOST` in `fly.toml`.

The IIIF image cache lives in `/tmp` by default and is rebuilt on demand. To
keep it across deploys, create a volume (`fly volumes create ocr_cache
--size 5`), uncomment the `[[mounts]]` block in `fly.toml` and
`fly secrets set IMAGE_CACHE_DIR=/data/images`.

Collection downloads (`/collections/<slug>/pages.jsonl`) are files written
by the `:exports` Oban queue on the web node and served from its disk. In
`/tmp` they are regenerated after each deploy (clients get a `202` with
`Retry-After` meanwhile); on the same volume
(`fly secrets set COLLECTION_EXPORTS_DIR=/data/exports`) they survive
deploys.

## Any container host

```sh
docker build -t ocr-runner .
docker run --rm \
  -e DATABASE_URL=ecto://postgres:postgres@db.example:5432/ocr_runner \
  -e SECRET_KEY_BASE=... -e PHX_HOST=ocr.example.org \
  -e GOOGLE_CLIENT_ID=... -e GOOGLE_CLIENT_SECRET=... -e ADMIN_EMAILS=... \
  ocr-runner /app/bin/migrate
docker run -d -p 8080:8080 --env-file ocr-runner.env ocr-runner
```

Put TLS in front (the app redirects plain HTTP to HTTPS except for
`/health` and localhost, and trusts `X-Forwarded-Proto`).
