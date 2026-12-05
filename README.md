# 高德 CarPlay 诊断 dylib

一个**纯诊断** tweak：注入高德后打开 App，弹窗显示"能不能让高德像 Apple 地图一样发 `0x14=01` 投屏状态"所需的全部探测结果。

**它不 hook 任何方法、不改高德任何行为，零崩溃风险。** 唯一作用是把探测结果告诉你。

---

## 一、编译（Windows 也能做，无需 Mac）

工程已配好 GitHub Actions 云端编译（用 macOS 机器帮你编）：

1. 把整个 `ios-tweak` 文件夹上传到你的 GitHub 仓库（新建一个空仓库，把里面的文件传上去，保持 `.github/workflows/build.yml` 这个路径结构）
2. 打开仓库的 **Actions** 页 → 左侧选 **Build AMapCarPlayDiag dylib** → 点 **Run workflow** → 再点绿色按钮确认
3. 等 2~5 分钟跑完，点进这次运行，最下面 **Artifacts** 里下载 `AMapCarPlayDiag`
4. 解压后你会拿到：
   - `AMapCarPlayDiag.dylib` ← 注入用这个
   - `AMapCarPlayDiag.plist` ← 一起注入（指定目标 App）
   - 一个 `.deb`（备用，一般不用）

> 如果你有 Mac + Theos，也可以本地 `make` 编译，产物一样。

---

## 二、注入

1. 把 `AMapCarPlayDiag.dylib` 和 `AMapCarPlayDiag.plist` 传到手机（隔空投送 / 文件 App / 爱思都行）
2. 打开 **TrollFools** → 应用列表里找到 **高德地图** → 点进去 → 注入
3. 选中刚才的 `.dylib` 和 `.plist`，确认注入
4. 注入完成后**完全退出高德**（后台划掉），重新打开

---

## 三、看结果

重新打开高德后 **1~2 秒**会自动弹窗，标题是「**高德 CarPlay 诊断 v1**」。

- 弹窗里点「**复制报告**」，可以把完整结果粘贴出来发给我
- 同时 App 会写一份日志到系统 log（`[AMapCarPlayDiag]` 标签）

### 报告怎么读

| 探测项 | 含义 |
|---|---|
| `✅ dylib 已加载` | 注入成功（看到弹窗就说明成功） |
| `setSendsNavigationMetadata:` | **最关键**。存在 = 能直接强制打开投屏状态 |
| `sendsNavigationMetadata` getter | 同上，双重确认 |
| `ivar _sendsNavigationMetadata` | 若方法不存在但 ivar 存在，可用 KVC 直接改值 |
| `startNavigationSessionForTrip:` | 导航会话入口，应该存在（iOS 12+ 公开 API） |
| `mapTemplateShouldProvideNavigationMetadata:` | iOS 17.4+ 才有的委托方法，16.2 大概率"不存在" |
| `CPNavigationSession 相关 ivar` | 真实字段名，用来写 hook |
| `CarPlay 扩展 bundle id` | 真正跑导航的进程，下一步可能要针对它注入 |

### 结论行

- **✅ setter 存在** → 最好，直接 hook `setSendsNavigationMetadata:` 强制置 YES
- **⚠️ 仅 ivar 存在** → 也能做，用 KVC/ivar 直接改
- **❌ 都不存在** → 16.2 系统框架没这能力，得走"App 侧组装 TBT"的 B 方案

---

## 四、把结果发给我

请**截图弹窗**或**复制报告**发回来。我根据结论行决定下一步：

- 若是 ✅/⚠️ → 我写正式的 hook 版 dylib（强制打开 `0x14=01`），你重新注入即可
- 若是 ❌ → 转向 B 方案（巨魔读 `CPManeuver` → 局域网发车机 → APK 组装 TBT）

---

## 文件清单

- `Tweak.xm` — 诊断逻辑（纯探测 + 弹窗）
- `Makefile` — Theos 构建配置（不链接 Substrate）
- `control` — deb 元信息
- `AMapCarPlayDiag.plist` — 注入目标过滤（com.autonavi.amap）
- `.github/workflows/build.yml` — 云端编译工作流
