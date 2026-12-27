# sayhand iPad 版 · Phase 0 验证说明

目标：在 iPadOS 27 的 iPad 上验证整条控机链能不能通——**配对 → 截图 → 自点测试**。
这一步不接 DeepSeek、不需要 ChatGPT 账号。通了才做 Phase 1（DeepSeek 大脑 + 按住说话）；
不通就止损，总损失半天。

基底：anandx/skydive-ios（universal，iPhone/iPad 通用，Apache-2.0）+
moabd58 免费账号方案（删内嵌隧道扩展和 Network Extension 权限，改用外部
LocalDevVPN 提供 `10.7.0.1` 回环）。本仓库的改动见文末清单。

## 前置条件（都已确认满足）

- iPad 是 iPadOS 27，开发者模式已开（设置 → 隐私与安全性 → 开发者模式）
- 能自签（免费 Apple ID 即可）
- 有 LocalDevVPN 回环
- iPad 连着 Wi-Fi，测试全程保持解锁、不要锁屏

## 第一步：拿到未签名 IPA

GitHub Actions 的 `xcode-27` runner 会自动编译（push 到 main 或手动
workflow_dispatch）。产物在两个地方：

- Actions 运行页的 artifact：`sayhand-ipad-unsigned-ipa`
- Releases 页：`sayhand-ipad-unsigned.ipa` + `SHA256SUMS`

下载后核对 SHA256 再装，只装自己仓库编出来的包。

## 第二步：自签安装

任选其一，**bundle ID 必须是 `com.wan.sayhandipad`，不要让工具改它**：

- **Sideloadly（Windows）**：iPad 连电脑，拖入 IPA，用免费 Apple ID 签名安装。
  若它问是否改 bundle ID，选不改。
- **SideStore（iPad 本机）**：在 My Apps 里 + 选择 IPA 安装。

注意免费账号名额：同时最多 3 个自签 App。本包含主 App + 灵动岛扩展
（iPad 上用不上，但占签名面），加上 LocalDevVPN、SideStore 本身，名额要算好；
不够就先删掉不用的自签 App。签名有效期 **7 天**，到期 App 打不开，
用同样方式重签覆盖安装即可（见下面 bundle ID 警告）。

装完第一次打开若提示不受信任：设置 → 通用 → VPN 与设备管理 → 信任你的开发者证书。

## 第三步：先连回环，再进配对向导

顺序不能反，本包没有内嵌 VPN：

1. 打开 **LocalDevVPN**，点 Connect，连上后不要断开（全程保持）。
2. 打开 **Sayhand iPad**。首页主按钮会让你登录 ChatGPT——**不用管它，
   不要登录**，Phase 0 用不到。
3. 点右上角齿轮（Settings）→ **Phone control**，进入配对向导。
   （已核对代码：未登录时这个入口可用，配对流程不依赖 ChatGPT 账号。）
4. 向导里点 Continue。系统弹「本地网络」权限时点允许。
5. 向导提示配对时：切到 iPad 设置 → 隐私与安全性 → 开发者模式，
   点「Pair with …」（名字以向导显示为准），批准，输锁屏密码（如要求）。
6. 回到 Sayhand iPad，等它自动完成连接检查。期间可能出现
   「Prepare iPhone」准备开发者磁盘映像（DDI）的步骤，需要联网下载，
   点它并等走完，保持 iPad 解锁、App 在前台。
7. 向导显示 Screen connected / Touch controls ready 一类成功状态，
   说明配对 + 截图帧 + 触摸通道都通了。截图对不对，看向导/面板里的
   画面预览是不是你 iPad 当前屏幕。

## 第四步：自点测试（截图 + 触摸的硬验证）

1. 回到齿轮 Settings → Device checks → **Test phone control**。
2. iPad **竖屏**拿正（测试按竖屏校验画面），点 **Run test**。
3. App 会自己读屏幕上的验证码、自己点自己一次。**不要用手点那个 logo。**
4. 显示 **Test passed** = 截图能读、触摸注入能落点，Phase 0 核心目标达成。
   失败就把状态文字截图发回来，文字里有失败环节（连不上 / 没新画面 / 读不到码）。

