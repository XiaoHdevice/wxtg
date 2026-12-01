# 可选：自建 Telegram Bot API 代理

wxtg 默认使用 `https://api.telegram.org`。此 Worker 适用于希望自己管理访问路径的部署；它只转发到官方接口，不附带任何在线实例或机器人。

```sh
npx wrangler deploy
npx wrangler secret put BOT_TOKEN
```

按提示输入自己的机器人 Token。也可用 `ALLOWED_TOKENS` secret 配置多个以逗号分隔的 Token；没有配置任何 Token 时，代理拒绝转发。`ALLOWED_METHODS` 由 `wrangler.toml` 管理；无需使用的 Bot API 方法可移除。访问部署域名的 `/health` 可检查 Worker 是否在线，不需要 Token。

客户端若需走自建代理，可以在自己的构建中调用 `+[TGStickerFetcher setApiBase:]`，传入所部署服务的 HTTPS 根地址。清除该设置后恢复直连。Bot API 协议将 Token 放在请求路径内，因此只连接自己控制的代理；不要记录完整请求 URL，也不要把凭据放进 `wrangler.toml`、命令行或版本控制。

用 Node.js 22 或更新版本运行本地模拟测试（不访问 Telegram）：

```sh
node --test cf-worker/worker.test.mjs
```
