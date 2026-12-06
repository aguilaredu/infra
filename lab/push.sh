#!/bin/sh
# Send ~/projects/<name> into the lab. Creates the repo there if it's missing.
# Use it for a new project, and again after reset.sh.
set -e
name=${1:?usage: lab/push.sh <project-name>}
cd "$HOME/projects/$name"
branch=$(git branch --show-current)

ssh lab "test -d projects/$name/.git || {
  mkdir -p projects/$name &&
  git -C projects/$name init -q -b $branch &&
  git -C projects/$name config receive.denyCurrentBranch updateInstead; }"

git remote get-url lab >/dev/null 2>&1 || git remote add lab "lab:projects/$name"
git push -q lab "$branch"
echo "pushed $name ($branch) into the lab"
