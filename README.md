# PlayHLS 2.14.0 (live stream patches)

A patched copy of **PlayHLS 2.12** by bpa, the Lyrion Music Server (LMS) plugin that plays HLS
streams without external transcoding. The protocol handler goes back to Triode (2015).

- **Original plugin:** [bpa-code/bpaplugins](https://github.com/bpa-code/bpaplugins), installed through the repository
  `http://bpa-code.github.io/bpaplugins/repo-playhls-v2.xml`.
- **This patch:** only changes how **live** streams (no `#EXT-X-ENDLIST`) handle HTTP errors and missing segments.
  Everything else is unchanged from 2.12. The tag `v2.12-upstream` holds the untouched original, so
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

## What 2.13.0 adds: missing segments from the backup stream

Skipping a segment still leaves a gap of one segment (about 7 s on DR). Many broadcasters, DR included, list a
**redundant stream** in the master playlist: a second entry with the same `BANDWIDTH` and `CODECS`, from a separate
encoder and CDN path (HLS spec, section 6.2.3). 2.13.0 uses it to fill the gap:

1. When PlayHLS parses the master playlist, it remembers the backup entry for the stream it plays: another entry
   with exactly the same attributes. `BANDWIDTH` and `CODECS` must be present. The mapping is also stored in the
   plugin's preferences, so a stream that LMS resumes after a restart, without reading the master again, still has it.
2. While playing, it keeps a timeline for both streams from `#EXT-X-PROGRAM-DATE-TIME`. DR gives these times in
   whole seconds. Each playlist refetch rounds a different segment start, so intersecting the intervals narrows
   both timelines to about a tenth of a second within minutes. Streams with a tag on every segment give one such
   interval per segment. The backup playlist is fetched once a minute for this (`BACKUP_POLL_INTERVAL`), or every
   half playlist length if that is shorter.
3. When a live segment still fails after its retries, PlayHLS fetches the backup playlist and the one or two backup
   segments that cover the same time. It cuts their AAC (ADTS) frames to exactly that interval and plays the
   result in place of the missing segment.
4. If that is not possible, the segment is skipped as in 2.12.1. This happens with no backup in the master,
   with transports other than AAC in MPEG-TS, without `PROGRAM-DATE-TIME`, when the backup also fails, or when the
   audio format differs. If the backup is a little behind, PlayHLS tries again every 2 s.
5. Playback never waits long for the backup. Each missing segment may wait as long as the audio buffered ahead
   of it lasts, less 2 s, and at most 20 s (`BACKUP_MAX_WAIT`). That audio is the rest of the playing segment plus
   the segments already fetched or being filled from the backup. Requests time out before that. With less than
   3 s to spare, it still waits 3 s (`BACKUP_EMPTY_WAIT`, since 2.14.0; 2.13.0 skipped at once), unless the
   backup's last request failed: then it is skipped at once. When the time is up, PlayHLS uses the part the
   backup covers, or skips the segment.

The segment numbers on the two streams differ, and their segment boundaries do not line up (on DR they are about
2.5 s apart). That is why the matching uses time and not sequence numbers. On live data from 17 DR channels, a segment rebuilt
this way correlates at 0.98-1.00 with the original. After 4 minutes of playing it is within 0.03-0.18 s of the original,
and after 10 minutes the P4 test was within 0.02 s. The log shows
`Using backup stream for segment [N] (offset ... s, timing +/- ... s)` at warn level, and an error only when a
segment is really skipped.

Streams without a backup entry behave exactly as in 2.12.1.

## What 2.14.0 adds: the backup stream takes over when the playlist fails

On 17 December 2026 DR's normal P4 media playlist answered 404 for 76 s. 2.13.0 only fills single missing
segments, so it retried the playlist while the buffer ran dry, and there was silence. 2.14.0 lets the backup
stream carry playback until the normal playlist is back:

1. From the first failed fetch of the normal playlist (live stream, backup known, AAC in MPEG-TS, with
   `PROGRAM-DATE-TIME`), PlayHLS continues the chunk list from the backup once the retry has failed too or 4 s
   have passed (`FAILOVER_GRACE`), and the audio ahead is down to two segments (`FAILOVER_LOW_SEGS`), so a single
   failed fetch changes nothing you hear. Each new chunk gets the next chunk
   number of the normal stream and a start time continued from its timeline at the average segment length. It
   is filled from the backup segments that cover that time, as in 2.13.0, so the chunks join without gap or
   overlap. Chunks are only made as far as the backup playlist reaches.
2. The normal playlist is still retried every 3 s. As long as the backup playlist advances (within 30 s) and
   its segments can be used, the stream stays open past the 10 retries. If both fail, it closes as before.
3. When the normal playlist is back and has reached the chunks made from the backup, the ones not fetched yet
   are fetched from the normal stream again, and new chunks follow as usual. If it answers but is behind, the
   backup keeps going until it catches up. If its segment numbers jumped (encoder restart), it continues from
   the normal segment at the time the backup reached. If it ended (`EXT-X-ENDLIST`), the failover stops.
   If the chunks made at the average segment length drifted from the normal numbering (segment lengths vary),
   they are renumbered, as far as the lengths in the playlist can explain it.
   With a backup that can take over, the live playlist times out after 10 s (5 s during failover) and a segment
   after 10 s; a segment server that does not answer at all goes to the backup after the first attempt. While
   the backup plays, chunks keep being made every 2 s even if a playlist request hangs.
4. The log (warn level) shows one line when the backup takes over, the first `Using backup stream` line, and
   one line when the normal playlist is back, with how many segments came from the backup. While the backup
   plays, the playlist retry is logged at warn every 20th attempt. When the backup cannot be used, the reason is
   now part of the skip or refusal line.

## Install through the LMS plugin manager

1. In LMS, go to *Settings → Manage Plugins*.
2. At the bottom, add this URL under *Additional Repositories*:
   `https://github.com/ryssel/PlayHLS/releases/latest/download/repo.xml`
3. Install or update **PlayHLS** to 2.14.0, then restart LMS when asked.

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
perl -It/stubs t/backup_stream.t ./HLSPLAY.pm ./HLSPL.pm
```

These are offline tests with stubbed LMS modules and scripted HTTP responses. `live_retry.t` (11 tests) covers the
retries. The original 2.12 fails the 6 tests that cover live streams. `backup_stream.t` (157 tests) covers the
timeline, the ADTS cutting, the backup path with its fallbacks, the playlist failover (outage with the backup
carrying playback, switch back, both down, backup stalled or unusable), and how the backup is picked from the master playlist. `t/`, `build.py` and this README are not
part of the plugin zip.

## License

GPL version 2 or (at your option) any later version, the same as the original. The copyright
headers are in the source files, and the full text is in [`LICENSE`](LICENSE).
