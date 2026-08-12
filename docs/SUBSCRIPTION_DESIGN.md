# CrewDeck 订阅授权方案设计

> 交付物归属：商用化五点之「二、产品与定价」。付费模式：**订阅制（月/年）**；校验方式：**本地 + 服务端验证**。

## 1. 商业模型

| 档位 | 周期 | 价格建议（私域） | 说明 |
| --- | --- | --- | --- |
| 月付 | 30 天 | ¥39/月 | 低门槛试用转化 |
| 年付 | 365 天 | ¥390/年（约 8.3 折） | 主推档，长期收入 |
| 终身（可选） | 永久 | ¥1290（限首发） | 首发期营销用，非必须 |

价格与首发折扣由运营在 `COMMERCIAL_GUIDE.md` 中最终敲定，本文件仅给设计基线。

## 2. 激活码生成规则

激活码为服务端生成，格式：`CRD-XXXXXXXX-XXXXXXXX`（前缀 + 两段 base32 截断，去掉易混字符 `0/O/1/I/L`）。

- 每段 8 位，共 16 位有效字符，约 80 bit 熵，足够防暴力。
- 服务端将 `(code, plan, durationDays, issuedAt, maxActivations)` 写入订阅存储，并预置 `activatedCount = 0`。
- `maxActivations` 默认 2（允许一台工作机 + 一台随身机），可在发放时调整。

## 3. 校验流程（本地 + 服务端）

### 激活（首次）
1. 用户在「订阅与激活」面板输入激活码。
2. App 计算设备指纹 `fp = HMAC(machineUUID, appSecretSalt)`，其中 `machineUUID` 取自 `IORegistry` 板载 UUID，`appSecretSalt` 内置于二进制（仅防 casual 篡改，非绝对安全）。
3. POST `/verify`：`{ code, fp }`。
4. 服务端校验：code 存在、未过期发行窗口、`activatedCount < maxActivations`。通过则 `activatedCount += 1`，返回 `{ valid: true, plan, expiresAt }` 并下发**订阅令牌** `token`（服务端签发、含 `exp` 的 HMAC 令牌）。
5. App 将 `token + expiresAt` 存入 Keychain。

### 周期校验（启动 / 每 24h）
1. 启动与每日定时：App 用 Keychain 中的 `token` POST `/verify`：`{ token, fp }`。
2. 服务端校验 token 签名与 `exp`、绑定 `fp` 是否匹配；返回 `{ valid, plan, expiresAt }`。
3. 通过 → 更新本地 `expiresAt`；失败 → 进入受限态（见 §5）。

### 离线降级
- 若启动时无网络，`/verify` 失败但本地 Keychain 中 `expiresAt` 仍未来 → **允许离线使用至本地到期日**，并标记「待联网复核」。
- 本地 `expiresAt` 已过 → 无论网络与否，进入受限态。

## 4. 防滥发

- `maxActivations` 限制单码激活设备数；超额激活返回 `403 activation_limit`。
- 设备指纹绑定：token 内嵌 `fp`，换机需重新激活并占用配额。
- 服务端可对单 IP/单码做频率限制（建议 10 次/分钟），超出返回 `429`。

## 5. 过期与受限态

- 到期前 7 天：面板显示黄色「即将到期」提示与续费引导。
- 到期后：App 进入**只读/受限态**——状态面板仍可看，但隐藏或禁用「高级功能」入口（本期高级功能集合在 `COMMERCIAL_GUIDE.md` 定义；首版可仅做激活提示，不强制功能阉割，避免损伤口碑）。
- 受限态不阻断核心状态展示，仅提示激活。

## 6. 退款与迁移

- 退款：私域场景下由运营人工处理，服务端提供 `revoke` 接口将 `expiresAt` 置为当前时间并令 token 失效。
- 换机：用户在新机输入同一激活码重新激活；旧机令牌因 `fp` 不匹配在服务端复核时失效，但本地仍可用至到期（可接受）。
- 激活码丢失：运营可经支付记录查 `code` 重发，或签发新码并 `revoke` 旧码。

## 7. 安全边界（诚实声明）

- 本地校验 + 服务端验证可挡住绝大多数 casual 分享与闲鱼倒卖，但**无法抵御**逆向破解者剥离校验逻辑。
- 订阅令牌存 Keychain 而非 UserDefaults，提高篡改门槛；但不应宣称"防破解"。
- 敏感信息（验证服务地址、签发密钥、ed25519 私钥）均不入库，仅文档说明。

## 8. 接口契约（供 `server/` 与 `SubscriptionManager` 共用）

```
POST /verify
  req:  { code?: string, token?: string, fp: string }
  res:  { valid: bool, plan?: "monthly"|"yearly"|"lifetime",
          expiresAt?: int(ms), reason?: string }
  错误: 400 参数缺失 / 401 无效凭证 / 403 激活超限 / 429 频率限制
```

详见 `server/README.md` 的部署与密钥管理说明。
