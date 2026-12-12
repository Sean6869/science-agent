#!/usr/bin/env bash
set -euo pipefail
umask 077

container=xiaoke
branch=codex/lens-agent-product-design
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
health_url=http://127.0.0.1:4173/health
docker=(docker)

fail() {
  printf '更新中止：%s\n' "$*" >&2
  exit 1
}

cd "$repo_dir"
exec 9>"$(git rev-parse --absolute-git-dir)/xiaoke-update.lock"
flock -n 9 || fail '已有更新正在进行'
[[ $(git branch --show-current) == "$branch" ]] || fail "请先切换到 $branch"
[[ -z $(git status --porcelain) ]] || fail '仓库有本地改动，请先处理'
if ! docker info >/dev/null 2>&1; then
  docker=(sudo docker)
  "${docker[@]}" info >/dev/null || fail '无法连接 Docker，请检查服务状态和当前账号的 Docker 权限'
fi

old_id=$("${docker[@]}" inspect --type container --format '{{.Id}}' "$container")
[[ $("${docker[@]}" inspect --format '{{.State.Running}}' "$old_id") == true ]] ||
  fail '现有小科容器没有运行'
data_dir=$("${docker[@]}" inspect --format '{{if eq (len .Mounts) 1}}{{range .Mounts}}{{if and (eq .Destination "/data") (eq .Type "bind") .RW}}{{.Source}}{{end}}{{end}}{{end}}' "$old_id")
[[ $data_dir == /* && $data_dir != / && $data_dir != *,* ]] || fail '无法识别现有 /data 的目录挂载'
expected_port='127.0.0.1:4173'
[[ $("${docker[@]}" port "$old_id" 4173/tcp) == "$expected_port" ]] ||
  fail "现有小科端口与预期的 $expected_port 不符"
"${docker[@]}" exec "$old_id" test -s /data/school.sqlite || fail '找不到现有数据库'
"${docker[@]}" exec "$old_id" test -s /data/school.sqlite.credentials.key || fail '找不到原密码加密密钥'

git -c http.version=HTTP/1.1 pull --ff-only origin "$branch"
revision=$(git rev-parse HEAD)
[[ $revision == "$(git rev-parse FETCH_HEAD)" ]] || fail '本地提交与 GitHub 分支不一致'
if [[ $("${docker[@]}" inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$old_id") == "$revision" ]] &&
   curl -fsS --max-time 3 "$health_url" >/dev/null; then
  printf '小科已运行最新提交 %s\n' "$revision"
  exit 0
fi

old_image=$("${docker[@]}" inspect --format '{{.Image}}' "$old_id")
image="xiaoke:$revision"
printf '正在构建 %s\n' "$image"
"${docker[@]}" build -t "$image" "$repo_dir"

env_file=$(mktemp)
candidate_id=
old_stopped=0
cleanup() {
  local result=$?
  trap - EXIT
  rm -f -- "$env_file"
  if (( result != 0 && old_stopped )); then
    printf '更新未通过，正在尝试恢复旧容器。\n' >&2
    if [[ -n $candidate_id ]]; then
      if ! "${docker[@]}" stop "$candidate_id" >/dev/null ||
         ! "${docker[@]}" rename "$candidate_id" "$failed_name"; then
        printf '无法隔离新容器，请检查 Docker 状态。备份目录 %s\n' "$backup_dir" >&2
        exit "$result"
      fi
      printf '可运行 %s logs %s 查看失败原因。\n' "${docker[*]}" "$failed_name" >&2
    fi
    if [[ $("${docker[@]}" inspect --format '{{.Name}}' "$old_id") != "/$container" ]]; then
      "${docker[@]}" rename "$old_id" "$container" || {
        printf '旧容器改名失败。备份目录 %s\n' "$backup_dir" >&2
        exit "$result"
      }
    fi
    if "${docker[@]}" start "$old_id" >/dev/null &&
       curl -fsS --retry 10 --retry-connrefused --retry-delay 1 --retry-max-time 15 --max-time 3 "$health_url" >/dev/null; then
      printf '旧容器已恢复运行。\n' >&2
    else
      printf '旧容器恢复未通过健康检查。备份目录 %s\n' "$backup_dir" >&2
    fi
  fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Save supported application settings without displaying their values.
"${docker[@]}" inspect --format '{{range .Config.Env}}{{ $key := index (split . "=") 0 }}{{if or (eq $key "ADMIN_USERNAME" "ADMIN_PASSWORD" "DEEPSEEK_API_KEY" "DEEPSEEK_MODEL" "DEEPSEEK_THINKING" "DEEPSEEK_REASONING_EFFORT" "TENCENTCLOUD_SECRET_ID" "TENCENTCLOUD_SECRET_KEY" "ONLINE_REASONING_POSTTEST_ENABLED")}}{{if gt (len (split . "\n")) 1}}{{println "INVALID_MULTILINE_SETTING"}}{{else}}{{println .}}{{end}}{{end}}{{end}}' "$old_id" >"$env_file"
if grep -qx INVALID_MULTILINE_SETTING "$env_file"; then
  fail '应用配置含有多行值，请先用原配置手动更新'
fi

backup_root="$HOME/xiaoke-restore/update-backups"
install -d -m 700 "$backup_root"
backup_dir=$(mktemp -d "$backup_root/$(date +%Y%m%d-%H%M%S).XXXXXX")
previous="xiaoke-previous-${backup_dir##*/}"
failed_name="xiaoke-failed-${backup_dir##*/}"

"${docker[@]}" info >/dev/null
printf '正在切换容器并备份数据到 %s\n' "$backup_dir"
old_stopped=1
"${docker[@]}" stop "$old_id" >/dev/null

# Use the same Node/SQLite runtime as the previous application.
"${docker[@]}" run --rm --network none \
  --mount "type=bind,src=$data_dir,dst=/data" \
  --mount "type=bind,src=$backup_dir,dst=/backup" \
  --entrypoint node "$old_image" --input-type=module -e '
    import { DatabaseSync, backup } from "node:sqlite";
    import { copyFileSync } from "node:fs";
    process.umask(0o077);
    const source = new DatabaseSync("/data/school.sqlite", { readOnly: true });
    try {
      await backup(source, "/backup/school.sqlite");
    } finally {
      source.close();
    }
    copyFileSync("/data/school.sqlite.credentials.key", "/backup/school.sqlite.credentials.key");
  '

"${docker[@]}" rename "$old_id" "$previous"
candidate_id=$("${docker[@]}" create --name "$container" --restart unless-stopped \
  --env-file "$env_file" -e DATA_DIR=/data -e PORT=4173 \
  -e "RAILWAY_GIT_COMMIT_SHA=$revision" \
  --label "org.opencontainers.image.revision=$revision" \
  --mount "type=bind,src=$data_dir,dst=/data" \
  -p "$expected_port:4173" "$image")
"${docker[@]}" start "$candidate_id" >/dev/null

for (( attempt=1; attempt<=30; attempt++ )); do
  version=$(curl -fsS --max-time 2 http://127.0.0.1:4173/api/version 2>/dev/null || true)
  if [[ $version == "{\"version\":\"$revision\"}" ]] &&
     curl -fsS --max-time 2 "$health_url" >/dev/null; then
    old_stopped=0
    printf '更新成功 %s\n旧容器 %s\n数据备份 %s\n' "$revision" "$previous" "$backup_dir"
    exit 0
  fi
  sleep 2
done

fail '新容器未通过版本和健康检查'
