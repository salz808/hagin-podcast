#!/bin/bash
# Weekly updater for the Kenneth E. Hagin "Holy Spirit" podcast feed.
# - Re-fetches the YouTube playlist (detects new videos)
# - Merges new entries into meta.jsonl
# - Downloads audio for any missing episodes (48K mono MP3, retries)
# - Regenerates feed.xml + index.html, prunes dropped episodes
# - Commits and pushes to salz808/hagin-podcast if anything changed
# Safe to re-run; exits non-zero if the playlist fetch fails so a
# half-finished state is never published.
set -u
cd ~/workspace/hagin-podcast || exit 1
YTDLP=~/workspace/bin/yt-dlp
PLAYLIST="https://youtube.com/playlist?list=PLBN-DS-poGHDNRwP2adabqE4I1InUW3cx"
LOG=update.log
exec >>"$LOG" 2>&1
echo "=== update run: $(date -u +%FT%TZ) ==="

# 1. Refresh the playlist listing.
"$YTDLP" -J --flat-playlist "$PLAYLIST" > playlist_flat.json 2>playlist_flat.err
if [ ! -s playlist_flat.json ] || ! python3 -c "import json; json.load(open('playlist_flat.json'))" 2>/dev/null; then
  echo "ERROR: playlist fetch failed, aborting"
  exit 1
fi

# 2. Merge any new videos into meta.jsonl (keeps existing rows as-is).
python3 - <<'EOF'
import json
flat = json.load(open('playlist_flat.json'))
existing = {}
order = []
for line in open('meta.jsonl'):
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    if isinstance(d, dict) and d.get('id'):
        existing[d['id']] = d
        order.append(d['id'])
added = 0
for e in flat.get('entries') or []:
    vid = e.get('id')
    if not vid or vid in existing:
        continue
    existing[vid] = {
        'id': vid,
        'title': e.get('title'),
        'duration': e.get('duration'),
        'upload_date': None,
        'timestamp': e.get('timestamp'),
        'description': '',
        'uploader': e.get('uploader'),
        'channel': e.get('channel'),
        'channel_id': e.get('channel_id'),
        'thumbnails': e.get('thumbnails') or [],
        'webpage_url': e.get('url'),
    }
    order.append(vid)
    added += 1
with open('meta.jsonl', 'w') as f:
    for vid in order:
        f.write(json.dumps(existing[vid]) + '\n')
print(f"meta.jsonl: {len(order)} videos, {added} new")
EOF

# 3. Download audio for episodes missing an MP3.
python3 - <<'EOF' > missing_ids.txt
import json, glob, os
have = set()
for f in glob.glob('episodes/*.mp3'):
    stem = os.path.basename(f)[:-4]
    vid = stem.split('-', 1)[1] if '-' in stem else stem
    have.add(vid)
missing = []
for line in open('meta.jsonl'):
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    if isinstance(d, dict) and d.get('id') and d['id'] not in have:
        missing.append(d['id'])
print(' '.join(missing))
EOF
MISSING=$(cat missing_ids.txt)
if [ -n "$MISSING" ]; then
  for id in $MISSING; do
    echo "== downloading $id"
    "$YTDLP" -x --audio-format mp3 --audio-quality 48K --no-playlist \
      --ignore-errors --write-info-json \
      --retries 10 --retry-sleep 10 \
      --sleep-interval 3 --max-sleep-interval 10 \
      -o "episodes/%(upload_date)s-%(id)s.%(ext)s" \
      "https://www.youtube.com/watch?v=$id" 2>&1 | tail -1
  done
else
  echo "no missing episodes"
fi

# 4. Regenerate the feed.
python3 generate_feed.py || exit 1

# 5. Prune episode files no longer in the feed.
python3 - <<'EOF'
import glob, os, re
feed = open('feed.xml').read()
keep = set(re.findall(r'/episodes/([^"/]+)', feed))
for f in glob.glob('episodes/*'):
    name = os.path.basename(f)
    base = name.rsplit('.', 1)[0]
    # keep the file if its mp3 name is referenced (info.json shares the stem)
    stem = name[:-5] if name.endswith('.info.json') else name[:-4]
    if stem + '.mp3' not in keep and name not in keep:
        print('pruning', name)
        os.remove(f)
EOF

# 6. Publish if anything changed.
git add -A
if git diff --cached --quiet; then
  echo "no changes to publish"
else
  git commit -m "Update Hagin feed $(date -u +%F)" || exit 1
  git push || exit 1
  echo "pushed updates"
fi
echo "=== update done: $(date -u +%FT%TZ) ==="
