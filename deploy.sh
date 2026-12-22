#!/usr/bin/env bash
# deploy.sh — rebuild the public dashboard data on this Mac and push to GitHub Pages.
# Run manually any time, or via the daily launchd job. Network steps are best-effort:
# if VOLM/Withings are unreachable, the last good data is kept and the rest still deploys.
set -uo pipefail

SITE="$HOME/repos/dash-site"
APE="$HOME/forge/projects/APE"
CHAD_OS="$HOME/knowledge/CHAD_OS"
VENV="$APE/.venv311/bin/python"
PED_SRC="$SITE/private/ped-cycles.json"   # owner's exported cycle (gitignored); optional
LOG(){ echo "[$(date '+%H:%M:%S')] $*"; }

cd "$SITE" || { echo "no site dir"; exit 1; }

# 0) PRESCRIPTION CONFIG — this file's home is upstream in the engine
# repo. This copy exists only so the site can display current values;
# it is refreshed here on every deploy and never written back upstream.
#
# 2026-08-17 todo fix: docs/calibration_tool.md states landing a config
# edit "is a normal commit in this repository, made by a human" -- but
# this step used to `cp` straight from the engine's working tree with no
# check that the file was actually committed. A local, uncommitted edit
# (mid-review, or someone just poking at the calibration tool) could
# reach this public site on the next scheduled run before a human ever
# committed it. Chad's call: skip the copy and keep the last published
# value rather than block the whole scheduled deploy job over one
# uncommitted file.
if [ -f "${APE}/tools/prescription_config.json" ]; then
  if ( cd "$APE" && git diff --quiet HEAD -- tools/prescription_config.json ) 2>/dev/null; then
    cp "$APE/tools/prescription_config.json" "$SITE/prescription_config.json"
    LOG "prescription config refreshed from engine"
  else
    LOG "prescription config has uncommitted changes in the engine repo — skipping refresh, keeping last published value"
  fi
fi

# 1) TRAINING — rebuild the card data file. VOLM sync is OPT-IN (--sync only),
# because each sync consumes a short-lived VOLM token. Default deploy just
# republishes the last-synced data — no VOLM call.
if [ "${1:-}" = "--sync" ]; then
  LOG "training: VOLM sync (--sync given)"
  ( cd "$APE" && "$VENV" -c "from app.api.routes.sync import run_sync; run_sync()" ) \
    || LOG "  sync failed (rate limit / offline) — keeping last data"
else
  LOG "training: skipping VOLM sync (no --sync) — republishing last data"
fi
LOG "training: build card data"
( cd "$APE" && "$VENV" tools/build_card_data.py ) \
  || LOG "  build_card_data failed — keeping last data"
[ -f "$CHAD_OS/tools/workout-card.data.js" ] && cp "$CHAD_OS/tools/workout-card.data.js" "$SITE/workout-card.data.js"

# 1b) CALIBRATION — read-only projection of calibration lock state (D-08,
# plan 05.2-01). The build script never imports any write-capable
# analytics module and opens volm.duckdb read-only; this is the ONLY path
# calibration state reaches dash-site, and it is one-way.
LOG "calibration: build calibration data"
( cd "$APE" && "$VENV" tools/build_calibration_data.py ) \
  || LOG "  build_calibration_data failed — keeping last data"
[ -f "$CHAD_OS/tools/calibration-data.js" ] && cp "$CHAD_OS/tools/calibration-data.js" "$SITE/calibration-data.js"

# cache-bust: stamp the data.js <script src> so browsers always fetch the fresh copy
# (GitHub Pages sets long cache TTLs; without a version query the card never updates).
STAMP=$(date +%Y%m%d%H%M%S)
sed -i '' -E "s#workout-card\.data\.js(\?v=[0-9]+)?#workout-card.data.js?v=$STAMP#" "$SITE/workout.html" \
  && LOG "training: cache-busted workout.html (v=$STAMP)"
sed -i '' -E "s#workout-card\.data\.js(\?v=[0-9]+)?#workout-card.data.js?v=$STAMP#" "$SITE/workout2.html" \
  && LOG "training: cache-busted workout2.html (v=$STAMP)"