## 第五步：顺手验证重签保配对

7 天内或当场用同一 bundle ID 重签覆盖安装一次，再打开
Settings → Phone control 点 Reconnect：不用重新配对就能连上，说明
Keychain 配对凭据在重签后保留。这条对长期使用很关键，Phase 0 一并验掉。

## bundle ID 警告

`com.wan.sayhandipad` 必须**永远不变**：配对凭据存 Keychain（service 名由
bundle ID 派生），后台任务 identifier 也由它派生。换 ID = 配对作废、
要重新走配对流程。重签时确认工具没有自动改 ID。

## 已知限制（Phase 0 阶段，别误判为 bug）

- **没有 DeepSeek 大脑**：还不能语音下指令，这是 Phase 1 的事。
- **首页主按钮要 ChatGPT 登录**：那是上游实时语音会话的入口，Phase 0 不用；
  Phase 1 会把整个账号/实时会话层删掉。
- **中文打字打不了**：触摸层的打字只支持 1–32 个 ASCII 字符（HID 按键，
  无 Unicode、无粘贴）。语音指令本身可以是中文，但让它在别的 App 里打中文，
  现有通道做不到，列入 Phase 2 课题。
- **横屏**：基底有横屏几何处理，但帧校验和自点测试按竖屏调的；
  Phase 0 先竖屏验，横屏单独测。
- 界面文案大量还是上游的 SkyPhone / iPhone 字样，属正常，Phase 1 统一改。
- iOS 27 小版本升级可能弄断这条私有开发者协议链，升级前先看上游 issue。

## 安全提醒

这个 App 配对后拥有整台 iPad 的截图 + 触摸权。只装自己仓库 Actions
编的包、核对 SHA256；不要装陌生人发布的 IPA。Phase 1 接 DeepSeek 后，
每步截图会发往 DeepSeek 服务器，敏感页面先暂停。

## 本仓库相对上游 anandx/skydive-ios 的改动

1. `project.yml`：删除 GlideTunnel 隧道扩展 target 及其 embed 依赖；
   删除主 App 的 `CODE_SIGN_ENTITLEMENTS`（原 `Config/SkyPhone.entitlements`
   含 Network Extension 权限，免费账号签不了），该文件已删除。
   universal（`TARGETED_DEVICE_FAMILY: "1,2"`）和横屏几何保留。
2. `Config/Project.xcconfig`：bundle ID 改为 `com.wan.sayhandipad`；
   清空上游 Mixpanel token（关闭使用分析上报）；关闭反馈入口。
3. `Sources/CellUseTunnel/CellUseTunnelController.swift`：`connect()` 改为
   只认已连接的外部回环（LocalDevVPN 的 `10.7.0.1` 路由，验两次），
   不再创建/启动自己的 VPN 配置；`renewStalledRoute` /
   `recoverInterruptedStart` 改为直接返回 false（没有自己的隧道可恢复）。
4. `Examples/CellUseDemo/PhoneSetup.swift`：向导文案改为先连 LocalDevVPN，
   失败提示同步更新。
5. `Config/Info.plist`：显示名改为 Sayhand iPad。
6. 新增 `.github/workflows/build-unsigned-ipa.yml`（xcode-27 runner 编译
   未签名 IPA，校验无 GlideTunnel、bundle ID、iPad device family，
   上传 artifact 并发 Release）和本文件。

上游构建脚本 `Scripts/build-macos.sh` 未改动：它在 Actions 里 bootstrap
DeviceHub 依赖、xcodegen 生成工程（scheme `CellUseDemo`）、
`CODE_SIGNING_ALLOWED=NO` 编译、打包
`.build/cell-use-demo-unsigned.ipa`，之后跑 Swift 包测试。
