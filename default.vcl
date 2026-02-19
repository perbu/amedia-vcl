vcl 4.1;

import s3;
import kvstore;

backend default none;

# Amedia S3 Failover Proxy
#
# Varnish presents itself as an S3 endpoint. Requests are validated,
# then forwarded to the primary backend (Redpill-Linpro). If RL fails,
# the request is restarted against the fallback (GCS).

# -------------------------------------------------------------------
# Initialization: load credentials and set up backends
# -------------------------------------------------------------------

sub vcl_init {
    # Load credentials from external config
    new auth = kvstore.init();
    auth.init_conf("/etc/varnish/auth.toml");

    # Signer for validating incoming client S3 V4 signatures
    new client_signer = s3.signer();
    client_signer.set_access_key(
        auth.get("client_aws_secret_access_key"),
        auth.get("client_aws_access_key_id")
    );
    client_signer.set_region("us-east-1");

    # Primary backend: Redpill-Linpro (S3-compatible)
    new rl = s3.director(
        "api.ece.avis.prod",
        "eu-north-1",
        "https://situla.bitbit.net"
    );
    rl.set_access_key(
        auth.get("rl_aws_secret_access_key"),
        auth.get("rl_aws_access_key_id")
    );

    # Fallback backend: Google Cloud Storage (S3 interop)
    new gcs = s3.director(
        "api-avis-ece",
        "auto",
        "https://storage.googleapis.com"
    );
    gcs.set_access_key(
        auth.get("gcs_aws_secret_access_key"),
        auth.get("gcs_aws_access_key_id")
    );
    gcs.set_provider(gcp);
}

# -------------------------------------------------------------------
# Client request handling
# -------------------------------------------------------------------

sub vcl_recv {
    # Validate the client's S3 V4 signature
    if (!client_signer.verify(0s)) {
        return (synth(403, "Forbidden"));
    }

    # Read-only: reject anything that isn't GET or HEAD
    if (req.method != "GET" && req.method != "HEAD") {
        return (synth(405, "Method Not Allowed"));
    }

    # Backend selection with failover
    if (req.restarts > 0) {
        # Previous attempt to RL failed — use GCS
        set req.backend_hint = gcs.backend();
        set req.http.X-Backend = "gcs";
    } else {
        set req.backend_hint = rl.backend();
        set req.http.X-Backend = "rl";
    }

    return (pass);
}

# -------------------------------------------------------------------
# Backend request: clean up client auth headers before the director
# auto-signs with backend credentials.
# -------------------------------------------------------------------

sub vcl_backend_fetch {
    unset bereq.http.Authorization;
    unset bereq.http.X-Amz-Date;
    unset bereq.http.X-Amz-Content-Sha256;
}

# -------------------------------------------------------------------
# Deliver to client: failover logic and observability headers
# -------------------------------------------------------------------

sub vcl_deliver {
    # Per-request failover: if RL returned 5xx, restart to try GCS
    if (resp.status >= 500 && req.restarts == 0 && req.http.X-Backend == "rl") {
        return (restart);
    }

    # Observability headers
    set resp.http.X-Backend = req.http.X-Backend;
    if (req.restarts > 0) {
        set resp.http.X-Failover = "true";
    }
}

# -------------------------------------------------------------------
# Synthetic error responses
# -------------------------------------------------------------------

sub vcl_synth {
    if (resp.status == 403) {
        set resp.http.Content-Type = "application/xml";
        synthetic({"<?xml version="1.0" encoding="UTF-8"?>
<Error>
    <Code>AccessDenied</Code>
    <Message>Access Denied</Message>
</Error>
"});
        return (deliver);
    }

    if (resp.status == 405) {
        set resp.http.Content-Type = "application/xml";
        synthetic({"<?xml version="1.0" encoding="UTF-8"?>
<Error>
    <Code>MethodNotAllowed</Code>
    <Message>The specified method is not allowed.</Message>
</Error>
"});
        return (deliver);
    }
}
