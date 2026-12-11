#!/usr/bin/env bash
# 把当前分支同步到 Andarwinux 上游最新提交，保留自己的本地提交。
#
#   ./sync-upstream.sh            # 只同步到本地
#   ./sync-upstream.sh --push     # 同步成功后 force-with-lease 推到 origin
#   ./sync-upstream.sh --status   # 只看落后上游多少个提交
#   ./sync-upstream.sh --reset-base   # 忽略 ci-state 记录的基点，改用作者识别
#
# 为什么不直接 git rebase upstream/master：
#   上游会 force-push / amend 自己的提交，你分支里那些“当年是上游、现在已经不存在”
#   的提交会变成孤儿。直接 rebase 会把它们当成你的改动一起重放，从而撞车。
#   这里用 ci-state 分支记录的基点切一刀，只重放你自己的提交。
#
# 如果你的提交和上游改到同一行，rebase 会停下来等手工解决：
#   git status / 编辑文件 → git add -A → git rebase --continue
# 建议开启 git config rerere.enabled true，同样的冲突只需解决一次。
set -euo pipefail

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/Andarwinux/mpv-winbuild-cmake.git}"
UPSTREAM_REF="${UPSTREAM_REF:-master}"
BRANCH="${BRANCH:-$(git rev-parse --abbrev-ref HEAD)}"
STATE_BRANCH="${STATE_BRANCH:-ci-state}"
OWNER_EMAILS="${OWNER_EMAILS:-HedioKojima@users.noreply.github.com}"
PUSH=0
STATUS_ONLY=0
RESET_BASE=0

for arg in "$@"; do
    case "$arg" in
        --push) PUSH=1 ;;
        --status) STATUS_ONLY=1 ;;
        --reset-base) RESET_BASE=1 ;;
        *) echo "未知参数: $arg" >&2; exit 2 ;;
    esac
done

git rev-parse --git-dir >/dev/null 2>&1 || { echo "不在 git 仓库里" >&2; exit 1; }

if ! git remote get-url upstream >/dev/null 2>&1; then
    git remote add upstream "$UPSTREAM_URL"
fi

git fetch --prune upstream "$UPSTREAM_REF"
git fetch --prune origin "+refs/heads/$STATE_BRANCH:refs/remotes/origin/$STATE_BRANCH" 2>/dev/null || true
UP="upstream/$UPSTREAM_REF"

behind=$(git rev-list --count "HEAD..$UP")
ahead=$(git rev-list --count "$UP..HEAD")
echo "分支 $BRANCH：领先 $ahead 个提交，落后 $behind 个提交"

if [ "$STATUS_ONLY" -eq 1 ] || [ "$behind" -eq 0 ]; then
    exit 0
fi

if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "工作区有未提交的修改，请先 commit 或 stash" >&2
    exit 1
fi

# 定位“自己的提交”的起点
BASE=""
if [ "$RESET_BASE" -eq 0 ]; then
    BASE=$(git show "origin/$STATE_BRANCH:base" 2>/dev/null | tr -d '[:space:]' || true)
fi

if [ -n "$BASE" ] && git cat-file -e "$BASE^{commit}" 2>/dev/null \
   && git merge-base --is-ancestor "$BASE" HEAD; then
    echo "基点（来自 $STATE_BRANCH）: $BASE"
else
    echo "没有可用的基点记录，回退到作者识别"
    BASE=""
    re=$(echo $OWNER_EMAILS | tr ' ' '|')
    oldest=$(git log --reverse --format='%H %ae' "$UP..HEAD" | awk -v re="$re" '$2 ~ re {print $1; exit}')
    if [ -n "$oldest" ]; then
        BASE=$(git rev-parse "$oldest^")
        echo "按作者识别出的起点: $BASE"
    else
        echo "无法识别自己的提交，拒绝改写分支。可在环境变量 OWNER_EMAILS 里补全你的提交邮箱。" >&2
        exit 1
    fi
fi

ours=$(git rev-list --count "$BASE..HEAD")
echo "待重放的自己的提交: $ours 个"
git log --oneline "$BASE..HEAD"
if [ "$ours" -lt 1 ]; then
    echo "基点之后没有自己的提交，分支可能被覆盖过，拒绝改写。" >&2
    exit 1
fi

if git rebase --onto "$UP" "$BASE"; then
    echo
    echo "同步完成，当前提交："
    git log --oneline "$UP..HEAD"
    if [ "$PUSH" -eq 1 ]; then
        git push --force-with-lease origin "HEAD:$BRANCH"
        # 记录本次同步到的上游提交，供下次切分
        base=$(git rev-parse "$UP")
        blob=$(printf '%s\n' "$base" | git hash-object -w --stdin)
        tree=$(printf '100644 blob %s\tbase\n' "$blob" | git mktree)
        commit=$(git commit-tree "$tree" -m "sync base $base")
        git push --force origin "$commit:refs/heads/$STATE_BRANCH"
    else
        echo
        echo "确认无误后推送：git push --force-with-lease origin $BRANCH"
    fi
else
    cat >&2 <<'EOF'

rebase 冲突，处理步骤：
  1. git status 查看冲突文件
  2. 编辑文件，保留“上游新代码 + 你的改动”
  3. git add -A && git rebase --continue
  4. 想放弃这次同步：git rebase --abort

若冲突反复出现，先执行：git config rerere.enabled true
EOF
    exit 1
fi
