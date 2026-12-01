---
name: worktree-done
description: "收尾当前、本会话创建或用户点名的 worktree。核对改动归属和授权，按获准范围提交、验证、合入、推送、清理或保留。用户运行 /worktree-done 或工作完成时，AI 可自行执行已获准的步骤。"
user-invocable: true
argument-hint: "[名字]"
---

# worktree 收尾

用户调用 `/worktree-done` 或 AI 自行调用时，先核对当前任务、适用的持续授权和仓库规则。按获准范围执行收尾。验证通过和调用技能都不产生提交、推送、部署或清理的授权。已获准的操作无需重复确认。

- 用户要求先分析或等确认时，只查状态和证据。
- 「先别提交」时不暂存、不提交。保留改动、工作区和分支。
- 「暂不合并」「暂不推送」或尚未授权发布时，执行已获授权的本地提交与验证。保留工作区和分支，跳过推送、发布和发布后的清理。
- 获准合入或推送时，核对目标分支和会触发的部署。自动部署也在授权范围内时才推送。清理已完成的工作区前，确认成果已保存且清理属于获准范围。

默认分支：`git symbolic-ref --short refs/remotes/origin/HEAD` 得到 `origin/main` 这种形式，取斜杠后的名字。这条 ref 没有时，远程有 `main` 用 `main`，否则用 `master`。

## 1. 列出要收的 worktree

`git worktree list --porcelain` 列出全部，按归属分四类：

| 类别 | 怎么认 | 处理 |
|---|---|---|
| 当前所在 | `git rev-parse --show-toplevel` 在 `.claude/worktrees/<名字>/` 下 | 收尾 |
| 本会话新建 | 本会话 `/worktree-start` 进入或建的路径（含 EnterWorktree 返回的路径与分支），以及本会话子代理返回结果里给出的 worktree 路径与分支 | 收尾 |
| 用户点名 | `/worktree-done <名字>` 对应主检出下的 `.claude/worktrees/<名字>` | 收尾 |
| 其他 | 上面三类之外的，包括 `~/.cache/` 下的 detached worktree | 不动，只在报告里列出 |

- 会话在主检出，也没有本会话新建或用户点名的 worktree 时，按授权在主检出执行适用的第 3 至 6 步。仅在相应操作已获授权时执行第 8 步。
- 子代理还没有返回：不收，等它结束。用户要求立即收尾时把它列为 SKIP。子代理没有改动、目录已经不在时不用管。
- 目录和分支都已经不在：这是交互会话干净退出时的自动删除，记 SKIP，不重建。
- 先收本会话新建和用户点名的，最后收当前所在的那个。多个 worktree 逐个处理。已获授权推送时，每个都追到指定目标的最新基线再推送。

## 2. 判定每个 worktree 的状态

对每个要收的 worktree（`git -C <worktree>` 执行，当前所在的直接执行）：

- 工作区干净且 `git merge-base --is-ancestor HEAD <已核实的目标引用>` 成功时，只有已授权清理才进入第 7 步。需要刷新已有远端引用时用对应的 fetch。
- 有未提交改动且获准提交时进入第 3 步。其余情况保留本地改动并按需跑第 4 步。
- 有未推送提交时先做第 4 步。后续步骤依各自授权。

## 3. 提交

- 本会话自己的改动：按该仓库的提交规则逐个路径暂存。禁止 `git add -A`、`git add .`、`git commit -a`。
- 仓库没有写提交格式时，用 `type(scope): 简体中文说明`，不加 AI 署名。
- 子代理的改动：先读 `git diff` 与未跟踪文件，确认都属于派给它的任务再提交。子代理常只改不提交，由本会话代为提交。
- 看不出来源的文件停下，列出 worktree 与文件问用户。这个 worktree 不提交也不删，其余照常收。
- 按仓库规则拆 commit。仓库要求包的 commit 在消费应用之前时照做。
- detached HEAD 可以直接提交与推送，没有分支要删。

## 4. 验证

