#!/bin/bash
# One-time (idempotent) GitHub setup for HealthBar releases:
#   - creates the Homebrew tap repo if missing;
#   - creates the environment `release` (v* tags and main, each run approved by $OWNER) and locks v* tags;
#   - keeps every secret in that environment and deletes the repository-wide copies;
#   - Sparkle EdDSA key (login keychain, account "healthbar", must match build.yml) -> SPARKLE_ED_PRIVATE_KEY;
#   - tap deploy key (write) -> TAP_DEPLOY_KEY;
#   - copies the Developer ID / notarization secrets from the reLayout repo via a throwaway
#     workflow there (GitHub never returns secret values to the API, only a workflow can read them).
# Needs: gh logged in with repo + workflow scopes; the health-bar repo already on GitHub.
# FORCE=1 re-creates secrets that already exist.
set -euo pipefail
cd "$(dirname "$0")/.."

OWNER="${OWNER:-vladforfutdinov}"
REPO="${REPO:-$OWNER/health-bar}"
TAP="${TAP:-$OWNER/homebrew-healthbar}"
SOURCE="${SOURCE:-$OWNER/reLayout}"
COPIED=(DEVELOPER_ID_CERT_P12_BASE64 DEVELOPER_ID_CERT_PASSWORD AC_API_KEY_ID AC_API_ISSUER_ID AC_API_KEY_P8_BASE64)

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# has <line> <text>: whether the text has exactly this line
has() { grep -qxF -- "$1" <<<"$2"; }
has_secret() { [ "${FORCE:-0}" != 1 ] && has "$1" "$(gh secret list -R "$REPO" --env release --json name -q '.[].name')"; }

gh repo view "$REPO" >/dev/null

echo "== tap repo"
if ! gh repo view "$TAP" >/dev/null 2>&1; then
    gh repo create "$TAP" --public --add-readme --description "Homebrew tap for HealthBar"
fi

