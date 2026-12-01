# kocw-grab

Archive Team Warrior grab repository for Korea Open CourseWare (KOCW, `https://www.kocw.net/`), scheduled for permanent shutdown at 2026-12-30 24:00 KST (2026-12-30 15:00 UTC).

## Files

- `Dockerfile`: builds on `atdr.meo.ws/archiveteam/grab-base:nss`.
- `pipeline.py`: seesaw pipeline (item dispatch, `wget-at` invocation, WARC digest verification via `CheckIntegrity`, bad-item handling, tracker upload).
- `kocw.lua`: `wget-at` Lua hook handling KOCW JS extraction, `POST /home/vod.do` MP4 URL decryption, `POST /home/search/searchComment.do`, KOCW-scoped asset fetching, and streaming SHA-1 verification.
- `discover_items.py`: stdlib-only Python 3 script to enumerate all `kemId`s from KOCW listings and emit tracker items.

## Item Format

- `kem:<kemId>`: full course capture (course page, `cview.do` redirect, comments, thumbnails, captions, KOCW-hosted documents, `vod.do` resolution, and KOCW-hosted MP4 videos).
- `kem-meta:<kemId>`: course metadata, comments, thumbnails, captions, KOCW-hosted documents, and `vod.do` resolution without downloading MP4 bodies.

Environment toggles for `kocw.lua`:

- `KOCW_SKIP_VIDEO=1`: skip MP4 downloads even for `kem:<kemId>` items.
- `KOCW_BACKFEED_KEY`: optional Archive Team backfeed key for discovered `kem:<kemId>` items (no-op when unset).
- `KOCW_OUTLINKS_BACKFEED_KEY`: optional Archive Team backfeed key for external outlinks (no-op when unset).

## Running Locally

### Docker (Warrior image)

```sh
docker build -t kocw-grab .
docker run --rm -it kocw-grab <your-downloader-nick>
```

### Seesaw (with local `wget-at`)

Requires `seesaw >= 0.8.5` and `GNU Wget 1.21.3-at.20260319.01` or newer at `./wget-at` or `/home/warrior/data/wget-at-nss`.

```sh
run-pipeline3 pipeline.py <your-downloader-nick>
```

### Single-item test with `wget-at`

To test one course directly without a tracker (set `KOCW_SKIP_VIDEO=1` to avoid downloading full MP4s during smoke tests):

```sh
mkdir -p data/test
KOCW_SKIP_VIDEO=1 \
item_dir=data/test \
warc_file_base=kocw-test \
item_names="kem-meta:1000486" \
./wget-at \
  -nv --no-hsts --content-on-error \
  --lua-script kocw.lua \
  -o data/test/wget.log \
  --output-document data/test/wget.tmp \
  --truncate-output -e robots=off \
  --recursive --level=inf --no-parent --page-requisites \
  --span-hosts --wait 1 --random-wait \
  --warc-file data/test/kocw-test \
  --warc-dedup-url-agnostic \
  --impersonate firefox148-h1 \
  --header "Accept-Encoding: identity" \
  "item-name://kem-meta:1000486" \
  "https://www.kocw.net/home/search/kemView.do?kemId=1000486"
```

### Generating an item list

```sh
python3 discover_items.py --check-catalog > items-kem.txt
python3 discover_items.py --item-type kem-meta > items-kem-meta.txt
```

## KOCW URL Mechanics

- Course pages (`https://www.kocw.net/home/search/kemView.do?kemId=<id>`) respond with `302 Found` to `http://www.kocw.net/home/search/kemView.do?kemId=<id>`. Both responses are archived; schemes are preserved rather than force-upgraded because KOCW media/document hosts serve over HTTP.
- Canonical permalinks (`https://www.kocw.net/home/cview.do?cid=<hex>`) respond with `302 Found` to the corresponding `kemView.do` URL.
- Lecture videos appear in inline JS as `f_play('<loc>','<kemId>','<lectureId>',<cId>,'<title>','<num>','<captionUrl>')`. `<loc>` is a Base64 ciphertext token (containing `+`, `/`, `=`) decrypted by `POST https://www.kocw.net/home/vod.do` with `application/x-www-form-urlencoded` body `l=<urlencoded loc>&t=m`, returning the direct MP4 URL on `vod*.kocw.net` or `kocw*.xcache.kinxcdn.com`.
- Lecture documents appear in `f_vewLec('<url>', ...)` and `downDocFile()` `urlToPromise('<url>')`. KOCW-hosted assets (`*.kocw.net`, `*.kocw.or.kr`, `*.kinxcdn.com`) are fetched in-item; external hosts (university LMS servers, YouTube, Google Drive) are recorded as outlinks and not crawled.
- Captions appear in the 7th argument of `f_play` (relative `/home/caption/...` or `http://kocw-n.xcache.kinxcdn.com/res/caption/...`).
- User comments are loaded via `POST https://www.kocw.net/home/search/searchComment.do` with `kemId=<id>`.
