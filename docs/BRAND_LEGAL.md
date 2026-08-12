# 品牌与法律基础

> 本文档归属 CrewDeck 商用化五点交付物之「一、品牌与法律基础」，记录当前状态、缺口与需用户自办事项。

## 1. 品牌资产清单

| 资产 | 路径 | 状态 | 说明 |
| --- | --- | --- | --- |
| 主 Logo（矢量） | `logo.svg` | 就绪 | 仓库根目录，品牌重命名后已更新 |
| 主 Logo（位图） | `logo.png` | 就绪 | 仓库根目录 |
| 应用图标 | `AppIcon.icon/` | 就绪 | 含 `icon.svg` + `icon.json`，需确认生成 16/32/128/256/512 全套尺寸 |
| 品牌色 | 无独立定义 | 建议补 | 计划沿用 macOS 系统蓝 `#0A84FF` 为主色，文本 `#1D1D1F`，功能色红 `#FF3B30`/绿 `#34C759` |
| 字体 | 无独立定义 | 就绪（系统） | UI 统一使用 SF Pro，标题 20/600、副标题 15/600、正文 13/400 |
| 伴侣 App 品牌 | `ios/` 目录 | 文案已改、目录未改 | 文案已全部改为 CrewDeck，但磁盘目录与 swift 文件名仍为 `CodeIsland*`，由用户自办 `git mv` + XcodeGen regenerate |

### 待补资产
- 应用图标需确认已通过 `iconutil` / `xcrun actool` 生成全套 `.icns` 并嵌入 app bundle（当前 `AppIcon.icon` 为源码态，CI/构建脚本应已处理）。
- 建议补充：社交分享图（1200×630）、私域商城头图、激活邮件模板（纯文本+HTML）。

## 2. 商用授权声明（LICENSE 处理）

现状：`LICENSE` 为 MIT，原作者 `wxtsky` 版权声明**必须保留**（法律强制，不可删除或改写）。

二次开发版权补充（已就位）：在原 MIT 文本后另起一行追加：

```
Copyright (c) 2026 ToddZhao. CrewDeck is a commercial redistribution built upon CodeIsland.
```

商用授权范围说明（建议写入 README 顶部或独立 `COMMERCIAL_LICENSE`）：
- CrewDeck 作为**商用分发版**，其二进制与激活服务由 ToddZhao 提供商业授权（订阅制）。
- 源码基于 MIT 可自由取用、修改、再分发，但**任何再分发版本不得使用 "CrewDeck" 商标与品牌资产**从事商业售卖，除非获得书面授权。
- 原作者 wxtsky 不对 CrewDeck 商用版的任何功能、稳定性或激活服务负责。

## 3. 隐私政策 `PRIVACY.md`

独立文件，已随本计划产出（见 `docs/PRIVACY.md`）。核心披露点：
- 本地 transcript 读取：App 读取 AI 工具（Claude Code / Codex 等）本地会话日志以实现状态展示，数据**不出本机**（除非用户开启 webhook 转发）。
- webhook 外发：用户主动开启 `webhookEnabled` 后，hook 事件（含工具名、会话 ID、提示词前 80 字符预览）会 POST 到用户指定的 `webhookURL`。
- 订阅校验：激活时向自有验证接口发送设备指纹 + 激活码，用于校验订阅有效期；不收集个人身份信息。
- 不向第三方出售数据。

## 4. 商标检索留存

- 检索词：`CrewDeck`、`Crew Deck`。
- 状态：用户已确认**暂不注册商标**，本项仅留存检索记录。
- 建议动作（用户自办，非代码）：在 USPTO TESS / 中国商标网做一次初步近似检索并截图存档，确认无完全相同类别冲突即可。CrewDeck 为组合词，显著性中等，建议在第 9 类（软件）、第 42 类（技术服务）关注。

## 5. 需用户自办清单（代码不代劳）

1. `ios/CodeIslandCompanion*` 目录与文件名 `git mv` 为 `CrewDeck*`，随后 XcodeGen regenerate。
2. 商标实际注册（本期不做）。
3. 自有 Sparkle ed25519 密钥对生成（`swift run sparkle-tools generate-keys`），公钥回填 `Info.plist` 的 `SUPublicEDKey`，私钥离线保管。
4. Developer ID 证书配置（见 `docs/COMMERCIAL_GUIDE.md` 发版章节），关闭 `build-dmg.sh` 的 `SKIP_SIGN`/`SKIP_NOTARIZE`。
