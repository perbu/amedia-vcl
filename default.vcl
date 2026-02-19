vcl 4.1;

import s3;

backend default none;

# Amedia S3 Failover Proxy
#
# Varnish presents itself as an S3 endpoint. Requests are validated,
# then forwarded to the primary backend (Redpill-Linpro). If RL fails,
# the request is restarted against the fallback (GCS).

# -------------------------------------------------------------------
# Initialization: set up client verifier and backend directors
# -------------------------------------------------------------------

sub vcl_init {
    # Signer for validating incoming client S3 V4 signatures
    new client = s3.signer();
    client.set_access_key("client-secret-key", "client-access-key-id");
    client.set_region("us-east-1");

    # Primary backend: Redpill-Linpro (S3-compatible)
    new rl = s3.director(
        "rl-bucket",
        "eu-north-1",
        "s3.rl-endpoint.example.com"
    );
    rl.set_access_key("rl-secret-key", "rl-access-key-id");

    # Fallback backend: Google Cloud Storage (S3 interop)
    new gcs = s3.director(
        "gcs-bucket",
        "auto",
        "storage.googleapis.com"
    );
    gcs.set_access_key("gcs-secret-key", "gcs-access-key-id");
    gcs.set_provider(gcp);
}

# -------------------------------------------------------------------
# Client request handling
# -------------------------------------------------------------------

sub vcl_recv {
    # Validate the client's S3 V4 signature
    if (!client.verify()) {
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
