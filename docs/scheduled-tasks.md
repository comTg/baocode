# 定时任务

> 一句话：BaoCode 主进程里有一个应用级调度器，任务存盘，到点后新开会话，或把提示词发回原会话。会话内的 `/loop` 和临时提醒不变。

## 1. 为什么要做

现有的定时能力在会话进程里（`packages/bao_agent/lib/src/engine/scheduler.dart`，或 Claude Code CLI 自己的）：会话进程没了任务就没了，没有管理界面，也不能到点新开会话。同一项目开着多个会话时，写进 `.claude/scheduled_tasks.json` 的任务会在每个会话里各触发一次。

其他产品的做法（2026-12 查证）：

| | 谁来触发 | 存在哪 | 到点后 | 错过了 |
|---|---|---|---|---|
| Claude 桌面端 | 桌面 app，每分钟检查 | `~/.claude/scheduled-tasks/<名>/SKILL.md` | 新开会话 | 查最近 7 天，只补最近一次 |
| Codex 桌面端 | 桌面 app | `~/.codex/automations/<id>/automation.toml` 和 SQLite | 新开会话，或回到原会话 | 文档没写 |
| opencode | 后台 server，SQLite 租约选主 | SQLite | 发回会话、开子会话、跑脚本 | 只补一次 |
| T3 Code | 后台 server，每 5 秒检查 | SQLite | 新会话、续用同一会话 | 固定时刻超过 10 分钟跳过 |

## 2. 结构

```mermaid
flowchart LR
  A["定时页面"] --> S["任务文件<br/>state/scheduled_tasks.json"]
  B["对话里的 agent"] --> S
  S --> T["调度器<br/>最多每分钟检查一次"]
  T --> R["执行器"]
  R --> N["新开会话"]
  R --> C["发回原会话"]
```

新代码集中在 `lib/schedule/`，减少和上游合并时的冲突。

| 文件 | 内容 |
|---|---|
| `task_time.dart` | 时间：一次性或 cron，以及界面上的「每天」「工作日」等 |
| `scheduled_task.dart` | 任务和运行记录，读写 JSON |
| `task_scheduler.dart` | 调度：到点、补跑、跳过、重试、并发 |
| `task_runner.dart` | 执行：新开会话或发回原会话，跟到这一轮结束 |
| `task_setup.dart` | 任务的模型和权限怎么取、怎么用到会话上 |
| `tasks_folder.dart` | 不选项目的任务在哪里跑 |
| `schedule_tools.dart` | 给 agent 的工具：创建、列出、修改、删除 |
| `core_jobs.dart` | 接管内置核心写在项目里的「长期保留」任务 |
| `awake_for_tasks.dart` | 任务运行时防止电脑自动休眠 |
| `task_lock.dart` | 文件锁：同一数据目录只有一个 BaoCode 负责调度 |
| `schedule_view.dart`、`schedule_editor.dart` | 定时页面 |

## 3. 运行规则

| 情况 | 处理 |
|---|---|
| 错过多次 | 7 天内只补最近一次，并告诉 agent 原定时间和实际时间 |
| 上一轮没跑完，或在等用户回复 | 跳过这一轮，记下原因 |
| 触发时崩溃 | 先存下次时间再发送：宁可漏一次，也不重复执行 |
| SSH 连不上等暂时失败 | 每分钟重试，5 次后记为失败并通知 |
| 多个任务同时到点 | 最多同时跑 3 个，其余排队 |
| 电脑休眠 | 醒来后一分钟内重新检查 |
| 夏令时 | 一天里出现两次的时刻只触发一次；被跳过的时刻当天不触发 |
| 任务的模型已不可用 | 记为失败并通知，不换别的模型跑 |
| 退出 BaoCode | 不触发。关掉窗口后应用留在托盘，照常触发 |

每个任务单独保存 agent、模型、思考强度和权限。权限默认「Approve for me」，不支持时用「Don't ask」，减少无人值守时卡在审批上的情况。

### 对话里创建

agent 用 `schedule_create`、`schedule_list`、`schedule_update`、`schedule_delete` 四个工具（`mcp__baocode__`），只有 Claude Code 的对话有。

- 创建、修改、删除都要用户在对话里确认，确认框写明时间、去向、权限、模型和完整提示词。暂停不用确认。「Full access」的对话和其他操作一样不询问。
- 任务的权限不超过创建它的对话，也不给「Full access」：「Full access」和「Approve for me」的对话得到「Approve for me」（没有时「Don't ask」），「Accept edits」不变，其余「Don't ask」。要更多权限，用户在页面里改。
- agent 不能修改权限比自己高的任务的提示词和去向，也不能修改发往别的对话的任务的提示词。
- 确认期间用户在页面里改了任务，以用户的为准。