echo "== environment release"
gh api -X PUT "repos/$REPO/environments/release" --input - >/dev/null <<JSON
{"reviewers": [{"type": "User", "id": $(gh api "users/$OWNER" --jq .id)}],
 "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
POLICIES="repos/$REPO/environments/release/deployment-branch-policies"
ADMITTED="$(gh api "$POLICIES" --jq '.branch_policies[] | .type + " " + .name')"
EXTRA="$(grep -vxF -e "tag v*" -e "branch main" -e "" <<<"$ADMITTED" || true)"
[ -z "$EXTRA" ] || { echo "release also admits: $EXTRA. Remove it in Settings, Environments and run again" >&2; exit 1; }
for p in "tag v*" "branch main"; do
    has "$p" "$ADMITTED" ||
        gh api -X POST "$POLICIES" -f type="${p%% *}" -f name="${p#* }" >/dev/null
done

echo "== release tags can't be moved or deleted"
if ! has "release tags" "$(gh api "repos/$REPO/rulesets" --jq '.[].name')"; then
    gh api -X POST "repos/$REPO/rulesets" --input - >/dev/null <<'JSON'
{"name": "release tags", "target": "tag", "enforcement": "active",
 "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
 "rules": [{"type": "update"}, {"type": "deletion"}]}
JSON
fi

echo "== Sparkle keys"
. scripts/sparkle.env
GEN_KEYS=".sparkle/$SPARKLE_VERSION/bin/generate_keys"
if [ ! -x "$GEN_KEYS" ]; then
    echo "fetching Sparkle tools via build.sh..."
    HEALTHBAR_DEV=1 WITH_SPARKLE=1 scripts/build.sh >/dev/null
fi
if ! has_secret SPARKLE_ED_PRIVATE_KEY; then
    # Installed copies accept only this key. With none in the keychain generate_keys would make a new one: -p only reads.
    PUB="$(sed -n 's/^  HEALTHBAR_SU_PUBLIC_KEY: //p' .github/workflows/build.yml)"
    MINE="$("$GEN_KEYS" --account healthbar -p)" || MINE=""
    [ -n "$PUB" ] && [ "$MINE" = "$PUB" ] || { echo "the keychain of this Mac has no Sparkle key for $PUB: no secret was changed" >&2; exit 1; }
    "$GEN_KEYS" --account healthbar -x "$TMP/ed_priv"
    gh secret set SPARKLE_ED_PRIVATE_KEY -R "$REPO" --env release < "$TMP/ed_priv"
fi

echo "== tap deploy key"
if ! has_secret TAP_DEPLOY_KEY; then
    ssh-keygen -q -t ed25519 -N "" -C "healthbar-ci" -f "$TMP/tap_key"
    OLD="$(gh repo deploy-key list -R "$TAP" --json id,title -q '.[] | select(.title | startswith("healthbar-ci")) | .id')"
    gh repo deploy-key add "$TMP/tap_key.pub" -R "$TAP" --allow-write --title "healthbar-ci $(date +%F)"
    gh secret set TAP_DEPLOY_KEY -R "$REPO" --env release < "$TMP/tap_key"
    for id in $OLD; do gh repo deploy-key delete "$id" -R "$TAP"; done
fi
KEYS="$(gh repo deploy-key list -R "$TAP" --json title -q '[.[] | select(.title | startswith("healthbar-ci"))] | length')"
[ "$KEYS" = 1 ] || echo "WARNING: $TAP has $KEYS healthbar-ci deploy keys; FORCE=1 leaves only a new one" >&2

echo "== signing + notarization secrets from $SOURCE"
missing=()
for s in "${COPIED[@]}"; do has_secret "$s" || missing+=("$s"); done
if [ ${#missing[@]} -eq 0 ]; then
    echo "already set"
else
    BRANCH="hb-copy-secrets-$(date +%s)"
    WF=".github/workflows/hb-copy-secrets.yml"
    cleanup_source() {
        git -C "$TMP/src" push -q origin --delete "$BRANCH" 2>/dev/null || true
        gh secret delete HB_COPY_TOKEN -R "$SOURCE" || echo "WARNING: delete the secret HB_COPY_TOKEN in $SOURCE by hand, it is your gh token" >&2
    }
    trap 'cleanup_source; rm -rf "$TMP"' EXIT

    gh secret set HB_COPY_TOKEN -R "$SOURCE" --body "$(gh auth token)"
    git clone -q --depth 1 "https://github.com/$SOURCE.git" "$TMP/src"
    git -C "$TMP/src" checkout -q -b "$BRANCH"
    mkdir -p "$(dirname "$TMP/src/$WF")"
    {
        echo "name: hb-copy-secrets"
        echo "on: { push: { branches: ['hb-copy-secrets-*'] } }"
        echo "permissions: {}"
        echo "jobs:"
        echo "  copy:"
        echo "    runs-on: ubuntu-latest"
        echo "    steps:"
        echo "      - env:"
        echo "          GH_TOKEN: \${{ secrets.HB_COPY_TOKEN }}"
        for s in "${missing[@]}"; do echo "          $s: \${{ secrets.$s }}"; done
        echo "        run: |"
        echo "          set -euo pipefail"
        for s in "${missing[@]}"; do
            echo "          [ -n \"\$$s\" ] || { echo \"::error::$s is empty in $SOURCE\"; exit 1; }"
            echo "          printf '%s' \"\$$s\" | gh secret set $s -R $REPO --env release"
        done
    } > "$TMP/src/$WF"
    git -C "$TMP/src" add "$WF"
    git -C "$TMP/src" -c user.name="$OWNER" -c user.email="$OWNER@users.noreply.github.com" \
        commit -q -m "tmp: copy secrets to $REPO"
    git -C "$TMP/src" push -q origin "$BRANCH"

    RUN=""
    for _ in $(seq 1 30); do
        RUN="$(gh run list -R "$SOURCE" --branch "$BRANCH" --json databaseId -q '.[0].databaseId')"
        [ -n "$RUN" ] && break
        sleep 2
    done
    [ -n "$RUN" ] || { echo "workflow run did not start" >&2; exit 1; }
    gh run watch "$RUN" -R "$SOURCE" --exit-status >/dev/null
    gh run delete "$RUN" -R "$SOURCE" >/dev/null 2>&1 || true
fi

echo "== repository-wide copies"
IN_ENV="$(gh secret list -R "$REPO" --env release --json name -q '.[].name')"
IN_REPO="$(gh secret list -R "$REPO" --json name -q '.[].name')"
for s in "${COPIED[@]}" SPARKLE_ED_PRIVATE_KEY TAP_DEPLOY_KEY; do
    has "$s" "$IN_ENV" || { echo "$s is missing in release" >&2; exit 1; }
    if has "$s" "$IN_REPO"; then gh secret delete "$s" -R "$REPO"; fi
done

echo "== repository variables: unused, the values are in build.yml"
for v in $(gh variable list -R "$REPO" --json name -q '.[].name | select(startswith("HEALTHBAR_"))'); do gh variable delete "$v" -R "$REPO"; done

echo "== result"
gh secret list -R "$REPO" --env release
