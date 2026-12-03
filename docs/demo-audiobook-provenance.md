# Isolated review audiobook contract

This follow-up changes the isolated demo library from exactly two Arrify narration guides to exactly four approved audiobooks. It preserves both existing guides and adds complete, authentic public-domain recordings. Production libraries, production artwork, channels, user progress and playback behavior are outside this change.

**Do not merge or import while build 62's release worker or beta submission still uses the two-guide contract.** Build 62's pinned source `d078ab8808f63226d0d58ccf79f0434b96f3bbde` deliberately remains unchanged. This follow-up must be separately reviewed and qualified. Coordinate the demo catalog import with the new exact contract before the next beta submission.

## Approved catalog

| Title | Author | Recording | Runtime |
| --- | --- | --- | --- |
| Welcome to Arrify | Arrify | Existing original generated guide; preserve existing item/media | Existing duration |
| A Guide to Listening | Arrify | Existing original generated guide; preserve existing item/media | Existing duration |
| Alice's Adventures in Wonderland | Lewis Carroll | LibriVox version 7, Craig Franklin, 2020 | 03:09:52 |
| The Adventures of Sherlock Holmes | Arthur Conan Doyle | Original LibriVox collaborative recording, 2007 | 10:17:59 |

`tools/testflight_beta_review.py` requires exactly these four title/author pairs, four distinct nonempty item IDs, finite positive durations and classic runtimes within 60 seconds of the published recording. It rejects missing, extra, duplicate and substituted titles, wrong authors and a short tutorial relabelled as a classic. The six original music tracks gate, demo account session revocation, Apple review state guards and distribution rules remain unchanged. Metadata/duration checks complement the import's byte-level verification; they do not prove recording authenticity by themselves.

## Primary provenance

LibriVox's [public-domain policy](https://librivox.org/pages/public-domain/) declares both its source texts and its recordings public domain in the USA. The exact catalog entries link the recording files hosted by Internet Archive:

- [Alice's Adventures in Wonderland, version 7](https://librivox.org/alices-adventures-in-wonderland-version-7-by-lewis-carroll/) — [Internet Archive item](https://archive.org/details/alicesadventuresinwonderland_2005_librivox), marked Public Domain Mark 1.0; English narration by Craig Franklin. Original text published in 1865. Exact file: `AliceWonderland_librivox.m4b`, 91,162,269 bytes, Archive MD5 `368e79989f3c43aeeb7b57f29817de47`, SHA-1 `81bafe9a8c1332b36459311c701ea10300497cda`, verified download SHA-256 `94bdd48d7857f169fe5e532f32bbba30448e7f7675dfc0044cca5fa0a0498e79`.
- [The Adventures of Sherlock Holmes](https://librivox.org/the-adventures-of-sherlock-holmes/) — [Internet Archive item](https://archive.org/details/adventures_holmes), marked Public Domain and described as a LibriVox recording of a public-domain text. Twelve English stories originally published in 1891–1892, read by LibriVox volunteers. Exact file: `Adventures of Sherlock Holmes_librivox.m4b`, 295,730,637 bytes, Archive MD5 `88f8ec7fb6dd665f5307cedeb4dd7fe8`, SHA-1 `fffe7f53879d434c30b97c5f3f193b34aadcbc9d`, verified download SHA-256 `f788aafe129cfd846abe23655d545071d43c58288df08767694dc0b0019e5833`.

The staged import evidence must contain final SHA-256 hashes, original metadata receipts, chapter/duration checks and generated cover provenance. Audio is downloaded unchanged from the exact linked editions. No commercial recording, narration imitation, relabelled tutorial, or replacement of existing guide audio is allowed. The cited public-domain declaration is specific to the USA; do not describe it as a verified worldwide copyright determination.

## Deployment contract

1. Wait until build 62 no longer depends on the old demo gate. Keep this branch isolated until then; do not advance main under the active release.
2. Review and qualify this exact follow-up source and the complete audio/cover provenance. Record all source hashes. Capture consistent backups of isolated demo ABS SQLite config and Arrify demo data, existing item IDs, guide file hashes, covers and metadata. Do not touch production ABS or restore old databases as ordinary rollback.
3. Use only existing `review-books:8080`, isolated library `c0fa74c6-471e-46e3-afb7-9e6be2b058c1`, folder `d1a2070c-a5ff-4b81-afe0-7babecab5e51` (`/audiobooks`). Existing tutorials remain under `/audiobooks/Arrify/` unchanged.
4. Prepare each complete classic folder outside the watched media root, verify hashes, then install additively into `/srv/arrify-demo/audiobooks/media/<Author>/<Title>/` without replacing an existing path. Include the original M4B and its separately reviewed cover. Retain original recording bytes and proper reader credit. Alternative ABS multipart `/api/upload` requires exact library/folder/title/author fields, but it can replace same-named files; guarded filesystem installation is preferred.
5. Request authenticated `POST /api/libraries/<library-id>/scan`; a 200 response means scan accepted, not finished. Poll authenticated library items until the exact four approved items exist. No service restart is necessary. Normalize only the two new items' metadata using `PATCH /api/items/<id>/media`, retaining real title/author/narrator, then upload only their corresponding covers using multipart `POST /api/items/<id>/cover`. The provider login must assert isolated origin/library and revoke its own session in `finally`, without logging tokens.
6. Verify through the limited Arrify review account that the exact contract passes, artwork is valid/authenticated, both classic files/chapters have expected lengths, and the original tutorial IDs/audio/progress are unchanged. No artificial progress or queue changes to fabricate Continue Listening. Readiness does not require playing content or claiming listening quality was physically tested.
7. Run beta submission only with the reviewed contract source and a matching demo catalog. Partial import, unknown catalog additions or stale old-source submission must stop rather than relax counts.

Rollback is additive removal of only the two verified new ABS items and their corresponding new media directories, after confirming they are idle and preserving any new test data for review. Restore covers/metadata only if this change altered them. Never remove tutorials, import production channels, or restore a historical account database. Reverting the source contract to two books and reverting the demo catalog must be coordinated; do not leave code and live content mismatched.
