# Linger 集成清单（linger-for-kanlinux）

> 2026-12-10 重写。旧版"仅集成官方签名发布包、禁止源码重编译"的路线已被
> **自维护裁剪构建**取代；本文与当前裁剪决策（A–E）和构建管线对齐。
> 文件名保留 `LINGER_INTEGRATION_0.3.5` 以维持 README 链接。

## 背景与决策

- **集成路线（2026-12-10，取代旧路线）**：不集成官方签名发布包。改为
  **自维护裁剪版 Linger**——基于上游源码（`main` 同步，已含 close-button
  修复 `775d6584`）在 `linger-trim` / `linger-for-kanlinux` 分支上裁剪与定制，
  以 kan-agent 式发布树内置到 kan-linux 镜像：`prebuilts/linger` →
  `/opt/linger` + `/usr/local/bin/linger`。
- **目标形态**：官方 Linger 能力 + 原 kan-agent（现 `kan-agent.bk`）系统编排
  能力的合集——"将 kan-agent 的功能做到 linger 中"。内置窗口：kan-linux
  v0.3.6 / v0.3.7（视进度）。
- **分工**：人机协作（Rooms、Computer Use、记忆）+ 系统编排（构建 / 审计 /
  回滚，root 门）在同一产品内合集。root 操作仍走窄权限门逐操作确认。
- **安全审计（2026-12-04，源码审计）**：无遥测 / 分析 / 崩溃上报；无 home
  目录数据采集；无键盘记录。诊断包上传需逐文件确认同意、多重脱敏。审计时
  的更新链结论（Ed25519 签名清单）已随 §4 变更，其余不变。

## 1. 发行包形态（裁剪决策 A–E）

裁剪基线：官方 `Linger-0.1.14-linux-x64` 解压 **661M**（tarball 319M）——
"这太大了"。构成大头：Electron 壳 ~273M、自带 Node 运行时 142M、voice-tools
41M、node-services 生产树 ~153M（解开）、teamhub Go 三件 72M、computer-use
52M、localmodels-kit 21M、自带 PG 12M。

| 决策 | 内容                                                                                                                                                                       | 体积影响 |
| ---- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------- |
| A    | **Electron 桌面壳不进发布包**。分步走：先无壳上线（Web 由系统浏览器打开），再在该路线上完善裁剪与定制。2026-12-09 评估发现浏览器使用难度较大——接受该风险，后续再评估桌面壳 | 省 ~273M |
| B    | **Node 用 kan-linux 系统 `/opt/node`**，避免 OS 内两份 Node                                                                                                                | 省 142M  |
| C    | **语音整体先砍**（livekit + ffmpeg voice-tools 及 voice native 依赖；未来有需要再加）                                                                                      | 省 ~68M  |
| D    | **Computer-use 保留**（daemon + computer tools）——最终形态含原 kan-agent 能力                                                                                              | 保留 52M |
| E    | **localmodels-kit 先保留**，待裁剪/定制完成后量最终包体积                                                                                                                  | 保留 21M |

既定项（不含在 A–E 内）：

- [ ] 自带 PostgreSQL 砍掉，用系统 PG 17.10 + pgvector 0.8.6（kan-linux 镜像已内置）。
- [ ] Go 二进制构建加 `-ldflags="-s -w"` strip（对齐官方 teamhub 52M / migrate 11M / account 9.5M；本地未 strip 时为 72/16/15M）。
- [ ] 发布树为 kan-agent 式：`bin/`（teamhub、migrate、account）+ `services/`
      （Node Services 生产树，`dist/` + `prompts/` + 生产 `node_modules`）+
      `web/` + 启动脚本 + `config/`；启动脚本先跑 `bin/migrate` 与 owner 账号
      确保，再起服务。
- [ ] `scripts/build.sh` 动词 `preflight`/`build`/`run`/`stop`/`clean` 已有；
      **`package` 动词最后再加**——本地裁剪全部完成后再补打包步骤。
- [ ] 许可合规（modified Apache 2.0）：保留 LOGO 与版权信息；NOTICE 随包
      分发；不得作为第三方托管 / 受管服务提供。品牌、logo、license 与官方一致。
- [ ] (可选) 桌面入口 / 图标遵循 kan-linux 规范（浏览器打开本地 Web）。

注：0.1.14 的 close-button / 进程残留 bug（修复 `775d6584`，随 >= 0.1.16
发布）在无 Electron 壳的形态下不适用；我们的源码基线已含该修复，未来若重新
引入桌面壳需保持。

## 2. 本地模型路线（定制开发）

