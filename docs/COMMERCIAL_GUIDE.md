# CrewDeck 商用运营指南

> 交付物归属：商用化五点之「四、私域运营与转化」与「五、持续运营」。面向运营/发行动作，多数需用户自办。

## 1. 发行闭环（GitHub Release + Sparkle）

1. 配置 Developer ID Application 证书（钥匙串登录项），确保 `codesign --find-identity -v` 可见。
2. 关闭 `scripts/build-dmg.sh` 的 `SKIP_SIGN=1` 与 `SKIP_NOTARIZE=1`（将默认值改为 0 或显式传参），重跑生成 **universal + arm64** 两份 DMG。
3. 生成自有 Sparkle ed25519 密钥对：`swift run sparkle-tools generate-keys`，公钥填 `Info.plist` 的 `SUPublicEDKey`，私钥离线保管（切勿入库）。
4. 用 `scripts/update-appcast.sh` 对两份 DMG 调用 `sign_update`，将真实 `edSignature` 与 `length` 回填 `appcast.xml`（替换 1.0.0 占位版本）。
5. 在 GitHub 创建 Release `v1.0.0`，上传两份 DMG 与 `appcast.xml`；在 Release Notes 引用 `CHANGELOG.md` 的 1.0.0 条目。
6. 验证：在一台已装旧版（或清装着 1.0.0）的机器上触发 Sparkle 更新检查，确认能拉到新 `appcast` 并静默更新。

## 2. 私域支付与激活码发放

### 支付通道
- 国内：微信支付（个人商户/服务商）、支付宝当面付或转账；首发期可先用「转账 + 人工发码」跑通 MVP。
- 海外：Stripe 链接（可生成按档位固定的支付链接）。
- 统一落点：一个**轻量落地页/表单**（本期不含自有落地页，可用 GitHub Pages 或飞书/Notion 页暂代），用户付款后填邮箱/微信，运营人工或脚本发码。

### 发码流程
1. 收款确认 → 在 `server/` 管理脚本/界面生成激活码（见 `server/README.md`）。
2. 通过私域渠道（微信/邮件）发送 `CRD-XXXX-XXXX` 与简短激活指引（含「设置 → 订阅与激活」路径截图）。
3. 用户激活 → `server` 的 `/webhook` 收到激活事件，看板 +1，可核对 `maxActivations`。

### 凭证管理
- 验证服务地址、签发密钥、ed25519 私钥**仅存于运营侧**，不入库、不写文档明文。
- 激活码发放记录（code/plan/发放时间/对应支付）由运营建表留存，便于退款与纠纷处理。

## 3. 售后私域承接

- 建立用户群（微信/飞书/Discord），激活邮件/消息附带入群二维码。
- 群内固定：激活问题 FAQ、常见错误码（401/403/429 含义见 `SUBSCRIPTION_DESIGN.md`）、更新公告。
- 反馈归集：状态面板已有的诊断 hook 导出（#103）可作为用户报障附件。

## 4. 高级功能与定价（首版建议）

- 首版**不强制功能阉割**：到期仅提示激活，核心状态展示保持可用，保护口碑。
- 后续可将下列能力设为「订阅专属」候选（需用户拍板）：多设备同步配置、ESP32/Apple 伴侣高级动画包、团队看板。
- 价格基线参考 `SUBSCRIPTION_DESIGN.md`：月 ¥39 / 年 ¥390 / 首发终身 ¥1290。

## 5. 持续运营与 Roadmap

- 更新节奏：每 2–4 周一个小版本（bug 修复 + 小特性），每季度一个大版本。
- 公开路线图：在仓库 `README` 或 GitHub Projects 维护，标注「计划中 / 开发中 / 已发布」。
- 客户成功素材：录制 1 分钟激活教程 GIF、编写「连接你的第一个 Agent」图文，放入 `docs/` 与群公告。
- 指标看板（运营侧）：激活量、活跃设备数、续费率、退款率——数据来自 `server` 的 `/webhook` 统计端。

## 6. 待办与责任人

| 事项 | 责任人 | 状态 |
| --- | --- | --- |
| Developer ID 证书 + 关 SKIP 开关 | 用户 | 待办 |
| Sparkle 密钥对生成并回填 | 用户 | 待办 |
| 支付通道开通 | 用户 | 待办 |
| 私域群建立 | 用户 | 待办 |
| 激活码管理脚本 | 随 `server/` 交付 | 已实现基线 |
| 公开 Roadmap | 用户 | 待办 |