- 按仓库的验证规则。输入、版本、环境相同且证据可取时复用。子代理可跑自己的验证，本会话核对最终版本和决定性证据，仍有缺口就跑定向检查。
- worktree 缺 `vendor/` 而测试需要它时，从主检出复制一份真实目录，不建符号链接。缺其他依赖时用仓库已有的安装方式，不新写安装器。
- FAIL 在该 worktree 里修到通过。只改文档、提示词或 AI 配置时，使用渲染、实际加载或执行行为验收。

## 5. 追平 origin

- 已获授权按目标分支合入或推送时，更新该目标的远端引用，再变基到对应基线。缺省目标为 `origin/<默认分支>`。
- 冲突能从两边意图判定就解决后 `git rebase --continue`。判定不了就 `git rebase --abort`，报告 worktree、提交与冲突文件，这个 worktree 保留不删，继续处理下一个。
- 变基后 `HEAD` 与已更新的目标相同且获准清理，才跳到第 7 步。
- rebase 改变了被测代码的上下文时，复测受影响的定向检查。

## 6. 推送

- 改了 submodule 指针时，先确认对应提交已在该 submodule 的远端。目标缺少提交时，只在该子仓库的推送也获准后处理。无法确认时保留现状并说明具体差异。
- 已获准推送到目标分支时，用快进推送。默认目标为 `git push origin HEAD:<默认分支>`。若远端前进，回到第 5 步。已发布历史保持不变。
- 推送后确认 `git status --short` 为空，刷新目标引用并核对 `git merge-base --is-ancestor HEAD <目标引用>`。两项都满足且清理已获授权后才进入第 7 步。

## 7. 删除 worktree 与分支

清理已获授权时在主检出执行 `git -C <主检出> worktree remove <路径>`。

- 分支没有上游时 `git branch -d` 可能拒绝删除。先确认该分支的提交已包含在约定成果分支中，再清理。包含关系未证实时保留分支。
- `<分支>` 用该 worktree 里的 `git branch --show-current`。Claude Code 用 EnterWorktree 或 `claude --worktree` 建的分支是 `worktree-<目录名>`。没有 EnterWorktree 时，`/worktree-start` 建的分支与目录同名。
- remove 被拒时按原因处理，不直接加 `--force`：
  - 有未跟踪但未忽略的文件：确认不需要保留后用 `trash` 删掉再 remove。
  - 含 submodule 的 worktree 不能直接 remove：确认 submodule 里没有未推送的提交与未提交改动，再带 `--force` remove。
  - worktree 被锁（`git worktree list --porcelain` 里有 `locked` 行）：锁的 reason 里带 pid 且 `ps -p <pid>` 已不存在时，`git worktree unlock <路径>` 后再 remove。pid 仍在就不删，记 SKIP。不用 `git worktree remove -f -f` 越过别人的锁。
  - worktree 目录已被手工删掉：`git worktree prune`，分支照上一条删。

## 8. 主检出追平

- 在主检出执行。主检出当前在默认分支上时 `git pull --ff-only`。不在默认分支上时 `git fetch origin <默认分支>:<默认分支>`，不切换主检出的分支。
- 主检出的未提交改动属于别的会话，不 stash、不 checkout、不 reset。追平因它们失败时，报告冲突文件，不强行追平。

## 报告

一行结论（提交号、实际发布状态、清理或保留的工作区），再按 worktree 列表：

| worktree | 状态 | 证据 |
|---|---|---|
| `feature-a`（当前所在） | PASS | `abc1234 fix(scope): ...` 已推送，worktree 与分支已删 |
| `agent-xxxx`（本会话新建） | PASS | 代为提交 `def5678`，定向检查通过 |
| `agent-yyyy`（本会话新建） | FAIL | rebase 冲突，worktree 保留 |
| `other-name`（其他） | SKIP | 不属于本会话 |
| 主检出追平 | PASS | 当前 HEAD `def5678` |

状态只用 PASS / FAIL / SKIP / UNKNOWN。
