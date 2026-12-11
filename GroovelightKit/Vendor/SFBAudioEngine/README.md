# SFBAudioEngine (patched)

Upstream: <https://github.com/sbooth/SFBAudioEngine> v0.14.0, revision
`7dea577e74723a182189687ab84d962c4607c3d5`.

Vendored because upstream has an unguarded `front()` on an empty channel list while reading an
ID3v2 `RVA2` (relative volume) frame. A malformed frame with only the identification string and
no channel entries makes libc++ abort the whole process — not an exception that can be caught —
so a library scan of AIFF files tagged by some DJ tools crashes the app.

## Patch

`Sources/CSFBAudioEngine/Metadata/SFBAudioMetadata+TagLibID3v2Tag.mm`, in
`addMetadataFromTagLibID3v2Tag:`:

```objc
if (!channels.isEmpty() &&
    !channels.contains(TagLib::ID3v2::RelativeVolumeFrame::MasterVolume)) {
    channelType = channels.front();
}
```

With no channels there is no volume adjustment to read, so the frame is ignored.

`Tests/MalformedID3Tests.swift` in GroovelightKit exercises the path with a generated AIFF
containing such a frame.

## Second patch: a negative seek must not abort

`Sources/CSFBAudioEngine/Input/SFBFileInputSource.m`, in `seekToOffset:error:`, an
`NSParameterAssert(offset >= 0)` aborted the app when libsndfile probed a malformed or truncated
AIFF header and asked to seek before the start of the file (a background library analysis hit it).
It now logs, sets `EINVAL` and returns `NO` instead.

Both changes are local patches; everything else is upstream 0.14.0.

## Updating

When bumping the dependency, replace this folder with the new upstream checkout (minus `.git`),
re-apply the guard if upstream still lacks it, and run the test. Keep `LICENSE.txt` and
`LICENSES/` with the copy.
