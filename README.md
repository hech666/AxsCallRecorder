# AxsCallRecorder · 独立电话录音（standalone4）

面向 **Roothide / arm64e / iOS 16.6.1** 的独立电话录音工程，录音基线为 **standalone4**。本仓库与 SpringTwelve 分开构建；不含 SpringTwelve 主插件、CallAssist 二进制或逆向分析材料。

## 当前状态与边界

- 保持 standalone4 的实时录音核心与控制协议，仅在外围增加录音列表的媒体音量播放及联系人、号码文件名。不替换或改写录音引擎。
- 注入清单严格为 `com.apple.springboard`、`com.apple.mobilephone`，顺序固定；不注入微信，不包含微信 hook、控制桥、开关或 selector。
- 原始四个设置开关顺序固定为 `callRecordingEnabled`、`callRecordingListEnabled`、`captureReplaceFavoritesTab`、`captureReplaceVoicemailTab`；均在 `com.axs.callrecorder` 域中默认关闭。
- 本次更新的私有 API 和设备功能**仍需真机验证**。编译、签名、静态检查或打包成功，不等于双方取音、接通/挂断、播放或音频路由已通过设备验收。
- 仅在告知并取得通话参与者同意后使用；不要用于秘密录音。

## 录音与数据

两路音频在内存中处理并实时编码为单个 MP3，正常路径不先写两份 CAF。录音目录为设备真实的 `/var/mobile/Documents/CallRecordings`，不由本工程自动迁移或删除已有录音。只有通过停止收尾和有效性校验的文件才发布为正式 MP3；隐藏的临时文件不代表录音成功。

录音列表播放使用媒体音量（非通话音量），不应擅自改变系统音量；播放中断、来电、停止及退出后的音频会话恢复都需实机验收。

新录音采用 `contact_number.mp3`（联系人_号码）命名；无可用联系人时使用 `number.mp3`，号码不可用时使用 `未知号码.mp3`。日期时间仅保留在列表条目下方，不再加入新文件名。重名时追加 `-1`、`-2` 等序号（最多 `-999`），不会覆盖已有录音；命名失败或序号耗尽时保留原 UUID 文件。文件名字段仍作安全处理。联系人不可用、无通讯录权限或匹配不唯一时，回退到可用号码/未知联系人；隐藏、缺失或不可用号码使用未知（unknown）回退，不猜测身份，也不绕过隐私权限。不得为获取联系人而强行弹出宿主不支持的权限请求。

已有录音保持原文件名和内容；更新、构建和校验脚本不批量重命名、迁移或删除原始录音。文件名可能包含个人信息，分享或提交诊断前应自行脱敏；不要把录音、号码、联系人、密钥或日志内容提交到仓库。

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

构建不会安装插件、注销设备、删除录音或修改用户开关。更改注入后需在设备上重新加载相关进程，并完全结束、重新打开电话应用再验收。

## 只读校验与设备验收

```sh
python3 scripts/verify-stable-update.py
python3 scripts/verify-source.py
# macOS 云构建产出 deb 后：
python3 scripts/verify-ci.py package path/to/AxsCallRecorder.deb
```

现有云工作流的 `verify-source.py` 入口会自动执行稳定版守卫：按归档 standalone4 的内嵌 SHA256 锁定 `RealtimeHelper/main.mm`、`AxsCallRecorderPCM.cpp`、`AxsCallRecorderPCM.h`、`AxsCallRecorderValidation.h`、`entitlements.plist`（后四项均在 `RealtimeHelper/` 下）及 `Sources/AxsCallRecorderControl.h`，并拒绝运行时的微信路径/标识引用。检查不依赖本机归档的绝对路径，也不假定新增外围头文件的名称。源码和 deb 检查同时要求双进程注入与四个开关的顺序、域、默认关闭。

静态守卫只证明已检查的源码约束，不能证明私有 API 在目标设备可用。真机至少测试：来去电及双方音频、连续录音与挂断收尾、锁屏、扬声器/听筒/蓝牙切换、媒体音量播放及中断恢复、联系人有/无权限与未知号码回退、文件名安全与重名处理，以及旧录音仍可读取且未被改动。

## 许可与第三方材料

LAME 及实时 helper 的许可范围与重链接说明见 `MP3Helper/README.md` 和完整的 `MP3Helper/LAME-COPYING`。其他文件保留其现有声明；仓库公开本身不代表为未注明许可的模块授予额外许可。
