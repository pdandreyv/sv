#!/usr/bin/env bash
set -euo pipefail

export PATH=/usr/local/php82/bin:/usr/local/bin:/usr/bin:/bin
export GIT_TERMINAL_PROMPT=0

site_dir="$HOME/sv.rost.uno/www"
state_dir="$HOME/.local/state/sv-rost-deploy"
original_command=${SSH_ORIGINAL_COMMAND:-}

# This script is installed as the forced command for the deployment SSH key.
cd "$site_dir"
if [[ "$original_command" == probe ]]; then
    printf 'Deployment endpoint ready: %s\n' "$(git rev-parse HEAD)"
    exit 0
fi

if ! [[ "$original_command" =~ ^deploy\ ([0-9a-f]{40})$ ]]; then
    echo 'Unsupported deployment command.' >&2
    exit 1
fi
revision=${BASH_REMATCH[1]}

mkdir -p "$state_dir"
exec 9>"$state_dir/deploy.lock"
flock -w 120 9

stage=$(mktemp -d "$state_dir/build.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
tar -xzf - -C "$stage" --no-same-owner --no-same-permissions
if [[ ! -s "$stage/manifest.json" || -n $(find "$stage" ! -type f ! -type d -print -quit) ]]; then
    echo 'Invalid frontend build archive.' >&2
    exit 1
fi
php -r 'json_decode(file_get_contents($argv[1]), true, 512, JSON_THROW_ON_ERROR);' "$stage/manifest.json"

if [[ $(git symbolic-ref --quiet --short HEAD) != main || -n $(git status --porcelain --untracked-files=no) ]]; then
    echo 'The production Git working tree must be clean and on main.' >&2
    exit 1
fi

git fetch --no-tags origin main
if [[ $(git rev-parse FETCH_HEAD) != "$revision" ]]; then
    echo 'A newer revision is available. Skipping this build.'
    exit 0
fi

if ! git merge-base --is-ancestor HEAD "$revision"; then
    echo 'The production history has diverged from origin/main.' >&2
    exit 1
fi

# Keep the successful revision so a failed dependency update is retried.
if [[ ! -f "$state_dir/last-successful" ]]; then
    git rev-parse HEAD > "$state_dir/last-successful"
fi
last_successful=$(cat "$state_dir/last-successful")

git merge --ff-only "$revision"
if [[ ! -f vendor/autoload.php ]] || ! git diff --quiet "$last_successful" "$revision" -- composer.json composer.lock; then
    composer install --no-dev --prefer-dist --no-interaction --optimize-autoloader
fi

# Keep previous hashed assets available to browsers with older cached pages.
mkdir -p public/build
rsync -rlt --chmod=D755,F644 --exclude='/manifest.json' "$stage/" public/build/
install -m 644 "$stage/manifest.json" public/build/.manifest.json.new
mv -f public/build/.manifest.json.new public/build/manifest.json

php artisan config:clear
php artisan route:clear
php artisan view:clear

# Update the installed handler only after a successful deployment.
handler="$HOME/.local/bin/sv-rost-deploy"
if [[ -f scripts/deploy-sv-rost.sh ]] && ! cmp -s scripts/deploy-sv-rost.sh "$handler"; then
    bash -n scripts/deploy-sv-rost.sh
    install -m 700 scripts/deploy-sv-rost.sh "$handler.new"
    mv -f "$handler.new" "$handler"
fi

printf '%s\n' "$revision" > "$state_dir/last-successful"
printf 'Deployed %s to sv.rost.uno\n' "$revision"
