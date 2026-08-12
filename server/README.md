# CrewDeck 接收服务

轻量订阅校验 + webhook 统计服务，配合 macOS 端 `SubscriptionManager` 与 `HookForwarder`。

## 功能

- `GET /healthz`：健康检查，返回 `{"ok": true}`，用于确认服务可达。
- `POST /verify`：激活与周期校验（本地 + 服务端）。
- `POST /webhook`：接收激活/心跳等业务事件，写入 SQLite `webhook_events` 表供看板。
- `POST /admin/issue`：发放激活码（需 `ADMIN_TOKEN`）。
- `POST /admin/revoke`：吊销激活码 / 令牌（退款用）。
- `GET /admin/stats`：激活量、活跃设备数等运营指标。
- `GET /admin/codes`：返回全部已发校验码及激活/过期/吊销状态（供后台列表）。
- `GET /`：内置可视化后台（单页 HTML），可在浏览器发码、看列表、查统计、一键吊销，无需 curl。
- 内建 CORS 中间件，允许 localhost / 局域网客户端跨域访问。

## 存储

使用 Python 标准库 `sqlite3`，单文件 `store.db`（默认位于 `server/store.db`，可用 `STORE_PATH` 覆盖）。首次启动自动建表（`codes` / `tokens` / `webhook_events`），无需迁移脚本。激活计数自增在 `BEGIN IMMEDIATE` 事务内原子完成，避免并发写损坏。

## 本地自测（推荐）

最简单的方式是用仓库脚本一键起服务（自动建 venv、装依赖、跑通全链路）：

```bash
# 在项目根目录执行
bash scripts/start-verify-server.sh
```

脚本默认监听 `http://127.0.0.1:8000`，设置项可通过环境变量覆盖：

- `CREWDECK_VERIFY_HOST` / `CREWDECK_VERIFY_PORT`：绑定地址与端口（脚本转成 `HOST` / `PORT` 传给 `python main.py`）。
- `ADMIN_TOKEN`：保护 `/admin/*` 的管理令牌。
- `STORE_PATH`：SQLite 文件路径。
- `ISSUED_CODE_TTL_DAYS`：默认激活码有效期（天）。

如需局域网内其他设备访问，把 host 设为 `0.0.0.0`：

```bash
CREWDECK_VERIFY_HOST=0.0.0.0 bash scripts/start-verify-server.sh
```

## 手动启动

```bash
pip install -r requirements.txt
export ADMIN_TOKEN=your_strong_token
export VERIFY_SECRET=shared_salt_with_app   # 与 App 端指纹盐一致（见 SubscriptionManager）
export ISSUED_CODE_TTL_DAYS=365
python main.py          # 默认 127.0.0.1:8000，host/port 可由 HOST/PORT 环境变量覆盖
# 或：uvicorn main:app --host 127.0.0.1 --port 8000
```

生产建议：放在 HTTPS 反向代理（Caddy/Nginx）后，启用 rate limit。SQLite 单文件足以支撑中小规模；需要更高并发可换成 Postgres。

## 可视化后台（推荐）

启动服务后，直接用浏览器打开 `http://127.0.0.1:8000/`（或你的 `HOST:PORT`）即可进入管理后台，**无需 curl**。

- 右上角填写 `Admin Token`（默认 `change-me-admin-token`），会自动存到浏览器 localStorage，下次免填。
- 发码：选择套餐（trial / monthly / yearly）、最大激活设备数，并指定过期时间（支持「按天数」或直接选「到期日期」两种模式），点「生成校验码」即可，结果可一键复制。
- 列表：展示所有已发校验码的 code、套餐、过期日期、激活进度、状态（有效/已过期/已吊销），支持按行复制与吊销。
- 统计：顶部三卡实时显示已发码数、活跃令牌数、累计激活数（每 15 秒自动刷新）。
- 吊销：在底部输入 code 或 token，点「吊销」立即失效。

## 激活码管理

```bash
# 健康检查
curl http://127.0.0.1:8000/healthz

# 发放年付码（2 台设备）
curl -X POST http://127.0.0.1:8000/admin/issue \
  -H "X-Admin-Token: $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"plan":"yearly","durationDays":365,"maxActivations":2}'

# 列出全部已发码及状态
curl http://127.0.0.1:8000/admin/codes -H "X-Admin-Token: $ADMIN_TOKEN"

# 吊销（退款）
curl -X POST http://127.0.0.1:8000/admin/revoke \
  -H "X-Admin-Token: $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"code":"CRD-XXXX-XXXX"}'

# 看指标
curl http://127.0.0.1:8000/admin/stats -H "X-Admin-Token: $ADMIN_TOKEN"
```

## 在 App 中自测

1. 启动本地服务（见上文）。
2. 打开 CrewDeck -> 设置 -> 订阅 -> 高级，将"验证服务地址"设为 `http://127.0.0.1:8000`。
3. 用上面的 `admin/issue` 发一个 `trial` 码，在 App 内激活，跑通激活 / 周期校验 / 吊销 / 统计全链路。
4. 自测完成后把验证地址留空，回落官方 `https://api.crewdeck.app`。

## 安全

- `ADMIN_TOKEN` / `VERIFY_SECRET` 仅存于服务端环境变量，**切勿入库或写入客户端**。
- `/verify` 与 `/admin/*` 应加 IP 白名单或额外鉴权；`/webhook` 为 analytics，丢失不致命。
- `store.db` 含激活凭证，定期备份并限制文件权限（600）。

## 与 App 的契约

见仓库 `docs/SUBSCRIPTION_DESIGN.md`：`/verify` 接收 `{ code?|token?, fp }`，
返回 `{ valid, plan?, expiresAt?(ms), token?, reason? }`，错误码 400/401/403。
