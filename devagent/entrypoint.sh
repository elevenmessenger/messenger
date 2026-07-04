#!/usr/bin/env sh
# Hosted boot: wire git/gh auth from GITHUB_TOKEN, clone the repo to the /data
# disk on first boot, then start the dev agent. Local runs don't use this — they
# use the existing checkout + your own gh/git auth (see devagent/README.md).
set -e

: "${DEVAGENT_REPO:=/data/repo}"
export DEVAGENT_REPO

if [ -n "${GITHUB_TOKEN:-}" ]; then
  # git push/pull auth over HTTPS, and gh auth (gh reads GH_TOKEN).
  git config --global credential.helper store
  printf 'https://x-access-token:%s@github.com\n' "$GITHUB_TOKEN" > "$HOME/.git-credentials"
  git config --global user.name  "${GIT_AUTHOR_NAME:-Dev Agent}"
  git config --global user.email "${GIT_AUTHOR_EMAIL:-dev-agent@users.noreply.github.com}"
  export GH_TOKEN="$GITHUB_TOKEN"
fi

if [ ! -d "$DEVAGENT_REPO/.git" ]; then
  echo "cloning ${DEVAGENT_REPO_URL:?set DEVAGENT_REPO_URL} -> $DEVAGENT_REPO"
  git clone "$DEVAGENT_REPO_URL" "$DEVAGENT_REPO"
fi

exec node /app/devagent/devbot.mjs
