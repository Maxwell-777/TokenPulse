# TokenPulse

**在 macOS 菜单栏查看 Codex 的输出速度、额度和用量。** 平时只占一个波形图标。点击图标或按 `⌥ ⌘ P` 打开面板，查看今天、最近会话或本月的 Token 与估算费用。

<p align="center">
  <img src="docs/panel-light.png" width="300" alt="浅色面板，显示正常额度、输出速度和用量">
  &nbsp;&nbsp;
  <img src="docs/panel-dark.png" width="300" alt="深色面板，显示额度接近上限时的提醒">
</p>
<p align="center"><sub>以上预览均由应用使用合成数据生成。</sub></p>

## 下载安装

[**下载 TokenPulse 2.3.0 · Apple 芯片版（ZIP）**](https://github.com/Maxwell-777/TokenPulse/releases/download/v2.3.0/TokenPulse-2.3.0-arm64.zip)　·　[SHA-256 校验文件](https://github.com/Maxwell-777/TokenPulse/releases/download/v2.3.0/SHA256SUMS.txt)

适用于搭载 Apple 芯片的 Mac，系统要求为 macOS 15 或更高版本。使用预编译版无需安装 Homebrew 或开发工具。

1. 下载 \`TokenPulse-2.3.0-arm64.zip\`，双击解压。
2. 将 \`TokenPulse.app\` 拖到“应用程序”文件夹并打开。如果已运行旧版，请先从菜单栏退出。
3. 点击菜单栏的波形图标。首次使用时，如果还没有本地 Codex 日志，面板会等待可用记录。

**首次打开**　这个版本采用本机临时签名（ad hoc），未经 Apple 公证。macOS 可能无法验证开发者。请核对下载来源和校验值，参阅 [Apple 关于安全打开 Mac App 的说明](https://support.apple.com/zh-cn/102445)。若出现损坏或恶意软件警告，请停止安装。

<details>
<summary>如何校验下载文件</summary>

将 ZIP 和校验文件保存在同一目录，在该目录的终端运行以下命令。若结果不是 \`OK\`，请勿安装。

\`\`\`sh
shasum -a 256 -c SHA256SUMS.txt
\`\`\`

</details>

## 从源码构建

需要 Xcode Command Line Tools 和 Homebrew，已在 Swift 6.2.3 环境验证。

从仓库的 Releases 页面下载并解压 v2.3.0 的 Source code (zip)，在项目根目录运行以下命令。

```sh
brew install zstd
./build.sh
open build/TokenPulse.app
```

构建脚本会生成图标、编译 Swift 和 C 代码、静态链接 Zstandard，并为应用添加本机签名。如需长期使用，可退出应用后将 `build/TokenPulse.app` 拖到“应用程序”文件夹。登录时启动可在齿轮菜单中开启。

## 看懂一次用量变化

假设 5 小时额度突然下降，想查清这段时间做了什么。

1. 打开 **额度**，在剩余额度折线上依次点击两个采样点。
2. 选择本机模型，查看这段时间关联的项目、对话与任务。点击“查看全部”进入明细。区间不包含前一个采样点，包含后一个采样点。
3. 在 **速度与诊断** 中查看首字延迟、缓存命中率和返回模型的匹配依据。仅靠时间接近推测的模型变化会单独标注。
4. 在 **请求明细** 中勾选需要的字段，导出全部匹配页的 CSV、JSON 或 Markdown。

本机活动与官方额度的变化可以按时间对照。其他设备也可能消耗同一额度，无法从本机记录精确分摊官方扣额。

## 功能一览

| 入口 | 可查看或设置的内容 |
| --- | --- |
| 菜单栏面板 | 合计文本输出估速、额度剩余与重置时间、输入、缓存、输出、推理、近七天趋势 |
| 用量概览 | 用量记录数、可识别请求 ID、轮次、模型分布、项目与会话排行 |
| 额度 | 5 小时与周限额、周期对比、快速消耗回放、区间追溯 |
| 速度与诊断 | 首字延迟覆盖率、步骤和整轮均速、可靠流式时长、缓存异常、返回模型分布 |
| 任务树 | 父子任务、工具调用次数、可用的上下文统计和浮动监视器 |
| 价格与运维 | 报价变动、手动补价、历史估算、六币种换算、预算、数据源、配置备份及恢复 |

### 数字如何计算

- **Token** 等于输入加输出。缓存读取和写入属于输入，推理属于输出。一次对话轮次可以产生多条用量记录，请求 ID 也可能重复出现。
- **速度** 受日志落盘延迟和并发影响。面板显示全机估速，整轮均速包含工具执行和等待。缺少可信流式时长时，诊断页会提示样本不足。
- **费用** 是按模型、档位与 Token 估算的 API 等价金额。订阅实际扣费请以服务商账单为准。未定价的用量单列，预算只累计已计价部分。
- **提醒** 可设置剩余比例阈值、预计耗尽提前量和静默时段。5 小时快速消耗默认只做回放。开启推送后，需在剩余不超过 20%、近 15 分钟已用净增至少 10 个百分点且样本充足时连续两次确认。

## 数据来源与隐私

TokenPulse 在本机解析用量，无需向它提交 API 密钥。应用会联网更新公开报价，使用共享目录时也会写入所选位置。

| 数据 | 来源与处理 |
| --- | --- |
| Codex 用量和额度 | 只读解析 `~/.codex/sessions` 和 `~/.codex/archived_sessions` 中的 JSONL 与 Zstandard 压缩日志。额度取自日志里的限额快照，重置后需等待新样本。 |
| 名称与速度 | 读取本机会话索引、状态库和日志库。可用时通过本机 Codex CLI 的 `account/read` 获取匹配的工作区与打码邮箱。齿轮菜单可关闭本机名称显示。 |
| 价格与汇率 | 默认约每小时检查 OpenAI 公开价表，每 10 分钟查询 FXRatesAPI，人民币备用来源为 Frankfurter。报价请求不附带对话或用量。可查看各币种的来源、时间及回退状态。 |
| 可选来源 | 在“价格与运维”中预览并确认 Claude Code、通用 JSONL 或 Antigravity 的 agy v1 同步快照。Antigravity 适配目前为实验功能。导入记录计入用量和预算，不进入本机 Codex 官方额度池。 |
| 本机存储 | 偏好和历史快照使用 UserDefaults。导入缓存保存在 `~/Library/Application Support/local.tokenpulse.TokenPulse/`，可能包含所选来源路径。 |

**分享前请检查文件。** 明细的项目列默认关闭，勾选后可能含目录名。配置导出包含自定义价格、别名和预算。请勿在 Issue 或提交中附上原始日志、偏好文件、数据库、真实界面截图或个人统计包。

共享目录默认关闭。开启后，每台设备仅发布自己的原生 Codex 统计。v2 统计包使用稳定代号替代项目名和原始标识，仍会包含模型、时间、Token 与耗时，建议只选择可信目录。可以暂停设备、撤销导入或停止共享。移除本机缓存不会删除对方文件。

## 测试

在项目根目录运行。原生回归和界面检查使用合成数据与独立测试偏好，界面测试需要可用的 macOS 图形桌面。

```sh
./tests/check.sh     # 计量、额度、导入去重、报价与恢复
./tests/web.sh       # 菜单栏、WebView、筛选和导出
./tests/soak.sh 600  # 可选，10 万条记录持续追加 10 分钟
```

如需预览界面，可在编译后用以下命令生成演示图片。

```sh
./build/TokenPulse.app/Contents/MacOS/TokenPulse --render-demo ./build/demo
```

## 源码导航

| 文件 | 职责 |
| --- | --- |
| `App.swift`、`Insights.swift`、`Dashboard.html` | 菜单栏、设置、分析窗口和 WebView 数据传输 |
| `Reader.c`、`Meter.swift`、`Stream.swift` | 日志读取、用量汇总和输出速度估算 |
| `Quota.swift`、`Prices.swift` | 额度回放与通知、价目表、历史汇率 |
| `Analytics.swift`、`Sources.swift`、`LocalNames.swift` | 诊断、导入与导出、跨设备去重、本机名称匹配 |

仓库默认只跟踪明确列入 `.gitignore` 例外清单的文件。新增源码时请同步更新清单。Zstandard 的第三方许可见 [Zstd-LICENSE.txt](Zstd-LICENSE.txt)。
