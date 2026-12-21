# grimmory.koplugin

> [!WARNING]
> This is ALPHA software and WILL have bugs or other inadvertent behaviors.
> 
> Beware, that makes you an ALPHA tester.  This software may require you to
> erase data on your device, or on your Grimmory server.
>
> Please report any bugs or issues.

Read your books from Grimmory, sync your shelves, and track reading
progress automatically.

## Installation

Download the [latest release][latest-plugin] file and extract it to
your KOReader plugin folder.  Then, restart KOReader.

The Grimmory plugin is under "Tools" (🛠️) for configuration.

## Updating

Updating can either be done manually by replacing the plugin folder
in KOReader with the [latest release][latest-plugin] or by using the
built-in updater.

The updater may be found at:

**Tools** -> **Grimmory** -> **About Grimmory Sync**

From that menu you may **Check for Updates** and update the plugin
to the latest release.

> [!TIP]
> You must restart KOReader to see the updates apply.

## Sync Commands

Use **Tools** -> **Grimmory** -> **Quick Sync Now** for everyday syncing.
It uploads pending reading sessions for books already linked to Grimmory and
downloads missing books from the configured source shelves into the download
directory. The **Sync Reading Sessions** and **Download Books** settings still
apply.

Quick sync skips book uploads, metadata downloads, annotations, reading progress,
shelf/collection updates, automatic matching of unlinked books, and removal of
old downloads. Existing books are left untouched. New books use their embedded
metadata until a full sync imports Grimmory's metadata and updates collections.
It still checks the paginated catalog for missing books, so its duration depends
on library size and the number of new downloads.

**Sync Everything Now** retains the full synchronization workflow. It fetches
the catalog and complete book metadata in one bulk request, reusing those details
for local copies instead of making a separate metadata request for every book.
This uses more memory for the catalog response on large libraries. If bulk reads
are unavailable, it falls back to the paginated catalog and individual metadata
requests. Book files and reading sessions are still transferred individually.
Automatic sync and **Sync Open Book Now** retain their existing behavior.

## Reading Sessions

Reading sessions record how long you read a book, and how far you got, and
push them to Grimmory so your reading statistics stay up to date.

The settings live under:

**Tools** -> **Grimmory** -> **Sync Reading Sessions**

Sessions are collected from page turns while you read and are only sent
once a session has ended, so a session that is still in progress is never
reported twice.

The pages you started and finished on are sent as the session location,
which Grimmory shows in the reading session list.

During a full sync, books with recorded reading activity that are already
known to the plugin are automatically matched to Grimmory using ISBN or
ASIN, even if they were copied manually or downloaded through OPDS.
Matching local files are also reused during downloads, including files
with different names or outside the download folder. This does not scan
the device for books the plugin has never tracked.

ISBN/ASIN matches are linked for reading sessions. Because the server does not
provide a reliable file hash with its catalog records, these matches remain
session-only: the plugin cannot prove that the local file has the same bytes as
the Grimmory book. It does not download a second copy just to verify a match.
Progress and annotations are left untouched for session-only links, which the
sync summary identifies. Existing linked books and plugin-managed downloads
retain their normal progress and annotation sync behavior.

The plugin records ownership only for files it successfully downloads. Cleanup
can remove those files when they are no longer on a selected shelf, provided
their content still matches the recorded download. Manually copied, sideloaded,
or changed files are not treated as plugin-managed and are not deleted by
download cleanup. Pre-existing downloads without an ownership record are
retained conservatively. A refresh of a session-only link is refused if the
downloaded file differs, even when its filename extension matches.

Unlinked reading activity is kept for a later sync. Missing or changed files
are not automatically linked.

Short sessions can be filtered out with:

**Tools** -> **Grimmory** -> **Reading Session Thresholds**

- **Minimum Session Seconds** — sessions shorter than this are skipped
  (30 seconds by default).
- **Minimum Session Pages** — sessions covering fewer pages than this are
  skipped (disabled by default).

Skipped sessions are dropped permanently and are not retried on the next
sync.

## Downloading Multiple Shelves

Use **Tools** -> **Grimmory** -> **Download Configuration** ->
**Download Multiple Shelves** to select shelves for a one-time batch. Each
shelf is saved in its own folder under the configured download directory. A
book on multiple selected shelves is copied into each corresponding folder.
Shelf folder names include the shelf ID so they remain stable when shelf names
collide or the shelf list changes.
Downloads run sequentially, are tracked by the plugin like regular downloads,
and report individual failures without stopping the rest of the batch. This
manual action does not change the shelves or single-folder behavior used by
regular sync.

## Book Metadata

The plugin copies Grimmory's title, authors, series and series number,
language, description, and categories and tags (as keywords) into KOReader.
This works for PDFs and other downloaded books, including **Download Multiple
Shelves**. A full sync updates metadata for existing, unchanged batch copies
even if their shelves aren't selected for regular downloads. **Sync Open
Book** updates an individual linked copy. Neither action needs to redownload
the book to update its metadata. Session-only links are skipped.

Metadata is stored in KOReader's custom metadata sidecar. Missing fields from
Grimmory do not erase local values, and edits made in KOReader take precedence.
The book file itself is unchanged, so these details do not appear in
PocketBook's built-in library or in other reading apps.

## Uploading Books

KOReader can save a Wikipedia article as an EPUB, and those files always
land in the same folder on the device.  The plugin can watch that folder,
upload anything it finds to Grimmory, and delete the local copy once
Grimmory has processed the book.

Turn it on with:

**Tools** -> **Grimmory** -> **Upload Books**

Then configure it under:

**Tools** -> **Grimmory** -> **Upload Configuration**

- **Upload Folder** — the folder that is watched for new books.  Point it
  at the folder KOReader saves Wikipedia articles into.  It cannot be the
  download folder (or a folder inside it), and books that live in the
  download folder are never uploaded.
- **Target Library** — the Grimmory library (and library path) the books
  are uploaded into.
- **Target Shelf** — an optional shelf the uploaded books are added to.
- **Delete Local Copy After Upload** — removes the file from the device
  once the book exists in Grimmory (enabled by default).

Uploads happen as part of a normal sync.  Only book files are uploaded
(EPUB, PDF, CBZ, CBR, CB7, MOBI, AZW, AZW3, FB2 and DJVU), and files that
were written moments ago are left for the next sync so a half-written
file is never sent.

A local copy is only deleted after Grimmory has finished processing the
book and, when a shelf is configured, after the book has been added to
that shelf.  If Grimmory rejects the file because it already holds a book
with that name, the local copy is only removed when that book really is
the same one.  Anything else keeps the file on the device so the next
sync can try again.

## License

Distributed under the terms of the [AGPL-3.0 License](./LICENSE).

[latest-plugin]: https://github.com/guerrerotook/grimmory.koplugin/releases/latest/download/grimmory.koplugin.zip
