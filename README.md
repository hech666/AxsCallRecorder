# AxsCallRecorder · 独立通话录音（实验）

面向 **Roothide / arm64e / iOS 16.6.1** 的独立通话录音工程。微信适配目标为 **微信 8.0.69**。本仓库与 SpringTwelve 分开构建；不含 SpringTwelve 主插件、CallAssist 二进制或逆向分析材料。

## 当前状态

- 蜂窝录音基于用户已反馈可生成并播放正式 MP3 的 standalone5 代码。
- 新增微信语音/视频通话自动录音开关、会话事件检测、跨进程启停控制和蜂窝/微信录音仲裁。
- 微信功能及本仓库新构建**尚未实机验证**。编译、签名、静态检查或打包成功，都不等于微信接通检测、双方取音、蓝牙/听筒路由或挂断收尾已通过设备验收。
- 录音开关默认关闭。仅在告知并取得通话参与者同意后使用；不要用于秘密录音。

## 录音与数据

两路音频在内存中处理并实时编码为单个 MP3，正常路径不先写两份 CAF。录音目录为设备真实的 `/var/mobile/Documents/CallRecordings`，不由本工程自动迁移或删除已有录音。只有通过停止收尾和有效性校验的文件才发布为正式 MP3；隐藏的临时文件不代表录音成功。

注入范围仅为 SpringBoard、MobilePhone、WeChat。微信控制桥不传输音频、联系人或号码；微信录音的联系人与来去电方向目前不作准确识别承诺。

## GitHub Actions 云编译

工作流参考 `hech666/SpringTwelve`：macOS 15、Roothide Theos、iPhoneOS 16.5 SDK、真实 arm64e 目标。推送 main 或手动运行 **AxsCallRecorder Roothide** 工作流后构建。CI 包版本为 `5.2.0-<运行次数>`；本地 control 版本是独立的开发标识。

LAME 3.100 从仓库内固定 SHA256 的完整源码压缩包构建，不上传或依赖本机生成的导入存根、旧插件二进制或本地绝对路径。成功构建的 Actions 产物包含 deb 和独立 LGPL 重链接材料；失败时以工作流日志为准，不将旧 deb 当作新产物。

## 本地构建

需要 macOS/Xcode 命令行工具、兼容的 Roothide Theos、iPhoneOS 16.5 SDK、dpkg 和 ldid：

```sh
export THEOS=/absolute/path/to/roothide-theos
bash MP3Helper/build-lame-macos.sh
export AXS_CALLRECORDER_LAME_PREFIX="$PWD/MP3Helper/.build/arm64e/install"
sh build.sh roothide
```

构建不会安装插件、注销设备、删除录音或修改用户开关。更改注入后需在设备上完全结束并重新打开电话与微信再验收。

## 许可与第三方材料

LAME 及实时 helper 的许可范围与重链接说明见 `MP3Helper/README.md` 和完整的 `MP3Helper/LAME-COPYING`。其他文件保留其现有声明；仓库公开本身不代表为未注明许可的模块授予额外许可。
