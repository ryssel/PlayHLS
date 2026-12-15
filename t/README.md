# Tests

Offline tests for the live-stream retry fix. LMS modules are replaced by minimal stubs in `t/stubs`,
and `http_request` returns a scripted list of HTTP status codes.

    perl -It/stubs t/live_retry.t ./HLSPLAY.pm

The `t/` folder is not part of the plugin and must not be copied to LMS.