- [ ] **门禁放宽**：官方 managed local models 硬性要求 NVIDIA GPU 或
      Apple Silicon（`hasSupportedGpuHardware` 判假时 reason 被改写为
      `gpu-unsupported`，`packages/local-installation/src/setup-plan.ts` 约
      670 行）；且模型选择器只从 localmodels-kit 的 plan 出表，无 plan 即无
      列表。这是"不让用户选本地模型"的根因，需定制。
- [ ] **用户可选本地模型**：gemma4-e2b 或未来自研 / 微调模型，成为模型选择器
      的一等 source。
- [ ] **kan-agent 模型服务一等 source**：`kan-agent.bk` 式 llama.cpp /
      OpenAI 兼容端点接入为正式路径（BYOM：自带模型、自带引擎、无硬件门禁）。
- [ ] 现状逃生门（不改代码即可用）：BYOK "existing local server"
      （base URL + key + model）接入 gemma4-e2b 的 OpenAI 兼容端点。
- [ ] 默认推荐本地推理；云端运行时（MiMo / BYOK 等）为安装流程中的显式选择。
      美国订阅模型（Codex / Claude）不可用，不进默认路径。
- [ ] 首启流程明示推理去向：本地还是云端。

（原"语音云 ASR 默认关闭"等条目随决策 C 移出；语音若回归再补。）

## 3. 权限边界

- [ ] 保持系统默认：`/opt` 属主 root、仅 root 可写（`root:root 755`）。任何
      用户可写的系统目录都视为发行版缺陷修复。（此前一台测试机上 `/opt` 被
      改成用户属主，Linger agent 因此无需 root 就替换了 Firefox——那是配置
      失误，不是 agent 的能力。）
- [ ] Linger 及其本地守护进程以普通用户运行。默认不授予 sudoers / pkexec /
      polkit 规则；显式提权申请由用户决定是否授权。
- [ ] 所有系统级安装 / 升级 / 回滚统一走产品内的窄权限门（原 kan-agent 能力
      收编后与 Linger 同体）：声明式操作（安装 / 升级 / 回滚）+ 白名单 +
      逐次确认；禁止透传任意 root shell。
- [ ] 回归测试：在修复后的权限模型下重放 Firefox 升级场景——agent 必须无法
      写入 `/opt`，并被引导走窄权限门。

## 4. 更新与信任

- [ ] **放弃官方 Ed25519 更新链**（自维护构建后，内置公钥与上游签名清单不再
      匹配；此为已接受的权衡）。发布物由本仓库流水线构建、kan-linux 渠道
      维护与分发。
- [ ] 自动更新：裁剪包内默认不带自动更新，随 kan-linux 发布节奏升级；
      （可选）保留用户可关开关。
- [ ] 上游 changelog / What's New 仅供参考，kan-linux 发行说明交叉引用。
- [ ] （可选）供应链盯防：订阅上游 release / 安全通告；大版本先在 kan-linux
      测试通道验证再合并进裁剪分支。

## 5. 与上游的协作约定

- [ ] 分支纪律见 README：`main` 只跟 `upstream` 同步、只推公开 `linger`
      仓库；`linger-trim` / `linger-for-kanlinux` 承载私有定制，只推私有
      `kan-agent` 仓库。杜绝私有代码流入公开仓库。
- [ ] 定制开发（本地模型门禁、kan-agent 能力合集、UI / 交互等）全部落在
      内部分支；定期 `main` → 内部分支 rebase / merge。
- [ ] 版本节奏：裁剪版自定版本号，对齐 kan-linux 发布窗口；不再以"钉定
      官方 >= x.y.z"表述。
- [ ] 品牌与声明：保持 Linger 品牌、logo、license 不变；kan-linux 材料中
      定位为"kan-linux 的原生 agent 子系统，由 Linger 与本地 AI 社区驱动"。

## 附:审计结论摘要(2026-12-04)

| 问题                   | 结论                                                                                                |
| ---------------------- | --------------------------------------------------------------------------------------------------- |
| 遥测 / 分析 / 崩溃上报 | 无。唯一静默流量:每小时签名清单更新检查(随 §4 放弃官方更新链后不再有)                               |
| 上传用户 home 数据     | 无。诊断包仅含 Linger 自身日志,逐文件同意、脱敏、排除凭据                                           |
| 键盘监听 / 记录        | 无。仅 agent 任务中合成按键;键入内容从不落盘                                                        |
| 网络出口               | 全部用户发起(附件 → 自己的 TeamHub;语音 → 仅配置 key 后上云,决策 C 已裁;更新 → 签名 feed,§4 已放弃) |
| 更新完整性             | 审计时为 Ed25519 签名清单 + 逐产物 SHA-256;自维护构建后改由 kan-linux 渠道负责发布物完整性          |
