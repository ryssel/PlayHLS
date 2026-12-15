# PlayHLS 2.12.1 (live retry patch)

A patched copy of **PlayHLS 2.12** by bpa, the Lyrion Music Server (LMS) plugin that plays HLS
streams without external transcoding. The protocol handler goes back to Triode (2015).

- **Original plugin:** [bpa-code/bpaplugins](https://github.com/bpa-code/bpaplugins), installed through the repository
  `http://bpa-code.github.io/bpaplugins/repo-playhls-v2.xml`.
- **This patch:** only changes how **live** streams (no `#EXT-X-ENDLIST`) handle HTTP errors. Everything else is
  unchanged from 2.12. The tag `v2.12-upstream` holds the untouched original, so
  `git diff v2.12-upstream` shows the whole patch.

## The problem

Some CDNs occasionally answer a single request with an error. In December 2026, DR's P4 stream
(`drliveradio2.akamaized.net`) did this several times in one morning: 404 on the media playlist,
404 on a segment, or a reset connection.

PlayHLS 2.12 handles this as follows:

| Error | 2.12 |
|---|---|
| Media playlist refetch, any status except 200/597 | closes the stream |
| Segment, status 400-511 (except 504) | aborts the stream |
| Segment, other errors | retries at once, with no limit |

The player stops, and someone has to press play again.

## What 2.12.1 changes

These changes apply to live streams only:

- **Playlist errors:** retried every 3 s, up to 10 times in a row (about 30 s). Already buffered
  segments keep playing in the meantime. A successful fetch resets the counter.
- **Segment errors:** each segment is tried up to 3 times, 1 s apart. If it still fails, it is
  **skipped**, so you hear a short gap (one segment, usually a few seconds) and playback continues.

For non-live (VOD) streams the behaviour stays the same, with one exception: a 4xx segment error is retried 3 times
before the stream is aborted.

All of this is in `HLSPLAY.pm`. The limits are constants at the top of the file (`PL_MAX_RETRIES`,
`PL_RETRY_DELAY`, `CHUNK_MAX_RETRIES`, `CHUNK_RETRY_DELAY`).

## Install through the LMS plugin manager

1. In LMS, go to *Settings → Manage Plugins*.
2. At the bottom, add this URL under *Additional Repositories*:
   `https://github.com/ryssel/PlayHLS/releases/latest/download/repo.xml`
3. Install or update **PlayHLS** to 2.12.1, then restart LMS when asked.

LMS offers whichever repository has the highest version of PlayHLS. If bpa releases a newer
version, LMS will offer that version, and it will not contain this patch unless it was taken upstream.

## Build

```
python build.py
```

This writes `dist/PlayHLS-v<version>.zip` (with a top-level `PlayHLS/` folder) and `dist/repo.xml`
with the zip's SHA1. The version comes from `install.xml`. The zip is reproducible.
`--base-url` changes where `repo.xml` points.

## Tests

```
perl -It/stubs t/live_retry.t ./HLSPLAY.pm
```

These are offline tests with stubbed LMS modules and scripted HTTP responses. The patched code passes all 11
tests. The original 2.12 fails the 6 tests that cover live streams. `t/`, `build.py` and this README are not
part of the plugin zip.

## License

GPL version 2 or (at your option) any later version, the same as the original. The copyright
headers are in the source files, and the full text is in [`LICENSE`](LICENSE).
