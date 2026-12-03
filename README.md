# ios-sim-forensics

站点取证的 iOS Simulator 探针仓库：在 GitHub Actions 托管 macOS runner 上启动 iOS Simulator，
通过 Safari 采集目标公网页面的截图、录屏与自动化交互留证。配套 `site-forensics` Skill。

## Workflows

| 文件 | 驱动方式 | 覆盖能力 |
| --- | --- | --- |
| `.github/workflows/ios-simulator.yml` | 原生 `xcrun simctl` | 起 Simulator、Safari 开 URL、逐路由截图、一段 tour 录屏、`manifest.json` |
| `.github/workflows/appium-ios-simulator.yml` | Appium + XCUITest (WDA) | 首页、滚动手势、聚焦输入框唤起系统键盘、横屏切换；逐步容错并写 `manifest.json` |

## 结构

```
.github/workflows/
  ios-simulator.yml          # simctl 直连采集
  appium-ios-simulator.yml   # Appium 手势/键盘/横屏
scripts/
  ios_sim_probe.sh           # simctl 探针（bash + python3）
  appium_ios_probe.py        # Appium Python 探测脚本
```

## 触发

- 首次推送到 `main` 自动触发两个 workflow（`push` 路径过滤）。
- 也可在 Actions 页手动 `Run workflow`，填目标 URL、机型、路由等参数。

## 产物

- `ios-sim` job：`artifacts/ios_sim/`（截图 PNG、`ios_sim_tour.mp4`、`manifest.json`）。
- `appium-sim` job：`artifacts/appium/`（步骤截图、`manifest.json`，失败时附 Appium server 日志）。

## 边界（不外推为真机表现）

- Simulator ≠ 真机：触控精度、传感器、真机渲染怪癖不测。
- simctl 主路径不注入手势、不唤起键盘、不能旋转；这些由 Appium job 覆盖。
- runner 网络仅可达公网；本机 localhost 原型需先推仓库 artifact 或公网隧道。
- 页面无输入框时，键盘项记 `skipped`；方向锁定页面可能不响应横屏。