sed -i '' -E "s#workout-card\.data\.js(\?v=[0-9]+)?#workout-card.data.js?v=$STAMP#" "$SITE/review.html" \
  && LOG "training: cache-busted review.html (v=$STAMP)"
sed -i '' -E "s#calibration-data\.js(\?v=[0-9]+)?#calibration-data.js?v=$STAMP#" "$SITE/tuning.html" \
  && LOG "calibration: cache-busted tuning.html (v=$STAMP)"

# 2) WEIGHT — refresh Withings dashboard (self-contained html), best-effort
LOG "weight: refresh withings"
( cd "$APE" && ./refresh_withings_dashboard.sh ) \
  || LOG "  withings refresh failed — keeping last weight.html"
[ -f "$APE/dashboards/withings_body_composition.html" ] && cp "$APE/dashboards/withings_body_composition.html" "$SITE/weight.html"

# 3) PED — generate ped.html from template, injecting the owner's cycle if present
LOG "ped: render from template"
"$VENV" <<PY
import json, re, pathlib
site = pathlib.Path("$SITE")
tpl  = (site/"templates"/"ped.html").read_text()
src  = pathlib.Path("$PED_SRC")
if src.exists():
    data = json.loads(src.read_text())
    line = "window.PED_DATA = %s;  /* injected by deploy.sh */" % json.dumps(data)
else:
    line = "window.PED_DATA = null;  /* no cycle file — showing demo seed */"
out = re.sub(r'^.*@@PED_DATA@@.*$', line, tpl, count=1, flags=re.M)
(site/"ped.html").write_text(out)
print("  ped.html written (%s)" % ("owner data" if src.exists() else "demo seed"))
PY

# 3b) RESEARCH — publish opt-in last30days briefs.
# Only briefs deliberately copied into publish/ ever reach the public site.
# ~/knowledge/research/last30days/ itself is private and is never synced.
# An empty publish/ removes research/ from the site, so unpublishing is a delete.
LOG "research: sync opt-in last30days briefs"
L30D_PUBLISH="$HOME/knowledge/research/last30days/publish"
L30D_SKILL="$HOME/.claude/skills/last30days/scripts/last30days.py"
L30D_PY="/opt/homebrew/bin/python3.12"
L30D_COUNT=$(ls -1 "$L30D_PUBLISH"/*.md 2>/dev/null | wc -l | tr -d ' ')
if [ "${L30D_COUNT:-0}" -gt 0 ]; then
  if "$L30D_PY" "$L30D_SKILL" library feed --save-dir "$L30D_PUBLISH" >/dev/null 2>&1; then
    mkdir -p "$SITE/research"
    rsync -a --delete --exclude='.*' "$L30D_PUBLISH"/ "$SITE/research"/
    LOG "  research: $L30D_COUNT brief(s) published"
  else
    LOG "  research: feed build failed — keeping last published copy"
  fi
else
  rm -rf "$SITE/research"
  LOG "  research: publish/ empty — nothing published"
fi

# 4) commit + push
LOG "git: commit + push"
git add -A
if git diff --cached --quiet; then
  LOG "  no changes to deploy"
else
  git commit -m "daily refresh $(date '+%Y-%m-%d %H:%M')" >/dev/null
  git push && LOG "pushed." || LOG "  push failed — commit is local"
fi

# 5) LIVE CHECK — a push is not a deploy. 2026-12-22: the repo went private on
# 2026-11-11, Pages stopped serving, and this script kept logging "deployed."
# for six weeks. Confirm the public URL answers 200; alert if not.
LIVE_URL="https://calabasse.github.io/dash/index.html"
LIVE_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 20 "$LIVE_URL?nc=$(date +%s)")
if [ "$LIVE_CODE" = "200" ]; then
  LOG "live check: $LIVE_URL -> 200. deployed."
else
  LOG "LIVE CHECK FAILED: $LIVE_URL -> $LIVE_CODE (site not serving)"
  osascript -e "display notification \"Dashboard site returned $LIVE_CODE\" with title \"dash-site deploy\"" 2>/dev/null || true
fi
