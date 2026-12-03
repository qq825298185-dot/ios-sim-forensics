#!/usr/bin/env python3
"""Appium XCUITest 探测：iOS Simulator 内 Safari 自动化（手势 / 系统键盘 / 横屏）。

由 GitHub Actions macOS runner 上的 Appium server 调用；每一步独立容错，结果写入
manifest.json 并保留截图，便于在 CI 里定位是会话、页面还是单项能力失败。

环境变量：
  TARGET_URL        必填，公网目标地址
  DEVICE_NAME       可选，Simulator 机型名；留空由 Appium 按 platformVersion 自动选
  PLATFORM_VERSION 可选，iOS 版本，如 17.4 / 26.0
  APPIUM_HOST       默认 127.0.0.1
  APPIUM_PORT       默认 4723
  OUT_DIR           默认 artifacts/appium
  ROUTES            空格分隔附加路由
  WAIT_AFTER_LOAD   默认 5 秒
"""
import json
import os
import sys
import time
import datetime

TARGET_URL = os.environ.get("TARGET_URL", "").rstrip("/")
DEVICE_NAME = os.environ.get("DEVICE_NAME", "").strip() or None
PLATFORM_VERSION = os.environ.get("PLATFORM_VERSION", "").strip() or None
UDID = os.environ.get("UDID", "").strip() or None
APPIUM_HOST = os.environ.get("APPIUM_HOST", "127.0.0.1")
APPIUM_PORT = os.environ.get("APPIUM_PORT", "4723")
OUT_DIR = os.environ.get("OUT_DIR", "artifacts/appium")
ROUTES = [r for r in os.environ.get("ROUTES", "/").split() if r]
WAIT = float(os.environ.get("WAIT_AFTER_LOAD", "5"))

os.makedirs(OUT_DIR, exist_ok=True)
steps = []


def record(name, status, shot=None, reason=None, **extra):
    entry = {"step": name, "status": status, "screenshot": shot, "reason": reason}
    entry.update(extra)
    steps.append(entry)
    print(f"[appium_probe] {name}: {status}" + (f" ({reason})" if reason else ""))


def shot(driver, filename):
    path = os.path.join(OUT_DIR, filename)
    try:
        driver.get_screenshot_as_file(path)
        return os.path.relpath(path, OUT_DIR)
    except Exception as exc:  # noqa: BLE001
        record("screenshot", "failed", reason=str(exc))
        return None


def main():
    if not TARGET_URL:
        print("[appium_probe][ERROR] TARGET_URL is required", file=sys.stderr)
        return 2

    try:
        from appium import webdriver
        from appium.options.ios import XCUITestOptions
        from appium.webdriver.common.appiumby import AppiumBy
    except Exception as exc:  # noqa: BLE001
        record("import", "failed", reason=f"Appium client unavailable: {exc}")
        write_manifest(None)
        return 1

    options = XCUITestOptions()
    options.set_capability("platformName", "iOS")
    options.set_capability("appium:automationName", "xcuitest")
    options.set_capability("browserName", "Safari")
    options.set_capability("appium:noReset", True)
    options.set_capability("appium:printPageSourceOnFindFailure", True)
    if DEVICE_NAME:
        options.set_capability("appium:deviceName", DEVICE_NAME)
    if PLATFORM_VERSION:
        options.set_capability("appium:platformVersion", PLATFORM_VERSION)
    if UDID:
        options.set_capability("appium:udid", UDID)
    # 首次 boot 新模拟器较慢，放宽 boot 超时；目标站有持续动画，不等闲界面避免卡住
    options.set_capability("appium:simulatorBootTimeout", 300000)
    options.set_capability("appium:waitForQuiescence", False)

    driver = None
    try:
        driver = webdriver.Remote(
            f"http://{APPIUM_HOST}:{APPIUM_PORT}", options=options
        )
        caps = driver.capabilities
        record("session", "ok", device=caps.get("deviceName") or caps.get("appium:deviceName"),
               platform=caps.get("platformVersion"), browser=caps.get("browserName"))
    except Exception as exc:  # noqa: BLE001
        record("session", "failed", reason=str(exc))
        write_manifest(None)
        return 1

    try:
        # 1. 首页打开 + 首屏截图（地址栏侧：记录 current_url/title）
        driver.get(TARGET_URL + ROUTES[0])
        time.sleep(WAIT)
        record("home", "ok", shot(driver, "01_home.png"),
               url=driver.current_url, title=driver.title)

        # 2. 手势：向下滚动（mobile: scroll），截图
        try:
            driver.execute_script("mobile: scroll", {"direction": "down"})
            time.sleep(2)
            record("gesture_scroll", "ok", shot(driver, "02_swipe.png"))
        except Exception as exc:  # noqa: BLE001
            record("gesture_scroll", "failed", shot(driver, "02_swipe.png"), reason=str(exc))

        # 3. 系统键盘：找输入框聚焦唤起；页面无表单则记 skipped
        try:
            field = None
            for by, value in (
                (AppiumBy.CSS_SELECTOR, "input"),
                (AppiumBy.CSS_SELECTOR, "textarea"),
            ):
                els = driver.find_elements(by, value)
                if els:
                    field = els[0]
                    break
            if field is not None:
                field.click()
                time.sleep(1.5)
                record("system_keyboard", "ok", shot(driver, "03_keyboard.png"),
                       note="input focused; native keyboard state captured")
                try:
                    driver.hide_keyboard()
                except Exception:  # noqa: BLE001
                    pass
            else:
                record("system_keyboard", "skipped",
                       reason="no input/textarea found on this page; keyboard not exercised")
        except Exception as exc:  # noqa: BLE001
            record("system_keyboard", "failed", shot(driver, "03_keyboard.png"), reason=str(exc))

        # 4. 横屏：切 Landscape 截图，再回 Portrait
        try:
            driver.orientation = "LANDSCAPE"
            time.sleep(2)
            record("orientation_landscape", "ok", shot(driver, "04_landscape.png"),
                   orientation=driver.orientation)
            driver.orientation = "PORTRAIT"
            time.sleep(1)
        except Exception as exc:  # noqa: BLE001
            record("orientation_landscape", "failed", shot(driver, "04_landscape.png"), reason=str(exc))

        # 5. 附加路由截图
        for route in ROUTES[1:]:
            try:
                driver.get(TARGET_URL + route)
                time.sleep(WAIT)
                slug = route.strip("/").replace("/", "__") or "index"
                record(f"route:{route}", "ok", shot(driver, f"route_{slug}.png"),
                       url=driver.current_url)
            except Exception as exc:  # noqa: BLE001
                record(f"route:{route}", "failed", reason=str(exc))
    finally:
        if driver is not None:
            try:
                driver.quit()
            except Exception:  # noqa: BLE001
                pass

    write_manifest(driver)
    return 0


def write_manifest(driver):
    manifest = {
        "captured_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "channel": "github-actions-macos-runner / Appium XCUITest / iOS Simulator Safari",
        "target_url": TARGET_URL,
        "routes": ROUTES,
        "steps": steps,
        "limitations": [
            "Simulator 非真机：触控精度、传感器、真机渲染怪癖不测。",
            "键盘项仅在页面存在输入框时可唤起；无表单则记 skipped。",
            "横屏依赖页面支持方向切换；方向锁定页面可能不响应。",
            "Appium/WDA 首次构建耗时较长，job 时限需留足。",
        ],
    }
    with open(os.path.join(OUT_DIR, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
    print(f"[appium_probe] manifest written to {OUT_DIR}/manifest.json")


if __name__ == "__main__":
    sys.exit(main())
