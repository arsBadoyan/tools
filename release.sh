#!/bin/zsh
# Builds a universal Tools.app and publishes it as a GitHub release of this repository.
# The tag is v<CFBundleShortVersionString>: bump the version in Resources/Info.plist before each release.
set -euo pipefail
PROJECT_DIR="${0:A:h}"
cd "$PROJECT_DIR"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
TAG="v$VERSION"
REPO=$(git remote get-url origin | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')
OWNER="${REPO%%/*}"

if [[ -n "$(git status --porcelain)" ]]; then
    echo "Есть незакоммиченные изменения. Закоммитьте их перед релизом." >&2
    exit 1
fi
# The repository belongs to one account; use its token whichever gh account is active.
export GH_TOKEN=$(gh auth token -h github.com -u "$OWNER")
if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
    echo "Релиз $TAG уже есть. Поднимите CFBundleShortVersionString в Resources/Info.plist." >&2
    exit 1
fi

swift test --package-path "$PROJECT_DIR"

BUILD_DIR="$PROJECT_DIR/.build/universal"
STAGE="$BUILD_DIR/release.noindex"
rm -rf "$STAGE"
mkdir -p "$STAGE"
TOOLS_UNIVERSAL=1 TOOLS_BUILD_DIR="$BUILD_DIR" TOOLS_APP_PATH="$STAGE/Tools.app" "$PROJECT_DIR/build.sh"
ZIP="$STAGE/Tools.zip"
/usr/bin/ditto -c -k --keepParent "$STAGE/Tools.app" "$ZIP"

git push origin HEAD
gh release create "$TAG" "$ZIP" -R "$REPO" --target "$(git rev-parse HEAD)" --title "Tools $VERSION" \
    --notes "Universal (Apple Silicon + Intel). Установка: см. README → «Установка на другой Mac»."
echo "Опубликовано: $TAG"
