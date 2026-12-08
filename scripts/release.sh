#!/usr/bin/env bash
# 一键自动创建 Git Tag（双推 Gitee + GitHub），构建发行包并上传至 GitHub & Gitee Releases。
#
# 用法：
#   ./scripts/release.sh
#   ARCHS="arm64 x86_64" ./scripts/release.sh
#   RELEASE_NOTES="修复若干问题" ./scripts/release.sh
#
# 环境变量（可选，用于本地直接上传 Release 附件）：
#   GITHUB_TOKEN  - GitHub Personal Access Token (repo 权限)
#   GITEE_TOKEN   - Gitee 私人令牌 (projects 权限)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ENV_FILE="${MIOTERM_RELEASE_ENV:-$HOME/.config/mioterm/release.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

GITHUB_REPO="yg-92/MioTerm"
GITEE_OWNER="yg92"
GITEE_REPO="mio-term"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")"
TAG="v${VERSION}"
ARCHS="${ARCHS:-arm64 x86_64}"
NOTES="${RELEASE_NOTES:-MioTerm ${TAG}}"

echo "==> 准备发布 ${TAG}（架构：${ARCHS}）"

# 1. 创建并双推 Tag 到 Gitee + GitHub
if git rev-parse "$TAG" >/dev/null 2>&1; then
  echo "==> Tag ${TAG} 本地已存在，跳过创建。"
else
  git tag -a "$TAG" -m "Release ${TAG}"
  echo "==> 已创建 Tag ${TAG}"
fi

echo "==> 推送 Tag ${TAG} 到 origin（Gitee + GitHub）..."
git push origin "$TAG"

# 2. 构建指定架构发行包并生成 checksums.txt
rm -f "$ROOT/build/dist/checksums.txt"
ASSETS=()
for arch in $ARCHS; do
  echo "==> 打包架构：${arch}"
  ARCH="$arch" "$ROOT/scripts/package-app.sh"
  ASSETS+=("$ROOT/build/dist/MioTerm-${VERSION}-macOS-${arch}.zip")
done
ASSETS+=("$ROOT/build/dist/checksums.txt")

# 3. 上传到 GitHub Release
upload_github_release() {
  if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    echo "==> 未设置 GITHUB_TOKEN，跳过本地 GitHub Release 上传（推送 Tag 后可由 GitHub Actions 自动完成）。"
    return 0
  fi
  echo "==> 创建/获取 GitHub Release ${TAG}..."
  local resp release_id upload_url
  resp="$(curl -sS -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${TAG}")"
  release_id="$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("id",""))' <<<"$resp" 2>/dev/null || true)"

  if [[ -z "$release_id" ]]; then
    local payload
    payload="$(python3 -c 'import json,sys; print(json.dumps({"tag_name":sys.argv[1],"name":sys.argv[1],"body":sys.argv[2],"draft":False,"prerelease":False}))' "$TAG" "$NOTES")"
    resp="$(curl -sS -X POST \
      -H "Authorization: Bearer ${GITHUB_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -d "$payload" \
      "https://api.github.com/repos/${GITHUB_REPO}/releases")"
    release_id="$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("id",""))' <<<"$resp")"
  fi

  if [[ -z "$release_id" ]]; then
    echo "错误：创建 GitHub Release 失败：$resp" >&2
    return 1
  fi

  # 若已有同名资产先删除再传
  local existing_assets
  existing_assets="$(curl -sS -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    "https://api.github.com/repos/${GITHUB_REPO}/releases/${release_id}/assets")"

  for asset in "${ASSETS[@]}"; do
    local name old_id
    name="$(basename "$asset")"
    old_id="$(python3 -c 'import json,sys; name=sys.argv[1]; arr=json.loads(sys.stdin.read()); print(next((str(a["id"]) for a in arr if a.get("name")==name), ""))' "$name" <<<"$existing_assets" 2>/dev/null || true)"
    if [[ -n "$old_id" ]]; then
      curl -sS -X DELETE -H "Authorization: Bearer ${GITHUB_TOKEN}" \
        "https://api.github.com/repos/${GITHUB_REPO}/releases/assets/${old_id}" >/dev/null
    fi
    echo "  -> 上传至 GitHub: ${name}"
    curl -sS --fail -X POST \
      -H "Authorization: Bearer ${GITHUB_TOKEN}" \
      -H "Content-Type: application/octet-stream" \
      --data-binary @"$asset" \
      "https://uploads.github.com/repos/${GITHUB_REPO}/releases/${release_id}/assets?name=${name}" >/dev/null
  done
  echo "==> GitHub Release ${TAG} 上传完成！"
}

# 4. 上传到 Gitee Release
upload_gitee_release() {
  if [[ -z "${GITEE_TOKEN:-}" ]]; then
    echo "==> 未设置 GITEE_TOKEN，跳过 Gitee Release 上传。"
    return 0
  fi
  echo "==> 创建/获取 Gitee Release ${TAG}..."
  local resp release_id
  resp="$(curl -sS "https://gitee.com/api/v5/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/tags/${TAG}?access_token=${GITEE_TOKEN}")"
  release_id="$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("id",""))' <<<"$resp" 2>/dev/null || true)"

  if [[ -z "$release_id" ]]; then
    resp="$(curl -sS -X POST "https://gitee.com/api/v5/repos/${GITEE_OWNER}/${GITEE_REPO}/releases" \
      -F "access_token=${GITEE_TOKEN}" \
      -F "tag_name=${TAG}" \
      -F "name=${TAG}" \
      -F "body=${NOTES}" \
      -F "prerelease=false" \
      -F "target_commitish=master")"
    release_id="$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("id",""))' <<<"$resp")"
  fi

  if [[ -z "$release_id" ]]; then
    echo "错误：创建 Gitee Release 失败：$resp" >&2
    return 1
  fi

  local attach_resp
  attach_resp="$(curl -sS "https://gitee.com/api/v5/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/${release_id}/attach_files?access_token=${GITEE_TOKEN}")"

  for asset in "${ASSETS[@]}"; do
    local name old_id
    name="$(basename "$asset")"
    old_id="$(python3 -c 'import json,sys; name=sys.argv[1]; arr=json.loads(sys.stdin.read()); print(next((str(a["id"]) for a in arr if isinstance(a,dict) and a.get("name")==name), ""))' "$name" <<<"$attach_resp" 2>/dev/null || true)"
    if [[ -n "$old_id" ]]; then
      curl -sS -X DELETE \
        "https://gitee.com/api/v5/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/${release_id}/attach_files/${old_id}?access_token=${GITEE_TOKEN}" >/dev/null
    fi
    echo "  -> 上传至 Gitee: ${name}"
    curl -sS --fail -X POST \
      "https://gitee.com/api/v5/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/${release_id}/attach_files" \
      -F "access_token=${GITEE_TOKEN}" \
      -F "file=@${asset}" >/dev/null
  done
  echo "==> Gitee Release ${TAG} 上传完成！"
}

upload_github_release
upload_gitee_release

echo "==> 发布流程完成：${TAG}"
