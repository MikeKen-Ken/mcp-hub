# Agent Hub

轻量桌面应用：集中管理 **Antigravity / Cursor / Codex / Open Code** 的 Agent 相关配置（以 **MCP** 为主，并支持 Skill / Rule / Hook 的跨客户端转换），用开关启用，并一键写入客户端。

技术栈与配置写法参考 [kanban](https://github.com/MikeKen-Ken) 项目里的 Windows MCP 一键配置实现，但职责独立——看板继续只做看板。

## 能做什么（MVP）

- **内置 `hubMCP`**：始终存在；AI 可用工具添加仓库、开关、一键配置 Antigravity / Cursor / Codex / Open Code
- 粘贴 Git URL，clone 到 `~/.mcp-hub/servers/<id>`（名称可留空，自动取仓库名）
- 列表开关：立即同步客户端。Cursor 禁用时从 `mcp.json` 移除该条目；Codex / OpenCode / Antigravity 保留条目并写入停用字段（`enabled = false` / `disabled: true`）。
- 支持 **stdio**（客户端按需拉起）与 **HTTP**（Hub 可启停进程）
- 一键合并写入：
  - Antigravity: `~/.gemini/config/mcp_config.json`（远程必须写 `serverUrl`，停用写 `disabled: true`）
  - Cursor: `~/.cursor/mcp.json`
  - Codex: `$CODEX_HOME/config.toml`（默认 `~/.codex/config.toml`；带引号转义特殊键名，不再写入已废弃的 `features.rmcp_client`）
  - OpenCode: `$XDG_CONFIG_HOME/opencode/opencode.json`（默认 `~/.config/opencode/opencode.json`；使用 2.x `mcp.servers` + `disabled` 格式，兼容 JSONC 与大小写不敏感迁移旧版扁平条目）
- 不覆盖你已有的其他 MCP 条目
- 一键 `git pull` 更新本地仓库
- **WebDAV 下载/上传/合并**：跨电脑用固定名压缩包传输 MCP 清单与 Antigravity 主源资源（坚果云等）；账号密码仅存本机
- **分层管理界面**：首页只展示功能入口；本地 MCP 收纳在「客户端 MCP」二级菜单中

内置端点默认：`http://127.0.0.1:18766/mcp`（需桌面端运行；Web 预览无法真正起服务）

### WebDAV 换机流程
1. 旧电脑启用 WebDAV，远端目录例如 `/AgentHub`，上传生成固定名压缩包
2. 新电脑安装 Agent Hub，填同一 WebDAV → 下载（覆盖）或合并清单
3. 清单恢复后，按需对仓库执行 clone/更新，再一键写入 Antigravity / Cursor / Codex / Open Code
4. 在资源同步中下载或合并 Antigravity 主源资源（Skill / Rule / Hook），应用到 Antigravity 后再按需「转换」到 Cursor / Codex / Open Code

远端每次覆盖同名文件，不按日期堆积：

| 文件 | 内容 |
|------|------|
| `{remotePath}/catalog.zip` | MCP 清单（包内 `catalog.json`） |
| `{remotePath}/skills.zip` | Antigravity Skill 目录 |
| `{remotePath}/rules.zip` | Antigravity `GEMINI.md` |
| `{remotePath}/hooks.zip` | Antigravity Hook（`hooks.json` + `hooks/`） |

> 历史远端 `client-resources-v1.zip` 中若残留已移除平台（WorkBuddy / DeepSeek Harness / 豆包）的条目，解包时会自动跳过，不会导致恢复失败。

### 一键转换（Antigravity → 下游客户端）

以本机 Antigravity（`~/.gemini`）为唯一权威主源，批量转换到 Cursor / Codex / Open Code（不依赖 WebDAV）：

| 资源 | 源 | 目标 | 转换内容 |
|------|----|------|----------|
| Skill | `~/.gemini/config/skills/` | `~/.cursor/skills/`、`$CODEX_HOME/skills/`、`$XDG_CONFIG_HOME/opencode/skills/` | 整包镜像 + `.mcp-hub-managed.json` 追踪；Codex 生成 `agents/openai.yaml`（同步 `allow_implicit_invocation`）；OpenCode 改写 `SKILL.md` frontmatter（`metadata.opencode/autoinvoke` + 缺失 `name` / `description` 自动回退） |
| Rule | `~/.gemini/GEMINI.md` | `~/.cursor/rules/common/gemini-sync.mdc`、`$CODEX_HOME/AGENTS.md`、`$XDG_CONFIG_HOME/opencode/AGENTS.md` | Cursor 生成 `alwaysApply: true` 的 `.mdc`；Codex / OpenCode 写入 `<!-- mcp-hub:cursor-rules:begin/end -->` 托管标记段，保留段外内容 |
| Hook | `~/.gemini/config/hooks.json` 与 `hooks/` | `~/.cursor/hooks.json` 与 `hooks/`、`$CODEX_HOME/hooks.json` 与 `hooks/` | 映射事件名、matcher 与脚本路径；自动跳过 Antigravity 专用 Hook（如 `dangling-choice-guard` 或标记 `antigravityOnly: true` / `targets` 不含目标端）；Codex 首次加载新/变更 Hook 后需运行 `/hooks` 确认信任。Open Code 使用 TypeScript 插件，不写入 `hooks.json` |
| Command | （Antigravity 无全局独立目录） | — | 暂不自动转换 |

## 发布 / 更新
推送到 `main` 会触发 GitHub Actions（`Push Build`）：
- 自动解析下一版本号（相对最新正式 Release 升 patch，或沿用已抬高的 `pubspec`）
- 构建 **Windows zip** + **Linux x64 tar.gz**
- 以正式 Release 发布（资产名如 `McpHub-x.y.z-windows-x86-64.zip`）
- 写回 `pubspec.yaml` 版本（`[skip ci]`）

也可在 Actions 里手动跑 `Release Build`。客户端（Windows）可从 GitHub Release 检查并安装更新。

## 开发

```powershell
flutter pub get
flutter run -d windows
flutter analyze
flutter test
```

## 数据目录

| 路径 | 用途 |
|------|------|
| `~/.mcp-hub/catalog.json` | MCP 清单（开关、transport、command/url） |
| `~/.mcp-hub/servers/` | 各 MCP 仓库 checkout |
| `~/.mcp-hub/skills/` | Skill WebDAV 本地缓存 |
| `~/.mcp-hub/agent-resources/` | Rule / Hook WebDAV 本地缓存 |
| `~/.mcp-hub/platform-formats.json` | 已支持平台配置格式与转换契约（纯元数据，无密钥） |
