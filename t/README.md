# Tests

Offline tests for the live-stream retry fix. LMS modules are replaced by minimal stubs in `t/stubs`,
and `http_request` returns a scripted list of HTTP status codes.

    perl -It/stubs t/live_retry.t ./HLSPLAY.pm
    perl -It/stubs t/backup_stream.t ./HLSPLAY.pm ./HLSPL.pm

`t/live/` holds a network test harness against real DR streams and a parity check against 2.12.1
(see `t/live/README.md`).

The `t/` folder is not part of the plugin and must not be copied to LMS.