### 不选项目

项目里选「不使用文件夹」（agent 建任务时 `project` 填 `none`），任务在 `~/BaoCode/Tasks` 里跑，文件夹运行时自动创建。

- 不用桌面：桌面常被 OneDrive、iCloud 同步，无人值守的任务反复写文件会弄乱它。新对话的「不使用文件夹」仍在桌面。
- 所有这类任务共用一个文件夹，不按每次运行分开：下一次能看到上一次留下的文件，侧边栏也只多一个项目。提示里会让 agent 用任务名给文件命名，不动别的任务的文件。
- 模型和权限照任务自己的，和有项目时一样。没有 worktree。

### worktree

「每次新会话和 worktree」的任务，每次在新分支 `task/<名称>-<时间>` 上建一个 worktree。会话仍开在原项目，worktree 目录通过 `KernelWorkspace.reaches` 授权（Claude 的 `--add-dir`，Codex 的 `writableRoots`）。下一次运行归档上一次的会话时一并清理：没有改动的 worktree 删掉；有未提交文件的保留；提交过的只删目录，分支保留。

### 内置核心的任务

核心的 `CronCreate` 只管本次会话，不再有 7 天限制。要长期保留的，由 BaoCode 的定时任务负责：核心启动时，项目 `.claude/scheduled_tasks.json` 里的任务会移到定时页面，原文件清空。

### 常驻

- **登录时启动**：设置 → 通用。Windows 写当前用户的 `Run` 键，macOS 写 `~/Library/LaunchAgents/dev.baocode.desktop.login.plist`，都带 `--baocode-background`。开关读的是系统里的实际状态，在任务管理器里关掉，这里也显示关。Linux 没有托盘，不提供。
- **静默启动**：带 `--baocode-background` 启动时不显示窗口，只留托盘图标；点图标时再按上次的样子打开窗口。没有托盘图标时照常显示窗口。
- **防休眠**：有任务在跑时阻止电脑自动休眠（Windows `SetThreadExecutionState`，macOS `caffeinate`，Linux `systemd-inhibit`），屏幕照常关闭。等用户回复时不算；一次最多 6 小时，防止卡住的任务让电脑一直醒着。不会唤醒已经休眠的电脑，合上盖子仍会休眠。

### 手机

桌面端给配对的手机提供列出、开关、立即运行、删除任务的接口，见 [mobile-link.md](mobile-link.md)。

## 4. 界面

- 侧边栏一行「定时」，和 Stash 并列。
- 列表每行只有开关、名称和下次时间。
- 详情里是提示词、时间、去向、模型、权限和运行记录，可以立即运行。
- 新一轮开始时，自动归档上一轮已完成且未固定的会话。

## 5. 要绕开的问题

1. **权限会串到默认值**：给会话选模型或权限，`Workspace._sync` 会记成以后新对话的默认值。任务用 `Workspace.startAgentOn`，在创建会话时直接传入。`session_new` 指定模型时也有这个问题，已用 `Workspace.pickFor` 修掉。
2. **两个 BaoCode 同时运行**：Windows 的 debug 版不受单实例限制，和正式版共用数据目录时会重复触发。用文件锁选出一个来调度，另一个的定时页面只读。
3. **Codex 不收启动模型**：它连上服务后才列出模型，所以要先启动、选好模型，再发提示词。
4. **worktree 权限**：会话开在原项目时，agent 改 worktree 里的文件会被拒（2026-12 用 Claude Code 2.1.354 验证，「Accept edits」下拒绝，加 `--add-dir` 后允许）。所以必须显式授权目录。

## 6. 分期

1. **能用**（已完成）：调度器、执行器、定时页面、两种去向、通知，退出应用时提示任务会停。验收：休眠、重启、崩溃后都不重复触发。
2. **对话里创建**（已完成）：agent 的四个工具、worktree、接管内置核心的长期任务。Codex、Qoder、Grok 的对话拿不到 BaoCode 的工具，只能在页面里建。
3. **手机和常驻**（桌面端已完成）：手机接口、登录时启动、任务运行时防休眠。手机端代码不在这个仓库，页面还没接。

不做：完全退出 BaoCode 后仍触发。那需要另写一个系统后台服务。
