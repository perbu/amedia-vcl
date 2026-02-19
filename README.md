# Amedia S3 Failover Proxy

Varnish VCL that acts as an S3 endpoint. Incoming requests are validated using S3 V4 signatures, then forwarded to the primary backend (RL). If RL returns 5xx, the request is retried against GCS.

## Flow

1. `vcl_recv` — verify client S3 V4 signature, reject non-GET/HEAD, select backend (RL or GCS on restart)
2. `vcl_backend_fetch` — strip client auth headers; the s3 director auto-signs with backend credentials
3. `vcl_deliver` — if RL returned 5xx, restart to fail over to GCS; add observability headers

## Configuration

Credentials are loaded from `/etc/varnish/auth.toml` via `kvstore`. See `auth.toml` for the expected format.

## Running tests

```
PATH=/usr/sbin:/usr/bin:$PATH /usr/bin/varnishtest tests/*.vtc
```
