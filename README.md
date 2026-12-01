# wxtg

wxtg 是一个 iOS Theos 插件，在微信表情面板添加「本地」页签，用来管理、收藏和发送本地贴纸，也可通过 Telegram Bot API 导入贴纸。在具备兼容表情扩展的 Telegram 界面，它也能添加「本地」入口；标准 Telegram 客户端不一定显示该入口。

## 使用

1. 打开表情面板的「本地」页签。只使用本地表情时，不需要 Telegram 机器人。
2. 需要导入时，在 Telegram 的 `@BotFather` 创建专用机器人，再到面板的 `+` →「绑定机器人」填写自己的 Token。留空确认可解除绑定。项目不附带共享机器人或代理地址；默认连接官方 Telegram Bot API。
3. 在同一设置里开启「收件箱」，然后给机器人发送一张贴纸。属于贴纸包的贴纸可触发整包导入；单张图片或贴纸落在「TG 收件箱」分类。收件箱默认关闭，开启后首个被处理的发信账号会成为收件箱所有者；请先用自己的账号私聊机器人。

视频贴纸先显示预览，再在后台用 FFmpeg 转成动图；TGS 使用 rlottie 渲染。贴纸存储在本地。同一机器人不要同时用于其他 webhook 服务或多台设备轮询：遇到 webhook 冲突时，插件会尝试移除现有 webhook。

## 构建

需要 [Theos](https://theos.dev/docs/installation)、iOS 16.5 SDK 和可加载 Theos tweak 的 iOS arm64 环境（构建的最低系统版本为 iOS 14）。微信或 Telegram 更新后，依赖宿主界面的入口可能需要适配。

自行准备 iOS 设备 arm64 版依赖，每个安装前缀包含 `include/` 和 `lib/`：

| 依赖 | 默认目录 | 构建需要 |
| --- | --- | --- |
| [FFmpeg](https://ffmpeg.org/) | `deps/ffmpeg` | `libavformat`、`libavcodec`、`libswscale`、`libavutil`；支持 Matroska/WebM 与 VP8/VP9 |
| [rlottie](https://github.com/Samsung/rlottie) | `deps/rlottie` | `rlottie.h`、`librlottie.a` |

把依赖放到上述默认目录，或设置 `FFMPEG_IOS`、`RLOTTIE_IOS` 指向对应安装前缀，然后运行：

```sh
export THEOS="$HOME/theos"
make package
```

产物位于 `packages/`。仓库只发布源码，不含 `.deb`、动态库、编译缓存或预编译依赖。

## 命令行工具

`tgsticker_cli.py` 使用 Python 3 标准库读取贴纸包。需要下载时可以指定输出目录；通过本地环境变量设置 Token，不要写入命令或源码。

```sh
python3 tgsticker_cli.py --help
python3 tgsticker_cli.py --pack YOUR_STICKER_SET --download ./out
```

`tools/` 提供单独的转换脚本。macOS 转换器可用 `bash tools/build_tgconvert.sh` 构建；TGS 批量转换还需要 Chrome/Chromium，并在 `tools/` 安装 Node.js 依赖。`tools/build_tgconvert_ios.sh` 是独立的 iOS 转换器，需要 iOS SDK 和它列出的 FFmpeg 扩展依赖，不是构建插件的必需步骤。

可选的自建代理见 [Cloudflare Worker](cf-worker/README.md)。不部署 Worker 也能使用官方接口。

## 许可证

本仓库的项目源码按 [MIT](LICENSE) 发布。FFmpeg、rlottie、Node.js 依赖及宿主客户端不随本仓库分发，也不适用本仓库的 MIT 许可；如分发链接后的二进制，请遵循各依赖的许可。
